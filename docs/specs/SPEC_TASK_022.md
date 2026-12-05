# Tinux Implementation Specification: TASK-022

> **Document Status:** APPROVED FOR BUILDER EXECUTION
> * **Architect (Structure & Harness):** AI System Architect
> * **Auditor (Low-Level & ABI Contract):** AI Code Auditor
> * **Target Builder:** Autonomous AI Builder Agent
> * **Prerequisite:** `TASK-021` Passed (`zig build test` == Exit Code 0 and full 20-milestone Phase 1 regression PASS on Zig `0.17.1`)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify module paths defined in this specification. Preserve 100% Phase 1 runtime behavior and Linux x86_64 ABI semantics across `TASK-001` .. `TASK-020`.
2. **Strict Zig `0.17.1` Freestanding Idioms:**
   Follow Section 1 ("Zig Idiom Cheat Sheet") exclusively. Use `labeled switch`, `@branchHint(.cold)` / `.likely`, `noinline` domain dispatchers, and byte-slice `@memcpy`.
3. **Compile-Time ABI Verification:**
   All 14 Linux UAPI `extern struct` definitions in `src/uapi/linux.zig` MUST retain `comptime` `@sizeOf` and `@offsetOf` assertions and host unit-test parity coverage in `src/host_tests.zig`.
4. **3-Strike Escalation Protocol (Halt on 3rd Failure):**
   * If compilation, `zig build test`, or `./scripts/verify_qemu.sh` fails **3 consecutive times**, halt speculative fixes.
   * Run `./scripts/triage_crash.py --out ESCALATION_REPORT.md` and complete the Section 7 escalation report template.
5. **Design-Doc-First & Original Implementation Gate:**
   * Verify `docs/architecture/SYSCALL_ABI.md` and `docs/architecture/PHASE2_ARCHITECTURE.md` are present and reviewed before modifying code.
   * Implement strictly from scratch using only the normative public specifications in Section 2.1. Zero code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated / Unsafe) | Required (Zig `0.17.1` Pattern) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| User pointer dereference | `@as(*T, @ptrFromInt(uaddr)).*` in Layer 2/3 | `uaccess.readStruct` / `writeStruct` / `copyFromUser` / `copyToUser` |
| Unaligned struct copy | `@as(*Struct, @ptrFromInt(uaddr)).* = val` | Byte-slice copy (`std.mem.asBytes(&val)`) inside `uaccess.zig` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Inline asm clobbers | `::: "memory"` | `::: .{ .memory = true }` (confined to Layer 1 `src/arch/` and `src/mm/vmm.zig`) |
| State-machine dispatch | Mutable `do_block` boolean flags | `labeled switch (phase)` (`dispatch: switch (phase) { ... continue :dispatch ...; }`) |
| Branch hints | `@setCold(true)` / unannotated `ENOSYS` | `@branchHint(.cold)` on error/`ENOSYS`/block slow paths |
| Stack frame control | Inlining huge domain handlers into top switch | `pub noinline fn dispatch(...)` per domain + bounded 4 KiB staging buffers |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-022`
* **Title:** `Framekernel uaccess TCB Boundary and Modular Linux Personality Split`
* **Subsystem:** `arch/x86_64`, `mm/uaccess`, `uapi`, `personality/linux`, `syscall`, `drivers/tty`, `proc`
* **Roadmap Reference:** `docs/ROADMAP_PHASE2.md` (Stage A)
* **Target Files to Create:**
  * `src/mm/uaccess.zig` (Audited Layer 1 user-memory transfer TCB boundary)
  * `src/uapi/linux.zig` (Canonical Linux x86_64 `SYS_*` constants and 14 `extern struct` definitions)
  * `src/personality/linux/mod.zig` (Labeled-switch Linux personality dispatcher, `SyscallOutcome`, test-name state)
  * `src/personality/linux/sys_fs.zig` (38 filesystem, fd, pipe-fd, ioctl, mount, and stat syscalls)
  * `src/personality/linux/sys_mm.zig` (4 memory syscalls: `mmap`, `mprotect`, `munmap`, `brk`)
  * `src/personality/linux/sys_proc.zig` (28 process, clone, fork, execve, exit, cred, affinity, and `getrandom` syscalls)
  * `src/personality/linux/sys_ipc.zig` (15 IPC, pipe, signal, futex, poll, and epoll syscalls)
  * `src/personality/linux/sys_net.zig` (14 socket syscalls)
  * `src/personality/linux/sys_time.zig` (7 clock and interval timer syscalls)
  * `src/user/uaccess_test.zig` (Ring 3 negative/positive `uaccess` and modular personality verifier for `TASK-022`)
* **Target Files to Modify:**
  * `src/arch/x86_64/io.zig` (Add Layer 1 `cpuRelax()` and `readTsc()`)
  * `src/uapi/errno.zig` (Add `ENAMETOOLONG` (`36`) to `Errno`, `ErrnoCode`, and `toReturn`)
  * `src/syscall/dispatch.zig` (Replace 3,130-line monolith with < 50-line compatibility facade forwarding `export fn syscallDispatch` and legacy helper entrypoints)
  * `src/syscall/strace.zig` (Use `uaccess.copyCStringPreview` and `uapi/linux.zig`; remove `dispatch.zig` import and raw `@ptrFromInt`)
  * `src/syscall/profiler.zig` (Use `arch/x86_64/io.readTsc()`; remove inline `asm`)
  * `src/drivers/tty.zig` (Remove raw `@ptrFromInt` and `is_valid_buf_fn` in `handleIoctl`, using `uaccess.readStruct`/`writeStruct`; re-export `KernelTermios`/`Winsize` from `uapi/linux.zig`)
  * `src/proc/signal.zig` (Use `uaccess.writeStruct`/`readStruct` in `deliverPendingSignals`/`restoreSignalFrame`; remove local `validateUserAddress` and `@ptrFromInt`; re-export UAPI structs from `uapi/linux.zig`)
  * `src/proc/task.zig` (Use `uaccess.writeStructIn` for `CLONE_PARENT_SETTID` and `CLONE_CHILD_SETTID`)
  * `src/fs/vfs.zig`, `src/fs/epoll.zig`, `src/net/socket.zig` (Re-export shared UAPI structs from `src/uapi/linux.zig` as single source of truth)
  * `src/host_tests.zig` (Add unit tests for all 14 UAPI structs, `uaccess.validateRangeBounds`, `uaccess.validatePagesWith`, `errno.ENAMETOOLONG`, and `strace.syscallName` coverage)
  * `src/main.zig` (Add `.TASK_021` and `.TASK_022` to `TaskId`; update `comptime` `refAllDecls` / init calls)
  * `scripts/verify_qemu.sh` (Build `src/user/uaccess_test.zig` into `/bin/uaccess_test` for `TASK_NUM >= 22` and add case `22)` in `generate_interactive_stdin`)
* **Read-Only Reference Files:**
  * `docs/architecture/SYSCALL_ABI.md`
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `docs/ROADMAP_PHASE2.md`
  * `src/arch/x86_64/syscall_entry.S`
  * `src/mm/vmm.zig`
  * `linker.ld`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SYSCALL_ABI.md` (Updated: defines the 4-layer `src/mm/uaccess.zig` TCB boundary invariants, acyclic Layer 3 module DAG, labeled-switch `SyscallOutcome` dispatcher, complete 106-syscall partition across 6 domain modules, and 14-struct UAPI parity registry)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Updated: aligns Layer 1 `arch/x86_64/io.zig` helpers and Layer 3 `src/personality/linux/` + `src/uapi/linux.zig` boundary rules)
