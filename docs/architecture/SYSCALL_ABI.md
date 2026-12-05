# Tinux System Call ABI, Framekernel uaccess & Personality Specification

> **Purpose:**
> Authoritative architecture and interface specification for Tinux's Linux System V AMD64 system call ABI, the audited Framekernel `uaccess` Trusted Computing Base (TCB) boundary (`TASK-022`), the modular Linux ABI personality layer, and the `TASK-027` event notification descriptors (`eventfd`, `timerfd`, `signalfd`) and unified `poll`/`epoll` multiplexing contracts.

---

## 1. Architectural Principles

Tinux provides binary compatibility with the standard Linux x86_64 system call ABI. The kernel implements these functional interfaces completely from scratch in Zig and assembly based solely on normative public specifications, without copying code from Linux, GNU, BusyBox, Asterinas, Ginux, or any external repository.

Because system call numbers, register conventions, error numbers, and structure layouts represent non-copyrightable functional specifications, Tinux is distributed under a permissive dual license (`MIT OR Apache-2.0`).

Starting in Phase 2 (`TASK-022`), Tinux enforces a three-layer Framekernel + Personality separation (see [PHASE2_ARCHITECTURE.md](PHASE2_ARCHITECTURE.md)):

1. **Layer 1 -- Audited TCB (`src/arch/x86_64/`, `src/mm/uaccess.zig`, `src/mm/vmm.zig`):**
   * Owns all CPU instructions (`asm`), MSR access, page-table walks, and validated user-pointer transfers (`uaccess`).
2. **Layer 2 -- Safe Core Subsystems (`src/mm/`, `src/proc/`, `src/fs/`, `src/drivers/`, `src/net/`):**
   * Implements address spaces, tasks, signals, VFS, pipes, epoll, TTY, VirtIO devices, and networking over kernel slices and injected TCB interfaces.
3. **Layer 3 -- Modular Linux ABI Personality (`src/uapi/linux.zig`, `src/uapi/errno.zig`, `src/personality/linux/`):**
   * Translates System V AMD64 syscall numbers, flags, and `extern struct` UAPI layouts into Layer 2 core operations while validating every user pointer through Layer 1 `uaccess`.

Unmodified static and dynamic Linux binaries compiled with standard toolchains (Zig, GCC/musl, Clang, Rust) execute directly on Tinux.

---

## 2. Register Calling Conventions (x86_64)

Tinux follows the System V AMD64 ABI system call convention:

| Register | Role in Syscall Entry | Role in Syscall Exit |
| :---: | :--- | :--- |
| `RAX` | System call number | Return value (success >= 0, or negative errno) |
| `RDI` | Argument 0 | Callee scratch (restored or ignored) |
| `RSI` | Argument 1 | Callee scratch (restored or ignored) |
| `RDX` | Argument 2 | Callee scratch (restored or ignored) |
| `R10` | Argument 3 (replaces `RCX`) | Callee scratch (restored or ignored) |
| `R8` | Argument 4 | Callee scratch (restored or ignored) |
| `R9` | Argument 5 | Callee scratch (restored or ignored) |
| `RCX` | Clobbered by CPU (saves user `RIP`) | Restored from saved frame |
| `R11` | Clobbered by CPU (saves user `RFLAGS`) | Restored from saved frame |
| `RBX`, `RBP`, `R12..R15`, `RSP` | Preserved across calls | Preserved across calls |

### Note on `R10`
In standard user-space C function calls, the fourth parameter is passed in `RCX`. When invoking the `SYSCALL` instruction, hardware overwrites `RCX` with the return address (`RIP`) and `R11` with `RFLAGS`. Userland syscall stubs therefore place the fourth argument in `R10` before executing `syscall`.

---

## 3. Syscall Frame Layout (`src/arch/x86_64/syscall.zig`)

When a system call enters `syscallEntry` ([syscall_entry.S](../../src/arch/x86_64/syscall_entry.S)), the low-level assembly stub switches to the kernel stack and pushes a 128-byte `SyscallFrame`:

```zig
pub const SyscallFrame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    rbp: u64,
    rbx: u64,
    r9: u64,
    r8: u64,
    r10: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,
    rax: u64,
    user_rflags: u64,
    user_rip: u64,
    user_rsp: u64,

    comptime {
        std.debug.assert(@sizeOf(SyscallFrame) == 128);
        std.debug.assert(@offsetOf(SyscallFrame, "rax") == 96);
        std.debug.assert(@offsetOf(SyscallFrame, "user_rip") == 112);
        std.debug.assert(@offsetOf(SyscallFrame, "user_rsp") == 120);
    }
};
```

Returning `*SyscallFrame` from `syscallDispatch` enables seamless context switching, blocking syscall restarts (rewinding `frame.user_rip -= 2` over the 2-byte `0F 05` `syscall` opcode), and asynchronous `rt_sigreturn` / `execve` register replacement.

---

## 4. Return Values and Error Code Convention

System call return values are placed in `RAX`:
* **Success:** `RAX >= 0` (byte count transferred, file descriptor index, PID, or mapped virtual address).
* **Failure:** `RAX` holds `-errno` in `-4095 .. -1`. C libraries (musl/glibc) detect negative values in `[-4095, -1]`, store `-RAX` into thread-local `errno`, and return `-1`.

Common error codes defined in `src/uapi/errno.zig`:
* `-EPERM` (1): Operation not permitted.
* `-ENOENT` (2): No such file or directory.
* `-ESRCH` (3): No such process.
* `-EBADF` (9): Bad file descriptor.
* `-ENOMEM` (12): Out of memory.
* `-EACCES` (13): Permission denied.
* `-EFAULT` (14): Bad address (non-canonical, kernel range, unmapped page, or missing read/write permission).
* `-EXDEV` (18): Cross-filesystem link or rename attempted across distinct mounts.
* `-EINVAL` (22): Invalid argument.
* `-ENAMETOOLONG` (36): User string or path exceeds kernel buffer limit (`MAX_USER_CSTRING_LEN`).
* `-ENOSYS` (38): System call number or sub-command not implemented.
* `-ELOOP` (40): Too many levels of symbolic links encountered (`> 8` hops).

---

## 5. Framekernel TCB & `uaccess` Boundary (`src/mm/uaccess.zig`)

Inspired conceptually by Asterinas's minimal audited TCB, `src/mm/uaccess.zig` is the **sole authorized gateway** for all kernel accesses to user-space virtual memory.

### 5.1 Address Constants & Types

