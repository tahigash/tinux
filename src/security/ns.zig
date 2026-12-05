// Reference-counted UTS, PID, and Mount namespaces plus chroot prefix isolation.
const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const vfs = @import("../fs/vfs.zig");
const Errno = @import("../uapi/errno.zig").Errno;

pub const ROOT_NS_IDX: usize = 0;
pub const MAX_UTS_NS: usize = 64;
pub const MAX_PID_NS: usize = 64;
pub const MAX_MNT_NS: usize = 64;
pub const MAX_PRIV_MOUNTS: usize = 8;

pub const UtsNamespace = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    id: u32 = 0,
    nodename: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
};

pub const PidNamespace = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    id: u32 = 0,
    parent_ns_idx: usize = 0,
    next_vpid: usize = 1,
    init_global_pid: usize = 0,
};

pub const PrivateMount = struct {
    active: bool = false,
    target_buf: [128]u8 = @splat(0),
    target_len: usize = 0,
    backing_buf: [128]u8 = @splat(0),
    backing_len: usize = 0,
    read_only: bool = false,

    pub fn target(self: *const PrivateMount) []const u8 {
        return self.target_buf[0..self.target_len];
    }

    pub fn backing(self: *const PrivateMount) []const u8 {
        return self.backing_buf[0..self.backing_len];
    }
};

pub const MountNamespace = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    id: u32 = 0,
    mounts: [MAX_PRIV_MOUNTS]PrivateMount = @splat(.{}),
};

var ns_lock: spinlock.IrqSpinLock = .init(.security);
var uts_pool: [MAX_UTS_NS]UtsNamespace = @splat(.{});
var pid_pool: [MAX_PID_NS]PidNamespace = @splat(.{});
var mnt_pool: [MAX_MNT_NS]MountNamespace = @splat(.{});
var next_uts_id: u32 = 1;
var next_pid_ns_id: u32 = 1;
var next_mnt_id: u32 = 1;
var next_domain_id: std.atomic.Value(u32) = .init(1);

fn copyCstr(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(dst.len - 1, src.len);
    @memcpy(dst[0..n], src[0..n]);
}

pub fn allocDomainId() u32 {
    return next_domain_id.fetchAdd(1, .monotonic);
}

pub fn init() void {
    const guard = ns_lock.acquire();
    defer guard.release();

    uts_pool = @splat(.{});
    pid_pool = @splat(.{});
    mnt_pool = @splat(.{});
    next_uts_id = 1;
    next_pid_ns_id = 1;
    next_mnt_id = 1;
    next_domain_id.store(1, .monotonic);

    // Pin slot 0 as root host namespaces
    uts_pool[0] = .{ .in_use = true, .ref_count = 1, .id = 0 };
    copyCstr(&uts_pool[0].nodename, "tinux");
    copyCstr(&uts_pool[0].domainname, "(none)");

    pid_pool[0] = .{ .in_use = true, .ref_count = 1, .id = 0, .parent_ns_idx = 0, .next_vpid = 2, .init_global_pid = 1 };
    mnt_pool[0] = .{ .in_use = true, .ref_count = 1, .id = 0 };
}

// --- UTS Namespace ---

pub fn cloneUts(src_idx: usize) ?usize {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (src_idx >= MAX_UTS_NS or !uts_pool[src_idx].in_use) return null;
    for (1..MAX_UTS_NS) |i| {
        if (!uts_pool[i].in_use) {
            uts_pool[i] = uts_pool[src_idx];
            uts_pool[i].in_use = true;
            uts_pool[i].ref_count = 1;
            uts_pool[i].id = next_uts_id;
            next_uts_id += 1;
            return i;
        }
    }
    return null;
}

pub fn retainUts(idx: usize) void {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_UTS_NS and uts_pool[idx].in_use) {
        uts_pool[idx].ref_count += 1;
    }
}

pub fn releaseUts(idx: usize) void {
    if (idx == 0) return;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_UTS_NS and uts_pool[idx].in_use and uts_pool[idx].ref_count > 0) {
        uts_pool[idx].ref_count -= 1;
        if (uts_pool[idx].ref_count == 0) {
            uts_pool[idx] = .{};
        }
    }
}

pub fn getUtsId(idx: usize) u32 {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_UTS_NS and uts_pool[idx].in_use) return uts_pool[idx].id;
    return 0;
}

