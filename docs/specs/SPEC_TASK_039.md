# Implementation Specification: TASK-039 -- Architecture HAL Extraction (src/arch/hal.zig)

> **Milestone:** `TASK-039` (Stage F -- Real-World Alpine/musl Parity & AArch64 Multi-Arch HAL)
> **Status:** ACTIVE SPECIFICATION

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms (`callconv(.c)`, `callconv(.naked)`, `std.debug.FullPanic`, typed asm clobbers `.{ .memory = true }`), pure 7-bit ASCII, LF line endings, and zero prebuilt binaries in the repository.

---

## 1. Zig Idiom Cheat Sheet

All new modules (`src/arch/hal.zig`, `src/arch/x86_64/mod.zig`, `src/arch/aarch64/mod.zig`) and refactored callers follow `docs/architecture/PHASE2_ARCHITECTURE.md` Section 3.2 (Zig `0.17.1`).

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-039`
* **Title:** Architecture HAL Extraction (`src/arch/hal.zig`)
* **Subsystem:** `arch` / `hal` (with Layer 1 encapsulation across `main`, `mm`, `proc`, `drivers`, `fs`, `sync`, `crypto`, `debug`, `syscall`, `personality`, `uapi`)
* **Target Files to Create/Modify:**
  * `docs/architecture/HAL_AARCH64.md` (Create)
  * `docs/architecture/BOOT_FLOW.md` (Modify)
  * `docs/specs/SPEC_TASK_039.md` (Create)
  * `src/arch/hal.zig` (Create)
  * `src/arch/x86_64/mod.zig` (Create)
  * `src/arch/aarch64/mod.zig` (Create)
  * `build.zig` (Modify: add `-Darch=x86_64|aarch64` option)
  * `src/main.zig` (Modify: use `hal`, add `TASK_039`, compile-time backend checks)
  * `src/host_tests.zig` (Modify: use `hal`, add `TASK-039` multi-arch HAL contract test)
  * Kernel Layer 2/3 & driver modules importing `arch/x86_64/*` or using raw inline `asm` (`src/sync/spinlock.zig`, `src/mm/{dma,fault,tlb,uaccess,vmm}.zig`, `src/crypto/chacha20.zig`, `src/debug/unwind.zig`, `src/fs/{procfs,sysfs}.zig`, `src/proc/{sched,signal,task}.zig`, `src/syscall/{dispatch,profiler,strace}.zig`, `src/uapi/linux.zig`, `src/personality/linux/*.zig`, `src/net/netstack.zig`, `src/drivers/{pci,serial,timer,tty,virtio_blk,virtio_fs,virtio_net,virtio_pci}.zig`) (Modify)
  * `scripts/check_hal_boundary.py` (Create: automated HAL import & raw-asm boundary auditor)
  * `scripts/verify_qemu.sh` (Modify: run `check_hal_boundary.py` + `TASK-039` verification case)
* **Read-Only Reference Files:**
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `docs/ROADMAP_PHASE2.md`
  * `src/arch/x86_64/{io,gdt,idt,percpu,apic,cpu_sec,syscall,extable}.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * [docs/architecture/HAL_AARCH64.md](../architecture/HAL_AARCH64.md) (Created: defines `src/arch/hal.zig` Framekernel Layer 1 TCB boundary, compile-time contract, `/proc/hal`, `-Darch=x86_64|aarch64`, and `TASK-040` AArch64 QEMU `virt` port blueprint)
  * [docs/architecture/BOOT_FLOW.md](../architecture/BOOT_FLOW.md) (Updated: added Section 6 Multi-Arch HAL Boot Handoff)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures Software Developer's Manual (Vols. 1--4)
  * AMD64 Architecture Programmer's Manual (Vols. 1--2)
  * Arm Architecture Reference Manual for A-profile architecture (ARMv8-A)
  * Arm Generic Interrupt Controller Architecture Specification (GICv2)
  * Arm PrimeCell UART (PL011) Technical Reference Manual
  * Devicetree Specification v0.4
  * Zig `0.17.1` Language Reference & Build System Documentation
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and Python based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, or any external OS repository.

---

## 3. HAL Contract & `/proc/hal` Specification

### 3.1 Strict Isolation Contract

Every kernel source file outside `src/arch/` and `src/user/` MUST satisfy both invariants:
1. **No Direct ISA Backend Imports:** Must not import `arch/x86_64/*` or `arch/aarch64/*` directly; must access ISA facilities strictly via `arch/hal.zig` (`hal.cpu`, `hal.irq`, `hal.barrier`, `hal.mmu`, `hal.percpu`, `hal.syscall`, `hal.trap`, `hal.smp`, `hal.sec`, `hal.entropy`, `hal.time`, `hal.platform`, `hal.io_port`). Host tests validating x86_64-specific GDT/IDT/ExTable structs do so through `hal.x86_64.*`.
2. **No Raw Inline Assembly Outside `src/arch/`:** Zero `asm volatile` / `asm (` outside `src/arch/` and freestanding `src/user/` test ELFs.

### 3.2 Boot & Procfs Telemetry (`/proc/hal`)

* On kernel boot for `TASK-039`+, `src/main.zig` logs:
  `[TINUX_HAL] Architecture HAL initialized (arch=x86_64, cpus=<N>, page_size=4096, irq=lapic+ioapic)`
* `src/fs/procfs.zig` registers `/proc/hal` (`0444`) formatted by `hal.formatProcHal`:
  ```text
  arch: x86_64
  page_size: 4096
  irq_controller: lapic+ioapic
  online_cpus: <N>
  max_cpus: 8
  hal_contract: v1
  ```

---

## 4. Exact Data Structures & Backend Parity Types

```zig
pub const Arch = enum {
    x86_64,
    aarch64,
};

pub const BootInfo = struct {
    arch: Arch = current_arch,
    cmdline_phys: usize = 0,
    dtb_phys: usize = 0,
    ram_base: usize = 0,
    ram_size: usize = 0,
};
```

In `src/arch/aarch64/mod.zig`, `SyscallFrame` and `TrapFrame` share a 288-byte `extern struct` layout (`x: [31]u64`, `sp_el0: u64`, `elr_el1: u64`, `spsr_el1: u64`, `esr_el1: u64`, `_pad: u64 = 0`) verified by `comptime` assertions (`@sizeOf == 288`, `@offsetOf(elr_el1) == 256`, `@offsetOf(spsr_el1) == 264`), and `CpuLocal` preserves cache-line alignment (`@alignOf == 64`, `@sizeOf == 192`).

---

## 5. Verification Gates & Acceptance Criteria

1. **Tier 0 Guardrails:**
   * `python scripts/check_hal_boundary.py` exits `0` with zero direct `arch/*` imports and zero raw inline `asm` outside `src/arch/` (excluding `src/user/`).
   * `bash scripts/check_specs.sh`, `python scripts/check_ascii_integrity.py`, `python scripts/check_license_guardrails.py`, `python tools/gen_syscall_matrix.py --check` all pass.
2. **Tier 1 Host Unit Tests:**
   * `zig build test --summary all` passes all tests (including `task-039 multi-arch HAL contract parity (x86_64 & aarch64)`) with zero memory leaks.
3. **Tier 2 QEMU Verification (`TASK-039`):**
   * `bash scripts/verify_qemu.sh TASK-039 60` passes (exit code `33`, `[TINUX_HAL] Architecture HAL initialized`, `/proc/hal`, SMP `smp_sched_test`, `security_hardening_test`, `musl_cli_suite`, `dyn_inspect`, `[TINUX_HAL39_DONE]`, `[TINUX_TEST] PASS: TASK-039`).
4. **Full Cumulative x86_64 Regression:**
   * Every prior Phase 1 & Phase 2 QEMU milestone continues to pass unchanged behind `src/arch/hal.zig`.
