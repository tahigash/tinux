// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Per-CPU SMP runqueues, idle/load-aware placement, single-lock work stealing,
// Task.on_cpu handoff trampoline, and Vector 49 reschedule IPI handling.

const std = @import("std");
const builtin = @import("builtin");
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;
const idt = hal.trap;
const syscall_arch = hal.syscall;
const vmm = @import("../mm/vmm.zig");
const vma = @import("../mm/vma.zig");
const spinlock = @import("../sync/spinlock.zig");
const task = @import("task.zig");
const signal = @import("signal.zig");

pub const MAX_CPUS: usize = percpu.MAX_CPUS;
pub const RUNQUEUE_CAP: usize = 256;
pub const SCHED_STACK_SIZE: usize = 16384;
pub const IDLE_TASK_IDX: usize = percpu.IDLE_TASK_IDX;

pub const RunQueue = struct {
    items: [RUNQUEUE_CAP]usize = @splat(0),
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    pub fn len(self: *const RunQueue) usize {
        return self.count;
    }

    pub fn contains(self: *const RunQueue, task_idx: usize) bool {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = (self.head + i) % RUNQUEUE_CAP;
            if (self.items[slot] == task_idx) return true;
        }
        return false;
    }

    pub fn pushUnique(self: *RunQueue, task_idx: usize) bool {
        if (self.contains(task_idx)) return true;
        if (self.count >= RUNQUEUE_CAP) return false;
        self.items[self.tail] = task_idx;
        self.tail = (self.tail + 1) % RUNQUEUE_CAP;
        self.count += 1;
        return true;
    }

    pub fn pop(self: *RunQueue) ?usize {
        if (self.count == 0) return null;
        const val = self.items[self.head];
        self.head = (self.head + 1) % RUNQUEUE_CAP;
        self.count -= 1;
        return val;
    }

    pub fn stealOldest(self: *RunQueue) ?usize {
        return self.pop();
    }

    pub fn remove(self: *RunQueue, task_idx: usize) bool {
        if (self.count == 0) return false;
        var found: ?usize = null;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = (self.head + i) % RUNQUEUE_CAP;
            if (self.items[slot] == task_idx) {
                found = i;
                break;
            }
        }
        const pos = found orelse return false;

        var k = pos;
        while (k + 1 < self.count) : (k += 1) {
            const dst_slot = (self.head + k) % RUNQUEUE_CAP;
            const src_slot = (self.head + k + 1) % RUNQUEUE_CAP;
            self.items[dst_slot] = self.items[src_slot];
        }
        self.tail = if (self.tail == 0) RUNQUEUE_CAP - 1 else self.tail - 1;
        self.items[self.tail] = 0;
        self.count -= 1;
        return true;
    }
};

pub fn selectTargetCpu(
    affinity_mask: u64,
    preferred_cpu: usize,
    loads: *const [MAX_CPUS]usize,
    online_mask: u64,
    idle_mask: u64,
) usize {
    const valid_online: u64 = if (online_mask != 0) online_mask else 1;
    const eligible: u64 = blk: {
        const filtered = affinity_mask & valid_online;
        break :blk if (filtered != 0) filtered else valid_online;
    };

    if (preferred_cpu < MAX_CPUS) {
        const pref_bit = @as(u64, 1) << @intCast(preferred_cpu);
        if ((eligible & idle_mask & pref_bit) != 0) {
            return preferred_cpu;
        }
    }

    var c: usize = 0;
    while (c < MAX_CPUS) : (c += 1) {
        const c_bit = @as(u64, 1) << @intCast(c);
        if ((eligible & idle_mask & c_bit) != 0) {
            return c;
        }
    }

    var best_cpu: usize = @ctz(eligible);
    var best_load: usize = if (best_cpu < MAX_CPUS) loads[best_cpu] else std.math.maxInt(usize);

    if (preferred_cpu < MAX_CPUS) {
        const pref_bit = @as(u64, 1) << @intCast(preferred_cpu);
        if ((eligible & pref_bit) != 0) {
            best_cpu = preferred_cpu;
            best_load = loads[preferred_cpu];
        }
    }

    c = 0;
    while (c < MAX_CPUS) : (c += 1) {
        const c_bit = @as(u64, 1) << @intCast(c);
        if ((eligible & c_bit) == 0) continue;
        if (loads[c] < best_load) {
            best_load = loads[c];
            best_cpu = c;
        }
    }

    return best_cpu;
}

