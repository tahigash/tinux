// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-027 verifier: eventfd2, timerfd_{create,settime,gettime}, signalfd4,
// and unified poll/ppoll/epoll_wait/epoll_pwait (EPOLLET, EPOLLONESHOT, timeouts, sigmask).

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_POLL: usize = 7;
const SYS_RT_SIGACTION: usize = 13;
const SYS_RT_SIGPROCMASK: usize = 14;
const SYS_NANOSLEEP: usize = 35;
const SYS_GETPID: usize = 39;
const SYS_CLONE: usize = 56;
const SYS_EXIT: usize = 60;
const SYS_KILL: usize = 62;
const SYS_FCNTL: usize = 72;
const SYS_FUTEX: usize = 202;
const SYS_CLOCK_GETTIME: usize = 228;
const SYS_EXIT_GROUP: usize = 231;
const SYS_EPOLL_WAIT: usize = 232;
const SYS_EPOLL_CTL: usize = 233;
const SYS_PPOLL: usize = 271;
const SYS_EPOLL_PWAIT: usize = 281;
const SYS_SIGNALFD: usize = 282;
const SYS_TIMERFD_CREATE: usize = 283;
const SYS_EVENTFD: usize = 284;
const SYS_TIMERFD_SETTIME: usize = 286;
const SYS_TIMERFD_GETTIME: usize = 287;
const SYS_SIGNALFD4: usize = 289;
const SYS_EVENTFD2: usize = 290;
const SYS_EPOLL_CREATE1: usize = 291;
const SYS_PIPE2: usize = 293;

const FUTEX_WAIT: usize = 0;
const CLOCK_MONOTONIC: usize = 1;

const EFD_SEMAPHORE: usize = 0x1;
const EFD_NONBLOCK: usize = 0x800;
const EFD_CLOEXEC: usize = 0x80000;

const TFD_NONBLOCK: usize = 0x800;
const TFD_CLOEXEC: usize = 0x80000;
const TFD_TIMER_ABSTIME: usize = 0x1;

const SFD_NONBLOCK: usize = 0x800;
const SFD_CLOEXEC: usize = 0x80000;

const O_NONBLOCK: usize = 0x800;
const F_GETFD: usize = 1;
const F_GETFL: usize = 3;

const POLLIN: i16 = 0x0001;
const POLLOUT: i16 = 0x0004;
const POLLNVAL: i16 = 0x0020;

const EPOLLIN: u32 = 0x0001;
const EPOLLOUT: u32 = 0x0004;
const EPOLLONESHOT: u32 = 0x4000_0000;
const EPOLLET: u32 = 0x8000_0000;
const EPOLL_CTL_ADD: usize = 1;
const EPOLL_CTL_MOD: usize = 3;
const EPOLL_CLOEXEC: usize = 0x80000;

const SIGUSR1: usize = 10;
const SIGUSR2: usize = 12;
const SIG_BLOCK: usize = 0;
const SIG_SETMASK: usize = 2;
const SA_RESTORER: u64 = 0x0400_0000;

const CLONE_VM: usize = 0x0000_0100;
const CLONE_FS: usize = 0x0000_0200;
const CLONE_FILES: usize = 0x0000_0400;
const CLONE_SIGHAND: usize = 0x0000_0800;
const CLONE_THREAD: usize = 0x0001_0000;
const CLONE_CHILD_CLEARTID: usize = 0x0020_0000;

const Timespec = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_nsec: i64 align(1) = 0,
};

const Itimerspec = extern struct {
    it_interval: Timespec = .{},
    it_value: Timespec = .{},
};

const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,
};

const EpollEvent = extern struct {
    events: u32 align(1) = 0,
    data: u64 align(1) = 0,
};

const SignalfdSiginfo = extern struct {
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
};

const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call eventLoopTestMain
    );
}

export fn sigRestorer() callconv(.naked) noreturn {
    asm volatile (
        \\ movq $15, %rax
        \\ syscall
    );
}

