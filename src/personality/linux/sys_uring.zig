// Linux personality io_uring syscalls (io_uring_setup, io_uring_enter, io_uring_register).
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const vfs = @import("../../fs/vfs.zig");
const epoll = @import("../../fs/epoll.zig");
const ext2 = @import("../../fs/ext2.zig");
const virtio_blk = @import("../../drivers/virtio_blk.zig");
const timer = @import("../../drivers/timer.zig");
const signal = @import("../../proc/signal.zig");
const task = @import("../../proc/task.zig");
const uring = @import("../../io/uring.zig");
const sys_fs = @import("sys_fs.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

fn resolveSqeFd(cur_task: *task.Task, ring_idx: usize, sqe: *const linux.IoUringSqe) errno_mod.Errno!usize {
    const fd: usize = if ((sqe.flags & linux.IOSQE_FIXED_FILE) != 0)
        try uring.lookupFixedFile(ring_idx, sqe.fd)
    else blk: {
        if (sqe.fd < 0) return errno_mod.Errno.EBADF;
        break :blk @intCast(sqe.fd);
    };
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.Errno.EBADF;
    }
    return fd;
}

fn executeSqeRw(
    cur_task: *task.Task,
    ring_idx: usize,
    fd: usize,
    is_write: bool,
    buf_ptr: usize,
    count: usize,
    off_raw: u64,
    use_fixed_buf: bool,
    buf_index: u16,
) isize {
    if (use_fixed_buf) {
        _ = uring.lookupFixedBuffer(ring_idx, buf_index, buf_ptr, count) catch |e| {
            return errno_mod.toReturn(e);
        };
    }

    const entry = &cur_task.fd_table[fd];
    if (entry.kind == .VFS_FILE or entry.kind == .EXT2_FILE or entry.kind == .VIRTIOFS_FILE or entry.kind == .BLKDEV) {
        const use_pos = off_raw != std.math.maxInt(u64);
        if (use_pos) {
            return if (is_write)
                sys_fs.handlePwrite64(fd, buf_ptr, count, @intCast(off_raw))
            else
                sys_fs.handlePread64(fd, buf_ptr, count, @intCast(off_raw));
        }
    }

    return if (is_write)
        sys_fs.writeUserToFd(fd, buf_ptr, count, false).ret
    else
        sys_fs.readFdToUser(fd, buf_ptr, count, false).ret;
}

fn pollPendingForRing(cur_task: *task.Task, ring_idx: usize) void {
    var pending_polls: [uring.MAX_PENDING_POLLS]uring.PendingPoll = @splat(.{});
    const poll_count = uring.takePendingPolls(ring_idx, &pending_polls);
    if (poll_count == 0) return;

    const sigs = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
    const now = timer.getTicks();

    for (pending_polls[0..poll_count]) |p| {
        if (p.fd < 0 or @as(usize, @intCast(p.fd)) >= vfs.MAX_OPEN_FILES) {
            uring.pushCqe(ring_idx, p.user_data, @intCast(errno_mod.toReturn(.EBADF)), 0);
            continue;
        }
        const ufd: usize = @intCast(p.fd);
        const entry = &cur_task.fd_table[ufd];
        if (entry.kind == .UNUSED) {
            uring.pushCqe(ring_idx, p.user_data, @intCast(errno_mod.toReturn(.EBADF)), 0);
            continue;
        }
        const raw_mask = epoll.queryFdMask(entry, &cur_task.fd_table, sigs, now, 0);
        const always_mask: u32 = @as(u16, @bitCast(linux.POLLERR | linux.POLLHUP));
        const matched = raw_mask & (p.mask | always_mask);
        if (matched != 0) {
            uring.recordPollCompletion();
            uring.pushCqe(ring_idx, p.user_data, @intCast(matched), 0);
        } else {
            uring.addPendingPoll(ring_idx, p.fd, p.mask, p.user_data) catch {};
        }
    }
}

