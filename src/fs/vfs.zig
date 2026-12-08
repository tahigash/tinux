const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const heap = @import("../mm/heap.zig");
const spinlock = @import("../sync/spinlock.zig");
const linux_uapi = @import("../uapi/linux.zig");
pub const ops = @import("ops.zig");
const clock = @import("../drivers/clock.zig");

var vfs_lock: spinlock.IrqSpinLock = .init(.vfs);

pub const MAX_OPEN_FILES: usize = 128;
pub const MAX_PATH_LEN: usize = 128;
pub const MAX_FILE_SIZE: usize = 64 * 1024 * 1024; // 64 MiB dynamic ceiling
pub const INITIAL_RW_CAP: usize = 4096;

pub const S_IFMT: u32 = 0o170000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFBLK: u32 = 0o060000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFIFO: u32 = 0o010000;
pub const S_IFLNK: u32 = 0o120000;
pub const S_IFSOCK: u32 = 0o140000;

pub const O_RDONLY: u32 = 0o0;
pub const O_WRONLY: u32 = 0o1;
pub const O_RDWR: u32 = 0o2;
pub const O_CREAT: u32 = 0o100;
pub const O_EXCL: u32 = 0o200;
pub const O_TRUNC: u32 = 0o1000;
pub const O_APPEND: u32 = 0o2000;
pub const O_NONBLOCK: u32 = 0o4000;
pub const O_DIRECTORY: u32 = 0o200000;
pub const O_CLOEXEC: u32 = 0o2000000;

pub const AT_FDCWD: isize = -100;
pub const AT_REMOVEDIR: usize = 0x200;

pub const DT_UNKNOWN: u8 = 0;
pub const DT_FIFO: u8 = 1;
pub const DT_CHR: u8 = 2;
pub const DT_DIR: u8 = 4;
pub const DT_BLK: u8 = 6;
pub const DT_REG: u8 = 8;
pub const DT_LNK: u8 = 10;
pub const DT_SOCK: u8 = 12;

pub fn modeToDtype(mode: u32) u8 {
    return switch (mode & S_IFMT) {
        S_IFDIR => DT_DIR,
        S_IFCHR => DT_CHR,
        S_IFBLK => DT_BLK,
        S_IFREG => DT_REG,
        S_IFIFO => DT_FIFO,
        S_IFLNK => DT_LNK,
        S_IFSOCK => DT_SOCK,
        else => DT_REG,
    };
}

pub const LinuxStat = linux_uapi.LinuxStat;
pub const LinuxIovec = linux_uapi.LinuxIovec;

pub const FdKind = enum(u8) {
    UNUSED = 0,
    CONSOLE_IN = 1,
    CONSOLE_OUT = 2,
    CONSOLE_ERR = 3,
    VFS_FILE = 4,
    PIPE_READ = 5,
    PIPE_WRITE = 6,
    EPOLL = 7,
    BLKDEV = 8,
    SOCKET = 9,
    EVENTFD = 10,
    TIMERFD = 11,
    SIGNALFD = 12,
    EXT2_FILE = 13,
    VIRTIOFS_FILE = 14,
    IO_URING = 15,
    PTY_MASTER = 16,
    PTY_SLAVE = 17,
};

pub const FdEntry = struct {
    kind: FdKind = .UNUSED,
    node_idx: usize = 0,
    sock_idx: usize = 0,
    offset: usize = 0,
    flags: u32 = 0,
    cloexec: bool = false,
    ops: ?*const ops.FileOps = null,
};

pub const VfsNode = struct {
    in_use: bool = false,
    name_buf: [MAX_PATH_LEN]u8 = @splat(0),
    name_len: usize = 0,
    mode: u32 = 0,
    static_data: []const u8 = "",
    rw_data: std.ArrayListUnmanaged(u8) = .empty,
    size: usize = 0,
    file_ops: ?*const ops.FileOps = null,

    pub fn name(self: *const VfsNode) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn slice(self: *const VfsNode) []const u8 {
        if (self.rw_data.capacity > 0) {
            return self.rw_data.items[0..self.size];
        }
        return self.static_data[0..self.size];
    }

    pub fn reset(self: *VfsNode, allocator: std.mem.Allocator) void {
        self.rw_data.deinit(allocator);
        self.rw_data = .empty;
        self.in_use = false;
        self.mode = 0;
        self.static_data = "";
        self.size = 0;
        self.file_ops = null;
        self.name_len = 0;
        @memset(&self.name_buf, 0);
    }

    pub fn isDir(self: *const VfsNode) bool {
        return (self.mode & S_IFMT) == S_IFDIR;
    }

    pub fn isCharDev(self: *const VfsNode) bool {
        return (self.mode & S_IFMT) == S_IFCHR;
    }

    pub fn isBlockDev(self: *const VfsNode) bool {
        return (self.mode & S_IFMT) == S_IFBLK;
    }

    pub fn isSymlink(self: *const VfsNode) bool {
        return (self.mode & S_IFMT) == S_IFLNK;
    }
};

pub fn normalizePath(raw_path: []const u8) []const u8 {
    var p = raw_path;
    while (p.len > 0 and (p[0] == '/' or (p.len >= 2 and p[0] == '.' and p[1] == '/'))) {
        if (p[0] == '/') {
            p = p[1..];
        } else {
            p = p[2..];
        }
    }
    while (p.len > 0 and p[p.len - 1] == '/') {
        p = p[0 .. p.len - 1];
    }
    return p;
}

