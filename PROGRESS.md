# Tinux Autonomous Implementation Progress

> **Instructions for Builder Agent (Autonomous AI Builder):**
> 1. Find the first task below marked `[ ]`.
> 2. For Phase 2+ tasks (`TASK-021`+), verify the design document(s) under `docs/architecture/*.md` are created/updated and pass `./scripts/check_specs.sh` BEFORE coding.
> 3. Read the corresponding specification in `docs/specs/SPEC_TASK_0XX.md`.
> 4. Implement original from-scratch code and run `./scripts/verify_qemu.sh TASK-0XX` (plus `zig build test` in Phase 2+).
> 5. When and only when all checks exit with `0` (`PASS`), update `[ ]` to `[x]`, commit all changes, and proceed to the next milestone.
> 6. If verification fails 3 consecutive times, stop immediately and write `ESCALATION_REPORT.md`.

## Phase 1 Milestone Checklist (Completed: TASK-001..TASK-020)

- [x] **TASK-001**: `docs/specs/SPEC_TASK_001.md`: x86_64 Minimal Boot (Xen PVH), COM1 Serial Console & QEMU Auto-Verification Harness
- [x] **TASK-002**: `docs/specs/SPEC_TASK_002.md`: GDT/TSS Reconstruction, IDT Exception Handlers (176B TrapFrame), and Bitmap PMM
- [x] **TASK-003**: `docs/specs/SPEC_TASK_003.md`: 4-Level Page Table Manager (VMM) and `std.mem.Allocator` Kernel Heap
- [x] **TASK-004**: `docs/specs/SPEC_TASK_004.md`: `SYSCALL`/`SYSRET` MSR Setup, Ring 3 Transition, and Minimal Syscall Dispatcher
- [x] **TASK-005**: `docs/specs/SPEC_TASK_005.md`: Static ELF64 Loader, System V AMD64 Stack (`auxv`), TLS (`arch_prctl`), and `sys_brk`
- [x] **TASK-006**: `docs/specs/SPEC_TASK_006.md`: In-Memory VFS, CPIO (`newc`) Initramfs Unpacker, and File I/O Syscalls
- [x] **TASK-007**: `docs/specs/SPEC_TASK_007.md`: Multi-Process Management (`Task` Table, `cloneUserPml4`), `fork`/`execve`/`wait4`
- [x] **TASK-008**: `docs/specs/SPEC_TASK_008.md`: IPC Pipes (`pipe2`), I/O Redirection (`dup2`/`O_CLOEXEC`), and `/proc` Pseudo-FS
- [x] **TASK-009**: `docs/specs/SPEC_TASK_009.md`: Writable `tmpfs` (Create/Write/Truncate/Unlink/Mkdir), and `getdents64`
- [x] **TASK-010**: `docs/specs/SPEC_TASK_010.md`: Hardware Timer (8259A PIC + 8254 PIT 100Hz), `nanosleep`, and `/proc/[pid]/stat`
- [x] **TASK-011**: `docs/specs/SPEC_TASK_011.md`: Dynamic ELF Loader (`PT_INTERP` / `ld-musl-x86_64.so.1` Co-Loading)
- [x] **TASK-012**: `docs/specs/SPEC_TASK_012.md`: Bidirectional TTY Console (IRQ4 RX + Line Discipline + `termios` ioctls)
- [x] **TASK-013**: `docs/specs/SPEC_TASK_013.md`: Linux Socket API (`AF_INET` 127.0.0.1 Loopback & `AF_UNIX` IPC)
- [x] **TASK-014**: `docs/specs/SPEC_TASK_014.md`: Multi-Threading (`CLONE_VM | CLONE_THREAD | CLONE_SETTLS`) and `sys_futex`
- [x] **TASK-015**: `docs/specs/SPEC_TASK_015.md`: PCI Bus Enumeration, VirtIO-Block DMA Driver (`/dev/vda`), and Persistence
- [x] **TASK-016**: `docs/specs/SPEC_TASK_016.md`: Persistent USTAR Filesystem (`tarfs`), `sys_mount`/`sys_umount2`/`sys_sync`
- [x] **TASK-017**: `docs/specs/SPEC_TASK_017.md`: VirtIO-Net PCI Network Driver (TX/RX Virtqueues) and Ping Verification
- [x] **TASK-018**: `docs/specs/SPEC_TASK_018.md`: User-Space Signal Delivery, Signal Trampoline, and `rt_sigreturn`
- [x] **TASK-019**: `docs/specs/SPEC_TASK_019.md`: UDP/IPv4 Socket Stack (`SOCK_DGRAM`), `/proc/net/udp`, and DNS Resolver
- [x] **TASK-020**: `docs/specs/SPEC_TASK_020.md`: Local APIC / IOAPIC Initialization, SMP Multi-Core Boot (`-smp 2`)

## Phase 2 Milestone Checklist (TASK-021..TASK-040)

