// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Linux-compatible epoll instance table with EPOLLET/EPOLLONESHOT & snapshot-before-poll.

const std = @import("std");
const vfs = @import("vfs.zig");
const pipe = @import("pipe.zig");
const eventfd = @import("eventfd.zig");
const timerfd = @import("timerfd.zig");
const signalfd = @import("signalfd.zig");
const pty = @import("../drivers/pty.zig");
const uring = @import("../io/uring.zig");
const socket = @import("../net/socket.zig");
const tty = @import("../drivers/tty.zig");
const spinlock = @import("../sync/spinlock.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const linux_uapi = @import("../uapi/linux.zig");

pub const MAX_EPOLL_INSTANCES: usize = 32;
pub const MAX_EPOLL_ITEMS: usize = 64;

pub const EPOLL_CTL_ADD: usize = 1;
pub const EPOLL_CTL_DEL: usize = 2;
pub const EPOLL_CTL_MOD: usize = 3;

pub const EPOLLIN: u32 = linux_uapi.EPOLLIN;
pub const EPOLLPRI: u32 = linux_uapi.EPOLLPRI;
pub const EPOLLOUT: u32 = linux_uapi.EPOLLOUT;
pub const EPOLLERR: u32 = linux_uapi.EPOLLERR;
pub const EPOLLHUP: u32 = linux_uapi.EPOLLHUP;
pub const EPOLLRDHUP: u32 = linux_uapi.EPOLLRDHUP;
pub const EPOLLONESHOT: u32 = linux_uapi.EPOLLONESHOT;
pub const EPOLLET: u32 = linux_uapi.EPOLLET;

pub const LinuxEpollEvent = linux_uapi.LinuxEpollEvent;

pub const EpollItem = struct {
    in_use: bool = false,
    fd: usize = 0,
    fd_kind: vfs.FdKind = .UNUSED,
    node_idx: usize = 0,
    events: u32 = 0,
    data: u64 = 0,
    last_ready: u32 = 0,
    oneshot_disabled: bool = false,
};

pub const EpollInstance = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    items: [MAX_EPOLL_ITEMS]EpollItem = @splat(.{}),
};

var epoll_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var instances: [MAX_EPOLL_INSTANCES]EpollInstance = @splat(.{});

pub fn init() void {
    const guard = epoll_lock.acquire();
    defer guard.release();
    for (&instances) |*inst| {
        inst.* = .{};
    }
}

pub fn alloc() ?usize {
    const guard = epoll_lock.acquire();
    defer guard.release();
    for (&instances, 0..) |*inst, idx| {
        if (!inst.in_use) {
            inst.* = .{ .in_use = true, .ref_count = 1 };
            return idx;
        }
    }
    return null;
}