inline fn sys0(num: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys2(num: usize, a1: usize, a2: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys4(num: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys5(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys6(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize, a6: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
          [a6] "{r9}" (a6),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn failExit(code: usize) noreturn {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[EVENT_LOOP_TEST] FAIL code={d}\n", .{code}) catch "[EVENT_LOOP_TEST] FAIL\n";
    writeStdout(msg);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn spawnThread(entry: *const fn () callconv(.c) noreturn, stack_buf: []u8, ctid_ptr: *i32) isize {
    const stack_top = @intFromPtr(stack_buf.ptr) + stack_buf.len;
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
    return asm volatile (
        \\ syscall
        \\ testq %%rax, %%rax
        \\ jnz 1f
        \\ xorq %%rbp, %%rbp
        \\ call *%[entry]
        \\ 1:
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (SYS_CLONE),
          [a1] "{rdi}" (flags),
          [a2] "{rsi}" (stack_top),
          [a3] "{rdx}" (@as(usize, 0)),
          [a4] "{r10}" (@intFromPtr(ctid_ptr)),
          [a5] "{r8}" (@as(usize, 0)),
          [entry] "{r9}" (entry),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn joinThreadFutex(ctid_ptr: *i32) void {
    while (true) {
        const cur = @atomicLoad(i32, ctid_ptr, .acquire);
        if (cur == 0) break;
        _ = sys4(SYS_FUTEX, @intFromPtr(ctid_ptr), FUTEX_WAIT, @as(u32, @bitCast(cur)), 0);
    }
}

fn sleepMs(ms: i64) void {
    const ts = Timespec{ .tv_sec = @divTrunc(ms, 1000), .tv_nsec = @rem(ms, 1000) * 1_000_000 };
    if (sys2(SYS_NANOSLEEP, @intFromPtr(&ts), 0) != 0) failExit(901);
}

// -----------------------------------------------------------------------------
// Suite 1: eventfd2 counter, semaphore, validation & cross-thread wakeup
// -----------------------------------------------------------------------------
var s1_stack: [16384]u8 align(16) = undefined;
var s1_tid: i32 align(4) = 1;
var s1_blk_efd: usize = 0;

export fn suite1WriterWorker() callconv(.c) noreturn {
    sleepMs(20);
    const val: u64 = 99;
    if (sys3(SYS_WRITE, s1_blk_efd, @intFromPtr(&val), 8) != 8) failExit(18);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite1Eventfd() void {
    if (sys2(SYS_EVENTFD2, 0, 0x1234) != -22) failExit(10);

    const efd_nb = sys2(SYS_EVENTFD2, 3, EFD_NONBLOCK | EFD_CLOEXEC);
    if (efd_nb < 0) failExit(11);
    const ufd_nb: usize = @intCast(efd_nb);
    if (sys3(SYS_FCNTL, ufd_nb, F_GETFD, 0) != 1) failExit(12);
    if ((sys3(SYS_FCNTL, ufd_nb, F_GETFL, 0) & @as(isize, @intCast(O_NONBLOCK))) == 0) failExit(13);

    var small: u32 = 0;
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&small), 4) != -22) failExit(14);
    if (sys3(SYS_WRITE, ufd_nb, @intFromPtr(&small), 4) != -22) failExit(15);

    const bad_u64: u64 = std.math.maxInt(u64);
    if (sys3(SYS_WRITE, ufd_nb, @intFromPtr(&bad_u64), 8) != -22) failExit(16);

    var val: u64 = 0;
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&val), 8) != 8 or val != 3) failExit(17);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&val), 8) != -11) failExit(19);

    var w: u64 = 5;
    if (sys3(SYS_WRITE, ufd_nb, @intFromPtr(&w), 8) != 8) failExit(100);
    w = 7;
    if (sys3(SYS_WRITE, ufd_nb, @intFromPtr(&w), 8) != 8) failExit(101);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&val), 8) != 8 or val != 12) failExit(102);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&val), 8) != -11) failExit(103);
    if (sys1(SYS_CLOSE, ufd_nb) != 0) failExit(104);

    // Semaphore mode
    const efd_sem = sys2(SYS_EVENTFD2, 3, EFD_SEMAPHORE | EFD_NONBLOCK);
    if (efd_sem < 0) failExit(105);
    const ufd_sem: usize = @intCast(efd_sem);
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        if (sys3(SYS_READ, ufd_sem, @intFromPtr(&val), 8) != 8 or val != 1) failExit(106);
    }
    if (sys3(SYS_READ, ufd_sem, @intFromPtr(&val), 8) != -11) failExit(107);
    if (sys1(SYS_CLOSE, ufd_sem) != 0) failExit(108);

    // Blocking cross-thread wakeup via legacy SYS_EVENTFD(0)
    const efd_blk = sys1(SYS_EVENTFD, 0);
    if (efd_blk < 0) failExit(109);
    s1_blk_efd = @intCast(efd_blk);
    s1_tid = 1;
    if (spawnThread(suite1WriterWorker, &s1_stack, &s1_tid) <= 0) failExit(110);

    if (sys3(SYS_READ, s1_blk_efd, @intFromPtr(&val), 8) != 8 or val != 99) failExit(111);
    joinThreadFutex(&s1_tid);
    if (sys1(SYS_CLOSE, s1_blk_efd) != 0) failExit(112);

    writeStdout("[EVENT_LOOP_TEST] PASS: eventfd2 counter, semaphore, nonblock & cross-thread wakeup verified\n");
}

