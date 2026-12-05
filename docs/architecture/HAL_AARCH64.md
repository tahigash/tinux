# Tinux Multi-Arch HAL & AArch64 Port Architecture

> **Purpose:**
> Authoritative Framekernel Layer 1 Hardware Abstraction Layer (`src/arch/hal.zig`) specification for decoupling core Tinux subsystems from ISA-specific mechanisms (`x86_64` in `TASK-039`) and enabling the AArch64 QEMU `virt` port (`TASK-040`).

---

## 1. Design Goals & Clean-Sheet Provenance

Phase 1 and Stages A..E established full Linux x86_64 functionality (`TASK-001` .. `TASK-038`), but core subsystems (`mm`, `proc`, `fs`, `drivers`, `sync`, `crypto`, `debug`, `personality`, `syscall`) directly imported `src/arch/x86_64/*.zig` and embedded x86 inline assembly (`cli`, `sti`, `hlt`, `pause`, `rdtsc`, `lfence`/`sfence`/`mfence`, `mov cr2/cr3`, `pushfq/popq`, `cpuid`, `rdseed`, `rdrand`).

`TASK-039` extracts a clean compile-time **Hardware Abstraction Layer (`src/arch/hal.zig`)** at the Framekernel Layer 1 boundary so that:

1. **Zero Direct Arch Imports Outside `src/arch/`:** No kernel subsystem (`src/mm`, `src/proc`, `src/fs`, `src/net`, `src/drivers`, `src/sync`, `src/crypto`, `src/debug`, `src/security`, `src/io`, `src/personality`, `src/syscall`, `src/uapi`, `src/main.zig`, `src/host_tests.zig`) directly imports `src/arch/x86_64/*` or `src/arch/aarch64/*` (except `src/user/*` freestanding Ring 3 test ELFs).
2. **Zero Raw Inline Assembly Outside `src/arch/`:** All privileged instructions, CSR/MSR access, memory barriers, interrupt state manipulation, TLB invalidation, and cycle counters reside inside `src/arch/<isa>/` behind `hal.zig`.
3. **Zero Runtime Overhead (`comptime` Dispatch):** `hal.zig` selects the backend (`x86_64` or `aarch64`) statically via `@import("builtin").cpu.arch`, preserving zero-cost inline dispatch across QEMU `x86_64` and host `zig build test`.
4. **Clean-Sheet Normative Provenance:** Designed completely from scratch in Zig `0.17.1` from public specifications (Intel 64 and IA-32 SDM Vols. 1--4, AMD64 APM, Arm ARMv8-A Reference Manual, Arm GICv2 Architecture Spec, Arm PL011 UART TRM, Devicetree Spec v0.4, OASIS VirtIO v1.2, and Linux syscall ABI documentation).

---

## 2. Repository Layout & Boundary Rules

```text
src/
  arch/
    hal.zig                 # Architecture-agnostic contract & comptime validator
    x86_64/
      mod.zig               # x86_64 HAL backend facade (TASK-039)
      boot.S, gdt.zig, idt.zig, isr.S, apic.zig, ap_trampoline.S,
      percpu.zig, syscall.zig, syscall_entry.S, io.zig, extable.zig,
      cpu_sec.zig, uaccess_asm.S
    aarch64/
      mod.zig               # AArch64 HAL backend skeleton & ABI parity types (TASK-039 -> TASK-040)
```

### Enforcement Gate (`scripts/check_hal_boundary.py`)

Automated CI verification scans all `.zig` files under `src/` excluding `src/arch/` and `src/user/`:
* Must contain **0** occurrences of `@import("...arch/x86_64/` or `@import("...arch/aarch64/`.
* Must contain **0** occurrences of raw inline assembly (`asm volatile` or `asm (`) outside comments and string literals.

---

## 3. Compile-Time HAL Contract (`src/arch/hal.zig`)

Every architecture backend (`src/arch/x86_64/mod.zig` and `src/arch/aarch64/mod.zig`) MUST expose the following namespaces, types, and functions, verified via `hal.validateBackend(B)`:

### 3.1 Top-Level Metadata & Boot Information

