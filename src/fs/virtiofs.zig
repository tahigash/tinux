// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet VirtIO-FS FUSE client engine, open handle table, and kernel VFS mount adapter.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux = @import("../uapi/linux.zig");
const heap = @import("../mm/heap.zig");
const spinlock = @import("../sync/spinlock.zig");
const fuse = @import("fuse.zig");
const ops = @import("ops.zig");
const vfs = @import("vfs.zig");
const virtio_fs = @import("../drivers/virtio_fs.zig");

pub const MAX_HANDLES: usize = 64;
pub const MAX_SYMLINK_DEPTH: usize = 8;
pub const MAX_PATH_BUF: usize = 512;
pub const IO_BUF_BYTES: usize = 32768;
pub const MAX_CHUNK_BYTES: usize = 16384;

pub const OpenHandle = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    nodeid: u64 = 0,
    fh: u64 = 0,
    is_dir: bool = false,
    flags: u32 = 0,
    dir_cookie: u64 = 0,
};

pub const VirtioFsClient = struct {
    allocator: std.mem.Allocator,
    transport: fuse.FuseTransport,
    req_buf: []u8,
    resp_buf: []u8,
    unique_seq: u64 = 1,
    peer_major: u32 = 0,
    peer_minor: u32 = 0,
    max_write: u32 = 16384,
    fuse_requests: u64 = 0,
    fuse_errors: u64 = 0,
    bytes_read: u64 = 0,
    bytes_written: u64 = 0,
    handles: [MAX_HANDLES]OpenHandle = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, transport: fuse.FuseTransport) Errno!VirtioFsClient {
        const req_buf = allocator.alloc(u8, IO_BUF_BYTES) catch return Errno.ENOMEM;
        errdefer allocator.free(req_buf);
        const resp_buf = allocator.alloc(u8, IO_BUF_BYTES) catch return Errno.ENOMEM;
        errdefer allocator.free(resp_buf);

        var client = VirtioFsClient{
            .allocator = allocator,
            .transport = transport,
            .req_buf = req_buf,
            .resp_buf = resp_buf,
        };
        try client.handshake();
        return client;
    }

    pub fn deinit(self: *VirtioFsClient) void {
        self.destroyRpc() catch {};
        self.allocator.free(self.req_buf);
        self.allocator.free(self.resp_buf);
    }

    fn call(self: *VirtioFsClient, opcode: fuse.Opcode, nodeid: u64, payload_len: usize) Errno![]const u8 {
        const total_len = @sizeOf(fuse.FuseInHeader) + payload_len;
        if (total_len > self.req_buf.len) return Errno.E2BIG;

        const uniq = self.unique_seq;
        self.unique_seq += 1;
        fuse.writeInHeader(self.req_buf, total_len, opcode, uniq, nodeid);
        self.fuse_requests += 1;

        const resp_n = self.transport.transact(self.transport.ctx, self.req_buf[0..total_len], self.resp_buf) catch |err| {
            self.fuse_errors += 1;
            return err;
        };
        const out_hdr = fuse.parseOutHeader(self.resp_buf[0..resp_n]) catch |err| {
            self.fuse_errors += 1;
            return err;
        };
        if (out_hdr.unique != uniq) {
            self.fuse_errors += 1;
            return Errno.EIO;
        }
        if (out_hdr.error_code != 0) {
            self.fuse_errors += 1;
            return fuse.fuseErrorToErrno(out_hdr.error_code);
        }
        return self.resp_buf[@sizeOf(fuse.FuseOutHeader)..out_hdr.len];
    }

    fn handshake(self: *VirtioFsClient) Errno!void {
        const init_in = fuse.FuseInitIn{
            .major = fuse.FUSE_KERNEL_VERSION,
            .minor = fuse.FUSE_KERNEL_MINOR_VERSION,
            .max_readahead = 16384,
            .flags = 0,
        };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseInitIn)], std.mem.asBytes(&init_in));
        const reply = try self.call(.init, 0, @sizeOf(fuse.FuseInitIn));
        if (reply.len < @sizeOf(fuse.FuseInitOut)) return Errno.EIO;

        var out: fuse.FuseInitOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseInitOut)]);
        if (out.major != fuse.FUSE_KERNEL_VERSION) return Errno.EINVAL;

        self.peer_major = out.major;
        self.peer_minor = out.minor;
        const cap_max = @min(MAX_CHUNK_BYTES, self.transport.maxPayload(self.transport.ctx) - 128);
        const raw_max: usize = if (out.max_write >= 4096) out.max_write else 4096;
        self.max_write = @intCast(@min(raw_max, cap_max));
    }

    fn destroyRpc(self: *VirtioFsClient) Errno!void {
        _ = try self.call(.destroy, 0, 0);
    }

    pub fn lookup(self: *VirtioFsClient, parent_nodeid: u64, name: []const u8) Errno!fuse.FuseEntryOut {
        if (name.len == 0 or name.len >= 256) return Errno.EINVAL;
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + name.len], name);
        self.req_buf[off + name.len] = 0;

        const reply = try self.call(.lookup, parent_nodeid, name.len + 1);
        if (reply.len < @sizeOf(fuse.FuseEntryOut)) return Errno.EIO;
        var out: fuse.FuseEntryOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseEntryOut)]);
        return out;
    }

    pub fn forget(self: *VirtioFsClient, nodeid: u64, nlookup: u64) void {
        if (nodeid == fuse.FUSE_ROOT_ID or nlookup == 0) return;
        const off = @sizeOf(fuse.FuseInHeader);
        const f_in = fuse.FuseForgetIn{ .nlookup = nlookup };
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseForgetIn)], std.mem.asBytes(&f_in));
        const total = off + @sizeOf(fuse.FuseForgetIn);
        const uniq = self.unique_seq;
        self.unique_seq += 1;
        fuse.writeInHeader(self.req_buf, total, .forget, uniq, nodeid);
        _ = self.transport.transact(self.transport.ctx, self.req_buf[0..total], self.resp_buf) catch {};
    }

    pub fn getattr(self: *VirtioFsClient, nodeid: u64) Errno!fuse.FuseAttr {
        const reply = try self.call(.getattr, nodeid, 0);
        if (reply.len < @sizeOf(fuse.FuseAttrOut)) return Errno.EIO;
        var out: fuse.FuseAttrOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseAttrOut)]);
        return out.attr;
    }

    pub fn setattrSize(self: *VirtioFsClient, nodeid: u64, fh_opt: ?u64, new_size: u64) Errno!fuse.FuseAttr {
        const s_in = fuse.FuseSetattrIn{
            .valid = fuse.FATTR_SIZE | (if (fh_opt != null) fuse.FATTR_FH else 0),
            .fh = fh_opt orelse 0,
            .size = new_size,
        };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseSetattrIn)], std.mem.asBytes(&s_in));
        const reply = try self.call(.setattr, nodeid, @sizeOf(fuse.FuseSetattrIn));
        if (reply.len < @sizeOf(fuse.FuseAttrOut)) return Errno.EIO;
        var out: fuse.FuseAttrOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseAttrOut)]);
        return out.attr;
    }

    pub fn openNode(self: *VirtioFsClient, nodeid: u64, flags: u32, is_dir: bool) Errno!fuse.FuseOpenOut {
        const o_in = fuse.FuseOpenIn{ .flags = flags, .open_flags = 0 };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseOpenIn)], std.mem.asBytes(&o_in));
        const reply = try self.call(if (is_dir) .opendir else .open, nodeid, @sizeOf(fuse.FuseOpenIn));
        if (reply.len < @sizeOf(fuse.FuseOpenOut)) return Errno.EIO;
        var out: fuse.FuseOpenOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseOpenOut)]);
        return out;
    }

    pub const CreateResult = struct {
        entry: fuse.FuseEntryOut,
        open: fuse.FuseOpenOut,
    };

    pub fn createNode(self: *VirtioFsClient, parent_nodeid: u64, name: []const u8, flags: u32, mode: u32) Errno!CreateResult {
        if (name.len == 0 or name.len >= 256) return Errno.EINVAL;
        const c_in = fuse.FuseCreateIn{
            .flags = flags,
            .mode = vfs.S_IFREG | (mode & 0o777),
            .umask = 0,
            .open_flags = 0,
        };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseCreateIn)], std.mem.asBytes(&c_in));
        const noff = off + @sizeOf(fuse.FuseCreateIn);
        @memcpy(self.req_buf[noff .. noff + name.len], name);
        self.req_buf[noff + name.len] = 0;

        const reply = try self.call(.create, parent_nodeid, @sizeOf(fuse.FuseCreateIn) + name.len + 1);
        if (reply.len < @sizeOf(fuse.FuseEntryOut) + @sizeOf(fuse.FuseOpenOut)) return Errno.EIO;
        var entry: fuse.FuseEntryOut = undefined;
        var open_out: fuse.FuseOpenOut = undefined;
        @memcpy(std.mem.asBytes(&entry), reply[0..@sizeOf(fuse.FuseEntryOut)]);
        @memcpy(std.mem.asBytes(&open_out), reply[@sizeOf(fuse.FuseEntryOut) .. @sizeOf(fuse.FuseEntryOut) + @sizeOf(fuse.FuseOpenOut)]);
        return .{ .entry = entry, .open = open_out };
    }

    pub fn readData(self: *VirtioFsClient, nodeid: u64, fh: u64, offset: u64, dst: []u8) Errno!usize {
        if (dst.len == 0) return 0;
        const max_chunk = @min(MAX_CHUNK_BYTES, self.transport.maxPayload(self.transport.ctx) - 128);
        var done: usize = 0;
        while (done < dst.len) {
            const want = @min(dst.len - done, max_chunk);
            const r_in = fuse.FuseReadIn{
                .fh = fh,
                .offset = offset + done,
                .size = @intCast(want),
            };
            const off = @sizeOf(fuse.FuseInHeader);
            @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseReadIn)], std.mem.asBytes(&r_in));
            const reply = try self.call(.read, nodeid, @sizeOf(fuse.FuseReadIn));
            const copy_n = @min(reply.len, want);
            if (copy_n > 0) {
                @memcpy(dst[done .. done + copy_n], reply[0..copy_n]);
                done += copy_n;
                self.bytes_read += copy_n;
            }
            if (copy_n < want) break;
        }
        return done;
    }

    pub fn writeData(self: *VirtioFsClient, nodeid: u64, fh: u64, offset: u64, src: []const u8) Errno!usize {
        if (src.len == 0) return 0;
        const max_chunk: usize = self.max_write;
        var done: usize = 0;
        while (done < src.len) {
            const chunk = @min(src.len - done, max_chunk);
            const w_in = fuse.FuseWriteIn{
                .fh = fh,
                .offset = offset + done,
                .size = @intCast(chunk),
            };
            const off = @sizeOf(fuse.FuseInHeader);
            @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseWriteIn)], std.mem.asBytes(&w_in));
            const doff = off + @sizeOf(fuse.FuseWriteIn);
            @memcpy(self.req_buf[doff .. doff + chunk], src[done .. done + chunk]);

            const reply = try self.call(.write, nodeid, @sizeOf(fuse.FuseWriteIn) + chunk);
            if (reply.len < @sizeOf(fuse.FuseWriteOut)) return Errno.EIO;
            var w_out: fuse.FuseWriteOut = undefined;
            @memcpy(std.mem.asBytes(&w_out), reply[0..@sizeOf(fuse.FuseWriteOut)]);
            const wrote: usize = @intCast(w_out.size);
            if (wrote == 0) return Errno.EIO;
            done += wrote;
            self.bytes_written += wrote;
            if (wrote < chunk) break;
        }
        return done;
    }

    pub fn flushNode(self: *VirtioFsClient, nodeid: u64, fh: u64) Errno!void {
        const f_in = fuse.FuseFlushIn{ .fh = fh };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseFlushIn)], std.mem.asBytes(&f_in));
        _ = try self.call(.flush, nodeid, @sizeOf(fuse.FuseFlushIn));
    }

    pub fn releaseNode(self: *VirtioFsClient, nodeid: u64, fh: u64, is_dir: bool, flags: u32) Errno!void {
        const r_in = fuse.FuseReleaseIn{ .fh = fh, .flags = flags };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseReleaseIn)], std.mem.asBytes(&r_in));
        _ = try self.call(if (is_dir) .releasedir else .release, nodeid, @sizeOf(fuse.FuseReleaseIn));
    }

    pub fn fsyncNode(self: *VirtioFsClient, nodeid: u64, fh: u64, is_dir: bool) Errno!void {
        const s_in = fuse.FuseFsyncIn{ .fh = fh, .fsync_flags = 0 };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseFsyncIn)], std.mem.asBytes(&s_in));
        _ = try self.call(if (is_dir) .fsyncdir else .fsync, nodeid, @sizeOf(fuse.FuseFsyncIn));
    }

    pub fn mkdir(self: *VirtioFsClient, parent_nodeid: u64, name: []const u8, mode: u32) Errno!fuse.FuseEntryOut {
        if (name.len == 0 or name.len >= 256) return Errno.EINVAL;
        const m_in = fuse.FuseMkdirIn{ .mode = mode & 0o777, .umask = 0 };
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseMkdirIn)], std.mem.asBytes(&m_in));
        const noff = off + @sizeOf(fuse.FuseMkdirIn);
        @memcpy(self.req_buf[noff .. noff + name.len], name);
        self.req_buf[noff + name.len] = 0;

        const reply = try self.call(.mkdir, parent_nodeid, @sizeOf(fuse.FuseMkdirIn) + name.len + 1);
        if (reply.len < @sizeOf(fuse.FuseEntryOut)) return Errno.EIO;
        var out: fuse.FuseEntryOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseEntryOut)]);
        return out;
    }

    pub fn unlink(self: *VirtioFsClient, parent_nodeid: u64, name: []const u8, is_dir: bool) Errno!void {
        if (name.len == 0 or name.len >= 256) return Errno.EINVAL;
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + name.len], name);
        self.req_buf[off + name.len] = 0;
        _ = try self.call(if (is_dir) .rmdir else .unlink, parent_nodeid, name.len + 1);
    }

    pub fn rename(
        self: *VirtioFsClient,
        old_parent: u64,
        old_name: []const u8,
        new_parent: u64,
        new_name: []const u8,
        flags: u32,
    ) Errno!void {
        if (old_name.len == 0 or new_name.len == 0 or old_name.len >= 256 or new_name.len >= 256) {
            return Errno.EINVAL;
        }
        const off = @sizeOf(fuse.FuseInHeader);
        const r2 = fuse.FuseRename2In{ .newdir = new_parent, .flags = flags };
        @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseRename2In)], std.mem.asBytes(&r2));
        const n1 = off + @sizeOf(fuse.FuseRename2In);
        @memcpy(self.req_buf[n1 .. n1 + old_name.len], old_name);
        self.req_buf[n1 + old_name.len] = 0;
        const n2 = n1 + old_name.len + 1;
        @memcpy(self.req_buf[n2 .. n2 + new_name.len], new_name);
        self.req_buf[n2 + new_name.len] = 0;

        _ = self.call(.rename2, old_parent, @sizeOf(fuse.FuseRename2In) + old_name.len + 1 + new_name.len + 1) catch |err| {
            if (err == Errno.ENOSYS and flags == 0) {
                const r1 = fuse.FuseRenameIn{ .newdir = new_parent };
                @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseRenameIn)], std.mem.asBytes(&r1));
                const s1 = off + @sizeOf(fuse.FuseRenameIn);
                @memcpy(self.req_buf[s1 .. s1 + old_name.len], old_name);
                self.req_buf[s1 + old_name.len] = 0;
                const s2 = s1 + old_name.len + 1;
                @memcpy(self.req_buf[s2 .. s2 + new_name.len], new_name);
                self.req_buf[s2 + new_name.len] = 0;
                _ = try self.call(.rename, old_parent, @sizeOf(fuse.FuseRenameIn) + old_name.len + 1 + new_name.len + 1);
                return;
            }
            return err;
        };
    }

    pub fn symlink(self: *VirtioFsClient, parent_nodeid: u64, link_name: []const u8, target: []const u8) Errno!fuse.FuseEntryOut {
        if (link_name.len == 0 or target.len == 0 or link_name.len >= 256 or target.len >= 512) {
            return Errno.EINVAL;
        }
        const off = @sizeOf(fuse.FuseInHeader);
        @memcpy(self.req_buf[off .. off + link_name.len], link_name);
        self.req_buf[off + link_name.len] = 0;
        const t_off = off + link_name.len + 1;
        @memcpy(self.req_buf[t_off .. t_off + target.len], target);
        self.req_buf[t_off + target.len] = 0;

        const reply = try self.call(.symlink, parent_nodeid, link_name.len + 1 + target.len + 1);
        if (reply.len < @sizeOf(fuse.FuseEntryOut)) return Errno.EIO;
        var out: fuse.FuseEntryOut = undefined;
        @memcpy(std.mem.asBytes(&out), reply[0..@sizeOf(fuse.FuseEntryOut)]);
        return out;
    }

    pub fn readlink(self: *VirtioFsClient, nodeid: u64, dst: []u8) Errno!usize {
        const reply = try self.call(.readlink, nodeid, 0);
        const copy_n = @min(reply.len, dst.len);
        if (copy_n > 0) @memcpy(dst[0..copy_n], reply[0..copy_n]);
        return copy_n;
    }

    pub fn readDir64(
        self: *VirtioFsClient,
        nodeid: u64,
        fh: u64,
        cookie_inout: *u64,
        out: []u8,
    ) Errno!usize {
        if (out.len < 24) return Errno.EINVAL;
        var written: usize = 0;

        while (written < out.len) {
            const r_in = fuse.FuseReadIn{
                .fh = fh,
                .offset = cookie_inout.*,
                .size = 4096,
            };
            const off = @sizeOf(fuse.FuseInHeader);
            @memcpy(self.req_buf[off .. off + @sizeOf(fuse.FuseReadIn)], std.mem.asBytes(&r_in));
            const reply = try self.call(.readdir, nodeid, @sizeOf(fuse.FuseReadIn));
            if (reply.len == 0) break;

            var pos: usize = 0;
            var progressed = false;
            while (pos + @sizeOf(fuse.FuseDirent) <= reply.len) {
                var de: fuse.FuseDirent = undefined;
                @memcpy(std.mem.asBytes(&de), reply[pos .. pos + @sizeOf(fuse.FuseDirent)]);
                const rec_span = fuse.direntAlign8(de.namelen);
                if (de.namelen == 0 or pos + rec_span > reply.len) break;

                const nm = reply[pos + @sizeOf(fuse.FuseDirent) .. pos + @sizeOf(fuse.FuseDirent) + de.namelen];
                const linux_reclen = std.mem.alignForward(usize, 19 + nm.len + 1, 8);
                if (written + linux_reclen > out.len) {
                    return if (written == 0) Errno.EINVAL else written;
                }

                const rec_ptr = out.ptr + written;
                std.mem.writeInt(u64, rec_ptr[0..8], de.ino, .little);
                std.mem.writeInt(i64, rec_ptr[8..16], @bitCast(de.off), .little);
                std.mem.writeInt(u16, rec_ptr[16..18], @intCast(linux_reclen), .little);
                rec_ptr[18] = @truncate(de.dtype);
                @memcpy(rec_ptr[19 .. 19 + nm.len], nm);
                @memset(rec_ptr[19 + nm.len .. linux_reclen], 0);

                written += linux_reclen;
                cookie_inout.* = de.off;
                pos += rec_span;
                progressed = true;
            }
            if (!progressed or pos < reply.len) break;
        }
        return written;
    }

    pub const ResolvedNode = struct {
        nodeid: u64,
        attr: fuse.FuseAttr,
    };

    pub fn resolvePathFrom(
        self: *VirtioFsClient,
        start_nodeid: u64,
        raw_path: []const u8,
        follow_final: bool,
    ) Errno!ResolvedNode {
        var path_buf: [MAX_PATH_BUF]u8 = undefined;
        var next_buf: [MAX_PATH_BUF]u8 = undefined;
        var link_buf: [MAX_PATH_BUF]u8 = undefined;

        if (raw_path.len > path_buf.len) return Errno.ENAMETOOLONG;
        @memcpy(path_buf[0..raw_path.len], raw_path);
        var path_len: usize = raw_path.len;

        var cur_id: u64 = if (raw_path.len > 0 and raw_path[0] == '/') fuse.FUSE_ROOT_ID else start_nodeid;
        var parent_stack: [32]u64 = undefined;
        var stack_top: usize = 1;
        parent_stack[0] = cur_id;

        var sym_depth: usize = 0;
        var pos: usize = 0;

        while (true) {
            while (pos < path_len and path_buf[pos] == '/') : (pos += 1) {}
            if (pos >= path_len) {
                const attr = try self.getattr(cur_id);
                return .{ .nodeid = cur_id, .attr = attr };
            }

            const seg_start = pos;
            while (pos < path_len and path_buf[pos] != '/') : (pos += 1) {}
            const seg = path_buf[seg_start..pos];

            var look_rest = pos;
            while (look_rest < path_len and path_buf[look_rest] == '/') : (look_rest += 1) {}
            const has_more = look_rest < path_len;

            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                if (stack_top > 1) {
                    stack_top -= 1;
                    cur_id = parent_stack[stack_top - 1];
                } else if (cur_id != fuse.FUSE_ROOT_ID) {
                    const up = self.lookup(cur_id, "..") catch fuse.FuseEntryOut{ .nodeid = fuse.FUSE_ROOT_ID };
                    cur_id = if (up.nodeid != 0) up.nodeid else fuse.FUSE_ROOT_ID;
                    parent_stack[0] = cur_id;
                }
                continue;
            }

            const child = try self.lookup(cur_id, seg);
            if (fuse.isSymlinkMode(child.attr.mode) and (has_more or follow_final)) {
                if (sym_depth >= MAX_SYMLINK_DEPTH) return Errno.ELOOP;
                sym_depth += 1;

                const tlen = try self.readlink(child.nodeid, &link_buf);
                if (tlen == 0) return Errno.ENOENT;

                const rem_slice = path_buf[look_rest..path_len];
                if (tlen > next_buf.len) return Errno.ENAMETOOLONG;
                @memcpy(next_buf[0..tlen], link_buf[0..tlen]);
                var npos: usize = tlen;
                if (rem_slice.len > 0) {
                    if (npos > 0 and next_buf[npos - 1] != '/') {
                        if (npos + 1 > next_buf.len) return Errno.ENAMETOOLONG;
                        next_buf[npos] = '/';
                        npos += 1;
                    }
                    if (npos + rem_slice.len > next_buf.len) return Errno.ENAMETOOLONG;
                    @memcpy(next_buf[npos .. npos + rem_slice.len], rem_slice);
                    npos += rem_slice.len;
                }

                @memcpy(path_buf[0..npos], next_buf[0..npos]);
                path_len = npos;
                pos = 0;
                if (link_buf[0] == '/') {
                    cur_id = fuse.FUSE_ROOT_ID;
                    stack_top = 1;
                    parent_stack[0] = fuse.FUSE_ROOT_ID;
                }
                continue;
            }

            if (has_more and !fuse.isDirMode(child.attr.mode)) {
                return Errno.ENOTDIR;
            }
            cur_id = child.nodeid;
            if (stack_top < parent_stack.len) {
                parent_stack[stack_top] = cur_id;
                stack_top += 1;
            }
        }
    }

    pub const ParentTarget = struct {
        parent_nodeid: u64,
        leaf_len: usize,
        leaf_buf: [256]u8 = @splat(0),

        pub fn leaf(self: *const ParentTarget) []const u8 {
            return self.leaf_buf[0..self.leaf_len];
        }
    };

    pub fn resolveParentFrom(self: *VirtioFsClient, start_nodeid: u64, raw_path: []const u8) Errno!ParentTarget {
        var trimmed = raw_path;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/")) return Errno.EINVAL;

        const slash_idx = std.mem.findScalarLast(u8, trimmed, '/');
        const parent_part = if (slash_idx) |si| (if (si == 0) "/" else trimmed[0..si]) else "";
        const leaf_part = if (slash_idx) |si| trimmed[si + 1 ..] else trimmed;

        if (leaf_part.len == 0 or leaf_part.len >= 256) return Errno.EINVAL;
        if (std.mem.eql(u8, leaf_part, ".") or std.mem.eql(u8, leaf_part, "..")) return Errno.EINVAL;

        const parent_res = try self.resolvePathFrom(start_nodeid, parent_part, true);
        if (!fuse.isDirMode(parent_res.attr.mode)) return Errno.ENOTDIR;

        var res = ParentTarget{
            .parent_nodeid = parent_res.nodeid,
            .leaf_len = leaf_part.len,
        };
        @memcpy(res.leaf_buf[0..leaf_part.len], leaf_part);
        return res;
    }

    pub fn allocHandle(self: *VirtioFsClient, nodeid: u64, fh: u64, is_dir: bool, flags: u32) Errno!usize {
        for (&self.handles, 0..) |*h, idx| {
            if (!h.in_use) {
                h.* = .{
                    .in_use = true,
                    .ref_count = 1,
                    .nodeid = nodeid,
                    .fh = fh,
                    .is_dir = is_dir,
                    .flags = flags,
                    .dir_cookie = 0,
                };
                return idx;
            }
        }
        return Errno.EMFILE;
    }

    pub fn retainHandle(self: *VirtioFsClient, idx: usize) void {
        if (idx < MAX_HANDLES and self.handles[idx].in_use) {
            self.handles[idx].ref_count += 1;
        }
    }

    pub fn closeHandle(self: *VirtioFsClient, idx: usize) void {
        if (idx >= MAX_HANDLES or !self.handles[idx].in_use) return;
        const h = &self.handles[idx];
        if (h.ref_count > 1) {
            h.ref_count -= 1;
            return;
        }
        if (!h.is_dir) {
            self.flushNode(h.nodeid, h.fh) catch {};
        }
        self.releaseNode(h.nodeid, h.fh, h.is_dir, h.flags) catch {};
        h.* = .{};
    }

    pub fn openCount(self: *const VirtioFsClient) usize {
        var c: usize = 0;
        for (&self.handles) |*h| {
            if (h.in_use) c += 1;
        }
        return c;
    }
};

