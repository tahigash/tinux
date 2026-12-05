# Specification: TASK-027 -- eventfd2, timerfd_*, signalfd4 & Full poll/ppoll/epoll Integration

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Author `docs/architecture/SYSCALL_ABI.md` Section 9 and `SPEC_TASK_027.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit Linux x86_64 UAPI structs/constants, SMP lock ordering (`LockRank.ipc_or_sock`), signal masking rules, and timeout restart invariants.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host tests, Tier 2 QEMU SMP event-loop suite, and full regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every struct exchanged with Linux user space MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated) | Required (Modern Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| Bit cast | `@bitCast(DestType, val)` | `@as(DestType, @bitCast(val))` |
| Alignment cast | `@alignCast(4096, ptr)` | `@as(*align(N) T, @alignCast(ptr))` |
| Enum to integer | `@enumToInt(e)` | `@intFromEnum(e)` |
| Integer to enum | `@intToEnum(MyEnum, i)` | `@as(MyEnum, @enumFromInt(i))` |
| C ABI struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-027`
* **Title:** `eventfd2`, `timerfd_*`, `signalfd4` & Full `poll`/`ppoll`/`epoll` Integration
* **Subsystem:** `fs` / `ipc` / `proc` / `drivers/timer` / `personality/linux`
* **Target Files to Create/Modify:**
  * `src/uapi/linux.zig` (Modify)
  * `src/syscall/strace.zig` (Modify)
  * `src/fs/ops.zig` (Modify)
  * `src/fs/vfs.zig` (Modify)
  * `src/fs/eventfd.zig` (New)
  * `src/fs/timerfd.zig` (New)
  * `src/fs/signalfd.zig` (New)
  * `src/fs/epoll.zig` (Modify)
  * `src/fs/pipe.zig` (Modify)
  * `src/drivers/tty.zig` (Modify)
  * `src/drivers/timer.zig` (Modify)
  * `src/proc/task.zig` (Modify)
  * `src/proc/signal.zig` (Modify)
  * `src/proc/sched.zig` (Modify)
  * `src/personality/linux/mod.zig` (Modify)
  * `src/personality/linux/sys_fs.zig` (Modify)
  * `src/personality/linux/sys_ipc.zig` (Modify)
  * `src/personality/linux/sys_time.zig` (Modify)
  * `src/main.zig` (Modify)
  * `src/host_tests.zig` (Modify)
  * `src/user/event_loop_test.zig` (New)
  * `scripts/verify_qemu.sh` (Modify)
* **Read-Only Reference Files:**
  * `src/uapi/errno.zig`
  * `src/mm/uaccess.zig`
  * `src/sync/spinlock.zig`
  * `src/net/socket.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SYSCALL_ABI.md` (Updated: 113-syscall table, 16-struct UAPI registry, and Section 9 covering `FileOps.poll`, `eventfd2`, `timerfd_*`, `signalfd4`, snapshot-before-poll `epoll`, and blocking timeout/sigmask semantics)
  * `docs/architecture/VFS_SPECIFICATION.md` (Referenced: polymorphic `FileOps` and descriptor ownership)
  * `docs/architecture/SMP_SCHEDULER.md` (Referenced: `LockRank.ipc_or_sock = 50`, Dekker wakeup safety, BSP-only timer tick rules)
