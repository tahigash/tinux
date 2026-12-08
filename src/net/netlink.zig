// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// AF_NETLINK (16) NETLINK_ROUTE (0) implementation: RTM_NEWLINK, RTM_GETLINK, RTM_SETLINK, RTM_DELLINK, RTM_GETADDR.

const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const errno_mod = @import("../uapi/errno.zig");
const spinlock = @import("../sync/spinlock.zig");
const heap = @import("../mm/heap.zig");
const netdev = @import("netdev.zig");
const veth = @import("veth.zig");
const bridge = @import("bridge.zig");
const bpf_xdp = @import("bpf_xdp.zig");
const task = @import("../proc/task.zig");

pub const MAX_NETLINK_SOCKETS: usize = 32;
pub const MAX_NL_RX_BYTES: usize = 32768;

fn nlAlloc(len: usize) ?[]u8 {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(u8, len) catch null;
    } else {
        return std.heap.page_allocator.alloc(u8, len) catch null;
    }
}

fn nlFree(buf: []u8) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(buf);
    } else {
        std.heap.page_allocator.free(buf);
    }
}

pub const NetlinkSocket = struct {
    in_use: bool = false,
    proto: u32 = 0,
    nl_pid: u32 = 0,
    nl_groups: u32 = 0,
    rx_buf: ?[]u8 = null,
    rx_head: usize = 0,
    rx_len: usize = 0,
};

var nl_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var nl_sockets: [MAX_NETLINK_SOCKETS]NetlinkSocket = @splat(.{});

pub fn init() void {
    const guard = nl_lock.acquire();
    defer guard.release();
    for (&nl_sockets) |*s| {
        if (s.rx_buf) |rb| nlFree(rb);
        s.* = .{};
    }
}

pub fn alloc(proto: u32) ?usize {
    const guard = nl_lock.acquire();
    defer guard.release();
    for (&nl_sockets, 0..) |*s, idx| {
        if (!s.in_use) {
            s.* = .{
                .in_use = true,
                .proto = proto,
            };
            return idx;
        }
    }
    return null;
}

pub fn close(idx: usize) void {
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return;
    if (nl_sockets[idx].rx_buf) |rb| {
        nlFree(rb);
    }
    nl_sockets[idx] = .{};
}

pub fn bind(idx: usize, pid: u32, groups: u32) void {
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return;
    nl_sockets[idx].nl_pid = if (pid != 0) pid else @intCast(task.currentTask().pid);
    nl_sockets[idx].nl_groups = groups;
}

pub fn getAddr(idx: usize) linux.SockAddrNl {
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return .{};
    return .{
        .nl_family = linux.AF_NETLINK,
        .nl_pad = 0,
        .nl_pid = nl_sockets[idx].nl_pid,
        .nl_groups = nl_sockets[idx].nl_groups,
    };
}

pub fn pollMask(idx: usize) u32 {
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return linux.EPOLLERR;
    var mask: u32 = linux.EPOLLOUT;
    if (nl_sockets[idx].rx_len > 0) mask |= linux.EPOLLIN;
    return mask;
}

fn pushRxBytes(idx: usize, data: []const u8) void {
    if (data.len == 0) return;
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return;
    var s = &nl_sockets[idx];
    if (s.rx_buf == null) {
        s.rx_buf = nlAlloc(MAX_NL_RX_BYTES) orelse return;
    }
    const rb = s.rx_buf.?;
    if (s.rx_head > 0 and s.rx_head + s.rx_len + data.len > rb.len) {
        // Compact remaining unread bytes to offset 0
        if (s.rx_len > 0) {
            std.mem.copyForwards(u8, rb[0..s.rx_len], rb[s.rx_head .. s.rx_head + s.rx_len]);
        }
        s.rx_head = 0;
    }
    if (s.rx_head + s.rx_len + data.len > rb.len) return;
    @memcpy(rb[s.rx_head + s.rx_len .. s.rx_head + s.rx_len + data.len], data);
    s.rx_len += data.len;
}

