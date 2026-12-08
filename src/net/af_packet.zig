// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// AF_PACKET (17) SOCK_RAW / SOCK_DGRAM, TPACKET_V3/V2 integration, and Tinux Raw-PHY ABI.

const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const spinlock = @import("../sync/spinlock.zig");
const heap = @import("../mm/heap.zig");
const vmm = @import("../mm/vmm.zig");
const clock = @import("../drivers/clock.zig");
const task = @import("../proc/task.zig");
const crc32 = @import("crc32.zig");
const phy = @import("phy.zig");
const netdev = @import("netdev.zig");
const tpacket = @import("tpacket.zig");

pub const MAX_PACKET_SOCKETS: usize = 32;
pub const RX_QUEUE_CAP: usize = 64;

fn pktAlloc(len: usize) ?[]u8 {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(u8, len) catch null;
    } else {
        return std.heap.page_allocator.alloc(u8, len) catch null;
    }
}

fn pktFree(buf: []u8) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(buf);
    } else {
        std.heap.page_allocator.free(buf);
    }
}

pub const RxQueueSlot = struct {
    data: ?[]u8 = null,
    meta: phy.PhyFrameMeta = .{},
    ifindex: u32 = 0,
    sw_ts_ns: u64 = 0,
    src_mac: [6]u8 = @splat(0),
    eth_proto_be: u16 = 0,
};

pub const PacketSocket = struct {
    in_use: bool = false,
    owner_sock_idx: usize = 0,
    sock_type: u32 = linux.SOCK_RAW,
    proto_be: u16 = 0,
    bound_dev_idx: ?usize = null,
    tap_id: ?usize = null,
    tp_version: u32 = linux.TPACKET_V1,
    phy_mode: u32 = 0,
    auxdata: bool = false,
    ignore_outgoing: bool = false,
    timestamp_mode: u32 = 0,
    rx_ring: tpacket.TpacketRxRing = .{},
    tx_ring: tpacket.TpacketTxRing = .{},
    queue: ?[]RxQueueSlot = null,
    q_head: usize = 0,
    q_tail: usize = 0,
    q_count: usize = 0,
    stats_packets: u32 = 0,
    stats_drops: u32 = 0,
};

var pkt_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var pkt_sockets: [MAX_PACKET_SOCKETS]PacketSocket = @splat(.{});

fn allocQueueSlots() ?[]RxQueueSlot {
    const s = if (comptime builtin.os.tag == .freestanding)
        (heap.allocator().alloc(RxQueueSlot, RX_QUEUE_CAP) catch return null)
    else
        (std.heap.page_allocator.alloc(RxQueueSlot, RX_QUEUE_CAP) catch return null);
    for (s) |*slot| slot.* = .{};
    return s;
}

fn freeQueueSlots(slots: []RxQueueSlot) void {
    for (slots) |*slot| {
        if (slot.data) |d| pktFree(d);
    }
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(slots);
    } else {
        std.heap.page_allocator.free(slots);
    }
}

pub fn init() void {
    const guard = pkt_lock.acquire();
    defer guard.release();
    for (&pkt_sockets) |*p| {
        if (p.tap_id) |tid| netdev.unregisterRxTap(tid);
        p.rx_ring.deinit();
        p.tx_ring.deinit();
        if (p.queue) |q| freeQueueSlots(q);
        p.* = .{};
    }
}

pub fn alloc(owner_sock_idx: usize, sock_type: u32, proto_be: u16) ?usize {
    const guard = pkt_lock.acquire();
    defer guard.release();
    for (&pkt_sockets, 0..) |*p, idx| {
        if (!p.in_use) {
            p.* = .{
                .in_use = true,
                .owner_sock_idx = owner_sock_idx,
                .sock_type = sock_type,
                .proto_be = proto_be,
            };
            return idx;
        }
    }
    return null;
}

