// Clean-sheet POSIX pseudoterminal (/dev/ptmx, /dev/pts/[n]) driver with
// bidirectional line discipline, lock-free poll mirrors, and deferred signal/wakeup actions.
const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const spinlock = @import("../sync/spinlock.zig");
const ops = @import("../fs/ops.zig");
const vfs = @import("../fs/vfs.zig");
const tty = @import("tty.zig");
const task = @import("../proc/task.zig");
const signal = @import("../proc/signal.zig");
const uaccess = @import("../mm/uaccess.zig");

pub const MAX_PTYS: usize = 16;
pub const PTY_BUF_SIZE: usize = 4096;

pub const PtyPair = struct {
    in_use: bool = false,
    locked: bool = true,
    master_refs: usize = 0,
    slave_refs: usize = 0,
    slave_ever_opened: bool = false,
    fg_pgid: i32 = 1,
    termios: linux.KernelTermios = .{},
    winsize: linux.Winsize = .{},

    m2s_buf: [PTY_BUF_SIZE]u8 = @splat(0),
    m2s_r: usize = 0,
    m2s_w: usize = 0,
    m2s_count: usize = 0,
    m2s_newlines: usize = 0,
    m2s_eof_pending: bool = false,

    s2m_buf: [PTY_BUF_SIZE]u8 = @splat(0),
    s2m_r: usize = 0,
    s2m_w: usize = 0,
    s2m_count: usize = 0,

    // Lock-free atomic readiness mirrors updated inside pty_lock before release
    // so epoll_lock (rank 50) never collides with pty_lock (rank 50).
    m2s_ready_atomic: std.atomic.Value(bool) = .init(false),
    s2m_count_atomic: std.atomic.Value(usize) = .init(0),
    master_open_atomic: std.atomic.Value(bool) = .init(false),
    slave_open_atomic: std.atomic.Value(bool) = .init(false),
    slave_ever_atomic: std.atomic.Value(bool) = .init(false),
    eof_atomic: std.atomic.Value(bool) = .init(false),
};

var pty_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var ptys: [MAX_PTYS]PtyPair = @splat(.{});

const PtyAction = struct {
    wake_pty: ?usize = null,
    sigint_pgid: ?usize = null,
    sigwinch_pgid: ?usize = null,
    sighup_pgid: ?usize = null,
    unlink_pts_idx: ?usize = null,
};

fn syncMirrorsLocked(p: *PtyPair) void {
    const is_canon = (p.termios.c_lflag & tty.ICANON) != 0;
    const m2s_ready = p.m2s_eof_pending or
        (if (is_canon) (p.m2s_newlines > 0 or p.m2s_count >= PTY_BUF_SIZE / 2) else p.m2s_count > 0);
    p.m2s_ready_atomic.store(m2s_ready, .release);
    p.s2m_count_atomic.store(p.s2m_count, .release);
    p.master_open_atomic.store(p.in_use and p.master_refs > 0, .release);
    p.slave_open_atomic.store(p.in_use and p.slave_refs > 0, .release);
    p.slave_ever_atomic.store(p.in_use and p.slave_ever_opened, .release);
    p.eof_atomic.store(p.m2s_eof_pending, .release);
}

fn sendSigToPgrp(pgid: usize, sig: usize) void {
    if (comptime builtin.os.tag != .freestanding) return;
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pgid == pgid) {
            signal.sendSignalToTask(t, sig);
        }
    }
}

fn dispatchAction(act: PtyAction) void {
    if (comptime builtin.os.tag != .freestanding) return;
    if (act.sigint_pgid) |pg| sendSigToPgrp(pg, signal.SIGINT);
    if (act.sigwinch_pgid) |pg| sendSigToPgrp(pg, signal.SIGWINCH);
    if (act.sighup_pgid) |pg| sendSigToPgrp(pg, signal.SIGHUP);
    if (act.wake_pty) |idx| {
        task.wakePtyWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
    if (act.unlink_pts_idx) |idx| {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "dev/pts/{d}", .{idx}) catch return;
        vfs.unlinkNode(path, false) catch {};
    }
}

