// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-026 verifier: sched_setaffinity migration, dual-core barrier/atomics,
// cross-CPU TLB shootdown (Vector 50), work-stealing load balance & concurrent fork/CoW.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_MMAP: usize = 9;
const SYS_MPROTECT: usize = 10;
const SYS_MUNMAP: usize = 11;
const SYS_SCHED_YIELD: usize = 24;
const SYS_CLONE: usize = 56;
const SYS_FORK: usize = 57;
const SYS_EXIT: usize = 60;
const SYS_WAIT4: usize = 61;
const SYS_FUTEX: usize = 202;
const SYS_SCHED_SETAFFINITY: usize = 203;
const SYS_SCHED_GETAFFINITY: usize = 204;
const SYS_EXIT_GROUP: usize = 231;
const SYS_GETCPU: usize = 309;

const FUTEX_WAIT: usize = 0;

const PROT_READ: usize = 0x1;
const PROT_WRITE: usize = 0x2;
const MAP_PRIVATE: usize = 0x02;
const MAP_FIXED: usize = 0x10;
const MAP_ANONYMOUS: usize = 0x20;

const CLONE_VM: usize = 0x0000_0100;
const CLONE_FS: usize = 0x0000_0200;
const CLONE_FILES: usize = 0x0000_0400;
const CLONE_SIGHAND: usize = 0x0000_0800;
const CLONE_THREAD: usize = 0x0001_0000;
const CLONE_CHILD_CLEARTID: usize = 0x0020_0000;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call smpSchedTestMain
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
    const msg = std.fmt.bufPrint(&buf, "[SMP_SCHED_TEST] FAIL code={d}\n", .{code}) catch "[SMP_SCHED_TEST] FAIL\n";
    writeStdout(msg);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn setAffinityMask(mask: u64) void {
    var m: u64 = mask;
    if (sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&m)) != 0) {
        failExit(901);
    }
}

fn getAffinityMask() u64 {
    var m: u64 = 0;
    if (sys3(SYS_SCHED_GETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&m)) != 8) {
        failExit(902);
    }
    return m;
}

fn getCurrentCpu() u32 {
    var cpu: u32 = 999;
    var node: u32 = 999;
    if (sys3(SYS_GETCPU, @intFromPtr(&cpu), @intFromPtr(&node), 0) != 0 or node != 0) {
        failExit(903);
    }
    return cpu;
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

// -----------------------------------------------------------------------------
// Suite 1: sched_setaffinity CPU 0 <-> CPU 1 migration & validation
// -----------------------------------------------------------------------------
fn runSuite1Affinity() void {
    if (getAffinityMask() != 0x03) failExit(10);

    var bad_zero: u64 = 0;
    if (sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&bad_zero)) != -22) failExit(11);

    var bad_oob: u64 = 0x04;
    if (sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&bad_oob)) != -22) failExit(12);

    var good_mask: u64 = 0x01;
    if (sys3(SYS_SCHED_SETAFFINITY, 999999, @sizeOf(u64), @intFromPtr(&good_mask)) != -3) failExit(13);
    if (sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), 0) != -14) failExit(14);

    var round: usize = 0;
    while (round < 4) : (round += 1) {
        setAffinityMask(0x02);
        if (getAffinityMask() != 0x02) failExit(15);
        if (getCurrentCpu() != 1) failExit(16);

        setAffinityMask(0x01);
        if (getAffinityMask() != 0x01) failExit(17);
        if (getCurrentCpu() != 0) failExit(18);
    }

    setAffinityMask(0x03);
    if (getAffinityMask() != 0x03) failExit(19);
    writeStdout("[SMP_SCHED_TEST] PASS: sched_setaffinity CPU 0 <-> CPU 1 migration & getcpu verified\n");
}

// -----------------------------------------------------------------------------
// Suite 2: Simultaneous dual-core parallel barrier & atomic contention
// -----------------------------------------------------------------------------
var s2_stack_a: [16384]u8 align(16) = undefined;
var s2_stack_b: [16384]u8 align(16) = undefined;
var s2_tid_a: i32 align(4) = 1;
var s2_tid_b: i32 align(4) = 1;
var s2_arrived: u32 align(4) = 0;
var s2_cpu0_seen: u32 align(4) = 0;
var s2_cpu1_seen: u32 align(4) = 0;
var s2_counter: u64 align(8) = 0;