* **Normative Public Specifications:**
  * System V AMD64 Application Binary Interface Specification (Syscall Register Convention)
  * Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A (Canonical Addressing, 4-Level Paging PTE Flags, `RDTSC`/`LFENCE`, `PAUSE`, `SWAPGS`/`SYSRET`)
  * POSIX.1-2024 (IEEE Std 1003.1) System Interfaces (`read`, `write`, `ioctl`, `poll`, `mmap`, `sigaction`)
  * Linux x86_64 System Call Numbers, UAPI Structure Layouts, and `man-pages` Behavioral Contracts
  * Zig `0.17.1` Language Reference (Labeled `switch`, `@branchHint`, `@sizeOf`/`@offsetOf`, Error Sets)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, or any external OS repository.

---

## 3. Linux ABI, Framekernel TCB & Personality Contract (Audited)

### 3.1 Domain Routing Partition (All 106 Existing Syscalls)

Every syscall currently dispatched in Tinux retains its exact number, signature, and observable Phase 1 behavior while moving into its owning domain module:

| Domain Module | Count | Syscall Numbers Assigned |
| :--- | :---: | :--- |
| `sys_fs.zig` | 38 | `0` `read`, `1` `write`, `2` `open`, `3` `close`, `4` `stat`, `5` `fstat`, `6` `lstat`, `8` `lseek`, `16` `ioctl`, `17` `pread64`, `19` `readv`, `20` `writev`, `21` `access`, `32` `dup`, `33` `dup2`, `72` `fcntl`, `74` `fsync`, `79` `getcwd`, `80` `chdir`, `83` `mkdir`, `84` `rmdir`, `85` `creat`, `87` `unlink`, `89` `readlink`, `162` `sync`, `165` `mount`, `166` `umount2`, `217` `getdents64`, `257` `openat`, `258` `mkdirat`, `262` `newfstatat`, `263` `unlinkat`, `267` `readlinkat`, `269` `faccessat`, `280` `utimensat`, `292` `dup3`, `332` `statx`, `439` `faccessat2` |
| `sys_mm.zig` | 4 | `9` `mmap`, `10` `mprotect`, `11` `munmap`, `12` `brk` |
| `sys_proc.zig` | 28 | `24` `sched_yield`, `39` `getpid`, `56` `clone`, `57` `fork`, `58` `vfork`, `59` `execve`, `60` `exit`, `61` `wait4`, `63` `uname`, `102` `getuid`, `104` `getgid`, `107` `geteuid`, `108` `getegid`, `109` `setpgid`, `110` `getppid`, `111` `getpgrp`, `112` `setsid`, `121` `getpgid`, `158` `arch_prctl`, `186` `gettid`, `203` `sched_setaffinity`, `204` `sched_getaffinity`, `218` `set_tid_address`, `231` `exit_group`, `273` `set_robust_list`, `302` `prlimit64`, `309` `getcpu`, `318` `getrandom` |
| `sys_ipc.zig` | 15 | `7` `poll`, `13` `rt_sigaction`, `14` `rt_sigprocmask`, `15` `rt_sigreturn`, `22` `pipe`, `34` `pause`, `62` `kill`, `202` `futex`, `213` `epoll_create`, `232` `epoll_wait`, `233` `epoll_ctl`, `271` `ppoll`, `281` `epoll_pwait`, `291` `epoll_create1`, `293` `pipe2` |
| `sys_net.zig` | 14 | `41` `socket`, `42` `connect`, `43` `accept`, `44` `sendto`, `45` `recvfrom`, `48` `shutdown`, `49` `bind`, `50` `listen`, `51` `getsockname`, `52` `getpeername`, `53` `socketpair`, `54` `setsockopt`, `55` `getsockopt`, `288` `accept4` |
| `sys_time.zig` | 7 | `35` `nanosleep`, `37` `alarm`, `38` `setitimer`, `96` `gettimeofday`, `228` `clock_gettime`, `229` `clock_getres`, `230` `clock_nanosleep` |

