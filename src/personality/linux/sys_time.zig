// Linux personality clocks and interval timer syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const tlb = @import("../../mm/tlb.zig");
const hal = @import("../../arch/hal.zig");
const timer = @import("../../drivers/timer.zig");
const clock = @import("../../drivers/clock.zig");
const vfs = @import("../../fs/vfs.zig");
const timerfd = @import("../../fs/timerfd.zig");
const task = @import("../../proc/task.zig");
const signal = @import("../../proc/signal.zig");
const sys_fs = @import("sys_fs.zig");
const SyscallFrame = hal.syscall.SyscallFrame;

const CLOCK_REALTIME: i32 = linux.CLOCK_REALTIME; // 0
const CLOCK_MONOTONIC: i32 = linux.CLOCK_MONOTONIC; // 1
const CLOCK_MONOTONIC_RAW: i32 = 4;
const CLOCK_REALTIME_COARSE: i32 = 5;
const CLOCK_MONOTONIC_COARSE: i32 = 6;
const CLOCK_BOOTTIME: i32 = linux.CLOCK_BOOTTIME; // 7
const CLOCK_TAI: i32 = 11;
const TIMER_ABSTIME: u32 = 1;

fn readClockNs(clock_id: i32) ?u64 {
    return switch (clock_id) {
        CLOCK_REALTIME, CLOCK_REALTIME_COARSE => clock.nowRealtimeNs(),
        CLOCK_MONOTONIC, CLOCK_MONOTONIC_RAW, CLOCK_MONOTONIC_COARSE, CLOCK_BOOTTIME => clock.nowMonotonicNs(),
        CLOCK_TAI => clock.nowTaiNs(),
        else => null,
    };
}

fn writeRemainingTimespec(rem_ptr: usize, rem_ns: u64) bool {
    if (rem_ptr == 0) return true;
    const rem_ts = linux.LinuxTimespec{
        .tv_sec = @intCast(rem_ns / clock.NS_PER_SEC),
        .tv_nsec = @intCast(rem_ns % clock.NS_PER_SEC),
    };
    uaccess.writeStruct(linux.LinuxTimespec, rem_ptr, &rem_ts) catch return false;
    return true;
}

noinline fn handleNanosleep(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    const is_clock = (num == linux.SYS_CLOCK_NANOSLEEP);
    const clock_id: i32 = if (is_clock) @bitCast(@as(u32, @truncate(frame.rdi))) else CLOCK_REALTIME;
    const flags: u32 = if (is_clock) @truncate(frame.rsi) else 0;
    const req_ptr: usize = if (is_clock) frame.rdx else frame.rdi;
    const rem_ptr: usize = if (is_clock) frame.r10 else frame.rsi;

    if ((flags & ~TIMER_ABSTIME) != 0) {
        cur_task.sleep_active = false;
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    switch (clock_id) {
        CLOCK_REALTIME, CLOCK_MONOTONIC, CLOCK_BOOTTIME, CLOCK_TAI => {},
        else => {
            cur_task.sleep_active = false;
            return .{ .ret = errno_mod.toReturn(.EINVAL) };
        },
    }

    const is_abstime = (flags & TIMER_ABSTIME) != 0;

    if (!cur_task.sleep_active) {
        const ts = uaccess.readStruct(linux.LinuxTimespec, req_ptr) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) {
            return .{ .ret = errno_mod.toReturn(.EINVAL) };
        }
        const req_ns: u64 = (@as(u64, @intCast(ts.tv_sec)) *| clock.NS_PER_SEC) +| @as(u64, @intCast(ts.tv_nsec));
        const now_mono = clock.nowMonotonicNs();

        if (is_abstime) {
            const now_clk = readClockNs(clock_id).?;
            if (req_ns <= now_clk) {
                return .{ .ret = 0 };
            }
            cur_task.sleep_deadline_ns = now_mono +| (req_ns - now_clk);
        } else {
            if (req_ns == 0) {
                return .{ .ret = 0 };
            }
            cur_task.sleep_deadline_ns = now_mono +| req_ns;
        }
        cur_task.sleep_active = true;
    }

    while (true) {
        const now_mono = clock.nowMonotonicNs();
        if (now_mono >= cur_task.sleep_deadline_ns) {
            cur_task.sleep_active = false;
            return .{ .ret = 0 };
        }
        if (signal.hasDeliverableSignal(cur_task)) {
            cur_task.sleep_active = false;
            if (!is_abstime and !writeRemainingTimespec(rem_ptr, cur_task.sleep_deadline_ns - now_mono)) {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            }
            return .{ .ret = errno_mod.toReturn(.EINTR) };
        }

        const rem_ns = cur_task.sleep_deadline_ns - now_mono;
        if (rem_ns >= 10 * clock.NS_PER_MS) {
            const sleep_ticks: u64 = if (rem_ns >= 20 * clock.NS_PER_MS)
                (rem_ns / (10 * clock.NS_PER_MS)) - 1
            else
                1;
            cur_task.wake_tick = timer.getTicks() + sleep_ticks;
            cur_task.sleep_wake_tick = cur_task.wake_tick;
            task.storeState(cur_task, .WAITING_SLEEP);
            return .block;
        }

        // Sub-10 ms fine tail: service TLB shootdowns and open brief interrupt window for IRQs/IPIs.
        tlb.servicePendingForCurrentCpu();
        hal.irq.pollInterruptDisabled();
    }
}

