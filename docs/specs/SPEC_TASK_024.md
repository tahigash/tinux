# Tinux Implementation Specification: TASK-024

> **Document Status:** APPROVED FOR BUILDER EXECUTION
> * **Architect (Structure & Harness):** AI System Architect
> * **Auditor (Low-Level & ABI Contract):** AI Code Auditor
> * **Target Builder:** Autonomous AI Builder Agent
> * **Prerequisite:** `TASK-023` Passed (`pmm` PVH memmap & frame refcounts, `HHDM` 2 MiB direct map, `VmaTable`, CoW `fork`, `#PF` -> `SIGSEGV`, `zig build test`, and 20-milestone Phase 1 regression PASS on Zig `0.17.1`)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification. Preserve 100% Phase 1 runtime behavior across `TASK-001`..`TASK-020`, `TASK-022`, and `TASK-023`.
2. **Strict Zig `0.17.1` Freestanding Idioms:**
   Follow Section 1 ("Zig Idiom Cheat Sheet") exclusively. Zero deprecated `0.13.0` built-ins.
3. **Host-Testability & Allocator Injection:**
   Keep Layer 2 modules (`src/io/stream.zig`, `src/fs/ops.zig`, `VfsTable`, `MountTable`, and `AddressSpace` pool) runnable on the host under `zig build test` using an injected `std.mem.Allocator` (`std.testing.allocator` with zero leaks).
4. **3-Strike Escalation Protocol (Halt on 3rd Failure):**
   * If compilation, `zig build test`, or `./scripts/verify_qemu.sh` fails **3 consecutive times**, halt speculative fixes.
   * Run `./scripts/triage_crash.py --out ESCALATION_REPORT.md` and complete the Section 7 escalation report template.
5. **Design-Doc-First & Original Implementation Gate:**
   * Verify `docs/architecture/VFS_SPECIFICATION.md`, `docs/architecture/PAGE_TABLE_LAYOUT.md`, and `docs/architecture/PHASE2_ARCHITECTURE.md` are reviewed before editing source files.
   * Implement strictly from scratch using only the normative public specifications in Section 2.1. Zero code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig `0.17.1`)