pub fn resolveTaskPath(cwd_path: []const u8, raw_path: []const u8, out_buf: *[MAX_PATH_LEN]u8) []const u8 {
    const is_abs = raw_path.len > 0 and raw_path[0] == '/';
    var temp_buf: [MAX_PATH_LEN]u8 = undefined;
    var len: usize = 0;

    if (!is_abs) {
        const norm_cwd = normalizePath(cwd_path);
        if (norm_cwd.len > 0) {
            @memcpy(temp_buf[0..norm_cwd.len], norm_cwd);
            temp_buf[norm_cwd.len] = '/';
            len = norm_cwd.len + 1;
        }
    }

    const norm_raw = normalizePath(raw_path);
    if (len + norm_raw.len > MAX_PATH_LEN) {
        return "";
    }
    @memcpy(temp_buf[len .. len + norm_raw.len], norm_raw);
    len += norm_raw.len;

    // Split components and resolve . and ..
    var segs: [16][]const u8 = undefined;
    var seg_count: usize = 0;

    var it = std.mem.splitScalar(u8, temp_buf[0..len], '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) {
            continue;
        } else if (std.mem.eql(u8, part, "..")) {
            if (seg_count > 0) seg_count -= 1;
        } else {
            if (seg_count < segs.len) {
                segs[seg_count] = part;
                seg_count += 1;
            }
        }
    }

    var out_pos: usize = 0;
    for (segs[0..seg_count], 0..) |s, i| {
        if (i > 0) {
            out_buf[out_pos] = '/';
            out_pos += 1;
        }
        @memcpy(out_buf[out_pos .. out_pos + s.len], s);
        out_pos += s.len;
    }
    return out_buf[0..out_pos];
}

pub fn isDirectChild(dir_path: []const u8, node_path: []const u8) ?[]const u8 {
    const norm_dir = normalizePath(dir_path);
    const is_root = norm_dir.len == 0 or std.mem.eql(u8, norm_dir, ".");
    if (is_root) {
        if (node_path.len > 0 and !std.mem.eql(u8, node_path, ".") and std.mem.findScalar(u8, node_path, '/') == null) {
            return node_path;
        }
        return null;
    }
    if (std.mem.startsWith(u8, node_path, norm_dir) and
        node_path.len > norm_dir.len and
        node_path[norm_dir.len] == '/')
    {
        const sub = node_path[norm_dir.len + 1 ..];
        if (sub.len > 0 and std.mem.findScalar(u8, sub, '/') == null) {
            return sub;
        }
    }
    return null;
}