noinline fn handleGettimeofday(tv_ptr: usize) isize {
    if (tv_ptr != 0) {
        const rt_ns = clock.nowRealtimeNs();
        const tv = linux.LinuxTimeval{
            .tv_sec = @intCast(rt_ns / clock.NS_PER_SEC),
            .tv_usec = @intCast((rt_ns % clock.NS_PER_SEC) / clock.NS_PER_US),
        };
        uaccess.writeStruct(linux.LinuxTimeval, tv_ptr, &tv) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    return 0;
}

noinline fn handleClockGettime(raw_clockid: usize, tp_ptr: usize) isize {
    const clock_id: i32 = @bitCast(@as(u32, @truncate(raw_clockid)));
    const ns = readClockNs(clock_id) orelse return errno_mod.toReturn(.EINVAL);
    if (tp_ptr == 0) return errno_mod.toReturn(.EFAULT);
    const ts = linux.LinuxTimespec{
        .tv_sec = @intCast(ns / clock.NS_PER_SEC),
        .tv_nsec = @intCast(ns % clock.NS_PER_SEC),
    };
    uaccess.writeStruct(linux.LinuxTimespec, tp_ptr, &ts) catch {
        return errno_mod.toReturn(.EFAULT);
    };
    return 0;
}

noinline fn handleClockGetres(raw_clockid: usize, tp_ptr: usize) isize {
    const clock_id: i32 = @bitCast(@as(u32, @truncate(raw_clockid)));
    if (readClockNs(clock_id) == null) return errno_mod.toReturn(.EINVAL);
    if (tp_ptr != 0) {
        const res_ns: i64 = if (clock_id == CLOCK_REALTIME_COARSE or clock_id == CLOCK_MONOTONIC_COARSE)
            10_000_000
        else
            1;
        const ts = linux.LinuxTimespec{
            .tv_sec = 0,
            .tv_nsec = res_ns,
        };
        uaccess.writeStruct(linux.LinuxTimespec, tp_ptr, &ts) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    return 0;
}

noinline fn handleAlarm(seconds: usize) isize {
    const cur_task = task.currentTask();
    const now = timer.getTicks();
    var remaining: usize = 0;
    if (cur_task.alarm_wake_tick > now) {
        remaining = @intCast((cur_task.alarm_wake_tick - now) / timer.HZ);
        if (remaining == 0 and cur_task.alarm_wake_tick > now) {
            remaining = 1;
        }
    }
    if (seconds == 0) {
        cur_task.alarm_wake_tick = 0;
        cur_task.itimer_interval_ticks = 0;
    } else {
        cur_task.alarm_wake_tick = now + seconds * timer.HZ;
        cur_task.itimer_interval_ticks = 0;
    }
    return @intCast(remaining);
}

noinline fn handleSetitimer(which: usize, new_val_ptr: usize, old_val_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (which != 0) { // ITIMER_REAL only
        return errno_mod.toReturn(.EINVAL);
    }
    if (new_val_ptr == 0) {
        return errno_mod.toReturn(.EFAULT);
    }
    const new_it = uaccess.readStruct(linux.LinuxItimerval, new_val_ptr) catch {
        return errno_mod.toReturn(.EFAULT);
    };

    const now = timer.getTicks();
    if (old_val_ptr != 0) {
        var old_it = linux.LinuxItimerval{};
        if (cur_task.alarm_wake_tick > now) {
            const rem_ticks = cur_task.alarm_wake_tick - now;
            old_it.it_value_sec = @intCast(rem_ticks / timer.HZ);
            old_it.it_value_usec = @intCast((rem_ticks % timer.HZ) * 10_000);
        }
        if (cur_task.itimer_interval_ticks > 0) {
            old_it.it_interval_sec = @intCast(cur_task.itimer_interval_ticks / timer.HZ);
            old_it.it_interval_usec = @intCast((cur_task.itimer_interval_ticks % timer.HZ) * 10_000);
        }
        uaccess.writeStruct(linux.LinuxItimerval, old_val_ptr, &old_it) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }

    if (new_it.it_value_sec < 0 or new_it.it_value_usec < 0 or new_it.it_value_usec >= 1_000_000 or
        new_it.it_interval_sec < 0 or new_it.it_interval_usec < 0 or new_it.it_interval_usec >= 1_000_000)
    {
        return errno_mod.toReturn(.EINVAL);
    }

    if (new_it.it_value_sec == 0 and new_it.it_value_usec == 0) {
        cur_task.alarm_wake_tick = 0;
        cur_task.itimer_interval_ticks = 0;
    } else {
        const val_ticks: u64 = @as(u64, @intCast(new_it.it_value_sec * timer.HZ)) +
            @as(u64, @intCast(@divTrunc(new_it.it_value_usec + 9999, 10000)));
        cur_task.alarm_wake_tick = now + @max(val_ticks, 1);

        const int_ticks: u64 = @as(u64, @intCast(new_it.it_interval_sec * timer.HZ)) +
            @as(u64, @intCast(@divTrunc(new_it.it_interval_usec + 9999, 10000)));
        cur_task.itimer_interval_ticks = int_ticks;
    }
    return 0;
}

noinline fn handleTimerfdCreate(clockid: isize, raw_flags: u32) isize {
    const cur_task = task.currentTask();
    if ((raw_flags & ~(linux.TFD_NONBLOCK | linux.TFD_CLOEXEC)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (clockid < std.math.minInt(i32) or clockid > std.math.maxInt(i32)) {
        return errno_mod.toReturn(.EINVAL);
    }
    const tfd_idx = timerfd.alloc(@intCast(clockid)) catch |err| {
        return errno_mod.toReturn(err);
    };
    if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
        cur_task.fd_table[fd] = .{
            .kind = .TIMERFD,
            .node_idx = tfd_idx,
            .flags = if ((raw_flags & linux.TFD_NONBLOCK) != 0) vfs.O_NONBLOCK else 0,
            .cloexec = (raw_flags & linux.TFD_CLOEXEC) != 0,
            .ops = &sys_fs.TIMERFD_OPS,
        };
        return @intCast(fd);
    }
    timerfd.close(tfd_idx);
    return errno_mod.toReturn(.EMFILE);
}

noinline fn handleTimerfdSettime(fd: usize, raw_flags: u32, new_ptr: usize, old_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED or cur_task.fd_table[fd].kind != .TIMERFD) {
        return errno_mod.toReturn(.EBADF);
    }
    if (new_ptr == 0) {
        return errno_mod.toReturn(.EFAULT);
    }
    const new_spec = uaccess.readStruct(linux.LinuxItimerspec, new_ptr) catch {
        return errno_mod.toReturn(.EFAULT);
    };
    if (old_ptr != 0 and !uaccess.validateUserWrite(old_ptr, @sizeOf(linux.LinuxItimerspec))) {
        return errno_mod.toReturn(.EFAULT);
    }
    var eff_flags = raw_flags;
    var eff_spec = new_spec;
    if ((raw_flags & linux.TFD_TIMER_ABSTIME) != 0 and
        (new_spec.it_value.tv_sec != 0 or new_spec.it_value.tv_nsec != 0))
    {
        if (new_spec.it_value.tv_sec < 0 or new_spec.it_value.tv_nsec < 0 or new_spec.it_value.tv_nsec >= 1_000_000_000) {
            return errno_mod.toReturn(.EINVAL);
        }
        const tfd_clock = timerfd.getClockId(cur_task.fd_table[fd].node_idx) catch |err| {
            return errno_mod.toReturn(err);
        };
        const now_clk_ns = readClockNs(tfd_clock) orelse return errno_mod.toReturn(.EINVAL);
        const req_ns: u64 = (@as(u64, @intCast(new_spec.it_value.tv_sec)) *| clock.NS_PER_SEC) +|
            @as(u64, @intCast(new_spec.it_value.tv_nsec));
        const now_ticks = timer.getTicks();
        const old_spec = if (req_ns <= now_clk_ns) blk: {
            const elapsed_ticks = (now_clk_ns - req_ns) / (10 * clock.NS_PER_MS);
            break :blk timerfd.setTimePastAbstime(cur_task.fd_table[fd].node_idx, now_ticks, elapsed_ticks, raw_flags, new_spec) catch |err| {
                return errno_mod.toReturn(err);
            };
        } else blk: {
            const rel_ns = req_ns - now_clk_ns;
            eff_spec.it_value = .{
                .tv_sec = @intCast(rel_ns / clock.NS_PER_SEC),
                .tv_nsec = @intCast(rel_ns % clock.NS_PER_SEC),
            };
            eff_flags &= ~linux.TFD_TIMER_ABSTIME;
            break :blk timerfd.setTime(cur_task.fd_table[fd].node_idx, now_ticks, eff_flags, eff_spec) catch |err| {
                return errno_mod.toReturn(err);
            };
        };
        if (old_ptr != 0) {
            uaccess.writeStruct(linux.LinuxItimerspec, old_ptr, &old_spec) catch return errno_mod.toReturn(.EFAULT);
        }
        return 0;
    }
    const old_spec = timerfd.setTime(cur_task.fd_table[fd].node_idx, timer.getTicks(), eff_flags, eff_spec) catch |err| {
        return errno_mod.toReturn(err);
    };
    if (old_ptr != 0) {
        uaccess.writeStruct(linux.LinuxItimerspec, old_ptr, &old_spec) catch return errno_mod.toReturn(.EFAULT);
    }
    return 0;
}

noinline fn handleTimerfdGettime(fd: usize, curr_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED or cur_task.fd_table[fd].kind != .TIMERFD) {
        return errno_mod.toReturn(.EBADF);
    }
    if (curr_ptr == 0) {
        return errno_mod.toReturn(.EFAULT);
    }
    const curr_spec = timerfd.getTime(cur_task.fd_table[fd].node_idx, timer.getTicks()) catch |err| {
        return errno_mod.toReturn(err);
    };
    uaccess.writeStruct(linux.LinuxItimerspec, curr_ptr, &curr_spec) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_NANOSLEEP, linux.SYS_CLOCK_NANOSLEEP => handleNanosleep(num, frame),
        linux.SYS_GETTIMEOFDAY => .{ .ret = handleGettimeofday(frame.rdi) },
        linux.SYS_CLOCK_GETTIME => .{ .ret = handleClockGettime(frame.rdi, frame.rsi) },
        linux.SYS_CLOCK_GETRES => .{ .ret = handleClockGetres(frame.rdi, frame.rsi) },
        linux.SYS_ALARM => .{ .ret = handleAlarm(frame.rdi) },
        linux.SYS_SETITIMER => .{ .ret = handleSetitimer(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_TIMERFD_CREATE => .{ .ret = handleTimerfdCreate(@bitCast(frame.rdi), @truncate(frame.rsi)) },
        linux.SYS_TIMERFD_SETTIME => .{ .ret = handleTimerfdSettime(frame.rdi, @truncate(frame.rsi), frame.rdx, frame.r10) },
        linux.SYS_TIMERFD_GETTIME => .{ .ret = handleTimerfdGettime(frame.rdi, frame.rsi) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
