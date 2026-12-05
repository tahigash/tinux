# Tinux Phase 2 Development Roadmap (TASK-021 .. TASK-040)

> **Document Status:** ACTIVE ROADMAP
> **Baseline:** Phase 1 Complete (`TASK-001` .. `TASK-020`, Zig `0.13.0`)
> **Target Toolchain:** Zig `0.17.1` (migrated in `TASK-021`)
> **Target Architectures:** `x86_64` (primary), `aarch64` (QEMU `virt`, added in `TASK-039` .. `TASK-040`)
> **License:** Dual-licensed under `MIT OR Apache-2.0`

---

## 1. Executive Vision

Phase 1 (`TASK-001` .. `TASK-020`) proved that an independent, from-scratch x86_64 kernel written in Zig can boot via Xen PVH, manage 4-level page tables, execute unmodified static and dynamic Linux ELF binaries (`ld-musl-x86_64.so.1`), support `fork`/`clone`/`futex`/`epoll`, drive VirtIO-Block and VirtIO-Net, deliver POSIX signals, resolve DNS over UDP, and bring up a second core via INIT-SIPI-SIPI.

Phase 2 (`TASK-021` .. `TASK-040`) transforms Tinux from a 20-milestone proof of concept into a **practical, Linux ABI-compatible microVM kernel** capable of running unmodified Alpine/musl real-world workloads across multi-core `x86_64` and `aarch64`, while preserving strict clean-sheet originality and permissive `MIT OR Apache-2.0` licensing.

---

## 2. Technical Inspirations (Architectural Only -- Zero Code Reuse)

> **Originality Boundary Statement:**
> Every project and toolchain milestone listed below serves strictly as **conceptual and architectural inspiration**. Zero source code, header definitions, comments, or copyrighted implementations may be copied, transcribed, or adapted from Linux, GNU, BusyBox, Ginux, Asterinas, Unikraft, Kerla, DragonOS, Starnix, gVisor, or any other repository. Every Tinux subsystem is designed and written completely from scratch in Zig from normative public specifications (POSIX.1, Linux man-pages & ABI contracts, RFCs, Intel SDM, ARMv8-A ARM, OASIS VirtIO, Ext2 disk specification, and FUSE wire protocol).

### 2.1 Zig Language & Toolchain Evolution (`0.14` -> `0.17.1`)

Tinux currently compiles on Zig `0.13.0`. Updating to **Zig `0.17.1`** unlocks modern build ergonomics, safety semantics, and freestanding performance patterns:

1. **Configurer / Maker Split & Cache-Safe `build.zig` (`0.17.0`+):**
   * The Zig 0.17 build runner separates configuration from execution (`configurer` vs `maker`) to prevent cache poisoning and accelerate incremental rebuilds (`zig build` + native ELF `-fincremental` + Build Server Protocol (BSP) IDE integration).
   * Eliminates `build.zig` working-tree side effects (such as mutating `.cache/` at configure time) in favor of explicit `b.createModule(...)`, `b.addOptions()`, and `b.addWriteFiles()` lazy paths.
2. **Explicit-Buffer I/O Interface Pattern (`std.Io` / "Writergate", `0.15` .. `0.16`):**
   * `std.Io` treats I/O capabilities as explicit injected dependencies (analogous to `std.mem.Allocator`) with caller-owned upstream buffers above non-generic vtables.
   * Inspires Tinux's VFS `FileOps`, TTY, Pipe, Socket, and VirtIO stream interfaces, enabling deterministic host unit testing (`zig build test`) without mocking hidden global state.
3. **Unmanaged Kernel Containers (`0.14`+):**
   * `std.ArrayListUnmanaged` and `std.AutoHashMapUnmanaged` eliminate embedded allocator pointers inside kernel structs, reducing memory footprint and clarifying lock ownership.