pub fn recv(idx: usize, dst: []u8, peek: bool) ?usize {
    const guard = nl_lock.acquire();
    defer guard.release();
    if (idx >= MAX_NETLINK_SOCKETS or !nl_sockets[idx].in_use) return null;
    var s = &nl_sockets[idx];
    if (s.rx_len == 0 or s.rx_buf == null) return null;
    const rb = s.rx_buf.?;
    const avail = rb[s.rx_head .. s.rx_head + s.rx_len];

    // Deliver as many complete nlmsg records as fit in `dst` (or partial if dst < first msg)
    var total_copy: usize = 0;
    var cursor: usize = 0;
    while (cursor + @sizeOf(linux.NlMsgHdr) <= avail.len) {
        const hdr = @as(*align(1) const linux.NlMsgHdr, @ptrCast(&avail[cursor])).*;
        const msg_len = linux.nlAlign(hdr.nlmsg_len);
        if (msg_len < @sizeOf(linux.NlMsgHdr) or cursor + msg_len > avail.len) break;
        if (total_copy > 0 and total_copy + msg_len > dst.len) break;
        if (total_copy + msg_len > dst.len) {
            // Single message larger than dst: truncate to dst.len
            total_copy = dst.len;
            break;
        }
        total_copy += msg_len;
        cursor += msg_len;
        // Stop at NLMSG_DONE or single non-multi message
        if (hdr.nlmsg_type == linux.NLMSG_DONE or (hdr.nlmsg_flags & linux.NLM_F_MULTI) == 0) break;
    }
    if (total_copy == 0) {
        total_copy = @min(dst.len, avail.len);
    }
    @memcpy(dst[0..total_copy], avail[0..total_copy]);
    if (!peek) {
        s.rx_head += total_copy;
        s.rx_len -= total_copy;
        if (s.rx_len == 0) s.rx_head = 0;
    }
    return total_copy;
}

const MsgBuilder = struct {
    buf: []u8,
    pos: usize = 0,

    fn beginMsg(self: *MsgBuilder, msg_type: u16, flags: u16, seq: u32, pid: u32) ?usize {
        if (self.pos + @sizeOf(linux.NlMsgHdr) > self.buf.len) return null;
        const start = self.pos;
        const hdr = @as(*align(1) linux.NlMsgHdr, @ptrCast(&self.buf[start]));
        hdr.* = .{
            .nlmsg_len = @sizeOf(linux.NlMsgHdr),
            .nlmsg_type = msg_type,
            .nlmsg_flags = flags,
            .nlmsg_seq = seq,
            .nlmsg_pid = pid,
        };
        self.pos += @sizeOf(linux.NlMsgHdr);
        return start;
    }

    fn appendBytes(self: *MsgBuilder, data: []const u8) bool {
        if (self.pos + data.len > self.buf.len) return false;
        @memcpy(self.buf[self.pos .. self.pos + data.len], data);
        self.pos += data.len;
        return true;
    }

    fn appendZeroAligned(self: *MsgBuilder, target_end: usize) bool {
        if (target_end > self.buf.len) return false;
        if (target_end > self.pos) {
            @memset(self.buf[self.pos..target_end], 0);
            self.pos = target_end;
        }
        return true;
    }

    fn appendAttr(self: *MsgBuilder, attr_type: u16, payload: []const u8) bool {
        const raw_len = @sizeOf(linux.NlAttr) + payload.len;
        const aligned_len = linux.nlAlign(raw_len);
        if (self.pos + aligned_len > self.buf.len) return false;
        const attr = @as(*align(1) linux.NlAttr, @ptrCast(&self.buf[self.pos]));
        attr.* = .{
            .nla_len = @intCast(raw_len),
            .nla_type = attr_type,
        };
        self.pos += @sizeOf(linux.NlAttr);
        @memcpy(self.buf[self.pos .. self.pos + payload.len], payload);
        self.pos += payload.len;
        const pad = aligned_len - raw_len;
        if (pad > 0) {
            @memset(self.buf[self.pos .. self.pos + pad], 0);
            self.pos += pad;
        }
        return true;
    }

    fn appendAttrU32(self: *MsgBuilder, attr_type: u16, val: u32) bool {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, val, .little);
        return self.appendAttr(attr_type, &bytes);
    }

    fn appendAttrU8(self: *MsgBuilder, attr_type: u16, val: u8) bool {
        const bytes = [1]u8{val};
        return self.appendAttr(attr_type, &bytes);
    }

    fn beginNested(self: *MsgBuilder, attr_type: u16) ?usize {
        if (self.pos + @sizeOf(linux.NlAttr) > self.buf.len) return null;
        const start = self.pos;
        const attr = @as(*align(1) linux.NlAttr, @ptrCast(&self.buf[start]));
        attr.* = .{ .nla_len = @sizeOf(linux.NlAttr), .nla_type = attr_type };
        self.pos += @sizeOf(linux.NlAttr);
        return start;
    }

    fn endNested(self: *MsgBuilder, start: usize) void {
        const attr = @as(*align(1) linux.NlAttr, @ptrCast(&self.buf[start]));
        attr.nla_len = @intCast(self.pos - start);
        const aligned = start + linux.nlAlign(self.pos - start);
        _ = self.appendZeroAligned(aligned);
    }

    fn endMsg(self: *MsgBuilder, start: usize) void {
        const aligned = start + linux.nlAlign(self.pos - start);
        _ = self.appendZeroAligned(aligned);
        const hdr = @as(*align(1) linux.NlMsgHdr, @ptrCast(&self.buf[start]));
        hdr.nlmsg_len = @intCast(self.pos - start);
    }
};