| Symbol | Value / Definition | Purpose |
| :--- | :--- | :--- |
| `USER_ADDR_MIN` | `0x1000` | Low NULL-guard page floor (`0x0000 .. 0x0FFF` forbidden) |
| `USER_ADDR_MAX` | `0x0000_8000_0000_0000` | Exclusive canonical x86_64 lower-half ceiling |
| `MAX_USER_CSTRING_LEN` | `4096` | Default hard cap for bounded NUL-terminated string copies |
| `AccessMode` | `enum { read, write }` | Required PTE access permission for a transfer |
| `AccessError` | `error{ EFAULT, ENAMETOOLONG }` | Typed failure set mapped via `errno.toReturn` |

### 5.2 Four-Layer Safety Invariants

1. **Pure Canonical & Overflow Bounds (`validateRangeBounds`):**
   * `len == 0` returns `true` (preserving POSIX zero-length `read`/`write` semantics without dereferencing user pointers).
   * Rejects `addr < USER_ADDR_MIN` or `addr >= USER_ADDR_MAX`.
   * Computes `end_addr = std.math.add(usize, addr, len - 1) catch return false` and rejects `end_addr >= USER_ADDR_MAX`.
   * Pure integer arithmetic with zero hardware dependency, tested directly on host via `zig build test`.
2. **Per-Page PTE Permission Walk (`validatePagesWith`, `validateUserRange`, `validateUserRangeIn`):**
   * Walks every 4 KiB page from `addr & ~0xFFF` through `(addr + len - 1) & ~0xFFF`.
   * Requires `PTE_PRESENT | PTE_USER` for `.read` access, and additionally requires `PTE_WRITABLE` for `.write` access (preventing kernel writes into read-only user segments or unwritable pages).
   * `validatePagesWith` accepts an injected page-flag lookup callback so multi-page edge cases and missing/non-writable PTE rejections are host-unit-testable without hardware MMU state.
3. **Alignment-Safe Typed Transfers (`copyFromUser`, `copyToUser`, `copyToUserIn`, `readStruct`, `writeStruct`, `writeStructIn`, `copyCString`, `copyCStringPreview`, `copyCStringArray`):**
   * User pointers are never cast to aligned kernel struct pointers (`@as(*T, @ptrFromInt(...))`), eliminating Zig safety panics on misaligned Ring 3 buffers.
   * `readStruct` and `writeStruct` transfer exact `std.mem.asBytes(&val)` chunks through page-validated byte copies.
   * `copyCString` validates each page before reading bytes up to the NUL terminator, returning `error.EFAULT` on invalid memory or `error.ENAMETOOLONG` when `out_buf.len` is exhausted without hitting NUL.
   * `copyToUserIn` / `writeStructIn` accept an explicit `pml4_phys` for cross-address-space writes (such as `CLONE_CHILD_SETTID` before task activation or `SYS_EXIT` `clear_child_tid`).
4. **SMAP & Fault-Fixup Hardening Seam (`TASK-034`):**
   * Because all user reads/writes flow solely through `src/mm/uaccess.zig`, `TASK-034` can enable `CR4.SMAP` (`stac`/`clac`) and exception-table fault recovery inside this single file without modifying any Layer 2 or Layer 3 code.

### 5.3 Strictly Enforced Layer Rules

* **Zero Raw `@ptrFromInt` Above Layer 1 User/MM TCB:**
  * `src/personality/linux/*.zig`, `src/syscall/*.zig`, `src/drivers/tty.zig`, `src/proc/signal.zig`, and user-memory accesses in `src/proc/task.zig` MUST NOT contain `@ptrFromInt` on user addresses.
  * Note: `tty.handleIoctl` calls `uaccess.readStruct` / `uaccess.writeStruct` directly (removing its legacy `is_valid_buf_fn` callback); `signal.zig` replaces local `validateUserAddress` with `uaccess`.
* **Zero Inline `asm` Outside Layer 1:**
  * `src/personality/linux/*.zig` and `src/syscall/*.zig` (`profiler.zig`, `dispatch.zig`) MUST NOT contain `asm`.
  * `readTsc()` and `cpuRelax()` ("pause") live in Layer 1 `src/arch/x86_64/io.zig`.

---

## 6. Modular Linux Personality Architecture (`src/personality/linux/` & `src/uapi/linux.zig`)

Inspired conceptually by Ginux's separation of Linux personality handlers from core kernel primitives, the monolithic 3,130-line `src/syscall/dispatch.zig` is decomposed into a clean Layer 3 package backed by canonical UAPI structs in `src/uapi/linux.zig`.

### 6.1 Module Boundary & Call Flow

```text
  src/arch/x86_64/syscall_entry.S  (assembly SYSCALL/SYSRET frame save/restore)
                |
                v  export fn syscallDispatch(*SyscallFrame) *SyscallFrame
  src/syscall/dispatch.zig         (thin compatibility facade < 50 LOC)
                |
                v
  src/personality/linux/mod.zig    (phased labeled switch + strace + profiler)
      |         |          |          |          |          |
      v         v          v          v          v          v
   sys_fs    sys_mm    sys_proc   sys_ipc    sys_net    sys_time
    (47)       (4)       (28)       (19)       (14)        (10)
      \         |          |          |          |         /
       +--------+----------+----------+----------+--------+
                |                                |
                v                                v
   Layer 2: vfs, pipe, epoll,      Layer 1: mm/uaccess.zig, mm/vmm.zig,
            tty, task, signal,              arch/x86_64/io.zig (readTsc, cpuRelax)
            futex, socket, netstack
```

### 6.2 Acyclic Import DAG

Strict layering eliminates the Phase 1 `dispatch.zig <-> strace.zig` circular dependency:

1. `src/arch/x86_64/io.zig` -> no Layer 2/3 imports.
2. `src/uapi/errno.zig`, `src/uapi/linux.zig` -> `arch/x86_64/syscall.zig` (for `SyscallFrame` in `SignalFrame`) and `std` only.
3. `src/mm/uaccess.zig` -> `mm/vmm.zig`, `uapi/errno.zig` (pure host helpers do not touch hardware registers).
4. `src/syscall/strace.zig`, `src/syscall/profiler.zig` -> `arch/x86_64/io.zig`, `mm/uaccess.zig`, `uapi/linux.zig`, `proc/task.zig` (NO import of `dispatch.zig` or `personality/`).
5. `src/personality/linux/sys_{fs,mm,net,time}.zig` -> Layer 2 subsystems + Layer 1 `uaccess` + `uapi/linux.zig` (no reverse edges).
6. `src/personality/linux/sys_ipc.zig` -> may call `sys_fs.retainFd` / `sys_fs.closeFdEntry` (one-way).
7. `src/personality/linux/sys_proc.zig` -> may call `sys_fs` (`close`/`fd` helpers) and `sys_mm` (`initBrk` / `next_mmap` defaults) + `sys_ipc` (exit signals if needed), strictly one-way (no module imports `sys_proc.zig`).
8. `src/personality/linux/mod.zig` -> imports the 6 `sys_*.zig` modules, `strace`, `profiler`, `task`, `signal`.
9. `src/syscall/dispatch.zig` -> thin facade forwarding `syscallDispatch` and compatibility symbols (`setCurrentTestName`, `initBrk`, `validateUserBuffer`, `readUserCString`) to `personality/linux/mod.zig`, `sys_mm.zig`, and `uaccess.zig`.

### 6.3 Labeled-Switch Control Flow, `@branchHint`, and `-O Debug` Stack Discipline

`personality/linux/mod.zig` replaces boolean `do_block` flags with an explicit outcome union and Zig `0.17.1` labeled state machine:

```zig
pub const SyscallOutcome = union(enum) {
    ret: isize,
    block: void,
    switch_frame: *SyscallFrame,
};

const DispatchPhase = enum {
    route,
    block_task,
    finalize,
};
```

* **`route` phase:** Routes `frame.rax` to the owning `noinline fn dispatch(num: u64, frame: *SyscallFrame) SyscallOutcome` domain handler. Unrecognized syscall numbers take an `else =>` arm annotated with `@branchHint(.cold)` returning `.{ .ret = errno.toReturn(.ENOSYS) }`.
* **`block_task` phase (`@branchHint(.cold)`):** Rewinds `frame.user_rip -= 2`, saves `cur_task.saved_frame = frame`, schedules the next runnable task via `task.scheduleNextOrWait()`, activates it, and returns `signal.deliverPendingSignals(...)`.
* **`finalize` phase:** Writes `@as(u64, @bitCast(ret))` to `frame.rax`, records TSC cycles in `profiler` and trace events in `strace` when `pid`/`rip` match the entry task, and delivers pending signals before `sysretq`.
* **`switch_frame` direct return:** Used by `sys_exit`, `sys_exit_group`, `sys_execve`, `sys_rt_sigreturn`, and futex wait switches that directly replace the returning `*SyscallFrame`.

**Stack Frame Budget Rule (`-O Debug`):** Each domain module uses `pub noinline fn dispatch(...)` and keeps per-call scratch buffers bounded (e.g. a 4 KiB I/O staging buffer or 4 KiB packed `execve` string pool in leaf helpers rather than multiple simultaneous arrays inside one switch body) so LLVM `-O Debug` total kernel stack depth stays well below `task.KERNEL_STACK_SIZE` (64 KiB).

---

## 7. Complete Supported System Call Table (122 Syscalls by Domain)

All **122** Linux x86_64 syscalls implemented in Tinux are partitioned across the six Layer 3 domain modules without altering Phase 1 syscall numbers or behavior.

### 7.1 `sys_fs.zig` -- Filesystem, Descriptors & TTY I/O (47 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 0 | `sys_read` | `fd: i32, buf: [*]u8, count: usize` | Read bytes via `uaccess.copyToUser` |
| 1 | `sys_write` | `fd: i32, buf: [*]const u8, count: usize` | Write bytes via `uaccess.copyFromUser` |
| 2 | `sys_open` | `path: [*:0]const u8, flags: u32, mode: u32` | Open or create file node |
| 3 | `sys_close` | `fd: i32` | Release open descriptor & retain count |
| 4 | `sys_stat` | `path: [*:0]const u8, statbuf: *LinuxStat` | Query file metadata by path |
| 5 | `sys_fstat` | `fd: i32, statbuf: *LinuxStat` | Query file metadata by descriptor |
| 6 | `sys_lstat` | `path: [*:0]const u8, statbuf: *LinuxStat` | Query link/file metadata without following trailing symlink (`AT_SYMLINK_NOFOLLOW`) |
| 8 | `sys_lseek` | `fd: i32, offset: i64, whence: u32` | Reposition file offset |
| 16 | `sys_ioctl` | `fd: i32, request: u64, arg: usize` | TTY/device ioctl requests |
| 17 | `sys_pread64` | `fd: i32, buf: [*]u8, count: usize, pos: usize` | Positional read without updating offset |
| 18 | `sys_pwrite64` | `fd: i32, buf: [*]const u8, count: usize, pos: usize` | Positional write without updating file descriptor offset |
| 19 | `sys_readv` | `fd: i32, iov: [*]const LinuxIovec, iovcnt: i32` | Scatter read across validated iovecs |
| 20 | `sys_writev` | `fd: i32, iov: [*]const LinuxIovec, iovcnt: i32` | Gather write across validated iovecs |
| 21 | `sys_access` | `path: [*:0]const u8, mode: u32` | Check file accessibility |
| 32 | `sys_dup` | `oldfd: i32` | Duplicate descriptor to lowest unused slot |
| 33 | `sys_dup2` | `oldfd: i32, newfd: i32` | Duplicate descriptor to specific slot |
| 72 | `sys_fcntl` | `fd: i32, cmd: i32, arg: u64` | Descriptor flags & duplication control |
| 74 | `sys_fsync` | `fd: i32` | Flush dirty storage blocks (`ext2`/`tarfs`/blk) to media |
| 75 | `sys_fdatasync` | `fd: i32` | Flush file data & storage blocks (`ext2`/`tarfs`/blk) to media |
| 76 | `sys_truncate` | `path: [*:0]const u8, length: i64` | Resize named regular file (`ext2` or `rootfs`) |
| 77 | `sys_ftruncate` | `fd: i32, length: i64` | Resize open writable file descriptor to exact length |
| 79 | `sys_getcwd` | `buf: [*]u8, size: usize` | Copy task working directory string |
| 80 | `sys_chdir` | `path: [*:0]const u8` | Change task working directory |
| 82 | `sys_rename` | `oldpath: [*:0]const u8, newpath: [*:0]const u8` | Atomically rename or move file/directory within mount |
| 83 | `sys_mkdir` | `path: [*:0]const u8, mode: u32` | Create directory node |
| 84 | `sys_rmdir` | `path: [*:0]const u8` | Remove empty directory |
| 85 | `sys_creat` | `path: [*:0]const u8, mode: u32` | Create and open writable file |
| 87 | `sys_unlink` | `path: [*:0]const u8` | Unlink path entry |
| 88 | `sys_symlink` | `target: [*:0]const u8, linkpath: [*:0]const u8` | Create symbolic link pointing to `target` |
| 89 | `sys_readlink` | `path: [*:0]const u8, buf: [*]u8, bufsiz: usize` | Read symbolic link target |
| 162 | `sys_sync` | `void` | Flush all filesystems and block cache |
| 165 | `sys_mount` | `src: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u64, data: usize` | Mount filesystem (`tarfs` or `ext2`) |
| 166 | `sys_umount2` | `target: [*:0]const u8, flags: i32` | Sync and unmount filesystem |
| 217 | `sys_getdents64` | `fd: i32, dirp: [*]u8, count: usize` | Read directory entries (`linux_dirent64`) |
| 257 | `sys_openat` | `dfd: i32, path: [*:0]const u8, flags: u32, mode: u32` | Open relative to directory fd |
| 258 | `sys_mkdirat` | `dfd: i32, path: [*:0]const u8, mode: u32` | Create directory relative to dir fd |
| 262 | `sys_newfstatat` | `dfd: i32, path: [*:0]const u8, statbuf: *LinuxStat, flags: i32` | Query stat relative to dir fd (`AT_EMPTY_PATH` / `AT_SYMLINK_NOFOLLOW`) |
| 263 | `sys_unlinkat` | `dfd: i32, path: [*:0]const u8, flags: i32` | Unlink file/dir relative to dir fd |
| 264 | `sys_renameat` | `olddfd: i32, oldpath: [*:0]const u8, newdfd: i32, newpath: [*:0]const u8` | Rename relative to directory file descriptors |
| 266 | `sys_symlinkat` | `target: [*:0]const u8, newdfd: i32, linkpath: [*:0]const u8` | Create symbolic link relative to `newdfd` |
| 267 | `sys_readlinkat` | `dfd: i32, path: [*:0]const u8, buf: [*]u8, bufsiz: usize` | Read symlink target relative to dir fd |
| 269 | `sys_faccessat` | `dfd: i32, path: [*:0]const u8, mode: u32` | Check accessibility relative to dir fd |
| 280 | `sys_utimensat` | `dfd: i32, path: ?[*:0]const u8, times: ?*[2]LinuxTimespec, flags: i32` | Update/validate file timestamps |
| 292 | `sys_dup3` | `oldfd: i32, newfd: i32, flags: i32` | Duplicate fd with `O_CLOEXEC` validation |
| 316 | `sys_renameat2` | `olddfd: i32, oldpath: [*:0]const u8, newdfd: i32, newpath: [*:0]const u8, flags: u32` | Extended rename supporting `RENAME_NOREPLACE` |
| 332 | `sys_statx` | `dfd: i32, path: [*:0]const u8, flags: u32, mask: u32, statxbuf: usize` | Extended stat (deferred `ENOSYS` stub) |
| 439 | `sys_faccessat2` | `dfd: i32, path: [*:0]const u8, mode: u32, flags: i32` | Extended relative accessibility check |