// =============================================================================
// Kernel Mount Adapter, TicketSpinLock(.inode), VfsOps & FileOps
// =============================================================================

pub const VirtioFsTelemetry = struct {
    mounted: bool = false,
    mountpoint_buf: [64]u8 = @splat(0),
    mountpoint_len: usize = 0,
    tag_buf: [36]u8 = @splat(0),
    tag_len: usize = 0,
    mode_str: []const u8 = "none",
    irq_mode_str: []const u8 = "none",
    peer_major: u32 = 0,
    peer_minor: u32 = 0,
    max_write: u32 = 0,
    open_handles: usize = 0,
    irq_count: u64 = 0,
    fuse_requests: u64 = 0,
    fuse_errors: u64 = 0,
    bytes_read: u64 = 0,
    bytes_written: u64 = 0,

    pub fn mountpoint(self: *const VirtioFsTelemetry) []const u8 {
        return self.mountpoint_buf[0..self.mountpoint_len];
    }

    pub fn tag(self: *const VirtioFsTelemetry) []const u8 {
        return self.tag_buf[0..self.tag_len];
    }
};

var virtiofs_lock: spinlock.TicketSpinLock = .init(.inode);
var active_client: ?VirtioFsClient = null;
var mounted_flag: std.atomic.Value(bool) = .init(false);
var mount_prefix_buf: [64]u8 = @splat(0);
var mount_prefix_len: usize = 0;
var mount_tag_buf: [36]u8 = @splat(0);
var mount_tag_len: usize = 0;