* `pub const Arch = enum { x86_64, aarch64 };`
* `pub const current_arch: Arch`
* `pub const PAGE_SIZE: usize = 4096;`
* `pub const BootInfo = struct { arch: Arch, cmdline_phys: usize = 0, dtb_phys: usize = 0, ram_base: usize = 0, ram_size: usize = 0 };`
* `pub fn setBootInfo(info: BootInfo) void` / `pub fn getBootInfo() BootInfo`
* `pub fn formatProcHal(buf: []u8) []const u8` (populates `/proc/hal`):
  ```text
  arch: x86_64
  page_size: 4096
  irq_controller: lapic+ioapic
  online_cpus: <N>
  max_cpus: 8
  hal_contract: v1
  ```

### 3.2 Mandatory Backend Namespaces

| Namespace | Required Declarations | Role in Framekernel Layer 1 |
| :--- | :--- | :--- |
| **`cpu`** | `relax()`, `halt()`, `debugBreak()`, `framePointer() usize`, `setTlsBase(usize)`, `getTlsBase() usize` | Spin hints, idle wait, breakpoint probe, unwinding, TLS base (`FS_BASE` / `TPIDR_EL0`) |
| **`irq`** | `disable()`, `enable()`, `saveFlags() u64`, `restoreFlags(u64)`, `saveAndDisable() u64`, `restore(u64)`, `waitForInterruptDisabled()`, `pollInterruptDisabled()`, `sendEoi()`, `sendLegacyPicEoi(u8)`, `isIoapicActive() bool`, `routeLevelLowIrq(u8, u8, u8, bool)`, `currentIrqTargetId() u8`, vector constants (`TIMER_VECTOR`, `RESCHED_VECTOR`, `TLB_VECTOR`, `VIRTIO_BLK_VECTOR`, `VIRTIO_NET_VECTOR`, `VIRTIO_FS_VECTOR`) | Interrupt masking, `cli/sti`/`DAIF`, atomic sleep-before-halt, EOI & IRQ routing |
| **`barrier`** | `read()`, `write()`, `full()` | DMA / memory ordering (`lfence`/`sfence`/`mfence` vs `dmb ld/st/sy`) |
| **`mmu`** | `invlpg(usize)`, `readPageTableRoot() usize`, `writePageTableRoot(usize)`, `readFaultAddress() usize` | Single-page TLB flush, root page-table read/switch (`CR3` / `TTBR0_EL1`), fault VA (`CR2` / `FAR_EL1`) |
| **`percpu`** | `CpuLocal`, `MAX_CPUS`, `MAX_LOCK_DEPTH`, `IDLE_TASK_IDX`, `initBsp()`, `initAp(u32, u32)`, `isInitialized() bool`, `current() *CpuLocal`, `currentCpuId() u32`, `currentTaskIndex() usize`, `setCurrentTaskIndex(usize)`, `getByIndex(usize) *CpuLocal` | Per-CPU lock ranking, quantum/resched state, current task pointer (`MSR_GS_BASE` / `TPIDR_EL1`) |
| **`syscall`** | `SyscallFrame`, `MSR_FS_BASE`, `init()`, `initForCpu()`, `setKernelRsp(usize)`, `enterUserMode(usize, usize) noreturn`, `resumeSyscallFrame(*SyscallFrame) noreturn`, `resumeTrapFrame(*const anyopaque) noreturn`, `switchToSchedStack(usize, *const fn (usize) callconv(.c) noreturn, usize) noreturn`, `rdmsr(u32) u64`, `wrmsr(u32, u64)` | Fast user/kernel syscall entry/exit, scheduler stack switching |
| **`trap`** | `TrapFrame`, `IdtEntry`, `init()`, `breakpointHitCount() usize`, `isUserFrame(*const TrapFrame) bool` | Exception & IRQ gate table, user-vs-kernel privilege inspection |
| **`smp`** | `initAndBoot(usize) usize`, `getOnlineCpuCount() usize`, `getIrqRedirCount() u32`, `isSmpReleased() bool`, `releaseApsIntoScheduler(*const anyopaque)`, `sendReschedIpi(usize)`, `sendTlbShootdownIpiAllOthers()`, `enableInterruptControllerRouting()`, `calibrateAndStartTimer(u32)`, `getTimerInitialCount() u32` | Secondary core bring-up, resched/TLB IPIs, IRQ controller routing, preemption timer |
| **`sec`** | `enableHardwareProtectionsForCpu()`, `runKernelSecuritySelfTests()`, `getSelfTestResults()`, `isWpEnabled() bool`, `isNxeEnabled() bool`, `isSmepEnabled() bool`, `isSmapEnabled() bool`, `hardenedCpuCount() u32`, `formatProcSecurity([]u8) []const u8` | Hardware W^X/SMEP/SMAP (or PAN/PXN/UXN on AArch64) & self-test telemetry |
| **`entropy`** | `sampleHardwareWords() ?[8]u64` | Hardware CSPRNG seeding (`RDSEED`/`RDRAND` on x86_64, `RNDR`/`CNTVCT` in `TASK-040`) |
| **`time`** | `readCycles() u64` | Monotonic cycle counter (`RDTSC` / `CNTVCT_EL0`) for profiler & entropy mixing |
| **`platform`** | `QemuExitCode`, `qemuExit(QemuExitCode) noreturn`, `qemuExitSuccess() noreturn`, `qemuExitFailure() noreturn`, `initEarlyDescriptors()`, `initInterruptTable()`, `maskLegacyPic()` | Early CPU descriptor setup, QEMU exit signaling |
| **`io_port`** | `outb(u16, u8)`, `inb(u16) u8`, `outw(u16, u16)`, `inw(u16) u16`, `outl(u16, u32)`, `inl(u16) u32`, `ioWait()` | x86 PIO helpers (no-op stubs on MMIO-only targets like AArch64) |