### 7.2 `sys_mm.zig` -- Virtual Memory Management (4 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 9 | `sys_mmap` | `addr: usize, len: usize, prot: i32, flags: i32, fd: i32, off: u64` | Map anonymous or file-backed pages |
| 10 | `sys_mprotect` | `addr: usize, len: usize, prot: i32` | Update VMA/PTE protections with cross-CPU TLB shootdown (`TASK-023`/`TASK-026`) |
| 11 | `sys_munmap` | `addr: usize, len: usize` | Unmap user VMA/PTE ranges with batched TLB shootdown & page refcount release (`TASK-023`/`TASK-026`) |
| 12 | `sys_brk` | `brk: usize` | Adjust process program break |

### 7.3 `sys_proc.zig` -- Process Lifecycle, Credentials & Scheduling (28 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 24 | `sys_sched_yield` | `void` | Yield CPU timeslice |
| 39 | `sys_getpid` | `void` | Return thread group ID (`tgid`) |
| 56 | `sys_clone` | `flags: u64, stack: usize, ptid: *i32, ctid: *i32, tls: usize` | Create thread (`CLONE_VM`/`CLONE_THREAD`) or process |
| 57 | `sys_fork` | `void` | Duplicate calling process |
| 58 | `sys_vfork` | `void` | Duplicate process via fork path |
| 59 | `sys_execve` | `path: [*:0]const u8, argv: [*][*:0]const u8, envp: [*][*:0]const u8` | Load ELF / `#!` interpreter and replace image |
| 60 | `sys_exit` | `status: i32` | Terminate calling thread |
| 61 | `sys_wait4` | `pid: i32, status: ?*i32, options: i32, rusage: ?*anyopaque` | Reap child status with `uaccess.writeStruct` |
| 63 | `sys_uname` | `buf: *LinuxUtsname` | Fill system identity fields via `uaccess.writeStruct` |
| 102 | `sys_getuid` | `void` | Return real UID (`0`) |
| 104 | `sys_getgid` | `void` | Return real GID (`0`) |
| 107 | `sys_geteuid` | `void` | Return effective UID (`0`) |
| 108 | `sys_getegid` | `void` | Return effective GID (`0`) |
| 109 | `sys_setpgid` | `pid: i32, pgid: i32` | Set process group ID |
| 110 | `sys_getppid` | `void` | Return parent PID |
| 111 | `sys_getpgrp` | `void` | Return current process group ID |
| 112 | `sys_setsid` | `void` | Create new session / process group |
| 121 | `sys_getpgid` | `pid: i32` | Query process group ID of `pid` |
| 158 | `sys_arch_prctl` | `code: i32, addr: usize` | Configure or read user `FS_BASE` (TLS) |
| 186 | `sys_gettid` | `void` | Return kernel thread ID (`pid`) |
| 203 | `sys_sched_setaffinity` | `pid: i32, cpusetsize: usize, mask: *const u64` | Update CPU affinity mask and trigger immediate cross-CPU migration (`TASK-026`) |
| 204 | `sys_sched_getaffinity` | `pid: i32, cpusetsize: usize, mask: *u64` | Write online CPU mask via `uaccess` |
| 218 | `sys_set_tid_address` | `tidptr: usize` | Register `clear_child_tid` pointer |
| 231 | `sys_exit_group` | `status: i32` | Terminate all threads in process group |
| 273 | `sys_set_robust_list` | `head: usize, len: usize` | Robust futex list registration stub |
| 302 | `sys_prlimit64` | `pid: i32, resource: u32, new_rlim: usize, old_rlim: usize` | Resource limit stub |
| 309 | `sys_getcpu` | `cpu: ?*u32, node: ?*u32, tcache: usize` | Query LAPIC CPU ID & NUMA node `0` |
| 318 | `sys_getrandom` | `buf: [*]u8, buflen: usize, flags: u32` | Fill entropy bytes via `uaccess.copyToUser` |