4. **Labeled `switch` & `@branchHint` (`0.14`+):**
   * Labeled `switch` (`sw: switch (state) { ... continue :sw next; }`) streamlines state-machine dispatch (TCP/IP RFC 9293, ELF/DWARF decoding, VirtIO ring processing) without loop boilerplate.
   * `@branchHint(.likely)` / `@branchHint(.cold)` replaces `@setCold`, guiding code layout on fast-path syscall entry vs panic/fault handlers.
5. **Language Strictness & Breaking-Change Hygiene (`0.14` .. `0.17.1`):**
   * Lowercase calling conventions (`callconv(.c)`, `callconv(.naked)`).
   * Namespace panic hook (`pub const panic = std.debug.FullPanic(...)`).
   * Typed inline assembly clobbers (`::: .{ .memory = true }`, `::: .{ .rcx = true, .r11 = true }`).
   * `std.mem.Alignment` + `Allocator.VTable.remap`.
   * Strict `@bitCast` rules on arrays/vectors and removal of legacy `@import("builtin")` / `@cImport` assumptions.

### 2.2 Comparative Linux-ABI Kernel Derivatives

| Reference Project | Architectural Idea Adopted in Tinux (Concept Only) | How Tinux Adapts It in Original Zig |
| :--- | :--- | :--- |
| **Asterinas** | **Framekernel architecture:** isolate unsafe hardware/MMU/`uaccess` operations inside a minimal audited Trusted Computing Base (TCB). | Confine raw `asm`, MMIO pointers, page-table walks, and user-pointer copies to `src/arch/` and `src/mm/uaccess.zig`; keep VFS/FS/net/scheduler testable on host. |
| **Ginux** | **Linux as a Personality + Security Domains:** separate core kernel primitives from the Linux ABI layer and constrain workloads via explicit domains and syscall mediation. | Extract `src/personality/linux/` (modular `sys_*.zig` handlers + `uapi`) from core `mm`/`proc`/`vfs`; add capability bitsets, basic namespaces, and syscall policy filters. |
| **Unikraft** | **MicroVM focus + `virtio-fs`:** fast microVM boot, modern VirtIO 1.0 transport, and FUSE-over-virtqueue host directory sharing. | Upgrade VirtIO PCI drivers to VirtIO 1.0 modern capabilities + IRQ-driven queues, and implement an original `virtio-fs` driver for zero-disk-image host sharing. |
| **Kerla / DragonOS** | **Practical Linux binary parity:** dynamic musl execution, real TCP/IP, `ext2` persistence, and explicit syscall compatibility tracking. | Replace fixed RAM-only tarfs/loopback constraints with dynamic `ext2`, full RFC 9293 TCP, and an automated syscall compatibility & workload verification matrix. |
| **gVisor / Starnix** | **Hardened user boundary & rich FD multiplexing:** CoW safety, `eventfd`/`timerfd`/`signalfd`, and PTY parity for real runtimes. | Implement VMA-backed Copy-on-Write with page refcounts, SMEP/SMAP/`uaccess` fixups, PTYs (`/dev/ptmx`, `/dev/pts`), and full `epoll` integration. |

---

## 3. Phase 1 Limitations Addressed by Phase 2

1. **Toolchain & Build Purity:** Locked on Zig `0.13.0`; `build.zig` writes directly into `.cache/` during configure; no `zig build test` host unit-test runner; `REGRESSION_REPORT.md` stale at `TASK-014`.
2. **Monolithic Syscall Dispatcher:** `src/syscall/dispatch.zig` exceeds 3,100 lines, coupling Linux ABI translation tightly with internal kernel data structures.
3. **Hard-Coded Capacity Ceilings:** `MAX_TASKS = 16`, `MAX_VFS_NODES = 128`, `MAX_FILE_SIZE = 64 KiB`, and a fixed 128 MiB PMM bitmap limit real applications.
4. **Memory Model Shortcuts:** Compact 1 GiB lower-half identity mapping (`PAGE_TABLE_LAYOUT.md` higher-half HHDM not yet realized), eager physical frame copying on `fork`, no demand paging, and immediate QEMU abort on `#PF`.
5. **Single-Core Execution:** `TASK-020` boots AP1 via INIT-SIPI-SIPI into an idle `hlt` loop; there is no per-CPU `GS_BASE`, APIC timer preemption, spinlock hierarchy, SMP runqueue, or TLB shootdown.
6. **Storage & Network Gaps:** VirtIO legacy PCI polling only; USTAR `tarfs` cannot perform normal persistent read/write POSIX FS operations; networking supports UDP/ICMP and loopback TCP, not external RFC 9293 TCP/IPv4 or DHCP.
7. **Single Architecture:** Hardwired to x86_64 without an abstract Hardware Abstraction Layer (`hal.zig`).