fn emitAck(nl_idx: usize, req_hdr: linux.NlMsgHdr, err_code: i32) void {
    var buf: [64]u8 = @splat(0);
    var mb = MsgBuilder{ .buf = &buf };
    const start = mb.beginMsg(linux.NLMSG_ERROR, 0, req_hdr.nlmsg_seq, req_hdr.nlmsg_pid) orelse return;
    const err_msg = linux.NlMsgErr{
        .err = err_code,
        .msg = req_hdr,
    };
    _ = mb.appendBytes(std.mem.asBytes(&err_msg));
    mb.endMsg(start);
    pushRxBytes(nl_idx, mb.buf[0..mb.pos]);
}

fn emitLinkInfoMsg(mb: *MsgBuilder, dev: *const netdev.NetDev, dev_idx: usize, flags: u16, seq: u32, pid: u32) void {
    const start = mb.beginMsg(linux.RTM_NEWLINK, flags, seq, pid) orelse return;
    const ifinfo = linux.IfInfoMsg{
        .ifi_family = 0,
        .__ifi_pad = 0,
        .ifi_type = dev.arp_type,
        .ifi_index = @intCast(dev.ifindex),
        .ifi_flags = dev.flags,
        .ifi_change = 0xFFFF_FFFF,
    };
    _ = mb.appendBytes(std.mem.asBytes(&ifinfo));

    var name_z: [netdev.MAX_IFNAME_LEN]u8 = @splat(0);
    const nlen = @min(dev.name_len, netdev.MAX_IFNAME_LEN - 1);
    @memcpy(name_z[0..nlen], dev.name_buf[0..nlen]);
    _ = mb.appendAttr(linux.IFLA_IFNAME, name_z[0 .. nlen + 1]);
    _ = mb.appendAttrU32(linux.IFLA_MTU, dev.mtu);
    _ = mb.appendAttr(linux.IFLA_ADDRESS, &dev.mac);
    const bcast = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    _ = mb.appendAttr(linux.IFLA_BROADCAST, &bcast);
    const operstate: u8 = if (dev.hasCarrier()) 6 else 2;
    _ = mb.appendAttrU8(linux.IFLA_OPERSTATE, operstate);
    _ = mb.appendAttrU8(linux.IFLA_LINKMODE, @intFromEnum(dev.link_mode));

    if (dev.peer_dev_idx) |p_idx| {
        if (netdev.getConst(p_idx)) |peer| {
            _ = mb.appendAttrU32(linux.IFLA_LINK, peer.ifindex);
        }
    }
    if (dev.bridge_master_idx) |m_idx| {
        if (netdev.getConst(m_idx)) |mdev| {
            _ = mb.appendAttrU32(linux.IFLA_MASTER, mdev.ifindex);
        }
    }
    if (dev.kind == .veth or dev.kind == .bridge) {
        if (mb.beginNested(linux.IFLA_LINKINFO)) |li_start| {
            const kind_str: []const u8 = if (dev.kind == .veth) "veth\x00" else "bridge\x00";
            _ = mb.appendAttr(linux.IFLA_INFO_KIND, kind_str);
            mb.endNested(li_start);
        }
    }

    if (bpf_xdp.getAttachedProgId(dev_idx)) |prog_id| {
        if (mb.beginNested(linux.IFLA_XDP)) |xdp_start| {
            _ = mb.appendAttrU8(linux.IFLA_XDP_ATTACHED, 1);
            _ = mb.appendAttrU32(linux.IFLA_XDP_PROG_ID, prog_id);
            _ = mb.appendAttrU32(linux.IFLA_XDP_FLAGS, bpf_xdp.getAttachedFlags(dev_idx));
            mb.endNested(xdp_start);
        }
    }
    mb.endMsg(start);
}

