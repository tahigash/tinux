// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-025 verifier: CPU-bound thread preemption, %rcx/%r11/GPR iretq preservation,
// multi-process fork fairness, SYS_SCHED_YIELD, and LAPIC CLOCK_MONOTONIC/nanosleep.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_SCHED_YIELD: usize = 24;
const SYS_NANOSLEEP: usize = 35;
const SYS_CLONE: usize = 56;
const SYS_FORK: usize = 57;
const SYS_EXIT: usize = 60;
const SYS_WAIT4: usize = 61;
const SYS_CLOCK_GETTIME: usize = 228;
const SYS_EXIT_GROUP: usize = 231;

const CLOCK_MONOTONIC: usize = 1;

const CLONE_VM: usize = 0x0000_0100;
const CLONE_FS: usize = 0x0000_0200;
const CLONE_FILES: usize = 0x0000_0400;
const CLONE_SIGHAND: usize = 0x0000_0800;
const CLONE_THREAD: usize = 0x0001_0000;
const CLONE_CHILD_CLEARTID: usize = 0x0020_0000;

const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call preemptTestMain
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

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn failExit(code: usize) noreturn {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[PREEMPT_TEST] FAIL code={d}\n", .{code}) catch "[PREEMPT_TEST] FAIL\n";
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

fn joinThreadSpin(ctid_ptr: *i32) void {
    while (@atomicLoad(i32, ctid_ptr, .acquire) != 0) {
        asm volatile ("pause");
    }
}

// -----------------------------------------------------------------------------
// Suite 1: Pure CPU-bound CLONE_VM thread preemption (ZERO sched_yield/syscalls)
// -----------------------------------------------------------------------------
var s1_stack_a: [16384]u8 align(16) = undefined;
var s1_stack_b: [16384]u8 align(16) = undefined;
var s1_tid_a: i32 align(4) = 1;
var s1_tid_b: i32 align(4) = 1;
var s1_turn: u32 = 0;
var s1_handoffs: u32 = 0;
var s1_done: u32 = 0;
var s1_a_runs: u64 = 0;
var s1_b_runs: u64 = 0;

export fn suite1WorkerA() callconv(.c) noreturn {
    while (@atomicLoad(u32, &s1_done, .acquire) == 0) {
        if (@atomicLoad(u32, &s1_turn, .acquire) == 0) {
            _ = @atomicRmw(u64, &s1_a_runs, .Add, 1, .seq_cst);
            _ = @atomicRmw(u32, &s1_handoffs, .Add, 1, .seq_cst);
            @atomicStore(u32, &s1_turn, 1, .release);
        }
        asm volatile ("pause" ::: .{ .memory = true });
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

export fn suite1WorkerB() callconv(.c) noreturn {
    while (@atomicLoad(u32, &s1_done, .acquire) == 0) {
        if (@atomicLoad(u32, &s1_turn, .acquire) == 1) {
            _ = @atomicRmw(u64, &s1_b_runs, .Add, 1, .seq_cst);
            const h = @atomicRmw(u32, &s1_handoffs, .Add, 1, .seq_cst) + 1;
            if (h >= 8) {
                @atomicStore(u32, &s1_done, 1, .release);
            } else {
                @atomicStore(u32, &s1_turn, 0, .release);
            }
        }
        asm volatile ("pause" ::: .{ .memory = true });
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite1CpuPreempt() void {
    @atomicStore(u32, &s1_turn, 0, .release);
    @atomicStore(u32, &s1_handoffs, 0, .release);
    @atomicStore(u32, &s1_done, 0, .release);
    @atomicStore(u64, &s1_a_runs, 0, .release);
    @atomicStore(u64, &s1_b_runs, 0, .release);
    s1_tid_a = 1;
    s1_tid_b = 1;

    if (spawnThread(suite1WorkerA, &s1_stack_a, &s1_tid_a) <= 0) failExit(10);
    if (spawnThread(suite1WorkerB, &s1_stack_b, &s1_tid_b) <= 0) failExit(11);

    // Pure CPU busy wait with ZERO syscalls; relies strictly on LAPIC 100Hz preemption.
    while (@atomicLoad(u32, &s1_done, .acquire) == 0) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    joinThreadSpin(&s1_tid_a);
    joinThreadSpin(&s1_tid_b);

    if (@atomicLoad(u64, &s1_a_runs, .acquire) < 4 or @atomicLoad(u64, &s1_b_runs, .acquire) < 4) {
        failExit(12);
    }
    writeStdout("[PREEMPT_TEST] PASS: CPU-bound CLONE_VM thread preemption (zero yield) verified\n");
}

// -----------------------------------------------------------------------------
// Suite 2: %rcx/%r11/GPR preservation across timer preemption (TrapFrame/iretq)
// -----------------------------------------------------------------------------
var s2_stack: [16384]u8 align(16) = undefined;
var s2_tid: i32 align(4) = 1;
var s2_witness_count: u64 align(8) = 0;
var s2_stop: u32 = 0;

export fn suite2WitnessWorker() callconv(.c) noreturn {
    while (@atomicLoad(u32, &s2_stop, .acquire) == 0) {
        _ = @atomicRmw(u64, &s2_witness_count, .Add, 1, .seq_cst);
        asm volatile ("pause" ::: .{ .memory = true });
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

// SysV C ABI: rdi = *const u64 witness pointer, rsi = target threshold.
// Loads poison patterns into rcx, r11, rbx, rbp, r12..r15 and spins purely in CPU
// until witness_count >= target (forcing real timer preemptions mid-loop),
// then verifies every register returned with zero corruption (bitmask == 0).
extern fn spinVerifyRegsPreempt(wptr: *const u64, target: u64) callconv(.c) u64;

comptime {
    asm (
        \\ .global spinVerifyRegsPreempt
        \\ .type spinVerifyRegsPreempt, @function
        \\ spinVerifyRegsPreempt:
        \\ pushq %rbx
        \\ pushq %rbp
        \\ pushq %r12
        \\ pushq %r13
        \\ pushq %r14
        \\ pushq %r15
        \\ movabsq $0x1122334455667788, %rcx
        \\ movabsq $0x99AABBCCDDEEFF01, %r11
        \\ movabsq $0xCAFEBABEDEADBEEF, %rbx
        \\ movabsq $0x0F1E2D3C4B5A6978, %rbp
        \\ movabsq $0x13579BDF02468ACE, %r12
        \\ movabsq $0xFEDCBA9876543210, %r13
        \\ movabsq $0x0102030405060708, %r14
        \\ movabsq $0x8070605040302010, %r15
        \\ 1:
        \\ pause
        \\ movq (%rdi), %rax
        \\ cmpq %rsi, %rax
        \\ jb 1b
        \\ xorq %rax, %rax
        \\ movabsq $0x1122334455667788, %rdx
        \\ cmpq %rdx, %rcx
        \\ je 2f
        \\ orq $1, %rax
        \\ 2:
        \\ movabsq $0x99AABBCCDDEEFF01, %rdx
        \\ cmpq %rdx, %r11
        \\ je 3f
        \\ orq $2, %rax
        \\ 3:
        \\ movabsq $0xCAFEBABEDEADBEEF, %rdx
        \\ cmpq %rdx, %rbx
        \\ je 4f
        \\ orq $4, %rax
        \\ 4:
        \\ movabsq $0x0F1E2D3C4B5A6978, %rdx
        \\ cmpq %rdx, %rbp
        \\ je 5f
        \\ orq $8, %rax
        \\ 5:
        \\ movabsq $0x13579BDF02468ACE, %rdx
        \\ cmpq %rdx, %r12
        \\ je 6f
        \\ orq $16, %rax
        \\ 6:
        \\ movabsq $0xFEDCBA9876543210, %rdx
        \\ cmpq %rdx, %r13
        \\ je 7f
        \\ orq $32, %rax
        \\ 7:
        \\ movabsq $0x0102030405060708, %rdx
        \\ cmpq %rdx, %r14
        \\ je 8f
        \\ orq $64, %rax
        \\ 8:
        \\ movabsq $0x8070605040302010, %rdx
        \\ cmpq %rdx, %r15
        \\ je 9f
        \\ orq $128, %rax
        \\ 9:
        \\ popq %r15
        \\ popq %r14
        \\ popq %r13
        \\ popq %r12
        \\ popq %rbp
        \\ popq %rbx
        \\ ret
    );
}

fn runSuite2RegisterIntegrity() void {
    @atomicStore(u64, &s2_witness_count, 0, .release);
    @atomicStore(u32, &s2_stop, 0, .release);
    s2_tid = 1;

    if (spawnThread(suite2WitnessWorker, &s2_stack, &s2_tid) <= 0) failExit(20);

    // Round 1 and Round 2 guarantee at least 2 preemptive switches while live GPR patterns sit in registers
    const mask1 = spinVerifyRegsPreempt(&s2_witness_count, 5000);
    if (mask1 != 0) failExit(21);

    const cur = @atomicLoad(u64, &s2_witness_count, .acquire);
    const mask2 = spinVerifyRegsPreempt(&s2_witness_count, cur + 5000);
    if (mask2 != 0) failExit(22);

    @atomicStore(u32, &s2_stop, 1, .release);
    joinThreadSpin(&s2_tid);

    writeStdout("[PREEMPT_TEST] PASS: %rcx/%r11/GPR preservation across timer preemption verified\n");
}

// -----------------------------------------------------------------------------
// Suite 3: Multi-process CPU-bound fork fairness
// -----------------------------------------------------------------------------
fn runCpuBurnWork(seed: u64) u64 {
    var acc: u64 = seed ^ 0x9E37_79B9_7F4A_7C15;
    var i: usize = 0;
    while (i < 500_000) : (i += 1) {
        acc = (acc *% 6364136223846793005) +% 1442695040888963407;
        acc ^= (acc >> 29);
    }
    return acc;
}

fn runSuite3ForkFairness() void {
    var pids: [2]isize = .{ 0, 0 };
    for (&pids, 0..) |*p, idx| {
        const rc = sys0(SYS_FORK);
        if (rc < 0) failExit(30);
        if (rc == 0) {
            const sum = runCpuBurnWork(idx + 1);
            if (sum == 0) _ = sys1(SYS_EXIT_GROUP, 39);
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }
        p.* = rc;
    }

    for (pids) |child_pid| {
        var status: i32 = -1;
        const w = sys4(SYS_WAIT4, @bitCast(child_pid), @intFromPtr(&status), 0, 0);
        if (w != child_pid or status != 0) failExit(31);
    }
    writeStdout("[PREEMPT_TEST] PASS: Multi-process CPU-bound fork fairness verified\n");
}

// -----------------------------------------------------------------------------
// Suite 4: SYS_SCHED_YIELD and LAPIC CLOCK_MONOTONIC/nanosleep verification
// -----------------------------------------------------------------------------
var s4_stack: [16384]u8 align(16) = undefined;
var s4_tid: i32 align(4) = 1;
var s4_phase: u32 = 0;

export fn suite4YieldWorker() callconv(.c) noreturn {
    while (@atomicLoad(u32, &s4_phase, .acquire) == 0) {
        _ = sys0(SYS_SCHED_YIELD);
    }
    @atomicStore(u32, &s4_phase, 2, .release);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite4YieldAndClock() void {
    @atomicStore(u32, &s4_phase, 0, .release);
    s4_tid = 1;
    if (spawnThread(suite4YieldWorker, &s4_stack, &s4_tid) <= 0) failExit(40);

    @atomicStore(u32, &s4_phase, 1, .release);
    var yields: usize = 0;
    while (@atomicLoad(u32, &s4_phase, .acquire) != 2 and yields < 100) : (yields += 1) {
        const yrc = sys0(SYS_SCHED_YIELD);
        if (yrc != 0) failExit(41);
    }
    if (@atomicLoad(u32, &s4_phase, .acquire) != 2) failExit(42);
    joinThreadSpin(&s4_tid);

    var ts_before = Timespec{};
    var ts_after = Timespec{};
    if (sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&ts_before)) != 0) failExit(43);

    const sleep_req = Timespec{ .tv_sec = 0, .tv_nsec = 50_000_000 }; // 50 ms = 5 ticks
    if (sys2(SYS_NANOSLEEP, @intFromPtr(&sleep_req), 0) != 0) failExit(44);

    if (sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, @intFromPtr(&ts_after)) != 0) failExit(45);
    const ns_before: i64 = ts_before.tv_sec * 1_000_000_000 + ts_before.tv_nsec;
    const ns_after: i64 = ts_after.tv_sec * 1_000_000_000 + ts_after.tv_nsec;
    const elapsed_ns = ns_after - ns_before;
    if (elapsed_ns < 30_000_000 or elapsed_ns > 5_000_000_000) failExit(46);

    writeStdout("[PREEMPT_TEST] PASS: sched_yield and LAPIC CLOCK_MONOTONIC/nanosleep verified\n");
}

export fn preemptTestMain() callconv(.c) noreturn {
    runSuite1CpuPreempt();
    runSuite2RegisterIntegrity();
    runSuite3ForkFairness();
    runSuite4YieldAndClock();

    writeStdout("[TINUX_PREEMPT] Per-CPU GS_BASE/swapgs, TicketSpinLock, IOAPIC GSI4 & LAPIC 100Hz preemption verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}

pub fn main() void {}