pub fn selectStealVictim(
    my_cpu: usize,
    loads: *const [MAX_CPUS]usize,
    online_mask: u64,
) ?usize {
    var best_cpu: ?usize = null;
    var best_load: usize = 0;

    var c: usize = 0;
    while (c < MAX_CPUS) : (c += 1) {
        if (c == my_cpu) continue;
        const c_bit = @as(u64, 1) << @intCast(c);
        if ((online_mask & c_bit) == 0) continue;
        if (loads[c] > best_load) {
            best_load = loads[c];
            best_cpu = c;
        }
    }
    return best_cpu;
}

const CpuRunQueue = struct {
    lock: spinlock.IrqSpinLock align(64) = .init(.runqueue),
    queue: RunQueue = .{},
    enqueued_count: std.atomic.Value(usize) = .init(0),
    idle: std.atomic.Value(bool) = .init(false),
};

const LeaveKind = enum(u8) {
    preempt_ready,
    yield_ready,
    migrate_ready,
    blocked,
    exit_zombie,
    exit_dead_thread,
};

const LeaveRequest = struct {
    kind: LeaveKind = .blocked,
    prev_idx: usize = 0,
    deferred_as: ?usize = null,
    exit_status: i32 = 0,
    term_sig: u32 = 0,
};

var smp_enabled: bool = false;
var runqueues: [MAX_CPUS]CpuRunQueue = @splat(.{});
var cpu_sched_stacks: [MAX_CPUS][SCHED_STACK_SIZE]u8 align(16) = undefined;
var leave_requests: [MAX_CPUS]LeaveRequest = @splat(.{});

pub fn getSchedStackTop(cpu_id: usize) usize {
    std.debug.assert(cpu_id < MAX_CPUS);
    return @intFromPtr(&cpu_sched_stacks[cpu_id]) + SCHED_STACK_SIZE;
}

pub fn init(enable_smp: bool) void {
    smp_enabled = enable_smp;
    for (&runqueues) |*rq| {
        rq.* = .{};
    }
    for (&leave_requests) |*lr| {
        lr.* = .{};
    }
    percpu.getByIndex(0).sched_stack_top = getSchedStackTop(0);
}

pub fn isSmpEnabled() bool {
    return smp_enabled;
}

pub fn onlineCpuMask() u64 {
    if (!smp_enabled) return 1;
    const count = hal.smp.getOnlineCpuCount();
    const capped: u6 = @intCast(@min(@max(count, 1), 63));
    return (@as(u64, 1) << capped) - 1;
}

fn snapshotLoadsAndIdle(loads_out: *[MAX_CPUS]usize, idle_mask_out: *u64) void {
    var imask: u64 = 0;
    for (0..MAX_CPUS) |c| {
        loads_out[c] = runqueues[c].enqueued_count.load(.monotonic);
        if (runqueues[c].idle.load(.acquire)) {
            imask |= (@as(u64, 1) << @intCast(c));
        }
    }
    idle_mask_out.* = imask;
}