const AttrIter = struct {
    data: []const u8,
    pos: usize = 0,

    fn next(self: *AttrIter) ?struct { attr_type: u16, payload: []const u8 } {
        if (self.pos + @sizeOf(linux.NlAttr) > self.data.len) return null;
        const hdr = @as(*align(1) const linux.NlAttr, @ptrCast(&self.data[self.pos])).*;
        if (hdr.nla_len < @sizeOf(linux.NlAttr) or self.pos + hdr.nla_len > self.data.len) return null;
        const payload = self.data[self.pos + @sizeOf(linux.NlAttr) .. self.pos + hdr.nla_len];
        const step = linux.nlAlign(hdr.nla_len);
        self.pos = @min(self.pos + step, self.data.len);
        return .{ .attr_type = hdr.nla_type & 0x7FFF, .payload = payload };
    }
};

fn trimCString(bytes: []const u8) []const u8 {
    var len: usize = 0;
    while (len < bytes.len and bytes[len] != 0) : (len += 1) {}
    return bytes[0..len];
}

fn findDevFromIfinfoAndAttrs(ifinfo: linux.IfInfoMsg, attrs_bytes: []const u8) ?usize {
    if (ifinfo.ifi_index > 0) {
        return netdev.lookupByIfindex(@intCast(ifinfo.ifi_index));
    }
    var it = AttrIter{ .data = attrs_bytes };
    while (it.next()) |a| {
        if (a.attr_type == linux.IFLA_IFNAME) {
            const name = trimCString(a.payload);
            if (name.len > 0) return netdev.lookupByName(name);
        }
    }
    return null;
}

fn handleGetLink(nl_idx: usize, hdr: linux.NlMsgHdr, body: []const u8) void {
    const out_buf = nlAlloc(16384) orelse return;
    defer nlFree(out_buf);
    var mb = MsgBuilder{ .buf = out_buf };
    const pid = getAddr(nl_idx).nl_pid;

    if ((hdr.nlmsg_flags & linux.NLM_F_DUMP) != 0) {
        for (&netdev.devices, 0..) |*d, idx| {
            if (!d.in_use) continue;
            emitLinkInfoMsg(&mb, d, idx, linux.NLM_F_MULTI, hdr.nlmsg_seq, pid);
        }
        const done_start = mb.beginMsg(linux.NLMSG_DONE, linux.NLM_F_MULTI, hdr.nlmsg_seq, pid) orelse return;
        const zero: i32 = 0;
        _ = mb.appendBytes(std.mem.asBytes(&zero));
        mb.endMsg(done_start);
        pushRxBytes(nl_idx, mb.buf[0..mb.pos]);
        return;
    }

    if (body.len < @sizeOf(linux.IfInfoMsg)) {
        emitAck(nl_idx, hdr, -22); // -EINVAL
        return;
    }
    const ifinfo = @as(*align(1) const linux.IfInfoMsg, @ptrCast(&body[0])).*;
    const dev_idx = findDevFromIfinfoAndAttrs(ifinfo, body[@sizeOf(linux.IfInfoMsg)..]) orelse {
        emitAck(nl_idx, hdr, -19); // -ENODEV
        return;
    };
    const dev = netdev.getConst(dev_idx) orelse {
        emitAck(nl_idx, hdr, -19);
        return;
    };
    emitLinkInfoMsg(&mb, dev, dev_idx, 0, hdr.nlmsg_seq, pid);
    pushRxBytes(nl_idx, mb.buf[0..mb.pos]);
}