pub fn copyUtsNames(idx: usize, node_out: *[65]u8, dom_out: *[65]u8) void {
    const guard = ns_lock.acquire();
    defer guard.release();
    const use_idx = if (idx < MAX_UTS_NS and uts_pool[idx].in_use) idx else 0;
    node_out.* = uts_pool[use_idx].nodename;
    dom_out.* = uts_pool[use_idx].domainname;
}

pub fn setHostname(idx: usize, name: []const u8) Errno!void {
    if (name.len > 64) return Errno.EINVAL;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx >= MAX_UTS_NS or !uts_pool[idx].in_use) return Errno.EINVAL;
    copyCstr(&uts_pool[idx].nodename, name);
}

pub fn setDomainname(idx: usize, name: []const u8) Errno!void {
    if (name.len > 64) return Errno.EINVAL;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx >= MAX_UTS_NS or !uts_pool[idx].in_use) return Errno.EINVAL;
    copyCstr(&uts_pool[idx].domainname, name);
}

// --- PID Namespace ---

pub fn createChildPidNs(parent_idx: usize) ?usize {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (parent_idx >= MAX_PID_NS or !pid_pool[parent_idx].in_use) return null;
    for (1..MAX_PID_NS) |i| {
        if (!pid_pool[i].in_use) {
            pid_pool[i] = .{
                .in_use = true,
                .ref_count = 1,
                .id = next_pid_ns_id,
                .parent_ns_idx = parent_idx,
                .next_vpid = 1,
                .init_global_pid = 0,
            };
            next_pid_ns_id += 1;
            return i;
        }
    }
    return null;
}

pub fn retainPidNs(idx: usize) void {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_PID_NS and pid_pool[idx].in_use) {
        pid_pool[idx].ref_count += 1;
    }
}

pub fn releasePidNs(idx: usize) void {
    if (idx == 0) return;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_PID_NS and pid_pool[idx].in_use and pid_pool[idx].ref_count > 0) {
        pid_pool[idx].ref_count -= 1;
        if (pid_pool[idx].ref_count == 0) {
            pid_pool[idx] = .{};
        }
    }
}

pub fn getPidNsId(idx: usize) u32 {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_PID_NS and pid_pool[idx].in_use) return pid_pool[idx].id;
    return 0;
}

pub fn allocVpid(ns_idx: usize, global_pid: usize) usize {
    if (ns_idx == 0) return global_pid;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (ns_idx >= MAX_PID_NS or !pid_pool[ns_idx].in_use) return global_pid;
    const vpid = pid_pool[ns_idx].next_vpid;
    pid_pool[ns_idx].next_vpid += 1;
    if (vpid == 1 and pid_pool[ns_idx].init_global_pid == 0) {
        pid_pool[ns_idx].init_global_pid = global_pid;
    }
    return vpid;
}

// --- Mount Namespace & Chroot Path Isolation ---

pub fn cloneMntNs(src_idx: usize) ?usize {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (src_idx >= MAX_MNT_NS or !mnt_pool[src_idx].in_use) return null;
    for (1..MAX_MNT_NS) |i| {
        if (!mnt_pool[i].in_use) {
            mnt_pool[i] = mnt_pool[src_idx];
            mnt_pool[i].in_use = true;
            mnt_pool[i].ref_count = 1;
            mnt_pool[i].id = next_mnt_id;
            next_mnt_id += 1;
            return i;
        }
    }
    return null;
}

pub fn retainMntNs(idx: usize) void {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_MNT_NS and mnt_pool[idx].in_use) {
        mnt_pool[idx].ref_count += 1;
    }
}

pub fn releaseMntNs(idx: usize) void {
    if (idx == 0) return;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_MNT_NS and mnt_pool[idx].in_use and mnt_pool[idx].ref_count > 0) {
        mnt_pool[idx].ref_count -= 1;
        if (mnt_pool[idx].ref_count == 0) {
            mnt_pool[idx] = .{};
        }
    }
}

pub fn getMntNsId(idx: usize) u32 {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (idx < MAX_MNT_NS and mnt_pool[idx].in_use) return mnt_pool[idx].id;
    return 0;
}