pub fn enqueueTask(task_idx: usize, preferred_cpu: usize) void {
    const t = task.getTaskAt(task_idx) orelse return;
    if (t.on_cpu.load(.seq_cst) != -1) return;

    var loads: [MAX_CPUS]usize = undefined;
    var idle_mask: u64 = 0;
    snapshotLoadsAndIdle(&loads, &idle_mask);

    const target_cpu = selectTargetCpu(
        t.cpu_affinity_mask,
        preferred_cpu,
        &loads,
        onlineCpuMask(),
        idle_mask,
    );

    {
        const guard = runqueues[target_cpu].lock.acquire();
        defer guard.release();
        if (t.state != .READY or t.on_cpu.load(.acquire) != -1) return;
        _ = runqueues[target_cpu].queue.pushUnique(task_idx);
        runqueues[target_cpu].enqueued_count.store(runqueues[target_cpu].queue.len(), .release);
        t.last_cpu = @intCast(target_cpu);
    }

    const my_cpu = percpu.currentCpuId();
    if (target_cpu != my_cpu and smp_enabled and hal.smp.isSmpReleased()) {
        hal.smp.sendReschedIpi(target_cpu);
    }
}

pub fn removeFromAllQueues(task_idx: usize) void {
    for (&runqueues) |*rq| {
        const guard = rq.lock.acquire();
        defer guard.release();
        if (rq.queue.remove(task_idx)) {
            rq.enqueued_count.store(rq.queue.len(), .release);
        }
    }
}

pub fn migrateReadyTask(task_idx: usize, new_mask: u64) void {
    removeFromAllQueues(task_idx);
    if (task.getTaskAt(task_idx)) |t| {
        const running_cpu = t.on_cpu.load(.acquire);
        if (running_cpu >= 0) {
            const my_cpu = percpu.currentCpuId();
            const run_bit = @as(u64, 1) << @intCast(running_cpu);
            if (running_cpu != @as(i32, @intCast(my_cpu)) and (new_mask & run_bit) == 0 and
                smp_enabled and hal.smp.isSmpReleased())
            {
                hal.smp.sendReschedIpi(@intCast(running_cpu));
            }
            return;
        }
    }
    const masked = new_mask & onlineCpuMask();
    const pref: usize = if (masked != 0) @ctz(masked) else 0;
    enqueueTask(task_idx, pref);
}

fn dispatchLeave(cpu_id: usize, req: LeaveRequest) noreturn {
    hal.irq.disable();
    if (req.kind != .exit_zombie and req.kind != .exit_dead_thread) {
        task.saveTaskFpuState(req.prev_idx);
    }
    leave_requests[cpu_id] = req;
    syscall_arch.switchToSchedStack(getSchedStackTop(cpu_id), &schedContinueOnStack, cpu_id);
}

pub fn blockAndSwitch(cur_idx: usize, deferred_as: ?usize) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .blocked,
        .prev_idx = cur_idx,
        .deferred_as = deferred_as,
    });
}

pub fn preemptAndSwitch(cur_idx: usize) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .preempt_ready,
        .prev_idx = cur_idx,
    });
}

pub fn yieldAndSwitch(cur_idx: usize) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .yield_ready,
        .prev_idx = cur_idx,
    });
}

pub fn migrateAndSwitch(cur_idx: usize) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .migrate_ready,
        .prev_idx = cur_idx,
    });
}

pub fn exitZombieAndSwitch(cur_idx: usize, exit_status: i32, term_sig: u32) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .exit_zombie,
        .prev_idx = cur_idx,
        .exit_status = exit_status,
        .term_sig = term_sig,
    });
}

pub fn exitDeadThreadAndSwitch(cur_idx: usize, deferred_as: ?usize) noreturn {
    const cpu_id = percpu.currentCpuId();
    dispatchLeave(cpu_id, .{
        .kind = .exit_dead_thread,
        .prev_idx = cur_idx,
        .deferred_as = deferred_as,
    });
}