pub fn isMounted() bool {
    return mounted_flag.load(.acquire);
}

fn activeClientLocked() ?*VirtioFsClient {
    return if (active_client) |*c| c else null;
}

pub fn mountPrefix() []const u8 {
    return mount_prefix_buf[0..mount_prefix_len];
}

pub fn mountTag() []const u8 {
    return if (mount_tag_len > 0) mount_tag_buf[0..mount_tag_len] else "virtiofs";
}

pub fn stripMountPrefix(norm_path: []const u8) ?[]const u8 {
    if (!isMounted()) return null;
    const pfx = mountPrefix();
    if (std.mem.eql(u8, norm_path, pfx)) return "";
    if (norm_path.len > pfx.len and norm_path[pfx.len] == '/' and std.mem.startsWith(u8, norm_path, pfx)) {
        return norm_path[pfx.len + 1 ..];
    }
    return null;
}

pub fn mountHost(tag_str: []const u8, target_canonical: []const u8) Errno!void {
    if (!virtio_fs.isReady()) return Errno.ENODEV;
    const norm_target = vfs.normalizePath(target_canonical);
    if (norm_target.len == 0 or norm_target.len > mount_prefix_buf.len) return Errno.EINVAL;

    var mounted = false;
    {
        virtiofs_lock.acquire();
        defer virtiofs_lock.release();
        if (active_client != null) return Errno.EBUSY;

        @memcpy(mount_prefix_buf[0..norm_target.len], norm_target);
        mount_prefix_len = norm_target.len;
        const effective_tag = if (tag_str.len > 0) tag_str else virtio_fs.transport().getTag(virtio_fs.transport().ctx);
        const tlen = @min(effective_tag.len, mount_tag_buf.len);
        @memcpy(mount_tag_buf[0..tlen], effective_tag[0..tlen]);
        mount_tag_len = tlen;

        active_client = try VirtioFsClient.init(heap.allocator(), virtio_fs.transport());
        mounted_flag.store(true, .release);
        mounted = true;
    }

    if (mounted) {
        vfs.mountTable().mount(vfs.activeAllocator(), norm_target, "virtiofs", &VIRTIOFS_VFS_OPS, null) catch |err| {
            virtiofs_lock.acquire();
            defer virtiofs_lock.release();
            if (active_client) |*c| c.deinit();
            active_client = null;
            mounted_flag.store(false, .release);
            return err;
        };
    }
}