fn executeSingleSqe(
    cur_task: *task.Task,
    ring_idx: usize,
    sqe: *const linux.IoUringSqe,
    defer_poll: *bool,
) isize {
    defer_poll.* = false;
    switch (sqe.opcode) {
        linux.IORING_OP_NOP => return 0,
        linux.IORING_OP_READ, linux.IORING_OP_WRITE, linux.IORING_OP_READ_FIXED, linux.IORING_OP_WRITE_FIXED => {
            const fd = resolveSqeFd(cur_task, ring_idx, sqe) catch |e| return errno_mod.toReturn(e);
            const is_write = (sqe.opcode == linux.IORING_OP_WRITE or sqe.opcode == linux.IORING_OP_WRITE_FIXED);
            const is_fixed = (sqe.opcode == linux.IORING_OP_READ_FIXED or sqe.opcode == linux.IORING_OP_WRITE_FIXED);
            return executeSqeRw(
                cur_task,
                ring_idx,
                fd,
                is_write,
                @intCast(sqe.addr),
                sqe.len,
                sqe.off,
                is_fixed,
                sqe.buf_index,
            );
        },
        linux.IORING_OP_READV, linux.IORING_OP_WRITEV => {
            const fd = resolveSqeFd(cur_task, ring_idx, sqe) catch |e| return errno_mod.toReturn(e);
            return if (sqe.opcode == linux.IORING_OP_WRITEV)
                sys_fs.handleWritev(fd, @intCast(sqe.addr), sqe.len)
            else
                sys_fs.handleReadv(fd, @intCast(sqe.addr), sqe.len);
        },
        linux.IORING_OP_FSYNC => {
            const fd = resolveSqeFd(cur_task, ring_idx, sqe) catch |e| return errno_mod.toReturn(e);
            const entry = &cur_task.fd_table[fd];
            if (entry.kind == .EXT2_FILE) {
                ext2.syncIfMounted() catch |e| return errno_mod.toReturn(e);
            } else if (entry.kind == .BLKDEV and virtio_blk.isReady()) {
                _ = virtio_blk.flush();
            }
            return 0;
        },
        linux.IORING_OP_POLL_ADD => {
            const fd = resolveSqeFd(cur_task, ring_idx, sqe) catch |e| return errno_mod.toReturn(e);
            const sigs = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
            const now = timer.getTicks();
            const raw_mask = epoll.queryFdMask(&cur_task.fd_table[fd], &cur_task.fd_table, sigs, now, 0);
            const always_mask: u32 = @as(u16, @bitCast(linux.POLLERR | linux.POLLHUP));
            const matched = raw_mask & (sqe.op_flags | always_mask);
            if (matched != 0) {
                uring.recordPollCompletion();
                return @intCast(matched);
            }
            uring.addPendingPoll(ring_idx, @intCast(fd), sqe.op_flags, sqe.user_data) catch |e| {
                return errno_mod.toReturn(e);
            };
            defer_poll.* = true;
            return 0;
        },
        else => return errno_mod.toReturn(.EINVAL),
    }
}

noinline fn handleSetup(entries: u32, params_ptr: usize) isize {
    if (params_ptr == 0 or !uaccess.validateUserWrite(params_ptr, @sizeOf(linux.IoUringParams))) {
        return errno_mod.toReturn(.EFAULT);
    }
    const in_params = uaccess.readStruct(linux.IoUringParams, params_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (in_params.flags != 0) return errno_mod.toReturn(.EINVAL);
    if (in_params.resv[0] != 0 or in_params.resv[1] != 0 or in_params.resv[2] != 0) {
        return errno_mod.toReturn(.EINVAL);
    }

    const created = uring.create(entries) catch |e| return errno_mod.toReturn(e);
    const cur_task = task.currentTask();
    const fd = vfs.allocFd(&cur_task.fd_table, 0) orelse {
        uring.close(created.idx);
        return errno_mod.toReturn(.EMFILE);
    };

    var out_params = created.params;
    uaccess.writeStruct(linux.IoUringParams, params_ptr, &out_params) catch {
        uring.close(created.idx);
        return errno_mod.toReturn(.EFAULT);
    };

    cur_task.fd_table[fd] = .{
        .kind = .IO_URING,
        .node_idx = created.idx,
        .ops = &sys_fs.URING_OPS,
    };
    return @intCast(fd);
}

noinline fn handleRegister(fd: usize, opcode: u32, arg_ptr: usize, nr_args: u32) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .IO_URING) {
        return errno_mod.toReturn(.EINVAL);
    }
    const ring_idx = cur_task.fd_table[fd].node_idx;

    return switch (opcode) {
        linux.IORING_REGISTER_BUFFERS => blk: {
            if (nr_args == 0 or nr_args > uring.MAX_REG_BUFFERS) break :blk errno_mod.toReturn(.EINVAL);
            if (arg_ptr == 0) break :blk errno_mod.toReturn(.EFAULT);
            var kiovs: [uring.MAX_REG_BUFFERS]vfs.LinuxIovec = @splat(.{ .iov_base = 0, .iov_len = 0 });
            for (0..nr_args) |i| {
                const iov = uaccess.readStruct(vfs.LinuxIovec, arg_ptr + i * @sizeOf(vfs.LinuxIovec)) catch {
                    break :blk errno_mod.toReturn(.EFAULT);
                };
                if (iov.iov_len > 0 and !uaccess.validateUserWrite(iov.iov_base, iov.iov_len)) {
                    break :blk errno_mod.toReturn(.EFAULT);
                }
                kiovs[i] = iov;
            }
            uring.registerBuffers(ring_idx, kiovs[0..nr_args]) catch |e| break :blk errno_mod.toReturn(e);
            break :blk 0;
        },
        linux.IORING_UNREGISTER_BUFFERS => blk: {
            uring.unregisterBuffers(ring_idx) catch |e| break :blk errno_mod.toReturn(e);
            break :blk 0;
        },
        linux.IORING_REGISTER_FILES => blk: {
            if (nr_args == 0 or nr_args > uring.MAX_REG_FILES) break :blk errno_mod.toReturn(.EINVAL);
            if (arg_ptr == 0) break :blk errno_mod.toReturn(.EFAULT);
            var kfds: [uring.MAX_REG_FILES]i32 = @splat(-1);
            for (0..nr_args) |i| {
                const f = uaccess.readStruct(i32, arg_ptr + i * @sizeOf(i32)) catch {
                    break :blk errno_mod.toReturn(.EFAULT);
                };
                if (f >= 0 and (@as(usize, @intCast(f)) >= vfs.MAX_OPEN_FILES or cur_task.fd_table[@intCast(f)].kind == .UNUSED)) {
                    break :blk errno_mod.toReturn(.EBADF);
                }
                kfds[i] = f;
            }
            uring.registerFiles(ring_idx, kfds[0..nr_args]) catch |e| break :blk errno_mod.toReturn(e);
            break :blk 0;
        },
        linux.IORING_UNREGISTER_FILES => blk: {
            uring.unregisterFiles(ring_idx) catch |e| break :blk errno_mod.toReturn(e);
            break :blk 0;
        },
        else => errno_mod.toReturn(.EINVAL),
    };
}