fn tryClaimFromQueue(cpu_id: usize, queue_cpu: usize) ?usize {
    const my_bit = @as(u64, 1) << @intCast(cpu_id);
    const rq = &runqueues[queue_cpu];

    const guard = rq.lock.acquire();
    defer guard.release();

    const n = rq.queue.len();
    var skipped: [RUNQUEUE_CAP]usize = undefined;
    var skipped_count: usize = 0;
    var claimed: ?usize = null;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const cand = rq.queue.pop() orelse break;
        const t = task.getTaskAt(cand) orelse continue;

        if (t.state != .READY) continue;
        if ((t.cpu_affinity_mask & my_bit) == 0) {
            if (skipped_count < skipped.len) {
                skipped[skipped_count] = cand;
                skipped_count += 1;
            }
            continue;
        }
        if (t.on_cpu.cmpxchgStrong(-1, @intCast(cpu_id), .acq_rel, .acquire) == null) {
            if (t.state == .READY) {
                claimed = cand;
                break;
            }
            t.on_cpu.store(-1, .release);
        } else {
            if (skipped_count < skipped.len) {
                skipped[skipped_count] = cand;
                skipped_count += 1;
            }
        }
    }

    for (skipped[0..skipped_count]) |idx| {
        _ = rq.queue.pushUnique(idx);
    }
    rq.enqueued_count.store(rq.queue.len(), .release);
    return claimed;
}

fn claimNextTaskForCpu(cpu_id: usize) ?usize {
    if (tryClaimFromQueue(cpu_id, cpu_id)) |idx| {
        return idx;
    }

    if (hal.smp.getOnlineCpuCount() > 1) {
        var loads: [MAX_CPUS]usize = undefined;
        var idle_mask: u64 = 0;
        snapshotLoadsAndIdle(&loads, &idle_mask);
        if (selectStealVictim(cpu_id, &loads, onlineCpuMask())) |victim| {
            if (tryClaimFromQueue(cpu_id, victim)) |idx| {
                return idx;
            }
        }
    }

    return task.tryClaimFallbackReadyTask(cpu_id);
}

fn schedLoopOnCpu(cpu_id: usize) noreturn {
    const timer = @import("../drivers/timer.zig");
    const tty = @import("../drivers/tty.zig");

    while (true) {
        task.reapDeadThreads();
        if (cpu_id == 0) {
            const now = timer.getTicks();
            task.checkAlarmTimers(now);
            task.wakeSleepingTasks(now);
            @import("../fs/timerfd.zig").tickAll(now);
            if (tty.hasReadableData()) {
                task.wakeTtyWaiters();
            }
        }

        if (claimNextTaskForCpu(cpu_id)) |next_idx| {
            runqueues[cpu_id].idle.store(false, .release);
            const next_t = task.getTaskAt(next_idx).?;
            next_t.last_cpu = @intCast(cpu_id);
            task.activateTask(next_idx);

            if (next_t.saved_trap_frame) |tf| {
                next_t.saved_trap_frame = null;
                if (signal.deliverPendingSignalsToTrap(tf)) |exit_sf| {
                    syscall_arch.resumeSyscallFrame(exit_sf);
                }
                syscall_arch.resumeTrapFrame(tf);
            }
            const next_sf = signal.deliverPendingSignals(next_t.saved_frame);
            syscall_arch.resumeSyscallFrame(next_sf);
        }

        // Idle transition: clear user CR3 before halting so peer teardown never sees stale CR3
        if (comptime builtin.os.tag == .freestanding) {
            const kpml4 = vmm.getKernelPml4Phys();
            if (vmm.readCr3() != kpml4) {
                vmm.loadCr3(kpml4);
            }
        }
        percpu.setCurrentTaskIndex(IDLE_TASK_IDX);
        runqueues[cpu_id].idle.store(true, .seq_cst);

        // Dekker re-check before hlt prevents missed wakeup between check and idle publish
        if (runqueues[cpu_id].enqueued_count.load(.seq_cst) > 0) {
            runqueues[cpu_id].idle.store(false, .release);
            continue;
        }
        if (hal.smp.getOnlineCpuCount() > 1) {
            var peer_loads: [MAX_CPUS]usize = undefined;
            var peer_idle: u64 = 0;
            snapshotLoadsAndIdle(&peer_loads, &peer_idle);
            if (selectStealVictim(cpu_id, &peer_loads, onlineCpuMask()) != null) {
                runqueues[cpu_id].idle.store(false, .release);
                continue;
            }
        }

        hal.irq.waitForInterruptDisabled();
    }
}