pub fn unmountHost() Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();

    const c = activeClientLocked() orelse return Errno.EINVAL;
    if (c.openCount() > 0) return Errno.EBUSY;
    c.deinit();
    active_client = null;
    mounted_flag.store(false, .release);
    vfs.mountTable().unmount(mountPrefix()) catch {};
}

pub fn formatFullPath(rel_path: []const u8, out: *[vfs.MAX_PATH_LEN]u8) Errno![]const u8 {
    const pfx = mountPrefix();
    if (rel_path.len == 0) {
        @memcpy(out[0..pfx.len], pfx);
        return out[0..pfx.len];
    }
    if (pfx.len + 1 + rel_path.len > out.len) return Errno.ENAMETOOLONG;
    @memcpy(out[0..pfx.len], pfx);
    out[pfx.len] = '/';
    @memcpy(out[pfx.len + 1 .. pfx.len + 1 + rel_path.len], rel_path);
    return out[0 .. pfx.len + 1 + rel_path.len];
}

pub const OpenResult = struct {
    handle_idx: usize,
    nodeid: u64,
    mode: u32,
};

pub fn openFromDir(start_nodeid_opt: ?u64, rel_path: []const u8, flags: u32, mode: u32) Errno!OpenResult {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const start_id = start_nodeid_opt orelse fuse.FUSE_ROOT_ID;

    const creat = (flags & vfs.O_CREAT) != 0;
    const excl = (flags & vfs.O_EXCL) != 0;
    const trunc = (flags & vfs.O_TRUNC) != 0;
    const is_dir_req = (flags & vfs.O_DIRECTORY) != 0;

    const res = c.resolvePathFrom(start_id, rel_path, true) catch |err| {
        if (err == Errno.ENOENT and creat and !is_dir_req) {
            const pt = try c.resolveParentFrom(start_id, rel_path);
            const created = try c.createNode(pt.parent_nodeid, pt.leaf(), flags, mode);
            const h_idx = c.allocHandle(created.entry.nodeid, created.open.fh, false, flags) catch |herr| {
                c.releaseNode(created.entry.nodeid, created.open.fh, false, flags) catch {};
                return herr;
            };
            return .{ .handle_idx = h_idx, .nodeid = created.entry.nodeid, .mode = created.entry.attr.mode };
        }
        return err;
    };

    if (creat and excl) return Errno.EEXIST;
    const is_dir = fuse.isDirMode(res.attr.mode);
    if (is_dir_req and !is_dir) return Errno.ENOTDIR;
    if (is_dir and ((flags & 0x03) == vfs.O_WRONLY or (flags & 0x03) == vfs.O_RDWR)) {
        return Errno.EISDIR;
    }

    const open_res = try c.openNode(res.nodeid, flags & ~vfs.O_TRUNC, is_dir);
    if (trunc and !is_dir) {
        _ = c.setattrSize(res.nodeid, open_res.fh, 0) catch |terr| {
            c.releaseNode(res.nodeid, open_res.fh, false, flags) catch {};
            return terr;
        };
    }

    const h_idx = c.allocHandle(res.nodeid, open_res.fh, is_dir, flags) catch |herr| {
        c.releaseNode(res.nodeid, open_res.fh, is_dir, flags) catch {};
        return herr;
    };
    return .{ .handle_idx = h_idx, .nodeid = res.nodeid, .mode = res.attr.mode };
}