* **Normative Public Specifications:**
  * POSIX.1-2024 (`poll`, `ppoll`, signal masks and timers)
  * System V AMD64 ABI Specification (x86_64 register syscall convention)
  * Linux x86_64 Manual Pages (`eventfd(2)`, `timerfd_create(2)`, `signalfd(2)`, `poll(2)`, `epoll(7)`, `epoll_wait(2)`, `epoll_ctl(2)`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, or any external repository.

---

## 3. Linux ABI & UAPI Contract (Audited)

Strict interface contract verified for x86_64 Linux binary compatibility.

### 3.1 System Call Numbers & Signatures (x86_64)

| Syscall | Number | Arg 0 (`rdi`) | Arg 1 (`rsi`) | Arg 2 (`rdx`) | Arg 3 (`r10`) | Arg 4 (`r8`) | Arg 5 (`r9`) | Return (`rax`) |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `sys_poll` | `7` | `fds: [*]LinuxPollFd` | `nfds: usize` | `timeout: i32` | -- | -- | -- | `isize` |
| `sys_epoll_wait` | `232` | `epfd: i32` | `events: [*]LinuxEpollEvent` | `maxevents: i32` | `timeout: i32` | -- | -- | `isize` |
| `sys_epoll_ctl` | `233` | `epfd: i32` | `op: i32` | `fd: i32` | `event: ?*const LinuxEpollEvent` | -- | -- | `isize` |
| `sys_ppoll` | `271` | `fds: [*]LinuxPollFd` | `nfds: usize` | `tmo_p: ?*const LinuxTimespec` | `sigmask: ?*const u64` | `sigsetsize: usize` | -- | `isize` |
| `sys_epoll_pwait` | `281` | `epfd: i32` | `events: [*]LinuxEpollEvent` | `maxevents: i32` | `timeout: i32` | `sigmask: ?*const u64` | `sigsetsize: usize` | `isize` |
| `sys_signalfd` | `282` | `fd: i32` | `mask: *const u64` | `sizemask: usize` | -- | -- | -- | `isize` |
| `sys_timerfd_create` | `283` | `clockid: i32` | `flags: i32` | -- | -- | -- | -- | `isize` |
| `sys_eventfd` | `284` | `initval: u32` | -- | -- | -- | -- | -- | `isize` |
| `sys_timerfd_settime` | `286` | `fd: i32` | `flags: i32` | `new_value: *const LinuxItimerspec` | `old_value: ?*LinuxItimerspec` | -- | -- | `isize` |
| `sys_timerfd_gettime` | `287` | `fd: i32` | `curr_value: *LinuxItimerspec` | -- | -- | -- | -- | `isize` |
| `sys_signalfd4` | `289` | `fd: i32` | `mask: *const u64` | `sizemask: usize` | `flags: i32` | -- | -- | `isize` |
| `sys_eventfd2` | `290` | `initval: u32` | `flags: i32` | -- | -- | -- | -- | `isize` |

### 3.2 Audited Constants & Bit Masks

* **`eventfd2`:** `EFD_SEMAPHORE = 0x1`, `EFD_NONBLOCK = 0x800`, `EFD_CLOEXEC = 0x80000`, `MAX_EVENTFD_COUNTER = 0xFFFF_FFFF_FFFF_FFFE`.
* **`timerfd_*`:** `CLOCK_REALTIME = 0`, `CLOCK_MONOTONIC = 1`, `CLOCK_BOOTTIME = 7`; `TFD_NONBLOCK = 0x800`, `TFD_CLOEXEC = 0x80000`, `TFD_TIMER_ABSTIME = 0x1`, `TFD_TIMER_CANCEL_ON_SET = 0x2`.
* **`signalfd4`:** `SFD_NONBLOCK = 0x800`, `SFD_CLOEXEC = 0x80000`, `SIGNALFD_SIGINFO_SIZE = 128`.
* **`poll`/`epoll`:** `POLLIN = 0x0001`, `POLLPRI = 0x0002`, `POLLOUT = 0x0004`, `POLLERR = 0x0008`, `POLLHUP = 0x0010`, `POLLNVAL = 0x0020`, `POLLRDHUP = 0x2000`; `EPOLLRDHUP = 0x2000`, `EPOLLONESHOT = 0x4000_0000`, `EPOLLET = 0x8000_0000`.

### 3.3 Error Return Values (Negative `Errno`)

Evaluate conditions top-to-bottom and return `-@as(isize, @intFromEnum(Errno.XXX))`:

1. **`-EBADF` (9):** Descriptor out of range, unused, or wrong kind (`timerfd_settime`/`timerfd_gettime` require `TIMERFD`, `epoll_ctl` requires valid `EPOLL` and target fd).
2. **`-EINVAL` (22):** Unknown flags in `eventfd2`/`timerfd_create`/`timerfd_settime`/`signalfd4`; invalid clockid; invalid `timespec` (`tv_sec < 0` or `tv_nsec < 0` or `tv_nsec >= 1_000_000_000`); `eventfd` read/write `< 8` bytes or write value `0xFFFF_FFFF_FFFF_FFFF`; `timerfd`/`signalfd` write; `timerfd` read `< 8` bytes; `signalfd` read `< 128` bytes or `sizemask != 8`; updating a non-signalfd fd via `signalfd(fd >= 0)`; `ppoll`/`epoll_pwait` invalid `sigsetsize != 8` or negative `tv_sec`/`tv_nsec`; `epoll_ctl(epfd == target_fd)` or `maxevents <= 0`.
3. **`-EFAULT` (14):** Null or invalid user pointer passed to `uaccess`.
4. **`-EAGAIN` (11):** Non-blocking `read`/`write` on `eventfd` (counter == 0 or overflow), `timerfd` (expirations == 0), or `signalfd` (no matching pending signals).
5. **`-EMFILE` (24) / `-ENFILE` (23):** Open task FD table or kernel object pool exhausted (`MAX_EVENTFDS`/`MAX_TIMERFDS`/`MAX_SIGNALFDS`).
6. **`-EINTR` (4):** Blocking `poll`/`ppoll`/`epoll_wait`/`epoll_pwait` or `eventfd`/`timerfd`/`signalfd` read interrupted by a deliverable unmasked signal.

---

## 4. Exact Data Structures & Signatures

### 4.1 `src/uapi/linux.zig` New Syscalls & UAPI Structs

```zig
pub const SYS_SIGNALFD: u64 = 282;
pub const SYS_TIMERFD_CREATE: u64 = 283;
pub const SYS_EVENTFD: u64 = 284;
pub const SYS_TIMERFD_SETTIME: u64 = 286;
pub const SYS_TIMERFD_GETTIME: u64 = 287;
pub const SYS_SIGNALFD4: u64 = 289;
pub const SYS_EVENTFD2: u64 = 290;

pub const LinuxItimerspec = extern struct {
    it_interval: LinuxTimespec = .{},
    it_value: LinuxTimespec = .{},

    comptime {
        std.debug.assert(@sizeOf(LinuxItimerspec) == 32);
        std.debug.assert(@offsetOf(LinuxItimerspec, "it_interval") == 0);
        std.debug.assert(@offsetOf(LinuxItimerspec, "it_value") == 16);
    }
};

pub const SignalfdSiginfo = extern struct {
    ssi_signo: u32 = 0,
    ssi_errno: i32 = 0,
    ssi_code: i32 = 0,
    ssi_pid: u32 = 0,
    ssi_uid: u32 = 0,
    ssi_fd: i32 = 0,
    ssi_tid: u32 = 0,
    ssi_band: u32 = 0,
    ssi_overrun: u32 = 0,
    ssi_trapno: u32 = 0,
    ssi_status: i32 = 0,
    ssi_int: i32 = 0,
    ssi_ptr: u64 align(1) = 0,
    ssi_utime: u64 align(1) = 0,
    ssi_stime: u64 align(1) = 0,
    ssi_addr: u64 align(1) = 0,
    ssi_addr_lsb: u16 align(1) = 0,
    __pad2: u16 = 0,
    ssi_syscall: i32 = 0,
    ssi_call_addr: u64 align(1) = 0,
    ssi_arch: u32 = 0,
    __pad: [28]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SignalfdSiginfo) == 128);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_signo") == 0);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_pid") == 12);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_overrun") == 32);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_ptr") == 48);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_addr") == 72);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_addr_lsb") == 80);
    }
};
```

### 4.2 `src/fs/ops.zig` & `src/fs/vfs.zig`

```zig
// src/fs/ops.zig
pub const WaitReason = enum(u8) {
    none = 0,
    pipe_read,
    pipe_write,
    tty,
    sock_read,
    sock_accept,
    epoll,
    eventfd_read,
    eventfd_write,
    timerfd,
    signalfd,
    poll,
};

pub fn defaultPollRw(_: *const anyopaque, _: u64) u32 {
    return 0x0001 | 0x0004; // POLLIN | POLLOUT
}

// FileOps gains:
//   poll: *const fn (fd_ctx: *const anyopaque, pending_signals: u64) u32 = defaultPollRw,

// src/fs/vfs.zig
// FdKind adds: EVENTFD = 10, TIMERFD = 11, SIGNALFD = 12
```

### 4.3 `src/fs/eventfd.zig`, `src/fs/timerfd.zig`, `src/fs/signalfd.zig`, and `src/fs/epoll.zig`

```zig
// src/fs/eventfd.zig
pub const EventFdState = struct {
    counter: u64 = 0,
    semaphore: bool = false,
    pub fn tryRead(self: *EventFdState) ?u64;
    pub fn tryWrite(self: *EventFdState, addend: u64) Errno!void;
    pub fn pollMask(self: *const EventFdState) u32;
};

// src/fs/timerfd.zig
pub const TimerFdState = struct {
    armed: bool = false,
    next_tick: u64 = 0,
    interval_ticks: u64 = 0,
    expirations: u64 = 0,
    pub fn setTime(self: *TimerFdState, now_ticks: u64, abstime: bool, interval: LinuxTimespec, value: LinuxTimespec) Errno!LinuxItimerspec;
    pub fn getTime(self: *const TimerFdState, now_ticks: u64) LinuxItimerspec;
    pub fn onTick(self: *TimerFdState, now_ticks: u64) bool;
    pub fn tryRead(self: *TimerFdState) ?u64;
    pub fn pollMask(self: *const TimerFdState) u32;
};
pub fn timespecToTicks(ts: LinuxTimespec) Errno!u64;
pub fn ticksToTimespec(ticks: u64) LinuxTimespec;
pub fn tickAll(now_ticks: u64) void;

// src/fs/signalfd.zig
pub const SignalFdState = struct {
    watch_mask: u64 = 0,
    pub fn setMask(self: *SignalFdState, mask: u64) void;
    pub fn pollMask(self: *const SignalFdState, pending_signals: u64) u32;
    pub fn consumeNextInfo(self: *const SignalFdState, pending_signals: *u64, sender_pids: *const [65]u32) ?SignalfdSiginfo;
};
pub fn openOrUpdate(existing_idx: ?usize, mask: u64) Errno!usize;

// src/fs/epoll.zig
pub const MAX_EPOLL_INSTANCES: usize = 32;
pub const MAX_EPOLL_ITEMS: usize = 64;
pub fn evaluateEpollItem(item: *EpollItem, raw_ready: u32) u32;
pub fn checkFdReady(entry: *const vfs.FdEntry, watched: u32, pending_signals: u64, depth: u8) u32;
pub fn collectReadyEvents(idx: usize, fd_table: *const [vfs.MAX_OPEN_FILES]vfs.FdEntry, pending_signals: u64, out_events: []LinuxEpollEvent) usize;
```

---

## 5. Step-by-Step Implementation Logic & Invariants

1. **Step 1: UAPI, Strace & Core VFS Hooks (`linux.zig`, `strace.zig`, `ops.zig`, `vfs.zig`)**
   - Add `SYS_SIGNALFD`..`SYS_EVENTFD2`, `EFD_*`, `TFD_*`, `SFD_*`, `CLOCK_*`, `POLL*`/`EPOLL*`, `LinuxItimerspec`, and `SignalfdSiginfo` to `src/uapi/linux.zig`.
   - Map all 7 new syscall numbers in `src/syscall/strace.zig` (`113` total).
   - Add `FileOps.poll`, new `WaitReason` variants, and `FdKind.{EVENTFD, TIMERFD, SIGNALFD}`.

2. **Step 2: Core Event Subsystems (`eventfd.zig`, `timerfd.zig`, `signalfd.zig`, `epoll.zig`, `pipe.zig`, `tty.zig`, `timer.zig`)**
   - Implement `eventfd.zig`, `timerfd.zig`, and `signalfd.zig` with pure host-testable inner state structs wrapped by SMP-safe `IrqSpinLock(.ipc_or_sock)` pools (size `64` each). Release locks strictly BEFORE waking tasks.
   - Update `pipe.zig`, `tty.zig`, and `epoll.zig` to wake `.WAITING_POLL` and `.WAITING_EPOLL` tasks on state changes (`wakePollAndEpollWaiters`), and refactor `epoll.collectReadyEvents` to use the snapshot-before-poll pattern (`epoll_lock` never held across `FileOps.poll`).
   - Hook `timerfd.tickAll(now)` strictly inside BSP (`cpu.cpu_id == 0`) tick handling in `drivers/timer.zig`, `proc/task.zig`, and `proc/sched.zig`.

3. **Step 3: Task Wait States, Masked-Signal Wakeup & Scheduling (`task.zig`, `signal.zig`, `mod.zig`)**
   - Add `.WAITING_EVENTFD_READ`, `.WAITING_EVENTFD_WRITE`, `.WAITING_TIMERFD`, `.WAITING_SIGNALFD`, `.WAITING_POLL` to `TaskState`.
   - Add `wait_efd_idx`, `wait_tfd_idx`, `wait_sfd_idx`, `poll_deadline_active`, `poll_has_deadline`, `poll_deadline_tick`, `poll_saved_sigmask`, `poll_has_saved_sigmask`, `sig_sender_pid: [65]u32` to `Task` (reset cleanly on `forkCurrentTask`/`cloneCurrentTask`/`execve`).
   - Update `signal.sendSignalToTask`: record sender PID, check if `t` is blocked in `.WAITING_SIGNALFD` / `.WAITING_POLL` / `.WAITING_EPOLL` with a matching open `FdKind.SIGNALFD` mask (waking `t` even when the signal bit is masked in `t.sig_mask`), and store state via `task.wakeTaskByIndex`.
   - In `personality/linux/mod.zig`: update `.finalize` to clear transient `poll_deadline_active` and restore `poll_has_saved_sigmask` cleanly whenever returning to userspace from a restarted/completed wait syscall.

4. **Step 4: Personality FileOps & Syscalls (`sys_fs.zig`, `sys_ipc.zig`, `sys_time.zig`, `main.zig`)**
   - Implement `EVENTFD_OPS`, `TIMERFD_OPS`, `SIGNALFD_OPS` and `.poll` methods on `CONSOLE_OPS`, `PIPE_*`, `SOCKET_OPS`, `EPOLL_OPS`, `REG_FILE_OPS`, `BLKDEV_OPS` in `sys_fs.zig` and `vfs.zig`.
   - Add `handleEventfd`, `handleSignalfd`, blocking/deadline/sigmask `handlePoll`, and blocking/deadline/sigmask `handleEpollWait` to `sys_ipc.zig`.
   - Add `handleTimerfdCreate`, `handleTimerfdSettime`, and `handleTimerfdGettime` to `sys_time.zig` and route all 7 new syscalls in `personality/linux/mod.zig`.
   - Advance `TaskId.TASK_027` in `src/main.zig` (initializing `eventfd.init()`, `timerfd.init()`, `signalfd.init()`, keeping SMP enabled via `@intFromEnum(target_task) >= @intFromEnum(TaskId.TASK_026)`).

5. **Step 5: Host Tests & Ring 3 Challenger (`host_tests.zig`, `event_loop_test.zig`, `verify_qemu.sh`)**
   - Update UAPI struct count (`16`) and `strace` syscall count (`113`) assertions and add 4 pure host unit tests (`EventFdState`, `TimerFdState`, `SignalFdState`, `epoll.evaluateEpollItem`) in `src/host_tests.zig`.
   - Create `src/user/event_loop_test.zig` exercising `eventfd2`, `timerfd_*`, `signalfd4`, and unified `poll`/`ppoll`/`epoll_wait`/`epoll_pwait`, and wire `27)` in `scripts/verify_qemu.sh`.

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **No Nested Same-Rank Locks in `epoll`:** `epoll_lock` and `pipe_lock` / `eventfd_lock` / `timerfd_lock` / `signalfd_lock` / `tty_lock` share `LockRank.ipc_or_sock (50)`. NEVER call `FileOps.poll` while holding `epoll_lock`; always snapshot `EpollItem`s first and drop `epoll_lock`.
2. **Masked Signals Must Wake `signalfd` / `poll` / `epoll`:** Standard `signalfd` users keep the target signal blocked via `rt_sigprocmask(SIG_BLOCK, ...)`. `sendSignalToTask` MUST still wake `WAITING_SIGNALFD`, `WAITING_POLL`, and `WAITING_EPOLL` tasks when an open `SIGNALFD` watches that signal bit.
3. **Preserve Deadlines Across `user_rip -= 2` Restart:** Do NOT recalculate `poll_deadline_tick` when restarting an interrupted/woken `poll`/`ppoll`/`epoll_wait`/`epoll_pwait`; latch it once per blocking call and clear `poll_deadline_active` on exit/completion.
4. **BSP-Only `timerfd.tickAll`:** AP1 MUST NOT call `timerfd.tickAll`; only `cpu_id == 0` advances `ticks` and fires `timerfd` expirations.
5. **Non-Blocking & Cloexec Parity:** `EFD_NONBLOCK`, `TFD_NONBLOCK`, and `SFD_NONBLOCK` map directly to `vfs.O_NONBLOCK` (`0x800`) on `FdEntry.flags` so both `read`/`write` and `fcntl(F_SETFL)` work uniformly.
6. **Keep `strace.syscallName` Synchronized:** Every new `SYS_*` constant in `src/uapi/linux.zig` MUST have an exact case in `src/syscall/strace.zig` so the host `strace` parity test passes.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & spec readiness
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host unit tests (including 16 UAPI structs, 113 syscalls & pure event/timer/signal/epoll states)
zig build test --summary all

# Tier 2: QEMU SMP event-loop verification & cumulative regressions
zig build -Dtask=TASK-027
./scripts/verify_qemu.sh TASK-027 25
./scripts/verify_qemu.sh TASK-027 25
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-027 25
./scripts/verify_qemu.sh TASK-026 25
./scripts/verify_qemu.sh TASK-025 20
./scripts/verify_qemu.sh TASK-024 20
./scripts/verify_qemu.sh TASK-023 15
./scripts/verify_qemu.sh TASK-022 15
./scripts/run_regression.sh --stage TASK-020 --timeout 25
./scripts/preflight_check.sh
```

### 6.2 Expected Output (Pass Criteria)

* `zig build test --summary all`: all host unit tests pass cleanly with zero leaks.
* `zig build -Dtask=TASK-027`: compiles with zero errors and zero warnings.
* QEMU (`-smp 2`) serial log runs `event_loop_test` through all 4 suites and exits with code `33`:
  ```text
  [TINUX_TEST] START: TASK-027
  [EVENT_LOOP_TEST] PASS: eventfd2 counter, semaphore, nonblock & cross-thread wakeup verified
  [EVENT_LOOP_TEST] PASS: timerfd one-shot, periodic overruns, ABSTIME & gettime verified
  [EVENT_LOOP_TEST] PASS: signalfd4 masked signal delivery, SignalfdSiginfo & mask update verified
  [EVENT_LOOP_TEST] PASS: Unified poll/ppoll/epoll (EPOLLET/EPOLLONESHOT/timeout/sigmask) loop verified
  [TINUX_EVENT_LOOP] eventfd2, timerfd_*, signalfd4 & full poll/ppoll/epoll integration verified!
  [TINUX_TEST] PASS: TASK-027
  ```
* Zero kernel panics, unexpected `#PF`/`#GP`/`#DF`, lock-order violations, or deadlocks across `TASK-027`, `TASK-022..026`, and `run_regression.sh --stage TASK-020`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-027

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / QEMU SMP Boot / eventfd2 / timerfd / signalfd4 / poll-epoll]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / register dump]
```

## 3. Current Code Diff
```diff
[Relevant source code changes or git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on lock rank violation, wakeup window, or UAPI flag mismatch]
```