### 7.4 `sys_ipc.zig` -- Signals, Pipes, Event Descriptors, Futex & Polling (19 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 7 | `sys_poll` | `fds: [*]LinuxPollFd, nfds: usize, timeout: i32` | Poll descriptor readiness via unified `FileOps.poll` with blocking timeout (`-1`, `0`, `>0` ms) |
| 13 | `sys_rt_sigaction` | `sig: i32, act: ?*const KernelSigAction, oldact: ?*KernelSigAction, sigsetsize: usize` | Inspect/update signal disposition |
| 14 | `sys_rt_sigprocmask` | `how: i32, set: ?*const u64, oldset: ?*u64, sigsetsize: usize` | Inspect/update blocked signal bitmask |
| 15 | `sys_rt_sigreturn` | `void` | Restore saved context from user signal frame |
| 22 | `sys_pipe` | `pipefd: *[2]i32` | Create unidirectional pipe pair |
| 34 | `sys_pause` | `void` | Sleep until deliverable signal arrives |
| 62 | `sys_kill` | `pid: i32, sig: i32` | Queue POSIX signal to target task or group |
| 202 | `sys_futex` | `uaddr: *i32, op: i32, val: i32, timeout: usize, uaddr2: usize, val3: i32` | Fast userspace wait/wake synchronization |
| 213 | `sys_epoll_create` | `size: i32` | Allocate epoll instance (`size > 0`) |
| 232 | `sys_epoll_wait` | `epfd: i32, events: [*]LinuxEpollEvent, maxevents: i32, timeout: i32` | Wait for registered epoll readiness (`EPOLLET`/`EPOLLONESHOT` & ms timeout) |
| 233 | `sys_epoll_ctl` | `epfd: i32, op: i32, fd: i32, event: ?*const LinuxEpollEvent` | Add/modify/remove epoll interest |
| 271 | `sys_ppoll` | `fds: [*]LinuxPollFd, nfds: usize, tmo: ?*const LinuxTimespec, sigmask: ?*const u64, sigsetsize: usize` | Poll descriptor readiness with `timespec` timeout and atomic `sigmask` swap |
| 281 | `sys_epoll_pwait` | `epfd: i32, events: [*]LinuxEpollEvent, maxevents: i32, timeout: i32, sigmask: ?*const u64, sigsetsize: usize` | Wait for epoll readiness with atomic `sigmask` swap during sleep |
| 282 | `sys_signalfd` | `fd: i32, mask: *const u64, sizemask: usize` | Create or update signal notification descriptor |
| 284 | `sys_eventfd` | `initval: u32` | Create event counter descriptor (`flags=0`) |
| 289 | `sys_signalfd4` | `fd: i32, mask: *const u64, sizemask: usize, flags: i32` | Create/update signalfd with `SFD_NONBLOCK`/`SFD_CLOEXEC` |
| 290 | `sys_eventfd2` | `initval: u32, flags: i32` | Create eventfd with `EFD_SEMAPHORE`/`EFD_NONBLOCK`/`EFD_CLOEXEC` |
| 291 | `sys_epoll_create1` | `flags: i32` | Allocate epoll instance with `EPOLL_CLOEXEC` |
| 293 | `sys_pipe2` | `pipefd: *[2]i32, flags: i32` | Create pipe pair with `O_CLOEXEC`/`O_NONBLOCK` |

### 7.5 `sys_net.zig` -- BSD Sockets & Networking (14 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 41 | `sys_socket` | `domain: i32, type: i32, protocol: i32` | Allocate `AF_INET` or `AF_UNIX` socket fd |
| 42 | `sys_connect` | `fd: i32, addr: *const SockAddr, addrlen: u32` | Connect loopback, UNIX, or remote UDP peer |
| 43 | `sys_accept` | `fd: i32, addr: ?*SockAddr, addrlen: ?*u32` | Accept pending connection |
| 44 | `sys_sendto` | `fd: i32, buf: [*]const u8, len: usize, flags: i32, dest: ?*const SockAddr, dlen: u32` | Transmit stream bytes or UDP datagram |
| 45 | `sys_recvfrom` | `fd: i32, buf: [*]u8, len: usize, flags: i32, src: ?*SockAddr, slen: ?*u32` | Receive stream bytes or UDP datagram |
| 48 | `sys_shutdown` | `fd: i32, how: i32` | Shutdown full-duplex socket halves |
| 49 | `sys_bind` | `fd: i32, addr: *const SockAddr, addrlen: u32` | Bind local IPv4 port or UNIX path |
| 50 | `sys_listen` | `fd: i32, backlog: i32` | Transition socket to listening state |
| 51 | `sys_getsockname` | `fd: i32, addr: *SockAddr, addrlen: *u32` | Copy local bound socket address |
| 52 | `sys_getpeername` | `fd: i32, addr: *SockAddr, addrlen: *u32` | Copy connected peer address |
| 53 | `sys_socketpair` | `domain: i32, type: i32, protocol: i32, sv: *[2]i32` | Create connected `AF_UNIX` pair |
| 54 | `sys_setsockopt` | `fd: i32, level: i32, optname: i32, optval: ?*const anyopaque, optlen: u32` | Configure `SO_REUSEADDR` / socket options |
| 55 | `sys_getsockopt` | `fd: i32, level: i32, optname: i32, optval: ?*anyopaque, optlen: *u32` | Query socket options |
| 288 | `sys_accept4` | `fd: i32, addr: ?*SockAddr, addrlen: ?*u32, flags: i32` | Accept connection with `SOCK_NONBLOCK`/`SOCK_CLOEXEC` |

### 7.6 `sys_time.zig` -- Clocks & Timers (10 Syscalls)