pub fn statPath(start_nodeid_opt: ?u64, rel_path: []const u8, nofollow: bool, out: *linux.LinuxStat) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const res = try c.resolvePathFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path, !nofollow);
    fuse.attrToLinuxStat(&res.attr, out);
}

pub fn mkdirFromDir(start_nodeid_opt: ?u64, rel_path: []const u8, mode: u32) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const pt = try c.resolveParentFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path);
    _ = try c.mkdir(pt.parent_nodeid, pt.leaf(), mode);
}

pub fn unlinkFromDir(start_nodeid_opt: ?u64, rel_path: []const u8, remove_dir: bool) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const pt = try c.resolveParentFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path);
    try c.unlink(pt.parent_nodeid, pt.leaf(), remove_dir);
}

pub fn symlinkFromDir(start_nodeid_opt: ?u64, target: []const u8, link_rel: []const u8) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const pt = try c.resolveParentFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, link_rel);
    _ = try c.symlink(pt.parent_nodeid, pt.leaf(), target);
}

pub fn readlinkFromDir(start_nodeid_opt: ?u64, rel_path: []const u8, out: []u8) Errno!usize {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const res = try c.resolvePathFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path, false);
    if (!fuse.isSymlinkMode(res.attr.mode)) return Errno.EINVAL;
    return c.readlink(res.nodeid, out);
}