Total = `38 + 4 + 28 + 15 + 14 + 7 = 106`.

### 3.2 Error Return Values & Validation Precedence

1. **Invalid FD (`-EBADF`, 9) before user buffer dereference** when descriptor index >= `vfs.MAX_OPEN_FILES` or slot is `.UNUSED` (matches existing `sys_read`/`sys_write`/`sys_ioctl`/`sys_fstat` contract).
2. **`-EFAULT` (14):** Returned by `uaccess` whenever any byte in `[addr, addr + len)` is below `0x1000`, `>= 0x0000_8000_0000_0000`, overflows `usize`, hits an unmapped PTE, lacks `PTE_USER`, or (for `AccessMode.write`) lacks `PTE_WRITABLE`.
3. **`-ENAMETOOLONG` (36):** Returned by `uaccess.copyCString` when the user string exceeds `out_buf.len` before reaching NUL. (`sys_execve` maps `ENAMETOOLONG` on `argv`/`envp` to `-E2BIG` or `-ENAMETOOLONG`, and path syscalls map `error.ENAMETOOLONG` via `errno.toReturn(.ENAMETOOLONG) == -36`).
4. **`-EINVAL` (22):** Returned on misaligned futex addresses, negative timeouts/counts, invalid flags (`epoll_create1`, `pipe2`, `dup3`), or invalid syscall sub-commands (`arch_prctl`).
5. **`-ENOSYS` (38):** Returned on unrecognized syscall numbers (`@branchHint(.cold)` arm) or deferred stubs (`statx`).

### 3.3 Framekernel Boundary Invariants

1. **Zero `@ptrFromInt` in Layer 3 & Migrated Callers:**
   `src/personality/linux/*.zig`, `src/syscall/*.zig`, `src/drivers/tty.zig`, `src/proc/signal.zig`, and user-memory accesses in `src/proc/task.zig` contain zero `@ptrFromInt` casts. All user transfers use `src/mm/uaccess.zig`.
2. **Zero `asm` in Layer 3 & `src/syscall/`:**
   `src/personality/linux/*.zig` and `src/syscall/*.zig` contain zero `asm` expressions. CPU pause and timestamp counter reads call `io.cpuRelax()` and `io.readTsc()` in `src/arch/x86_64/io.zig`.
3. **Acyclic Module Import DAG:**
   `strace.zig` and `profiler.zig` depend only downward on `uapi/linux.zig`, `uaccess.zig`, `task.zig`, and `io.zig` (never importing `dispatch.zig` or `personality/linux/`). Domain cross-calls flow strictly one-way (`sys_proc -> sys_fs`, `sys_proc -> sys_mm`, `sys_ipc -> sys_fs`).
4. **LLVM `-O Debug` Stack Budget:**
   Each domain entrypoint is `noinline`, and userland I/O staging uses a single bounded `[4096]u8` buffer inside dedicated leaf functions (`handleRead`, `handleWrite`, `copyCStringArray` packed string pool) so unoptimized `-O Debug` call depth remains safely inside `task.KERNEL_STACK_SIZE` (64 KiB).

---

## 4. Exact Data Structures & Signatures

### 4.1 `src/arch/x86_64/io.zig` (Layer 1 Additions)

```zig
pub inline fn cpuRelax() void {
    asm volatile ("pause");
}

pub inline fn readTsc() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile (
        \\ lfence
        \\ rdtsc
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        :
        : .{ .memory = true }
    );
    return (@as(u64, high) << 32) | @as(u64, low);
}
```

### 4.2 `src/uapi/errno.zig` Addition

Add `ENAMETOOLONG` to `Errno`, `ENAMETOOLONG = 36` to `ErrnoCode`, and `if (err == error.ENAMETOOLONG) return -36;` to `toReturn`.

### 4.3 `src/mm/uaccess.zig` (Layer 1 Audited TCB)