pub fn close(pkt_idx: usize) void {
    var tap_to_unreg: ?usize = null;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return;
        tap_to_unreg = pkt_sockets[pkt_idx].tap_id;
        pkt_sockets[pkt_idx].tap_id = null;
        pkt_sockets[pkt_idx].rx_ring.deinit();
        pkt_sockets[pkt_idx].tx_ring.deinit();
        if (pkt_sockets[pkt_idx].queue) |q| {
            freeQueueSlots(q);
            pkt_sockets[pkt_idx].queue = null;
        }
        pkt_sockets[pkt_idx] = .{};
    }
    if (tap_to_unreg) |tid| {
        netdev.unregisterRxTap(tid);
    }
}

fn protoMatches(sock_proto_be: u16, frame: []const u8) bool {
    if (sock_proto_be == 0) return false;
    const all_be = std.mem.nativeToBig(u16, linux.ETH_P_ALL);
    if (sock_proto_be == all_be) return true;
    if (frame.len < 14) return false;
    return std.mem.readInt(u16, frame[12..14], .big) == std.mem.bigToNative(u16, sock_proto_be);
}

fn onNetdevRx(
    dev_idx: usize,
    frame: []const u8,
    meta: *const phy.PhyFrameMeta,
    ctx: ?*anyopaque,
) netdev.RxTapResult {
    const raw_ctx = @intFromPtr(ctx orelse return .pass);
    if (raw_ctx == 0) return .pass;
    const pkt_idx = raw_ctx - 1;
    if (pkt_idx >= MAX_PACKET_SOCKETS) return .pass;

    var wake_sock: ?usize = null;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        var p = &pkt_sockets[pkt_idx];
        if (!p.in_use) return .pass;
        if (!protoMatches(p.proto_be, frame)) return .pass;

        const want_errored = (p.phy_mode & phy.PHY_MODE_RX_ERRORED) != 0;
        if (meta.hasErrors() and !want_errored) {
            return .pass;
        }

        const want_fcs = (p.phy_mode & phy.PHY_MODE_RX_FCS) != 0;
        const has_fcs = (meta.flags & phy.PHY_FLAG_HAS_FCS) != 0;

        var slice = frame;
        var fcs_append: ?u32 = null;
        if (has_fcs and !want_fcs and frame.len > 4) {
            slice = frame[0 .. frame.len - 4];
        } else if (!has_fcs and want_fcs) {
            fcs_append = if (meta.fcs_wire != 0) meta.fcs_wire else crc32.computeFcs(frame);
        }

        var delivered = false;
        if (p.rx_ring.configured) {
            delivered = p.rx_ring.pushFrame(slice, meta, fcs_append);
        } else {
            if (p.queue == null) {
                p.queue = allocQueueSlots();
            }
            if (p.queue) |q| {
                if (p.q_count < RX_QUEUE_CAP) {
                    const total_len = slice.len + (if (fcs_append != null) @as(usize, 4) else 0);
                    if (pktAlloc(total_len)) |buf| {
                        @memcpy(buf[0..slice.len], slice);
                        if (fcs_append) |fcs_val| {
                            std.mem.writeInt(u32, buf[slice.len .. slice.len + 4][0..4], fcs_val, .little);
                        }
                        var src_mac: [6]u8 = @splat(0);
                        if (frame.len >= 12) @memcpy(&src_mac, frame[6..12]);
                        const eth_proto: u16 = if (frame.len >= 14) std.mem.readInt(u16, frame[12..14], .little) else 0;
                        const ifidx: u32 = if (netdev.getConst(dev_idx)) |d| d.ifindex else 0;
                        q[p.q_tail] = .{
                            .data = buf,
                            .meta = meta.*,
                            .ifindex = ifidx,
                            .sw_ts_ns = clock.nowRealtimeNs(),
                            .src_mac = src_mac,
                            .eth_proto_be = eth_proto,
                        };
                        p.q_tail = (p.q_tail + 1) % RX_QUEUE_CAP;
                        p.q_count += 1;
                        delivered = true;
                    }
                }
            }
        }

        if (delivered) {
            p.stats_packets +%= 1;
            wake_sock = p.owner_sock_idx;
        } else {
            p.stats_drops +%= 1;
        }
    }

    if (wake_sock) |s_idx| {
        task.wakeSocketReadWaiters(s_idx);
        task.wakeEpollWaiters();
    }
    return .pass;
}