| Operation | Prohibited (Deprecated / Unsafe) | Required (Zig `0.17.1` Pattern) |
| :--- | :--- | :--- |
| Dynamic kernel collections | Fixed `[MAX_*]T` global arrays | `std.ArrayListUnmanaged(T) = .empty` with explicit `allocator` |
| Allocator VTable | Legacy `ptr_align: u8` or missing `remap` | `std.mem.Alignment` + `.resize` + `.remap` in `std.mem.Allocator.VTable` |
| Explicit-buffer streaming | Generic `std.io.GenericWriter` / hidden globals | Explicit caller-owned slices in `ByteReader` / `ByteWriter` (`src/io/stream.zig`) |
| Pointer stability across growth | Holding `*Task` into `[]Task` or `*AddressSpace` into `[]AddressSpace` across `append()` | Store `?*Task` / `?*AddressSpace` heap pointers inside `ArrayListUnmanaged` |
| Thread stack reclamation | Freeing a thread's kernel stack while still executing on it | Transition thread to `TaskState.DEAD_THREAD`; free strictly in `reapDeadThreads()` when `idx != current_task_idx` |
| Safe size multiplication | `@min(x, small_comptime_len) * comptime_int` (triggers `-O Debug` range-narrowing panic) | Explicit `@as(usize, ...)` / `@as(u64, ...)` or `std.math.mul` |
| Host-compatible Layer 2 code | Direct freestanding `.S` extern calls outside kernel checks | Guard freestanding-only hooks with `if (builtin.os.tag == .freestanding)` or VTable injection |
| Array initialization & hints | `[_]T{v} ** N` / `@setCold(true)` | `@splat(v)` / `@branchHint(.cold)` / `@branchHint(.likely)` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-024`
* **Title:** `Polymorphic VfsOps/FileOps, std.Io-Style Explicit-Buffer Streaming, and Dynamic Kernel Heap/VFS/Task/AddressSpace Scaling`
* **Subsystem:** `io`, `mm/vmm`, `mm/heap`, `mm/vma`, `fs/ops`, `fs/vfs`, `fs/tarfs`, `fs/procfs`, `proc/task`, `personality/linux`
* **Roadmap Reference:** `docs/ROADMAP_PHASE2.md` (Stage A)
* **Target Files to Create:**
  * `src/io/stream.zig` (Non-generic caller-buffered `ByteReader`, `ByteWriter`, and `StreamError` inspired by Zig `0.17.1` `std.Io`)
  * `src/fs/ops.zig` (`WaitReason`, `IoStatus`, `FileOps`, `VfsOps`, `MountEntry`, `MountTable`, and concrete `FileOps` providers)
  * `src/user/vfs_scale_test.zig` (Ring 3 `TASK-024` verifier: `> 32` concurrent forked tasks + `/proc/[pid]/stat`, `> 256` VFS files + `getdents64` + `unlink`, `> 1.5 MiB` file write/seek/read/verify/truncate/unlink, `/dev/null` & `/dev/zero` `FileOps`)
* **Target Files to Modify:**
  * `src/mm/vmm.zig` (Define `KERNEL_HEAP_EXT_BASE = 0xFFFF_8900_0000_0000`, `KERNEL_HEAP_EXT_PML4_IDX = 274`, pre-allocate shared supervisor PDPT in `init()`, add `unmapKernelPage` helper for `growHeap` rollback)
  * `src/mm/heap.zig` (Expandable upper-half kernel heap up to `KERNEL_HEAP_EXT_MAX_BYTES = 64 MiB`, `growHeap`, `isValidHeapPtr`, `resizeFn` shrink and adjacent-free grow, address-ordered free-block coalescing, preserving `KERNEL_HEAP_START = 0x1000_0000` initial 256 KiB arena for `TASK-003`)
  * `src/mm/vma.zig` (Dynamic `std.ArrayListUnmanaged(?*AddressSpace)` pool with `initWithAllocator`, `init()`, `deinit()`, removing `MAX_ADDRESS_SPACES = 16` ceiling)
  * `src/fs/vfs.zig` (`VfsTable` backed by `std.ArrayListUnmanaged(VfsNode)` + injected `std.mem.Allocator`, `MAX_FILE_SIZE = 16 * 1024 * 1024`, geometric capacity doubling `ArrayListUnmanaged(u8)` file buffers, `FdEntry.ops: ?*const ops.FileOps`, `/dev/zero` registration in `init()`, `nodeCount()`, `nodesSlice()`, `getNode()`, `getNodeSlot()`, `mountTable()`)
  * `src/fs/tarfs.zig` (Replace `0..vfs.MAX_VFS_NODES` scan with `0..vfs.nodeCount()` and `vfs.getNodeSlot()`, register/unregister `/mnt` in `vfs.mountTable()`)
  * `src/fs/procfs.zig` (Eliminate `[task.MAX_TASKS]` arrays `proc_stat_bufs`/`proc_status_bufs`/`proc_cmdline_bufs`; migrate `for (&vfs.nodes)` and `for (&task.tasks)` to `vfs.nodesSlice()` / `task.slotsSlice()`, per-task `/proc` scratch buffers on `*Task`, and `MountTable`-rendered `/proc/mounts`)
  * `src/proc/task.zig` (Dynamic `std.ArrayListUnmanaged(?*Task)` slot table, heap-allocated `*Task` + dynamic `64 KiB` 16-byte aligned kernel stacks, `TaskState.DEAD_THREAD` + deferred `reapDeadThreads()`, per-task `/proc` scratch fields, safe helpers `taskCount()`, `slotsSlice()`, `getTaskAt(idx)`, `getSavedFrame(idx)`)
  * `src/proc/futex.zig` (Migrate `for (&task.tasks)` to `for (task.slotsSlice()) |slot_opt|`)
  * `src/drivers/tty.zig` (Migrate `for (&task.tasks)` to `for (task.slotsSlice()) |slot_opt|`)
  * `src/personality/linux/mod.zig` (Migrate `task.tasks[next_idx].saved_frame` to `task.getSavedFrame(next_idx)`)
  * `src/personality/linux/sys_fs.zig` (Route FD read/write/pread/lseek/fstat/getdents64/ioctl/retain/close through `FileOps` + `ByteReader`/`ByteWriter` staging buffers while retaining `FdKind`/`node_idx`/`sock_idx` compatibility for `epoll`, `pipe`, and `socket`)
  * `src/personality/linux/sys_proc.zig` (Migrate `task.tasks` indexing/loops to `task.slotsSlice()`, `task.getTaskAt()`, and `task.getSavedFrame()`; trigger `task.reapDeadThreads()` safely during reap/schedule)
  * `src/personality/linux/sys_ipc.zig` (Migrate `task.tasks` indexing/loops to `task.slotsSlice()`, `task.getTaskAt()`, and `task.getSavedFrame()`)
  * `src/personality/linux/sys_time.zig` (Migrate `task.tasks[next_idx].saved_frame` to `task.getSavedFrame(next_idx)`)
  * `src/main.zig` (Add `.TASK_024` to `TaskId`, add `comptime` `std.testing.refAllDecls` for `stream` and `ops`, reorder initialization to `pmm.init() -> vmm.init() -> heap.init() -> vma.init() -> vfs.init() -> task.init()`)
  * `src/host_tests.zig` (Host unit tests with `std.testing.allocator`: `ByteReader`/`ByteWriter`, `MountTable`, `VfsTable` `> 300` nodes + `> 1.5 MiB` file round-trip, `AddressSpace` pool `> 40` instances, zero-leak assertions)
  * `scripts/verify_qemu.sh` (Build `src/user/vfs_scale_test.zig` into `/bin/vfs_scale_test` for `TASK_NUM >= 24` and add `24)` automated `/bin/vfs_scale_test` case)
* **Read-Only Reference Files:**
  * `docs/architecture/VFS_SPECIFICATION.md`
  * `docs/architecture/PAGE_TABLE_LAYOUT.md`
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `docs/ROADMAP_PHASE2.md`
  * `src/uapi/linux.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/VFS_SPECIFICATION.md` (Updated: defines Layer 2 explicit caller-buffered `ByteReader` / `ByteWriter` in `src/io/stream.zig`, polymorphic `FileOps` / `VfsOps` / `IoStatus` / `WaitReason` / `MountTable` in `src/fs/ops.zig`, dynamic unmanaged `VfsTable` with `MAX_FILE_SIZE = 16 MiB` geometric growth, `/dev/null` and `/dev/zero` `FileOps`, upper-half kernel heap extension, pointer-stable dynamic `Task` table + deferred `.DEAD_THREAD` stack reclamation, dynamic `AddressSpace` pool, and host test strategy)
  * `docs/architecture/PAGE_TABLE_LAYOUT.md` (Updated: specifies `KERNEL_HEAP_EXT_BASE = 0xFFFF_8900_0000_0000` at `PML4[274]` with pre-allocated supervisor PDPT shared across all user `CR3`s)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Baseline Stage A Framekernel TCB and `std.Io`-inspired Layer 2 contract)
* **Normative Public Specifications:**
  * POSIX.1-2024 (IEEE Std 1003.1) (`open`, `openat`, `read`, `write`, `pread`, `lseek`, `fstat`, `stat`, `unlink`, `unlinkat`, `dup`, `dup2`, `fork`, `waitpid`)
  * Linux x86_64 System Call ABI & `man-pages` behavioral contracts (`getdents64`, `ioctl`, `fcntl`, `dup3`, `mount`, `umount2`, `clone`, `wait4`, `/dev/null`, `/dev/zero`, `/proc/[pid]/stat`)
  * Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A (4-Level Paging, PML4 upper-half kernel table sharing, `INVLPG`)
  * Zig `0.17.1` Language Reference (`std.ArrayListUnmanaged`, `std.mem.Allocator.VTable` with `std.mem.Alignment` and `remap`, caller-buffered `std.Io` patterns, `@splat`, `@branchHint`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external OS repository.

---

## 3. Linux ABI, Syscall & Error Contract (Audited)

### 3.1 System Call Signatures Affected (`x86_64`)

| Syscall | Number | `rdi` | `rsi` | `rdx` | `r10` | `r8` | `r9` | Return (`rax`) |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `sys_read` | `0` | `fd: usize` | `buf: usize` | `count: usize` | `-` | `-` | `-` | bytes read or `-errno` |
| `sys_write` | `1` | `fd: usize` | `buf: usize` | `count: usize` | `-` | `-` | `-` | bytes written or `-errno` |
| `sys_open` | `2` | `path_ptr` | `flags: u32` | `mode: u32` | `-` | `-` | `-` | `fd >= 0` or `-errno` |
| `sys_close` | `3` | `fd: usize` | `-` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_stat` | `4` | `path_ptr` | `stat_ptr` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_fstat` | `5` | `fd: usize` | `stat_ptr` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_lstat` | `6` | `path_ptr` | `stat_ptr` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_lseek` | `8` | `fd: usize` | `offset: i64` | `whence: u32` | `-` | `-` | `-` | new offset or `-errno` |
| `sys_ioctl` | `16` | `fd: usize` | `req: usize` | `arg: usize` | `-` | `-` | `-` | `0` / val or `-errno` |
| `sys_pread64` | `17` | `fd: usize` | `buf: usize` | `count: usize` | `pos: usize` | `-` | `-` | bytes read or `-errno` |
| `sys_readv` | `19` | `fd: usize` | `iov_ptr` | `iovcnt` | `-` | `-` | `-` | bytes read or `-errno` |
| `sys_writev` | `20` | `fd: usize` | `iov_ptr` | `iovcnt` | `-` | `-` | `-` | bytes written or `-errno` |
| `sys_dup` | `32` | `oldfd` | `-` | `-` | `-` | `-` | `-` | `newfd` or `-errno` |
| `sys_dup2` | `33` | `oldfd` | `newfd` | `-` | `-` | `-` | `-` | `newfd` or `-errno` |
| `sys_clone` | `56` | `flags` | `stack` | `ptid` | `ctid` | `tls` | `-` | child PID / `0` or `-errno` |
| `sys_fork` | `57` | `-` | `-` | `-` | `-` | `-` | `-` | child PID / `0` or `-errno` |
| `sys_wait4` | `61` | `pid: isize` | `wstatus_ptr` | `options` | `rusage` | `-` | `-` | reaped PID or `-errno` |
| `sys_fcntl` | `72` | `fd: usize` | `cmd: usize` | `arg: usize` | `-` | `-` | `-` | result or `-errno` |
| `sys_unlink` | `87` | `path_ptr` | `-` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_mount` | `165` | `src_ptr` | `target_ptr` | `fstype_ptr` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_umount2` | `166` | `target_ptr` | `-` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_getdents64` | `217` | `fd: usize` | `dirp_ptr` | `count: usize` | `-` | `-` | `-` | bytes written or `-errno` |
| `sys_openat` | `257` | `dirfd` | `path_ptr` | `flags: u32` | `mode: u32` | `-` | `-` | `fd >= 0` or `-errno` |
| `sys_newfstatat` | `262` | `dirfd` | `path_ptr` | `stat_ptr` | `flags: u32` | `-` | `-` | `0` or `-errno` |
| `sys_unlinkat` | `263` | `dirfd` | `path_ptr` | `flags: usize` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_dup3` | `292` | `oldfd` | `newfd` | `flags: usize` | `-` | `-` | `-` | `newfd` or `-errno` |

### 3.2 Error Return Values & Device / Capacity Contract

1. **`-EBADF` (9):** Out-of-bounds or `.UNUSED` descriptor, or unsupported operation for descriptor type (e.g. `pread64` on pipe/socket).
2. **`-EFAULT` (14):** User buffer / `stat` / `iovec` fails `uaccess` range validation or `#PF` permission resolution.
3. **`-EINVAL` (22):** Invalid `whence`, negative resulting `lseek` offset, zero/tiny `getdents64` buffer, invalid `dup3` flags, empty node path on `createNode`, or non-mounted target on `umount2`.
4. **`-ESPIPE` (29):** `lseek` on TTY, pipe, or socket.
5. **`-ENOTTY` (25):** `ioctl` on a non-console descriptor.
6. **`-EPIPE` (32):** `write` to a pipe with zero active readers.
7. **`-EAGAIN` (11):** Non-blocking read/write when no data/space is ready.
8. **`-ENOSPC` (28) / `-ENOMEM` (12):**
   * Writing past `MAX_FILE_SIZE` (`16 * 1024 * 1024` bytes) or offset overflow returns `-ENOSPC`.
   * Kernel heap / physical page exhaustion during dynamic node growth, file buffer growth, task creation, or `AddressSpace` allocation returns `-ENOMEM`.
