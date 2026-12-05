// Polymorphic FileOps, VfsOps, IoStatus, and MountTable VTables (acyclic Layer 2).
const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const LinuxStat = @import("../uapi/linux.zig").LinuxStat;

pub const WaitReason = enum(u8) {
    none = 0,
    pipe_read,
    pipe_write,
    tty,
    sock_read,
    sock_accept,
    epoll,
    eventfd_read,
    eventfd_write,
    timerfd,
    signalfd,
    poll,
    pty_master_read,
    pty_slave_read,
};

pub fn defaultPollRw(_: *const anyopaque, _: u64, _: u64) u32 {
    return 0x0001 | 0x0004;
}

pub const IoStatus = union(enum) {
    bytes: usize,
    eof: void,
    would_block: WaitReason,
    broken_pipe: void,
    err: Errno,
};

pub const FileOps = struct {
    read: *const fn (fd_ctx: *anyopaque, dst: []u8, allow_block: bool) IoStatus,
    write: *const fn (fd_ctx: *anyopaque, src: []const u8, allow_block: bool) IoStatus,
    pread: *const fn (fd_ctx: *const anyopaque, dst: []u8, offset: usize) IoStatus,
    lseek: *const fn (fd_ctx: *anyopaque, offset: i64, whence: u32) Errno!usize,
    stat: *const fn (fd_ctx: *const anyopaque, out: *LinuxStat) Errno!void,
    getdents: *const fn (fd_ctx: *anyopaque, out: []u8) Errno!usize,
    ioctl: *const fn (fd_ctx: *anyopaque, req: usize, arg: usize) Errno!usize,
    retain: *const fn (fd_ctx: *const anyopaque) void,
    close: *const fn (fd_ctx: *anyopaque) ?usize,
    poll: *const fn (fd_ctx: *const anyopaque, pending_signals: u64, now_ticks: u64) u32 = defaultPollRw,
};

pub const VfsOps = struct {
    name: []const u8,
    lookup: *const fn (ctx: ?*anyopaque, rel_path: []const u8) ?usize,
    create: *const fn (ctx: ?*anyopaque, rel_path: []const u8, mode: u32) Errno!usize,
    unlink: *const fn (ctx: ?*anyopaque, rel_path: []const u8, remove_dir: bool) Errno!void,
    stat: *const fn (ctx: ?*anyopaque, node_idx: usize, out: *LinuxStat) Errno!void,
    truncate: *const fn (ctx: ?*anyopaque, node_idx: usize) Errno!void,
    readdir: *const fn (ctx: ?*anyopaque, node_idx: usize, cursor: *usize, out: []u8) Errno!usize,
    sync: *const fn (ctx: ?*anyopaque) Errno!void,
    unmount: *const fn (ctx: ?*anyopaque) Errno!void,
};

pub const MountEntry = struct {
    prefix_buf: [64]u8 = @splat(0),
    prefix_len: usize = 0,
    fstype_buf: [16]u8 = @splat(0),
    fstype_len: usize = 0,
    ops: *const VfsOps,
    ctx: ?*anyopaque = null,

    pub fn prefix(self: *const MountEntry) []const u8 {
        return self.prefix_buf[0..self.prefix_len];
    }

    pub fn fstype(self: *const MountEntry) []const u8 {
        return self.fstype_buf[0..self.fstype_len];
    }
};

pub const ResolvedMount = struct {
    entry: *const MountEntry,
    rel_path: []const u8,
};

fn trimSlashes(raw: []const u8) []const u8 {
    var p = raw;
    while (p.len > 0 and p[0] == '/') {
        p = p[1..];
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    if (std.mem.eql(u8, p, ".")) return "";
    return p;
}

pub const MountTable = struct {
    entries: std.ArrayListUnmanaged(MountEntry) = .empty,

    pub fn deinit(self: *MountTable, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.entries = .empty;
    }

    pub fn mount(
        self: *MountTable,
        allocator: std.mem.Allocator,
        norm_prefix: []const u8,
        fstype: []const u8,
        vfs_ops: *const VfsOps,
        ctx: ?*anyopaque,
    ) Errno!void {
        const clean_prefix = trimSlashes(norm_prefix);
        if (clean_prefix.len > 64 or fstype.len == 0 or fstype.len > 16) {
            return Errno.EINVAL;
        }
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.prefix(), clean_prefix)) {
                return Errno.EBUSY;
            }
        }
        var entry = MountEntry{
            .prefix_len = clean_prefix.len,
            .fstype_len = fstype.len,
            .ops = vfs_ops,
            .ctx = ctx,
        };
        if (clean_prefix.len > 0) {
            @memcpy(entry.prefix_buf[0..clean_prefix.len], clean_prefix);
        }
        @memcpy(entry.fstype_buf[0..fstype.len], fstype);
        self.entries.append(allocator, entry) catch return Errno.ENOMEM;
    }

    pub fn unmount(self: *MountTable, norm_prefix: []const u8) Errno!void {
        const clean_prefix = trimSlashes(norm_prefix);
        if (clean_prefix.len == 0) return Errno.EBUSY;
        for (self.entries.items, 0..) |*e, idx| {
            if (std.mem.eql(u8, e.prefix(), clean_prefix)) {
                _ = self.entries.orderedRemove(idx);
                return;
            }
        }
        return Errno.EINVAL;
    }

    pub fn resolveMount(self: *const MountTable, norm_path: []const u8) ?ResolvedMount {
        const clean_path = trimSlashes(norm_path);
        var best_entry: ?*const MountEntry = null;
        var best_len: isize = -1;
        var best_rel: []const u8 = clean_path;

        for (self.entries.items) |*e| {
            const p = e.prefix();
            if (p.len == 0) {
                if (best_len < 0) {
                    best_entry = e;
                    best_len = 0;
                    best_rel = clean_path;
                }
            } else if (std.mem.eql(u8, clean_path, p)) {
                const plen: isize = @intCast(p.len);
                if (plen > best_len) {
                    best_entry = e;
                    best_len = plen;
                    best_rel = "";
                }
            } else if (clean_path.len > p.len and
                clean_path[p.len] == '/' and
                std.mem.startsWith(u8, clean_path, p))
            {
                const plen: isize = @intCast(p.len);
                if (plen > best_len) {
                    best_entry = e;
                    best_len = plen;
                    best_rel = clean_path[p.len + 1 ..];
                }
            }
        }

        if (best_entry) |entry| {
            return .{
                .entry = entry,
                .rel_path = best_rel,
            };
        }
        return null;
    }

    pub fn listMounts(self: *const MountTable) []const MountEntry {
        return self.entries.items;
    }
};