fn isRawMonitorMode(mode: u32) bool {
    return (mode & (phy.PHY_MODE_RX_ERRORED | phy.PHY_MODE_RX_FCS)) != 0;
}

pub fn bind(pkt_idx: usize, sll: linux.SockAddrLl) Errno!void {
    if (pkt_idx >= MAX_PACKET_SOCKETS) return Errno.EBADF;
    netdev.ensureInit();

    const dev_filter: ?usize = if (sll.sll_ifindex == 0)
        null
    else if (sll.sll_ifindex < 0)
        return Errno.EINVAL
    else
        netdev.lookupByIfindex(@intCast(sll.sll_ifindex)) orelse return Errno.ENODEV;

    var old_tap: ?usize = null;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        var p = &pkt_sockets[pkt_idx];
        if (!p.in_use) return Errno.EBADF;
        old_tap = p.tap_id;
        p.tap_id = null;
        p.bound_dev_idx = dev_filter;
        if (sll.sll_protocol != 0) {
            p.proto_be = sll.sll_protocol;
        }
    }
    if (old_tap) |tid| {
        netdev.unregisterRxTap(tid);
    }

    const new_tap = netdev.registerRxTap(dev_filter, onNetdevRx, @ptrFromInt(pkt_idx + 1)) orelse return Errno.ENOMEM;
    var p_phy_mode: u32 = 0;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        if (!pkt_sockets[pkt_idx].in_use) {
            netdev.unregisterRxTap(new_tap);
            return Errno.EBADF;
        }
        pkt_sockets[pkt_idx].tap_id = new_tap;
        p_phy_mode = pkt_sockets[pkt_idx].phy_mode;
    }
    netdev.setRxTapRawMonitor(new_tap, isRawMonitorMode(p_phy_mode));
}

pub fn ensureTapBoundIfUnbound(pkt_idx: usize) void {
    var need_tap = false;
    var dev_filter: ?usize = null;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return;
        if (pkt_sockets[pkt_idx].tap_id == null and pkt_sockets[pkt_idx].proto_be != 0) {
            need_tap = true;
            dev_filter = pkt_sockets[pkt_idx].bound_dev_idx;
        }
    }
    if (need_tap) {
        if (netdev.registerRxTap(dev_filter, onNetdevRx, @ptrFromInt(pkt_idx + 1))) |tid| {
            var registered_mode: ?u32 = null;
            {
                const guard = pkt_lock.acquire();
                defer guard.release();
                if (pkt_sockets[pkt_idx].in_use and pkt_sockets[pkt_idx].tap_id == null) {
                    pkt_sockets[pkt_idx].tap_id = tid;
                    registered_mode = pkt_sockets[pkt_idx].phy_mode;
                } else {
                    netdev.unregisterRxTap(tid);
                }
            }
            if (registered_mode) |m| {
                netdev.setRxTapRawMonitor(tid, isRawMonitorMode(m));
            }
        }
    }
}

pub fn getAddr(pkt_idx: usize) linux.SockAddrLl {
    const guard = pkt_lock.acquire();
    defer guard.release();
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return .{};
    const p = &pkt_sockets[pkt_idx];
    var out = linux.SockAddrLl{
        .sll_family = linux.AF_PACKET,
        .sll_protocol = p.proto_be,
        .sll_ifindex = 0,
        .sll_hatype = netdev.ARPHRD_ETHER,
        .sll_halen = 6,
    };
    if (p.bound_dev_idx) |d_idx| {
        if (netdev.getConst(d_idx)) |d| {
            out.sll_ifindex = @intCast(d.ifindex);
            out.sll_hatype = d.arp_type;
            @memcpy(out.sll_addr[0..6], &d.mac);
        }
    }
    return out;
}