9. **`/dev/null` and `/dev/zero` Device Parity:**
   * `/dev/null` (`DEV_NULL_OPS`): `read` / `pread` returns `0` (EOF); `write` returns `count` without allocating any file bytes.
   * `/dev/zero` (`DEV_ZERO_OPS`): `read` / `pread` fills `count` bytes with `0x00` and returns `count`; `write` returns `count` without allocating any file bytes.

---

## 4. Exact Data Structures & Signatures

Builder must implement the exact signatures below without changing field contracts or VTable semantics.

### 4.1 `src/io/stream.zig`

```zig
const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;

pub const StreamError = Errno || error{
    EndOfStream,
    ShortWrite,
};

pub const ByteReader = struct {
    buf: []u8,
    seek: usize = 0,
    end: usize = 0,
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, dst: []u8) Errno!usize,

    pub fn init(
        buf: []u8,
        ctx: *anyopaque,
        readFn: *const fn (ctx: *anyopaque, dst: []u8) Errno!usize,
    ) ByteReader;

    pub fn buffered(self: *const ByteReader) []const u8;
    pub fn fill(self: *ByteReader) StreamError!usize;
    pub fn readSlice(self: *ByteReader, dst: []u8) StreamError!usize;
    pub fn takeByte(self: *ByteReader) StreamError!u8;
    pub fn readAll(self: *ByteReader, dst: []u8) StreamError!usize;
    pub fn discard(self: *ByteReader, count: usize) StreamError!usize;
};

pub const ByteWriter = struct {
    buf: []u8,
    end: usize = 0,
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, src: []const u8) Errno!usize,

    pub fn init(
        buf: []u8,
        ctx: *anyopaque,
        writeFn: *const fn (ctx: *anyopaque, src: []const u8) Errno!usize,
    ) ByteWriter;

    pub fn unusedCapacitySlice(self: *ByteWriter) []u8;
    pub fn flush(self: *ByteWriter) StreamError!void;
    pub fn writeAll(self: *ByteWriter, bytes: []const u8) StreamError!void;
    pub fn writeByte(self: *ByteWriter, byte: u8) StreamError!void;
};
```