```zig
const std = @import("std");
const vmm = @import("vmm.zig");

pub const USER_ADDR_MIN: usize = 0x1000;
pub const USER_ADDR_MAX: usize = 0x0000_8000_0000_0000;
pub const MAX_USER_CSTRING_LEN: usize = 4096;

pub const AccessMode = enum {
    read,
    write,
};

pub const AccessError = error{
    EFAULT,
    ENAMETOOLONG,
};

pub const PageRange = struct {
    first_page: usize,
    last_page: usize,
};

pub const PageFlagsLookupFn = *const fn (ctx: usize, page_vaddr: usize) ?u64;

pub inline fn validateRangeBounds(addr: usize, len: usize) bool {
    if (len == 0) return true;
    if (addr < USER_ADDR_MIN or addr >= USER_ADDR_MAX) return false;
    const end_addr = std.math.add(usize, addr, len - 1) catch return false;
    return end_addr < USER_ADDR_MAX;
}

pub inline fn pageRange(addr: usize, len: usize) ?PageRange {
    if (len == 0 or !validateRangeBounds(addr, len)) return null;
    const page_mask = ~@as(usize, vmm.PAGE_SIZE - 1);
    const end_addr = addr + (len - 1);
    return .{
        .first_page = addr & page_mask,
        .last_page = end_addr & page_mask,
    };
}

pub fn validatePagesWith(
    addr: usize,
    len: usize,
    mode: AccessMode,
    ctx: usize,
    lookup_flags: PageFlagsLookupFn,
) bool {
    if (len == 0) return true;
    const range = pageRange(addr, len) orelse return false;
    var page = range.first_page;
    while (true) {
        const flags = lookup_flags(ctx, page) orelse return false;
        if ((flags & vmm.PTE_PRESENT) == 0) return false;
        if ((flags & vmm.PTE_USER) == 0) return false;
        if (mode == .write and (flags & vmm.PTE_WRITABLE) == 0) return false;
        if (page == range.last_page) break;
        page += vmm.PAGE_SIZE;
    }
    return true;
}

pub fn validateUserRangeIn(pml4_phys: usize, addr: usize, len: usize, mode: AccessMode) bool;
pub fn validateUserRange(addr: usize, len: usize, mode: AccessMode) bool;
pub inline fn validateUserRead(addr: usize, len: usize) bool {
    return validateUserRange(addr, len, .read);
}
pub inline fn validateUserWrite(addr: usize, len: usize) bool {
    return validateUserRange(addr, len, .write);
}

pub fn copyFromUser(dst: []u8, user_ptr: usize) AccessError!void;
pub fn copyToUserIn(pml4_phys: usize, user_ptr: usize, src: []const u8) AccessError!void;
pub fn copyToUser(user_ptr: usize, src: []const u8) AccessError!void;

pub fn readStruct(comptime T: type, user_ptr: usize) AccessError!T;
pub fn writeStructIn(comptime T: type, pml4_phys: usize, user_ptr: usize, val: *const T) AccessError!void;
pub fn writeStruct(comptime T: type, user_ptr: usize, val: *const T) AccessError!void;

pub fn copyCString(user_ptr: usize, out_buf: []u8) AccessError![]const u8;
pub fn copyCStringPreview(user_ptr: usize, out_buf: *[64]u8) []const u8;
pub fn copyCStringArray(
    array_ptr: usize,
    out_items: [][]const u8,
    pool_buf: []u8,
    pool_used: *usize,
) AccessError![]const []const u8;
```

Implementation requirements for `src/mm/uaccess.zig`:
* Inside `writeStructIn` / `writeStruct` / `readStruct`, define the concrete generic signature `pub fn writeStructIn(comptime T: type, pml4_phys: usize, user_ptr: usize, val: *const T) AccessError!void` (and likewise `readStruct` / `writeStruct`), transferring via `@as(*const [@sizeOf(T)]u8, @ptrCast(val))[0..]` / `std.mem.asBytes(val)`.
* `copyFromUser`, `copyToUserIn`, and `copyToUser` validate the entire `[user_ptr, user_ptr + len)` range up front via `validateUserRangeIn` (requiring `.read` or `.write`), then walk page chunks via `vmm.translate(pml4_phys, curr_vaddr)` to copy bytes without ever casting a user address to an aligned struct pointer.
* `copyFromUser` and `copyToUser` use `const pml4 = vmm.readCr3();`. Host unit tests only invoke pure helpers (`validateRangeBounds`, `pageRange`, `validatePagesWith`) so CR3 is never read on the host.
* `copyCString` explicitly rejects `user_ptr < USER_ADDR_MIN or user_ptr >= USER_ADDR_MAX` with `error.EFAULT`, validates each page byte-by-byte across 4 KiB boundaries with `.read`, returns `out_buf[0..len]` upon finding `0`, and returns `error.ENAMETOOLONG` if `out_buf.len` is reached first.
* `copyCStringPreview` copies up to 64 printable ASCII bytes (replacing control/non-ASCII bytes with `'.'`) and returns `"<bad-ptr>"` when initial bounds/PTE validation fails, eliminating `@ptrFromInt` from `src/syscall/strace.zig`.
* `copyCStringArray` validates the NUL-terminated array of `usize` pointers cleanly via `readStruct(usize, ...)` and packs every copied string sequentially into `pool_buf[pool_used.*..]` via `copyCString`, returning `error.EFAULT` on invalid pointers or `error.ENAMETOOLONG` if the pool overflows.

### 4.4 `src/uapi/linux.zig` (Canonical Linux x86_64 UAPI)

