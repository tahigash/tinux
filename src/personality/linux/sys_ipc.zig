// Linux personality signals, pipes, futex, poll, and epoll syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const vmm = @import("../../mm/vmm.zig");
const tty = @import("../../drivers/tty.zig");
const timer = @import("../../drivers/timer.zig");
const clock = @import("../../drivers/clock.zig");
const vfs = @import("../../fs/vfs.zig");
const pipe_mod = @import("../../fs/pipe.zig");
const epoll = @import("../../fs/epoll.zig");
const eventfd = @import("../../fs/eventfd.zig");
const timerfd = @import("../../fs/timerfd.zig");
const signalfd = @import("../../fs/signalfd.zig");
const task = @import("../../proc/task.zig");
const sched = @import("../../proc/sched.zig");
const signal = @import("../../proc/signal.zig");
const futex = @import("../../proc/futex.zig");
const sys_fs = @import("sys_fs.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

fn scanPollFds(
    cur_task: *task.Task,
    fds_ptr: usize,
    nfds: usize,
    now: u64,
) !isize {
    if (nfds == 0) return 0;
    const pending = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    var ready_count: isize = 0;
    var i: usize = 0;
    while (i < nfds) : (i += 1) {
        const elem_addr = fds_ptr + i * @sizeOf(linux.LinuxPollFd);
        var pfd = uaccess.readStruct(linux.LinuxPollFd, elem_addr) catch return error.Fault;
        pfd.revents = 0;
        if (pfd.fd < 0) {
            uaccess.writeStruct(linux.LinuxPollFd, elem_addr, &pfd) catch return error.Fault;
            continue;
        }
        const ufd: usize = @intCast(pfd.fd);
        if (ufd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[ufd].kind == .UNUSED) {
            pfd.revents = linux.POLLNVAL;
            uaccess.writeStruct(linux.LinuxPollFd, elem_addr, &pfd) catch return error.Fault;
            ready_count += 1;
            continue;
        }

        const entry = &cur_task.fd_table[ufd];
        const raw = epoll.queryFdMask(entry, &cur_task.fd_table, pending, now, 0);
        const req_u32: u32 = @as(u16, @bitCast(pfd.events));
        const always_mask: u32 = @as(u16, @bitCast(linux.POLLERR | linux.POLLHUP));
        const out_u32 = raw & (req_u32 | always_mask);
        pfd.revents = @bitCast(@as(u16, @truncate(out_u32)));
        uaccess.writeStruct(linux.LinuxPollFd, elem_addr, &pfd) catch return error.Fault;
        if (pfd.revents != 0) {
            ready_count += 1;
        }
    }
    return ready_count;
}

fn finishPollOutcome(cur_task: *task.Task, ret: isize) linux.SyscallOutcome {
    cur_task.poll_deadline_active = false;
    cur_task.poll_has_deadline = false;
    return .{ .ret = ret };
}

noinline fn handlePoll(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const fds_ptr = frame.rdi;
    const nfds = frame.rsi;
    if (nfds > 0) {
        const bytes = std.math.mul(usize, nfds, @sizeOf(linux.LinuxPollFd)) catch {
            return .{ .ret = errno_mod.toReturn(.EINVAL) };
        };
        if (!uaccess.validateUserWrite(fds_ptr, bytes)) {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
    }

    const cur_task = task.currentTask();
    const now = timer.getTicks();

    if (!cur_task.poll_deadline_active) {
        var has_deadline = false;
        var deadline_tick: u64 = 0;

        if (num == linux.SYS_PPOLL) {
            const tmo_ptr = frame.rdx;
            const sigmask_ptr = frame.r10;
            const sigsetsize = frame.r8;

            if (sigmask_ptr != 0 and sigsetsize != @sizeOf(u64)) {
                return .{ .ret = errno_mod.toReturn(.EINVAL) };
            }
            if (tmo_ptr != 0) {
                const ts = uaccess.readStruct(linux.LinuxTimespec, tmo_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                const wait_ticks = timerfd.timespecToTicks(ts) catch |e| {
                    return .{ .ret = errno_mod.toReturn(e) };
                };
                has_deadline = true;
                deadline_tick = if (wait_ticks == 0) now else (now +| wait_ticks);
            }
            if (sigmask_ptr != 0) {
                const new_mask = uaccess.readStruct(u64, sigmask_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                cur_task.poll_saved_sigmask = cur_task.sig_mask;
                cur_task.poll_has_saved_sigmask = true;
                cur_task.sig_mask = new_mask & ~signal.UNMASKABLE_SIGNALS;
            }
        } else {
            const timeout_ms: i32 = @bitCast(@as(u32, @truncate(frame.rdx)));
            if (timeout_ms == 0) {
                has_deadline = true;
                deadline_tick = now;
            } else if (timeout_ms > 0) {
                const ms_u: u64 = @intCast(timeout_ms);
                const wait_ticks = @max((ms_u + 9) / 10, 1);
                has_deadline = true;
                deadline_tick = now +| wait_ticks;
            }
        }

        cur_task.poll_has_deadline = has_deadline;
        cur_task.poll_deadline_tick = deadline_tick;
        cur_task.poll_deadline_active = true;
    }

    const ready_count = scanPollFds(cur_task, fds_ptr, nfds, now) catch {
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
    };
    if (ready_count > 0 or (cur_task.poll_has_deadline and now >= cur_task.poll_deadline_tick)) {
        return finishPollOutcome(cur_task, ready_count);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }

    task.storeState(cur_task, .WAITING_POLL);
    const now2 = timer.getTicks();
    const ready2 = scanPollFds(cur_task, fds_ptr, nfds, now2) catch {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
    };
    if (ready2 > 0 or (cur_task.poll_has_deadline and now2 >= cur_task.poll_deadline_tick)) {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, ready2);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }
    return .block;
}

noinline fn handleRtSigaction(sig: usize, act_ptr: usize, oact_ptr: usize, sigsetsize: usize) isize {
    const cur_task = task.currentTask();
    if (sig == 0 or sig > 64 or sig == signal.SIGKILL or sig == signal.SIGSTOP) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (sigsetsize != 8) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (oact_ptr != 0) {
        uaccess.writeStruct(linux.KernelSigAction, oact_ptr, &cur_task.sigactions[sig]) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    if (act_ptr != 0) {
        const act = uaccess.readStruct(linux.KernelSigAction, act_ptr) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        cur_task.sigactions[sig] = act;
        cur_task.sigactions[sig].sa_mask &= ~signal.UNMASKABLE_SIGNALS;
    }
    return 0;
}

noinline fn handleRtSigprocmask(how: usize, set_ptr: usize, oset_ptr: usize, sigsetsize: usize) isize {
    const cur_task = task.currentTask();
    if (sigsetsize != 8) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (oset_ptr != 0) {
        uaccess.writeStruct(u64, oset_ptr, &cur_task.sig_mask) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    if (set_ptr != 0) {
        const set_val = uaccess.readStruct(u64, set_ptr) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        switch (how) {
            signal.SIG_BLOCK => cur_task.sig_mask |= set_val,
            signal.SIG_UNBLOCK => cur_task.sig_mask &= ~set_val,
            signal.SIG_SETMASK => cur_task.sig_mask = set_val,
            else => return errno_mod.toReturn(.EINVAL),
        }
        cur_task.sig_mask &= ~signal.UNMASKABLE_SIGNALS;
    }
    return 0;
}

noinline fn handlePipe(num: u64, pipefd_ptr: usize, raw_flags: u32) isize {
    const cur_task = task.currentTask();
    const flags: u32 = if (num == linux.SYS_PIPE) 0 else raw_flags;
    if (num == linux.SYS_PIPE2) {
        if ((flags & ~@as(u32, 0x80000 | 0x800)) != 0) {
            return errno_mod.toReturn(.EINVAL);
        }
    }
    if (!uaccess.validateUserWrite(pipefd_ptr, 8)) {
        return errno_mod.toReturn(.EFAULT);
    }
    const p_idx = pipe_mod.alloc() orelse return errno_mod.toReturn(.ENFILE);

    const r_fd = vfs.allocFd(cur_task.fd_table, 0) orelse {
        pipe_mod.closeReader(p_idx);
        pipe_mod.closeWriter(p_idx);
        return errno_mod.toReturn(.EMFILE);
    };
    const w_fd = vfs.allocFd(cur_task.fd_table, r_fd + 1) orelse {
        cur_task.fd_table[r_fd] = .{};
        pipe_mod.closeReader(p_idx);
        pipe_mod.closeWriter(p_idx);
        return errno_mod.toReturn(.EMFILE);
    };

    const cloexec = (flags & 0x80000) != 0;
    cur_task.fd_table[r_fd] = .{
        .kind = .PIPE_READ,
        .node_idx = p_idx,
        .flags = (flags & 0x800),
        .cloexec = cloexec,
        .ops = &sys_fs.PIPE_READ_OPS,
    };
    cur_task.fd_table[w_fd] = .{
        .kind = .PIPE_WRITE,
        .node_idx = p_idx,
        .flags = (flags & 0x800),
        .cloexec = cloexec,
        .ops = &sys_fs.PIPE_WRITE_OPS,
    };

    const out_fds = [2]i32{ @intCast(r_fd), @intCast(w_fd) };
    uaccess.writeStruct([2]i32, pipefd_ptr, &out_fds) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handlePause(frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    cur_task.state = .WAITING_SIGNAL;
    frame.rax = @bitCast(@as(isize, -4)); // -EINTR
    cur_task.saved_frame = frame;
    cur_task.saved_trap_frame = null;
    if (sched.isSmpEnabled()) {
        sched.blockAndSwitch(task.currentTaskIndex(), null);
    }
    const next_idx = task.scheduleNextOrWait();
    task.switchToTask(next_idx);
}

noinline fn handleKill(target_pid: isize, sig: usize) isize {
    const cur_task = task.currentTask();
    if (sig > 64) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (target_pid > 0) {
        const utarget: usize = @intCast(target_pid);
        if (task.getTaskByVisiblePid(cur_task.pid_ns_idx, utarget)) |t| {
            if (sig != 0) signal.sendSignalToTask(t, sig);
            return 0;
        }
        return errno_mod.toReturn(.ESRCH);
    } else if (target_pid == 0) {
        var found = false;
        for (task.slotsSlice()) |slot_opt| {
            const t = slot_opt orelse continue;
            if (t.state.isAlive() and t.pid_ns_idx == cur_task.pid_ns_idx and t.pgid == cur_task.pgid) {
                found = true;
                if (sig != 0) signal.sendSignalToTask(t, sig);
            }
        }
        return if (found) 0 else errno_mod.toReturn(.ESRCH);
    } else if (target_pid == -1) {
        for (task.slotsSlice()) |slot_opt| {
            const t = slot_opt orelse continue;
            if (t.state.isAlive() and t.pid_ns_idx == cur_task.pid_ns_idx and t.visiblePid() > 1) {
                if (sig != 0) signal.sendSignalToTask(t, sig);
            }
        }
        return 0;
    } else {
        const target_pgid: usize = @intCast(-target_pid);
        var found = false;
        for (task.slotsSlice()) |slot_opt| {
            const t = slot_opt orelse continue;
            if (t.state.isAlive() and t.pid_ns_idx == cur_task.pid_ns_idx and t.pgid == target_pgid) {
                found = true;
                if (sig != 0) signal.sendSignalToTask(t, sig);
            }
        }
        return if (found) 0 else errno_mod.toReturn(.ESRCH);
    }
}

noinline fn handleFutex(frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    const uaddr = frame.rdi;
    const futex_op = frame.rsi;
    const val: u32 = @truncate(frame.rdx);
    const cmd = futex_op & futex.FUTEX_CMD_MASK;

    if ((uaddr & 3) != 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    _ = uaccess.readStruct(i32, uaddr) catch {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    };
    const paddr = vmm.translate(cur_task.pml4_phys, uaddr) orelse {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    };

    switch (cmd) {
        futex.FUTEX_WAIT, futex.FUTEX_WAIT_BITSET => {
            const bitset: u32 = if (cmd == futex.FUTEX_WAIT_BITSET)
                @truncate(frame.r9)
            else
                futex.FUTEX_BITSET_MATCH_ANY;
            if (bitset == 0) {
                return .{ .ret = errno_mod.toReturn(.EINVAL) };
            }

            var has_deadline = false;
            var deadline_ns: u64 = 0;
            var already_expired = false;
            const timeout_ptr = frame.r10;
            if (timeout_ptr != 0) {
                const ts = uaccess.readStruct(linux.LinuxTimespec, timeout_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) {
                    return .{ .ret = errno_mod.toReturn(.EINVAL) };
                }
                const req_ns: u64 = (@as(u64, @intCast(ts.tv_sec)) *| clock.NS_PER_SEC) +| @as(u64, @intCast(ts.tv_nsec));
                const now_mono = clock.nowMonotonicNs();
                has_deadline = true;

                if (cmd == futex.FUTEX_WAIT) {
                    if (req_ns == 0) {
                        already_expired = true;
                        deadline_ns = now_mono;
                    } else {
                        deadline_ns = now_mono +| req_ns;
                    }
                } else {
                    // FUTEX_WAIT_BITSET uses absolute timeout
                    if ((futex_op & futex.FUTEX_CLOCK_REALTIME) != 0) {
                        const now_rt = clock.nowRealtimeNs();
                        if (req_ns <= now_rt) {
                            already_expired = true;
                            deadline_ns = now_mono;
                        } else {
                            deadline_ns = now_mono +| (req_ns - now_rt);
                        }
                    } else {
                        if (req_ns <= now_mono) {
                            already_expired = true;
                            deadline_ns = now_mono;
                        } else {
                            deadline_ns = req_ns;
                        }
                    }
                }
            }

            const cur_idx = task.currentTaskIndex();
            frame.rax = 0; // Return 0 upon wake without re-executing syscall
            cur_task.saved_frame = frame;
            cur_task.saved_trap_frame = null;
            cur_task.futex_wait_frame = frame;
            if (!futex.prepareWaitWithOptions(paddr, @bitCast(val), cur_idx, cur_task, bitset, has_deadline, deadline_ns)) {
                cur_task.futex_wait_frame = null;
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (already_expired or (has_deadline and clock.nowMonotonicNs() >= deadline_ns)) {
                futex.cancelWait(cur_idx);
                task.storeState(cur_task, .RUNNING);
                cur_task.wait_futex_paddr = 0;
                cur_task.wait_futex_bitset = futex.FUTEX_BITSET_MATCH_ANY;
                cur_task.futex_has_deadline = false;
                cur_task.futex_deadline_ns = 0;
                cur_task.futex_wait_frame = null;
                return .{ .ret = errno_mod.toReturn(.ETIMEDOUT) };
            }
            if (sched.isSmpEnabled()) {
                sched.blockAndSwitch(cur_idx, null);
            }
            const next_idx = task.scheduleNextOrWait();
            task.switchToTask(next_idx);
        },
        futex.FUTEX_WAKE, futex.FUTEX_WAKE_BITSET => {
            const wake_bitset: u32 = if (cmd == futex.FUTEX_WAKE_BITSET)
                @truncate(frame.r9)
            else
                futex.FUTEX_BITSET_MATCH_ANY;
            if (wake_bitset == 0) {
                return .{ .ret = errno_mod.toReturn(.EINVAL) };
            }
            const max_wake: usize = @truncate(frame.rdx);
            const woken = futex.wakeByPaddrBitset(paddr, max_wake, wake_bitset);
            return .{ .ret = @intCast(woken) };
        },
        futex.FUTEX_REQUEUE, futex.FUTEX_CMP_REQUEUE => {
            const max_wake: usize = @as(u32, @truncate(frame.rdx));
            const max_requeue: usize = @as(u32, @truncate(frame.r10));
            const uaddr2: usize = frame.r8;
            const val3: i32 = @bitCast(@as(u32, @truncate(frame.r9)));
            if ((uaddr2 & 3) != 0) {
                return .{ .ret = errno_mod.toReturn(.EINVAL) };
            }
            _ = uaccess.readStruct(i32, uaddr2) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            const paddr2 = vmm.translate(cur_task.pml4_phys, uaddr2) orelse {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            const exp_opt: ?i32 = if (cmd == futex.FUTEX_CMP_REQUEUE) val3 else null;
            const moved = futex.requeueByPaddr(paddr, paddr2, max_wake, max_requeue, exp_opt) catch {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            };
            return .{ .ret = @intCast(moved) };
        },
        else => return .{ .ret = errno_mod.toReturn(.ENOSYS) },
    }
}

noinline fn handleEpollCreate(num: u64, arg1: u64) isize {
    const cur_task = task.currentTask();
    const is_cloexec = (num == linux.SYS_EPOLL_CREATE1) and ((arg1 & 0x80000) != 0);
    if (num == linux.SYS_EPOLL_CREATE1) {
        if ((arg1 & ~@as(u64, 0x80000)) != 0) {
            return errno_mod.toReturn(.EINVAL);
        }
    } else {
        const size: isize = @bitCast(arg1);
        if (size <= 0) {
            return errno_mod.toReturn(.EINVAL);
        }
    }
    const ep_idx = epoll.alloc() orelse return errno_mod.toReturn(.EMFILE);
    if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
        cur_task.fd_table[fd] = .{
            .kind = .EPOLL,
            .node_idx = ep_idx,
            .cloexec = is_cloexec,
            .ops = &sys_fs.EPOLL_OPS,
        };
        return @intCast(fd);
    }
    epoll.close(ep_idx);
    return errno_mod.toReturn(.EMFILE);
}

noinline fn handleEpollCtl(epfd: usize, op: usize, target_fd: usize, event_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (epfd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[epfd].kind != .EPOLL) {
        return errno_mod.toReturn(.EBADF);
    }
    if (target_fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[target_fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (epfd == target_fd) {
        return errno_mod.toReturn(.EINVAL);
    }
    var ev = linux.LinuxEpollEvent{};
    if (op != epoll.EPOLL_CTL_DEL) {
        ev = uaccess.readStruct(linux.LinuxEpollEvent, event_ptr) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    const target_entry = &cur_task.fd_table[target_fd];
    const target_obj_idx = if (target_entry.kind == .SOCKET and target_entry.sock_idx != 0)
        target_entry.sock_idx
    else
        target_entry.node_idx;
    epoll.ctl(cur_task.fd_table[epfd].node_idx, op, target_fd, target_entry.kind, target_obj_idx, ev) catch |err| {
        return errno_mod.toReturn(err);
    };
    return 0;
}

noinline fn handleEventfd(num: u64, initval: u64, raw_flags: u32) isize {
    const cur_task = task.currentTask();
    const flags: u32 = if (num == linux.SYS_EVENTFD) 0 else raw_flags;
    const allowed = linux.EFD_SEMAPHORE | linux.EFD_NONBLOCK | linux.EFD_CLOEXEC;
    if ((flags & ~allowed) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    const efd_idx = eventfd.alloc(@truncate(initval), (flags & linux.EFD_SEMAPHORE) != 0) orelse {
        return errno_mod.toReturn(.ENFILE);
    };
    if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
        cur_task.fd_table[fd] = .{
            .kind = .EVENTFD,
            .node_idx = efd_idx,
            .flags = if ((flags & linux.EFD_NONBLOCK) != 0) vfs.O_NONBLOCK else 0,
            .cloexec = (flags & linux.EFD_CLOEXEC) != 0,
            .ops = &sys_fs.EVENTFD_OPS,
        };
        return @intCast(fd);
    }
    eventfd.close(efd_idx);
    return errno_mod.toReturn(.EMFILE);
}

noinline fn handleSignalfd(
    num: u64,
    fd_arg: isize,
    mask_ptr: usize,
    sizemask: usize,
    raw_flags: u32,
) isize {
    const cur_task = task.currentTask();
    const flags: u32 = if (num == linux.SYS_SIGNALFD) 0 else raw_flags;
    if (sizemask != @sizeOf(u64)) {
        return errno_mod.toReturn(.EINVAL);
    }
    if ((flags & ~(linux.SFD_NONBLOCK | linux.SFD_CLOEXEC)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (mask_ptr == 0) {
        return errno_mod.toReturn(.EFAULT);
    }
    const raw_mask = uaccess.readStruct(u64, mask_ptr) catch {
        return errno_mod.toReturn(.EFAULT);
    };

    if (fd_arg == -1) {
        const sfd_idx = signalfd.alloc(raw_mask) orelse return errno_mod.toReturn(.ENFILE);
        if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
            cur_task.fd_table[fd] = .{
                .kind = .SIGNALFD,
                .node_idx = sfd_idx,
                .flags = if ((flags & linux.SFD_NONBLOCK) != 0) vfs.O_NONBLOCK else 0,
                .cloexec = (flags & linux.SFD_CLOEXEC) != 0,
                .ops = &sys_fs.SIGNALFD_OPS,
            };
            return @intCast(fd);
        }
        signalfd.close(sfd_idx);
        return errno_mod.toReturn(.EMFILE);
    }

    if (fd_arg < 0) return errno_mod.toReturn(.EBADF);
    const ufd: usize = @intCast(fd_arg);
    if (ufd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[ufd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[ufd].kind != .SIGNALFD) {
        return errno_mod.toReturn(.EINVAL);
    }
    signalfd.updateMask(cur_task.fd_table[ufd].node_idx, raw_mask) catch |err| {
        return errno_mod.toReturn(err);
    };
    if (num == linux.SYS_SIGNALFD4) {
        cur_task.fd_table[ufd].flags = if ((flags & linux.SFD_NONBLOCK) != 0) vfs.O_NONBLOCK else 0;
        cur_task.fd_table[ufd].cloexec = (flags & linux.SFD_CLOEXEC) != 0;
    }
    const pending = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    if ((pending & (raw_mask & ~signal.UNMASKABLE_SIGNALS)) != 0) {
        task.wakePollAndEpollWaiters();
    }
    return @intCast(ufd);
}

noinline fn handleEpollWait(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const epfd = frame.rdi;
    const events_ptr = frame.rsi;
    const maxevents: isize = @bitCast(frame.rdx);

    const cur_task = task.currentTask();
    if (epfd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[epfd].kind != .EPOLL) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (maxevents <= 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const max_ev_u: usize = @intCast(maxevents);
    const bytes_needed = std.math.mul(usize, max_ev_u, @sizeOf(linux.LinuxEpollEvent)) catch {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    };
    if (!uaccess.validateUserWrite(events_ptr, bytes_needed)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const now = timer.getTicks();
    if (!cur_task.poll_deadline_active) {
        if (num == linux.SYS_EPOLL_PWAIT) {
            const sigmask_ptr = frame.r8;
            const sigsetsize = frame.r9;
            if (sigmask_ptr != 0) {
                if (sigsetsize != @sizeOf(u64)) {
                    return .{ .ret = errno_mod.toReturn(.EINVAL) };
                }
                const new_mask = uaccess.readStruct(u64, sigmask_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                cur_task.poll_saved_sigmask = cur_task.sig_mask;
                cur_task.poll_has_saved_sigmask = true;
                cur_task.sig_mask = new_mask & ~signal.UNMASKABLE_SIGNALS;
            }
        }

        const timeout_ms: i32 = @bitCast(@as(u32, @truncate(frame.r10)));
        if (timeout_ms == 0) {
            cur_task.poll_has_deadline = true;
            cur_task.poll_deadline_tick = now;
        } else if (timeout_ms > 0) {
            const ms_u: u64 = @intCast(timeout_ms);
            const wait_ticks = @max((ms_u + 9) / 10, 1);
            cur_task.poll_has_deadline = true;
            cur_task.poll_deadline_tick = now +| wait_ticks;
        } else {
            cur_task.poll_has_deadline = false;
            cur_task.poll_deadline_tick = 0;
        }
        cur_task.poll_deadline_active = true;
    }

    var local_events: [epoll.MAX_EPOLL_ITEMS]linux.LinuxEpollEvent = undefined;
    const capped = @min(max_ev_u, epoll.MAX_EPOLL_ITEMS);
    const ep_idx = cur_task.fd_table[epfd].node_idx;
    const pending1 = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    const ready_count = epoll.collectReadyEvents(ep_idx, &cur_task.fd_table, pending1, now, local_events[0..capped]);
    if (ready_count > 0) {
        uaccess.copyToUser(events_ptr, std.mem.sliceAsBytes(local_events[0..ready_count])) catch {
            return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
        };
        return finishPollOutcome(cur_task, @intCast(ready_count));
    }
    if (cur_task.poll_has_deadline and now >= cur_task.poll_deadline_tick) {
        return finishPollOutcome(cur_task, 0);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }

    cur_task.wait_epoll_idx = ep_idx;
    task.storeState(cur_task, .WAITING_EPOLL);

    const now2 = timer.getTicks();
    const pending2 = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    const ready2 = epoll.collectReadyEvents(ep_idx, &cur_task.fd_table, pending2, now2, local_events[0..capped]);
    if (ready2 > 0) {
        task.storeState(cur_task, .RUNNING);
        uaccess.copyToUser(events_ptr, std.mem.sliceAsBytes(local_events[0..ready2])) catch {
            return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
        };
        return finishPollOutcome(cur_task, @intCast(ready2));
    }
    if (cur_task.poll_has_deadline and now2 >= cur_task.poll_deadline_tick) {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, 0);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }
    return .block;
}

const PselectSigmaskArg = extern struct {
    ss_ptr: usize,
    ss_len: usize,
};

fn scanSelectSets(
    cur_task: *task.Task,
    nfds: usize,
    in_r: *const [128]u8,
    in_w: *const [128]u8,
    in_e: *const [128]u8,
    out_r: *[128]u8,
    out_w: *[128]u8,
    out_e: *[128]u8,
    now: u64,
) !isize {
    out_r.* = @splat(0);
    out_w.* = @splat(0);
    out_e.* = @splat(0);
    const pending = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    var total_ready: isize = 0;

    var fd_idx: usize = 0;
    while (fd_idx < nfds) : (fd_idx += 1) {
        const byte_i = fd_idx >> 3;
        const bit_mask: u8 = @as(u8, 1) << @intCast(fd_idx & 7);
        const want_r = (in_r[byte_i] & bit_mask) != 0;
        const want_w = (in_w[byte_i] & bit_mask) != 0;
        const want_e = (in_e[byte_i] & bit_mask) != 0;
        if (!want_r and !want_w and !want_e) continue;

        if (fd_idx >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd_idx].kind == .UNUSED) {
            return error.BadFd;
        }
        const entry = &cur_task.fd_table[fd_idx];
        const raw = epoll.queryFdMask(entry, &cur_task.fd_table, pending, now, 0);

        if (want_r and (raw & (linux.EPOLLIN | linux.EPOLLHUP | linux.EPOLLERR)) != 0) {
            out_r[byte_i] |= bit_mask;
            total_ready += 1;
        }
        if (want_w and (raw & (linux.EPOLLOUT | linux.EPOLLERR)) != 0) {
            out_w[byte_i] |= bit_mask;
            total_ready += 1;
        }
        if (want_e and (raw & linux.EPOLLPRI) != 0) {
            out_e[byte_i] |= bit_mask;
            total_ready += 1;
        }
    }
    return total_ready;
}

fn writeSelectSets(
    rfds_ptr: usize,
    wfds_ptr: usize,
    efds_ptr: usize,
    nbytes: usize,
    out_r: *const [128]u8,
    out_w: *const [128]u8,
    out_e: *const [128]u8,
) bool {
    if (nbytes == 0) return true;
    if (rfds_ptr != 0) {
        uaccess.copyToUser(rfds_ptr, out_r[0..nbytes]) catch return false;
    }
    if (wfds_ptr != 0) {
        uaccess.copyToUser(wfds_ptr, out_w[0..nbytes]) catch return false;
    }
    if (efds_ptr != 0) {
        uaccess.copyToUser(efds_ptr, out_e[0..nbytes]) catch return false;
    }
    return true;
}

noinline fn handleSelect(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const nfds_raw: isize = @bitCast(frame.rdi);
    const rfds_ptr = frame.rsi;
    const wfds_ptr = frame.rdx;
    const efds_ptr = frame.r10;
    const tmo_ptr = frame.r8;

    if (nfds_raw < 0 or nfds_raw > 1024) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const nfds: usize = @intCast(nfds_raw);
    const nbytes: usize = (nfds + 7) >> 3;

    var in_r: [128]u8 = @splat(0);
    var in_w: [128]u8 = @splat(0);
    var in_e: [128]u8 = @splat(0);
    if (nbytes > 0) {
        if (rfds_ptr != 0) {
            uaccess.copyFromUser(in_r[0..nbytes], rfds_ptr) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
        if (wfds_ptr != 0) {
            uaccess.copyFromUser(in_w[0..nbytes], wfds_ptr) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
        if (efds_ptr != 0) {
            uaccess.copyFromUser(in_e[0..nbytes], efds_ptr) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
    }

    const cur_task = task.currentTask();
    const now = timer.getTicks();

    if (!cur_task.poll_deadline_active) {
        var has_deadline = false;
        var deadline_tick: u64 = 0;

        if (num == linux.SYS_PSELECT6) {
            const sigarg_ptr = frame.r9;
            if (sigarg_ptr != 0) {
                const sarg = uaccess.readStruct(PselectSigmaskArg, sigarg_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                if (sarg.ss_ptr != 0) {
                    if (sarg.ss_len != @sizeOf(u64)) {
                        return .{ .ret = errno_mod.toReturn(.EINVAL) };
                    }
                    const new_mask = uaccess.readStruct(u64, sarg.ss_ptr) catch {
                        return .{ .ret = errno_mod.toReturn(.EFAULT) };
                    };
                    cur_task.poll_saved_sigmask = cur_task.sig_mask;
                    cur_task.poll_has_saved_sigmask = true;
                    cur_task.sig_mask = new_mask & ~signal.UNMASKABLE_SIGNALS;
                }
            }
            if (tmo_ptr != 0) {
                const ts = uaccess.readStruct(linux.LinuxTimespec, tmo_ptr) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                const wait_ticks = timerfd.timespecToTicks(ts) catch |e| {
                    return .{ .ret = errno_mod.toReturn(e) };
                };
                has_deadline = true;
                deadline_tick = if (wait_ticks == 0) now else (now +| wait_ticks);
            }
        } else if (tmo_ptr != 0) {
            const tv = uaccess.readStruct(linux.LinuxTimeval, tmo_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            if (tv.tv_sec < 0 or tv.tv_usec < 0 or tv.tv_usec >= 1_000_000) {
                return .{ .ret = errno_mod.toReturn(.EINVAL) };
            }
            const wait_ns: u64 = @as(u64, @intCast(tv.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(tv.tv_usec)) * 1_000;
            const wait_ticks: u64 = if (wait_ns == 0) 0 else @max((wait_ns + 9_999_999) / 10_000_000, 1);
            has_deadline = true;
            deadline_tick = if (wait_ticks == 0) now else (now +| wait_ticks);
        }

        cur_task.poll_has_deadline = has_deadline;
        cur_task.poll_deadline_tick = deadline_tick;
        cur_task.poll_deadline_active = true;
    }

    var out_r: [128]u8 = @splat(0);
    var out_w: [128]u8 = @splat(0);
    var out_e: [128]u8 = @splat(0);

    const ready1 = scanSelectSets(cur_task, nfds, &in_r, &in_w, &in_e, &out_r, &out_w, &out_e, now) catch {
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EBADF));
    };
    if (ready1 > 0 or (cur_task.poll_has_deadline and now >= cur_task.poll_deadline_tick)) {
        if (!writeSelectSets(rfds_ptr, wfds_ptr, efds_ptr, nbytes, &out_r, &out_w, &out_e)) {
            return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
        }
        return finishPollOutcome(cur_task, ready1);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }

    task.storeState(cur_task, .WAITING_POLL);
    const now2 = timer.getTicks();
    const ready2 = scanSelectSets(cur_task, nfds, &in_r, &in_w, &in_e, &out_r, &out_w, &out_e, now2) catch {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EBADF));
    };
    if (ready2 > 0 or (cur_task.poll_has_deadline and now2 >= cur_task.poll_deadline_tick)) {
        task.storeState(cur_task, .RUNNING);
        if (!writeSelectSets(rfds_ptr, wfds_ptr, efds_ptr, nbytes, &out_r, &out_w, &out_e)) {
            return finishPollOutcome(cur_task, errno_mod.toReturn(.EFAULT));
        }
        return finishPollOutcome(cur_task, ready2);
    }
    if (signal.hasDeliverableSignal(cur_task)) {
        task.storeState(cur_task, .RUNNING);
        return finishPollOutcome(cur_task, errno_mod.toReturn(.EINTR));
    }
    return .block;
}

noinline fn handleTkill(tid_arg: isize, sig: usize) isize {
    const cur_task = task.currentTask();
    if (tid_arg <= 0 or sig > 64) return errno_mod.toReturn(.EINVAL);
    const t = task.getTaskByVisiblePid(cur_task.pid_ns_idx, @intCast(tid_arg)) orelse {
        return errno_mod.toReturn(.ESRCH);
    };
    if (sig != 0) signal.sendSignalToTask(t, sig);
    return 0;
}

noinline fn handleTgkill(tgid_arg: isize, tid_arg: isize, sig: usize) isize {
    const cur_task = task.currentTask();
    if (tgid_arg <= 0 or tid_arg <= 0 or sig > 64) return errno_mod.toReturn(.EINVAL);
    const t = task.getTaskByVisiblePid(cur_task.pid_ns_idx, @intCast(tid_arg)) orelse {
        return errno_mod.toReturn(.ESRCH);
    };
    if (t.visibleTgid() != @as(usize, @intCast(tgid_arg))) {
        return errno_mod.toReturn(.ESRCH);
    }
    if (sig != 0) signal.sendSignalToTask(t, sig);
    return 0;
}

noinline fn handleSigaltstack(ss_ptr: usize, oss_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (oss_ptr != 0) {
        uaccess.writeStruct(linux.LinuxSigAltStack, oss_ptr, &cur_task.altstack) catch {
            return errno_mod.toReturn(.EFAULT);
        };
    }
    if (ss_ptr != 0) {
        const ss = uaccess.readStruct(linux.LinuxSigAltStack, ss_ptr) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        if (ss.ss_flags != 0 and ss.ss_flags != linux.SS_DISABLE) {
            return errno_mod.toReturn(.EINVAL);
        }
        cur_task.altstack = ss;
    }
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_POLL, linux.SYS_PPOLL => handlePoll(num, frame),
        linux.SYS_SELECT, linux.SYS_PSELECT6 => handleSelect(num, frame),
        linux.SYS_RT_SIGACTION => .{ .ret = handleRtSigaction(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_RT_SIGPROCMASK => .{ .ret = handleRtSigprocmask(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_RT_SIGRETURN => .{ .switch_frame = signal.restoreSignalFrame(frame) },
        linux.SYS_SIGALTSTACK => .{ .ret = handleSigaltstack(frame.rdi, frame.rsi) },
        linux.SYS_PIPE, linux.SYS_PIPE2 => .{ .ret = handlePipe(num, frame.rdi, @truncate(frame.rsi)) },
        linux.SYS_PAUSE => handlePause(frame),
        linux.SYS_KILL => .{ .ret = handleKill(@bitCast(frame.rdi), frame.rsi) },
        linux.SYS_TKILL => .{ .ret = handleTkill(@bitCast(frame.rdi), frame.rsi) },
        linux.SYS_TGKILL => .{ .ret = handleTgkill(@bitCast(frame.rdi), @bitCast(frame.rsi), frame.rdx) },
        linux.SYS_FUTEX => handleFutex(frame),
        linux.SYS_EPOLL_CREATE, linux.SYS_EPOLL_CREATE1 => .{ .ret = handleEpollCreate(num, frame.rdi) },
        linux.SYS_EPOLL_CTL => .{ .ret = handleEpollCtl(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_EPOLL_WAIT, linux.SYS_EPOLL_PWAIT => handleEpollWait(num, frame),
        linux.SYS_EVENTFD, linux.SYS_EVENTFD2 => .{ .ret = handleEventfd(num, frame.rdi, @truncate(frame.rsi)) },
        linux.SYS_SIGNALFD, linux.SYS_SIGNALFD4 => .{ .ret = handleSignalfd(num, @bitCast(frame.rdi), frame.rsi, frame.rdx, @truncate(frame.r10)) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
