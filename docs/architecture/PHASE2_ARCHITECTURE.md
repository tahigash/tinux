# Tinux Phase 2 Master Architecture Specification

> **Purpose:**
> Authoritative architectural design document for Tinux Phase 2 (`TASK-021` .. `TASK-040`), defining the Framekernel Trusted Computing Base (TCB), Linux ABI personality boundary, Zig `0.17.1` build/idiom standards, subsystem contracts, hybrid verification model, and normative public specification registry.

---

## 1. Purpose, Scope, and Design Document Registry

This document bridges Tinux's Phase 1 baseline (`TASK-001` .. `TASK-020`) and Phase 2 practical microVM expansion (`TASK-021` .. `TASK-040`, see [ROADMAP_PHASE2.md](../ROADMAP_PHASE2.md)).

### Existing Phase 1 Architecture Documents (Maintained & Updated in Phase 2)

| Document | Scope | Phase 2 Updates |
| :--- | :--- | :--- |
| [BOOT_FLOW.md](BOOT_FLOW.md) | Xen PVH boot & 32->64-bit transition | Multi-arch `hal.zig` handoff (`TASK-039`) |
| [INTERRUPT_MAP.md](INTERRUPT_MAP.md) | IDT vectors, `TrapFrame`, PIC/APIC | `#PF` CoW/`SIGSEGV` (`TASK-023`), IOAPIC & APIC timer (`TASK-025`) |
| [PAGE_TABLE_LAYOUT.md](PAGE_TABLE_LAYOUT.md) | 4-level paging & address layout | Higher-half `HHDM` + VMA + CoW (`TASK-023`), SMEP/SMAP/W^X (`TASK-034`) |
| [SYSCALL_ABI.md](SYSCALL_ABI.md) | System V AMD64 syscall ABI | Modular personality split (`TASK-022`), `eventfd`/`timerfd`/`signalfd` (`TASK-027`) |
| [VFS_SPECIFICATION.md](VFS_SPECIFICATION.md) | VFS nodes, CPIO, `/proc`, `tarfs` | Polymorphic VTable & dynamic tables (`TASK-024`), `virtio-fs` (`TASK-030`), PTY/`/sys` (`TASK-037`) |

### Planned Phase 2 Subsystem Design Documents

| Document | Introducing Task | Scope |
| :--- | :---: | :--- |
| `docs/architecture/SMP_SCHEDULER.md` | `TASK-025` | Per-CPU `GS_BASE`, spinlock hierarchy, APIC timer, SMP runqueues, IPIs, TLB shootdown |
| `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` | `TASK-028` | VirtIO 1.0 modern PCI transport, block cache, original `ext2`, FUSE-over-virtqueue `virtio-fs` |
| `docs/architecture/NETWORK_TCP_STACK.md` | `TASK-031` | IRQ-driven VirtIO-Net, routing, DHCPv4, original RFC 9293 TCP FSM, unified BSD sockets |
| `docs/architecture/SECURITY_DOMAINS.md` | `TASK-034` | SMEP/SMAP/`uaccess` fixups, capability bitsets, UTS/PID/Mount namespaces, syscall policy |
| `docs/architecture/ASYNC_IO_OBSERVABILITY.md` | `TASK-036` | `io_uring` SQ/CQ rings, frame-pointer/DWARF unwinder, per-CPU syscall profiler |
| `docs/architecture/HAL_AARCH64.md` | `TASK-039` | `src/arch/hal.zig` contract and QEMU `virt` AArch64 (EL1, PL011, GICv2, VirtIO-MMIO) |

---

## 2. Layered Kernel Architecture (Framekernel TCB + Linux Personality)

Inspired conceptually by Asterinas (minimal audited unsafe TCB) and Ginux (Linux ABI separated as an interchangeable personality over core kernel primitives), Phase 2 reorganizes Tinux into three strictly bounded layers:

```text
+-----------------------------------------------------------------------------+
|                    USER SPACE (Ring 3 / EL0 -- Unmodified ELF)              |
|     Static & Dynamic musl Binaries  |  Isolated Security Domains            |
+-----------------------------------------------------------------------------+
                                      |
                        SYSCALL (x86_64) / SVC (AArch64)
                                      v
+-----------------------------------------------------------------------------+
| LAYER 3: LINUX ABI PERSONALITY  (src/uapi/linux.zig, src/uapi/errno.zig,    |
|                                  src/personality/linux/ + thin dispatch.zig)|
|  - Modular syscall handlers: sys_fs, sys_mm, sys_proc, sys_ipc, sys_net,    |
|    sys_time (plus sys_sec in TASK-035); labeled switch + @branchHint       |
|  - Extern ABI structs with comptime @sizeOf/@offsetOf parity checks         |
|  - Syscall policy filter & domain mediation                                 |
+-----------------------------------------------------------------------------+
                                      |
                         Typed Zig Core Interfaces
                                      v
+-----------------------------------------------------------------------------+
| LAYER 2: SAFE CORE SUBSYSTEMS  (Host-Testable via `zig build test`)         |
|  - mm:     VMA interval tree, CoW policy, slab/unmanaged allocators         |
|  - proc:   SMP runqueues, task lifecycle, futex hash, signals               |
|  - fs:     Polymorphic VfsOps/FileOps, VFS cache, ext2, virtio-fs, pipe     |
|  - net:    ARP, IPv4, ICMP, UDP, RFC 9293 TCP FSM, DHCPv4, DNS, sockets     |
|  - sec:    Capability sets, namespace contexts, ChaCha20 CSPRNG             |
|  - io:     Explicit-buffer stream vtables & io_uring ring state             |
+-----------------------------------------------------------------------------+
                                      |
                    Audited Hardware & Memory TCB Boundary
                                      v
+-----------------------------------------------------------------------------+
| LAYER 1: AUDITED TCB  (src/arch/hal.zig, src/arch/<isa>/, src/mm/uaccess.zig|
|                        src/mm/frame.zig, src/drivers/* DMA rings)           |
|  - Inline assembly (`io.readTsc`/`cpuRelax`), MSR/SPR writes, MMU walks     |
|  - Copy-to/from-user (`uaccess`) with SMAP toggle & fault fixup table       |
|  - Physical frame ownership/refcounts & cache-coherent DMA ring descriptors |
+-----------------------------------------------------------------------------+
```

### Boundary Rules

1. **No Raw `asm` Outside Layer 1:** Subsystems in Layer 2 and Layer 3 call Layer 1 functions (`arch/x86_64/io.zig` helpers such as `readTsc()` and `cpuRelax()`, `hal.*`, `uaccess.*`, `frame.*`) rather than issuing inline assembly (`rdtsc`, `pause`) in `src/syscall/` or `src/personality/`, or performing raw `@ptrFromInt` user dereferences.
2. **Checked User Memory Access (`src/mm/uaccess.zig`):** All userland reads/writes go through `uaccess.copyFromUser`, `uaccess.copyToUser`, `uaccess.copyToUserIn`, `uaccess.readStruct`, `uaccess.writeStruct`, `uaccess.writeStructIn`, and `uaccess.copyCString`. Kernel code outside `uaccess` and `vmm` must never directly dereference user-supplied pointers. See [SYSCALL_ABI.md](SYSCALL_ABI.md) for the complete `TASK-022` `uaccess` TCB and Linux personality contract.
3. **Host-Testable Core:** Layer 2 and Layer 3 UAPI definitions accept injected `std.mem.Allocator` and explicit page/hardware callbacks so their logic and ABI layout parity run directly under `zig build test` on the development host.

---

## 3. Zig `0.17.1` Engineering Standards & Build Graph Design

### 3.1 Configurer / Maker-Safe `build.zig` (`TASK-021`)

Zig `0.17.0`+ enforces strict separation between the configuration phase (`configurer`) and artifact generation (`maker`), flagging configure-time side effects that poison the build cache.

1. **No Configure-Time Working Tree Writes:** Remove `ensureTaskConfig`, `ensureInitramfsFallback`, and `ensureInitTestFallback` filesystem mutations from `build.zig`.
2. **Module Graph (`std.Build.Module`):** Construct artifacts using `b.createModule(.{ .root_source_file = ..., .target = ..., .optimize = ... })` passed via `.root_module` (removing legacy `.root_source_file` directly on `b.addExecutable`). Set `.use_llvm = true, .use_lld = true` on the freestanding kernel executable so GNU `linker.ld` symbols (`__kernel_end`, `.note.Xen`) link cleanly in `Debug`, while keeping `host_tests` on the fast native backend.
3. **Compile-Time Configuration (`b.addOptions`):** Expose `-Dtask=TASK-0XX` and `-Darch=x86_64|aarch64` via `b.addOptions()` (`const opts = b.addOptions(); opts.addOption(...)`), attached with `root_module.addOptions("task_config", opts)`.
4. **Generated Fallback Artifacts (`b.addWriteFiles`):** When `initramfs.cpio` or `init_test.elf` are not supplied via `-Dinitramfs=...` / `-Dinit_test=...`, generate minimal valid empty archives/ELF headers via `b.addWriteFiles()` returning `std.Build.LazyPath`, mounted via `root_module.addAnonymousImport(...)`.
5. **Standard Build Steps:**
   * `zig build` (`install`): builds the freestanding kernel ELF.
   * `zig build test`: runs native host unit tests for Layer 2 & Layer 3 modules (ABI assertions, ELF64, CPIO/USTAR/ext2 parsers, VMM/VMA math, TCP state machine).
   * `zig build check`: optional build verification step compiling kernel configurations cleanly.

