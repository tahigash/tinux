// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Linux-compatible signalfd/signalfd4 notification descriptor & SignalfdSiginfo reader.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux_uapi = @import("../uapi/linux.zig");
const ops = @import("ops.zig");
const epoll = @import("epoll.zig");
const spinlock = @import("../sync/spinlock.zig");

pub const MAX_SIGNALFDS: usize = 64;
pub const UNMASKABLE_SIGNALS: u64 = (@as(u64, 1) << (9 - 1)) | (@as(u64, 1) << (19 - 1));

pub const SignalFdState = struct {
    watch_mask: u64 = 0,

    pub fn setMask(self: *SignalFdState, raw_mask: u64) void {
        self.watch_mask = raw_mask & ~UNMASKABLE_SIGNALS;
    }

    pub fn pollMask(self: *const SignalFdState, pending_signals: u64) u32 {
        return if ((pending_signals & self.watch_mask) != 0) linux_uapi.EPOLLIN else 0;
    }

    pub fn consumeNextInfo(
        self: *const SignalFdState,
        pending_signals: *u64,
        sender_pids: *const [65]u32,
    ) ?linux_uapi.SignalfdSiginfo {
        while (true) {
            const cur = @atomicLoad(u64, pending_signals, .seq_cst);
            const matched = cur & self.watch_mask;
            if (matched == 0) return null;
            const sig_idx = @ctz(matched);
            const sig: usize = sig_idx + 1;
            const sig_bit = @as(u64, 1) << @intCast(sig_idx);
            const prev = @atomicRmw(u64, pending_signals, .And, ~sig_bit, .seq_cst);
            if ((prev & sig_bit) == 0) continue;
            return .{
                .ssi_signo = @intCast(sig),
                .ssi_errno = 0,
                .ssi_code = 0,
                .ssi_pid = sender_pids[sig],
                .ssi_uid = 0,
            };
        }
    }
};

const SignalFdSlot = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    state: SignalFdState = .{},
};

var signalfd_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var signalfds: [MAX_SIGNALFDS]SignalFdSlot = @splat(.{});

pub fn init() void {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    for (&signalfds) |*slot| {
        slot.* = .{};
    }
}

pub fn alloc(raw_mask: u64) ?usize {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    for (&signalfds, 0..) |*slot, idx| {
        if (!slot.in_use) {
            slot.* = .{
                .in_use = true,
                .ref_count = 1,
                .state = .{},
            };
            slot.state.setMask(raw_mask);
            return idx;
        }
    }
    return null;
}

pub fn updateMask(idx: usize, raw_mask: u64) Errno!void {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_SIGNALFDS or !signalfds[idx].in_use) {
        return Errno.EBADF;
    }
    signalfds[idx].state.setMask(raw_mask);
}

pub fn retain(idx: usize) void {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    if (idx < MAX_SIGNALFDS and signalfds[idx].in_use) {
        signalfds[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) void {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    if (idx < MAX_SIGNALFDS and signalfds[idx].in_use) {
        if (signalfds[idx].ref_count > 0) signalfds[idx].ref_count -= 1;
        if (signalfds[idx].ref_count == 0) {
            signalfds[idx] = .{};
        }
    }
}

pub fn matchesBit(idx: usize, sig_bit: u64) bool {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_SIGNALFDS or !signalfds[idx].in_use) {
        return false;
    }
    return (signalfds[idx].state.watch_mask & sig_bit) != 0;
}

pub fn pollMask(idx: usize, pending_signals: u64) u32 {
    const guard = signalfd_lock.acquire();
    defer guard.release();
    if (idx >= MAX_SIGNALFDS or !signalfds[idx].in_use) {
        return linux_uapi.EPOLLERR;
    }
    return signalfds[idx].state.pollMask(pending_signals);
}

pub fn readInto(
    idx: usize,
    pending_signals: *u64,
    sender_pids: *const [65]u32,
    dst: []u8,
) ops.IoStatus {
    const rec_size = @sizeOf(linux_uapi.SignalfdSiginfo);
    if (dst.len < rec_size) {
        return .{ .err = Errno.EINVAL };
    }

    const state_copy: SignalFdState = blk: {
        const guard = signalfd_lock.acquire();
        defer guard.release();
        if (idx >= MAX_SIGNALFDS or !signalfds[idx].in_use) {
            return .{ .err = Errno.EBADF };
        }
        break :blk signalfds[idx].state;
    };

    const max_recs = dst.len / rec_size;
    var count: usize = 0;
    while (count < max_recs) {
        const info = state_copy.consumeNextInfo(pending_signals, sender_pids) orelse break;
        const off = count * rec_size;
        @memcpy(dst[off .. off + rec_size], std.mem.asBytes(&info));
        count += 1;
    }
    if (count == 0) {
        return .{ .would_block = .signalfd };
    }
    if ((@atomicLoad(u64, pending_signals, .seq_cst) & state_copy.watch_mask) == 0) {
        epoll.clearEdgeForObject(.SIGNALFD, idx, linux_uapi.EPOLLIN);
    }
    return .{ .bytes = count * rec_size };
}
