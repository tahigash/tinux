// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Linux-compatible timerfd_{create,settime,gettime} state machine & BSP tick dispatch.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux_uapi = @import("../uapi/linux.zig");
const ops = @import("ops.zig");
const epoll = @import("epoll.zig");
const spinlock = @import("../sync/spinlock.zig");
const task = @import("../proc/task.zig");

pub const MAX_TIMERFDS: usize = 64;
pub const HZ: u32 = 100;

pub fn timespecToTicks(ts: linux_uapi.LinuxTimespec) Errno!u64 {
    if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) {
        return Errno.EINVAL;
    }
    if (ts.tv_sec == 0 and ts.tv_nsec == 0) return 0;
    const sec_u: u64 = @intCast(ts.tv_sec);
    const nsec_u: u64 = @intCast(ts.tv_nsec);
    const sec_ticks = std.math.mul(u64, sec_u, HZ) catch return Errno.EINVAL;
    const nsec_ticks: u64 = (nsec_u + 9_999_999) / 10_000_000;
    const total = std.math.add(u64, sec_ticks, nsec_ticks) catch return Errno.EINVAL;
    return @max(total, 1);
}

pub fn ticksToTimespec(ticks: u64) linux_uapi.LinuxTimespec {
    return .{
        .tv_sec = @intCast(ticks / HZ),
        .tv_nsec = @intCast((ticks % HZ) * 10_000_000),
    };
}

pub const TimerFdState = struct {
    clock_id: i32 = linux_uapi.CLOCK_MONOTONIC,
    armed: bool = false,
    next_tick: u64 = 0,
    interval_ticks: u64 = 0,
    expirations: u64 = 0,

    pub fn getTime(self: *const TimerFdState, now_ticks: u64) linux_uapi.LinuxItimerspec {
        const rem_ticks: u64 = if (self.armed and self.next_tick > now_ticks)
            self.next_tick - now_ticks
        else
            0;
        return .{
            .it_interval = ticksToTimespec(self.interval_ticks),
            .it_value = ticksToTimespec(rem_ticks),
        };
    }

    pub fn setTime(
        self: *TimerFdState,
        now_ticks: u64,
        abstime: bool,
        interval: linux_uapi.LinuxTimespec,
        value: linux_uapi.LinuxTimespec,
    ) Errno!linux_uapi.LinuxItimerspec {
        const iv_ticks = try timespecToTicks(interval);
        const val_ticks_raw = try timespecToTicks(value);
        const old = self.getTime(now_ticks);

        self.expirations = 0;
        self.interval_ticks = iv_ticks;

        if (value.tv_sec == 0 and value.tv_nsec == 0) {
            self.armed = false;
            self.next_tick = 0;
            return old;
        }

        const target_tick: u64 = if (abstime) val_ticks_raw else (now_ticks +| val_ticks_raw);
        if (abstime and target_tick <= now_ticks) {
            return self.setPastAbstime(now_ticks, now_ticks - target_tick, iv_ticks, old);
        } else {
            self.armed = true;
            self.next_tick = target_tick;
        }
        return old;
    }

    pub fn setPastAbstime(
        self: *TimerFdState,
        now_ticks: u64,
        elapsed_ticks: u64,
        iv_ticks: u64,
        old: linux_uapi.LinuxItimerspec,
    ) linux_uapi.LinuxItimerspec {
        self.expirations = 1;
        if (iv_ticks > 0) {
            const extra = elapsed_ticks / iv_ticks;
            self.expirations +|= extra;
            const rem = elapsed_ticks % iv_ticks;
            self.next_tick = now_ticks +| (iv_ticks - rem);
            self.armed = true;
        } else {
            self.armed = false;
            self.next_tick = 0;
        }
        return old;
    }

    pub fn onTick(self: *TimerFdState, now_ticks: u64) bool {
        if (!self.armed or now_ticks < self.next_tick) return false;
        if (self.interval_ticks == 0) {
            self.expirations +|= 1;
            self.armed = false;
            self.next_tick = 0;
        } else {
            const periods = ((now_ticks - self.next_tick) / self.interval_ticks) + 1;
            self.expirations +|= periods;
            self.next_tick +|= periods *| self.interval_ticks;
        }
        return true;
    }

    pub fn tryRead(self: *TimerFdState, now_ticks: u64) ?u64 {
        _ = self.onTick(now_ticks);
        if (self.expirations == 0) return null;
        const val = self.expirations;
        self.expirations = 0;
        return val;
    }

    pub fn pollMask(self: *const TimerFdState, now_ticks: u64) u32 {
        if (self.expirations > 0 or (self.armed and now_ticks >= self.next_tick)) {
            return linux_uapi.EPOLLIN;
        }
        return 0;
    }
};

const TimerFdSlot = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    state: TimerFdState = .{},
};

var timerfd_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var timerfds: [MAX_TIMERFDS]TimerFdSlot = @splat(.{});

pub fn init() void {
    const guard = timerfd_lock.acquire();
    defer guard.release();
    for (&timerfds) |*slot| {
        slot.* = .{};
    }
}

