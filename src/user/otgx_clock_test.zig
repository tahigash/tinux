// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-041 verifier: calibrated nanosecond CLOCK_TAI/MONOTONIC/REALTIME,
// clock_getres=1ns, sub-10ms clock_nanosleep, futex timeout (-ETIMEDOUT) & bitset,
// /dev/ptp0 ioctls, prctl PR_SET_NAME/PR_GET_NAME, and prlimit64.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_IOCTL: usize = 16;
const SYS_CLONE: usize = 56;
const SYS_EXIT: usize = 60;
const SYS_PRCTL: usize = 157;
const SYS_FUTEX: usize = 202;
const SYS_CLOCK_GETTIME: usize = 228;
const SYS_CLOCK_GETRES: usize = 229;
const SYS_CLOCK_NANOSLEEP: usize = 230;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_PRLIMIT64: usize = 302;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;

const CLOCK_REALTIME: usize = 0;
const CLOCK_MONOTONIC: usize = 1;
const CLOCK_MONOTONIC_COARSE: usize = 6;
const CLOCK_BOOTTIME: usize = 7;
const CLOCK_TAI: usize = 11;
const TIMER_ABSTIME: usize = 1;

const FUTEX_WAIT: usize = 0;
const FUTEX_WAIT_BITSET: usize = 9;
const FUTEX_WAKE_BITSET: usize = 10;
const FUTEX_PRIVATE_FLAG: usize = 128;
const FUTEX_CLOCK_REALTIME: usize = 256;

const ETIMEDOUT: isize = -110;

const PR_SET_NAME: usize = 15;
const PR_GET_NAME: usize = 16;
const RLIMIT_NOFILE: usize = 7;

const PTP_CLOCK_GETCAPS: usize = 0x8050_3D01;
const PTP_SYS_OFFSET: usize = 0x4340_3D05;
const PTP_SYS_OFFSET_PRECISE: usize = 0xC040_3D08;

const CLONE_VM: usize = 0x0000_0100;
const CLONE_FS: usize = 0x0000_0200;
const CLONE_FILES: usize = 0x0000_0400;
const CLONE_SIGHAND: usize = 0x0000_0800;
const CLONE_THREAD: usize = 0x0001_0000;
const CLONE_SETTLS: usize = 0x0008_0000;
const CLONE_PARENT_SETTID: usize = 0x0010_0000;
const CLONE_CHILD_CLEARTID: usize = 0x0020_0000;
const CLONE_CHILD_SETTID: usize = 0x0100_0000;

const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

const RLimit64 = extern struct {
    rlim_cur: u64 = 0,
    rlim_max: u64 = 0,
};

const PtpClockCaps = extern struct {
    max_adj: i32 = 0,
    n_alarm: i32 = 0,
    n_ext_ts: i32 = 0,
    n_per_out: i32 = 0,
    pps: i32 = 0,
    n_pins: i32 = 0,
    cross_timestamping: i32 = 0,
    adjust_phase: i32 = 0,
    max_phase_adj: i32 = 0,
    rsv: [11]i32 = @splat(0),
};

const PtpClockTime = extern struct {
    sec: i64 = 0,
    nsec: u32 = 0,
    reserved: u32 = 0,
};

const PtpSysOffset = extern struct {
    n_samples: u32 = 0,
    rsv: [3]u32 = @splat(0),
    ts: [51]PtpClockTime = @splat(.{}),
};

const PtpSysOffsetPrecise = extern struct {
    device: PtpClockTime = .{},
    sys_realtime: PtpClockTime = .{},
    sys_monoraw: PtpClockTime = .{},
    rsv: [4]u32 = @splat(0),
};