### 3.2 Required Zig `0.17.1` Freestanding Idioms

| Construct | Legacy `0.13.0` Pattern (Removed) | Required `0.17.1` Pattern |
| :--- | :--- | :--- |
| Calling conventions | `callconv(.C)`, `callconv(.Naked)` | `callconv(.c)`, `callconv(.naked)` |
| Kernel panic handler | `pub fn panic(msg, trace, ret) noreturn` | `pub const panic = std.debug.FullPanic(panicFn);` |
| Inline asm clobbers | `::: "memory"`, `::: "rcx", "r11"` | `::: .{ .memory = true }`, `::: .{ .rcx = true, .r11 = true }` |
| Allocator `VTable` | `@hasField(..., "remap")` compat bridge | Native `std.mem.Alignment` + `.remap` in `VTable` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` / `std.AutoHashMapUnmanaged` |
| State-machine loop | `while (true) switch (state) { ... }` | Labeled `sw: switch (state) { ... continue :sw next; }` |
| Cold/hot branch hints | `@setCold(true)` | `@branchHint(.cold)` / `@branchHint(.likely)` |
| Streaming I/O | `std.io.GenericWriter` / `getStdOut` | Explicit caller-buffered `std.Io.Writer` / `std.Io.Reader` style |

---

## 4. Subsystem Architectural Contracts

### 4.1 Memory Subsystem (`TASK-023`, `TASK-034`)

* **Dynamic PMM & Frame Metadata:** Parse PVH memory map (or DTB `/memory` on AArch64) instead of hardcoding 128 MiB. Maintain a per-frame metadata array storing reference counts (`refcount: u32`) and frame flags for safe Copy-on-Write sharing.
* **Canonical Higher-Half Direct Map (HHDM):** Kernel text/data reside at `0xFFFF_FFFF_8000_0000+`; all physical RAM maps linearly via `HHDM_BASE` (`0xFFFF_8880_0000_0000`). Lower half (`0x0000_0000_0000_0000` .. `0x0000_7FFF_FFFF_FFFF`) belongs exclusively to user processes.
* **VMA + CoW + Demand Paging:** Track per-`AddressSpace` Virtual Memory Areas (`VmArea`: `[start, end)`, `prot`, `flags`, `backing`, `offset`). `fork` marks writable private PTEs read-only with a `PTE_COW` software bit and increments frame `refcount`; `#PF` resolves CoW copies, anonymous zero-fill demand pages, or delivers `SIGSEGV` when invalid.

### 4.2 SMP Scheduler & Locking (`TASK-025`, `TASK-026`)

* **Per-CPU Context:** `x86_64` stores `*CpuLocal` in `MSR_GS_BASE` (swapped via `swapgs` on Ring 3 <-> Ring 0 transitions); `aarch64` uses `TPIDR_EL1`.
* **Lock Ordering Hierarchy:** `task_table_lock -> mm_lock -> vfs_lock -> inode_lock -> pipe_or_sock_lock -> runqueue_lock -> pmm_lock -> console_lock`. Interrupt-safe ticket spinlocks (`IrqSpinLock`) save and disable local interrupts while held.
* **Preemption & TLB Shootdown:** Local APIC timer (or ARM Generic Timer) drives fixed-quantum preemption. Cross-CPU `munmap`/`mprotect`/CoW updates issue TLB shootdown IPIs and wait on per-CPU acknowledgement counters.

### 4.3 Polymorphic VFS, `ext2`, and `virtio-fs` (`TASK-024`, `TASK-028` .. `TASK-030`)