pub fn setSockopt(
    pkt_idx: usize,
    optname: u32,
    optval_bytes: []const u8,
    so_nofcs: bool,
) Errno!void {
    if (pkt_idx >= MAX_PACKET_SOCKETS) return Errno.EBADF;
    netdev.ensureInit();

    switch (optname) {
        linux.PACKET_VERSION => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const ver = std.mem.readInt(u32, optval_bytes[0..4], .little);
            if (ver != linux.TPACKET_V1 and ver != linux.TPACKET_V2 and ver != linux.TPACKET_V3) {
                return Errno.EINVAL;
            }
            const guard = pkt_lock.acquire();
            defer guard.release();
            pkt_sockets[pkt_idx].tp_version = ver;
        },
        linux.PACKET_RX_RING => {
            const guard = pkt_lock.acquire();
            defer guard.release();
            var p = &pkt_sockets[pkt_idx];
            if (optval_bytes.len >= @sizeOf(linux.TpacketReq3)) {
                const req3 = @as(*align(1) const linux.TpacketReq3, @ptrCast(optval_bytes.ptr)).*;
                try p.rx_ring.setup(req3);
            } else if (optval_bytes.len >= @sizeOf(linux.TpacketReq)) {
                const req = @as(*align(1) const linux.TpacketReq, @ptrCast(optval_bytes.ptr)).*;
                try p.rx_ring.setup(.{
                    .tp_block_size = req.tp_block_size,
                    .tp_block_nr = req.tp_block_nr,
                    .tp_frame_size = req.tp_frame_size,
                    .tp_frame_nr = req.tp_frame_nr,
                    .tp_retire_blk_tov = 10,
                });
            } else {
                return Errno.EINVAL;
            }
        },
        linux.PACKET_TX_RING => {
            if (optval_bytes.len < @sizeOf(linux.TpacketReq)) return Errno.EINVAL;
            const req = @as(*align(1) const linux.TpacketReq, @ptrCast(optval_bytes.ptr)).*;
            const guard = pkt_lock.acquire();
            defer guard.release();
            try pkt_sockets[pkt_idx].tx_ring.setup(req);
        },
        linux.PACKET_ADD_MEMBERSHIP, linux.PACKET_DROP_MEMBERSHIP => {
            if (optval_bytes.len < @sizeOf(linux.PacketMreq)) return Errno.EINVAL;
            const mreq = @as(*align(1) const linux.PacketMreq, @ptrCast(optval_bytes.ptr)).*;
            const d_idx = netdev.lookupByIfindex(@intCast(mreq.mr_ifindex)) orelse return Errno.ENODEV;
            const dev = netdev.get(d_idx) orelse return Errno.ENODEV;
            if (mreq.mr_type == linux.PACKET_MR_PROMISC) {
                if (optname == linux.PACKET_ADD_MEMBERSHIP) {
                    _ = netdev.setFlags(d_idx, dev.flags | netdev.IFF_PROMISC);
                } else {
                    _ = netdev.setFlags(d_idx, dev.flags & ~netdev.IFF_PROMISC);
                }
            }
        },
        linux.PACKET_AUXDATA => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const val = std.mem.readInt(i32, optval_bytes[0..4], .little);
            const guard = pkt_lock.acquire();
            defer guard.release();
            pkt_sockets[pkt_idx].auxdata = (val != 0);
        },
        linux.PACKET_IGNORE_OUTGOING => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const val = std.mem.readInt(i32, optval_bytes[0..4], .little);
            const guard = pkt_lock.acquire();
            defer guard.release();
            pkt_sockets[pkt_idx].ignore_outgoing = (val != 0);
        },
        linux.PACKET_TIMESTAMP => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const val = std.mem.readInt(u32, optval_bytes[0..4], .little);
            const guard = pkt_lock.acquire();
            defer guard.release();
            pkt_sockets[pkt_idx].timestamp_mode = val;
        },
        linux.PACKET_LOSS, linux.PACKET_TX_HAS_OFF => {},
        linux.PACKET_TINUX_PHY_MODE => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            var mode = std.mem.readInt(u32, optval_bytes[0..4], .little);
            if (so_nofcs) mode |= phy.PHY_MODE_TX_RAW_FCS;
            var bound_idx: ?usize = null;
            var tap_opt: ?usize = null;
            {
                const guard = pkt_lock.acquire();
                defer guard.release();
                pkt_sockets[pkt_idx].phy_mode = mode;
                bound_idx = pkt_sockets[pkt_idx].bound_dev_idx;
                tap_opt = pkt_sockets[pkt_idx].tap_id;
            }
            if (tap_opt) |tid| {
                netdev.setRxTapRawMonitor(tid, isRawMonitorMode(mode));
            }
            if (bound_idx) |d_idx| {
                _ = netdev.setPhyMode(d_idx, mode);
            }
        },
        linux.PACKET_TINUX_LINK_MODE => {
            var ifindex: u32 = 0;
            var mode_val: u32 = 0;
            if (optval_bytes.len >= @sizeOf(linux.TinuxLinkModeReq)) {
                const req = @as(*align(1) const linux.TinuxLinkModeReq, @ptrCast(optval_bytes.ptr)).*;
                ifindex = req.ifindex;
                mode_val = req.mode;
            } else if (optval_bytes.len >= 4) {
                mode_val = std.mem.readInt(u32, optval_bytes[0..4], .little);
            } else {
                return Errno.EINVAL;
            }

            const d_idx: usize = if (ifindex > 0)
                (netdev.lookupByIfindex(ifindex) orelse return Errno.ENODEV)
            else blk: {
                const guard = pkt_lock.acquire();
                defer guard.release();
                break :blk pkt_sockets[pkt_idx].bound_dev_idx orelse return Errno.ENODEV;
            };
            const link_mode: netdev.LinkMode = switch (mode_val) {
                0 => .raw_phy_wire,
                1 => .ieee8023_mac_filter,
                else => return Errno.EINVAL,
            };
            if (!netdev.setLinkMode(d_idx, link_mode)) return Errno.ENODEV;
        },
        else => return Errno.ENOPROTOOPT,
    }
}