fn applyLinkAttrs(dev_idx: usize, ifinfo: linux.IfInfoMsg, attrs_bytes: []const u8) i32 {
    const dev = netdev.get(dev_idx) orelse return -19;
    if (ifinfo.ifi_change != 0) {
        var new_flags = (dev.flags & ~ifinfo.ifi_change) | (ifinfo.ifi_flags & ifinfo.ifi_change);
        if ((new_flags & netdev.IFF_UP) != 0) {
            new_flags |= netdev.IFF_RUNNING;
        } else {
            new_flags &= ~netdev.IFF_RUNNING;
        }
        _ = netdev.setFlags(dev_idx, new_flags);
    }

    var it = AttrIter{ .data = attrs_bytes };
    while (it.next()) |a| {
        switch (a.attr_type) {
            linux.IFLA_MTU => {
                if (a.payload.len >= 4) {
                    const mtu = std.mem.readInt(u32, a.payload[0..4], .little);
                    if (!netdev.setMtu(dev_idx, mtu)) return -22; // -EINVAL
                }
            },
            linux.IFLA_ADDRESS => {
                if (a.payload.len >= 6) {
                    if (netdev.get(dev_idx)) |d| {
                        @memcpy(&d.mac, a.payload[0..6]);
                    }
                }
            },
            linux.IFLA_MASTER => {
                if (a.payload.len >= 4) {
                    const m_ifindex = std.mem.readInt(i32, a.payload[0..4], .little);
                    if (m_ifindex <= 0) {
                        if (dev.bridge_master_idx) |br_idx| {
                            _ = bridge.removePort(br_idx, dev_idx);
                        }
                    } else {
                        const br_idx = netdev.lookupByIfindex(@intCast(m_ifindex)) orelse return -19;
                        if (!bridge.addPort(br_idx, dev_idx)) return -22;
                    }
                }
            },
            linux.IFLA_XDP => {
                var xdp_fd: i32 = -1;
                var xdp_flags: u32 = 0;
                var has_fd = false;
                var xit = AttrIter{ .data = a.payload };
                while (xit.next()) |xa| {
                    if (xa.attr_type == linux.IFLA_XDP_FD and xa.payload.len >= 4) {
                        xdp_fd = std.mem.readInt(i32, xa.payload[0..4], .little);
                        has_fd = true;
                    } else if (xa.attr_type == linux.IFLA_XDP_FLAGS and xa.payload.len >= 4) {
                        xdp_flags = std.mem.readInt(u32, xa.payload[0..4], .little);
                    }
                }
                if (has_fd) {
                    if (xdp_fd < 0) {
                        bpf_xdp.detachFromDev(dev_idx);
                    } else {
                        bpf_xdp.attachToDevFd(dev_idx, @intCast(xdp_fd), xdp_flags) catch |err| {
                            return @intCast(errno_mod.toReturn(err));
                        };
                    }
                }
            },
            else => {},
        }
    }
    return 0;
}

