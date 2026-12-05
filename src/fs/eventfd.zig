// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Linux-compatible eventfd/eventfd2 descriptor state machine & SMP lock pool.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux_uapi = @import("../uapi/linux.zig");
const ops = @import("ops.zig");
const epoll = @import("epoll.zig");
const spinlock = @import("../sync/spinlock.zig");
const task = @import("../proc/task.zig");

pub const MAX_EVENTFDS: usize = 64;
pub const MAX_COUNTER: u64 = 0xFFFF_FFFF_FFFF_FFFE;

pub const EventFdState = struct {
    counter: u64 = 0,
    semaphore: bool = false,

    pub fn tryRead(self: *EventFdState) ?u64 {
        if (self.counter == 0) return null;
        if (self.semaphore) {
            self.counter -= 1;
            return 1;
        }
        const val = self.counter;
        self.counter = 0;
        return val;
    }

    pub fn tryWrite(self: *EventFdState, addend: u64) Errno!bool {
        if (addend == std.math.maxInt(u64)) return Errno.EINVAL;
        if (addend == 0) return true;
        if (addend > MAX_COUNTER - self.counter) return false;
        self.counter += addend;
        return true;
    }

    pub fn pollMask(self: *const EventFdState) u32 {
        var m: u32 = 0;
        if (self.counter > 0) m |= linux_uapi.EPOLLIN;
        if (self.counter < MAX_COUNTER) m |= linux_uapi.EPOLLOUT;
        return m;
    }
};

const EventFdSlot = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    state: EventFdState = .{},
};

var eventfd_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var eventfds: [MAX_EVENTFDS]EventFdSlot = @splat(.{});

pub fn init() void {
    const guard = eventfd_lock.acquire();
    defer guard.release();
    for (&eventfds) |*slot| {
        slot.* = .{};
    }
}

pub fn alloc(initval: u32, semaphore: bool) ?usize {
    const guard = eventfd_lock.acquire();
    defer guard.release();
    for (&eventfds, 0..) |*slot, idx| {
        if (!slot.in_use) {
            slot.* = .{
                .in_use = true,
                .ref_count = 1,
                .state = .{
                    .counter = initval,
                    .semaphore = semaphore,
                },
            };
            return idx;
        }
    }
    return null;
}

pub fn retain(idx: usize) void {
    const guard = eventfd_lock.acquire();
    defer guard.release();
    if (idx < MAX_EVENTFDS and eventfds[idx].in_use) {
        eventfds[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) void {
    var closed = false;
    {
        const guard = eventfd_lock.acquire();
        defer guard.release();
        if (idx < MAX_EVENTFDS and eventfds[idx].in_use) {
            if (eventfds[idx].ref_count > 0) eventfds[idx].ref_count -= 1;
            if (eventfds[idx].ref_count == 0) {
                eventfds[idx] = .{};
                closed = true;
            }
        }
    }
    if (closed) {
        task.wakeEventfdWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
}

pub fn read(idx: usize, dst: []u8) ops.IoStatus {
    if (dst.len < @sizeOf(u64)) {
        return .{ .err = Errno.EINVAL };
    }
    var read_val: ?u64 = null;
    var drained_empty = false;
    {
        const guard = eventfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_EVENTFDS or !eventfds[idx].in_use) {
            return .{ .err = Errno.EBADF };
        }
        read_val = eventfds[idx].state.tryRead();
        if (read_val != null) {
            drained_empty = (eventfds[idx].state.counter == 0);
        }
    }
    if (drained_empty) {
        epoll.clearEdgeForObject(.EVENTFD, idx, linux_uapi.EPOLLIN);
    }
    if (read_val) |val| {
        std.mem.writeInt(u64, dst[0..8], val, .little);
        task.wakeEventfdWaiters(idx);
        task.wakePollAndEpollWaiters();
        return .{ .bytes = 8 };
    }
    return .{ .would_block = .eventfd_read };
}

pub fn write(idx: usize, src: []const u8) ops.IoStatus {
    if (src.len < @sizeOf(u64)) {
        return .{ .err = Errno.EINVAL };
    }
    const addend = std.mem.readInt(u64, src[0..8], .little);
    var wrote = false;
    var became_full = false;
    var err_opt: ?Errno = null;
    {
        const guard = eventfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_EVENTFDS or !eventfds[idx].in_use) {
            return .{ .err = Errno.EBADF };
        }
        wrote = eventfds[idx].state.tryWrite(addend) catch |e| blk: {
            err_opt = e;
            break :blk false;
        };
        if (wrote) {
            became_full = (eventfds[idx].state.counter == MAX_COUNTER);
        }
    }
    if (err_opt) |e| {
        return .{ .err = e };
    }
    if (!wrote) {
        return .{ .would_block = .eventfd_write };
    }
    if (became_full) {
        epoll.clearEdgeForObject(.EVENTFD, idx, linux_uapi.EPOLLOUT);
    }
    if (addend > 0) {
        task.wakeEventfdWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
    return .{ .bytes = 8 };
}

pub fn pollMask(idx: usize) u32 {
    const guard = eventfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_EVENTFDS or !eventfds[idx].in_use) {
        return linux_uapi.EPOLLERR;
    }
    return eventfds[idx].state.pollMask();
}