pub fn getSockopt(pkt_idx: usize, optname: u32, out_buf: []u8) Errno!usize {
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return Errno.EBADF;
    switch (optname) {
        linux.PACKET_TINUX_PHY_CAP => {
            if (out_buf.len < @sizeOf(phy.TinuxPhyCap)) return Errno.EINVAL;
            const cap = phy.TinuxPhyCap{
                .magic = phy.PHY_CAP_MAGIC,
                .version = phy.PHY_CAP_VERSION,
                .caps = phy.ALL_TINUX_PHY_CAPS,
                .max_speed_mbps = 800_000,
                .phc_clock_id = 0,
                .reserved = .{ 0, 0 },
            };
            @memcpy(out_buf[0..@sizeOf(phy.TinuxPhyCap)], std.mem.asBytes(&cap));
            return @sizeOf(phy.TinuxPhyCap);
        },
        linux.PACKET_TINUX_PHY_MODE => {
            if (out_buf.len < 4) return Errno.EINVAL;
            const guard = pkt_lock.acquire();
            defer guard.release();
            std.mem.writeInt(u32, out_buf[0..4], pkt_sockets[pkt_idx].phy_mode, .little);
            return 4;
        },
        linux.PACKET_TINUX_LINK_MODE => {
            if (out_buf.len < 4) return Errno.EINVAL;
            var d_idx_opt: ?usize = null;
            {
                const guard = pkt_lock.acquire();
                defer guard.release();
                d_idx_opt = pkt_sockets[pkt_idx].bound_dev_idx;
            }
            const d_idx = d_idx_opt orelse return Errno.ENODEV;
            const dev = netdev.getConst(d_idx) orelse return Errno.ENODEV;
            std.mem.writeInt(u32, out_buf[0..4], @intFromEnum(dev.link_mode), .little);
            return 4;
        },
        linux.PACKET_VERSION => {
            if (out_buf.len < 4) return Errno.EINVAL;
            const guard = pkt_lock.acquire();
            defer guard.release();
            std.mem.writeInt(u32, out_buf[0..4], pkt_sockets[pkt_idx].tp_version, .little);
            return 4;
        },
        linux.PACKET_STATISTICS => {
            if (out_buf.len < @sizeOf(linux.TpacketStats)) return Errno.EINVAL;
            const guard = pkt_lock.acquire();
            defer guard.release();
            var p = &pkt_sockets[pkt_idx];
            const st = linux.TpacketStats{
                .tp_packets = p.stats_packets,
                .tp_drops = p.stats_drops,
            };
            p.stats_packets = 0;
            p.stats_drops = 0;
            @memcpy(out_buf[0..@sizeOf(linux.TpacketStats)], std.mem.asBytes(&st));
            return @sizeOf(linux.TpacketStats);
        },
        linux.PACKET_HDRLEN => {
            if (out_buf.len < 4) return Errno.EINVAL;
            const guard = pkt_lock.acquire();
            defer guard.release();
            const hdrlen: u32 = switch (pkt_sockets[pkt_idx].tp_version) {
                linux.TPACKET_V3 => linux.TPACKET3_HDRLEN_ALIGNED,
                linux.TPACKET_V2 => linux.TPACKET2_HDRLEN_ALIGNED,
                else => 16,
            };
            std.mem.writeInt(u32, out_buf[0..4], hdrlen, .little);
            return 4;
        },
        else => return Errno.ENOPROTOOPT,
    }
}