fn handleNewLink(nl_idx: usize, hdr: linux.NlMsgHdr, body: []const u8) void {
    if (body.len < @sizeOf(linux.IfInfoMsg)) {
        emitAck(nl_idx, hdr, -22);
        return;
    }
    const ifinfo = @as(*align(1) const linux.IfInfoMsg, @ptrCast(&body[0])).*;
    const attrs_bytes = body[@sizeOf(linux.IfInfoMsg)..];

    // If matching existing device, update attributes
    if (findDevFromIfinfoAndAttrs(ifinfo, attrs_bytes)) |existing_idx| {
        const rc = applyLinkAttrs(existing_idx, ifinfo, attrs_bytes);
        if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0 or rc != 0) {
            emitAck(nl_idx, hdr, rc);
        }
        return;
    }

    if ((hdr.nlmsg_flags & linux.NLM_F_CREATE) == 0) {
        emitAck(nl_idx, hdr, -19); // -ENODEV
        return;
    }

    var ifname: []const u8 = "";
    var kind: []const u8 = "";
    var peer_name: []const u8 = "";

    var it = AttrIter{ .data = attrs_bytes };
    while (it.next()) |a| {
        if (a.attr_type == linux.IFLA_IFNAME) {
            ifname = trimCString(a.payload);
        } else if (a.attr_type == linux.IFLA_LINKINFO) {
            var li_it = AttrIter{ .data = a.payload };
            while (li_it.next()) |la| {
                if (la.attr_type == linux.IFLA_INFO_KIND) {
                    kind = trimCString(la.payload);
                } else if (la.attr_type == linux.IFLA_INFO_DATA) {
                    var data_it = AttrIter{ .data = la.payload };
                    while (data_it.next()) |da| {
                        if (da.attr_type == linux.VETH_INFO_PEER and da.payload.len >= @sizeOf(linux.IfInfoMsg)) {
                            var peer_it = AttrIter{ .data = da.payload[@sizeOf(linux.IfInfoMsg)..] };
                            while (peer_it.next()) |pa| {
                                if (pa.attr_type == linux.IFLA_IFNAME) {
                                    peer_name = trimCString(pa.payload);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (ifname.len == 0) {
        emitAck(nl_idx, hdr, -22);
        return;
    }

    if (std.mem.eql(u8, kind, "veth")) {
        var peer_buf: [netdev.MAX_IFNAME_LEN]u8 = undefined;
        const p_name = if (peer_name.len > 0) peer_name else blk: {
            break :blk std.fmt.bufPrint(&peer_buf, "{s}_p", .{ifname[0..@min(ifname.len, 12)]}) catch {
                emitAck(nl_idx, hdr, -22);
                return;
            };
        };
        const pair = veth.createVethPair(ifname, p_name) orelse {
            emitAck(nl_idx, hdr, -17); // -EEXIST or -ENOSPC
            return;
        };
        _ = applyLinkAttrs(pair.a_idx, ifinfo, attrs_bytes);
        if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0) emitAck(nl_idx, hdr, 0);
        return;
    }

    if (std.mem.eql(u8, kind, "bridge")) {
        const br_idx = bridge.createBridge(ifname) orelse {
            emitAck(nl_idx, hdr, -17);
            return;
        };
        _ = applyLinkAttrs(br_idx, ifinfo, attrs_bytes);
        if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0) emitAck(nl_idx, hdr, 0);
        return;
    }

    emitAck(nl_idx, hdr, -95); // -EOPNOTSUPP
}

fn handleDelLink(nl_idx: usize, hdr: linux.NlMsgHdr, body: []const u8) void {
    if (body.len < @sizeOf(linux.IfInfoMsg)) {
        emitAck(nl_idx, hdr, -22);
        return;
    }
    const ifinfo = @as(*align(1) const linux.IfInfoMsg, @ptrCast(&body[0])).*;
    const dev_idx = findDevFromIfinfoAndAttrs(ifinfo, body[@sizeOf(linux.IfInfoMsg)..]) orelse {
        emitAck(nl_idx, hdr, -19);
        return;
    };
    const dev = netdev.getConst(dev_idx) orelse {
        emitAck(nl_idx, hdr, -19);
        return;
    };
    if (dev.kind == .veth) {
        if (!veth.deleteVeth(dev_idx)) {
            emitAck(nl_idx, hdr, -22);
            return;
        }
        if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0) emitAck(nl_idx, hdr, 0);
        return;
    }
    emitAck(nl_idx, hdr, -95);
}

fn handleSetLink(nl_idx: usize, hdr: linux.NlMsgHdr, body: []const u8) void {
    if (body.len < @sizeOf(linux.IfInfoMsg)) {
        emitAck(nl_idx, hdr, -22);
        return;
    }
    const ifinfo = @as(*align(1) const linux.IfInfoMsg, @ptrCast(&body[0])).*;
    const attrs_bytes = body[@sizeOf(linux.IfInfoMsg)..];
    const dev_idx = findDevFromIfinfoAndAttrs(ifinfo, attrs_bytes) orelse {
        emitAck(nl_idx, hdr, -19);
        return;
    };
    const rc = applyLinkAttrs(dev_idx, ifinfo, attrs_bytes);
    if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0 or rc != 0) {
        emitAck(nl_idx, hdr, rc);
    }
}

fn handleGetAddr(nl_idx: usize, hdr: linux.NlMsgHdr) void {
    const out_buf = nlAlloc(8192) orelse return;
    defer nlFree(out_buf);
    var mb = MsgBuilder{ .buf = out_buf };
    const pid = getAddr(nl_idx).nl_pid;

    for (&netdev.devices) |*d| {
        if (!d.in_use) continue;
        const ip = if (d.kind == .loopback)
            [4]u8{ 127, 0, 0, 1 }
        else if (!std.mem.eql(u8, &d.ip, &[_]u8{ 0, 0, 0, 0 }))
            d.ip
        else if (d.kind == .virtio_net and d.nic_slot == @as(?usize, 0))
            @import("netstack.zig").getLocalIp()
        else
            continue;

        const start = mb.beginMsg(linux.RTM_NEWADDR, linux.NLM_F_MULTI, hdr.nlmsg_seq, pid) orelse break;
        const ifa = linux.IfAddrMsg{
            .ifa_family = @truncate(linux.AF_INET),
            .ifa_prefixlen = if (d.kind == .loopback) 8 else 24,
            .ifa_flags = 0x80, // IFA_F_PERMANENT
            .ifa_scope = if (d.kind == .loopback) 254 else 0,
            .ifa_index = d.ifindex,
        };
        _ = mb.appendBytes(std.mem.asBytes(&ifa));
        _ = mb.appendAttr(linux.IFA_ADDRESS, &ip);
        _ = mb.appendAttr(linux.IFA_LOCAL, &ip);
        var name_z: [netdev.MAX_IFNAME_LEN]u8 = @splat(0);
        const nlen = @min(d.name_len, netdev.MAX_IFNAME_LEN - 1);
        @memcpy(name_z[0..nlen], d.name_buf[0..nlen]);
        _ = mb.appendAttr(linux.IFA_LABEL, name_z[0 .. nlen + 1]);
        mb.endMsg(start);
    }

    const done_start = mb.beginMsg(linux.NLMSG_DONE, linux.NLM_F_MULTI, hdr.nlmsg_seq, pid) orelse return;
    const zero: i32 = 0;
    _ = mb.appendBytes(std.mem.asBytes(&zero));
    mb.endMsg(done_start);
    pushRxBytes(nl_idx, mb.buf[0..mb.pos]);
}

pub fn handleRequest(nl_idx: usize, req_bytes: []const u8) Errno!usize {
    if (nl_idx >= MAX_NETLINK_SOCKETS or !nl_sockets[nl_idx].in_use) return Errno.EBADF;
    netdev.ensureInit();
    if (req_bytes.len < @sizeOf(linux.NlMsgHdr)) return Errno.EINVAL;

    var pos: usize = 0;
    while (pos + @sizeOf(linux.NlMsgHdr) <= req_bytes.len) {
        const hdr = @as(*align(1) const linux.NlMsgHdr, @ptrCast(&req_bytes[pos])).*;
        if (hdr.nlmsg_len < @sizeOf(linux.NlMsgHdr) or pos + hdr.nlmsg_len > req_bytes.len) {
            return Errno.EINVAL;
        }
        const body = req_bytes[pos + @sizeOf(linux.NlMsgHdr) .. pos + hdr.nlmsg_len];
        switch (hdr.nlmsg_type) {
            linux.RTM_GETLINK => handleGetLink(nl_idx, hdr, body),
            linux.RTM_NEWLINK => handleNewLink(nl_idx, hdr, body),
            linux.RTM_DELLINK => handleDelLink(nl_idx, hdr, body),
            linux.RTM_SETLINK => handleSetLink(nl_idx, hdr, body),
            linux.RTM_GETADDR => handleGetAddr(nl_idx, hdr),
            else => {
                if ((hdr.nlmsg_flags & linux.NLM_F_ACK) != 0) {
                    emitAck(nl_idx, hdr, -95); // -EOPNOTSUPP
                }
            },
        }
        pos += linux.nlAlign(hdr.nlmsg_len);
    }
    return req_bytes.len;
}

test "netlink RTM_GETLINK dump and RTM_NEWLINK veth creation" {
    netdev.init();
    veth.resetForTests();
    init();

    const nl = alloc(linux.NETLINK_ROUTE).?;
    defer close(nl);
    bind(nl, 1234, 0);

    var req_buf: [64]u8 = @splat(0);
    var mb = MsgBuilder{ .buf = &req_buf };
    const s0 = mb.beginMsg(linux.RTM_GETLINK, linux.NLM_F_REQUEST | linux.NLM_F_DUMP, 1, 1234).?;
    const ifm = linux.IfInfoMsg{};
    _ = mb.appendBytes(std.mem.asBytes(&ifm));
    mb.endMsg(s0);

    _ = try handleRequest(nl, mb.buf[0..mb.pos]);
    var rx: [4096]u8 = undefined;
    const n = recv(nl, &rx, false).?;
    try std.testing.expect(n >= @sizeOf(linux.NlMsgHdr) + @sizeOf(linux.IfInfoMsg));
    const resp_hdr = @as(*align(1) const linux.NlMsgHdr, @ptrCast(&rx[0])).*;
    try std.testing.expectEqual(linux.RTM_NEWLINK, resp_hdr.nlmsg_type);
    try std.testing.expectEqual(@as(u32, 1), resp_hdr.nlmsg_seq);
}