---

## 4. 20-Stage Phase 2 Roadmap (`TASK-021` .. `TASK-040`)

Phase 2 follows the same 20-milestone discipline as Phase 1, organized into six progressive stages (**Stages A .. F**). Every task requires an approved architecture design document (created or updated before implementation) and automated verification.

### Summary Matrix

| Task ID | Stage | Subsystem | Design Document (Create / Update) | Core Deliverables | Primary Verification Gate |
| :--- | :---: | :--- | :--- | :--- | :--- |
| **`TASK-021`** | A | `build` / `ci` | `docs/architecture/PHASE2_ARCHITECTURE.md` (Create) | Zig `0.17.1` migration, configurer/maker-safe `build.zig`, `zig build test`, CI upgrade, refreshed `REGRESSION_REPORT.md` | Full 20-milestone Phase 1 regression PASS on Zig `0.17.1` |
| **`TASK-022`** | A | `personality` / `arch` | `docs/architecture/SYSCALL_ABI.md` (Update), `docs/architecture/PHASE2_ARCHITECTURE.md` | Framekernel `uaccess` TCB boundary; split `dispatch.zig` into `src/personality/linux/sys_*.zig` with labeled `switch` + `@branchHint` | Modular dispatch + host ABI layout tests + `verify_qemu.sh` |
| **`TASK-023`** | A | `mm` | `docs/architecture/PAGE_TABLE_LAYOUT.md` (Update), `docs/architecture/INTERRUPT_MAP.md` (Update) | Dynamic PMM (PVH memmap + frame refcounts), Canonical Higher-Half VMM (`HHDM`), VMA table, CoW `fork`, demand paging, `#PF` -> `SIGSEGV` | CoW `fork` memory-sharing & `#PF` fault-recovery tests |
| **`TASK-024`** | A | `fs` / `proc` | `docs/architecture/VFS_SPECIFICATION.md` (Update) | Polymorphic `VfsOps`/`FileOps`, `std.Io`-style explicit-buffer streaming, dynamic unmanaged Task & VFS tables (no `16`/`128`/`64 KiB` caps) | >32 tasks, >256 VFS nodes, >1 MiB files in QEMU & host tests |
| **`TASK-025`** | B | `arch` / `sched` | `docs/architecture/SMP_SCHEDULER.md` (Create), `docs/architecture/INTERRUPT_MAP.md` (Update) | Per-CPU data (`MSR_GS_BASE`/`swapgs`), ticket spinlocks + lock ordering, IOAPIC IRQ routing, Local APIC timer preemption | Preemptive multi-task switching without explicit yield |
| **`TASK-026`** | B | `proc/sched` | `docs/architecture/SMP_SCHEDULER.md` (Update) | Per-CPU runqueues, work balancing, IPI reschedule, cross-CPU TLB shootdown, real `sched_setaffinity` / `sched_getcpu` | Multi-core concurrent threads verified across CPU 0 & CPU 1 |
| **`TASK-027`** | B | `fs` / `ipc` | `docs/architecture/SYSCALL_ABI.md` (Update) | `eventfd2`, `timerfd_create`/`settime`/`gettime`, `signalfd4`, full `poll`/`ppoll`/`epoll` readiness hooks | Async event-loop challenger (`eventfd` + `timerfd` + `signalfd`) |
| **`TASK-028`** | C | `drivers/virtio` | `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Create) | Modern VirtIO 1.0 PCI transport (capability BARs, MSI/IOAPIC IRQ virtqueues, unified DMA descriptor allocator) | IRQ-driven VirtIO-Block R/W throughput & DMA stress test |
| **`TASK-029`** | C | `fs/ext2` | `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Update) | Original read/write `ext2` driver (superblock, block groups, inode/block bitmaps, indirect blocks, symlinks, `rename`/`fsync`, block cache) | Host `mke2fs`/image round-trip persistence across QEMU reboot |
| **`TASK-030`** | C | `fs/virtiofs` | `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Update), `docs/architecture/VFS_SPECIFICATION.md` (Update) | Unikraft-inspired `virtio-fs` driver implementing FUSE wire protocol over VirtIO queues for host directory sharing | Read/write shared host directory via `virtiofsd` in QEMU |
| **`TASK-031`** | D | `drivers/net` | `docs/architecture/NETWORK_TCP_STACK.md` (Create) | IRQ-driven VirtIO-Net RX/TX rings, zero-copy packet pool, IPv4 routing table, DHCPv4 client (RFC 2131) | Dynamic IP/gateway/DNS lease from QEMU SLIRP DHCP |
| **`TASK-032`** | D | `net/tcp` | `docs/architecture/NETWORK_TCP_STACK.md` (Update) | Original RFC 9293 TCP/IPv4 state machine (3-way handshake, sequence/ACK windows, retransmission timers, congestion control, FIN/RST) | Host-vs-QEMU TCP echo/transfer & packet-loss stress test |
| **`TASK-033`** | D | `net/socket` | `docs/architecture/NETWORK_TCP_STACK.md` (Update) | Unified BSD socket layer over TCP/UDP/UNIX (`epoll`, `SO_REUSEADDR`, non-blocking `connect`/`accept4`, `shutdown`, `getsockopt`) | Outbound HTTP/1.1 client & multi-conn server under QEMU |
| **`TASK-034`** | E | `security/mm` | `docs/architecture/SECURITY_DOMAINS.md` (Create), `docs/architecture/PAGE_TABLE_LAYOUT.md` (Update) | Hardware hardening: SMEP, SMAP, `CR0.WP`, W^X `NX`, exception-table `uaccess` fault recovery, kernel stack guard pages | Negative fault tests proving kernel rejects invalid user R/W/X |
| **`TASK-035`** | E | `security/domain` | `docs/architecture/SECURITY_DOMAINS.md` (Update) | Ginux/gVisor-inspired security domains: capability bitsets, UTS/PID/Mount namespaces, syscall allowlist/policy filter | Isolated domain container test blocking disallowed syscalls |
| **`TASK-036`** | E | `io` / `debug` | `docs/architecture/ASYNC_IO_OBSERVABILITY.md` (Create) | Core `io_uring` (`io_uring_setup`/`enter`/`register` for async R/W/poll) + frame-pointer/DWARF stack unwinder + per-CPU profiler | Async `io_uring` file/socket batch test & panic backtrace check |
| **`TASK-037`** | F | `drivers/tty` / `fs` | `docs/architecture/VFS_SPECIFICATION.md` (Update) | Pseudoterminals (`/dev/ptmx`, `/dev/pts/[n]`, `TIOCGPTN`/`TIOCSPTLCK`), `/dev/urandom` (ChaCha20 CSPRNG), minimal `/sys` | Interactive PTY parent-child shell session test |
| **`TASK-038`** | F | `compat/alpine` | `docs/architecture/PHASE2_ARCHITECTURE.md` (Update) | Hybrid musl/Alpine workload verification: `zig cc` dynamic musl HTTP/CLI suite + ephemeral `/tmp` Alpine minirootfs harness + syscall matrix | Unmodified dynamic musl utilities & Alpine `/bin/sh` pass |
| **`TASK-039`** | F | `arch/hal` | `docs/architecture/HAL_AARCH64.md` (Create), `docs/architecture/BOOT_FLOW.md` (Update) | Extract `src/arch/hal.zig` interface decoupling boot, MMU, interrupts, timers, syscall ABI, IPIs, and context switching | `x86_64` regression unchanged behind clean `hal.zig` boundary |
| **`TASK-040`** | F | `arch/aarch64` | `docs/architecture/HAL_AARCH64.md` (Update) | AArch64 QEMU `virt` port: EL1 boot, PL011 UART, GICv2, ARM Generic Timer, 4-level translation tables, VirtIO-MMIO, `SVC` syscall entry | Boot AArch64 kernel & execute `aarch64-linux-musl` userland |

---

## 5. Hybrid Source-Only & Ephemeral Alpine Verification Strategy

To achieve real-world Linux binary compatibility while strictly preserving Tinux's **zero-binary-artifact** and **zero-GPL-contamination** rules (`docs/LICENSE_GUARDRAILS.md`):

1. **Tier 0 -- Repository Guardrails (Every Commit & PR):**
   * `python scripts/check_license_guardrails.py` (blocks `.elf`, `.cpio`, `.tar`, `.img`, `busybox`, and binary magic headers).
   * `python scripts/check_ascii_integrity.py` (enforces 7-bit ASCII across `.zig`, `.md`, `.sh`, `.py`, `.S`, `.ld`, `.json`).
   * `bash scripts/check_specs.sh` (enforces Phase 1 readiness plus Phase 2+ Design-Doc-First and Originality provenance gates).
2. **Tier 1 -- Deterministic Host Unit Tests (`zig build test`, Introduced in `TASK-021`):**
   * Compiles architecture-independent kernel logic (page-table address math, VMA interval merges, ELF64 parser, CPIO/USTAR/Ext2 parsers, TCP state machine, FUSE codecs, ABI struct assertions) natively on the host for sub-second feedback.
3. **Tier 2 -- Permanent CI Source-Built Userland & QEMU Suites (`scripts/verify_qemu.sh`):**
   * Uses Zig's built-in `zig build-exe` and `zig cc` (`x86_64-linux-musl` and `aarch64-linux-musl`) to compile in-tree C/Zig/Rust static and dynamic test binaries into `.cache/` or `/tmp/` at test runtime only. Zero pre-compiled binaries ever enter git.
4. **Tier 3 -- Ephemeral Unmodified Alpine Minirootfs Harness (`TASK-038`):**
   * An opt-in script (`scripts/verify_alpine_ephemeral.sh`, or dedicated non-default CI workflow) fetches an official Alpine Linux minirootfs tarball strictly into `/tmp/`, boots Tinux against it under QEMU to verify unmodified BusyBox/musl utilities and dynamic binaries, records pass/fail metrics, and deletes all temporary `/tmp/` artifacts immediately upon exit.

---

## 6. Mandatory Design-Doc-First & Originality Workflow

No Phase 2 feature or task may be implemented ad hoc. Every milestone (`TASK-021` .. `TASK-040`) must follow this four-step gate:

1. **Create or Update Architecture Design Document:**
   * Author a new design document under `docs/architecture/` or update the relevant existing architecture spec before writing implementation code.
   * Document subsystem boundaries, memory/lock invariants, public specification references, and host test strategy.
2. **Author Task Specification (`docs/specs/SPEC_TASK_0XX.md`):**
   * Instantiate from `docs/SPEC_TEMPLATE.md` (Zig `0.17.1` idioms).
   * Complete `### 2.1 Design Document & Originality Provenance`, referencing existing `docs/architecture/*.md` document(s), listing normative public specifications, and affirming complete clean-sheet implementation.
3. **Pass Specification & Guardrail Gates:**
   * Run `bash scripts/check_specs.sh`, `python scripts/check_ascii_integrity.py`, and `python scripts/check_license_guardrails.py`.
4. **Implement, Test & Record:**
   * Write original Zig code, add host unit tests (`zig build test`), pass QEMU + adversarial verification (`scripts/verify_qemu.sh`), and update `PROGRESS.md` and `REGRESSION_REPORT.md`.