pub fn send(
    pkt_idx: usize,
    frame: []const u8,
    dest_sll: ?linux.SockAddrLl,
    tx_meta_opt: ?phy.PhyFrameMeta,
    so_nofcs: bool,
) Errno!usize {
    if (pkt_idx >= MAX_PACKET_SOCKETS) return Errno.EBADF;
    var target_dev_opt: ?usize = null;
    var phy_mode: u32 = 0;
    var has_tx_ring = false;
    {
        const guard = pkt_lock.acquire();
        defer guard.release();
        const p = &pkt_sockets[pkt_idx];
        if (!p.in_use) return Errno.EBADF;
        target_dev_opt = p.bound_dev_idx;
        phy_mode = p.phy_mode;
        has_tx_ring = p.tx_ring.configured;
    }

    if (dest_sll) |sll| {
        if (sll.sll_ifindex > 0) {
            target_dev_opt = netdev.lookupByIfindex(@intCast(sll.sll_ifindex)) orelse return Errno.ENODEV;
        }
    }
    const dev_idx = target_dev_opt orelse (netdev.lookupByName("eth0") orelse 0);

    if (frame.len == 0 and has_tx_ring) {
        var tx_buf: [phy.MAX_JUMBO_WIRE_BYTES]u8 = undefined;
        var drained: usize = 0;
        const max_drain = blk: {
            const guard = pkt_lock.acquire();
            defer guard.release();
            break :blk if (pkt_sockets[pkt_idx].in_use) pkt_sockets[pkt_idx].tx_ring.frame_nr else 0;
        };
        while (drained < max_drain) : (drained += 1) {
            const popped_opt = blk: {
                const guard = pkt_lock.acquire();
                defer guard.release();
                if (!pkt_sockets[pkt_idx].in_use) break :blk null;
                break :blk pkt_sockets[pkt_idx].tx_ring.popNextTx(&tx_buf, phy_mode, so_nofcs);
            };
            const popped = popped_opt orelse break;
            _ = netdev.transmitRawL2(dev_idx, tx_buf[0..popped.len], popped.meta);
        }
        return 0;
    }

    if (frame.len == 0) return 0;

    var meta = tx_meta_opt orelse phy.PhyFrameMeta{};
    if ((phy_mode & phy.PHY_MODE_TX_RAW_FCS) != 0 or so_nofcs) {
        meta.flags |= phy.PHY_FLAG_TX_RAW_FCS | phy.PHY_FLAG_HAS_FCS;
    }
    if ((phy_mode & phy.PHY_MODE_TX_ALLOW_UNDERSIZE) != 0 and frame.len < 60) {
        meta.flags |= phy.PHY_FLAG_UNDERSIZE;
    }

    if (!netdev.transmitRawL2(dev_idx, frame, meta)) {
        return Errno.ENOBUFS;
    }
    return frame.len;
}

pub const PoppedPacket = struct {
    len: usize,
    meta: phy.PhyFrameMeta,
    ifindex: u32,
    sw_ts_ns: u64,
    sll: linux.SockAddrLl,
    auxdata_enabled: bool,
};