pub fn renameBetween(
    old_start_opt: ?u64,
    old_rel: []const u8,
    new_start_opt: ?u64,
    new_rel: []const u8,
    flags: u32,
) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const opt = try c.resolveParentFrom(old_start_opt orelse fuse.FUSE_ROOT_ID, old_rel);
    const npt = try c.resolveParentFrom(new_start_opt orelse fuse.FUSE_ROOT_ID, new_rel);
    try c.rename(opt.parent_nodeid, opt.leaf(), npt.parent_nodeid, npt.leaf(), flags);
}

pub fn truncatePath(start_nodeid_opt: ?u64, rel_path: []const u8, length: usize) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const res = try c.resolvePathFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path, true);
    if (fuse.isDirMode(res.attr.mode)) return Errno.EISDIR;
    _ = try c.setattrSize(res.nodeid, null, @intCast(length));
}

pub fn ftruncateHandle(handle_idx: usize, length: usize) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    if (handle_idx >= MAX_HANDLES or !c.handles[handle_idx].in_use) return Errno.EBADF;
    const h = &c.handles[handle_idx];
    if (h.is_dir) return Errno.EINVAL;
    _ = try c.setattrSize(h.nodeid, h.fh, @intCast(length));
}

pub fn pwriteHandle(handle_idx: usize, src: []const u8, pos: usize) Errno!usize {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    if (handle_idx >= MAX_HANDLES or !c.handles[handle_idx].in_use) return Errno.EBADF;
    const h = &c.handles[handle_idx];
    if (h.is_dir) return Errno.EISDIR;
    return c.writeData(h.nodeid, h.fh, @intCast(pos), src);
}