pub fn init() void {
    const guard = pty_lock.acquire();
    defer guard.release();
    for (&ptys) |*p| {
        p.* = .{};
    }
}

pub fn isActive(idx: usize) bool {
    const guard = pty_lock.acquire();
    defer guard.release();
    return idx < MAX_PTYS and ptys[idx].in_use;
}

pub fn allocMaster() Errno!usize {
    const guard = pty_lock.acquire();
    defer guard.release();
    for (&ptys, 0..) |*p, idx| {
        if (!p.in_use) {
            p.* = .{
                .in_use = true,
                .locked = true,
                .master_refs = 1,
                .slave_refs = 0,
                .slave_ever_opened = false,
            };
            syncMirrorsLocked(p);
            return idx;
        }
    }
    return Errno.ENOSPC;
}

pub fn openSlave(idx: usize) Errno!void {
    var act: PtyAction = .{};
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.ENOENT;
        if (ptys[idx].locked) return Errno.EIO;
        ptys[idx].slave_refs += 1;
        ptys[idx].slave_ever_opened = true;
        syncMirrorsLocked(&ptys[idx]);
        act.wake_pty = idx;
    }
    dispatchAction(act);
}

pub fn retainMaster(idx: usize) void {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx < MAX_PTYS and ptys[idx].in_use) {
        ptys[idx].master_refs += 1;
        syncMirrorsLocked(&ptys[idx]);
    }
}

pub fn retainSlave(idx: usize) void {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx < MAX_PTYS and ptys[idx].in_use) {
        ptys[idx].slave_refs += 1;
        ptys[idx].slave_ever_opened = true;
        syncMirrorsLocked(&ptys[idx]);
    }
}

pub fn closeMaster(idx: usize) void {
    var act: PtyAction = .{};
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use or ptys[idx].master_refs == 0) return;
        ptys[idx].master_refs -= 1;
        if (ptys[idx].master_refs == 0) {
            if (ptys[idx].fg_pgid > 1 and ptys[idx].slave_refs > 0) {
                act.sighup_pgid = @intCast(ptys[idx].fg_pgid);
            }
            if (ptys[idx].slave_refs == 0) {
                ptys[idx] = .{};
                act.unlink_pts_idx = idx;
            } else {
                syncMirrorsLocked(&ptys[idx]);
            }
            act.wake_pty = idx;
        }
    }
    dispatchAction(act);
}

pub fn closeSlave(idx: usize) void {
    var act: PtyAction = .{};
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use or ptys[idx].slave_refs == 0) return;
        ptys[idx].slave_refs -= 1;
        if (ptys[idx].slave_refs == 0) {
            if (ptys[idx].master_refs == 0) {
                ptys[idx] = .{};
                act.unlink_pts_idx = idx;
            } else {
                syncMirrorsLocked(&ptys[idx]);
            }
            act.wake_pty = idx;
        }
    }
    dispatchAction(act);
}

fn pushS2mByteLocked(p: *PtyPair, b: u8) void {
    if (p.s2m_count >= PTY_BUF_SIZE) return;
    p.s2m_buf[p.s2m_w] = b;
    p.s2m_w = (p.s2m_w + 1) % PTY_BUF_SIZE;
    p.s2m_count += 1;
}

fn pushS2mStrLocked(p: *PtyPair, s: []const u8) void {
    for (s) |b| pushS2mByteLocked(p, b);
}

fn pushS2mEchoOutputLocked(p: *PtyPair, b: u8) void {
    if (b == '\n' and (p.termios.c_oflag & (linux.OPOST | linux.ONLCR)) == (linux.OPOST | linux.ONLCR)) {
        pushS2mStrLocked(p, "\r\n");
    } else {
        pushS2mByteLocked(p, b);
    }
}