### 4.2 `src/fs/ops.zig`

Note: `FdEntry` is passed into `FileOps` as `*anyopaque` (or typed forward reference to avoid mutual module cycles cleanly while keeping compile-time pointer cast safety inside concrete implementations in `vfs.zig` / providers). Alternatively, defining `FdKind` and `FdEntry` cleanly so `vfs.zig` imports `ops.zig` and concrete providers inside `vfs.zig` implement `FileOps` keeps imports strictly acyclic: `ops.zig -> {Errno, LinuxStat}`; `vfs.zig -> {ops.zig, heap, uapi}`; `sys_fs.zig -> {ops.zig, vfs.zig, stream.zig, ...}`.

```zig
const Errno = @import("../uapi/errno.zig").Errno;
const LinuxStat = @import("../uapi/linux.zig").LinuxStat;

pub const WaitReason = enum(u8) {
    none = 0,
    pipe_read,
    pipe_write,
    tty,
    sock_read,
    sock_accept,
    epoll,
};

pub const IoStatus = union(enum) {
    bytes: usize,
    eof: void,
    would_block: WaitReason,
    broken_pipe: void,
    err: Errno,
};

pub const FileOps = struct {
    read: *const fn (fd_ctx: *anyopaque, dst: []u8, allow_block: bool) IoStatus,
    write: *const fn (fd_ctx: *anyopaque, src: []const u8, allow_block: bool) IoStatus,
    pread: *const fn (fd_ctx: *const anyopaque, dst: []u8, offset: usize) IoStatus,
    lseek: *const fn (fd_ctx: *anyopaque, offset: i64, whence: u32) Errno!usize,
    stat: *const fn (fd_ctx: *const anyopaque, out: *LinuxStat) Errno!void,
    getdents: *const fn (fd_ctx: *anyopaque, out: []u8) Errno!usize,
    ioctl: *const fn (fd_ctx: *anyopaque, req: usize, arg: usize) Errno!usize,
    retain: *const fn (fd_ctx: *const anyopaque) void,
    close: *const fn (fd_ctx: *anyopaque) ?usize,
};

pub const VfsOps = struct {
    name: []const u8,
    lookup: *const fn (ctx: ?*anyopaque, rel_path: []const u8) ?usize,
    create: *const fn (ctx: ?*anyopaque, rel_path: []const u8, mode: u32) Errno!usize,
    unlink: *const fn (ctx: ?*anyopaque, rel_path: []const u8, remove_dir: bool) Errno!void,
    stat: *const fn (ctx: ?*anyopaque, node_idx: usize, out: *LinuxStat) Errno!void,
    truncate: *const fn (ctx: ?*anyopaque, node_idx: usize) Errno!void,
    readdir: *const fn (ctx: ?*anyopaque, node_idx: usize, cursor: *usize, out: []u8) Errno!usize,
    sync: *const fn (ctx: ?*anyopaque) Errno!void,
    unmount: *const fn (ctx: ?*anyopaque) Errno!void,
};

pub const MountEntry = struct {
    prefix_buf: [64]u8 = @splat(0),
    prefix_len: usize = 0,
    fstype_buf: [16]u8 = @splat(0),
    fstype_len: usize = 0,
    ops: *const VfsOps,
    ctx: ?*anyopaque = null,

    pub fn prefix(self: *const MountEntry) []const u8;
    pub fn fstype(self: *const MountEntry) []const u8;
};

pub const ResolvedMount = struct {
    entry: *const MountEntry,
    rel_path: []const u8,
};

pub const MountTable = struct {
    entries: std.ArrayListUnmanaged(MountEntry) = .empty,

    pub fn deinit(self: *MountTable, allocator: std.mem.Allocator) void;
    pub fn mount(
        self: *MountTable,
        allocator: std.mem.Allocator,
        norm_prefix: []const u8,
        fstype: []const u8,
        vfs_ops: *const VfsOps,
        ctx: ?*anyopaque,
    ) Errno!void;
    pub fn unmount(self: *MountTable, norm_prefix: []const u8) Errno!void;
    pub fn resolveMount(self: *const MountTable, norm_path: []const u8) ?ResolvedMount;
    pub fn listMounts(self: *const MountTable) []const MountEntry;
};
```