Centralize all 106 `pub const SYS_*: u64 = ...;` constants (moving them out of `dispatch.zig`) plus all 14 `extern struct` types with compile-time layout verification:

```zig
const std = @import("std");
const SyscallFrame = @import("../arch/x86_64/syscall.zig").SyscallFrame;

pub const LinuxUtsname = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
    comptime {
        std.debug.assert(@sizeOf(LinuxUtsname) == 390);
        std.debug.assert(@offsetOf(LinuxUtsname, "domainname") == 325);
    }
};

pub const LinuxTimespec = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_nsec: i64 align(1) = 0,
    comptime {
        std.debug.assert(@sizeOf(LinuxTimespec) == 16);
        std.debug.assert(@offsetOf(LinuxTimespec, "tv_nsec") == 8);
    }
};

pub const LinuxTimeval = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_usec: i64 align(1) = 0,
    comptime {
        std.debug.assert(@sizeOf(LinuxTimeval) == 16);
        std.debug.assert(@offsetOf(LinuxTimeval, "tv_usec") == 8);
    }
};

pub const LinuxPollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,
    comptime {
        std.debug.assert(@sizeOf(LinuxPollFd) == 8);
        std.debug.assert(@offsetOf(LinuxPollFd, "events") == 4);
        std.debug.assert(@offsetOf(LinuxPollFd, "revents") == 6);
    }
};

pub const LinuxStat = extern struct {
    st_dev: u64 = 1,
    st_ino: u64 = 1,
    st_nlink: u64 = 1,
    st_mode: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    __pad0: u32 = 0,
    st_rdev: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i64 = 4096,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [3]i64 = .{ 0, 0, 0 },
    comptime {
        std.debug.assert(@sizeOf(LinuxStat) == 144);
        std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
        std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
    }
};

pub const LinuxIovec = extern struct {
    iov_base: usize,
    iov_len: usize,
    comptime {
        std.debug.assert(@sizeOf(LinuxIovec) == 16);
        std.debug.assert(@offsetOf(LinuxIovec, "iov_len") == 8);
    }
};

pub const LinuxEpollEvent = extern struct {
    events: u32 align(1) = 0,
    data: u64 align(1) = 0,
    comptime {
        std.debug.assert(@sizeOf(LinuxEpollEvent) == 12);
        std.debug.assert(@offsetOf(LinuxEpollEvent, "data") == 4);
    }
};

pub const KernelTermios = extern struct {
    c_iflag: u32 = 0x0500,
    c_oflag: u32 = 0x0005,
    c_cflag: u32 = 0x00BF,
    c_lflag: u32 = 0x8A3B,
    c_line: u8 = 0,
    c_cc: [19]u8 = .{
        3, 28, 127, 21, 4, 0, 1, 0, 17, 19, 26, 0, 18, 15, 23, 22, 0, 0, 0,
    },
    comptime {
        std.debug.assert(@sizeOf(KernelTermios) == 36);
        std.debug.assert(@offsetOf(KernelTermios, "c_line") == 16);
        std.debug.assert(@offsetOf(KernelTermios, "c_cc") == 17);
    }
};

pub const Winsize = extern struct {
    ws_row: u16 = 24,
    ws_col: u16 = 80,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
    comptime {
        std.debug.assert(@sizeOf(Winsize) == 8);
        std.debug.assert(@offsetOf(Winsize, "ws_col") == 2);
    }
};

pub const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,
    comptime {
        std.debug.assert(@sizeOf(KernelSigAction) == 32);
        std.debug.assert(@offsetOf(KernelSigAction, "sa_restorer") == 16);
    }
};

pub const SignalFrame = extern struct {
    pretcode: u64 align(1),
    trampoline: [16]u8 align(1),
    saved_sigmask: u64 align(1),
    saved_regs: SyscallFrame align(1),
    comptime {
        std.debug.assert(@sizeOf(SignalFrame) == 160);
        std.debug.assert(@offsetOf(SignalFrame, "trampoline") == 8);
        std.debug.assert(@offsetOf(SignalFrame, "saved_sigmask") == 24);
        std.debug.assert(@offsetOf(SignalFrame, "saved_regs") == 32);
    }
};

pub const LinuxItimerval = extern struct {
    it_interval_sec: i64 align(1) = 0,
    it_interval_usec: i64 align(1) = 0,
    it_value_sec: i64 align(1) = 0,
    it_value_usec: i64 align(1) = 0,
    comptime {
        std.debug.assert(@sizeOf(LinuxItimerval) == 32);
        std.debug.assert(@offsetOf(LinuxItimerval, "it_value_sec") == 16);
    }
};

pub const SockAddrIn = extern struct {
    sin_family: u16 align(1) = 2,
    sin_port: u16 align(1) = 0,
    sin_addr: u32 align(1) = 0x0100007F,
    sin_zero: [8]u8 align(1) = @splat(0),
    comptime {
        std.debug.assert(@sizeOf(SockAddrIn) == 16);
        std.debug.assert(@offsetOf(SockAddrIn, "sin_addr") == 4);
    }
};

pub const SockAddrUn = extern struct {
    sun_family: u16 align(1) = 1,
    sun_path: [108]u8 align(1) = @splat(0),
    comptime {
        std.debug.assert(@sizeOf(SockAddrUn) == 110);
        std.debug.assert(@offsetOf(SockAddrUn, "sun_path") == 2);
    }
};
```