pub fn retain(idx: usize) void {
    const guard = epoll_lock.acquire();
    defer guard.release();
    if (idx < MAX_EPOLL_INSTANCES and instances[idx].in_use) {
        instances[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) void {
    const guard = epoll_lock.acquire();
    defer guard.release();
    if (idx < MAX_EPOLL_INSTANCES and instances[idx].in_use) {
        if (instances[idx].ref_count > 0) instances[idx].ref_count -= 1;
        if (instances[idx].ref_count == 0) {
            instances[idx] = .{};
        }
    }
}

pub fn evaluateEpollItem(item: *EpollItem, raw_ready: u32) u32 {
    const mask = (item.events & ~(EPOLLONESHOT | EPOLLET)) | EPOLLERR | EPOLLHUP;
    const cur_ready = raw_ready & mask;
    const prev_ready = item.last_ready;
    item.last_ready = cur_ready;

    if (item.oneshot_disabled) return 0;

    const out = if ((item.events & EPOLLET) != 0) (cur_ready & ~prev_ready) else cur_ready;
    if (out != 0 and (item.events & EPOLLONESHOT) != 0) {
        item.oneshot_disabled = true;
    }
    return out;
}

pub fn queryFdMask(
    entry: *const vfs.FdEntry,
    fd_table: ?*const [vfs.MAX_OPEN_FILES]vfs.FdEntry,
    pending_signals: u64,
    now_ticks: u64,
    depth: u8,
) u32 {
    if (entry.kind == .EPOLL) {
        if (depth == 0 and fd_table != null) {
            return if (hasReadyEvents(entry.node_idx, fd_table.?, pending_signals, now_ticks, 1)) EPOLLIN else 0;
        }
        return 0;
    }
    if (entry.ops) |fops| {
        return fops.poll(entry, pending_signals, now_ticks);
    }
    return switch (entry.kind) {
        .PIPE_READ => pipe.pollReadMask(entry.node_idx),
        .PIPE_WRITE => pipe.pollWriteMask(entry.node_idx),
        .EVENTFD => eventfd.pollMask(entry.node_idx),
        .TIMERFD => timerfd.pollMask(entry.node_idx, now_ticks),
        .SIGNALFD => signalfd.pollMask(entry.node_idx, pending_signals),
        .SOCKET => blk: {
            const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
            break :blk socket.pollMask(s_idx);
        },
        .CONSOLE_IN => if (tty.hasReadableData()) EPOLLIN else 0,
        .CONSOLE_OUT, .CONSOLE_ERR => EPOLLOUT,
        .IO_URING => uring.pollMask(entry.node_idx),
        .PTY_MASTER => pty.pollMasterMask(entry.node_idx),
        .PTY_SLAVE => pty.pollSlaveMask(entry.node_idx),
        .VFS_FILE, .BLKDEV, .EXT2_FILE, .VIRTIOFS_FILE => EPOLLIN | EPOLLOUT,
        else => EPOLLERR,
    };
}

pub fn checkFdReady(
    entry: *const vfs.FdEntry,
    watched: u32,
    pending_signals: u64,
    now_ticks: u64,
    depth: u8,
) u32 {
    const raw = queryFdMask(entry, null, pending_signals, now_ticks, depth);
    const mask = (watched & ~(EPOLLONESHOT | EPOLLET)) | EPOLLERR | EPOLLHUP;
    return raw & mask;
}

pub fn clearEdgeForObject(kind: vfs.FdKind, node_idx: usize, bits: u32) void {
    const guard = epoll_lock.acquire();
    defer guard.release();
    for (&instances) |*inst| {
        if (!inst.in_use) continue;
        for (&inst.items) |*it| {
            if (it.in_use and it.fd_kind == kind and it.node_idx == node_idx) {
                it.last_ready &= ~bits;
            }
        }
    }
}

pub fn ctl(
    idx: usize,
    op: usize,
    target_fd: usize,
    target_kind: vfs.FdKind,
    target_node_idx: usize,
    ev: LinuxEpollEvent,
) Errno!void {
    const guard = epoll_lock.acquire();
    defer guard.release();
    if (idx >= MAX_EPOLL_INSTANCES or !instances[idx].in_use) return Errno.EBADF;
    const inst = &instances[idx];
    switch (op) {
        EPOLL_CTL_ADD => {
            for (&inst.items) |*it| {
                if (it.in_use and it.fd == target_fd) return Errno.EEXIST;
            }
            for (&inst.items) |*it| {
                if (!it.in_use) {
                    it.* = .{
                        .in_use = true,
                        .fd = target_fd,
                        .fd_kind = target_kind,
                        .node_idx = target_node_idx,
                        .events = ev.events,
                        .data = ev.data,
                        .last_ready = 0,
                        .oneshot_disabled = false,
                    };
                    return;
                }
            }
            return Errno.ENOSPC;
        },
        EPOLL_CTL_DEL => {
            for (&inst.items) |*it| {
                if (it.in_use and it.fd == target_fd) {
                    it.* = .{};
                    return;
                }
            }
            return Errno.ENOENT;
        },
        EPOLL_CTL_MOD => {
            for (&inst.items) |*it| {
                if (it.in_use and it.fd == target_fd) {
                    it.fd_kind = target_kind;
                    it.node_idx = target_node_idx;
                    it.events = ev.events;
                    it.data = ev.data;
                    it.last_ready = 0;
                    it.oneshot_disabled = false;
                    return;
                }
            }
            return Errno.ENOENT;
        },
        else => return Errno.EINVAL,
    }
}

pub fn hasReadyEvents(
    idx: usize,
    fd_table: *const [vfs.MAX_OPEN_FILES]vfs.FdEntry,
    pending_signals: u64,
    now_ticks: u64,
    depth: u8,
) bool {
    var snap: [MAX_EPOLL_ITEMS]EpollItem = undefined;
    {
        const guard = epoll_lock.acquire();
        defer guard.release();
        if (idx >= MAX_EPOLL_INSTANCES or !instances[idx].in_use) return false;
        snap = instances[idx].items;
    }

    for (snap) |it| {
        if (!it.in_use or it.oneshot_disabled) continue;
        if (it.fd >= vfs.MAX_OPEN_FILES or fd_table[it.fd].kind == .UNUSED) continue;
        const raw = queryFdMask(&fd_table[it.fd], fd_table, pending_signals, now_ticks, depth);
        const mask = (it.events & ~(EPOLLONESHOT | EPOLLET)) | EPOLLERR | EPOLLHUP;
        const cur_ready = raw & mask;
        const out = if ((it.events & EPOLLET) != 0) (cur_ready & ~it.last_ready) else cur_ready;
        if (out != 0) return true;
    }
    return false;
}

pub fn collectReadyEvents(
    idx: usize,
    fd_table: *const [vfs.MAX_OPEN_FILES]vfs.FdEntry,
    pending_signals: u64,
    now_ticks: u64,
    out_events: []LinuxEpollEvent,
) usize {
    var snap: [MAX_EPOLL_ITEMS]EpollItem = undefined;
    {
        const guard = epoll_lock.acquire();
        defer guard.release();
        if (idx >= MAX_EPOLL_INSTANCES or !instances[idx].in_use) return 0;
        snap = instances[idx].items;
    }

    var raw_masks: [MAX_EPOLL_ITEMS]u32 = @splat(0);
    var valid: [MAX_EPOLL_ITEMS]bool = @splat(false);
    for (snap, 0..) |it, slot| {
        if (!it.in_use) continue;
        if (it.fd >= vfs.MAX_OPEN_FILES or fd_table[it.fd].kind == .UNUSED) continue;
        raw_masks[slot] = queryFdMask(&fd_table[it.fd], fd_table, pending_signals, now_ticks, 0);
        valid[slot] = true;
    }

    var ready_count: usize = 0;
    {
        const guard = epoll_lock.acquire();
        defer guard.release();
        if (idx >= MAX_EPOLL_INSTANCES or !instances[idx].in_use) return 0;
        const inst = &instances[idx];
        for (snap, 0..) |s, slot| {
            if (!valid[slot]) continue;
            const live = &inst.items[slot];
            if (!live.in_use or live.fd != s.fd or live.events != s.events or live.data != s.data) continue;
            const out = evaluateEpollItem(live, raw_masks[slot]);
            if (out != 0 and ready_count < out_events.len) {
                out_events[ready_count] = .{ .events = out, .data = live.data };
                ready_count += 1;
            }
        }
    }
    return ready_count;
}
