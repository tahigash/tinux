const std = @import("std");
const task = @import("../proc/task.zig");
const spinlock = @import("../sync/spinlock.zig");
const linux_uapi = @import("../uapi/linux.zig");
const epoll = @import("epoll.zig");

pub const MAX_PIPES: usize = 16;
pub const PIPE_BUF_SIZE: usize = 4096;

pub const Pipe = struct {
    in_use: bool = false,
    buf: [PIPE_BUF_SIZE]u8 = @splat(0),
    read_pos: usize = 0,
    write_pos: usize = 0,
    count: usize = 0,
    readers: usize = 0,
    writers: usize = 0,
};

pub const PipeReadStatus = enum {
    bytes,
    eof,
    would_block,
};

pub const PipeReadResult = struct {
    status: PipeReadStatus,
    n: usize = 0,
};

pub const PipeWriteStatus = enum {
    bytes,
    broken_pipe,
    would_block,
};

pub const PipeWriteResult = struct {
    status: PipeWriteStatus,
    n: usize = 0,
};

var pipe_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var pipes: [MAX_PIPES]Pipe = @splat(.{});

pub fn init() void {
    const guard = pipe_lock.acquire();
    defer guard.release();
    for (&pipes) |*p| p.* = .{};
}

pub fn alloc() ?usize {
    const guard = pipe_lock.acquire();
    defer guard.release();
    for (&pipes, 0..) |*p, idx| {
        if (!p.in_use) {
            p.* = .{
                .in_use = true,
                .readers = 1,
                .writers = 1,
            };
            return idx;
        }
    }
    return null;
}

pub fn retainReader(idx: usize) void {
    const guard = pipe_lock.acquire();
    defer guard.release();
    if (idx < MAX_PIPES and pipes[idx].in_use) {
        pipes[idx].readers += 1;
    }
}

pub fn retainWriter(idx: usize) void {
    const guard = pipe_lock.acquire();
    defer guard.release();
    if (idx < MAX_PIPES and pipes[idx].in_use) {
        pipes[idx].writers += 1;
    }
}

pub fn closeReader(idx: usize) void {
    var should_wake = false;
    {
        const guard = pipe_lock.acquire();
        defer guard.release();
        if (idx < MAX_PIPES and pipes[idx].in_use) {
            if (pipes[idx].readers > 0) pipes[idx].readers -= 1;
            if (pipes[idx].readers == 0) {
                should_wake = true;
            }
            if (pipes[idx].readers == 0 and pipes[idx].writers == 0) {
                pipes[idx].in_use = false;
            }
        }
    }
    if (should_wake) {
        task.wakePipeWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
}

pub fn closeWriter(idx: usize) void {
    var should_wake = false;
    {
        const guard = pipe_lock.acquire();
        defer guard.release();
        if (idx < MAX_PIPES and pipes[idx].in_use) {
            if (pipes[idx].writers > 0) pipes[idx].writers -= 1;
            if (pipes[idx].writers == 0) {
                should_wake = true;
            }
            if (pipes[idx].readers == 0 and pipes[idx].writers == 0) {
                pipes[idx].in_use = false;
            }
        }
    }
    if (should_wake) {
        task.wakePipeWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
}

pub fn getPipe(idx: usize) ?*const Pipe {
    if (idx >= MAX_PIPES or !pipes[idx].in_use) return null;
    return &pipes[idx];
}

pub fn pollReadMask(idx: usize) u32 {
    const guard = pipe_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PIPES or !pipes[idx].in_use) return linux_uapi.EPOLLERR;
    const p = &pipes[idx];
    var ready: u32 = 0;
    if (p.count > 0) ready |= linux_uapi.EPOLLIN;
    if (p.writers == 0) ready |= linux_uapi.EPOLLHUP | linux_uapi.EPOLLIN;
    return ready;
}

pub fn pollWriteMask(idx: usize) u32 {
    const guard = pipe_lock.acquire();
    defer guard.release();
    if (idx >= MAX_PIPES or !pipes[idx].in_use) return linux_uapi.EPOLLERR;
    const p = &pipes[idx];
    var ready: u32 = 0;
    if (p.count < PIPE_BUF_SIZE) ready |= linux_uapi.EPOLLOUT;
    if (p.readers == 0) ready |= linux_uapi.EPOLLERR;
    return ready;
}

pub const allocPipe = alloc;
pub const retainRead = retainReader;
pub const retainWrite = retainWriter;
pub const closeRead = closeReader;
pub const closeWrite = closeWriter;
pub const writePipe = write;

pub fn read(idx: usize, dst: []u8) PipeReadResult {
    var res: PipeReadResult = .{ .status = .would_block, .n = 0 };
    var should_wake = false;
    var drained_empty = false;
    {
        const guard = pipe_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PIPES or !pipes[idx].in_use) {
            return .{ .status = .eof, .n = 0 };
        }
        var p = &pipes[idx];
        if (p.count > 0) {
            const to_read = @min(dst.len, p.count);
            for (0..to_read) |i| {
                dst[i] = p.buf[p.read_pos];
                p.read_pos = (p.read_pos + 1) % PIPE_BUF_SIZE;
            }
            p.count -= to_read;
            res = .{ .status = .bytes, .n = to_read };
            should_wake = true;
            drained_empty = (p.count == 0 and p.writers > 0);
        } else if (p.writers == 0) {
            res = .{ .status = .eof, .n = 0 };
        }
    }
    if (drained_empty) {
        epoll.clearEdgeForObject(.PIPE_READ, idx, linux_uapi.EPOLLIN);
    }
    if (should_wake) {
        task.wakePipeWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
    return res;
}

pub fn write(idx: usize, src: []const u8) PipeWriteResult {
    var res: PipeWriteResult = .{ .status = .would_block, .n = 0 };
    var should_wake = false;
    var became_full = false;
    {
        const guard = pipe_lock.acquire();
        defer guard.release();
        if (idx >= MAX_PIPES or !pipes[idx].in_use) {
            return .{ .status = .broken_pipe, .n = 0 };
        }
        var p = &pipes[idx];
        if (p.readers == 0) {
            return .{ .status = .broken_pipe, .n = 0 };
        }
        const avail = PIPE_BUF_SIZE - p.count;
        if (avail > 0) {
            const to_write = @min(src.len, avail);
            for (0..to_write) |i| {
                p.buf[p.write_pos] = src[i];
                p.write_pos = (p.write_pos + 1) % PIPE_BUF_SIZE;
            }
            p.count += to_write;
            res = .{ .status = .bytes, .n = to_write };
            should_wake = true;
            became_full = (p.count == PIPE_BUF_SIZE);
        }
    }
    if (became_full) {
        epoll.clearEdgeForObject(.PIPE_WRITE, idx, linux_uapi.EPOLLOUT);
    }
    if (should_wake) {
        task.wakePipeWaiters(idx);
        task.wakePollAndEpollWaiters();
    }
    return res;
}