Note: Keep `pub const LinuxTermios = KernelTermios;` and `pub const LinuxWinsize = Winsize;` in `src/drivers/tty.zig`, and re-export matching aliases in `vfs.zig`, `epoll.zig`, `signal.zig`, and `socket.zig` so zero existing callers break.

### 4.5 `src/personality/linux/mod.zig` & Domain Dispatchers

```zig
const SyscallFrame = @import("../../arch/x86_64/syscall.zig").SyscallFrame;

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

pub fn setCurrentTestName(name: []const u8) void;
pub fn getCurrentTestName() []const u8;
pub fn dispatchLinuxSyscall(frame: *SyscallFrame) *SyscallFrame;
```

Every domain module exports the identical handler contract:

```zig
// In sys_fs.zig, sys_mm.zig, sys_proc.zig, sys_ipc.zig, sys_net.zig, sys_time.zig:
pub noinline fn dispatch(num: u64, frame: *SyscallFrame) SyscallOutcome
```

Inside `dispatchLinuxSyscall`:

```zig
    var outcome: SyscallOutcome = .{ .ret = 0 };
    dispatch_phase: switch (DispatchPhase.route) {
        .route => {
            outcome = switch (num) {
                linux.SYS_READ, ... => sys_fs.dispatch(num, frame),
                linux.SYS_MMAP, ... => sys_mm.dispatch(num, frame),
                linux.SYS_FORK, ... => sys_proc.dispatch(num, frame),
                linux.SYS_PIPE, ... => sys_ipc.dispatch(num, frame),
                linux.SYS_SOCKET, ... => sys_net.dispatch(num, frame),
                linux.SYS_NANOSLEEP, ... => sys_time.dispatch(num, frame),
                else => blk: {
                    @branchHint(.cold);
                    break :blk .{ .ret = errno.toReturn(.ENOSYS) };
                },
            };
            switch (outcome) {
                .ret => continue :dispatch_phase .finalize,
                .block => continue :dispatch_phase .block_task,
                .switch_frame => |next_frame| return next_frame,
            }
        },
        .block_task => {
            @branchHint(.cold);
            frame.user_rip -= 2;
            cur_task.saved_frame = frame;
            const next_idx = task.scheduleNextOrWait();
            task.activateTask(next_idx);
            return signal.deliverPendingSignals(task.tasks[next_idx].saved_frame);
        },
        .finalize => {
            const ret_val = outcome.ret;
            frame.rax = @bitCast(ret_val);
            if (task.currentTask().pid == orig_pid and frame.user_rip == orig_rip) {
                const elapsed = profiler.readTsc() -% start_tsc;
                profiler.recordSample(num, elapsed, ret_val);
                strace.traceSyscall(num, a1, a2, a3, a4, orig_rip, ret_val);
            }
            return signal.deliverPendingSignals(frame);
        },
    }
```

### 4.6 `src/syscall/dispatch.zig` (Thin Compatibility Facade < 50 LOC)

```zig
const linux_personality = @import("../personality/linux/mod.zig");
const sys_mm = @import("../personality/linux/sys_mm.zig");
const uaccess = @import("../mm/uaccess.zig");
const SyscallFrame = @import("../arch/x86_64/syscall.zig").SyscallFrame;

export fn syscallDispatch(frame: *SyscallFrame) callconv(.c) *SyscallFrame {
    return linux_personality.dispatchLinuxSyscall(frame);
}

pub fn setCurrentTestName(name: []const u8) void {
    linux_personality.setCurrentTestName(name);
}

pub fn initBrk(base: usize) void {
    sys_mm.initBrk(base);
}

pub fn validateUserBuffer(buf_ptr: usize, len: usize) bool {
    return uaccess.validateUserRead(buf_ptr, len);
}

pub fn readUserCString(ptr: usize, out_buf: []u8) uaccess.AccessError![]const u8 {
    return uaccess.copyCString(ptr, out_buf);
}
```

---

## 5. Step-by-Step Implementation Sequence

1. **Step 1: Upgrade Layer 1 (`io.zig`, `errno.zig`, `uaccess.zig`) & Canonicalize `uapi/linux.zig`**
   * Add `cpuRelax()` and `readTsc()` to `src/arch/x86_64/io.zig`.
   * Add `ENAMETOOLONG` (`36`) to `src/uapi/errno.zig`.
   * Implement `src/mm/uaccess.zig` with all functions in Section 4.3 (`validateRangeBounds`, `pageRange`, `validatePagesWith`, `validateUserRangeIn`, `validateUserRange`, `copyFromUser`, `copyToUserIn`, `copyToUser`, `readStruct`, `writeStructIn`, `writeStruct`, `copyCString`, `copyCStringPreview`, `copyCStringArray`).
   * Create `src/uapi/linux.zig` containing all 106 `SYS_*` constants and 14 `extern struct` UAPI types, and update `vfs.zig`, `epoll.zig`, `tty.zig`, `signal.zig`, and `socket.zig` to re-export those types from `src/uapi/linux.zig`.