pub fn fsyncHandle(handle_idx: usize) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    if (handle_idx >= MAX_HANDLES or !c.handles[handle_idx].in_use) return Errno.EBADF;
    const h = &c.handles[handle_idx];
    try c.fsyncNode(h.nodeid, h.fh, h.is_dir);
}

pub fn resolveDirNode(start_nodeid_opt: ?u64, rel_path: []const u8) Errno!u64 {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const res = try c.resolvePathFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path, true);
    if (!fuse.isDirMode(res.attr.mode)) return Errno.ENOTDIR;
    return res.nodeid;
}

pub fn accessPath(start_nodeid_opt: ?u64, rel_path: []const u8) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    _ = try c.resolvePathFrom(start_nodeid_opt orelse fuse.FUSE_ROOT_ID, rel_path, true);
}

pub fn isDirHandle(handle_idx: usize) bool {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return false;
    if (handle_idx >= MAX_HANDLES or !c.handles[handle_idx].in_use) return false;
    return c.handles[handle_idx].is_dir;
}

pub fn handleNodeId(handle_idx: usize) ?u64 {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return null;
    if (handle_idx >= MAX_HANDLES or !c.handles[handle_idx].in_use) return null;
    return c.handles[handle_idx].nodeid;
}

pub fn getTelemetry() VirtioFsTelemetry {
    const drv = virtio_fs.getTelemetry();
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();

    var tel = VirtioFsTelemetry{
        .mounted = false,
        .mode_str = drv.mode_str,
        .irq_mode_str = drv.irq_mode_str,
        .irq_count = drv.irq_count,
    };
    const tlen = @min(drv.tag_len, tel.tag_buf.len);
    @memcpy(tel.tag_buf[0..tlen], drv.tag_buf[0..tlen]);
    tel.tag_len = tlen;

    if (activeClientLocked()) |c| {
        tel.mounted = true;
        tel.mountpoint_len = mount_prefix_len;
        @memcpy(tel.mountpoint_buf[0..mount_prefix_len], mount_prefix_buf[0..mount_prefix_len]);
        tel.peer_major = c.peer_major;
        tel.peer_minor = c.peer_minor;
        tel.max_write = c.max_write;
        tel.open_handles = c.openCount();
        tel.fuse_requests = c.fuse_requests;
        tel.fuse_errors = c.fuse_errors;
        tel.bytes_read = c.bytes_read;
        tel.bytes_written = c.bytes_written;
    }
    return tel;
}

// --- FileOps & VfsOps Bindings ---

fn vfsRead(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return .{ .err = Errno.EIO };
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return .{ .err = Errno.EBADF };
    const h = &c.handles[entry.node_idx];
    if (h.is_dir) return .{ .err = Errno.EISDIR };

    const n = c.readData(h.nodeid, h.fh, entry.offset, dst) catch |err| return .{ .err = err };
    if (n == 0) return .eof;
    entry.offset += n;
    return .{ .bytes = n };
}

fn vfsWrite(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if ((entry.flags & 0x03) == vfs.O_RDONLY) return .{ .err = Errno.EBADF };
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return .{ .err = Errno.EIO };
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return .{ .err = Errno.EBADF };
    const h = &c.handles[entry.node_idx];
    if (h.is_dir) return .{ .err = Errno.EISDIR };

    const write_off: u64 = if ((entry.flags & vfs.O_APPEND) != 0) blk: {
        const attr = c.getattr(h.nodeid) catch |err| return .{ .err = err };
        break :blk attr.size;
    } else entry.offset;

    const n = c.writeData(h.nodeid, h.fh, write_off, src) catch |err| return .{ .err = err };
    entry.offset = @as(usize, @intCast(write_off)) + n;
    return .{ .bytes = n };
}

