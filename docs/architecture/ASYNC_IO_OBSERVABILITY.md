# Tinux Asynchronous I/O (`io_uring`) & Kernel Observability Architecture

> **Document Status:** ACTIVE DESIGN SPECIFICATION (`TASK-036`)
> **Target Milestone:** Stage E (`TASK-036` `io_uring`, Stack Unwinder & Per-CPU Profiler)
> **License:** Dual-licensed under `MIT OR Apache-2.0`

---

## 1. Normative & Architectural Overview

Stage E (`TASK-036`) completes Tinux's security, observability, and asynchronous I/O triad completely from scratch in Zig `0.17.1` from public specifications:
* Linux `io_uring(7)`, `io_uring_setup(2)`, `io_uring_enter(2)`, and `io_uring_register(2)` ABI & UAPI contracts (syscall numbers `425`, `426`, `427` on x86_64).
* System V AMD64 ABI calling convention (`%rbp` frame-pointer chain layout and `.eh_frame` CIE/FDE Common Information Entry / Frame Description Entry record binary format).
* Intel 64 SDM Vol. 3 `RDTSC` serialization notes and 64-byte L1 cache-line alignment for SMP contention elimination.

All kernel subsystems preserve strict framekernel isolation (`docs/architecture/PHASE2_ARCHITECTURE.md`): raw `mmap` / HHDM physical page sharing stays inside `src/mm/` and `src/personality/linux/`, while ring logic (`src/io/uring.zig`), frame/DWARF decoding (`src/debug/unwind.zig`), and per-CPU histogram aggregation (`src/syscall/profiler.zig`) compile natively on host for Tier 1 unit tests (`zig build test`).

---

## 2. `io_uring` Core Rings (`src/io/uring.zig`, `src/personality/linux/sys_uring.zig`)

### 2.1 Zero-Copy Shared Ring Geometry (`IORING_FEAT_SINGLE_MMAP`)

Each `io_uring_setup(entries, params)` call allocates two reference-counted 4 KiB PMM pages exposed to user space via `MAP_SHARED` `mmap(2)` on the returned `IO_URING` file descriptor:

1. **Combined Rings Page (`IORING_OFF_SQ_RING = 0` and `IORING_OFF_CQ_RING = 0x0800_0000`, 1x 4 KiB page):**
   * `SQ_HEAD` (`+0`, `u32`), `SQ_TAIL` (`+4`, `u32`), `SQ_MASK` (`+8`, `u32`), `SQ_ENTRIES` (`+12`, `u32`), `SQ_FLAGS` (`+16`, `u32`), `SQ_DROPPED` (`+20`, `u32`).
   * `CQ_HEAD` (`+24`, `u32`), `CQ_TAIL` (`+28`, `u32`), `CQ_MASK` (`+32`, `u32`), `CQ_ENTRIES` (`+36`, `u32`), `CQ_OVERFLOW` (`+40`, `u32`), `CQ_FLAGS` (`+44`, `u32`).
   * `SQ_ARRAY` (`+64`: `[64]u32`, 256 bytes).
   * `CQES` (`+320`: `[128]IoUringCqe`, 2048 bytes).
   * Because both `IORING_OFF_SQ_RING` and `IORING_OFF_CQ_RING` map the same physical `rings_phys` page, `IORING_FEAT_SINGLE_MMAP` is advertised in `IoUringParams.features` (`IORING_FEAT_SINGLE_MMAP | IORING_FEAT_NODROP | IORING_FEAT_RW_CUR_POS`).
2. **Submission Queue Entry Array Page (`IORING_OFF_SQES = 0x1000_0000`, 1x 4 KiB page):**
   * `[64]IoUringSqe` (64 * 64B = 4096 bytes).
   * `sq_entries` rounds `entries` up to the next power of 2 in `1..64`; `cq_entries = sq_entries * 2`.
   * Both user space and the kernel access these pages without CoW divergence: `sys_mm.handleMmap` maps the PMM page directly (`pmm.incRef` + `.flags.shared = true`), and `fault.zig` resolves shared write faults without allocating private CoW copies. Closing FDs and unmapping VMAs decrement PMM page refcounts symmetrically (`pmm.decRef`), freeing frames only after both `close(ring_fd)` and `munmap()` complete.

### 2.2 Lock Hierarchy & Submission/Completion Execution