| Syscall Number | Name | Primary Signature / Arguments | Description |
| :---: | :--- | :--- | :--- |
| 35 | `sys_nanosleep` | `req: *const LinuxTimespec, rem: ?*LinuxTimespec` | Block until timer tick deadline elapses |
| 37 | `sys_alarm` | `seconds: u32` | Arm one-shot `SIGALRM` countdown in seconds |
| 38 | `sys_setitimer` | `which: i32, new_val: ?*const LinuxItimerval, old_val: ?*LinuxItimerval` | Configure `ITIMER_REAL` periodic timer |
| 96 | `sys_gettimeofday` | `tv: ?*LinuxTimeval, tz: ?*anyopaque` | Read uptime seconds and microseconds |
| 228 | `sys_clock_gettime` | `clock_id: i32, tp: *LinuxTimespec` | Read monotonic or realtime `timespec` |
| 229 | `sys_clock_getres` | `clock_id: i32, res: ?*LinuxTimespec` | Report 10 ms tick clock resolution |
| 230 | `sys_clock_nanosleep` | `clock_id: i32, flags: i32, req: *const LinuxTimespec, rem: ?*LinuxTimespec` | Sleep on requested clock source |
| 283 | `sys_timerfd_create` | `clockid: i32, flags: i32` | Create timer notification descriptor (`TFD_NONBLOCK`/`TFD_CLOEXEC`) |
| 286 | `sys_timerfd_settime` | `fd: i32, flags: i32, new_value: *const LinuxItimerspec, old_value: ?*LinuxItimerspec` | Arm or disarm timerfd (relative or `TFD_TIMER_ABSTIME`) |
| 287 | `sys_timerfd_gettime` | `fd: i32, curr_value: *LinuxItimerspec` | Query remaining expiration time and interval |

---

## 8. UAPI Struct Layout Parity Registry & Host Test Coverage

All Linux x86_64 UAPI `extern struct` definitions are canonicalized in `src/uapi/linux.zig` and verified at compile time (`comptime` assertions) and on the host runner (`src/host_tests.zig` via `zig build test`):

| Struct | Size (Bytes) | Required `comptime` Offset Checks | Legacy Origin / Owner |
| :--- | :---: | :--- | :--- |
| `LinuxUtsname` | 390 | `sysname@0`, `nodename@65`, `release@130`, `version@195`, `machine@260`, `domainname@325` | `dispatch.zig` -> `uapi/linux.zig` |
| `LinuxTimespec` | 16 | `tv_nsec@8` | `dispatch.zig` -> `uapi/linux.zig` |
| `LinuxTimeval` | 16 | `tv_usec@8` | `dispatch.zig` -> `uapi/linux.zig` |
| `LinuxPollFd` | 8 | `events@4`, `revents@6` | `dispatch.zig` -> `uapi/linux.zig` |
| `LinuxStat` | 144 | `st_mode@24`, `st_size@48` | `src/fs/vfs.zig` |
| `LinuxIovec` | 16 | `iov_len@8` | `src/fs/vfs.zig` |
| `LinuxEpollEvent` | 12 | `data@4` | `src/fs/epoll.zig` |
| `KernelTermios` | 36 | `c_line@16`, `c_cc@17` | `src/drivers/tty.zig` |
| `Winsize` | 8 | `ws_col@2`, `ws_xpixel@4`, `ws_ypixel@6` | `src/drivers/tty.zig` |
| `KernelSigAction` | 32 | `sa_flags@8`, `sa_restorer@16`, `sa_mask@24` | `src/proc/signal.zig` |
| `SignalFrame` | 160 | `trampoline@8`, `saved_sigmask@24`, `saved_regs@32` | `src/proc/signal.zig` |
| `LinuxItimerval` | 32 | `it_interval_usec@8`, `it_value_sec@16`, `it_value_usec@24` | `src/proc/signal.zig` |
| `SockAddrIn` | 16 | `sin_port@2`, `sin_addr@4`, `sin_zero@8` | `src/net/socket.zig` |
| `SockAddrUn` | 110 | `sun_path@2` | `src/net/socket.zig` |
| `LinuxItimerspec` | 32 | `it_interval@0`, `it_value@16` | `src/uapi/linux.zig` (`TASK-027`) |
| `SignalfdSiginfo` | 128 | `ssi_signo@0`, `ssi_pid@12`, `ssi_overrun@32`, `ssi_ptr@48`, `ssi_addr@72`, `ssi_addr_lsb@80` | `src/uapi/linux.zig` (`TASK-027`) |

Existing subsystems (`vfs.zig`, `epoll.zig`, `tty.zig`, `signal.zig`, `socket.zig`) re-export these types via `pub const ... = linux_uapi....;` so every Phase 1 call site stays source-compatible without duplicating ABI definitions.

### Host Verification Tier (`zig build test` in `TASK-022` & `TASK-027`)

1. All **16** `src/uapi/linux.zig` UAPI structs pass `@sizeOf` and `@offsetOf` parity checks on host.
2. `uaccess.validateRangeBounds` and `uaccess.validatePagesWith` pass unit tests covering NULL-guard rejection (`< 0x1000`), `u64` wraparound overflow, canonical boundary crossing (`0x0000_7FFF_FFFF_F000 .. +8192`), multi-page read/write PTE permission failures (missing `PTE_PRESENT`, missing `PTE_USER`, missing `PTE_WRITABLE` on `.write`), and POSIX `len == 0` semantics.
3. Consistency tests verify `strace.syscallName` maps every `SYS_*` constant defined in `src/uapi/linux.zig` (all **122** syscalls) and `errno.toReturn(.ENAMETOOLONG) == -36`.

---

## 9. Event Notification Descriptors & Unified Readiness Multiplexing (`TASK-027`)

Starting in `TASK-027`, event-driven Linux runtimes (`libuv`, `tokio`/mio-style reactors, Wayland/D-Bus loops, and BusyBox/musl daemons) require uniform readiness multiplexing across event counters, monotonic/realtime timers, masked signals, pipes, sockets, TTYs, and nested epoll descriptors.

### 9.1 Polymorphic `FileOps.poll` Hook & `FdKind` Extensions

`src/fs/ops.zig` and `src/fs/vfs.zig` extend Layer 2 descriptor abstractions without creating cyclic dependencies:

1. **`FdKind` Extensions (`src/fs/vfs.zig`):**
   * `EVENTFD = 10`
   * `TIMERFD = 11`
   * `SIGNALFD = 12`
2. **`WaitReason` Extensions (`src/fs/ops.zig`):**
   * `.eventfd_read`, `.eventfd_write`, `.timerfd`, `.signalfd`, `.poll`