pub const VfsTable = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(VfsNode) = .empty,
    mounts: ops.MountTable = .{},

    pub fn init(allocator: std.mem.Allocator) VfsTable {
        return .{
            .allocator = allocator,
            .nodes = .empty,
            .mounts = .{},
        };
    }

    pub fn deinit(self: *VfsTable) void {
        for (self.nodes.items) |*n| {
            n.rw_data.deinit(self.allocator);
        }
        self.nodes.deinit(self.allocator);
        self.nodes = .empty;
        self.mounts.deinit(self.allocator);
    }

    pub fn seedDefaults(self: *VfsTable) void {
        // Standard root directories
        _ = self.registerNodeInternal("", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("bin", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("etc", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("dev", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("proc", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("tmp", S_IFDIR | 0o777, "");
        _ = self.registerNodeInternal("mnt", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("lib", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("usr", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("usr/lib", S_IFDIR | 0o755, "");

        // Register /dev/tty, /dev/console, /dev/null, /dev/zero, /dev/urandom, /dev/random, /dev/ptmx, /dev/pts, /dev/vda, and /sys
        _ = self.registerNodeInternal("dev/pts", S_IFDIR | 0o755, "");
        _ = self.registerNodeInternal("dev/ptmx", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/tty", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/console", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/null", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/zero", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/urandom", S_IFCHR | 0o666, "");
        _ = self.registerNodeInternal("dev/random", S_IFCHR | 0o666, "");
        _ = self.registerCharDevInternal("dev/ptp0", S_IFCHR | 0o666, &clock.PTP_OPS);
        _ = self.registerNodeInternal("dev/vda", S_IFBLK | 0o660, "");
        _ = self.registerNodeInternal("sys", S_IFDIR | 0o755, "");

        // Register /etc/resolv.conf and /etc/hosts for DNS and network resolution
        _ = self.registerNodeInternal("etc/resolv.conf", S_IFREG | 0o644, "nameserver 10.0.2.3\n");
        _ = self.registerNodeInternal("etc/hosts", S_IFREG | 0o644, "127.0.0.1\tlocalhost\n10.0.2.15\ttinux\n");

        // Register standard mount table entries
        self.mounts.mount(self.allocator, "", "rootfs", &RAMFS_VFS_OPS, null) catch {};
        self.mounts.mount(self.allocator, "proc", "proc", &PROCFS_VFS_OPS, null) catch {};
        self.mounts.mount(self.allocator, "dev", "devfs", &DEVFS_VFS_OPS, null) catch {};
        self.mounts.mount(self.allocator, "dev/pts", "devpts", &DEVFS_VFS_OPS, null) catch {};
        self.mounts.mount(self.allocator, "sys", "sysfs", &PROCFS_VFS_OPS, null) catch {};
    }

    pub fn nodeCount(self: *const VfsTable) usize {
        return self.nodes.items.len;
    }

    pub fn getNode(self: *VfsTable, idx: usize) *VfsNode {
        return &self.nodes.items[idx];
    }

    pub fn getNodeSlot(self: *const VfsTable, idx: usize) *const VfsNode {
        return &self.nodes.items[idx];
    }

    fn allocNodeSlot(self: *VfsTable) Errno!usize {
        for (self.nodes.items, 0..) |*n, idx| {
            if (!n.in_use) {
                n.* = .{};
                return idx;
            }
        }
        const idx = self.nodes.items.len;
        self.nodes.append(self.allocator, .{}) catch return Errno.ENOMEM;
        return idx;
    }

    fn registerNodeInternal(self: *VfsTable, norm_path: []const u8, mode: u32, data: []const u8) usize {
        if (self.lookupExact(norm_path)) |existing| {
            const node = &self.nodes.items[existing];
            node.mode = mode;
            node.rw_data.deinit(self.allocator);
            node.rw_data = .empty;
            node.static_data = data;
            node.size = data.len;
            node.file_ops = null;
            return existing;
        }

        const idx = self.allocNodeSlot() catch @panic("VFS: out of memory allocating node");
        const n = &self.nodes.items[idx];
        n.in_use = true;
        n.mode = mode;
        const cpy_len = @min(norm_path.len, MAX_PATH_LEN);
        @memcpy(n.name_buf[0..cpy_len], norm_path[0..cpy_len]);
        n.name_len = cpy_len;
        n.static_data = data;
        n.size = data.len;
        n.rw_data = .empty;
        n.file_ops = null;
        return idx;
    }

    fn registerCharDevInternal(self: *VfsTable, norm_path: []const u8, mode: u32, fops: *const ops.FileOps) usize {
        const idx = self.registerNodeInternal(norm_path, (mode & ~S_IFMT) | S_IFCHR, "");
        self.nodes.items[idx].file_ops = fops;
        return idx;
    }

    fn ensureParentDirs(self: *VfsTable, norm_path: []const u8) void {
        var i: usize = 0;
        while (i < norm_path.len) : (i += 1) {
            if (norm_path[i] == '/') {
                const parent = norm_path[0..i];
                if (parent.len > 0 and self.lookupExact(parent) == null) {
                    _ = self.registerNodeInternal(parent, S_IFDIR | 0o755, "");
                }
            }
        }
    }

    pub fn registerNode(self: *VfsTable, norm_path: []const u8, mode: u32, data: []const u8) usize {
        self.ensureParentDirs(norm_path);
        return self.registerNodeInternal(norm_path, mode, data);
    }

    pub fn registerCharDev(self: *VfsTable, norm_path: []const u8, mode: u32, fops: *const ops.FileOps) usize {
        self.ensureParentDirs(norm_path);
        return self.registerCharDevInternal(norm_path, mode, fops);
    }

    pub fn createNode(self: *VfsTable, norm_path: []const u8, mode: u32) Errno!usize {
        if (norm_path.len == 0 or norm_path.len > MAX_PATH_LEN) return Errno.EINVAL;
        if (self.lookupExact(norm_path) != null) {
            return Errno.EEXIST;
        }

        if (std.mem.findScalarLast(u8, norm_path, '/')) |slash_idx| {
            const parent_path = norm_path[0..slash_idx];
            const p_idx = self.lookupExact(parent_path) orelse return Errno.ENOENT;
            if (!self.nodes.items[p_idx].isDir()) return Errno.ENOTDIR;
        } else {
            const root_idx = self.lookupExact("") orelse return Errno.ENOENT;
            if (!self.nodes.items[root_idx].isDir()) return Errno.ENOTDIR;
        }

        const idx = try self.allocNodeSlot();
        const n = &self.nodes.items[idx];
        n.in_use = true;
        n.mode = mode;
        const cpy_len = @min(norm_path.len, MAX_PATH_LEN);
        @memcpy(n.name_buf[0..cpy_len], norm_path[0..cpy_len]);
        n.name_len = cpy_len;
        n.static_data = "";
        n.size = 0;
        n.rw_data = .empty;
        return idx;
    }

    pub fn truncateNode(self: *VfsTable, node_idx: usize) void {
        if (node_idx >= self.nodes.items.len or !self.nodes.items[node_idx].in_use) return;
        const n = &self.nodes.items[node_idx];
        n.size = 0;
        n.static_data = "";
        n.rw_data.deinit(self.allocator);
        n.rw_data = .empty;
    }

    pub fn truncateNodeTo(self: *VfsTable, node_idx: usize, new_size: usize) Errno!void {
        if (node_idx >= self.nodes.items.len or !self.nodes.items[node_idx].in_use) return Errno.EBADF;
        const n = &self.nodes.items[node_idx];
        if (n.isDir()) return Errno.EISDIR;
        if (new_size == 0) {
            self.truncateNode(node_idx);
            return;
        }
        if (new_size > MAX_FILE_SIZE) return Errno.ENOSPC;
        if (new_size <= n.size) {
            if (n.rw_data.capacity > 0) {
                const backing = n.rw_data.allocatedSlice();
                @memset(backing[new_size..n.size], 0);
                n.rw_data.items.len = new_size;
            }
            n.size = new_size;
            return;
        }

        const had_static = (n.rw_data.capacity == 0 and n.size > 0);
        if (n.rw_data.capacity == 0 or new_size > n.rw_data.capacity) {
            var new_cap: usize = @max(n.rw_data.capacity, INITIAL_RW_CAP);
            while (new_cap < new_size and new_cap < MAX_FILE_SIZE) {
                new_cap = @min(MAX_FILE_SIZE, new_cap *| 2);
            }
            if (new_cap < new_size) new_cap = new_size;

            n.rw_data.ensureTotalCapacityPrecise(self.allocator, new_cap) catch return Errno.ENOMEM;
            const backing = n.rw_data.allocatedSlice();
            if (had_static) {
                const copy_len = @min(n.size, n.static_data.len);
                @memcpy(backing[0..copy_len], n.static_data[0..copy_len]);
                n.rw_data.items.len = copy_len;
                n.static_data = "";
            }
            if (backing.len > n.rw_data.items.len) {
                @memset(backing[n.rw_data.items.len..], 0);
            }
        } else {
            const backing = n.rw_data.allocatedSlice();
            @memset(backing[n.size..new_size], 0);
        }
        n.size = new_size;
        n.rw_data.items.len = new_size;
    }

    pub fn createSymlinkNode(self: *VfsTable, link_path: []const u8, target: []const u8) Errno!usize {
        if (target.len == 0 or target.len > MAX_FILE_SIZE) return Errno.EINVAL;
        const idx = try self.createNode(link_path, S_IFLNK | 0o777);
        errdefer self.clearNodeSlot(idx);
        _ = try self.writeNode(idx, 0, target);
        return idx;
    }

    pub fn renameNode(self: *VfsTable, old_path: []const u8, new_path: []const u8, noreplace: bool) Errno!void {
        if (old_path.len == 0 or new_path.len == 0) return Errno.EINVAL;
        if (new_path.len > MAX_PATH_LEN) return Errno.ENAMETOOLONG;
        const old_idx = self.lookupExact(old_path) orelse return Errno.ENOENT;
        if (std.mem.eql(u8, old_path, new_path)) return;

        if (std.mem.findScalarLast(u8, new_path, '/')) |slash_idx| {
            const parent_path = new_path[0..slash_idx];
            const p_idx = self.lookupExact(parent_path) orelse return Errno.ENOENT;
            if (!self.nodes.items[p_idx].isDir()) return Errno.ENOTDIR;
        } else {
            const root_idx = self.lookupExact("") orelse return Errno.ENOENT;
            if (!self.nodes.items[root_idx].isDir()) return Errno.ENOTDIR;
        }

        const is_dir = self.nodes.items[old_idx].isDir();
        if (is_dir and new_path.len > old_path.len and new_path[old_path.len] == '/' and std.mem.startsWith(u8, new_path, old_path)) {
            return Errno.EINVAL;
        }

        if (is_dir) {
            for (self.nodes.items) |*cand| {
                if (!cand.in_use) continue;
                const cname = cand.name();
                if (cname.len > old_path.len and cname[old_path.len] == '/' and std.mem.startsWith(u8, cname, old_path)) {
                    const rel_len = cname.len - old_path.len;
                    if (new_path.len + rel_len > MAX_PATH_LEN) return Errno.ENAMETOOLONG;
                }
            }
        }

        if (self.lookupExact(new_path)) |new_idx| {
            if (noreplace) return Errno.EEXIST;
            if (old_idx == new_idx) return;
            const dst_is_dir = self.nodes.items[new_idx].isDir();
            if (is_dir and !dst_is_dir) return Errno.ENOTDIR;
            if (!is_dir and dst_is_dir) return Errno.EISDIR;
            if (dst_is_dir) {
                for (self.nodes.items) |*cand| {
                    if (cand.in_use and isDirectChild(new_path, cand.name()) != null) {
                        return Errno.ENOTEMPTY;
                    }
                }
            }
            self.nodes.items[new_idx].reset(self.allocator);
        }

        var old_copy: [MAX_PATH_LEN]u8 = undefined;
        @memcpy(old_copy[0..old_path.len], old_path);
        const old_prefix = old_copy[0..old_path.len];

        const old_node = &self.nodes.items[old_idx];
        @memset(&old_node.name_buf, 0);
        @memcpy(old_node.name_buf[0..new_path.len], new_path);
        old_node.name_len = new_path.len;

        if (is_dir) {
            for (self.nodes.items, 0..) |*cand, idx| {
                if (idx == old_idx or !cand.in_use) continue;
                const cname = cand.name();
                if (cname.len > old_prefix.len and cname[old_prefix.len] == '/' and std.mem.startsWith(u8, cname, old_prefix)) {
                    var updated: [MAX_PATH_LEN]u8 = @splat(0);
                    const tail = cname[old_prefix.len..];
                    @memcpy(updated[0..new_path.len], new_path);
                    @memcpy(updated[new_path.len .. new_path.len + tail.len], tail);
                    cand.name_buf = updated;
                    cand.name_len = new_path.len + tail.len;
                }
            }
        }
    }

    pub fn writeNode(self: *VfsTable, node_idx: usize, offset: usize, src: []const u8) Errno!usize {
        if (node_idx >= self.nodes.items.len or !self.nodes.items[node_idx].in_use) return Errno.EBADF;
        var node = &self.nodes.items[node_idx];
        if (node.isDir()) return Errno.EISDIR;
        if (src.len == 0) return 0;

        const end_pos = std.math.add(usize, offset, src.len) catch return Errno.ENOSPC;
        if (end_pos > MAX_FILE_SIZE) return Errno.ENOSPC;

        const had_static = (node.rw_data.capacity == 0 and node.size > 0);
        if (node.rw_data.capacity == 0 or end_pos > node.rw_data.capacity) {
            var new_cap: usize = @max(node.rw_data.capacity, INITIAL_RW_CAP);
            while (new_cap < end_pos and new_cap < MAX_FILE_SIZE) {
                new_cap = @min(MAX_FILE_SIZE, new_cap *| 2);
            }
            if (new_cap < end_pos) new_cap = end_pos;

            node.rw_data.ensureTotalCapacityPrecise(self.allocator, new_cap) catch return Errno.ENOMEM;
            const backing = node.rw_data.allocatedSlice();
            if (had_static) {
                const copy_len = @min(node.size, node.static_data.len);
                @memcpy(backing[0..copy_len], node.static_data[0..copy_len]);
                node.rw_data.items.len = copy_len;
                node.static_data = "";
            }
            if (backing.len > node.rw_data.items.len) {
                @memset(backing[node.rw_data.items.len..], 0);
            }
        }

        const backing = node.rw_data.allocatedSlice();
        if (offset > node.size) {
            @memset(backing[node.size..offset], 0);
        }
        @memcpy(backing[offset .. offset + src.len], src);
        if (end_pos > node.size) {
            node.size = end_pos;
            node.rw_data.items.len = end_pos;
        }
        return src.len;
    }

    pub fn unlinkNode(self: *VfsTable, norm_path: []const u8, remove_dir: bool) Errno!void {
        if (norm_path.len == 0) return Errno.EBUSY;
        const idx = self.lookupExact(norm_path) orelse return Errno.ENOENT;
        const node = &self.nodes.items[idx];
        if (node.isDir() and !remove_dir) {
            return Errno.EISDIR;
        }
        if (!node.isDir() and remove_dir) {
            return Errno.ENOTDIR;
        }
        if (node.isDir()) {
            for (self.nodes.items) |*cand| {
                if (cand.in_use and isDirectChild(norm_path, cand.name()) != null) {
                    return Errno.ENOTEMPTY;
                }
            }
        }
        node.reset(self.allocator);
    }

    pub fn lookupExact(self: *const VfsTable, norm_path: []const u8) ?usize {
        for (self.nodes.items, 0..) |*n, idx| {
            if (n.in_use and std.mem.eql(u8, n.name(), norm_path)) {
                return idx;
            }
        }
        return null;
    }

    pub fn lookup(self: *const VfsTable, raw_path: []const u8) ?usize {
        const norm = normalizePath(raw_path);
        if (self.lookupExact(norm)) |idx| {
            return idx;
        }

        // Musl dynamic linker reciprocal aliasing
        if (std.mem.eql(u8, norm, "lib/libc.musl-x86_64.so.1") or std.mem.eql(u8, norm, "libc.musl-x86_64.so.1")) {
            if (self.lookupExact("lib/ld-musl-x86_64.so.1")) |ld_idx| {
                return ld_idx;
            }
        } else if (std.mem.eql(u8, norm, "lib/ld-musl-x86_64.so.1") or std.mem.eql(u8, norm, "ld-musl-x86_64.so.1")) {
            if (self.lookupExact("lib/libc.musl-x86_64.so.1")) |libc_idx| {
                return libc_idx;
            }
        }

        // BusyBox multi-call applet fallback
        const applets = [_][]const u8{
            "bin/cat", "cat",
            "bin/sh", "sh",
            "bin/echo", "echo",
            "bin/grep", "grep",
            "bin/ls", "ls",
            "bin/mkdir", "mkdir",
            "bin/touch", "touch",
            "bin/rm", "rm",
            "bin/rmdir", "rmdir",
            "bin/sleep", "sleep",
            "bin/ps", "ps",
            "bin/kill", "kill",
            "bin/sync", "sync",
            "bin/mount", "mount",
            "bin/umount", "umount",
        };

        for (applets) |app| {
            if (std.mem.eql(u8, norm, app)) {
                if (self.lookupExact("bin/busybox")) |bb_idx| {
                    return bb_idx;
                }
            }
        }
        return null;
    }

    pub fn chmodNode(self: *VfsTable, idx: usize, mode: u32) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].in_use) return;
        const n = &self.nodes.items[idx];
        n.mode = (n.mode & S_IFMT) | (mode & 0o7777);
    }

    pub fn lookupFollowSymlinks(self: *const VfsTable, raw_path: []const u8, follow_leaf: bool) Errno!usize {
        var cur_buf: [MAX_PATH_LEN]u8 = undefined;
        const norm0 = normalizePath(raw_path);
        if (norm0.len == 0) {
            return self.lookupExact("") orelse Errno.ENOENT;
        }
        if (norm0.len > cur_buf.len) return Errno.ENAMETOOLONG;
        @memcpy(cur_buf[0..norm0.len], norm0);
        var cur_len: usize = norm0.len;

        var hops: usize = 0;
        while (true) {
            const cur_path = cur_buf[0..cur_len];
            var expanded_intermediate = false;

            var i: usize = 0;
            while (i < cur_len) : (i += 1) {
                if (cur_path[i] != '/') continue;
                const prefix = cur_path[0..i];
                if (self.lookupExact(prefix)) |p_idx| {
                    const p_node = &self.nodes.items[p_idx];
                    if (p_node.isSymlink()) {
                        if (hops >= 8) return Errno.ELOOP;
                        hops += 1;
                        const tgt = p_node.slice();
                        if (tgt.len == 0) return Errno.ENOENT;
                        const prefix_parent = if (std.mem.findScalarLast(u8, prefix, '/')) |s| prefix[0..s] else "";
                        var base_buf: [MAX_PATH_LEN]u8 = undefined;
                        const resolved_base = resolveTaskPath(prefix_parent, tgt, &base_buf);
                        const rest = cur_path[i + 1 ..];
                        if (resolved_base.len + 1 + rest.len > MAX_PATH_LEN) return Errno.ENAMETOOLONG;
                        var next_buf: [MAX_PATH_LEN]u8 = undefined;
                        const next_path = resolveTaskPath(resolved_base, rest, &next_buf);
                        @memcpy(cur_buf[0..next_path.len], next_path);
                        cur_len = next_path.len;
                        expanded_intermediate = true;
                        break;
                    } else if (!p_node.isDir()) {
                        return Errno.ENOTDIR;
                    }
                }
            }
            if (expanded_intermediate) continue;

            const leaf_idx = self.lookup(cur_path) orelse return Errno.ENOENT;
            if (!follow_leaf or !self.nodes.items[leaf_idx].isSymlink()) {
                return leaf_idx;
            }
            if (hops >= 8) return Errno.ELOOP;
            hops += 1;

            const tgt = self.nodes.items[leaf_idx].slice();
            if (tgt.len == 0) return Errno.ENOENT;
            const parent_dir = if (std.mem.findScalarLast(u8, cur_path, '/')) |s| cur_path[0..s] else "";
            var next_buf: [MAX_PATH_LEN]u8 = undefined;
            const next_path = resolveTaskPath(parent_dir, tgt, &next_buf);
            if (next_path.len == 0 and !std.mem.eql(u8, tgt, "/")) {
                // Target may be root "/" or oversized
                if (tgt.len > MAX_PATH_LEN) return Errno.ENAMETOOLONG;
            }
            @memcpy(cur_buf[0..next_path.len], next_path);
            cur_len = next_path.len;
            if (cur_len == 0) {
                return self.lookupExact("") orelse Errno.ENOENT;
            }
        }
    }

    pub fn clearNodeSlot(self: *VfsTable, idx: usize) void {
        if (idx >= self.nodes.items.len) return;
        self.nodes.items[idx].reset(self.allocator);
    }

    pub fn unmountChildNodes(self: *VfsTable, prefix: []const u8) void {
        const norm_prefix = normalizePath(prefix);
        for (self.nodes.items) |*n| {
            if (!n.in_use) continue;
            const name_slice = n.name();
            if (name_slice.len > norm_prefix.len and
                name_slice[norm_prefix.len] == '/' and
                std.mem.startsWith(u8, name_slice, norm_prefix))
            {
                n.reset(self.allocator);
            }
        }
    }

    pub fn fillStat(self: *const VfsTable, node_idx: usize, stat_out: *LinuxStat) void {
        if (node_idx >= self.nodes.items.len or !self.nodes.items[node_idx].in_use) {
            stat_out.* = .{};
            return;
        }
        const node = &self.nodes.items[node_idx];
        const rdev: u64 = blk: {
            if ((node.mode & S_IFMT) == S_IFBLK) break :blk (254 << 8) | 0;
            if ((node.mode & S_IFMT) == S_IFCHR) {
                if (std.mem.eql(u8, node.name(), "dev/null")) break :blk (1 << 8) | 3;
                if (std.mem.eql(u8, node.name(), "dev/zero")) break :blk (1 << 8) | 5;
                if (std.mem.eql(u8, node.name(), "dev/ptp0")) break :blk (249 << 8) | 0;
                break :blk 5;
            }
            break :blk 0;
        };
        stat_out.* = .{
            .st_dev = 1,
            .st_ino = @as(u64, node_idx + 1),
            .st_nlink = 1,
            .st_mode = node.mode,
            .st_uid = 0,
            .st_gid = 0,
            .__pad0 = 0,
            .st_rdev = rdev,
            .st_size = @as(i64, @intCast(node.size)),
            .st_blksize = 4096,
            .st_blocks = @as(i64, @intCast((node.size + 511) / 512)),
            .st_atime = 0,
            .st_atime_nsec = 0,
            .st_mtime = 0,
            .st_mtime_nsec = 0,
            .st_ctime = 0,
            .st_ctime_nsec = 0,
            .__unused = @splat(0),
        };
    }

    pub fn readDirEntries64(self: *const VfsTable, dir_node_idx: usize, cursor_inout: *usize, user_buf: []u8) Errno!usize {
        const total_nodes = self.nodes.items.len;
        if (dir_node_idx >= total_nodes or !self.nodes.items[dir_node_idx].in_use or !self.nodes.items[dir_node_idx].isDir()) {
            return Errno.ENOTDIR;
        }

        const dir_path = self.nodes.items[dir_node_idx].name();
        var cur = cursor_inout.*;
        var written: usize = 0;

        while (cur < total_nodes + 2) {
            var d_name: []const u8 = "";
            var d_type: u8 = DT_DIR;
            var d_ino: u64 = 1;

            if (cur == 0) {
                d_name = ".";
                d_type = DT_DIR;
                d_ino = @as(u64, dir_node_idx + 1);
            } else if (cur == 1) {
                d_name = "..";
                d_type = DT_DIR;
                if (dir_path.len == 0) {
                    d_ino = 1;
                } else {
                    const p_name = if (std.mem.findScalarLast(u8, dir_path, '/')) |idx| dir_path[0..idx] else "";
                    d_ino = if (self.lookupExact(p_name)) |p_idx| @as(u64, p_idx + 1) else 1;
                }
            } else {
                const n_idx = cur - 2;
                if (n_idx < total_nodes and self.nodes.items[n_idx].in_use) {
                    const node = &self.nodes.items[n_idx];
                    if (isDirectChild(dir_path, node.name())) |rel_name| {
                        d_name = rel_name;
                        d_type = modeToDtype(node.mode);
                        d_ino = @as(u64, n_idx + 1);
                    }
                }
            }

            if (d_name.len > 0) {
                const rec_min = 19 + d_name.len + 1;
                const reclen = std.mem.alignForward(usize, rec_min, 8);

                if (written + reclen > user_buf.len) {
                    if (written == 0) {
                        return Errno.EINVAL;
                    }
                    break;
                }

                const rec_ptr = user_buf.ptr + written;
                std.mem.writeInt(u64, rec_ptr[0..8], d_ino, .little);
                std.mem.writeInt(i64, rec_ptr[8..16], @as(i64, @intCast(cur + 1)), .little);
                std.mem.writeInt(u16, rec_ptr[16..18], @as(u16, @intCast(reclen)), .little);
                rec_ptr[18] = d_type;
                @memcpy(rec_ptr[19 .. 19 + d_name.len], d_name);
                @memset(rec_ptr[19 + d_name.len .. reclen], 0);

                written += reclen;
            }

            cur += 1;
        }

        cursor_inout.* = cur;
        return written;
    }
};

var default_vfs: ?VfsTable = null;

fn tablePtr() *VfsTable {
    if (default_vfs) |*tbl| return tbl;
    default_vfs = VfsTable.init(heap.allocator());
    return &default_vfs.?;
}

pub fn activeAllocator() std.mem.Allocator {
    return tablePtr().allocator;
}

pub fn initWithAllocator(allocator: std.mem.Allocator) void {
    deinit();
    default_vfs = VfsTable.init(allocator);
    default_vfs.?.seedDefaults();
}

pub fn init() void {
    initWithAllocator(heap.allocator());
}

pub fn deinit() void {
    if (default_vfs) |*tbl| {
        tbl.deinit();
        default_vfs = null;
    }
}

pub fn nodeCount() usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().nodeCount();
}

pub fn nodesSlice() []VfsNode {
    return tablePtr().nodes.items;
}

pub fn mountTable() *ops.MountTable {
    return &tablePtr().mounts;
}

pub fn registerNode(norm_path: []const u8, mode: u32, data: []const u8) usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().registerNode(norm_path, mode, data);
}

pub fn registerCharDev(norm_path: []const u8, mode: u32, fops: *const ops.FileOps) usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().registerCharDev(norm_path, mode, fops);
}

pub fn createNode(norm_path: []const u8, mode: u32) Errno!usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().createNode(norm_path, mode);
}

pub fn truncateNode(node_idx: usize) void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    tablePtr().truncateNode(node_idx);
}