pub fn alloc(clock_id: i32) Errno!usize {
    switch (clock_id) {
        linux_uapi.CLOCK_REALTIME,
        linux_uapi.CLOCK_MONOTONIC,
        linux_uapi.CLOCK_BOOTTIME,
        => {},
        else => return Errno.EINVAL,
    }
    const guard = timerfd_lock.acquire();
    defer guard.release();
    for (&timerfds, 0..) |*slot, idx| {
        if (!slot.in_use) {
            slot.* = .{
                .in_use = true,
                .ref_count = 1,
                .state = .{ .clock_id = clock_id },
            };
            return idx;
        }
    }
    return Errno.ENFILE;
}

pub fn retain(idx: usize) void {
    const guard = timerfd_lock.acquire();
    defer guard.release();
    if (idx < MAX_TIMERFDS and timerfds[idx].in_use) {
        timerfds[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) void {
    var closed = false;
    {
        const guard = timerfd_lock.acquire();
        defer guard.release();
        if (idx < MAX_TIMERFDS and timerfds[idx].in_use) {
            if (timerfds[idx].ref_count > 0) timerfds[idx].ref_count -= 1;
            if (timerfds[idx].ref_count == 0) {
                timerfds[idx] = .{};
                closed = true;
            }
        }
    }
    if (closed) {
        task.wakeTimerfdWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
}

pub fn setTime(
    idx: usize,
    now_ticks: u64,
    flags: u32,
    new_spec: linux_uapi.LinuxItimerspec,
) Errno!linux_uapi.LinuxItimerspec {
    const allowed_flags = linux_uapi.TFD_TIMER_ABSTIME | linux_uapi.TFD_TIMER_CANCEL_ON_SET;
    if ((flags & ~allowed_flags) != 0) {
        return Errno.EINVAL;
    }
    const abstime = (flags & linux_uapi.TFD_TIMER_ABSTIME) != 0;

    var immediate_exp = false;
    const old: linux_uapi.LinuxItimerspec = blk: {
        const guard = timerfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
            return Errno.EBADF;
        }
        const res = try timerfds[idx].state.setTime(now_ticks, abstime, new_spec.it_interval, new_spec.it_value);
        immediate_exp = timerfds[idx].state.expirations > 0;
        break :blk res;
    };

    if (immediate_exp) {
        task.wakeTimerfdWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
    return old;
}

pub fn getClockId(idx: usize) Errno!i32 {
    const guard = timerfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
        return Errno.EBADF;
    }
    return timerfds[idx].state.clock_id;
}

pub fn setTimePastAbstime(
    idx: usize,
    now_ticks: u64,
    elapsed_ticks: u64,
    flags: u32,
    new_spec: linux_uapi.LinuxItimerspec,
) Errno!linux_uapi.LinuxItimerspec {
    const allowed_flags = linux_uapi.TFD_TIMER_ABSTIME | linux_uapi.TFD_TIMER_CANCEL_ON_SET;
    if ((flags & ~allowed_flags) != 0) {
        return Errno.EINVAL;
    }
    const iv_ticks = try timespecToTicks(new_spec.it_interval);
    const old: linux_uapi.LinuxItimerspec = blk: {
        const guard = timerfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
            return Errno.EBADF;
        }
        const cur_old = timerfds[idx].state.getTime(now_ticks);
        timerfds[idx].state.expirations = 0;
        timerfds[idx].state.interval_ticks = iv_ticks;
        break :blk timerfds[idx].state.setPastAbstime(now_ticks, elapsed_ticks, iv_ticks, cur_old);
    };
    task.wakeTimerfdWaiters(idx);
    task.wakePollAndEpollWaiters();
    return old;
}

pub fn getTime(idx: usize, now_ticks: u64) Errno!linux_uapi.LinuxItimerspec {
    const guard = timerfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
        return Errno.EBADF;
    }
    return timerfds[idx].state.getTime(now_ticks);
}

pub fn read(idx: usize, now_ticks: u64, dst: []u8) ops.IoStatus {
    if (dst.len < @sizeOf(u64)) {
        return .{ .err = Errno.EINVAL };
    }
    var val_opt: ?u64 = null;
    {
        const guard = timerfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
            return .{ .err = Errno.EBADF };
        }
        val_opt = timerfds[idx].state.tryRead(now_ticks);
    }
    if (val_opt) |exp_count| {
        std.mem.writeInt(u64, dst[0..8], exp_count, .little);
        epoll.clearEdgeForObject(.TIMERFD, idx, linux_uapi.EPOLLIN);
        return .{ .bytes = 8 };
    }
    return .{ .would_block = .timerfd };
}

pub fn pollMask(idx: usize, now_ticks: u64) u32 {
    const guard = timerfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_TIMERFDS or !timerfds[idx].in_use) {
        return linux_uapi.EPOLLERR;
    }
    return timerfds[idx].state.pollMask(now_ticks);
}

pub fn tickAll(now_ticks: u64) void {
    var fired_ids: [MAX_TIMERFDS]usize = undefined;
    var fired_count: usize = 0;

    {
        const guard = timerfd_lock.acquire();
        defer guard.release();
        for (&timerfds, 0..) |*slot, idx| {
            if (!slot.in_use) continue;
            if (slot.state.onTick(now_ticks)) {
                fired_ids[fired_count] = idx;
                fired_count += 1;
            }
        }
    }

    if (fired_count > 0) {
        for (fired_ids[0..fired_count]) |idx| {
            task.wakeTimerfdWaiters(idx);
        }
        task.wakePollAndEpollWaiters();
    }
}
