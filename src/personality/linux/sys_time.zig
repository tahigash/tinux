// Linux personality clocks and interval timer syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const timer = @import("../../drivers/timer.zig");
const vfs = @import("../../fs/vfs.zig");
const timerfd = @import("../../fs/timerfd.zig");
const task = @import("../../proc/task.zig");
const sched = @import("../../proc/sched.zig");
const sys_fs = @import("sys_fs.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

noinline fn handleNanosleep(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    const req_ptr = if (num == linux.SYS_CLOCK_NANOSLEEP) frame.rdx else frame.rdi;
    const ts = uaccess.readStruct(linux.LinuxTimespec, req_ptr) catch {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    };
    if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const sec_u: u64 = @intCast(ts.tv_sec);
    const nsec_u: u64 = @intCast(ts.tv_nsec);
    const duration_ticks = sec_u * timer.HZ + (nsec_u + 9_999_999) / 10_000_000;
    const wait_ticks = @max(duration_ticks, 1);

    cur_task.wake_tick = timer.getTicks() + wait_ticks;
    cur_task.sleep_wake_tick = cur_task.wake_tick;
    cur_task.state = .WAITING_SLEEP;

    frame.rax = 0; // Return 0 upon wake without re-executing syscall
    cur_task.saved_frame = frame;
    cur_task.saved_trap_frame = null;

    if (sched.isSmpEnabled()) {
        sched.blockAndSwitch(task.currentTaskIndex(), null);
    }
    const next_idx = task.scheduleNextOrWait();
    task.switchToTask(next_idx);
}

noinline fn handleGettimeofday(tv_ptr: usize) isize {
    if (tv_ptr != 0) {
        const current_ticks = timer.getTicks();
        const tv = linux.LinuxTimeval{
            .tv_sec = @intCast(current_ticks / timer.HZ),
            .tv_usec = @intCast((current_ticks % timer.HZ) * 10_000),
        };
        uaccess.writeStruct(linux.LinuxTimeval, tv_ptr, &tv) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    return 0;
}

noinline fn handleClockGettime(tp_ptr: usize) isize {
    const current_ticks = timer.getTicks();
    const ts = linux.LinuxTimespec{
        .tv_sec = @intCast(current_ticks / timer.HZ),
        .tv_nsec = @intCast((current_ticks % timer.HZ) * 10_000_000),
    };
    uaccess.writeStruct(linux.LinuxTimespec, tp_ptr, &ts) catch {
        return errno_mod.toReturn(.EFAULT);
    };
    return 0;
}

noinline fn handleClockGetres(tp_ptr: usize) isize {
    if (tp_ptr != 0) {
        const ts = linux.LinuxTimespec{
            .tv_sec = 0,
            .tv_nsec = 10_000_000,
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
    const old_spec = timerfd.setTime(cur_task.fd_table[fd].node_idx, timer.getTicks(), raw_flags, new_spec) catch |err| {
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
        linux.SYS_CLOCK_GETTIME => .{ .ret = handleClockGettime(frame.rsi) },
        linux.SYS_CLOCK_GETRES => .{ .ret = handleClockGetres(frame.rsi) },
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