pub fn addPrivateMount(mnt_idx: usize, target_norm: []const u8, backing_norm: []const u8, read_only: bool) Errno!void {
    if (target_norm.len == 0 or target_norm.len > 127 or backing_norm.len > 127) return Errno.EINVAL;
    const guard = ns_lock.acquire();
    defer guard.release();
    if (mnt_idx >= MAX_MNT_NS or !mnt_pool[mnt_idx].in_use) return Errno.EINVAL;

    for (&mnt_pool[mnt_idx].mounts) |*m| {
        if (m.active and m.target_len == target_norm.len and std.mem.eql(u8, m.target(), target_norm)) {
            return Errno.EBUSY;
        }
    }
    for (&mnt_pool[mnt_idx].mounts) |*m| {
        if (!m.active) {
            m.* = .{ .active = true, .read_only = read_only };
            @memcpy(m.target_buf[0..target_norm.len], target_norm);
            m.target_len = target_norm.len;
            if (backing_norm.len > 0) {
                @memcpy(m.backing_buf[0..backing_norm.len], backing_norm);
            }
            m.backing_len = backing_norm.len;
            return;
        }
    }
    return Errno.ENOSPC;
}

pub fn removePrivateMount(mnt_idx: usize, target_norm: []const u8) bool {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (mnt_idx >= MAX_MNT_NS or !mnt_pool[mnt_idx].in_use) return false;
    for (&mnt_pool[mnt_idx].mounts) |*m| {
        if (m.active and m.target_len == target_norm.len and std.mem.eql(u8, m.target(), target_norm)) {
            m.* = .{};
            return true;
        }
    }
    return false;
}

pub const ResolvedMountPath = struct {
    path: []const u8,
    read_only: bool,
};

pub fn resolvePrivateMount(mnt_idx: usize, rel_norm: []const u8, out_buf: *[vfs.MAX_PATH_LEN]u8) ?ResolvedMountPath {
    const guard = ns_lock.acquire();
    defer guard.release();
    if (mnt_idx >= MAX_MNT_NS or !mnt_pool[mnt_idx].in_use) return null;

    var best_idx: ?usize = null;
    var best_len: usize = 0;

    for (&mnt_pool[mnt_idx].mounts, 0..) |*m, idx| {
        if (!m.active) continue;
        const tgt = m.target();
        if (rel_norm.len == tgt.len and std.mem.eql(u8, rel_norm, tgt)) {
            if (tgt.len > best_len) {
                best_idx = idx;
                best_len = tgt.len;
            }
        } else if (rel_norm.len > tgt.len and std.mem.startsWith(u8, rel_norm, tgt) and rel_norm[tgt.len] == '/') {
            if (tgt.len > best_len) {
                best_idx = idx;
                best_len = tgt.len;
            }
        }
    }

    const match_idx = best_idx orelse return null;
    const m = &mnt_pool[mnt_idx].mounts[match_idx];
    const back = m.backing();
    const suffix = if (rel_norm.len > best_len) rel_norm[best_len + 1 ..] else "";

    var pos: usize = 0;
    if (back.len > 0) {
        if (back.len > out_buf.len) return null;
        @memcpy(out_buf[0..back.len], back);
        pos = back.len;
    }
    if (suffix.len > 0) {
        if (pos > 0) {
            if (pos + 1 + suffix.len > out_buf.len) return null;
            out_buf[pos] = '/';
            pos += 1;
        } else if (suffix.len > out_buf.len) {
            return null;
        }
        @memcpy(out_buf[pos .. pos + suffix.len], suffix);
        pos += suffix.len;
    }
    return .{
        .path = out_buf[0..pos],
        .read_only = m.read_only,
    };
}

pub fn applyChrootPrefix(root_prefix: []const u8, rel_norm: []const u8, out_buf: *[vfs.MAX_PATH_LEN]u8) []const u8 {
    if (root_prefix.len == 0) return rel_norm;
    const norm_root = vfs.normalizePath(root_prefix);
    if (norm_root.len == 0) return rel_norm;

    var pos: usize = @min(norm_root.len, out_buf.len);
    @memcpy(out_buf[0..pos], norm_root[0..pos]);
    if (rel_norm.len > 0 and pos + 1 + rel_norm.len <= out_buf.len) {
        out_buf[pos] = '/';
        pos += 1;
        @memcpy(out_buf[pos .. pos + rel_norm.len], rel_norm);
        pos += rel_norm.len;
    }
    return out_buf[0..pos];
}