pub fn truncateNodeTo(node_idx: usize, new_size: usize) Errno!void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().truncateNodeTo(node_idx, new_size);
}

pub fn createSymlinkNode(link_path: []const u8, target: []const u8) Errno!usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().createSymlinkNode(link_path, target);
}

pub fn renameNode(old_path: []const u8, new_path: []const u8, noreplace: bool) Errno!void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().renameNode(old_path, new_path, noreplace);
}

pub fn writeNode(node_idx: usize, offset: usize, src: []const u8) Errno!usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().writeNode(node_idx, offset, src);
}

pub fn unlinkNode(norm_path: []const u8, remove_dir: bool) Errno!void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().unlinkNode(norm_path, remove_dir);
}

pub fn lookupExact(norm_path: []const u8) ?usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().lookupExact(norm_path);
}

pub fn lookup(raw_path: []const u8) ?usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().lookup(raw_path);
}

pub fn lookupFollowSymlinks(raw_path: []const u8, follow_leaf: bool) Errno!usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().lookupFollowSymlinks(raw_path, follow_leaf);
}

pub fn chmodNode(idx: usize, mode: u32) void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    tablePtr().chmodNode(idx, mode);
}

pub fn getNode(idx: usize) *VfsNode {
    return &tablePtr().nodes.items[idx];
}