### 4.3 `src/mm/vmm.zig` and `src/mm/heap.zig`

```zig
// In src/mm/vmm.zig
pub const KERNEL_HEAP_EXT_BASE: usize = 0xFFFF_8900_0000_0000;
pub const KERNEL_HEAP_EXT_PML4_IDX: usize = pml4Index(KERNEL_HEAP_EXT_BASE); // 274

// Note: vmm.init() MUST pre-allocate supervisor-only PDPT for KERNEL_HEAP_EXT_PML4_IDX
// before returning, so createFreshUserPml4() copies PML4[274] into all user processes.
pub fn unmapKernelPage(pml4_phys: usize, vaddr: usize) ?usize;

// In src/mm/heap.zig
pub const KERNEL_HEAP_START: usize = 0x1000_0000; // Legacy 256 KiB arena preserved for TASK-003
pub const KERNEL_HEAP_EXT_BASE: usize = vmm.KERNEL_HEAP_EXT_BASE;
pub const KERNEL_HEAP_EXT_MAX_BYTES: usize = 64 * 1024 * 1024; // 64 MiB max extension arena
pub const HEAP_GROW_MIN_PAGES: usize = 16; // 64 KiB minimum expansion quantum

pub fn growHeap(min_bytes: usize) bool;
pub fn isValidHeapPtr(addr: usize) bool;
```

### 4.4 `src/fs/vfs.zig`

```zig
pub const MAX_OPEN_FILES: usize = 64;
pub const MAX_PATH_LEN: usize = 128;
pub const MAX_FILE_SIZE: usize = 16 * 1024 * 1024; // 16 MiB cap replacing 64 KiB
pub const INITIAL_RW_CAP: usize = 4096;

pub const FdEntry = struct {
    kind: FdKind = .UNUSED,
    node_idx: usize = 0,
    sock_idx: usize = 0,
    offset: usize = 0,
    flags: u32 = 0,
    cloexec: bool = false,
    ops: ?*const ops.FileOps = null,
};

pub const VfsNode = struct {
    in_use: bool = false,
    name_buf: [MAX_PATH_LEN]u8 = @splat(0),
    name_len: usize = 0,
    mode: u32 = 0,
    static_data: []const u8 = "",
    rw_data: std.ArrayListUnmanaged(u8) = .empty,
    size: usize = 0,

    pub fn name(self: *const VfsNode) []const u8;
    pub fn slice(self: *const VfsNode) []const u8;
    pub fn reset(self: *VfsNode, allocator: std.mem.Allocator) void;
};

pub const VfsTable = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(VfsNode) = .empty,
    mounts: ops.MountTable = .{},

    pub fn init(allocator: std.mem.Allocator) VfsTable;
    pub fn deinit(self: *VfsTable) void;
    // Dynamic table methods mirroring free-function API: nodeCount, registerNode, createNode,
    // truncateNode, writeNode (geometric capacity doubling up to MAX_FILE_SIZE), unlinkNode,
    // lookupExact, lookup, fillStat, readDirEntries64, unmountChildNodes.
};

pub fn initWithAllocator(allocator: std.mem.Allocator) void;
pub fn init() void;
pub fn deinit() void;
pub fn nodeCount() usize;
pub fn nodesSlice() []VfsNode;
pub fn mountTable() *ops.MountTable;

// Concrete FileOps VTables exported for sys_fs.zig & FD init:
pub const REG_FILE_OPS: ops.FileOps;
pub const DEV_NULL_OPS: ops.FileOps;
pub const DEV_ZERO_OPS: ops.FileOps;
pub const CONSOLE_OPS: ops.FileOps;
pub const PIPE_READ_OPS: ops.FileOps;
pub const PIPE_WRITE_OPS: ops.FileOps;
pub const SOCKET_OPS: ops.FileOps;
pub const BLKDEV_OPS: ops.FileOps;
pub const EPOLL_OPS: ops.FileOps;
```

Note: Notice `VfsTable.init` / `vfs.init()` runs cleanly using injected `std.mem.Allocator`. Keep concrete kernel-only `FileOps` device/IPC/socket callbacks (`CONSOLE_OPS`, `PIPE_*_OPS`, `SOCKET_OPS`, `BLKDEV_OPS`, `EPOLL_OPS`) isolated cleanly so `host_tests.zig` compiling `vfs.zig` on Windows does not pull freestanding `.S` externs!

### 4.5 `src/proc/task.zig` and `src/mm/vma.zig`

```zig
// In src/proc/task.zig
pub const TaskState = enum(u8) {
    UNUSED = 0,
    RUNNING = 1,
    READY = 2,
    WAITING_CHILD = 3,
    ZOMBIE = 4,
    WAITING_PIPE_READ = 5,
    WAITING_PIPE_WRITE = 6,
    WAITING_SLEEP = 7,
    WAITING_TTY = 8,
    WAITING_SOCK_READ = 9,
    WAITING_FUTEX = 10,
    WAITING_EPOLL = 11,
    WAITING_SIGNAL = 12,
    WAITING_SOCK_ACCEPT = 13,
    DEAD_THREAD = 14,
    ...
};

// Added fields on Task:
//   kernel_stack_base: ?[*]align(16) u8 = null,
//   proc_stat_buf: [256]u8 = @splat(0),
//   proc_status_buf: [256]u8 = @splat(0),
//   proc_cmdline_buf: [128]u8 = @splat(0),

pub fn init() void;
pub fn reapDeadThreads() void;
pub fn taskCount() usize;
pub fn slotsSlice() []?*Task;
pub fn getTaskAt(idx: usize) ?*Task;
pub fn getSavedFrame(idx: usize) *SyscallFrame;

// In src/mm/vma.zig
pub fn initWithAllocator(allocator: std.mem.Allocator) void;
pub fn init() void;
pub fn deinit() void;
```