3. **`FileOps.poll` Hook (`src/fs/ops.zig`):**
   * Added field: `poll: *const fn (fd_ctx: *const anyopaque, pending_signals: u64) u32 = defaultPollRw,`
   * Returns a bitmask of readiness flags (`POLLIN = 0x0001`, `POLLPRI = 0x0002`, `POLLOUT = 0x0004`, `POLLERR = 0x0008`, `POLLHUP = 0x0010`, `POLLRDHUP = 0x2000`), which numerically equal `EPOLLIN`, `EPOLLPRI`, `EPOLLOUT`, `EPOLLERR`, `EPOLLHUP`, and `EPOLLRDHUP` on Linux x86_64.
   * Passing `pending_signals` explicitly keeps `SIGNFD` readiness side-effect-free on host unit tests and avoids importing `proc/task.zig` into pure descriptor state machines.
   * Every concrete `FileOps` provider (`CONSOLE_OPS`, `REG_FILE_OPS`, `PIPE_READ_OPS`, `PIPE_WRITE_OPS`, `SOCKET_OPS`, `BLKDEV_OPS`, `EPOLL_OPS`, `EVENTFD_OPS`, `TIMERFD_OPS`, `SIGNALFD_OPS`) implements `.poll` so `sys_poll`, `sys_ppoll`, `sys_epoll_wait`, and `sys_epoll_pwait` query one shared truth table.
   * Nested `epoll`: `EPOLL_OPS.poll` reports `EPOLLIN` when a sub-`epoll` instance has ready events (capped at depth 1 in Layer 3 `epoll.checkFdReady` to avoid unbounded recursion).

### 9.2 `eventfd` / `eventfd2` (`src/fs/eventfd.zig`)

| Property | Contract |
| :--- | :--- |
| Pool Capacity | `MAX_EVENTFDS = 64`, protected by `eventfd_lock` (`LockRank.ipc_or_sock = 50`) |
| Flags | `EFD_SEMAPHORE = 0x1`, `EFD_NONBLOCK = 0x800`, `EFD_CLOEXEC = 0x80000` (other bits -> `-EINVAL`) |
| Max Counter | `MAX_COUNTER = 0xFFFF_FFFF_FFFF_FFFE` (`std.math.maxInt(u64) - 1`) |
| `read(8 bytes)` | Buffer `< 8` bytes -> `-EINVAL`. If `counter == 0`: return `-EAGAIN` (`O_NONBLOCK`) or block in `.WAITING_EVENTFD_READ`. If `semaphore`: yield `1` (little-endian `u64`), `counter -= 1`; else: yield `counter`, `counter = 0`. Wake `.eventfd_write` waiters outside lock. |
| `write(8 bytes)` | Buffer `< 8` bytes or `val == 0xFFFF_FFFF_FFFF_FFFF` -> `-EINVAL`. If `counter > MAX_COUNTER - val`: return `-EAGAIN` (`O_NONBLOCK`) or block in `.WAITING_EVENTFD_WRITE`. Otherwise `counter += val` and wake `.eventfd_read` + poll/epoll waiters strictly after dropping `eventfd_lock`. |
| Readiness (`poll`) | `(counter > 0 ? EPOLLIN : 0) | (counter < MAX_COUNTER ? EPOLLOUT : 0)` |

### 9.3 `timerfd_create` / `timerfd_settime` / `timerfd_gettime` (`src/fs/timerfd.zig`)

| Property | Contract |
| :--- | :--- |
| Pool Capacity | `MAX_TIMERFDS = 64`, protected by `timerfd_lock` (`LockRank.ipc_or_sock = 50`) |
| Clocks & Flags | Clocks: `CLOCK_REALTIME (0)`, `CLOCK_MONOTONIC (1)`, `CLOCK_BOOTTIME (7)` (others -> `-EINVAL`). Create flags: `TFD_NONBLOCK (0x800)`, `TFD_CLOEXEC (0x80000)`. Settime flags: `TFD_TIMER_ABSTIME (0x1)`, `TFD_TIMER_CANCEL_ON_SET (0x2)`. |
| Tick Conversion | Uses 100 Hz tick granularity (`10 ms` per tick). Non-zero sub-10ms `timespec` intervals round up via `timespecToTicks` (`sec * 100 + (nsec + 9_999_999) / 10_000_000`, clamped to `>= 1` when `sec > 0 or nsec > 0`). Invalid `tv_sec < 0` or `tv_nsec >= 1_000_000_000` -> `-EINVAL`. |
| Expiration & Overruns | On `setTime`, capture previous `LinuxItimerspec` (if `old_value != null`), reset `expirations = 0`, disarm if `it_value == 0`. For `TFD_TIMER_ABSTIME`, if deadline `<= now`, mark armed and immediately credit at least 1 expiration (`+ missed interval periods` if periodic) so `read`/`poll` become immediately ready. |
| `read(8 bytes)` / `write` | `read` `< 8` bytes -> `-EINVAL`. Returns unread `expirations` (`u64` LE) and resets `expirations = 0`, or returns `-EAGAIN`/blocks in `.WAITING_TIMERFD`. `write` on timerfd -> `-EINVAL`. |
| BSP Tick Integration | `timerfd.tickAll(now_ticks)` is invoked strictly from BSP `timer.onLapicTick` / `timer.onTick` (`cpu_id == 0`). Under `timerfd_lock`, armed timers whose `next_tick <= now_ticks` accumulate `expirations` (`1 + elapsed / interval_ticks` if periodic, else disarm after incrementing), collecting fired timer indices into a stack array; after `defer guard.release()`, call `task.wakeTimerfdWaiters(t_idx)` and `task.wakePollAndEpollWaiters()`. |

### 9.4 `signalfd` / `signalfd4` (`src/fs/signalfd.zig` & `src/proc/signal.zig`)