pub fn getNodeSlot(idx: usize) *const VfsNode {
    return &tablePtr().nodes.items[idx];
}

pub fn readNodeChunk(node_idx: usize, offset: usize, dst: []u8) usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (node_idx >= tbl.nodes.items.len) return 0;
    const node = &tbl.nodes.items[node_idx];
    if (!node.in_use) return 0;
    const data = node.slice();
    if (offset >= data.len) return 0;
    const n = @min(dst.len, data.len - offset);
    @memcpy(dst[0..n], data[offset .. offset + n]);
    return n;
}

pub fn clearNodeSlot(idx: usize) void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    tablePtr().clearNodeSlot(idx);
}

pub fn unmountChildNodes(prefix: []const u8) void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    tablePtr().unmountChildNodes(prefix);
}

pub fn fillStat(node_idx: usize, stat_out: *LinuxStat) void {
    const guard = vfs_lock.acquire();
    defer guard.release();
    tablePtr().fillStat(node_idx, stat_out);
}

pub fn readDirEntries64(dir_node_idx: usize, cursor_inout: *usize, user_buf: []u8) Errno!usize {
    const guard = vfs_lock.acquire();
    defer guard.release();
    return tablePtr().readDirEntries64(dir_node_idx, cursor_inout, user_buf);
}