pub fn masterWrite(idx: usize, src: []const u8) ops.IoStatus {
    var act: PtyAction = .{};
    var written: usize = 0;
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) return .{ .err = Errno.EIO };
        const p = &ptys[idx];

        const is_icrnl = (p.termios.c_iflag & tty.ICRNL) != 0;
        const is_sig = (p.termios.c_lflag & tty.ISIG) != 0;
        const is_canon = (p.termios.c_lflag & tty.ICANON) != 0;
        const is_echo = (p.termios.c_lflag & tty.ECHO) != 0;

        for (src) |raw_ch| {
            var ch = raw_ch;
            if (is_icrnl and ch == '\r') ch = '\n';

            if (is_sig and ch == 0x03) {
                if (is_echo) pushS2mStrLocked(p, "^C\r\n");
                act.sigint_pgid = @intCast(@max(p.fg_pgid, 1));
                act.wake_pty = idx;
                written += 1;
                continue;
            }

            if (is_canon and ch == 0x04) {
                p.m2s_eof_pending = true;
                act.wake_pty = idx;
                written += 1;
                continue;
            }

            if (is_canon and (ch == 0x08 or ch == 0x7F)) {
                if (p.m2s_count > 0) {
                    const prev = if (p.m2s_w == 0) PTY_BUF_SIZE - 1 else p.m2s_w - 1;
                    if (p.m2s_buf[prev] != '\n') {
                        p.m2s_w = prev;
                        p.m2s_count -= 1;
                        if (is_echo) pushS2mStrLocked(p, "\x08 \x08");
                    }
                }
                written += 1;
                continue;
            }

            if (p.m2s_count >= PTY_BUF_SIZE) {
                if (written == 0) {
                    syncMirrorsLocked(p);
                    return .{ .err = Errno.EAGAIN };
                }
                break;
            }

            p.m2s_buf[p.m2s_w] = ch;
            p.m2s_w = (p.m2s_w + 1) % PTY_BUF_SIZE;
            p.m2s_count += 1;
            if (ch == '\n') p.m2s_newlines += 1;
            if (is_echo) pushS2mEchoOutputLocked(p, ch);
            act.wake_pty = idx;
            written += 1;
        }
        syncMirrorsLocked(p);
    }
    dispatchAction(act);
    return .{ .bytes = written };
}

pub fn slaveRead(idx: usize, dst: []u8) ops.IoStatus {
    var act: PtyAction = .{};
    const res: ops.IoStatus = blk: {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) break :blk .{ .err = Errno.EIO };
        const p = &ptys[idx];
        const is_canon = (p.termios.c_lflag & tty.ICANON) != 0;
        const ready = p.m2s_eof_pending or
            (if (is_canon) (p.m2s_newlines > 0 or p.m2s_count >= PTY_BUF_SIZE / 2) else p.m2s_count > 0);

        if (!ready) {
            if (p.master_refs == 0) break :blk .eof;
            break :blk .{ .would_block = .pty_slave_read };
        }
        if (p.m2s_count == 0 and p.m2s_eof_pending) {
            p.m2s_eof_pending = false;
            syncMirrorsLocked(p);
            break :blk .eof;
        }

        var n: usize = 0;
        while (n < dst.len and p.m2s_count > 0) {
            const b = p.m2s_buf[p.m2s_r];
            p.m2s_r = (p.m2s_r + 1) % PTY_BUF_SIZE;
            p.m2s_count -= 1;
            dst[n] = b;
            n += 1;
            if (b == '\n') {
                if (p.m2s_newlines > 0) p.m2s_newlines -= 1;
                if (is_canon) break;
            }
        }
        syncMirrorsLocked(p);
        act.wake_pty = idx;
        break :blk .{ .bytes = n };
    };
    dispatchAction(act);
    return res;
}