---

## 4. `build.zig` Multi-Arch Build Graph Contract

`build.zig` exposes `-Darch=x86_64|aarch64` (default `x86_64`) via `task_config.arch`.
* Under `x86_64`, the target remains `.cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none`, `.code_model = .kernel`, linking `boot.S`, `syscall_entry.S`, `isr.S`, `ap_trampoline.S`, and `uaccess_asm.S` with `linker.ld` (`entry = _start32`).
* Host unit tests (`zig build test`) compile both `hal.x86_64` and `hal.aarch64` backends natively, asserting `hal.validateBackend(...)` parity and ABI `extern struct` field offsets for both ISAs.

---

## 5. AArch64 QEMU `virt` Port Architecture (`TASK-040`)

`TASK-040` implements the physical AArch64 bring-up behind `src/arch/hal.zig` for `qemu-system-aarch64 -machine virt,gic-version=2 -cpu cortex-a57`.

### 5.1 Physical Memory & Virtual Address Map

| Physical / Virtual Range | Region | Attributes / Notes |
| :--- | :--- | :--- |
| `0x0800_0000 .. 0x0800_FFFF` | GICv2 Distributor (`GICD`) | Device-nGnRnE, EL1 R/W NX (`AP_USER=0, PXN=1, UXN=1`) |
| `0x0801_0000 .. 0x0801_FFFF` | GICv2 CPU Interface (`GICC`) | Device-nGnRnE, EL1 R/W NX (`AP_USER=0, PXN=1, UXN=1`) |
| `0x0900_0000 .. 0x0900_0FFF` | PrimeCell PL011 UART | Device-nGnRnE, EL1 R/W NX (`GIC SPI 1`, INTID 33) |
| `0x0A00_0000 .. 0x0A00_3FFF` | VirtIO-MMIO Slots (`0..31`) | Stride `0x200`, IRQs `INTID 48..79`, Device-nGnRnE EL1 R/W NX |
| `0x0040_0000 .. 0x07FF_FFFF` | EL0 Static ELF & `brk` Arena | User `TTBR0_EL1` (`AP_USER=1`), `PXN=1`, non-overlapping with MMIO |
| `0x1100_0000 .. 0x17FF_FFFF` | EL0 PIE Bias & EL0 Stack | Stack `0x17F8_0000 .. 0x17F9_0000` (64 KiB, RW NX) |
| `0x2000_0000 .. 0x3FFF_FFFF` | EL0 `mmap` Arena | Anonymous & `MAP_FIXED` / `mprotect` regions |
| `0x4000_0000 .. ram_end` | QEMU `virt` DRAM + Kernel | DTB passed at `x0`; kernel linked at `0x4020_0000` via `linker_aarch64.ld` |
| `0xFFFF_8880_0000_0000+` | `TTBR1_EL1` HHDM | Linear Normal Write-Back map of physical DRAM (`PXN=1, UXN=1`) |

Kernel RAM (`0x4000_0000 .. 0x5000_0000`) and MMIO (`0x0800_0000 .. 0x0C00_0000`) are cloned into every user `TTBR0_EL1` L0/L1/L2 hierarchy with `AP_USER=0`, so EL1 trap handlers continue executing cleanly across EL0 <-> EL1 transitions with zero overlap against user virtual addresses.

