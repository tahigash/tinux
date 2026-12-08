const std = @import("std");
const task = @import("task.zig");
const vmm = @import("../mm/vmm.zig");
const spinlock = @import("../sync/spinlock.zig");

pub const FUTEX_WAIT: usize = 0;
pub const FUTEX_WAKE: usize = 1;
pub const FUTEX_REQUEUE: usize = 3;
pub const FUTEX_CMP_REQUEUE: usize = 4;
pub const FUTEX_WAIT_BITSET: usize = 9;
pub const FUTEX_WAKE_BITSET: usize = 10;
pub const FUTEX_PRIVATE_FLAG: usize = 128;
pub const FUTEX_CLOCK_REALTIME: usize = 256;
pub const FUTEX_CMD_MASK: usize = 0x7F;
pub const FUTEX_BITSET_MATCH_ANY: u32 = 0xFFFF_FFFF;

pub const MAX_FUTEX_WAITERS: usize = 128;

const FutexWaiter = struct {
    in_use: bool = false,
    task_idx: usize = 0,
    paddr: usize = 0,
    bitset: u32 = FUTEX_BITSET_MATCH_ANY,
};

var futex_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var waiters: [MAX_FUTEX_WAITERS]FutexWaiter = @splat(.{});

/// Atomically verifies `*paddr == expected_val` and registers `cur_idx` as a waiter
/// under `futex_lock`, eliminating lost wakeups with concurrent `wakeByPaddr`.
pub fn prepareWaitWithOptions(
    paddr: usize,
    expected_val: i32,
    cur_idx: usize,
    cur_task: *task.Task,
    bitset: u32,
    has_deadline: bool,
    deadline_ns: u64,
) bool {
    const guard = futex_lock.acquire();
    defer guard.release();

    const cur_val = @as(*const volatile i32, @ptrFromInt(vmm.physToKernelVirt(paddr))).*;
    if (cur_val != expected_val) {
        return false;
    }

    cur_task.wait_futex_paddr = paddr;
    cur_task.wait_futex_bitset = bitset;
    cur_task.futex_has_deadline = has_deadline;
    cur_task.futex_deadline_ns = deadline_ns;
    cur_task.futex_timed_out = false;
    task.storeState(cur_task, .WAITING_FUTEX);

    // Update existing waiter entry for cur_idx or take a free slot
    var free_slot: ?usize = null;
    for (&waiters, 0..) |*w, i| {
        if (w.in_use and w.task_idx == cur_idx) {
            w.paddr = paddr;
            w.bitset = bitset;
            return true;
        }
        if (!w.in_use and free_slot == null) {
            free_slot = i;
        }
    }
    if (free_slot) |slot| {
        waiters[slot] = .{
            .in_use = true,
            .task_idx = cur_idx,
            .paddr = paddr,
            .bitset = bitset,
        };
    }
    return true;
}

pub fn prepareWait(paddr: usize, expected_val: i32, cur_idx: usize, cur_task: *task.Task) bool {
    return prepareWaitWithOptions(paddr, expected_val, cur_idx, cur_task, FUTEX_BITSET_MATCH_ANY, false, 0);
}

pub fn cancelWait(task_idx: usize) void {
    const guard = futex_lock.acquire();
    defer guard.release();
    for (&waiters) |*w| {
        if (w.in_use and w.task_idx == task_idx) {
            w.* = .{};
        }
    }
}

pub fn wakeByPaddrBitset(paddr: usize, max_wake: usize, wake_bitset: u32) usize {
    if (max_wake == 0 or wake_bitset == 0) return 0;

    var wake_ids: [MAX_FUTEX_WAITERS]usize = undefined;
    var pop_count: usize = 0;

    {
        const guard = futex_lock.acquire();
        defer guard.release();
        for (&waiters) |*w| {
            if (pop_count >= max_wake) break;
            if (w.in_use and w.paddr == paddr and (w.bitset & wake_bitset) != 0) {
                wake_ids[pop_count] = w.task_idx;
                pop_count += 1;
                w.* = .{};
            }
        }
    }

    var woken: usize = 0;
    for (wake_ids[0..pop_count]) |t_idx| {
        if (task.wakeFutexTaskByIndexBitset(t_idx, paddr, wake_bitset)) {
            woken += 1;
        }
    }

    // Fallback scan covers >MAX_FUTEX_WAITERS saturation gracefully
    if (woken < max_wake) {
        woken += task.wakeFutexWaitersFallbackBitset(paddr, max_wake - woken, wake_bitset);
    }
    return woken;
}