fn unwrapFdTableMut(fd_table_arg: anytype) *[MAX_OPEN_FILES]FdEntry {
    const T = @TypeOf(fd_table_arg);
    if (T == *[MAX_OPEN_FILES]FdEntry) return fd_table_arg;
    if (T == *const *[MAX_OPEN_FILES]FdEntry or T == **[MAX_OPEN_FILES]FdEntry) return fd_table_arg.*;
    @compileError("expected *[MAX_OPEN_FILES]FdEntry or **[MAX_OPEN_FILES]FdEntry, got " ++ @typeName(T));
}

pub fn initTaskFdTable(fd_table_arg: anytype) void {
    const fd_table = unwrapFdTableMut(fd_table_arg);
    for (fd_table) |*e| {
        e.* = .{};
    }
    fd_table[0] = .{ .kind = .CONSOLE_IN, .flags = O_RDONLY };
    fd_table[1] = .{ .kind = .CONSOLE_OUT, .flags = O_WRONLY };
    fd_table[2] = .{ .kind = .CONSOLE_ERR, .flags = O_WRONLY };
}

pub fn allocFd(fd_table_arg: anytype, min_fd: usize) ?usize {
    const fd_table = unwrapFdTableMut(fd_table_arg);
    if (min_fd >= MAX_OPEN_FILES) return null;
    for (min_fd..MAX_OPEN_FILES) |i| {
        const kind_ptr = @as(*const u8, @ptrCast(&fd_table[i].kind));
        if (@atomicLoad(u8, kind_ptr, .acquire) == @intFromEnum(FdKind.UNUSED)) {
            if (@cmpxchgStrong(usize, &fd_table[i].node_idx, 0, 1, .acq_rel, .acquire) == null) {
                if (@atomicLoad(u8, kind_ptr, .acquire) == @intFromEnum(FdKind.UNUSED)) {
                    return i;
                }
                @atomicStore(usize, &fd_table[i].node_idx, 0, .release);
            }
        }
    }
    return null;
}