### 5.2 Exception Levels, Translation Tables, and Devices

1. **EL2 -> EL1h Handoff & Vector Table (`src/arch/aarch64/boot.S`, `vectors.S`):**
   * Drops from EL2 (`HCR_EL2.RW=1`, `CNTHCTL_EL2 |= 3`, `CNTVOFF_EL2 = 0`, `CPTR_EL2 = 0`, `SPSR_EL2 = 0x3C5`, `eret`) into EL1h.
   * Sets `CPACR_EL1.FPEN = 0b11` (`3 << 20`) so EL1 and `aarch64-linux-musl` EL0 SIMD/FP instructions execute without trapping.
   * Zeroes BSS `[__bss_start, __bss_end)`, installs a 64 KiB EL1 boot stack, sets 2048-byte-aligned `VBAR_EL1 = aarch64_vectors`, and calls `aarch64KernelMain(dtb_phys)`.
   * `vectors.S` saves and restores exact 288-byte `TrapFrame` (`x0..x30`, `sp_el0`, `elr_el1`, `spsr_el1`, `esr_el1`) across EL1h and EL0t synchronous/IRQ entries.
2. **4-Level MMU (`src/arch/aarch64/mmu.zig`):**
   * Configures `MAIR_EL1` (Attr0 = Normal WBWA `0xFF`, Attr1 = Device-nGnRnE `0x00`), `TCR_EL1` (`T0SZ=T1SZ=16`, 4 KiB granule, Inner Shareable WBWA walks), `TTBR0_EL1`, `TTBR1_EL1`, and enables `SCTLR_EL1.{M,C,I}`.
3. **GICv2 & ARM Generic Timer (`gicv2.zig`, `timer.zig`):**
   * Enables `GICD_CTLR`/`GICC_CTLR`, configures PPI 30 (`INTID 30`) non-secure physical timer (`CNTP_TVAL_EL0 = CNTFRQ_EL0 / 100`, `CNTP_CTL_EL0 = 1`), acknowledges IRQs via `GICC_IAR`, and signals EOI via `GICC_EOIR`.
4. **OASIS VirtIO 1.2 MMIO Block (`virtio_mmio.zig`):**
   * Probes `0x0A00_0000 + slot * 0x200` for `MagicValue = 0x74726976`, `Version = 2`, `DeviceID = 2`, drives Split Virtqueues with `dmb sy` barriers, and exposes sector R/W on `/dev/vda`.

---

## 6. Linux AArch64 Syscall ABI & Exit Protocol (`TASK-040`)

1. **Syscall ABI (`src/arch/aarch64/syscall_abi.zig`):**
   * Enters via `SVC #0` (`ESR_EL1.EC == 0x15`) with syscall number in `x8`, arguments in `x0..x5`, and return value in `x0`.
   * Follows Linux `asm-generic/unistd.h` numbering (`ioctl=29`, `openat=56`, `close=57`, `getdents64=61`, `lseek=62`, `read=63`, `write=64`, `readv=65`, `writev=66`, `pread64=67`, `pwrite64=68`, `newfstatat=79`, `fstat=80`, `exit=93`, `exit_group=94`, `set_tid_address=96`, `futex=98`, `nanosleep=101`, `clock_gettime=113`, `sched_yield=124`, `rt_sigaction=134`, `rt_sigprocmask=135`, `uname=160`, `getpid=172`..`gettid=178`, `sysinfo=179`, `brk=214`, `munmap=215`, `mmap=222`, `mprotect=226`, `madvise=233`, `prlimit64=261`, `getrandom=278`, `statx=291`).
   * Implements `comptime`-checked AArch64 `struct stat` (128 bytes: `st_mode@16`, `st_size@48`) and `struct utsname` (390 bytes, `machine="aarch64"`).
2. **ELF Loader (`src/arch/aarch64/elf_loader.zig`):**
   * Loads static `EM_AARCH64 (183)` ELFs compiled via `zig cc -target aarch64-linux-musl -static -Os -s` from embedded SVR4 `newc` CPIO initramfs with a 16-byte aligned EL0 stack (`0x17F8_0000..0x17F9_0000`) and full `auxv`.
3. **Clean QEMU Exit:**
   * Terminates via Arm Semihosting `SYS_EXIT (0x18)` (`ADP_Stopped_ApplicationExit = 0x20026`, `hlt #0xF000`) with PSCI `SYSTEM_OFF (0x8400_0008)` (`hvc #0`) fallback.