---

## 5. Step-by-Step Implementation Logic & State Transitions

1. **Step 1: Upper-Half Kernel Heap Extension (`src/mm/vmm.zig`, `src/mm/heap.zig`)**
   - In `vmm.init()`, pre-allocate and map one supervisor-only `PDPT` page for `PML4[KERNEL_HEAP_EXT_PML4_IDX]` (`274`, `KERNEL_HEAP_EXT_BASE = 0xFFFF_8900_0000_0000`) BEFORE `loadCr3` / user PML4 creation.
   - Add `vmm.unmapKernelPage(pml4_phys, vaddr)` (unmaps supervisor 4 KiB page cleanly, returns physical address).
   - In `heap.zig`, preserve `KERNEL_HEAP_START = 0x1000_0000` (`256 KiB`) as the initial block so `TASK-003`'s coalescing check passes unchanged.
   - Implement `growHeap(min_bytes)`: compute needed size including `HEADER_SIZE + 32`, round up to `PAGE_SIZE`, clamp to at least `HEAP_GROW_MIN_PAGES * PAGE_SIZE` (`64 KiB`), check `heap_ext_top + add_bytes <= KERNEL_HEAP_EXT_BASE + KERNEL_HEAP_EXT_MAX_BYTES`, map zeroed frames from `pmm.allocZeroedPage()`, roll back all newly mapped frames on OOM with `unmapKernelPage` + `pmm.decRef`, initialize the new `BlockHeader` in ascending virtual-address order in the `head_block` list, and call `coalesceFreeBlocks()`.
   - Update `kfree()` to validate `isValidHeapPtr(addr)` across both the `0x1000_0000` initial arena and `[KERNEL_HEAP_EXT_BASE, heap_ext_top)`, and keep `coalesceFreeBlocks()` checking exact adjacency (`@intFromPtr(next_blk) == @intFromPtr(block) + HEADER_SIZE + block.size`) so the two discontiguous arenas never merge across the gap.
   - Implement `resizeFn` for in-place shrinking (splitting off a tail free block when remaining `>= HEADER_SIZE + 32`) and in-place growth into an immediately adjacent free block (`next_blk.is_free` and contiguous).

2. **Step 2: Explicit-Buffer Streaming (`src/io/stream.zig`)**
   - Implement `ByteReader` (`readSlice`, `takeByte`, `readAll`, `discard`, `fill`, `buffered`) and `ByteWriter` (`writeAll`, `writeByte`, `flush`, `unusedCapacitySlice`) with clean partial-I/O handling and zero hidden globals.

3. **Step 3: Polymorphic VTables & Mount Routing (`src/fs/ops.zig`)**
   - Define `WaitReason`, `IoStatus`, `FileOps`, `VfsOps`, `MountEntry`, `ResolvedMount`, and `MountTable`.
   - Enforce boundary-safe longest-prefix matching in `MountTable.resolveMount(norm_path)`: match empty prefix `""` (length 0) only as fallback; match non-empty prefix `p` iff `std.mem.eql(u8, norm_path, p)` or `(std.mem.startsWith(u8, norm_path, p) and norm_path[p.len] == '/')`.

4. **Step 4: Dynamic `AddressSpace` Pool (`src/mm/vma.zig`)**
   - Replace fixed `spaces: [16]AddressSpace` with `var pool_alloc: std.mem.Allocator` + `var spaces: std.ArrayListUnmanaged(?*AddressSpace) = .empty`.
   - Provide `initWithAllocator(alloc)`, `init()` (using `heap.allocator()`), and `deinit()` (destroying all non-null slots via `pool_alloc.destroy` and freeing `spaces` array).
   - Guard `vmm.destroyUserPml4(pml4)` on `release()` with `if (builtin.os.tag == .freestanding)` or keep `pml4 == 0` in host unit tests so host tests run with zero kernel MMU hardware dependencies.

5. **Step 5: Dynamic `VfsTable`, Geometric File Growth, and Concrete `FileOps` (`src/fs/vfs.zig`)**
   - Move `VfsNode` storage into `VfsTable` (`std.ArrayListUnmanaged(VfsNode)` + `MountTable`), retaining global wrapper functions delegating to `default_vfs` initialized via `vfs.init()` (`heap.allocator()`) or `vfs.initWithAllocator(alloc)`.
   - Replace linear `alignForward(..., 256)` file growth in `writeNode()` with geometric doubling starting at `INITIAL_RW_CAP = 4096`: compute `new_cap` by doubling until `>= end_pos` (clamped at `MAX_FILE_SIZE = 16 MiB`), reallocate + zero new tail + preserve `static_data` when transitioning from static RO initramfs data to RW heap buffer, then copy `src`.
   - Reclaim dynamic `rw_data` immediately in `truncateNode`, `unlinkNode`, `registerNode` (on replacement), and `unmountChildNodes`.
   - Register `/dev/zero` (`S_IFCHR | 0o666`) alongside `/dev/null` in `vfs.init()`.
   - Register default mounts (`/`, `/proc`, `/dev`) in `MountTable` using clean RamFS/ProcFS/DevFS `VfsOps`.
   - Provide concrete `FileOps` (`REG_FILE_OPS`, `DEV_NULL_OPS`, `DEV_ZERO_OPS`) directly in `vfs.zig`, and gate/wire kernel-only device/IPC `FileOps` (`CONSOLE_OPS`, `PIPE_READ_OPS`, `PIPE_WRITE_OPS`, `SOCKET_OPS`, `BLKDEV_OPS`, `EPOLL_OPS`) cleanly so host tests do not link freestanding drivers/ASM.