* **VTable Interfaces:** Separate `Mount`, `Inode`, `Dentry`, and `OpenFile` (`VfsOps` + `FileOps` using explicit caller-provided byte slices inspired by `std.Io`), supporting dynamic capacity via kernel slab/unmanaged storage (`MAX_TASKS = 16`, `MAX_VFS_NODES = 128`, `MAX_FILE_SIZE = 64 KiB` removed).
* **Storage Backends:**
  1. `initramfs` / `tmpfs` (dynamic page-backed files).
  2. `procfs` / `sysfs` / `devfs` (`/dev/ptmx`, `/dev/pts`, ChaCha20 `/dev/urandom`).
  3. Original read/write `ext2` over VirtIO 1.0 Block + LRU block buffer cache.
  4. Unikraft-inspired `virtio-fs` implementing FUSE wire messages over VirtIO request queues.

### 4.4 Real External Networking (`TASK-031` .. `TASK-033`)

* **Event-Driven Data Path:** IRQ-driven VirtIO-Net RX/TX rings feeding fixed-size packet buffers (`PktBuf`).
* **Original TCP/IPv4 Stack:** ARP cache, IPv4 routing table, DHCPv4 client (RFC 2131), UDP, ICMP, and original RFC 9293 TCP finite-state machine (3-way handshake, sequence/ACK tracking, sliding window, RTO retransmission, congestion window, `FIN`/`RST` teardown), integrated directly with `epoll` and `poll` waitqueues.

### 4.5 Security Domains & Multi-Arch HAL (`TASK-034` .. `TASK-040`)

* **Hardware & Domain Hardening:** Enforce `CR0.WP`, `SMEP`, `SMAP`, W^X `NX`, kernel stack guard pages, Linux capability bitsets, UTS/PID/Mount namespace isolation, and per-domain syscall policy rules.
* **Multi-Arch HAL (`src/arch/hal.zig`):** Compile-time architecture backend selection (`@import("builtin").cpu.arch` -> `x86_64` or `aarch64`) exposing uniform boot info, serial console, page-table ops, timer, IRQ controller, `uaccess`, IPIs, and context switch primitives.

---

## 5. Hybrid Verification Model & CI Gates

| Tier | Command / Trigger | Artifacts Committed | Purpose |
| :--- | :--- | :--- | :--- |
| **Tier 0** | `check_license_guardrails.py`, `check_ascii_integrity.py`, `check_specs.sh` | None | Zero binaries, zero GPL/external code, 7-bit ASCII, Design-Doc-First gate |
| **Tier 1** | `zig build test` | None | Sub-second host unit tests for pure Zig subsystems & ABI layouts |
| **Tier 2** | `scripts/verify_qemu.sh` / `scripts/run_regression.sh` | None (builds in `.cache/` or `/tmp/`) | QEMU boot & adversarial challengers using `zig build-exe` & `zig cc (*-linux-musl)` |
| **Tier 3** | `scripts/verify_alpine_ephemeral.sh` (opt-in, `TASK-038`) | None (strictly `/tmp/`, wiped on exit) | Unmodified Alpine minirootfs end-to-end compatibility check |

### 5.1 Hybrid Unmodified Musl/Alpine Workload Verification & Syscall Matrix Contract (TASK-038)

To prove real-world Linux ABI parity with unmodified upstream musl and Alpine userland without storing any prebuilt binary artifacts or GPL components in the repository:

1. **Tier 2 Permanent CI Musl Workloads (`scripts/verify_qemu.sh TASK-038`):**
   * Source-only C test suites ([musl_cli_suite.c](../../src/user/musl_cli_suite.c) and [musl_http_tool.c](../../src/user/musl_http_tool.c)) are compiled at test runtime into `.cache/initramfs_root/bin/` via `zig cc -target x86_64-linux-musl -static -Os -s`, linking genuine upstream musl `libc.a` (`stdio`, `mallocng`, `pthread`, BSD sockets, `statx`, `statfs`, `select`, `sigaltstack`, `tgkill`, `prlimit64`, `sysinfo`, `getrandom`, `/dev/ptmx`, `/sys`).
2. **Tier 3 Ephemeral Alpine Minirootfs Harness (`scripts/verify_alpine_ephemeral.sh`):**
   * An opt-in runner downloads an official Alpine Linux `x86_64` minirootfs tarball strictly into `/tmp/tinux_alpine_XXXXXX`, converts `.tar.gz` entries directly into an SVR4 `newc` CPIO initramfs via `tools/cpio_writer.py --from-tar-gz --trim-alpine` (preserving POSIX `S_IFLNK` symlinks on Windows/Linux without host NTFS symlink creation), and overlays runtime-compiled dynamic musl ELF artifacts (`libtinux_dyn.so` + `alpine_dyn_test` built with `zig cc -target x86_64-linux-musl -fPIE -pie`).
   * Boots Tinux in QEMU against unmodified Alpine `/bin/sh` (`ld-musl-x86_64.so.1` + dynamic BusyBox) and deletes all `/tmp/tinux_alpine_*` temporary files unconditionally on `EXIT`.