var worker_stack: [16384]u8 align(16) = undefined;
var worker_tls: [64]u8 align(16) = @splat(0);
var parent_tid: i32 = 0;
var child_tid: i32 = 0;
var bitset_futex: i32 = 0;
var worker_started: i32 = 0;
var worker_woke: i32 = 0;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call otgxClockTestMain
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

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[OTGX_041] FAIL code={d}: {s}\n", .{ code, msg }) catch "[OTGX_041] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn tsToNs(ts: Timespec) u64 {
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

fn nsToTs(ns: u64) Timespec {
    return .{
        .tv_sec = @intCast(ns / 1_000_000_000),
        .tv_nsec = @intCast(ns % 1_000_000_000),
    };
}

export fn futexBitsetWorker() callconv(.c) noreturn {
    @atomicStore(i32, &worker_started, 1, .seq_cst);
    const rc = sys6(
        SYS_FUTEX,
        @intFromPtr(&bitset_futex),
        FUTEX_WAIT_BITSET | FUTEX_PRIVATE_FLAG,
        0,
        0,
        0,
        0x0000_0002,
    );
    check(rc == 0, 210, "worker FUTEX_WAIT_BITSET wake");
    @atomicStore(i32, &worker_woke, 1, .seq_cst);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn testClocksAndNanosleep() void {
    var res_mono = Timespec{};
    var res_rt = Timespec{};
    var res_tai = Timespec{};
    var res_coarse = Timespec{};
    check(sys2(SYS_CLOCK_GETRES, CLOCK_MONOTONIC, @intFromPtr(&res_mono)) == 0, 10, "getres mono");
    check(sys2(SYS_CLOCK_GETRES, CLOCK_REALTIME, @intFromPtr(&res_rt)) == 0, 11, "getres rt");
    check(sys2(SYS_CLOCK_GETRES, CLOCK_TAI, @intFromPtr(&res_tai)) == 0, 12, "getres tai");
    check(sys2(SYS_CLOCK_GETRES, CLOCK_MONOTONIC_COARSE, @intFromPtr(&res_coarse)) == 0, 13, "getres coarse");
    check(res_mono.tv_sec == 0 and res_mono.tv_nsec == 1, 14, "mono res != 1ns");
    check(res_rt.tv_sec == 0 and res_rt.tv_nsec == 1, 15, "rt res != 1ns");
    check(res_tai.tv_sec == 0 and res_tai.tv_nsec == 1, 16, "tai res != 1ns");
    check(res_coarse.tv_sec == 0 and res_coarse.tv_nsec == 10_000_000, 17, "coarse res != 10ms");

    var t_rt = Timespec{};
    var t_tai = Timespec{};
    var t_boot = Timespec{};
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_REALTIME, @intFromPtr(&t_rt)) == 0, 20, "gettime rt");
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_TAI, @intFromPtr(&t_tai)) == 0, 21, "gettime tai");
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_BOOTTIME, @intFromPtr(&t_boot)) == 0, 22, "gettime boottime");

    const rt_ns = tsToNs(t_rt);
    const tai_ns = tsToNs(t_tai);
    check(tai_ns > rt_ns, 23, "tai <= rt");
    const delta_ns = tai_ns - rt_ns;
    check(delta_ns >= 36_900_000_000 and delta_ns <= 37_100_000_000, 24, "tai-rt delta != 37s");

    // Sub-10ms relative nanosleep + TIMER_ABSTIME nanosleep
    var m0 = Timespec{};
    var m1 = Timespec{};
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&m0)) == 0, 25, "m0");
    var req = Timespec{ .tv_sec = 0, .tv_nsec = 2_000_000 }; // 2ms
    var rem = Timespec{};
    check(sys4(SYS_CLOCK_NANOSLEEP, CLOCK_MONOTONIC, 0, @intFromPtr(&req), @intFromPtr(&rem)) == 0, 26, "nanosleep 2ms");
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&m1)) == 0, 27, "m1");
    const elapsed_rel = tsToNs(m1) - tsToNs(m0);
    check(elapsed_rel >= 1_500_000, 28, "2ms sleep too short");

    const abs_target = nsToTs(tsToNs(m1) + 2_000_000);
    var m2 = Timespec{};
    check(sys4(SYS_CLOCK_NANOSLEEP, CLOCK_MONOTONIC, TIMER_ABSTIME, @intFromPtr(&abs_target), 0) == 0, 29, "abstime sleep");
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&m2)) == 0, 30, "m2");
    check(tsToNs(m2) >= tsToNs(abs_target), 31, "abstime woke early");

    writeStdout("[OTGX_041_S1] Nanosecond CLOCK_TAI(+37s)/TSC, 1ns getres & sub-10ms nanosleep OK\n");
}

