// Clean-sheet reference-counted io_uring core ring pool, SQ/CQ lockless poll,
// fixed buffer/file tables, and /proc/uring telemetry.
const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const spinlock = @import("../sync/spinlock.zig");
const pmm = @import("../mm/pmm.zig");
const vmm = @import("../mm/vmm.zig");
const vfs = @import("../fs/vfs.zig");

pub const MAX_RINGS: usize = 16;
pub const MAX_SQ_ENTRIES: u32 = 64;
pub const MAX_CQ_ENTRIES: u32 = 128;
pub const MAX_REG_BUFFERS: usize = 16;
pub const MAX_REG_FILES: usize = 32;
pub const MAX_PENDING_POLLS: usize = 16;

// Single-page combined SQ/CQ ring layout (4096 bytes)
pub const RING_OFF_SQ_HEAD: u32 = 0;
pub const RING_OFF_SQ_TAIL: u32 = 4;
pub const RING_OFF_SQ_MASK: u32 = 8;
pub const RING_OFF_SQ_ENTRIES: u32 = 12;
pub const RING_OFF_SQ_FLAGS: u32 = 16;
pub const RING_OFF_SQ_DROPPED: u32 = 20;

pub const RING_OFF_CQ_HEAD: u32 = 24;
pub const RING_OFF_CQ_TAIL: u32 = 28;
pub const RING_OFF_CQ_MASK: u32 = 32;
pub const RING_OFF_CQ_ENTRIES: u32 = 36;
pub const RING_OFF_CQ_OVERFLOW: u32 = 40;
pub const RING_OFF_CQ_FLAGS: u32 = 44;

pub const RING_OFF_SQ_ARRAY: u32 = 64;
pub const RING_OFF_CQES: u32 = 320;

comptime {
    std.debug.assert(RING_OFF_SQ_ARRAY + MAX_SQ_ENTRIES * @sizeOf(u32) == RING_OFF_CQES);
    std.debug.assert(RING_OFF_CQES + MAX_CQ_ENTRIES * @sizeOf(linux.IoUringCqe) <= vmm.PAGE_SIZE);
    std.debug.assert(MAX_SQ_ENTRIES * @sizeOf(linux.IoUringSqe) == vmm.PAGE_SIZE);
}

pub const FixedBuffer = struct {
    addr: usize = 0,
    len: usize = 0,
    in_use: bool = false,
};

pub const PendingPoll = struct {
    active: bool = false,
    fd: i32 = -1,
    mask: u32 = 0,
    user_data: u64 = 0,
};

pub const IoUringInstance = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    rings_phys: usize = 0,
    sqes_phys: usize = 0,
    rings_ptr_atomic: std.atomic.Value(usize) = .init(0),
    sqes_ptr: ?[*]u8 = null,
    owns_pmm_pages: bool = false,
    reg_buffers: [MAX_REG_BUFFERS]FixedBuffer = @splat(.{}),
    reg_buf_count: usize = 0,
    reg_files: [MAX_REG_FILES]i32 = @splat(-1),
    reg_file_count: usize = 0,
    polls: [MAX_PENDING_POLLS]PendingPoll = @splat(.{}),
};

var uring_lock: spinlock.IrqSpinLock = .init(.uring);
var rings: [MAX_RINGS]IoUringInstance = @splat(.{});

var stat_rings_created: std.atomic.Value(u64) = .init(0);
var stat_rings_active: std.atomic.Value(u64) = .init(0);
var stat_total_submitted: std.atomic.Value(u64) = .init(0);
var stat_total_completed: std.atomic.Value(u64) = .init(0);
var stat_poll_completed: std.atomic.Value(u64) = .init(0);
var stat_fixed_buf_ops: std.atomic.Value(u64) = .init(0);
var stat_cq_overflows: std.atomic.Value(u64) = .init(0);

inline fn regPtr(base: usize, offset: u32) *u32 {
    return @as(*u32, @ptrFromInt(base + offset));
}

inline fn cqePtr(base: usize, slot: u32) *linux.IoUringCqe {
    return @as(*linux.IoUringCqe, @ptrFromInt(base + RING_OFF_CQES + slot * @sizeOf(linux.IoUringCqe)));
}

inline fn sqePtr(base: [*]u8, slot: u32) *const linux.IoUringSqe {
    const addr = @intFromPtr(base) + @as(usize, slot) * @sizeOf(linux.IoUringSqe);
    return @as(*const linux.IoUringSqe, @ptrFromInt(addr));
}

pub fn init() void {
    const guard = uring_lock.acquire();
    defer guard.release();
    for (&rings) |*r| {
        r.* = .{};
    }
    stat_rings_created.store(0, .seq_cst);
    stat_rings_active.store(0, .seq_cst);
    stat_total_submitted.store(0, .seq_cst);
    stat_total_completed.store(0, .seq_cst);
    stat_poll_completed.store(0, .seq_cst);
    stat_fixed_buf_ops.store(0, .seq_cst);
    stat_cq_overflows.store(0, .seq_cst);
}

