const std = @import("std");
const builtin = @import("builtin");
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;

pub const LockRank = enum(u8) {
    unordered = 0,
    task_table = 10,
    security = 15,
    mm = 20,
    uring = 25,
    vfs = 30,
    inode = 40,
    ipc_or_sock = 50,
    device = 55,
    runqueue = 60,
    mmio = 62,
    kstack = 63,
    kheap = 65,
    pmm = 70,
    console = 80,
};

pub const LockOrderError = error{
    LockOrderViolation,
    LockStackOverflow,
    LockStackUnderflow,
};

pub const LockOrderTracker = struct {
    top: u8 = 0,
    stack: [percpu.MAX_LOCK_DEPTH]u8 = @splat(0),

    pub fn pushSlice(top_ptr: *u8, stack_slice: []u8, rank: LockRank) LockOrderError!void {
        if (rank == .unordered) return;
        const r: u8 = @intFromEnum(rank);
        const cur_top = top_ptr.*;
        if (cur_top >= stack_slice.len) {
            return error.LockStackOverflow;
        }
        if (cur_top > 0 and r <= stack_slice[cur_top - 1]) {
            return error.LockOrderViolation;
        }
        stack_slice[cur_top] = r;
        top_ptr.* = cur_top + 1;
    }

    pub fn popSlice(top_ptr: *u8, stack_slice: []u8, rank: LockRank) LockOrderError!void {
        if (rank == .unordered) return;
        const r: u8 = @intFromEnum(rank);
        const cur_top = top_ptr.*;
        if (cur_top == 0) {
            return error.LockStackUnderflow;
        }
        if (stack_slice[cur_top - 1] != r) {
            return error.LockOrderViolation;
        }
        stack_slice[cur_top - 1] = 0;
        top_ptr.* = cur_top - 1;
    }

    pub fn pushRank(self: *LockOrderTracker, rank: LockRank) LockOrderError!void {
        return pushSlice(&self.top, &self.stack, rank);
    }

    pub fn popRank(self: *LockOrderTracker, rank: LockRank) LockOrderError!void {
        return popSlice(&self.top, &self.stack, rank);
    }
};

fn pushCurrentCpuRank(rank: LockRank, is_irq_lock: bool) void {
    if (rank == .unordered) return;
    if (comptime builtin.os.tag == .freestanding) {
        if (percpu.isInitialized()) {
            const cpu = percpu.current();
            if (cpu.irq_depth > 0) {
                if (!is_irq_lock) {
                    const serial = @import("../drivers/serial.zig");
                    serial.printRaw("\n[TINUX_LOCK] Non-IRQ TicketSpinLock acquired in IRQ rank={d}\n", .{@intFromEnum(rank)});
                    @panic("Spinlock: non-IRQ TicketSpinLock acquired in hardware IRQ");
                }
                LockOrderTracker.pushSlice(&cpu.irq_lock_rank_top, &cpu.irq_lock_rank_stack, rank) catch |err| {
                    const serial = @import("../drivers/serial.zig");
                    serial.printRaw(
                        "\n[TINUX_LOCK] IRQ Push rank failure ({s}) rank={d} top={d}\n",
                        .{ @errorName(err), @intFromEnum(rank), cpu.irq_lock_rank_top },
                    );
                    @panic("Spinlock: IRQ lock rank order violation on acquire");
                };
                return;
            }
            LockOrderTracker.pushSlice(&cpu.lock_rank_top, &cpu.lock_rank_stack, rank) catch |err| {
                const serial = @import("../drivers/serial.zig");
                serial.printRaw(
                    "\n[TINUX_LOCK] Push rank failure ({s}) rank={d} top={d}\n",
                    .{ @errorName(err), @intFromEnum(rank), cpu.lock_rank_top },
                );
                @panic("Spinlock: lock rank order violation on acquire");
            };
        }
    }
}