2. **Step 2: Harden `strace.zig`, `profiler.zig`, `tty.zig`, `signal.zig`, and `task.zig` onto `uaccess`**
   * Migrate `src/syscall/strace.zig` to `uaccess.copyCStringPreview` and `uapi/linux.zig` (remove `dispatch.zig` import and raw `@ptrFromInt`).
   * Migrate `src/syscall/profiler.zig` to call `io.readTsc()` (remove inline `asm`).
   * Refactor `src/drivers/tty.zig` `handleIoctl(req: usize, argp: usize) Errno!isize` to transfer `KernelTermios`, `i32`, and `Winsize` via `uaccess.readStruct` and `uaccess.writeStruct` (remove `is_valid_buf_fn` parameter and all 6 `@ptrFromInt` casts).
   * Refactor `src/proc/signal.zig` (`deliverPendingSignals`, `restoreSignalFrame`) to write/read `SignalFrame` through `uaccess.writeStruct` / `uaccess.readStruct`, removing `validateUserAddress` and raw `@ptrFromInt`. Note: keep kernel-stack `*SyscallFrame` copy clean without `uaccess`.
   * Update `src/proc/task.zig` (`CLONE_PARENT_SETTID`, `CLONE_CHILD_SETTID`) to call `uaccess.writeStructIn(i32, pml4, ptr, &pid_val)`.

3. **Step 3: Decompose `dispatch.zig` into `src/personality/linux/` Domain Modules**
   * Create `sys_fs.zig`, `sys_mm.zig`, `sys_proc.zig`, `sys_ipc.zig`, `sys_net.zig`, `sys_time.zig`, and `mod.zig`.
   * Carefully preserve all subtle Phase 1 control-flow invariants (Pitfalls):
     1. **`len == 0` POSIX behavior:** `uaccess.validateRangeBounds(ptr, 0)` returns `true` so `read(fd, ptr, 0)` / `write(fd, ptr, 0)` continue returning `0` after FD validation, while non-zero accesses require valid canonical PTE permissions.
     2. **`SYS_EXECVE` stack & lifetime safety:** `sys_proc.zig` uses ONE shared `var exec_pool: [4096]u8 = undefined;` in a leaf helper via `uaccess.copyCStringArray` so `argv` and `envp` slices always reside in kernel stack memory (never stale Ring 3 pointers after CR3 changes). Validate `path_str` via `uaccess.copyCString`. Map `error.ENAMETOOLONG` on arg array overflow cleanly.
     3. **Direct frame switching (`.switch_frame`):** `SYS_EXIT`, `SYS_EXIT_GROUP`, `SYS_EXECVE` (on success), `SYS_RT_SIGRETURN`, and `SYS_FUTEX` wait path (`frame.rax = 0` before sleeping and switching via `task.scheduleNextOrWait()`) return `.{ .switch_frame = next_frame }` so `mod.zig` returns directly without overwriting `frame.rax` or double-delivering signals.
     4. **Blocking syscalls (`.block`):** Blocking `read`, `write`, `wait4`, `nanosleep`/`clock_nanosleep`, `pause`, `accept`, `recvfrom`, and `epoll_wait` return `.block`, allowing `mod.zig` `.block_task` to rewind `frame.user_rip -= 2` uniformly.
     5. **Shared waiting / spin loops:** Replace `asm volatile ("pause")` in `SYS_RECVFROM` loop with `io.cpuRelax()`.
     6. **Alignment-safe struct I/O:** Replace every `@as(*T, @ptrFromInt(...))` across `poll`, `stat`, `readv`/`writev`, `epoll_wait`, `pipe2`, `uname`, `clock_gettime`, `gettimeofday`, `setitimer`, `rt_sigaction`, `rt_sigprocmask`, `accept`/`connect`/`bind`/`sendto`/`recvfrom`/`getsockname`/`getpeername`/`socketpair`/`setsockopt`/`getsockopt`, `wait4`, `getcpu`, `sched_getaffinity` with `uaccess.readStruct` / `writeStruct` / `copyFromUser` / `copyToUser`.

4. **Step 4: Replace `src/syscall/dispatch.zig` with Thin Facade & Update `src/main.zig`**
   * Replace the 3,130-line `src/syscall/dispatch.zig` with the < 50-line facade in Section 4.6, keeping the `export fn syscallDispatch` C symbol expected by `syscall_entry.S` and the legacy `validateUserBuffer` / `readUserCString` / `initBrk` / `setCurrentTestName` forwarding functions used by `src/main.zig`.
   * Add `.TASK_021` and `.TASK_022` to `TaskId` in `src/main.zig` and include `uaccess` and `linux_personality` in the kernel `comptime` `refAllDecls` check.

5. **Step 5: Expand Host Unit Tests (`src/host_tests.zig`)**
   * Add unit tests verifying:
     * All 14 `src/uapi/linux.zig` struct sizes and offsets.
     * `errno.toReturn(.ENAMETOOLONG) == -36`.
     * `uaccess.validateRangeBounds` and `uaccess.pageRange` (low NULL-guard `< 0x1000`, `0x0000_7FFF_FFFF_FFFF`, `u64` wraparound, `len == 0`, multi-page span calculation).
     * `uaccess.validatePagesWith` with an injected mock lookup function confirming rejection of missing `PTE_PRESENT`, missing `PTE_USER`, and read-only pages (`PTE_USER` without `PTE_WRITABLE`) on `AccessMode.write` while allowing `.read`.
     * Consistency check that `strace.syscallName` maps every `SYS_*` constant in `src/uapi/linux.zig`.