fn roundUpPow2Entries(entries: u32) Errno!u32 {
    if (entries == 0 or entries > MAX_SQ_ENTRIES) return Errno.EINVAL;
    var n: u32 = 1;
    while (n < entries) : (n <<= 1) {}
    if (n > MAX_SQ_ENTRIES) return Errno.EINVAL;
    return n;
}

fn populateRingHeader(rings_base: usize, sq_entries: u32, cq_entries: u32) linux.IoUringParams {
    const sq_mask = sq_entries - 1;
    const cq_mask = cq_entries - 1;
    regPtr(rings_base, RING_OFF_SQ_HEAD).* = 0;
    regPtr(rings_base, RING_OFF_SQ_TAIL).* = 0;
    regPtr(rings_base, RING_OFF_SQ_MASK).* = sq_mask;
    regPtr(rings_base, RING_OFF_SQ_ENTRIES).* = sq_entries;
    regPtr(rings_base, RING_OFF_SQ_FLAGS).* = 0;
    regPtr(rings_base, RING_OFF_SQ_DROPPED).* = 0;

    regPtr(rings_base, RING_OFF_CQ_HEAD).* = 0;
    regPtr(rings_base, RING_OFF_CQ_TAIL).* = 0;
    regPtr(rings_base, RING_OFF_CQ_MASK).* = cq_mask;
    regPtr(rings_base, RING_OFF_CQ_ENTRIES).* = cq_entries;
    regPtr(rings_base, RING_OFF_CQ_OVERFLOW).* = 0;
    regPtr(rings_base, RING_OFF_CQ_FLAGS).* = 0;

    return .{
        .sq_entries = sq_entries,
        .cq_entries = cq_entries,
        .flags = 0,
        .sq_thread_cpu = 0,
        .sq_thread_idle = 0,
        .features = linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP | linux.IORING_FEAT_RW_CUR_POS,
        .wq_fd = 0,
        .resv = @splat(0),
        .sq_off = .{
            .head = RING_OFF_SQ_HEAD,
            .tail = RING_OFF_SQ_TAIL,
            .ring_mask = RING_OFF_SQ_MASK,
            .ring_entries = RING_OFF_SQ_ENTRIES,
            .flags = RING_OFF_SQ_FLAGS,
            .dropped = RING_OFF_SQ_DROPPED,
            .array = RING_OFF_SQ_ARRAY,
        },
        .cq_off = .{
            .head = RING_OFF_CQ_HEAD,
            .tail = RING_OFF_CQ_TAIL,
            .ring_mask = RING_OFF_CQ_MASK,
            .ring_entries = RING_OFF_CQ_ENTRIES,
            .overflow = RING_OFF_CQ_OVERFLOW,
            .cqes = RING_OFF_CQES,
            .flags = RING_OFF_CQ_FLAGS,
        },
    };
}

pub const CreateResult = struct {
    idx: usize,
    params: linux.IoUringParams,
};

pub fn create(entries: u32) Errno!CreateResult {
    if (comptime builtin.os.tag != .freestanding) return Errno.ENOSYS;
    const sq_n = try roundUpPow2Entries(entries);
    const cq_n = sq_n * 2;

    const r_phys = pmm.allocZeroedPage() orelse return Errno.ENOMEM;
    const s_phys = pmm.allocZeroedPage() orelse {
        pmm.decRef(r_phys);
        return Errno.ENOMEM;
    };

    const r_virt = vmm.physToKernelVirt(r_phys);
    const s_virt = vmm.physToKernelVirt(s_phys);
    const params = populateRingHeader(r_virt, sq_n, cq_n);

    const guard = uring_lock.acquire();
    defer guard.release();
    for (&rings, 0..) |*slot, i| {
        if (!slot.in_use) {
            slot.* = .{
                .in_use = true,
                .ref_count = 1,
                .sq_entries = sq_n,
                .cq_entries = cq_n,
                .rings_phys = r_phys,
                .sqes_phys = s_phys,
                .rings_ptr_atomic = .init(r_virt),
                .sqes_ptr = @as([*]u8, @ptrFromInt(s_virt)),
                .owns_pmm_pages = true,
            };
            _ = stat_rings_created.fetchAdd(1, .monotonic);
            _ = stat_rings_active.fetchAdd(1, .monotonic);
            return .{ .idx = i, .params = params };
        }
    }

    pmm.decRef(s_phys);
    pmm.decRef(r_phys);
    return Errno.EMFILE;
}