export fn suite2WorkerA() callconv(.c) noreturn {
    setAffinityMask(0x01);
    if (getCurrentCpu() != 0) failExit(20);
    @atomicStore(u32, &s2_cpu0_seen, 1, .release);

    _ = @atomicRmw(u32, &s2_arrived, .Add, 1, .seq_cst);
    while (@atomicLoad(u32, &s2_arrived, .acquire) < 2) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        _ = @atomicRmw(u64, &s2_counter, .Add, 1, .seq_cst);
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

export fn suite2WorkerB() callconv(.c) noreturn {
    setAffinityMask(0x02);
    if (getCurrentCpu() != 1) failExit(21);
    @atomicStore(u32, &s2_cpu1_seen, 1, .release);

    _ = @atomicRmw(u32, &s2_arrived, .Add, 1, .seq_cst);
    while (@atomicLoad(u32, &s2_arrived, .acquire) < 2) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        _ = @atomicRmw(u64, &s2_counter, .Add, 1, .seq_cst);
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite2DualCoreBarrier() void {
    @atomicStore(u32, &s2_arrived, 0, .release);
    @atomicStore(u32, &s2_cpu0_seen, 0, .release);
    @atomicStore(u32, &s2_cpu1_seen, 0, .release);
    @atomicStore(u64, &s2_counter, 0, .release);
    s2_tid_a = 1;
    s2_tid_b = 1;

    if (spawnThread(suite2WorkerA, &s2_stack_a, &s2_tid_a) <= 0) failExit(22);
    if (spawnThread(suite2WorkerB, &s2_stack_b, &s2_tid_b) <= 0) failExit(23);

    joinThreadFutex(&s2_tid_a);
    joinThreadFutex(&s2_tid_b);

    if (@atomicLoad(u32, &s2_cpu0_seen, .acquire) != 1 or @atomicLoad(u32, &s2_cpu1_seen, .acquire) != 1) {
        failExit(24);
    }
    if (@atomicLoad(u64, &s2_counter, .acquire) != 40_000) failExit(25);
    writeStdout("[SMP_SCHED_TEST] PASS: Simultaneous dual-core parallel barrier & atomic contention verified\n");
}

// -----------------------------------------------------------------------------
// Suite 3: Cross-CPU TLB shootdown (Vector 50) coherency
// -----------------------------------------------------------------------------
const S3_MAGIC_BASE: u64 = 0xAAAA_0000_0000_0000;
const S3_ROUNDS: u32 = 8;

var s3_stack: [16384]u8 align(16) = undefined;
var s3_tid: i32 align(4) = 1;
var s3_page_vaddr: usize = 0;
var s3_warm: u32 align(4) = 0;
var s3_remapped: u32 align(4) = 0;

export fn suite3Reader() callconv(.c) noreturn {
    setAffinityMask(0x02);
    if (getCurrentCpu() != 1) failExit(30);

    const ptr = @as(*volatile u64, @ptrFromInt(s3_page_vaddr));
    var round: u32 = 1;
    while (round <= S3_ROUNDS) : (round += 1) {
        // Warm CPU 1's TLB on current PFN before Main swaps it with MAP_FIXED
        const pre_val = ptr.*;
        if (pre_val != (S3_MAGIC_BASE | @as(u64, round - 1))) failExit(31);
        @atomicStore(u32, &s3_warm, round, .release);

        while (@atomicLoad(u32, &s3_remapped, .acquire) < round) {
            asm volatile ("pause" ::: .{ .memory = true });
        }

        // Zero syscalls: must see the new PFN written by CPU 0 via Vector 50 shootdown
        const post_val = ptr.*;
        if (post_val != (S3_MAGIC_BASE | @as(u64, round))) failExit(32);
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite3TlbShootdown() void {
    setAffinityMask(0x01);
    if (getCurrentCpu() != 0) failExit(33);

    const neg1: usize = @bitCast(@as(isize, -1));
    const rc = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, neg1, 0);
    if (rc <= 0) failExit(34);
    s3_page_vaddr = @intCast(rc);

    const ptr = @as(*volatile u64, @ptrFromInt(s3_page_vaddr));
    ptr.* = S3_MAGIC_BASE;

    @atomicStore(u32, &s3_warm, 0, .release);
    @atomicStore(u32, &s3_remapped, 0, .release);
    s3_tid = 1;

    if (spawnThread(suite3Reader, &s3_stack, &s3_tid) <= 0) failExit(35);

    var round: u32 = 1;
    while (round <= S3_ROUNDS) : (round += 1) {
        while (@atomicLoad(u32, &s3_warm, .acquire) < round) {
            asm volatile ("pause" ::: .{ .memory = true });
        }

        const r2 = sys6(
            SYS_MMAP,
            s3_page_vaddr,
            4096,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED,
            neg1,
            0,
        );
        if (r2 != @as(isize, @intCast(s3_page_vaddr))) failExit(36);
        ptr.* = S3_MAGIC_BASE | @as(u64, round);
        @atomicStore(u32, &s3_remapped, round, .release);
    }

    joinThreadFutex(&s3_tid);

    if (sys3(SYS_MPROTECT, s3_page_vaddr, 4096, PROT_READ) != 0) failExit(37);
    if (sys2(SYS_MUNMAP, s3_page_vaddr, 4096) != 0) failExit(38);
    setAffinityMask(0x03);
    writeStdout("[SMP_SCHED_TEST] PASS: Cross-CPU TLB shootdown (Vector 50) coherency verified\n");
}

// -----------------------------------------------------------------------------
// Suite 4: Work-stealing load balance & concurrent fork()/CoW
// -----------------------------------------------------------------------------
var s4_stacks: [4][16384]u8 align(16) = undefined;
var s4_tids: [4]i32 align(4) = .{ 1, 1, 1, 1 };
var s4_cpus_seen: u32 align(4) = 0;
var s4_done: u32 align(4) = 0;

export fn suite4LoadWorker() callconv(.c) noreturn {
    var acc: u64 = 0;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        if ((i % 50_000) == 0) {
            const c = getCurrentCpu();
            if (c < 32) {
                _ = @atomicRmw(u32, &s4_cpus_seen, .Or, @as(u32, 1) << @intCast(c), .seq_cst);
            }
        }
        acc +%= i;
    }
    std.mem.doNotOptimizeAway(acc);
    _ = @atomicRmw(u32, &s4_done, .Add, 1, .seq_cst);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite4WorkStealAndFork() void {
    @atomicStore(u32, &s4_cpus_seen, 0, .release);
    @atomicStore(u32, &s4_done, 0, .release);
    for (0..4) |i| {
        s4_tids[i] = 1;
        if (spawnThread(suite4LoadWorker, &s4_stacks[i], &s4_tids[i]) <= 0) failExit(40 + i);
    }
    for (0..4) |i| {
        joinThreadFutex(&s4_tids[i]);
    }
    if (@atomicLoad(u32, &s4_done, .acquire) != 4) failExit(44);
    if ((@atomicLoad(u32, &s4_cpus_seen, .acquire) & 0x03) != 0x03) failExit(45);

    const neg1: usize = @bitCast(@as(isize, -1));
    const cow_rc = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, neg1, 0);
    if (cow_rc <= 0) failExit(46);
    const cow_addr: usize = @intCast(cow_rc);
    const cow_ptr = @as(*volatile u64, @ptrFromInt(cow_addr));
    const seed: u64 = 0x5555_6666_7777_8888;
    cow_ptr.* = seed;

    var child_idx: usize = 0;
    while (child_idx < 4) : (child_idx += 1) {
        const pid = sys0(SYS_FORK);
        if (pid < 0) failExit(47);
        if (pid == 0) {
            if (cow_ptr.* != seed) _ = sys1(SYS_EXIT_GROUP, 90 + child_idx);
            const expected: u64 = 0x9000 + @as(u64, child_idx);
            cow_ptr.* = expected;
            if (cow_ptr.* != expected) _ = sys1(SYS_EXIT_GROUP, 100 + child_idx);
            _ = sys1(SYS_EXIT_GROUP, 40 + child_idx);
            unreachable;
        }
    }

    if (cow_ptr.* != seed) failExit(48);

    var code_sum: usize = 0;
    var reaped: usize = 0;
    while (reaped < 4) : (reaped += 1) {
        var status: i32 = 0;
        const neg1_isize: isize = -1;
        const wpid = sys4(SYS_WAIT4, @bitCast(neg1_isize), @intFromPtr(&status), 0, 0);
        if (wpid <= 0) failExit(49);
        if ((status & 0x7F) != 0) failExit(50);
        const exit_code: usize = @intCast((status >> 8) & 0xFF);
        if (exit_code < 40 or exit_code >= 44) failExit(51);
        code_sum += exit_code;
    }

    if (code_sum != 166) failExit(52);
    if (cow_ptr.* != seed) failExit(53);
    if (sys2(SYS_MUNMAP, cow_addr, 4096) != 0) failExit(54);
    writeStdout("[SMP_SCHED_TEST] PASS: Multi-core work-stealing load balance & concurrent fork/CoW verified\n");
}

export fn smpSchedTestMain() callconv(.c) noreturn {
    runSuite1Affinity();
    runSuite2DualCoreBarrier();
    runSuite3TlbShootdown();
    runSuite4WorkStealAndFork();

    writeStdout("[TINUX_SMP_SCHED] Multi-core per-CPU runqueues, IPI reschedule/TLB shootdown & sched_setaffinity verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