fn testFutexTimeoutsAndBitset() void {
    var fword: i32 = 42;
    const rel_to = Timespec{ .tv_sec = 0, .tv_nsec = 5_000_000 }; // 5ms relative
    const rc1 = sys4(SYS_FUTEX, @intFromPtr(&fword), FUTEX_WAIT | FUTEX_PRIVATE_FLAG, 42, @intFromPtr(&rel_to));
    check(rc1 == ETIMEDOUT, 40, "FUTEX_WAIT timeout != -ETIMEDOUT");

    var now_rt = Timespec{};
    check(sys2(SYS_CLOCK_GETTIME, CLOCK_REALTIME, @intFromPtr(&now_rt)) == 0, 41, "rt for futex");
    const abs_rt = nsToTs(tsToNs(now_rt) + 5_000_000);
    const rc2 = sys6(
        SYS_FUTEX,
        @intFromPtr(&fword),
        FUTEX_WAIT_BITSET | FUTEX_PRIVATE_FLAG | FUTEX_CLOCK_REALTIME,
        42,
        @intFromPtr(&abs_rt),
        0,
        0x0000_0004,
    );
    check(rc2 == ETIMEDOUT, 42, "FUTEX_WAIT_BITSET timeout != -ETIMEDOUT");

    // Bitset selective wake via worker thread
    const stack_top = @intFromPtr(&worker_stack) + worker_stack.len;
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND |
        CLONE_THREAD | CLONE_SETTLS | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID | CLONE_CHILD_SETTID;
    const clone_rc = asm volatile (
        \\ syscall
        \\ testq %%rax, %%rax
        \\ jnz 1f
        \\ xorq %%rbp, %%rbp
        \\ call futexBitsetWorker
        \\ 1:
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (SYS_CLONE),
          [a1] "{rdi}" (flags),
          [a2] "{rsi}" (stack_top),
          [a3] "{rdx}" (@intFromPtr(&parent_tid)),
          [a4] "{r10}" (@intFromPtr(&child_tid)),
          [a5] "{r8}" (@intFromPtr(&worker_tls)),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
    check(clone_rc > 0, 43, "clone futex worker");

    while (@atomicLoad(i32, &worker_started, .seq_cst) == 0) {
        const y = Timespec{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = sys4(SYS_CLOCK_NANOSLEEP, CLOCK_MONOTONIC, 0, @intFromPtr(&y), 0);
    }
    const brief = Timespec{ .tv_sec = 0, .tv_nsec = 2_000_000 };
    _ = sys4(SYS_CLOCK_NANOSLEEP, CLOCK_MONOTONIC, 0, @intFromPtr(&brief), 0);

    // Wrong bitset (0x01) must wake 0
    const w0 = sys6(SYS_FUTEX, @intFromPtr(&bitset_futex), FUTEX_WAKE_BITSET | FUTEX_PRIVATE_FLAG, 1, 0, 0, 0x0000_0001);
    check(w0 == 0, 44, "wrong bitset woke waiter");
    // Matching bitset (0x02) must wake 1
    const w1 = sys6(SYS_FUTEX, @intFromPtr(&bitset_futex), FUTEX_WAKE_BITSET | FUTEX_PRIVATE_FLAG, 1, 0, 0, 0x0000_0002);
    check(w1 == 1, 45, "matching bitset failed to wake");

    while (@atomicLoad(i32, &child_tid, .seq_cst) != 0) {
        const cur = @atomicLoad(i32, &child_tid, .seq_cst);
        if (cur == 0) break;
        const wait_ts = Timespec{ .tv_sec = 0, .tv_nsec = 10_000_000 };
        _ = sys4(SYS_FUTEX, @intFromPtr(&child_tid), FUTEX_WAIT, @as(u32, @bitCast(cur)), @intFromPtr(&wait_ts));
    }
    check(@atomicLoad(i32, &worker_woke, .seq_cst) == 1, 46, "worker_woke not set");

    writeStdout("[OTGX_041_S2] Futex -ETIMEDOUT & FUTEX_WAIT_BITSET/WAKE_BITSET OK\n");
}

fn testPtpDeviceAndPrctl() void {
    const fd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/dev/ptp0".ptr), O_RDONLY, 0);
    check(fd_s >= 0, 50, "open /dev/ptp0");
    const fd: usize = @intCast(fd_s);

    var caps = PtpClockCaps{};
    check(sys3(SYS_IOCTL, fd, PTP_CLOCK_GETCAPS, @intFromPtr(&caps)) == 0, 51, "PTP_CLOCK_GETCAPS");
    check(caps.max_adj == 500_000_000 and caps.cross_timestamping == 1, 52, "ptp caps mismatch");

    var sys_off = PtpSysOffset{ .n_samples = 3 };
    check(sys3(SYS_IOCTL, fd, PTP_SYS_OFFSET, @intFromPtr(&sys_off)) == 0, 53, "PTP_SYS_OFFSET");
    check(sys_off.ts[0].sec > 0 and sys_off.ts[1].sec > 0 and sys_off.ts[6].sec > 0, 54, "ptp sys_offset zero");

    var precise = PtpSysOffsetPrecise{};
    check(sys3(SYS_IOCTL, fd, PTP_SYS_OFFSET_PRECISE, @intFromPtr(&precise)) == 0, 55, "PTP_SYS_OFFSET_PRECISE");
    check(precise.device.sec > 0 and precise.sys_realtime.sec > 0, 56, "ptp precise zero");
    _ = sys1(SYS_CLOSE, fd);

    const set_name = "otgx-worker-1\x00";
    check(sys2(SYS_PRCTL, PR_SET_NAME, @intFromPtr(set_name.ptr)) == 0, 57, "PR_SET_NAME");
    var got_name: [16]u8 = @splat(0);
    check(sys2(SYS_PRCTL, PR_GET_NAME, @intFromPtr(&got_name)) == 0, 58, "PR_GET_NAME");
    check(std.mem.startsWith(u8, &got_name, "otgx-worker-1\x00"), 59, "prctl name mismatch");

    var rl = RLimit64{};
    check(sys4(SYS_PRLIMIT64, 0, RLIMIT_NOFILE, 0, @intFromPtr(&rl)) == 0, 60, "prlimit64");
    check(rl.rlim_cur >= 128, 61, "RLIMIT_NOFILE < 128");

    writeStdout("[OTGX_041_S3] /dev/ptp0 ioctls, prctl PR_SET_NAME/PR_GET_NAME & prlimit64 OK\n");
}

export fn otgxClockTestMain() noreturn {
    testClocksAndNanosleep();
    testFutexTimeoutsAndBitset();
    testPtpDeviceAndPrctl();
    writeStdout("[OTGX_041] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