fn vfsPread(fd_ctx: *const anyopaque, dst: []u8, offset: usize) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return .{ .err = Errno.EIO };
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return .{ .err = Errno.EBADF };
    const h = &c.handles[entry.node_idx];
    if (h.is_dir) return .{ .err = Errno.EISDIR };

    const n = c.readData(h.nodeid, h.fh, offset, dst) catch |err| return .{ .err = err };
    if (n == 0) return .eof;
    return .{ .bytes = n };
}

fn vfsLseek(fd_ctx: *anyopaque, offset: i64, whence: u32) Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.EIO;
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return Errno.EBADF;
    const h = &c.handles[entry.node_idx];

    const attr = try c.getattr(h.nodeid);
    const fsize: i64 = @intCast(attr.size);
    const curr: i64 = @intCast(entry.offset);
    const next_off: i64 = switch (whence) {
        linux.SEEK_SET => offset,
        linux.SEEK_CUR => curr + offset,
        linux.SEEK_END => fsize + offset,
        else => return Errno.EINVAL,
    };
    if (next_off < 0) return Errno.EINVAL;
    entry.offset = @intCast(next_off);
    return @intCast(next_off);
}

fn vfsStat(fd_ctx: *const anyopaque, out: *linux.LinuxStat) Errno!void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.EIO;
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return Errno.EBADF;
    const attr = try c.getattr(c.handles[entry.node_idx].nodeid);
    fuse.attrToLinuxStat(&attr, out);
}

fn vfsGetdents(fd_ctx: *anyopaque, out: []u8) Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.EIO;
    if (entry.node_idx >= MAX_HANDLES or !c.handles[entry.node_idx].in_use) return Errno.EBADF;
    const h = &c.handles[entry.node_idx];
    if (!h.is_dir) return Errno.ENOTDIR;
    const n = try c.readDir64(h.nodeid, h.fh, &h.dir_cookie, out);
    entry.offset = @intCast(h.dir_cookie);
    return n;
}

fn vfsIoctl(_: *anyopaque, _: usize, _: usize) Errno!usize {
    return Errno.ENOTTY;
}

fn vfsRetain(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    if (activeClientLocked()) |c| c.retainHandle(entry.node_idx);
}

fn vfsClose(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    if (activeClientLocked()) |c| c.closeHandle(entry.node_idx);
    return null;
}

pub const VIRTIOFS_FILE_OPS: ops.FileOps = .{
    .read = vfsRead,
    .write = vfsWrite,
    .pread = vfsPread,
    .lseek = vfsLseek,
    .stat = vfsStat,
    .getdents = vfsGetdents,
    .ioctl = vfsIoctl,
    .retain = vfsRetain,
    .close = vfsClose,
};

fn virtioVfsLookup(_: ?*anyopaque, rel_path: []const u8) ?usize {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return null;
    const res = c.resolvePathFrom(fuse.FUSE_ROOT_ID, rel_path, true) catch return null;
    return @intCast(res.nodeid);
}

fn virtioVfsCreate(_: ?*anyopaque, rel_path: []const u8, mode: u32) Errno!usize {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const pt = try c.resolveParentFrom(fuse.FUSE_ROOT_ID, rel_path);
    if (fuse.isDirMode(mode)) {
        const res = try c.mkdir(pt.parent_nodeid, pt.leaf(), mode);
        return @intCast(res.nodeid);
    }
    const created = try c.createNode(pt.parent_nodeid, pt.leaf(), vfs.O_CREAT | vfs.O_RDWR, mode);
    c.releaseNode(created.entry.nodeid, created.open.fh, false, vfs.O_RDWR) catch {};
    return @intCast(created.entry.nodeid);
}

fn virtioVfsUnlink(_: ?*anyopaque, rel_path: []const u8, remove_dir: bool) Errno!void {
    return unlinkFromDir(null, rel_path, remove_dir);
}

fn virtioVfsStat(_: ?*anyopaque, nodeid_raw: usize, out: *linux.LinuxStat) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const attr = try c.getattr(@intCast(nodeid_raw));
    fuse.attrToLinuxStat(&attr, out);
}

fn virtioVfsTruncate(_: ?*anyopaque, nodeid_raw: usize) Errno!void {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    _ = try c.setattrSize(@intCast(nodeid_raw), null, 0);
}

fn virtioVfsReaddir(_: ?*anyopaque, nodeid_raw: usize, cursor: *usize, out: []u8) Errno!usize {
    virtiofs_lock.acquire();
    defer virtiofs_lock.release();
    const c = activeClientLocked() orelse return Errno.ENODEV;
    const nodeid: u64 = @intCast(nodeid_raw);
    const open_res = try c.openNode(nodeid, vfs.O_RDONLY, true);
    defer c.releaseNode(nodeid, open_res.fh, true, vfs.O_RDONLY) catch {};
    var cookie: u64 = @intCast(cursor.*);
    const n = try c.readDir64(nodeid, open_res.fh, &cookie, out);
    cursor.* = @intCast(cookie);
    return n;
}

fn virtioVfsSync(_: ?*anyopaque) Errno!void {
    return;
}

fn virtioVfsUnmount(_: ?*anyopaque) Errno!void {
    return unmountHost();
}

pub const VIRTIOFS_VFS_OPS: ops.VfsOps = .{
    .name = "virtiofs",
    .lookup = virtioVfsLookup,
    .create = virtioVfsCreate,
    .unlink = virtioVfsUnlink,
    .stat = virtioVfsStat,
    .truncate = virtioVfsTruncate,
    .readdir = virtioVfsReaddir,
    .sync = virtioVfsSync,
    .unmount = virtioVfsUnmount,
};