> See [docs/ROADMAP_PHASE2.md](docs/ROADMAP_PHASE2.md) and [docs/architecture/PHASE2_ARCHITECTURE.md](docs/architecture/PHASE2_ARCHITECTURE.md).

### Stage A -- Toolchain & Architectural Foundation (`TASK-021`..`TASK-024`)
- [x] **TASK-021**: `docs/specs/SPEC_TASK_021.md` (Design Doc: `docs/architecture/PHASE2_ARCHITECTURE.md`): Zig `0.17.1` Toolchain Migration, Configurer/Maker-Safe `build.zig`, `zig build test`, CI Upgrade, and Regression Refresh
- [x] **TASK-022**: `docs/specs/SPEC_TASK_022.md` (Design Doc: `docs/architecture/SYSCALL_ABI.md`, `docs/architecture/PHASE2_ARCHITECTURE.md`): Framekernel TCB/`uaccess` Boundary & Modular Linux Personality Split
- [x] **TASK-023**: `docs/specs/SPEC_TASK_023.md` (Design Doc: `docs/architecture/PAGE_TABLE_LAYOUT.md`, `docs/architecture/INTERRUPT_MAP.md`): Dynamic PMM (PVH Memmap + Refcounts), Canonical Higher-Half HHDM, VMA Table, CoW `fork`, Demand Paging & `#PF` -> `SIGSEGV`
- [x] **TASK-024**: `docs/specs/SPEC_TASK_024.md` (Design Doc: `docs/architecture/VFS_SPECIFICATION.md`): Polymorphic `VfsOps`/`FileOps`, `std.Io`-Style Explicit-Buffer Streaming & Dynamic Task/VFS Capacity

### Stage B -- True SMP Scheduling & Core POSIX Runtime (`TASK-025`..`TASK-027`)
- [x] **TASK-025**: `docs/specs/SPEC_TASK_025.md` (Design Doc: `docs/architecture/SMP_SCHEDULER.md`, `docs/architecture/INTERRUPT_MAP.md`): Per-CPU State (`GS_BASE`), Ticket Spinlocks, IOAPIC Routing & APIC Timer Preemption
- [x] **TASK-026**: `docs/specs/SPEC_TASK_026.md` (Design Doc: `docs/architecture/SMP_SCHEDULER.md`): Preemptive Multi-Core SMP Scheduler, IPI Reschedule, Cross-CPU TLB Shootdown & Real `sched_setaffinity`
- [x] **TASK-027**: `docs/specs/SPEC_TASK_027.md` (Design Doc: `docs/architecture/SYSCALL_ABI.md`): `eventfd2`, `timerfd_*`, `signalfd4` & Full `poll`/`ppoll`/`epoll` Integration

### Stage C -- Production Storage & Host-Shared Filesystems (`TASK-028`..`TASK-030`)
- [x] **TASK-028**: `docs/specs/SPEC_TASK_028.md` (Design Doc: `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md`): Modern VirtIO 1.0 PCI Transport, IRQ Virtqueues & Unified DMA Allocator
- [x] **TASK-029**: `docs/specs/SPEC_TASK_029.md` (Design Doc: `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md`): Original Persistent Read/Write `ext2` Filesystem & Block Buffer Cache
- [x] **TASK-030**: `docs/specs/SPEC_TASK_030.md` (Design Doc: `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md`, `docs/architecture/VFS_SPECIFICATION.md`): Unikraft-Inspired `virtio-fs` Driver (FUSE-over-Virtqueue Host Directory Sharing)

### Stage D -- Real External TCP/IPv4 Networking (`TASK-031`..`TASK-033`)
- [x] **TASK-031**: `docs/specs/SPEC_TASK_031.md` (Design Doc: `docs/architecture/NETWORK_TCP_STACK.md`): IRQ-Driven VirtIO-Net RX/TX, Packet Pool, IPv4 Routing & DHCPv4 Client
- [x] **TASK-032**: `docs/specs/SPEC_TASK_032.md` (Design Doc: `docs/architecture/NETWORK_TCP_STACK.md`): Original RFC 9293 TCP/IPv4 State Machine (Handshake, Sliding Window, Retransmission & Congestion Control)
- [x] **TASK-033**: `docs/specs/SPEC_TASK_033.md` (Design Doc: `docs/architecture/NETWORK_TCP_STACK.md`): Unified BSD Socket Layer over TCP/UDP/UNIX (`epoll`, Non-Blocking `connect`/`accept4` & Outbound HTTP)

### Stage E -- Security, Isolation & Observability (`TASK-034`..`TASK-036`)
- [x] **TASK-034**: `docs/specs/SPEC_TASK_034.md` (Design Doc: `docs/architecture/SECURITY_DOMAINS.md`, `docs/architecture/PAGE_TABLE_LAYOUT.md`): Hardware Hardening (SMEP, SMAP, `CR0.WP`, W^X `NX`, `uaccess` Fixup Table & Guard Pages)
- [x] **TASK-035**: `docs/specs/SPEC_TASK_035.md` (Design Doc: `docs/architecture/SECURITY_DOMAINS.md`): Ginux/gVisor-Inspired Security Domains, Capability Bitsets, UTS/PID/Mount Namespaces & Syscall Policy Filter
- [x] **TASK-036**: `docs/specs/SPEC_TASK_036.md` (Design Doc: `docs/architecture/ASYNC_IO_OBSERVABILITY.md`): `io_uring` Core Rings (`setup`/`enter`/`register`), Stack Unwinder & Per-CPU Syscall Profiler