pub fn slaveWrite(idx: usize, src: []const u8) ops.IoStatus {
    var act: PtyAction = .{};
    var written: usize = 0;
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) return .{ .err = Errno.EIO };
        const p = &ptys[idx];
        if (p.master_refs == 0) return .{ .err = Errno.EIO };

        const do_onlcr = (p.termios.c_oflag & (linux.OPOST | linux.ONLCR)) == (linux.OPOST | linux.ONLCR);
        for (src) |b| {
            const need: usize = if (do_onlcr and b == '\n') 2 else 1;
            if (p.s2m_count + need > PTY_BUF_SIZE) {
                if (written == 0) {
                    syncMirrorsLocked(p);
                    return .{ .err = Errno.EAGAIN };
                }
                break;
            }
            if (do_onlcr and b == '\n') {
                pushS2mStrLocked(p, "\r\n");
            } else {
                pushS2mByteLocked(p, b);
            }
            written += 1;
        }
        syncMirrorsLocked(p);
        if (written > 0) act.wake_pty = idx;
    }
    dispatchAction(act);
    return .{ .bytes = written };
}

pub fn masterRead(idx: usize, dst: []u8) ops.IoStatus {
    var act: PtyAction = .{};
    const res: ops.IoStatus = blk: {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) break :blk .{ .err = Errno.EIO };
        const p = &ptys[idx];

        if (p.s2m_count == 0) {
            if (p.slave_ever_opened and p.slave_refs == 0) {
                break :blk .{ .err = Errno.EIO };
            }
            break :blk .{ .would_block = .pty_master_read };
        }

        var n: usize = 0;
        while (n < dst.len and p.s2m_count > 0) {
            dst[n] = p.s2m_buf[p.s2m_r];
            p.s2m_r = (p.s2m_r + 1) % PTY_BUF_SIZE;
            p.s2m_count -= 1;
            n += 1;
        }
        syncMirrorsLocked(p);
        act.wake_pty = idx;
        break :blk .{ .bytes = n };
    };
    dispatchAction(act);
    return res;
}

/// Lock-free readiness query safe to invoke while epoll holds epoll_lock.
pub fn pollMasterMask(idx: usize) u32 {
    if (idx >= MAX_PTYS) return linux.EPOLLERR;
    const p = &ptys[idx];
    if (!p.master_open_atomic.load(.acquire)) return linux.EPOLLHUP;
    var mask: u32 = linux.EPOLLOUT;
    if (p.s2m_count_atomic.load(.acquire) > 0) {
        mask |= linux.EPOLLIN;
    }
    if (p.slave_ever_atomic.load(.acquire) and !p.slave_open_atomic.load(.acquire)) {
        mask |= linux.EPOLLHUP;
    }
    return mask;
}

/// Lock-free readiness query safe to invoke while epoll holds epoll_lock.
pub fn pollSlaveMask(idx: usize) u32 {
    if (idx >= MAX_PTYS) return linux.EPOLLERR;
    const p = &ptys[idx];
    if (!p.master_open_atomic.load(.acquire)) return linux.EPOLLIN | linux.EPOLLHUP;
    var mask: u32 = linux.EPOLLOUT;
    if (p.m2s_ready_atomic.load(.acquire)) {
        mask |= linux.EPOLLIN;
    }
    return mask;
}

pub fn setLockedHost(idx: usize, val: bool) Errno!void {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
    ptys[idx].locked = val;
}

pub fn setTermiosHost(idx: usize, t: linux.KernelTermios) Errno!void {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
    ptys[idx].termios = t;
    syncMirrorsLocked(&ptys[idx]);
}

pub fn getTermiosHost(idx: usize) Errno!linux.KernelTermios {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
    return ptys[idx].termios;
}

pub fn setWinsizeHost(idx: usize, ws: linux.Winsize) Errno!void {
    var act: PtyAction = .{};
    {
        const guard = pty_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
        const p = &ptys[idx];
        const changed = (p.winsize.ws_row != ws.ws_row or p.winsize.ws_col != ws.ws_col);
        p.winsize = ws;
        if (changed and p.fg_pgid > 1) {
            act.sigwinch_pgid = @intCast(p.fg_pgid);
        }
    }
    dispatchAction(act);
}