6. **Step 6: `tarfs.zig` Dynamic Scan & Mount Integration**
   - Update `tarfs.syncToDisk()` to loop over `0..vfs.nodeCount()`.
   - Update `tarfs.mountFromDisk()` / unmount paths to register/unregister `/mnt` in `vfs.mountTable()`.

7. **Step 7: Dynamic Pointer-Stable `Task` Table & `procfs.zig` (`src/proc/task.zig`, `src/fs/procfs.zig`, `futex.zig`, `tty.zig`)**
   - Replace `tasks: [16]Task` and `task_kernel_stacks` with `var task_slots: std.ArrayListUnmanaged(?*Task) = .empty`.
   - Implement `allocTaskSlot()`: first call `reapDeadThreads()`, scan for a `null` slot or `.UNUSED` slot, else allocate a new `*Task` + `64 KiB` 16-byte aligned kernel stack via `heap.allocator()`, copy nothing stale, append pointer to `task_slots`, and return `(idx, task_ptr)`.
   - Implement `freeTaskSlot(idx)`: never called on `current_task_idx`; releases `kernel_stack_base`, destroys `*Task`, sets `task_slots.items[idx] = null`.
   - When a thread exits (`exitCurrentTask` or `terminateCurrentTaskBySignal` when `cur.is_thread`): mark `cur.state = .DEAD_THREAD` AFTER releasing/switching away safely from shared `CR3` or defer `freeTaskSlot(idx)` to `reapDeadThreads()` (never freeing `cur`'s active kernel stack while running on it!).
   - Migrate `procfs.zig`: eliminate `proc_stat_bufs`, `proc_status_bufs`, `proc_cmdline_bufs`; iterate `vfs.nodesSlice()` (calling `node.reset(vfs.activeAllocator())` when purging stale numeric `/proc/[pid]/...` nodes!) and `task.slotsSlice()` (skipping `null`, `.UNUSED`, and `.DEAD_THREAD` tasks), format into `t.proc_stat_buf` / `t.proc_status_buf` / `t.proc_cmdline_buf`, and generate `/proc/mounts` from `vfs.mountTable().listMounts()`.
   - Update all remaining `task.tasks` sites in `futex.zig`, `tty.zig`, `mod.zig`, `sys_proc.zig`, `sys_ipc.zig`, `sys_time.zig` to use `task.slotsSlice()`, `task.getTaskAt(idx)`, and `task.getSavedFrame(idx)`.

8. **Step 8: `FileOps` + `ByteReader`/`ByteWriter` Syscall Dispatch (`src/personality/linux/sys_fs.zig` & FD Producers)**
   - Ensure `open`/`openat` assign `.ops` on `FdEntry`:
     * `/dev/null` -> `&vfs.DEV_NULL_OPS`
     * `/dev/zero` -> `&vfs.DEV_ZERO_OPS`
     * `/dev/tty`, `/dev/console` -> `CONSOLE_OPS`
     * `/dev/vda` -> `BLKDEV_OPS`
     * regular files & directories -> `&vfs.REG_FILE_OPS`
   - Ensure `pipe`/`pipe2`, `socket`/`socketpair`/`accept`/`accept4`, and `epoll_create`/`epoll_create1` populate `.ops` (or fall back via `FdKind` adapter) on newly created `FdEntry` slots.
   - Refactor `readFdToUser`, `writeUserToFd`, `handlePread64`, `handleLseek`, `handleFstat`, `handleGetdents64`, `handleIoctl`, `retainFd`, and `closeFdEntry` in `sys_fs.zig` to dispatch uniformly through `FileOps` + `ByteReader` / `ByteWriter` over `uaccess` staging buffers, mapping `.would_block` -> task `WaitReason` sleep states cleanly.

9. **Step 9: `src/main.zig` Boot Order & `.TASK_024` Wiring**
   - Add `.TASK_024` to `TaskId` and add `comptime` `std.testing.refAllDecls` for `stream` and `fs_ops`.
   - Fix initialization order in `runTask004`, `runTask005`, and `runFullKernel`: `pmm.init() -> vmm.init() -> heap.init() -> vma.init() -> ... -> vfs.init() -> task.init()`.

10. **Step 10: Host Unit Tests & QEMU Scale Challenger (`src/host_tests.zig`, `src/user/vfs_scale_test.zig`, `scripts/verify_qemu.sh`)**
    - Add Tier 1 host unit tests with `std.testing.allocator` in `src/host_tests.zig`.
    - Create `src/user/vfs_scale_test.zig` testing >32 concurrent processes, >256 VFS files, >1.5 MiB file R/W, `/dev/null`, `/dev/zero`, and `/proc/[pid]/stat`.
    - Wire `/bin/vfs_scale_test` and `24)` in `scripts/verify_qemu.sh`.

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **Shared Upper-Half Heap `PDPT` Before Any User `CR3`:** `PML4[274]` (`KERNEL_HEAP_EXT_BASE`) MUST be pre-allocated inside `vmm.init()`. If created lazily on first `growHeap()` after processes exist, already-forked user PML4s would lack `PML4[274]` and fault on kernel heap access during syscalls!
2. **`TASK-003` Coalescing Preservation:** Keep `KERNEL_HEAP_START = 0x1000_0000` (`256 KiB`) separate and untouched during `heap.init()` so `slice2_addr == slice1_addr` passes unchanged.
3. **Pointer Stability on Dynamic Tables:** Never convert `ArrayListUnmanaged(?*Task)` or `ArrayListUnmanaged(?*AddressSpace)` to value arrays (`ArrayListUnmanaged(Task)`), because a `fork()`/`clone()` table reallocation while holding `cur_task = task.currentTask()` would invalidate `cur_task`.
4. **Never Free Active Thread Stack:** Dying `CLONE_VM` threads MUST enter `.DEAD_THREAD` and be freed strictly by `reapDeadThreads()` when `idx != current_task_idx`.
5. **Initialization Order Fix (`heap.init()` BEFORE `vma.init()`):** Every kernel entry function in `src/main.zig` MUST initialize `heap.init()` before `vma.init()`, `vfs.init()`, and `task.init()`.
6. **Geometric Growth & Reclaim:** Multi-MiB file writes MUST use power-of-2 doubling (`>= 4096`), and `unlinkNode` / `truncateNode` / `procfs` stale purge MUST free dynamic node buffers immediately.
7. **Acyclic DAG (`WaitReason`):** `src/fs/ops.zig` MUST NOT import `src/proc/task.zig`.
8. **Phase 1 `adversarial_task9_test.zig` Note:** Challenge 2 of `adversarial_task9_test.zig` explicitly asserted the legacy `65536`-byte `-ENOSPC` boundary; `TASK-024` intentionally supersedes that `64 KiB` cap while `run_regression.sh --stage TASK-020` stays 100% passing.
9. **Zig `0.17.1` `-O Debug` Multiplication Trap:** Always cast `@min(...)` operands explicitly to `usize`/`u64` or use `std.math.mul` to avoid comptime range-narrowing integer panics.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Documentation, license/binary, and ASCII integrity gates
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host unit tests (zig build test with std.testing.allocator leak checks)
zig build test

# Tier 2: QEMU verification (TASK-024 challenger, CoW regression, full Phase 1 regression)
./scripts/verify_qemu.sh TASK-024 20
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-024 20
./scripts/verify_qemu.sh TASK-023 15
./scripts/verify_qemu.sh TASK-022 15
./scripts/run_regression.sh --stage TASK-020 --timeout 25
./scripts/preflight_check.sh
```

### 6.2 Concrete Test Suites & Pass Criteria

* **Tier 1 (`zig build test` in `src/host_tests.zig`):**
  * `ByteReader` & `ByteWriter` partial reads/writes, EOF, `takeByte`, `discard`, `flush`, and `ShortWrite` error handling PASS.
  * `MountTable` longest-prefix routing (`"/"`, `"proc"`, `"mnt"`, boundary non-match `"mnt2/x"` -> `"/"`), unmount, and `-EBUSY` duplicate PASS.
  * `VfsTable` creates `> 300` files, lists via `readDirEntries64`, writes and verifies a `> 1.5 MiB` file in `4 KiB` chunks, truncates, unlinks, and passes `std.testing.allocator` zero-leak check PASS.
  * `AddressSpace` pool allocates `> 40` simultaneous instances, exercises `retain`/`release`/reuse, and passes `std.testing.allocator` zero-leak check PASS.
* **Tier 2 (`src/user/vfs_scale_test.zig` under QEMU `TASK-024`):**
  1. **Concurrent Process Scaling (`> 32` Simultaneous Tasks):** Forks `36` live child processes (far exceeding legacy `MAX_TASKS = 16` and `MAX_ADDRESS_SPACES = 16`), coordinates readiness via pipe so all `36` children exist simultaneously, reads `/proc/[high_pid]/stat`, waits on every child, and verifies exit statuses `== 0`.
  2. **VFS Node Scaling (`> 256` Files):** Creates `/tmp/scale_dir` + `280` distinct files (exceeding legacy `MAX_VFS_NODES = 128`), reads contents back, enumerates all `280` entries via `getdents64`, and `unlink`s + `rmdir`s cleanly.
  3. **Multi-MiB File Growth (`> 1.5 MiB`):** Creates `/tmp/big_file.bin`, writes `1.5 MiB` (`1,572,864` bytes) in `4 KiB` deterministic chunks, checks `fstat.st_size`, `lseek`s to boundary/middle/start offsets and verifies byte patterns, reopens with `O_TRUNC` + checks reclaimed size `0`, then `unlink`s cleanly.
  4. **Device `FileOps` (`/dev/null` & `/dev/zero`):** Verifies `/dev/null` accepts writes returning exact count and reads `0` bytes (EOF), and `/dev/zero` fills reads with `0x00` and discards writes.
* **Expected QEMU Serial Output Markers (exit code `0`):**
  ```text
  [TINUX_TEST] START: TASK-024
  [VFS_SCALE] PASS: >32 simultaneous tasks & AddressSpaces verified
  [VFS_SCALE] PASS: >256 VFS nodes & getdents64 verified
  [VFS_SCALE] PASS: >1.5 MiB dynamic file write/seek/read/truncate verified
  [VFS_SCALE] PASS: /dev/null and /dev/zero FileOps verified
  [TINUX_TEST] PASS: TASK-024
  ```
* Zero unhandled `#PF`, `#GP`, heap corruption, or kernel panics across `128 MiB` and `256 MiB` QEMU configurations, `TASK-022`/`TASK-023`, and all `25` checks in `run_regression.sh --stage TASK-020`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If compilation, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-024

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / QEMU Boot / Concurrent Task Scale / Multi-MiB File Test]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / RIP, CR2, RSP]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on PML4[274] sharing, heap coalescing, deferred stack reclaim, or FileOps dispatch]
```