// --- Pure VfsOps Providers for Default Filesystems ---

fn defaultVfsLookup(_: ?*anyopaque, rel_path: []const u8) ?usize {
    return lookup(rel_path);
}

fn defaultVfsCreate(_: ?*anyopaque, rel_path: []const u8, mode: u32) Errno!usize {
    return createNode(rel_path, mode);
}

fn defaultVfsUnlink(_: ?*anyopaque, rel_path: []const u8, remove_dir: bool) Errno!void {
    return unlinkNode(rel_path, remove_dir);
}

fn defaultVfsStat(_: ?*anyopaque, node_idx: usize, out: *LinuxStat) Errno!void {
    if (node_idx >= nodeCount()) return Errno.ENOENT;
    fillStat(node_idx, out);
}

fn defaultVfsTruncate(_: ?*anyopaque, node_idx: usize) Errno!void {
    if (node_idx >= nodeCount()) return Errno.ENOENT;
    truncateNode(node_idx);
}

fn defaultVfsReaddir(_: ?*anyopaque, node_idx: usize, cursor: *usize, out: []u8) Errno!usize {
    return readDirEntries64(node_idx, cursor, out);
}

fn defaultVfsSync(_: ?*anyopaque) Errno!void {}

fn defaultVfsUnmount(_: ?*anyopaque) Errno!void {}

pub const RAMFS_VFS_OPS: ops.VfsOps = .{
    .name = "rootfs",
    .lookup = defaultVfsLookup,
    .create = defaultVfsCreate,
    .unlink = defaultVfsUnlink,
    .stat = defaultVfsStat,
    .truncate = defaultVfsTruncate,
    .readdir = defaultVfsReaddir,
    .sync = defaultVfsSync,
    .unmount = defaultVfsUnmount,
};

pub const PROCFS_VFS_OPS: ops.VfsOps = .{
    .name = "proc",
    .lookup = defaultVfsLookup,
    .create = defaultVfsCreate,
    .unlink = defaultVfsUnlink,
    .stat = defaultVfsStat,
    .truncate = defaultVfsTruncate,
    .readdir = defaultVfsReaddir,
    .sync = defaultVfsSync,
    .unmount = defaultVfsUnmount,
};

pub const DEVFS_VFS_OPS: ops.VfsOps = .{
    .name = "devfs",
    .lookup = defaultVfsLookup,
    .create = defaultVfsCreate,
    .unlink = defaultVfsUnlink,
    .stat = defaultVfsStat,
    .truncate = defaultVfsTruncate,
    .readdir = defaultVfsReaddir,
    .sync = defaultVfsSync,
    .unmount = defaultVfsUnmount,
};

pub const TARFS_VFS_OPS: ops.VfsOps = .{
    .name = "tarfs",
    .lookup = defaultVfsLookup,
    .create = defaultVfsCreate,
    .unlink = defaultVfsUnlink,
    .stat = defaultVfsStat,
    .truncate = defaultVfsTruncate,
    .readdir = defaultVfsReaddir,
    .sync = defaultVfsSync,
    .unmount = defaultVfsUnmount,
};

// --- Pure FileOps Implementations (Host-Testable Layer 2) ---

fn nodeCustomOps(node_idx: usize) ?*const ops.FileOps {
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (node_idx >= tbl.nodeCount()) return null;
    const node = &tbl.nodes.items[node_idx];
    if (!node.in_use) return null;
    return node.file_ops;
}