pub fn getWinsizeHost(idx: usize) Errno!linux.Winsize {
    const guard = pty_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
    return ptys[idx].winsize;
}

pub fn handleIoctl(idx: usize, is_master: bool, req: usize, argp: usize) Errno!usize {
    switch (req) {
        linux.TIOCGPTN => {
            const guard = pty_lock.acquire();
            defer guard.release();
            if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
            const ptn: u32 = @intCast(idx);
            uaccess.writeStruct(u32, argp, &ptn) catch return Errno.EFAULT;
            return 0;
        },
        linux.TIOCSPTLCK => {
            if (!is_master) return Errno.ENOTTY;
            const lck = uaccess.readStruct(i32, argp) catch return Errno.EFAULT;
            try setLockedHost(idx, lck != 0);
            return 0;
        },
        linux.TIOCGPTLCK => {
            const guard = pty_lock.acquire();
            defer guard.release();
            if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
            const lck: i32 = if (ptys[idx].locked) 1 else 0;
            uaccess.writeStruct(i32, argp, &lck) catch return Errno.EFAULT;
            return 0;
        },
        tty.TCGETS => {
            const t = try getTermiosHost(idx);
            uaccess.writeStruct(linux.KernelTermios, argp, &t) catch return Errno.EFAULT;
            return 0;
        },
        tty.TCSETS, tty.TCSETSW, tty.TCSETSF => {
            const next = uaccess.readStruct(linux.KernelTermios, argp) catch return Errno.EFAULT;
            try setTermiosHost(idx, next);
            return 0;
        },
        tty.TIOCGWINSZ => {
            const ws = try getWinsizeHost(idx);
            uaccess.writeStruct(linux.Winsize, argp, &ws) catch return Errno.EFAULT;
            return 0;
        },
        tty.TIOCSWINSZ => {
            const next_ws = uaccess.readStruct(linux.Winsize, argp) catch return Errno.EFAULT;
            try setWinsizeHost(idx, next_ws);
            return 0;
        },
        tty.TIOCGPGRP => {
            const pg: i32 = blk: {
                const guard = pty_lock.acquire();
                defer guard.release();
                if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
                break :blk ptys[idx].fg_pgid;
            };
            uaccess.writeStruct(i32, argp, &pg) catch return Errno.EFAULT;
            return 0;
        },
        tty.TIOCSPGRP => {
            const next_pg = uaccess.readStruct(i32, argp) catch return Errno.EFAULT;
            if (next_pg <= 0) return Errno.EINVAL;
            const guard = pty_lock.acquire();
            defer guard.release();
            if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
            ptys[idx].fg_pgid = next_pg;
            return 0;
        },
        tty.TIOCSCTTY => {
            if (is_master) return Errno.EPERM;
            if (comptime builtin.os.tag == .freestanding) {
                const cur = task.currentTask();
                cur.ctty_pty_idx = idx;
                const guard = pty_lock.acquire();
                defer guard.release();
                if (idx < MAX_PTYS and ptys[idx].in_use) {
                    ptys[idx].fg_pgid = @intCast(@max(cur.pgid, 1));
                }
            }
            return 0;
        },
        linux.FIONREAD => {
            const avail: i32 = blk: {
                const guard = pty_lock.acquire();
                defer guard.release();
                if (idx >= MAX_PTYS or !ptys[idx].in_use) return Errno.EBADF;
                const c = if (is_master) ptys[idx].s2m_count else ptys[idx].m2s_count;
                break :blk @intCast(c);
            };
            uaccess.writeStruct(i32, argp, &avail) catch return Errno.EFAULT;
            return 0;
        },
        else => return Errno.ENOTTY,
    }
}