// -----------------------------------------------------------------------------
// Suite 2: timerfd one-shot, periodic overruns, TFD_TIMER_ABSTIME & gettime
// -----------------------------------------------------------------------------
fn runSuite2Timerfd() void {
    if (sys2(SYS_TIMERFD_CREATE, 99, 0) != -22) failExit(20);
    if (sys2(SYS_TIMERFD_CREATE, CLOCK_MONOTONIC, 0x10) != -22) failExit(21);

    const tfd_nb = sys2(SYS_TIMERFD_CREATE, CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    if (tfd_nb < 0) failExit(22);
    const ufd_nb: usize = @intCast(tfd_nb);

    var u64_buf: u64 = 1;
    var u32_buf: u32 = 0;
    if (sys3(SYS_WRITE, ufd_nb, @intFromPtr(&u64_buf), 8) != -22) failExit(23);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&u32_buf), 4) != -22) failExit(24);

    // Blocking one-shot timerfd
    const tfd_blk = sys2(SYS_TIMERFD_CREATE, CLOCK_MONOTONIC, 0);
    if (tfd_blk < 0) failExit(25);
    const ufd_blk: usize = @intCast(tfd_blk);

    const oneshot = Itimerspec{ .it_value = .{ .tv_sec = 0, .tv_nsec = 30_000_000 } };
    if (sys4(SYS_TIMERFD_SETTIME, ufd_blk, 0, @intFromPtr(&oneshot), 0) != 0) failExit(26);

    var cur_ts = Itimerspec{};
    if (sys2(SYS_TIMERFD_GETTIME, ufd_blk, @intFromPtr(&cur_ts)) != 0) failExit(27);
    if (cur_ts.it_value.tv_nsec <= 0) failExit(28);

    var exp: u64 = 0;
    if (sys3(SYS_READ, ufd_blk, @intFromPtr(&exp), 8) != 8 or exp != 1) failExit(29);
    if (sys2(SYS_TIMERFD_GETTIME, ufd_blk, @intFromPtr(&cur_ts)) != 0) failExit(200);
    if (cur_ts.it_value.tv_sec != 0 or cur_ts.it_value.tv_nsec != 0) failExit(201);
    if (sys1(SYS_CLOSE, ufd_blk) != 0) failExit(202);

    // Periodic timerfd with missed overruns
    const periodic = Itimerspec{
        .it_interval = .{ .tv_sec = 0, .tv_nsec = 20_000_000 },
        .it_value = .{ .tv_sec = 0, .tv_nsec = 20_000_000 },
    };
    if (sys4(SYS_TIMERFD_SETTIME, ufd_nb, 0, @intFromPtr(&periodic), 0) != 0) failExit(203);
    sleepMs(70);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&exp), 8) != 8 or exp < 2) failExit(204);

    // Disarm and verify old_value
    var old_spec = Itimerspec{};
    const zero_spec = Itimerspec{};
    if (sys4(SYS_TIMERFD_SETTIME, ufd_nb, 0, @intFromPtr(&zero_spec), @intFromPtr(&old_spec)) != 0) failExit(205);
    if (old_spec.it_interval.tv_nsec != 20_000_000) failExit(206);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&exp), 8) != -11) failExit(207);

    // ABSTIME already in past -> immediate 1 expiration
    var now_ts = Timespec{};
    if (sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&now_ts)) != 0) failExit(208);
    const abs_past = Itimerspec{ .it_value = now_ts };
    if (sys4(SYS_TIMERFD_SETTIME, ufd_nb, TFD_TIMER_ABSTIME, @intFromPtr(&abs_past), 0) != 0) failExit(209);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&exp), 8) != 8 or exp != 1) failExit(210);

    // ABSTIME in future -> poll waits and delivers
    if (sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&now_ts)) != 0) failExit(211);
    var future_ns = now_ts.tv_nsec + 30_000_000;
    var future_sec = now_ts.tv_sec;
    if (future_ns >= 1_000_000_000) {
        future_ns -= 1_000_000_000;
        future_sec += 1;
    }
    const abs_future = Itimerspec{ .it_value = .{ .tv_sec = future_sec, .tv_nsec = future_ns } };
    if (sys4(SYS_TIMERFD_SETTIME, ufd_nb, TFD_TIMER_ABSTIME, @intFromPtr(&abs_future), 0) != 0) failExit(212);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&exp), 8) != -11) failExit(213);

    var pfd = PollFd{ .fd = @intCast(ufd_nb), .events = POLLIN };
    if (sys3(SYS_POLL, @intFromPtr(&pfd), 1, 500) != 1 or pfd.revents != POLLIN) failExit(214);
    if (sys3(SYS_READ, ufd_nb, @intFromPtr(&exp), 8) != 8 or exp != 1) failExit(215);
    if (sys1(SYS_CLOSE, ufd_nb) != 0) failExit(216);

    writeStdout("[EVENT_LOOP_TEST] PASS: timerfd one-shot, periodic overruns, ABSTIME & gettime verified\n");
}