pub fn recv(pkt_idx: usize, dst: []u8, peek: bool) ?PoppedPacket {
    const guard = pkt_lock.acquire();
    defer guard.release();
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return null;
    var p = &pkt_sockets[pkt_idx];
    const q = p.queue orelse return null;
    if (p.q_count == 0) return null;

    const slot = &q[p.q_head];
    const data = slot.data orelse return null;
    const copy_len = @min(dst.len, data.len);
    @memcpy(dst[0..copy_len], data[0..copy_len]);

    var sll = linux.SockAddrLl{
        .sll_family = linux.AF_PACKET,
        .sll_protocol = slot.eth_proto_be,
        .sll_ifindex = @intCast(slot.ifindex),
        .sll_hatype = netdev.ARPHRD_ETHER,
        .sll_halen = 6,
    };
    @memcpy(sll.sll_addr[0..6], &slot.src_mac);

    const out = PoppedPacket{
        .len = data.len,
        .meta = slot.meta,
        .ifindex = slot.ifindex,
        .sw_ts_ns = slot.sw_ts_ns,
        .sll = sll,
        .auxdata_enabled = p.auxdata,
    };

    if (!peek) {
        pktFree(data);
        slot.* = .{};
        p.q_head = (p.q_head + 1) % RX_QUEUE_CAP;
        p.q_count -= 1;
    }
    return out;
}

pub fn pollMask(pkt_idx: usize) u32 {
    const guard = pkt_lock.acquire();
    defer guard.release();
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return linux.EPOLLERR;
    var p = &pkt_sockets[pkt_idx];
    var mask: u32 = 0;
    if (p.rx_ring.configured) {
        if (p.rx_ring.hasReadableBlocks()) mask |= linux.EPOLLIN;
    } else if (p.q_count > 0) {
        mask |= linux.EPOLLIN;
    }
    if (p.tx_ring.configured) {
        if (p.tx_ring.hasTxSpace()) mask |= linux.EPOLLOUT;
    } else {
        mask |= linux.EPOLLOUT;
    }
    return mask;
}

pub fn getMmapTotalBytes(pkt_idx: usize) Errno!usize {
    const guard = pkt_lock.acquire();
    defer guard.release();
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return Errno.EBADF;
    const p = &pkt_sockets[pkt_idx];
    const total = p.rx_ring.mem.total_bytes + p.tx_ring.mem.total_bytes;
    if (total == 0) return Errno.EINVAL;
    return total;
}

pub fn getMmapPhysPage(pkt_idx: usize, byte_offset: usize) Errno!usize {
    const guard = pkt_lock.acquire();
    defer guard.release();
    if (pkt_idx >= MAX_PACKET_SOCKETS or !pkt_sockets[pkt_idx].in_use) return Errno.EBADF;
    const p = &pkt_sockets[pkt_idx];
    const rx_bytes = p.rx_ring.mem.total_bytes;
    if (byte_offset < rx_bytes) {
        return p.rx_ring.mem.pagePhys(byte_offset / vmm.PAGE_SIZE) orelse Errno.EINVAL;
    }
    const tx_off = byte_offset - rx_bytes;
    if (tx_off < p.tx_ring.mem.total_bytes) {
        return p.tx_ring.mem.pagePhys(tx_off / vmm.PAGE_SIZE) orelse Errno.EINVAL;
    }
    return Errno.EINVAL;
}