6. **Step 6: Create Userland Verifier (`src/user/uaccess_test.zig`) & Update Harness (`scripts/verify_qemu.sh`)**
   * Implement `src/user/uaccess_test.zig` covering all 11 adversarial and positive checks listed in Section 6.2.
   * Update `scripts/verify_qemu.sh` to compile `src/user/uaccess_test.zig` into `/bin/uaccess_test` for `TASK_NUM >= 22` and add `22)` in `generate_interactive_stdin` running `/bin/uaccess_test` and `exit 0`.

7. **Step 7: Run Tier 0, Tier 1, Static Boundary Audits, and Tier 2 QEMU + Full Phase 1 Regression**
   * Execute all verification commands in Section 6.1 and confirm zero failures or warnings.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & Spec Check
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Static TCB Boundary Audit (both searches MUST return zero matches / exit 1)
! grep -rn "@ptrFromInt" src/personality/ src/syscall/ src/drivers/tty.zig src/proc/signal.zig
! grep -rn "\basm\b" src/personality/ src/syscall/

# Tier 1: Host Build & Unit Tests + Multi-Config Kernel Compilation
zig build test --summary all
zig build
zig build -Dtask=TASK-012
zig build -Dtask=TASK-020
zig build -Dtask=TASK-022

# Tier 2: QEMU Verification (New TASK-022 + Full Phase 1 Regression)
bash scripts/verify_qemu.sh TASK-022 15
bash scripts/run_regression.sh --stage TASK-020 --timeout 25
```

### 6.2 Expected Output & `uaccess_test.zig` Pass Criteria

* `check_license_guardrails.py`, `check_ascii_integrity.py`, and `check_specs.sh` exit `0`.
* Zero `@ptrFromInt` matches in `src/personality/`, `src/syscall/`, `src/drivers/tty.zig`, `src/proc/signal.zig`, and in `src/proc/task.zig` `cloneCurrentTask` TID writes; zero `asm` matches in `src/personality/` and `src/syscall/`.
* `zig build test --summary all` passes 100% of host unit tests.
* `bash scripts/verify_qemu.sh TASK-022 15` boots Tinux cleanly with zero `#PF`/`#GP`/`#DF`/panic, executes `/bin/uaccess_test` covering all 11 adversarial cases below, prints `[TINUX_TEST] PASS: TASK-022` and `[HARNESS] SUCCESS: TASK-022 verified cleanly!`, and exits `0`:
  1. NULL / low-guard pointers (`0x0`, `0x100`) passed to `write`/`read`/`stat` return `-EFAULT` (`-14`).
  2. Non-canonical / kernel high-half pointers (`0x0000_8000_0000_0000`, `0xFFFF_8000_0000_0000`) return `-EFAULT`.
  3. Integer-overflow buffer (`ptr = 0x0000_7FFF_FFFF_F000`, `len = 8192`) returns `-EFAULT`.
  4. Page-straddling buffer ending in an unmapped guard page returns `-EFAULT` cleanly.
  5. Writing into read-only user memory (`read(fd, ro_page, 16)` on a `PROT_READ` anonymous `mmap` page) returns `-EFAULT` (`AccessMode.write` checks `PTE_WRITABLE`).
  6. Unaligned struct copies (`uname`, `clock_gettime`, `pipe2` targeting `addr | 1`) succeed without alignment traps.
  7. Zero-length `read`/`write` (`count == 0` on open pipe/file) preserves POSIX return `0`.
  8. Non-terminated / overlong user C-string exceeds buffer and returns `-ENAMETOOLONG` (`-36`) or `-EFAULT`.
  9. Invalid `argv` / `envp` pointer passed to `execve` returns `-EFAULT` cleanly without kernel crash.
  10. `ioctl` (`TIOCGWINSZ`) rejects read-only or unmapped user buffers with `-EFAULT` and succeeds on valid user stack structs.
  11. Cross-domain round-trip smoke checks succeed across all 6 personality modules (`sys_fs` `open`/`read`/`write`/`stat`/`getcwd`, `sys_mm` `mmap`/`brk`, `sys_proc` `getpid`/`uname`/`fork`/`wait4`, `sys_ipc` `pipe2`/`rt_sigaction`/`epoll_create1`, `sys_net` `socketpair`, `sys_time` `clock_gettime`/`nanosleep`).
* `bash scripts/run_regression.sh --stage TASK-020 --timeout 25` exits `0` (`25 Passed, 0 Failed, 0 Skipped`).

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or `scripts/verify_qemu.sh` fails 3 consecutive times, halt immediately, run `./scripts/triage_crash.py --out ESCALATION_REPORT.md`, and complete:

```markdown
# Escalation Report: TASK-022

## 1. Failure Summary
* **Failed Stage:** [zig build / zig build test / verify_qemu.sh TASK-022 / run_regression.sh]
* **Attempt History:**
  * Attempt 1: [Changes made and observed output]
  * Attempt 2: [Changes made and observed output]
  * Attempt 3: [Changes made and observed output]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / register dump]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on import DAG cycle, uaccess PTE flag check, Debug stack depth, or SyscallOutcome handling]
```