// -----------------------------------------------------------------------------
// Suite 3: signalfd4 masked signal delivery, SignalfdSiginfo & mask update
// -----------------------------------------------------------------------------
var s3_stack: [16384]u8 align(16) = undefined;
var s3_tid: i32 align(4) = 1;
var s3_main_pid: usize = 0;

export fn suite3KillWorker() callconv(.c) noreturn {
    sleepMs(20);
    _ = sys2(SYS_KILL, s3_main_pid, SIGUSR2);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite3Signalfd() void {
    const mask_usr1: u64 = @as(u64, 1) << (SIGUSR1 - 1);
    const mask_usr2: u64 = @as(u64, 1) << (SIGUSR2 - 1);
    const mask_both: u64 = mask_usr1 | mask_usr2;
    const neg1: usize = @bitCast(@as(isize, -1));

    if (sys4(SYS_SIGNALFD4, neg1, @intFromPtr(&mask_usr1), 4, 0) != -22) failExit(30);
    if (sys4(SYS_SIGNALFD4, neg1, @intFromPtr(&mask_usr1), 8, 0x1234) != -22) failExit(31);

    var old_mask: u64 = 0;
    if (sys4(SYS_RT_SIGPROCMASK, SIG_BLOCK, @intFromPtr(&mask_both), @intFromPtr(&old_mask), 8) != 0) failExit(32);

    const sfd_rc = sys4(SYS_SIGNALFD4, neg1, @intFromPtr(&mask_usr1), 8, SFD_NONBLOCK | SFD_CLOEXEC);
    if (sfd_rc < 0) failExit(33);
    const usfd: usize = @intCast(sfd_rc);

    var info = SignalfdSiginfo{};
    var dummy64: u64 = 0;
    if (sys3(SYS_WRITE, usfd, @intFromPtr(&dummy64), 8) != -22) failExit(34);
    if (sys3(SYS_READ, usfd, @intFromPtr(&info), 64) != -22) failExit(35);
    if (sys3(SYS_READ, usfd, @intFromPtr(&info), @sizeOf(SignalfdSiginfo)) != -11) failExit(36);

    const self_pid: usize = @intCast(sys0(SYS_GETPID));
    s3_main_pid = self_pid;
    if (sys2(SYS_KILL, self_pid, SIGUSR1) != 0) failExit(37);
    if (sys3(SYS_READ, usfd, @intFromPtr(&info), @sizeOf(SignalfdSiginfo)) != @sizeOf(SignalfdSiginfo)) failExit(38);
    if (info.ssi_signo != SIGUSR1 or info.ssi_pid != self_pid) failExit(39);

    // Update existing signalfd mask via SYS_SIGNALFD4 -> add SIGUSR2 and switch to blocking
    if (sys4(SYS_SIGNALFD4, usfd, @intFromPtr(&mask_both), 8, 0) != @as(isize, @intCast(usfd))) failExit(300);

    s3_tid = 1;
    if (spawnThread(suite3KillWorker, &s3_stack, &s3_tid) <= 0) failExit(301);

    info = .{};
    if (sys3(SYS_READ, usfd, @intFromPtr(&info), @sizeOf(SignalfdSiginfo)) != @sizeOf(SignalfdSiginfo)) failExit(302);
    if (info.ssi_signo != SIGUSR2) failExit(303);

    joinThreadFutex(&s3_tid);
    if (sys1(SYS_CLOSE, usfd) != 0) failExit(304);
    if (sys4(SYS_RT_SIGPROCMASK, SIG_SETMASK, @intFromPtr(&old_mask), 0, 8) != 0) failExit(305);

    writeStdout("[EVENT_LOOP_TEST] PASS: signalfd4 masked signal delivery, SignalfdSiginfo & mask update verified\n");
}

// -----------------------------------------------------------------------------
// Suite 4: Unified poll / ppoll / epoll loop (EPOLLET, EPOLLONESHOT, timeout, sigmask)
// -----------------------------------------------------------------------------
var s4_sig_handled: u32 align(4) = 0;
var s4_stack: [16384]u8 align(16) = undefined;
var s4_tid: i32 align(4) = 1;
var s4_target_pid: usize = 0;

export fn sigUsr2Handler(sig: i32) callconv(.c) void {
    if (sig == SIGUSR2) {
        @atomicStore(u32, &s4_sig_handled, 1, .release);
    }
}

export fn suite4SigWorker() callconv(.c) noreturn {
    sleepMs(20);
    _ = sys2(SYS_KILL, s4_target_pid, SIGUSR2);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite4UnifiedLoop() void {
    // 1. Validate POLLNVAL and bounded poll timeout
    var pfd_inv = PollFd{ .fd = 61, .events = POLLIN };
    if (sys3(SYS_POLL, @intFromPtr(&pfd_inv), 1, 0) != 1 or pfd_inv.revents != POLLNVAL) failExit(40);

    var pipefds: [2]i32 = .{ -1, -1 };
    if (sys2(SYS_PIPE2, @intFromPtr(&pipefds), 0) != 0) failExit(41);
    const pr_fd: usize = @intCast(pipefds[0]);
    const pw_fd: usize = @intCast(pipefds[1]);

    const efd_rc = sys2(SYS_EVENTFD2, 0, EFD_NONBLOCK | EFD_CLOEXEC);
    const tfd_rc = sys2(SYS_TIMERFD_CREATE, CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    if (efd_rc < 0 or tfd_rc < 0) failExit(42);
    const uefd: usize = @intCast(efd_rc);
    const utfd: usize = @intCast(tfd_rc);

    const mask_usr1: u64 = @as(u64, 1) << (SIGUSR1 - 1);
    const mask_usr2: u64 = @as(u64, 1) << (SIGUSR2 - 1);
    const mask_both: u64 = mask_usr1 | mask_usr2;
    var saved_mask: u64 = 0;
    if (sys4(SYS_RT_SIGPROCMASK, SIG_BLOCK, @intFromPtr(&mask_both), @intFromPtr(&saved_mask), 8) != 0) failExit(43);

    const neg1: usize = @bitCast(@as(isize, -1));
    const sfd_rc = sys4(SYS_SIGNALFD4, neg1, @intFromPtr(&mask_usr1), 8, SFD_NONBLOCK | SFD_CLOEXEC);
    if (sfd_rc < 0) failExit(44);
    const usfd: usize = @intCast(sfd_rc);

    const ep_rc = sys1(SYS_EPOLL_CREATE1, EPOLL_CLOEXEC);
    if (ep_rc < 0) failExit(45);
    const uepfd: usize = @intCast(ep_rc);

    var ev_pipe = EpollEvent{ .events = EPOLLIN | EPOLLET, .data = 101 };
    var ev_efd = EpollEvent{ .events = EPOLLIN | EPOLLONESHOT, .data = 202 };
    var ev_tfd = EpollEvent{ .events = EPOLLIN, .data = 303 };
    var ev_sfd = EpollEvent{ .events = EPOLLIN, .data = 404 };
    if (sys4(SYS_EPOLL_CTL, uepfd, EPOLL_CTL_ADD, pr_fd, @intFromPtr(&ev_pipe)) != 0) failExit(46);
    if (sys4(SYS_EPOLL_CTL, uepfd, EPOLL_CTL_ADD, uefd, @intFromPtr(&ev_efd)) != 0) failExit(47);
    if (sys4(SYS_EPOLL_CTL, uepfd, EPOLL_CTL_ADD, utfd, @intFromPtr(&ev_tfd)) != 0) failExit(48);
    if (sys4(SYS_EPOLL_CTL, uepfd, EPOLL_CTL_ADD, usfd, @intFromPtr(&ev_sfd)) != 0) failExit(49);

    var out_evs: [8]EpollEvent = @splat(.{});
    if (sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 0) != 0) failExit(400);
    if (sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 25) != 0) failExit(401);

    // 2. Test EPOLLET rising edge & EPOLLONESHOT suppression
    const msg_ab = "ab";
    if (sys3(SYS_WRITE, pw_fd, @intFromPtr(msg_ab.ptr), 2) != 2) failExit(402);
    var e_one: u64 = 1;
    if (sys3(SYS_WRITE, uefd, @intFromPtr(&e_one), 8) != 8) failExit(403);

    const n1 = sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 0);
    if (n1 != 2) failExit(404);

    // Partial read of 1 byte from pipe -> EPOLLET stays quiet, EPOLLONESHOT suppresses efd even before read
    var byte1: u8 = 0;
    if (sys3(SYS_READ, pr_fd, @intFromPtr(&byte1), 1) != 1 or byte1 != 'a') failExit(405);
    if (sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 0) != 0) failExit(406);

    // Drain remaining pipe byte (drops pipe to non-ready -> polls 0 -> rearms ET), drain efd
    if (sys3(SYS_READ, pr_fd, @intFromPtr(&byte1), 1) != 1 or byte1 != 'b') failExit(407);
    var e_drain: u64 = 0;
    if (sys3(SYS_READ, uefd, @intFromPtr(&e_drain), 8) != 8 or e_drain != 1) failExit(408);
    if (sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 0) != 0) failExit(409);

    // Write 'c' to pipe + rearm efd with EPOLL_CTL_MOD + write efd
    const msg_c = "c";
    if (sys3(SYS_WRITE, pw_fd, @intFromPtr(msg_c.ptr), 1) != 1) failExit(410);
    if (sys4(SYS_EPOLL_CTL, uepfd, EPOLL_CTL_MOD, uefd, @intFromPtr(&ev_efd)) != 0) failExit(411);
    if (sys3(SYS_WRITE, uefd, @intFromPtr(&e_one), 8) != 8) failExit(412);

    // Nested epoll inside poll(): efd ready -> epfd is POLLIN
    var ep_pfd = PollFd{ .fd = @intCast(uepfd), .events = POLLIN };
    if (sys3(SYS_POLL, @intFromPtr(&ep_pfd), 1, 0) != 1 or ep_pfd.revents != POLLIN) failExit(413);

    const n2 = sys4(SYS_EPOLL_WAIT, uepfd, @intFromPtr(&out_evs), 8, 0);
    if (n2 != 2) failExit(414);
    if (sys3(SYS_READ, pr_fd, @intFromPtr(&byte1), 1) != 1 or byte1 != 'c') failExit(415);
    if (sys3(SYS_READ, uefd, @intFromPtr(&e_drain), 8) != 8 or e_drain != 1) failExit(416);

    // 3. Test ppoll atomic sigmask swap -> SIGUSR2 interrupts sleep (-EINTR) & restores blocked mask
    const sa = KernelSigAction{
        .sa_handler = @intFromPtr(&sigUsr2Handler),
        .sa_flags = SA_RESTORER,
        .sa_restorer = @intFromPtr(&sigRestorer),
    };
    if (sys4(SYS_RT_SIGACTION, SIGUSR2, @intFromPtr(&sa), 0, 8) != 0) failExit(417);
    @atomicStore(u32, &s4_sig_handled, 0, .release);
    s4_target_pid = @intCast(sys0(SYS_GETPID));
    s4_tid = 1;
    if (spawnThread(suite4SigWorker, &s4_stack, &s4_tid) <= 0) failExit(418);

    var pfd_efd = PollFd{ .fd = @intCast(uefd), .events = POLLIN };
    const tmo_500 = Timespec{ .tv_sec = 0, .tv_nsec = 500_000_000 };
    var unblock_all: u64 = 0;
    const pprc = sys5(SYS_PPOLL, @intFromPtr(&pfd_efd), 1, @intFromPtr(&tmo_500), @intFromPtr(&unblock_all), 8);
    if (pprc != -4) failExit(419);
    if (@atomicLoad(u32, &s4_sig_handled, .acquire) != 1) failExit(420);

    var post_mask: u64 = 0;
    if (sys4(SYS_RT_SIGPROCMASK, SIG_SETMASK, 0, @intFromPtr(&post_mask), 8) != 0) failExit(421);
    if ((post_mask & mask_both) != mask_both) failExit(422);
    joinThreadFutex(&s4_tid);

    // 4. Unified epoll_pwait reactor consuming timerfd + signalfd + pipe together
    const periodic = Itimerspec{
        .it_interval = .{ .tv_sec = 0, .tv_nsec = 20_000_000 },
        .it_value = .{ .tv_sec = 0, .tv_nsec = 20_000_000 },
    };
    if (sys4(SYS_TIMERFD_SETTIME, utfd, 0, @intFromPtr(&periodic), 0) != 0) failExit(423);
    if (sys2(SYS_KILL, s4_target_pid, SIGUSR1) != 0) failExit(424);
    const msg_x = "x";
    if (sys3(SYS_WRITE, pw_fd, @intFromPtr(msg_x.ptr), 1) != 1) failExit(425);

    var seen_pipe = false;
    var seen_tfd = false;
    var seen_sfd = false;
    var iters: usize = 0;
    while ((!seen_pipe or !seen_tfd or !seen_sfd) and iters < 16) : (iters += 1) {
        const cnt = sys6(SYS_EPOLL_PWAIT, uepfd, @intFromPtr(&out_evs), 8, 500, @intFromPtr(&mask_both), 8);
        if (cnt <= 0) failExit(426);
        const ucnt: usize = @intCast(cnt);
        for (out_evs[0..ucnt]) |ev| {
            if (ev.data == 101) {
                if (sys3(SYS_READ, pr_fd, @intFromPtr(&byte1), 1) != 1 or byte1 != 'x') failExit(427);
                seen_pipe = true;
            } else if (ev.data == 303) {
                if (sys3(SYS_READ, utfd, @intFromPtr(&e_drain), 8) == 8 and e_drain >= 1) {
                    seen_tfd = true;
                }
            } else if (ev.data == 404) {
                var sinfo = SignalfdSiginfo{};
                if (sys3(SYS_READ, usfd, @intFromPtr(&sinfo), @sizeOf(SignalfdSiginfo)) == @sizeOf(SignalfdSiginfo) and
                    sinfo.ssi_signo == SIGUSR1)
                {
                    seen_sfd = true;
                }
            }
        }
    }
    if (!seen_pipe or !seen_tfd or !seen_sfd) failExit(428);

    _ = sys1(SYS_CLOSE, uepfd);
    _ = sys1(SYS_CLOSE, usfd);
    _ = sys1(SYS_CLOSE, utfd);
    _ = sys1(SYS_CLOSE, uefd);
    _ = sys1(SYS_CLOSE, pr_fd);
    _ = sys1(SYS_CLOSE, pw_fd);
    _ = sys4(SYS_RT_SIGPROCMASK, SIG_SETMASK, @intFromPtr(&saved_mask), 0, 8);

    writeStdout("[EVENT_LOOP_TEST] PASS: Unified poll/ppoll/epoll (EPOLLET/EPOLLONESHOT/timeout/sigmask) loop verified\n");
}

export fn eventLoopTestMain() callconv(.c) noreturn {
    runSuite1Eventfd();
    runSuite2Timerfd();
    runSuite3Signalfd();
    runSuite4UnifiedLoop();

    writeStdout("[TINUX_EVENT_LOOP] eventfd2, timerfd_*, signalfd4 & full poll/ppoll/epoll integration verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