test "AF_PACKET raw PHY capability, mode, link mode, and Bad CRC/Undersize delivery" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();
    init();

    const p_rx = alloc(1, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer close(p_rx);
    const p_tx = alloc(2, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer close(p_tx);

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    const v0_idx = netdev.getConst(v0).?.ifindex;
    const v1_idx = netdev.getConst(v1).?.ifindex;

    try bind(p_rx, .{ .sll_ifindex = @intCast(v1_idx), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });
    try bind(p_tx, .{ .sll_ifindex = @intCast(v0_idx), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });

    var cap_buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 32), try getSockopt(p_rx, linux.PACKET_TINUX_PHY_CAP, &cap_buf));
    const cap = @as(*align(1) const phy.TinuxPhyCap, @ptrCast(&cap_buf[0])).*;
    try std.testing.expectEqual(phy.PHY_CAP_MAGIC, cap.magic);
    try std.testing.expectEqual(@as(u64, 0x3FF), cap.caps);

    var mode_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &mode_bytes, phy.PHY_MODE_RX_ERRORED | phy.PHY_MODE_RX_FCS | phy.PHY_MODE_TX_RAW_FCS | phy.PHY_MODE_TX_ALLOW_UNDERSIZE, .little);
    try setSockopt(p_rx, linux.PACKET_TINUX_PHY_MODE, &mode_bytes, false);
    try setSockopt(p_tx, linux.PACKET_TINUX_PHY_MODE, &mode_bytes, false);

    // Switch veth0 & veth1 to raw_phy_wire via PACKET_TINUX_LINK_MODE
    var lm0 = linux.TinuxLinkModeReq{ .ifindex = v0_idx, .mode = 0 };
    var lm1 = linux.TinuxLinkModeReq{ .ifindex = v1_idx, .mode = 0 };
    try setSockopt(p_tx, linux.PACKET_TINUX_LINK_MODE, std.mem.asBytes(&lm0), false);
    try setSockopt(p_rx, linux.PACKET_TINUX_LINK_MODE, std.mem.asBytes(&lm1), false);

    // Send 40B undersize frame with intentional bad CRC
    var pkt: [40]u8 = @splat(0x55);
    _ = crc32.appendFcs(&pkt, pkt[0..36]).?;
    pkt[36] ^= 0xFF; // corrupt FCS
    _ = try send(p_tx, &pkt, null, null, true);

    var rx_buf: [128]u8 = undefined;
    const got = recv(p_rx, &rx_buf, false).?;
    try std.testing.expectEqual(@as(usize, 40), got.len);
    try std.testing.expect((got.meta.flags & phy.PHY_FLAG_BAD_CRC) != 0);
    try std.testing.expect((got.meta.flags & phy.PHY_FLAG_UNDERSIZE) != 0);
}

fn mockConsumingTap(_: usize, _: []const u8, _: *const phy.PhyFrameMeta, _: ?*anyopaque) netdev.RxTapResult {
    return .consumed;
}

test "AF_PACKET raw-PHY monitor tap receives frames consumed by XDP while plain tap does not" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();
    init();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    const v0_idx = netdev.getConst(v0).?.ifindex;
    const v1_idx = netdev.getConst(v1).?.ifindex;
    _ = netdev.setLinkMode(v0, .raw_phy_wire);
    _ = netdev.setLinkMode(v1, .raw_phy_wire);

    // Register consuming tap (simulating XDP redirect) first
    const xdp_tid = netdev.registerRxTap(v1, mockConsumingTap, null).?;
    defer netdev.unregisterRxTap(xdp_tid);

    const p_plain = alloc(10, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer close(p_plain);
    const p_mon = alloc(11, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer close(p_mon);
    const p_tx = alloc(12, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer close(p_tx);

    try bind(p_plain, .{ .sll_ifindex = @intCast(v1_idx), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });
    try bind(p_mon, .{ .sll_ifindex = @intCast(v1_idx), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });
    try bind(p_tx, .{ .sll_ifindex = @intCast(v0_idx), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });

    var mon_mode: [4]u8 = undefined;
    std.mem.writeInt(u32, &mon_mode, phy.PHY_MODE_RX_ERRORED | phy.PHY_MODE_RX_FCS, .little);
    try setSockopt(p_mon, linux.PACKET_TINUX_PHY_MODE, &mon_mode, false);

    var tx_mode: [4]u8 = undefined;
    std.mem.writeInt(u32, &tx_mode, phy.PHY_MODE_TX_RAW_FCS | phy.PHY_MODE_TX_ALLOW_UNDERSIZE, .little);
    try setSockopt(p_tx, linux.PACKET_TINUX_PHY_MODE, &tx_mode, false);

    var pkt: [64]u8 = @splat(0x22);
    pkt[12] = 0x88;
    pkt[13] = 0xB5;
    _ = crc32.appendFcs(&pkt, pkt[0..60]).?;
    _ = try send(p_tx, &pkt, null, null, true);

    var rx_buf: [128]u8 = undefined;
    try std.testing.expect(recv(p_plain, &rx_buf, false) == null);
    const got = recv(p_mon, &rx_buf, false).?;
    try std.testing.expectEqual(@as(usize, 64), got.len);
}