fn popCurrentCpuRank(rank: LockRank, is_irq_lock: bool) void {
    if (rank == .unordered) return;
    if (comptime builtin.os.tag == .freestanding) {
        if (percpu.isInitialized()) {
            const cpu = percpu.current();
            if (cpu.irq_depth > 0) {
                if (!is_irq_lock) {
                    @panic("Spinlock: non-IRQ TicketSpinLock released in hardware IRQ");
                }
                LockOrderTracker.popSlice(&cpu.irq_lock_rank_top, &cpu.irq_lock_rank_stack, rank) catch |err| {
                    const serial = @import("../drivers/serial.zig");
                    serial.printRaw(
                        "\n[TINUX_LOCK] IRQ Pop rank failure ({s}) rank={d} top={d}\n",
                        .{ @errorName(err), @intFromEnum(rank), cpu.irq_lock_rank_top },
                    );
                    @panic("Spinlock: IRQ lock rank order violation on release");
                };
                return;
            }
            LockOrderTracker.popSlice(&cpu.lock_rank_top, &cpu.lock_rank_stack, rank) catch |err| {
                const serial = @import("../drivers/serial.zig");
                serial.printRaw(
                    "\n[TINUX_LOCK] Pop rank failure ({s}) rank={d} top={d}\n",
                    .{ @errorName(err), @intFromEnum(rank), cpu.lock_rank_top },
                );
                @panic("Spinlock: lock rank order violation on release");
            };
        }
    }
}

pub const TicketSpinLock = struct {
    next_ticket: std.atomic.Value(u32) = .init(0),
    now_serving: std.atomic.Value(u32) = .init(0),
    rank: LockRank = .unordered,

    pub fn init(rank: LockRank) TicketSpinLock {
        return .{ .rank = rank };
    }

    fn acquireInternal(self: *TicketSpinLock, is_irq_lock: bool) void {
        pushCurrentCpuRank(self.rank, is_irq_lock);
        const my_ticket = self.next_ticket.fetchAdd(1, .monotonic);
        while (self.now_serving.load(.acquire) != my_ticket) {
            std.atomic.spinLoopHint();
        }
    }

    fn tryAcquireInternal(self: *TicketSpinLock, is_irq_lock: bool) bool {
        const cur = self.now_serving.load(.acquire);
        if (self.next_ticket.cmpxchgStrong(cur, cur +% 1, .acquire, .monotonic) == null) {
            pushCurrentCpuRank(self.rank, is_irq_lock);
            return true;
        }
        return false;
    }

    fn releaseInternal(self: *TicketSpinLock, is_irq_lock: bool) void {
        _ = self.now_serving.fetchAdd(1, .release);
        popCurrentCpuRank(self.rank, is_irq_lock);
    }

    pub fn acquire(self: *TicketSpinLock) void {
        self.acquireInternal(false);
    }

    pub fn tryAcquire(self: *TicketSpinLock) bool {
        return self.tryAcquireInternal(false);
    }

    pub fn release(self: *TicketSpinLock) void {
        self.releaseInternal(false);
    }
};

pub const IrqGuard = struct {
    lock: *IrqSpinLock,
    saved_rflags: u64,

    pub fn release(self: IrqGuard) void {
        self.lock.inner.releaseInternal(true);
        hal.irq.restore(self.saved_rflags);
    }
};

pub const IrqSpinLock = struct {
    inner: TicketSpinLock = .{},

    pub fn init(rank: LockRank) IrqSpinLock {
        return .{ .inner = TicketSpinLock.init(rank) };
    }

    pub fn acquire(self: *IrqSpinLock) IrqGuard {
        const flags = hal.irq.saveAndDisable();
        self.inner.acquireInternal(true);
        return .{
            .lock = self,
            .saved_rflags = flags,
        };
    }

    pub fn tryAcquire(self: *IrqSpinLock) ?IrqGuard {
        const flags = hal.irq.saveAndDisable();
        if (self.inner.tryAcquireInternal(true)) {
            return .{
                .lock = self,
                .saved_rflags = flags,
            };
        }
        hal.irq.restore(flags);
        return null;
    }
};