pub fn createHostRing(entries: u32, rings_page: *[vmm.PAGE_SIZE]u8, sqes_page: *[vmm.PAGE_SIZE]u8) Errno!CreateResult {
    const sq_n = try roundUpPow2Entries(entries);
    const cq_n = sq_n * 2;
    @memset(rings_page, 0);
    @memset(sqes_page, 0);
    const r_addr = @intFromPtr(rings_page);
    const params = populateRingHeader(r_addr, sq_n, cq_n);

    const guard = uring_lock.acquire();
    defer guard.release();
    for (&rings, 0..) |*slot, i| {
        if (!slot.in_use) {
            slot.* = .{
                .in_use = true,
                .ref_count = 1,
                .sq_entries = sq_n,
                .cq_entries = cq_n,
                .rings_phys = r_addr,
                .sqes_phys = @intFromPtr(sqes_page),
                .rings_ptr_atomic = .init(r_addr),
                .sqes_ptr = sqes_page,
                .owns_pmm_pages = false,
            };
            _ = stat_rings_created.fetchAdd(1, .monotonic);
            _ = stat_rings_active.fetchAdd(1, .monotonic);
            return .{ .idx = i, .params = params };
        }
    }
    return Errno.EMFILE;
}

pub fn retain(idx: usize) void {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx < MAX_RINGS and rings[idx].in_use) {
        rings[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) void {
    var free_r: usize = 0;
    var free_s: usize = 0;
    var owns = false;
    {
        const guard = uring_lock.acquire();
        defer guard.release();
        if (idx >= MAX_RINGS or !rings[idx].in_use or rings[idx].ref_count == 0) return;
        rings[idx].ref_count -= 1;
        if (rings[idx].ref_count == 0) {
            free_r = rings[idx].rings_phys;
            free_s = rings[idx].sqes_phys;
            owns = rings[idx].owns_pmm_pages;
            rings[idx].rings_ptr_atomic.store(0, .release);
            rings[idx] = .{};
            _ = stat_rings_active.fetchSub(1, .monotonic);
        }
    }
    if (owns) {
        if (comptime builtin.os.tag == .freestanding) {
            if (free_s != 0) pmm.decRef(free_s);
            if (free_r != 0) pmm.decRef(free_r);
        }
    }
}

pub fn getMmapPhysPage(idx: usize, offset: u64) Errno!usize {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    return switch (offset) {
        linux.IORING_OFF_SQ_RING, linux.IORING_OFF_CQ_RING => rings[idx].rings_phys,
        linux.IORING_OFF_SQES => rings[idx].sqes_phys,
        else => Errno.EINVAL,
    };
}

pub fn popSqe(idx: usize) ?linux.IoUringSqe {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return null;
    const rbase = rings[idx].rings_ptr_atomic.load(.acquire);
    const sbase = rings[idx].sqes_ptr orelse return null;
    if (rbase == 0) return null;

    const head = regPtr(rbase, RING_OFF_SQ_HEAD).*;
    const tail = @atomicLoad(u32, regPtr(rbase, RING_OFF_SQ_TAIL), .acquire);
    if (head == tail) return null;

    const mask = rings[idx].sq_entries - 1;
    const ring_slot = head & mask;
    const sqe_idx = regPtr(rbase, RING_OFF_SQ_ARRAY + ring_slot * @sizeOf(u32)).*;
    @atomicStore(u32, regPtr(rbase, RING_OFF_SQ_HEAD), head +% 1, .release);

    if (sqe_idx >= rings[idx].sq_entries) {
        _ = @atomicRmw(u32, regPtr(rbase, RING_OFF_SQ_DROPPED), .Add, 1, .monotonic);
        return null;
    }

    _ = stat_total_submitted.fetchAdd(1, .monotonic);
    return sqePtr(sbase, sqe_idx).*;
}

pub fn pushCqe(idx: usize, user_data: u64, res: i32, flags: u32) void {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return;
    const rbase = rings[idx].rings_ptr_atomic.load(.acquire);
    if (rbase == 0) return;

    const head = @atomicLoad(u32, regPtr(rbase, RING_OFF_CQ_HEAD), .acquire);
    const tail = regPtr(rbase, RING_OFF_CQ_TAIL).*;
    if ((tail -% head) >= rings[idx].cq_entries) {
        _ = @atomicRmw(u32, regPtr(rbase, RING_OFF_CQ_OVERFLOW), .Add, 1, .monotonic);
        _ = stat_cq_overflows.fetchAdd(1, .monotonic);
        return;
    }

    const mask = rings[idx].cq_entries - 1;
    cqePtr(rbase, tail & mask).* = .{
        .user_data = user_data,
        .res = res,
        .flags = flags,
    };
    @atomicStore(u32, regPtr(rbase, RING_OFF_CQ_TAIL), tail +% 1, .release);
    _ = stat_total_completed.fetchAdd(1, .monotonic);
}

pub fn cqAvailable(idx: usize) u32 {
    if (idx >= MAX_RINGS) return 0;
    const rbase = rings[idx].rings_ptr_atomic.load(.acquire);
    if (rbase == 0) return 0;
    const head = @atomicLoad(u32, regPtr(rbase, RING_OFF_CQ_HEAD), .acquire);
    const tail = @atomicLoad(u32, regPtr(rbase, RING_OFF_CQ_TAIL), .acquire);
    return tail -% head;
}

/// Lock-free readiness query safe to invoke while epoll holds epoll_lock (rank 50).
pub fn pollMask(idx: usize) u32 {
    if (cqAvailable(idx) > 0) {
        return linux.EPOLLIN | 0x0040; // EPOLLIN | EPOLLRDNORM
    }
    return 0;
}

pub fn registerBuffers(idx: usize, iovs: []const vfs.LinuxIovec) Errno!void {
    if (iovs.len > MAX_REG_BUFFERS) return Errno.EINVAL;
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    rings[idx].reg_buffers = @splat(.{});
    for (iovs, 0..) |iov, i| {
        rings[idx].reg_buffers[i] = .{
            .addr = iov.iov_base,
            .len = iov.iov_len,
            .in_use = true,
        };
    }
    rings[idx].reg_buf_count = iovs.len;
}

pub fn unregisterBuffers(idx: usize) Errno!void {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    rings[idx].reg_buffers = @splat(.{});
    rings[idx].reg_buf_count = 0;
}

pub fn lookupFixedBuffer(idx: usize, buf_index: u16, addr: usize, len: usize) Errno!FixedBuffer {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    if (buf_index >= rings[idx].reg_buf_count) return Errno.EINVAL;
    const fb = rings[idx].reg_buffers[buf_index];
    if (!fb.in_use or addr < fb.addr) return Errno.EFAULT;
    const off = addr - fb.addr;
    if (off > fb.len or len > fb.len - off) return Errno.EFAULT;
    _ = stat_fixed_buf_ops.fetchAdd(1, .monotonic);
    return fb;
}

pub fn registerFiles(idx: usize, fds: []const i32) Errno!void {
    if (fds.len > MAX_REG_FILES) return Errno.EINVAL;
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    rings[idx].reg_files = @splat(-1);
    for (fds, 0..) |fd, i| {
        rings[idx].reg_files[i] = fd;
    }
    rings[idx].reg_file_count = fds.len;
}

pub fn unregisterFiles(idx: usize) Errno!void {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    rings[idx].reg_files = @splat(-1);
    rings[idx].reg_file_count = 0;
}

pub fn lookupFixedFile(idx: usize, file_index: i32) Errno!usize {
    if (file_index < 0) return Errno.EBADF;
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    const u_idx: usize = @intCast(file_index);
    if (u_idx >= rings[idx].reg_file_count) return Errno.EBADF;
    const real_fd = rings[idx].reg_files[u_idx];
    if (real_fd < 0) return Errno.EBADF;
    return @intCast(real_fd);
}

pub fn addPendingPoll(idx: usize, fd: i32, mask: u32, user_data: u64) Errno!void {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return Errno.EBADF;
    for (&rings[idx].polls) |*p| {
        if (!p.active) {
            p.* = .{
                .active = true,
                .fd = fd,
                .mask = mask,
                .user_data = user_data,
            };
            return;
        }
    }
    return Errno.ENOSPC;
}

pub fn takePendingPolls(idx: usize, out: *[MAX_PENDING_POLLS]PendingPoll) usize {
    const guard = uring_lock.acquire();
    defer guard.release();
    if (idx >= MAX_RINGS or !rings[idx].in_use) return 0;
    var count: usize = 0;
    for (&rings[idx].polls) |*p| {
        if (p.active) {
            out[count] = p.*;
            p.* = .{};
            count += 1;
        }
    }
    return count;
}

pub fn recordPollCompletion() void {
    _ = stat_poll_completed.fetchAdd(1, .monotonic);
}

pub fn formatProcUring(buf: []u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "rings_created: {d}\n" ++
            "rings_active: {d}\n" ++
            "total_submitted: {d}\n" ++
            "total_completed: {d}\n" ++
            "poll_completed: {d}\n" ++
            "fixed_buf_ops: {d}\n" ++
            "cq_overflows: {d}\n",
        .{
            stat_rings_created.load(.acquire),
            stat_rings_active.load(.acquire),
            stat_total_submitted.load(.acquire),
            stat_total_completed.load(.acquire),
            stat_poll_completed.load(.acquire),
            stat_fixed_buf_ops.load(.acquire),
            stat_cq_overflows.load(.acquire),
        },
    ) catch "rings_created: 0\n";
}