### Stage F -- Real-World Alpine/musl Parity & AArch64 Multi-Arch HAL (`TASK-037`..`TASK-040`)
- [x] **TASK-037**: `docs/specs/SPEC_TASK_037.md` (Design Doc: `docs/architecture/VFS_SPECIFICATION.md`): Pseudoterminals (`/dev/ptmx`, `/dev/pts`), ChaCha20 `/dev/urandom` & Minimal `/sys`
- [x] **TASK-038**: `docs/specs/SPEC_TASK_038.md` (Design Doc: `docs/architecture/PHASE2_ARCHITECTURE.md`): Hybrid Unmodified Linux/Alpine musl Workload Suite & Syscall Compatibility Matrix
- [x] **TASK-039**: `docs/specs/SPEC_TASK_039.md` (Design Doc: `docs/architecture/HAL_AARCH64.md`, `docs/architecture/BOOT_FLOW.md`): Architecture HAL Extraction (`src/arch/hal.zig`)
- [x] **TASK-040**: `docs/specs/SPEC_TASK_040.md` (Design Doc: `docs/architecture/HAL_AARCH64.md`): AArch64 QEMU `virt` Port (EL1 Boot, PL011 UART, GICv2, ARM Generic Timer, VirtIO-MMIO & `aarch64-linux-musl` Userland)

## Phase 3 Milestone Checklist (TASK-041..TASK-047)

> See [docs/ROADMAP_PHASE3.md](docs/ROADMAP_PHASE3.md), [docs/architecture/OTGX_PHY_NETDEV.md](docs/architecture/OTGX_PHY_NETDEV.md), and [docs/architecture/AF_PACKET_XDP_PHC.md](docs/architecture/AF_PACKET_XDP_PHC.md).

- [x] **TASK-041**: `docs/specs/SPEC_TASK_041.md` (Design Doc: `docs/architecture/OTGX_PHY_NETDEV.md`): Calibrated RDTSC/CMOS Nanosecond `CLOCK_TAI` & `/dev/ptp0` PHC, Futex Timeouts/Bitsets & Static Musl/Tokio Runtime Scaling
- [x] **TASK-042**: `docs/specs/SPEC_TASK_042.md` (Design Doc: `docs/architecture/OTGX_PHY_NETDEV.md`): Multi-NIC VirtIO-Net (`eth0..3`), `NetDev` Table, `veth0<->veth1`, IEEE 802.3 CRC-32, Virtual PHY (`400G/800G`, PAM4, FEC), L2 Bridge DUT & `/sys/class/net` + `/proc/tinux_phy`
- [x] **TASK-043**: `docs/specs/SPEC_TASK_043.md` (Design Doc: `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md`): Heap-Backed Socket Scaling, `SOCKET_OPS.ioctl` (`SIOCGIF*`/`SIOCETHTOOL`/`SIOCSHWTSTAMP`), `AF_NETLINK` (`NETLINK_ROUTE`), `SO_TIMESTAMPING`/`SO_TXTIME`/`SO_NOFCS` & `cmsg` Ancillary Data
- [x] **TASK-044**: `docs/specs/SPEC_TASK_044.md` (Design Doc: `docs/architecture/AF_PACKET_XDP_PHC.md`): `AF_PACKET` `SOCK_RAW` + `TPACKET_V3` RX / `TPACKET_V2` TX `mmap` Rings & Frozen Tinux Raw-PHY ABI (`0x7F00`..`0x7F11`)
- [x] **TASK-045**: `docs/specs/SPEC_TASK_045.md` (Design Doc: `docs/architecture/AF_PACKET_XDP_PHC.md`): `AF_XDP` Zero-Copy (`UMEM`/4-Ring + 32B Headroom `TinuxPhyMeta`), `SYS_BPF` (`321`) Maps/XDP & `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) Split-Path Classifier
- [x] **TASK-046**: `docs/specs/SPEC_TASK_046.md` (Design Doc: `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md`): Cross-Repo `otgx` Tinux Raw-PHY Integration (`tinux_phy.rs`, `AfXdpZeroCopy`, `HardwarePtp`, RFC 2889 `errored_frame_filtering` & BMWG Bad-FCS)
- [x] **TASK-047**: `docs/specs/SPEC_TASK_047.md` (Design Doc: `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md`): Live Static `x86_64-musl` `otgxd` Execution Inside Tinux QEMU with Full OTG/BMWG/MCP/RFC2889/L1/HW-PTP E2E Verification