pub fn wakeByPaddr(paddr: usize, max_wake: usize) usize {
    return wakeByPaddrBitset(paddr, max_wake, FUTEX_BITSET_MATCH_ANY);
}

/// Expires any WAITING_FUTEX tasks whose monotonic deadline has elapsed, waking them with -ETIMEDOUT.
pub fn expireTimedOutWaiters(now_ns: u64) void {
    var wake_ids: [MAX_FUTEX_WAITERS]usize = undefined;
    var wake_count: usize = 0;

    {
        const tt_guard = task.acquireTaskTableLock();
        defer tt_guard.release();
        const f_guard = futex_lock.acquire();
        defer f_guard.release();

        for (task.slotsSlice(), 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_FUTEX and t.futex_has_deadline and now_ns >= t.futex_deadline_ns) {
                for (&waiters) |*w| {
                    if (w.in_use and w.task_idx == idx) {
                        w.* = .{};
                    }
                }
                t.wait_futex_paddr = 0;
                t.wait_futex_bitset = FUTEX_BITSET_MATCH_ANY;
                t.futex_has_deadline = false;
                t.futex_deadline_ns = 0;
                t.futex_timed_out = true;
                if (t.futex_wait_frame) |wf| {
                    wf.rax = @bitCast(@as(isize, -110)); // -ETIMEDOUT
                    t.futex_wait_frame = null;
                }
                task.storeState(t, .READY);
                if (wake_count < wake_ids.len) {
                    wake_ids[wake_count] = idx;
                    wake_count += 1;
                }
            }
        }
    }

    if (wake_count > 0) {
        task.finishWakeIndices(wake_ids[0..wake_count]);
    }
}

pub fn requeueByPaddr(
    paddr1: usize,
    paddr2: usize,
    max_wake: usize,
    max_requeue: usize,
    expected_val: ?i32,
) error{Again}!usize {
    var wake_ids: [MAX_FUTEX_WAITERS]usize = undefined;
    var wake_count: usize = 0;
    var requeued: usize = 0;

    {
        const tt_guard = task.acquireTaskTableLock();
        defer tt_guard.release();
        const f_guard = futex_lock.acquire();
        defer f_guard.release();

        if (expected_val) |exp| {
            const cur_val = @as(*const volatile i32, @ptrFromInt(vmm.physToKernelVirt(paddr1))).*;
            if (cur_val != exp) {
                return error.Again;
            }
        }

        for (&waiters) |*w| {
            if (!w.in_use or w.paddr != paddr1) continue;
            const t_idx = w.task_idx;
            if (wake_count < max_wake) {
                w.* = .{};
                if (task.getTaskAt(t_idx)) |t| {
                    if (t.state == .WAITING_FUTEX and t.wait_futex_paddr == paddr1) {
                        task.storeState(t, .READY);
                        t.wait_futex_paddr = 0;
                        t.wait_futex_bitset = FUTEX_BITSET_MATCH_ANY;
                        t.futex_has_deadline = false;
                        t.futex_deadline_ns = 0;
                        t.futex_timed_out = false;
                        if (t.futex_wait_frame) |wf| {
                            wf.rax = 0;
                            t.futex_wait_frame = null;
                        }
                        wake_ids[wake_count] = t_idx;
                        wake_count += 1;
                    }
                }
            } else if (requeued < max_requeue) {
                w.paddr = paddr2;
                if (task.getTaskAt(t_idx)) |t| {
                    if (t.state == .WAITING_FUTEX and t.wait_futex_paddr == paddr1) {
                        t.wait_futex_paddr = paddr2;
                        requeued += 1;
                    }
                }
            } else {
                break;
            }
        }
    }

    if (wake_count > 0) {
        task.finishWakeIndices(wake_ids[0..wake_count]);
    }
    return wake_count + requeued;
}