fn regFileRead(fd_ctx: *anyopaque, dst: []u8, allow_block: bool) ops.IoStatus {
    const entry = @as(*FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.read(fd_ctx, dst, allow_block);
    }
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (entry.node_idx >= tbl.nodeCount()) return .{ .err = Errno.EBADF };
    const node = &tbl.nodes.items[entry.node_idx];
    if (!node.in_use) return .{ .err = Errno.EBADF };
    if (node.isDir()) return .{ .err = Errno.EISDIR };
    const file_data = node.slice();
    if (entry.offset >= file_data.len) return .eof;
    const avail = file_data.len - entry.offset;
    const to_read = @min(dst.len, avail);
    @memcpy(dst[0..to_read], file_data[entry.offset .. entry.offset + to_read]);
    entry.offset += to_read;
    return .{ .bytes = to_read };
}

fn regFileWrite(fd_ctx: *anyopaque, src: []const u8, allow_block: bool) ops.IoStatus {
    const entry = @as(*FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.write(fd_ctx, src, allow_block);
    }
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (entry.node_idx >= tbl.nodeCount()) return .{ .err = Errno.EBADF };
    const node = &tbl.nodes.items[entry.node_idx];
    if (!node.in_use) return .{ .err = Errno.EBADF };
    const write_off = if ((entry.flags & O_APPEND) != 0) node.size else entry.offset;
    const written = tbl.writeNode(entry.node_idx, write_off, src) catch |err| return .{ .err = err };
    entry.offset = write_off + written;
    return .{ .bytes = written };
}

fn regFilePread(fd_ctx: *const anyopaque, dst: []u8, offset: usize) ops.IoStatus {
    const entry = @as(*const FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.pread(fd_ctx, dst, offset);
    }
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (entry.node_idx >= tbl.nodeCount()) return .{ .err = Errno.EBADF };
    const node = &tbl.nodes.items[entry.node_idx];
    if (!node.in_use) return .{ .err = Errno.EBADF };
    if (node.isDir()) return .{ .err = Errno.EISDIR };
    const file_data = node.slice();
    if (offset >= file_data.len) return .eof;
    const avail = file_data.len - offset;
    const to_read = @min(dst.len, avail);
    @memcpy(dst[0..to_read], file_data[offset .. offset + to_read]);
    return .{ .bytes = to_read };
}

fn regFileLseek(fd_ctx: *anyopaque, offset: i64, whence: u32) Errno!usize {
    const entry = @as(*FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.lseek(fd_ctx, offset, whence);
    }
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (entry.node_idx >= tbl.nodeCount()) return Errno.EBADF;
    const node = &tbl.nodes.items[entry.node_idx];
    if (!node.in_use) return Errno.EBADF;
    const file_size: i64 = @intCast(node.size);
    const curr_off: i64 = @intCast(entry.offset);
    const new_off: i64 = switch (whence) {
        0 => offset, // SEEK_SET
        1 => curr_off + offset, // SEEK_CUR
        2 => file_size + offset, // SEEK_END
        else => return Errno.EINVAL,
    };
    if (new_off < 0) return Errno.EINVAL;
    entry.offset = @intCast(new_off);
    return @intCast(new_off);
}

fn regFileStat(fd_ctx: *const anyopaque, out: *LinuxStat) Errno!void {
    const entry = @as(*const FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.stat(fd_ctx, out);
    }
    const guard = vfs_lock.acquire();
    defer guard.release();
    const tbl = tablePtr();
    if (entry.node_idx >= tbl.nodeCount()) return Errno.EBADF;
    tbl.fillStat(entry.node_idx, out);
}

fn regFileGetdents(fd_ctx: *anyopaque, out: []u8) Errno!usize {
    const entry = @as(*FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return readDirEntries64(entry.node_idx, &entry.offset, out);
}

fn regFileIoctl(fd_ctx: *anyopaque, req: usize, arg: usize) Errno!usize {
    const entry = @as(*FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (nodeCustomOps(entry.node_idx)) |fops| {
        return fops.ioctl(fd_ctx, req, arg);
    }
    return Errno.ENOTTY;
}

fn unsupportedIoctl(_: *anyopaque, _: usize, _: usize) Errno!usize {
    return Errno.ENOTTY;
}

fn unsupportedGetdents(_: *anyopaque, _: []u8) Errno!usize {
    return Errno.ENOTDIR;
}

fn noopRetain(_: *const anyopaque) void {}

fn noopClose(_: *anyopaque) ?usize {
    return null;
}

pub const REG_FILE_OPS: ops.FileOps = .{
    .read = regFileRead,
    .write = regFileWrite,
    .pread = regFilePread,
    .lseek = regFileLseek,
    .stat = regFileStat,
    .getdents = regFileGetdents,
    .ioctl = regFileIoctl,
    .retain = noopRetain,
    .close = noopClose,
};

fn devNullRead(_: *anyopaque, _: []u8, _: bool) ops.IoStatus {
    return .eof;
}

fn devNullPread(_: *const anyopaque, _: []u8, _: usize) ops.IoStatus {
    return .eof;
}

fn devSinkWrite(_: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    return .{ .bytes = src.len };
}

fn devNullZeroLseek(_: *anyopaque, _: i64, whence: u32) Errno!usize {
    if (whence > 2) return Errno.EINVAL;
    return 0;
}

pub const DEV_NULL_OPS: ops.FileOps = .{
    .read = devNullRead,
    .write = devSinkWrite,
    .pread = devNullPread,
    .lseek = devNullZeroLseek,
    .stat = regFileStat,
    .getdents = unsupportedGetdents,
    .ioctl = unsupportedIoctl,
    .retain = noopRetain,
    .close = noopClose,
};

fn devZeroRead(_: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    @memset(dst, 0);
    return .{ .bytes = dst.len };
}

fn devZeroPread(_: *const anyopaque, dst: []u8, _: usize) ops.IoStatus {
    @memset(dst, 0);
    return .{ .bytes = dst.len };
}

pub const DEV_ZERO_OPS: ops.FileOps = .{
    .read = devZeroRead,
    .write = devSinkWrite,
    .pread = devZeroPread,
    .lseek = devNullZeroLseek,
    .stat = regFileStat,
    .getdents = unsupportedGetdents,
    .ioctl = unsupportedIoctl,
    .retain = noopRetain,
    .close = noopClose,
};