3. **Automated Syscall Compatibility Matrix (`tools/gen_syscall_matrix.py`, `docs/SYSCALL_MATRIX.md`):**
   * `tools/gen_syscall_matrix.py` parses `src/uapi/linux.zig` and `src/personality/linux/mod.zig` to keep [SYSCALL_MATRIX.md](../SYSCALL_MATRIX.md) synchronized with kernel dispatch (`--write` / `--check`).
4. **Kernel Parity Invariants (`TASK-038`):**
   * **High-Loaded ELF Stack Growth (`src/mm/fault.zig`):** Downward user stack growth checks `brk_current` collision only when `space.brk_start < stack_vma.start`, allowing `zig cc` static binaries mapped at `0x0100_0000` (above `USER_STACK_BOTTOM`) to grow their stacks freely within `[USER_STACK_LIMIT, USER_STACK_BOTTOM)`.
   * **Dynamic Linker & VMA Capacity (`src/mm/vma.zig`, `src/proc/elf.zig`):** `MAX_VMAS = 128` accommodates multi-DSO musl mappings; `elf.zig` follows symlinks for `PT_INTERP`, emits `AT_CLKTCK = 100` and `AT_EXECFN`, and seeds `AT_RANDOM` from ChaCha20 CSPRNG when initialized.
   * **VFS Symlink Resolution (`src/fs/vfs.zig`):** `lookupFollowSymlinks` resolves both intermediate directory symlinks and leaf symlinks (bounded at 8 hops -> `-ELOOP`), used across `open`/`stat`/`execve`/`elf`/PID-1 init lookup.
   * **Musl/BusyBox Syscall Completeness:** Full implementations for `select`/`pselect6`, `madvise` (`MADV_DONTNEED` resetting private anon pages), `sendmsg`/`recvmsg`, `fchdir`, `chmod`/`fchmod`/`fchmodat`, `chown`/`fchown`/`lchown`/`fchownat`, `umask`, `sysinfo` (112-byte kernel ABI layout), `getsid`, `sigaltstack`, `statfs`/`fstatfs`, `tkill`/`tgkill`, `statx` (256-byte UAPI layout), real `prlimit64` reporting, `readv`/`writev` blocking semantics, and expanded `execve` argv/envp capacity (64 entries, 8 KiB string pool).

---

## 6. Normative Public Specification Registry & Originality Provenance

All Phase 2 implementations MUST derive exclusively from the following public technical specifications, without copying code from Linux, GNU, BusyBox, or any third-party OS repository:

| Domain | Normative Public Specifications |
| :--- | :--- |
| **Toolchain & Language** | Zig `0.17.1` Language Reference & Build System Documentation |
| **CPU & Hardware (`x86_64`)** | Intel 64 and IA-32 Architectures SDM (Vols. 1--4), AMD64 Architecture Programmer's Manual, PCI Local Bus Spec 3.0, 16550A UART Datasheet |
| **CPU & Hardware (`aarch64`)** | Arm Architecture Reference Manual (ARMv8-A), Arm GICv2 Architecture Spec, Arm PL011 UART TRM, Devicetree Spec v0.4 |
| **Boot & Binary Formats** | Xen PVH Boot Specification (`XEN_ELFNOTE_PHYS32_ENTRY`), System V AMD64 ABI, ELF for the Arm 64-bit Architecture (`AArch64`), DWARF v4/v5 |
| **Virtual Devices & Storage** | OASIS Virtual I/O Device (VirtIO) Spec v1.2, Second Extended Filesystem (`ext2`) Disk Format Spec, FUSE Wire Protocol Spec |
| **OS & Syscall Interface** | POSIX.1-2024 (IEEE Std 1003.1), Linux x86_64 / aarch64 System Call ABI & `man-pages` behavioral contracts |
| **Networking & Crypto** | IETF RFC 791 (IPv4), RFC 792 (ICMP), RFC 826 (ARP), RFC 768 (UDP), RFC 1035 (DNS), RFC 2131 (DHCPv4), RFC 9293 (TCP), RFC 8439 (ChaCha20) |