noinline fn handleEnter(fd: usize, to_submit: u32, min_complete: u32, flags: u32) linux.SyscallOutcome {
    if ((flags & ~linux.IORING_ENTER_GETEVENTS) != 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (cur_task.fd_table[fd].kind != .IO_URING) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const ring_idx = cur_task.fd_table[fd].node_idx;

    const already: u32 = @truncate(@min(cur_task.uring_submitted_accum, to_submit));
    const rem_submit = to_submit - already;
    var submitted_now: u32 = 0;
    var in_link = false;
    var link_failed = false;

    while (submitted_now < rem_submit) {
        const sqe = uring.popSqe(ring_idx) orelse break;
        submitted_now += 1;
        const has_link = (sqe.flags & linux.IOSQE_IO_LINK) != 0;

        if (in_link and link_failed) {
            uring.pushCqe(ring_idx, sqe.user_data, @intCast(errno_mod.toReturn(.ECANCELED)), 0);
            if (!has_link) {
                in_link = false;
                link_failed = false;
            }
            continue;
        }

        var deferred = false;
        const res = executeSingleSqe(cur_task, ring_idx, &sqe, &deferred);
        if (!deferred) {
            uring.pushCqe(ring_idx, sqe.user_data, @intCast(res), 0);
        }

        if (has_link) {
            in_link = true;
            if (res < 0) link_failed = true;
        } else {
            in_link = false;
            link_failed = false;
        }
    }

    cur_task.uring_submitted_accum += submitted_now;
    pollPendingForRing(cur_task, ring_idx);

    if ((flags & linux.IORING_ENTER_GETEVENTS) != 0 and uring.cqAvailable(ring_idx) < min_complete) {
        if (signal.hasDeliverableSignal(cur_task)) {
            cur_task.uring_submitted_accum = 0;
            cur_task.poll_has_deadline = false;
            return .{ .ret = errno_mod.toReturn(.EINTR) };
        }
        cur_task.poll_has_deadline = true;
        cur_task.poll_deadline_tick = timer.getTicks() + 1;
        task.storeState(cur_task, .WAITING_POLL);
        return .block;
    }

    const total = cur_task.uring_submitted_accum;
    cur_task.uring_submitted_accum = 0;
    cur_task.poll_has_deadline = false;
    return .{ .ret = @intCast(total) };
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_IO_URING_SETUP => .{ .ret = handleSetup(@truncate(frame.rdi), frame.rsi) },
        linux.SYS_IO_URING_ENTER => handleEnter(frame.rdi, @truncate(frame.rsi), @truncate(frame.rdx), @truncate(frame.r10)),
        linux.SYS_IO_URING_REGISTER => .{ .ret = handleRegister(frame.rdi, @truncate(frame.rsi), frame.rdx, @truncate(frame.r10)) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