export fn schedContinueOnStack(cpu_id: usize) callconv(.c) noreturn {
    const req = leave_requests[cpu_id];
    const prev = task.getTaskAt(req.prev_idx).?;

    switch (req.kind) {
        .preempt_ready, .yield_ready, .migrate_ready => {
            task.storeState(prev, .READY);
            prev.on_cpu.store(-1, .seq_cst);
            const masked = prev.cpu_affinity_mask & onlineCpuMask();
            const pref: usize = if (req.kind == .migrate_ready)
                (if (masked != 0) @ctz(masked) else 0)
            else
                cpu_id;
            enqueueTask(req.prev_idx, pref);
        },
        .blocked => {
            prev.on_cpu.store(-1, .seq_cst);
            if (req.deferred_as) |as_i| {
                if (comptime builtin.os.tag == .freestanding) {
                    const kpml4 = vmm.getKernelPml4Phys();
                    if (vmm.readCr3() != kpml4) vmm.loadCr3(kpml4);
                }
                vma.release(as_i);
            }
            // Close Dekker window: if woken concurrently while still on_cpu (or still .RUNNING), enqueue cleanly now
            const prev_state = task.loadState(prev);
            if (prev_state == .READY or prev_state == .RUNNING) {
                if (prev_state == .RUNNING) task.storeState(prev, .READY);
                enqueueTask(req.prev_idx, prev.last_cpu);
            }
        },
        .exit_zombie => {
            if (comptime builtin.os.tag == .freestanding) {
                const kpml4 = vmm.getKernelPml4Phys();
                if (vmm.readCr3() != kpml4) vmm.loadCr3(kpml4);
            }
            const parent_pid = prev.parent_pid;
            task.finalizeZombieTaskLocked(req.prev_idx, req.exit_status, req.term_sig);
            prev.on_cpu.store(-1, .seq_cst);
            task.wakeParentIfWaiting(parent_pid);
            if (task.getTaskByPid(parent_pid)) |parent| {
                signal.sendSignalToTask(parent, signal.SIGCHLD);
            }
        },
        .exit_dead_thread => {
            if (comptime builtin.os.tag == .freestanding) {
                const kpml4 = vmm.getKernelPml4Phys();
                if (vmm.readCr3() != kpml4) vmm.loadCr3(kpml4);
            }
            if (req.deferred_as) |as_i| {
                vma.release(as_i);
            }
            prev.pid = 0;
            task.storeState(prev, .DEAD_THREAD);
            prev.on_cpu.store(-1, .seq_cst);
        },
    }

    schedLoopOnCpu(cpu_id);
}

export fn apIdleOnStack(cpu_id: usize) callconv(.c) noreturn {
    percpu.setCurrentTaskIndex(IDLE_TASK_IDX);
    schedLoopOnCpu(cpu_id);
}

pub export fn apIdleLoop() callconv(.c) noreturn {
    const cpu_id = percpu.currentCpuId();
    percpu.current().sched_stack_top = getSchedStackTop(cpu_id);
    syscall_arch.switchToSchedStack(getSchedStackTop(cpu_id), &apIdleOnStack, cpu_id);
}

pub fn onReschedIpi(frame: *idt.TrapFrame) void {
    const cpu = percpu.current();
    cpu.resched_ipi_count += 1;
    hal.irq.sendEoi();

    const cur_idx = percpu.currentTaskIndex();
    if (cur_idx == IDLE_TASK_IDX) {
        return;
    }

    const my_bit = @as(u64, 1) << @intCast(cpu.cpu_id);
    if (task.getTaskAt(cur_idx)) |cur| {
        const must_migrate = (cur.cpu_affinity_mask & my_bit) == 0;
        if (!hal.trap.isUserFrame(frame)) {
            if (must_migrate or runqueues[cpu.cpu_id].enqueued_count.load(.monotonic) > 0) {
                cpu.need_resched = 1;
            }
            return;
        }
        if (must_migrate) {
            cur.saved_trap_frame = frame;
            migrateAndSwitch(cur_idx);
        }
    }
}