`LockRank.uring = 25` is positioned strictly between `LockRank.mm = 20` and `LockRank.vfs = 30`:
* `uring_lock` protects ONLY ring metadata mutation (`popSqe`, `pushCqe`, pending poll table registration, buffer/file table lookup & mutation).
* I/O execution (`READ`, `WRITE`, `READV`, `WRITEV`, `READ_FIXED`, `WRITE_FIXED`, `FSYNC`) and `epoll.queryFdMask` readiness checks (`POLL_ADD`) execute **after releasing `uring_lock`**, preventing any rank inversion with `vfs` (30) or `ipc_or_sock` (50).
* **Lock-Free `epoll` Integration:** `uring.pollMask(idx)` performs an atomic read of `(cq_tail -% cq_head)` directly on `rings_ptr` without acquiring `uring_lock`, returning `EPOLLIN | EPOLLRDNORM` whenever at least one CQE is pending. Thus `epoll` (holding `epoll_lock` at rank 50) can safely monitor `IO_URING` descriptors.
* **Linked Requests (`IOSQE_IO_LINK`) & Cancellation (`-ECANCELED`):** Within an `io_uring_enter` submission loop, consecutive SQEs flagged with `IOSQE_IO_LINK` form a sequential chain. Once any link fails (`res < 0`), subsequent SQEs in that chain short-circuit without performing I/O and post `-125` (`-ECANCELED`).

### 2.3 Registered Resources & `/proc/uring` Telemetry

`io_uring_register(fd, opcode, arg, nr_args)` supports `IORING_REGISTER_BUFFERS` (`0`, up to `16` validated user spans), `IORING_UNREGISTER_BUFFERS` (`1`), `IORING_REGISTER_FILES` (`2`, up to `32` task FD indices), and `IORING_UNREGISTER_FILES` (`3`). Live ring counters (`rings_created`, `rings_active`, `total_submitted`, `total_completed`, `poll_completed`, `fixed_buf_ops`, `cq_overflows`) are exported via `/proc/uring`.

---

## 3. Kernel Stack Unwinder & `.eh_frame` Validator (`src/debug/unwind.zig`)

To provide trustworthy panic/trap diagnostics without external symbol servers:
* `build.zig` compiles `kernel_mod` with `.omit_frame_pointer = false` so every Zig stack frame preserves the System V AMD64 `(prev_rbp, return_rip)` pair.
* `linker.ld` exports `__eh_frame_hdr_start..__eh_frame_hdr_end` and `__eh_frame_start..__eh_frame_end` across read-only kernel `.eh_frame` tables.
* `unwind.walkFramesWithReader` enforces strict safety checks on every unwind step: 8-byte `%rbp` alignment, monotonic upward progression (`next_rbp > cur_rbp`), stack range containment (`kstack` usable slot `[usableBottom, stackTop)`, `boot_stack` 64 KiB region, or kernel `.data..__kernel_end`), and page-table present translation checks (`vmm.translate`) before dereferencing memory, preventing double-fault loops during panics.
* `unwind.parseEhFrame` safely scans System V AMD64 CIE (`cie_id == 0`) and FDE (`cie_id != 0`) length-prefixed records (supporting 32-bit and extended 64-bit lengths up to zero terminator) without allocating heap memory.
* `tinuxPanic` (`src/main.zig`) and fatal CPU exceptions (`src/arch/x86_64/idt.zig`) invoke `unwind.printBacktraceRaw(rbp, rip)` before `qemuExit(.failure)`. A boot self-test (`unwind.runKernelUnwindSelfTest`) exercises a 3-level `noinline` call chain (`unwindProbeL1 -> L2 -> L3`) and exports results plus `.eh_frame` counts via `/proc/unwind`.

---

## 4. Lock-Free Per-CPU Syscall Profiler (`src/syscall/profiler.zig`)

To eliminate cross-CPU atomic cache-line ping-pong on SMP `syscall` exit:
* `CpuBucket` instances are allocated per CPU (`[percpu.MAX_CPUS]CpuBucket align(64)`), each holding `[MAX_TRACKED_SYSCALLS]SyscallStat` plus per-CPU totals (`total_calls`, `total_errors`, `total_cycles`).
* `recordSample(num, elapsed, ret)` updates ONLY `per_cpu[percpu.currentCpuId()]`, preventing shared-line RMW stalls between CPU 0 and CPU 1.
* `formatReport` aggregates all online/active CPU buckets to preserve the existing `/proc/syscalls` summary table format, while `formatPerCpuReport` emits per-CPU breakdowns (`cpu0:`, `cpu1:`, total calls, errors, cycles, avg cycles, and top syscall) at `/proc/syscalls_cpu`.