| Property | Contract |
| :--- | :--- |
| Pool Capacity | `MAX_SIGNALFDS = 64`, protected by `signalfd_lock` (`LockRank.ipc_or_sock = 50`) |
| Flags & Validation | `SFD_NONBLOCK (0x800)`, `SFD_CLOEXEC (0x80000)` (invalid bits -> `-EINVAL`). `sizemask != @sizeOf(u64)` (8) -> `-EINVAL`. `fd == -1` allocates a new signalfd; `fd >= 0` updates an existing `FD.SIGNALFD` mask (invalid fd -> `-EBADF`, non-signalfd fd -> `-EINVAL`). Unmaskable signals (`SIGKILL`, `SIGSTOP`) are silently stripped from `watch_mask`. |
| `read(128*N)` / `write` | `dst.len < @sizeOf(SignalfdSiginfo)` (128) -> `-EINVAL`. Atomically inspects `(cur_task.pending_signals & watch_mask)`: clears matched bit(s) in `cur_task.pending_signals` with atomic `@atomicRmw(..., .And, ~bit, .seq_cst)`, fills one 128-byte `SignalfdSiginfo` per signal (including `ssi_signo`, `ssi_pid` from `cur_task.sig_sender_pid[sig]`), up to `dst.len / 128` records. If none match: returns `-EAGAIN` (`O_NONBLOCK`) or blocks in `.WAITING_SIGNALFD`. `write` -> `-EINVAL`. |
| Masked-Signal Wakeup Rule | Because standard `signalfd(2)` consumers mask watched signals via `sigprocmask(SIG_BLOCK, &mask, ...)` before reading/polling a `signalfd`, `signal.sendSignalToTask` MUST record `t.sig_sender_pid[sig]` and wake `t` if `t` is blocked in `.WAITING_SIGNALFD`, `.WAITING_POLL`, or `.WAITING_EPOLL` AND `t` has an open `.SIGNALFD` whose `watch_mask` contains `sig_bit`, even when `sig_bit` is masked in `t.sig_mask`. Normal asynchronous handler delivery checks in `deliverPendingSignals` continue to respect `~cur.sig_mask`. |

### 9.5 Unified `poll`/`ppoll`/`epoll_wait`/`epoll_pwait` & Lock-Order Safety

1. **Capacity Increase (`src/fs/epoll.zig`):** Expand to `MAX_EPOLL_INSTANCES = 32` and `MAX_EPOLL_ITEMS = 64`, guarded by `epoll_lock` (`LockRank.ipc_or_sock = 50`).
2. **Deadlock-Free Snapshot-Before-Poll Rule:**
   * `epoll_lock`, `pipe_lock`, `eventfd_lock`, `timerfd_lock`, `signalfd_lock`, and `tty_lock` all hold `LockRank.ipc_or_sock (50)`.
   * Calling any other subsystem `.poll` hook while holding `epoll_lock` would violate strict ascending lock ordering (`.ipc_or_sock -> .ipc_or_sock`).
   * Therefore, `epoll.collectReadyEvents` copies active `EpollItem` descriptors into a stack snapshot under `epoll_lock`, **releases `epoll_lock`**, evaluates `checkFdReady` / `FileOps.poll` and nested 1-level epoll readiness outside `epoll_lock`, and then re-acquires `epoll_lock` briefly to update `EPOLLET` `last_ready` and `EPOLLONESHOT` `oneshot_disabled` state (only if the instance/item generation still matches).
3. **`EPOLLET` & `EPOLLONESHOT` State Machine:**
   * Each `EpollItem` tracks `edge_triggered: bool` (`(events & EPOLLET) != 0`), `oneshot: bool` (`(events & EPOLLONESHOT) != 0`), `oneshot_disabled: bool`, and `last_ready: u32`.
   * Pure helper `evaluateEpollItem(item: *EpollItem, raw_ready: u32) u32`:
     * Always updates `prev = item.last_ready; item.last_ready = current` (where `current = raw_ready & (item.events | EPOLLERR | EPOLLHUP)`), so clearing readiness (`current == 0`) rearms subsequent rising edges (`~prev & current`).
     * If `item.oneshot_disabled`, emits `0`.
     * If `item.edge_triggered`, emits only newly asserted bits `current & ~prev`; else emits `current`.
     * If output `!= 0` and `item.oneshot`, sets `item.oneshot_disabled = true` until re-armed via `EPOLL_CTL_MOD`.
     * Draining a descriptor to non-ready (or filling a write buffer) clears the corresponding `last_ready` bit on matching `EpollItem`s via `epoll.clearEdgeForObject` outside subsystem locks so `EPOLLET` consumers re-arm cleanly without requiring an intermediate empty `epoll_wait`.
4. **Blocking Timeouts & Syscall-Restart Deadline Preservation (`user_rip -= 2`):**
   * Blocking `poll`, `ppoll`, `epoll_wait`, and `epoll_pwait` store on `Task`: `poll_deadline_active: bool`, `poll_has_deadline: bool`, `poll_deadline_tick: u64`, `poll_saved_sigmask: u64`, `poll_has_saved_sigmask: bool`.
   * On first entry to a blocking wait with `timeout > 0`, `poll_deadline_active` becomes `true` and `poll_deadline_tick = now + timeout_ticks` is latched on `cur_task`. On wakeup/restart (`frame.user_rip -= 2`), if `now >= poll_deadline_tick`, the restarted syscall clears `poll_deadline_active`, restores any `poll_saved_sigmask`, and returns `0` cleanly instead of resetting a fresh full timeout!
   * Waiter wakeups: pipes, sockets, TTY RX, `eventfd.write`/`read`, `timerfd.tickAll`, and `signalfd`-matching signals wake `.WAITING_POLL` / `.WAITING_EPOLL` tasks via `task.wakePollAndEpollWaiters()`. Unmasked deliverable signals while sleeping interrupt the wait (`-EINTR`, `-4`) after restoring `poll_saved_sigmask`.

### 9.6 Host Unit Test Strategy (`zig build test`)

`src/host_tests.zig` verifies all `TASK-027` pure state machines and ABI parity rules natively on the host without hardware dependencies:
1. `LinuxItimerspec` (32B) and `SignalfdSiginfo` (128B) size/offset assertions + 113-syscall `strace.syscallName` completeness.
2. `EventFdState`: counter accumulate/drain, `EFD_SEMAPHORE` step-1 drain, `MAX_COUNTER` saturation, `0xFFFF_FFFF_FFFF_FFFF` rejection, `pollMask`.
3. `TimerFdState`: `timespecToTicks`/`ticksToTimespec`, relative one-shot arm/expire/disarm, periodic overrun count, `TFD_TIMER_ABSTIME` past vs future deadline, `getTime` remaining delta.
4. `SignalFdState`: `SIGKILL`/`SIGSTOP` stripping, `pollMask`, atomic multi-signal dequeue into `SignalfdSiginfo`.
5. `epoll.evaluateEpollItem`: level-triggered repeat delivery, `EPOLLET` rising-edge suppression & clear-rearm cycle, `EPOLLONESHOT` auto-disable and `EPOLL_CTL_MOD` re-arm.
