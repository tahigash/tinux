// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Virtual Ethernet (veth) pair driver supporting raw_phy_wire and ieee8023_dut modes.

const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const phy = @import("phy.zig");
const crc32 = @import("crc32.zig");
const netdev = @import("netdev.zig");

var veth_lock: spinlock.IrqSpinLock = .init(.device);
var initialized: bool = false;
var next_mac_seq: u16 = 0;

fn nextVethMac() [6]u8 {
    const seq = next_mac_seq;
    next_mac_seq +%= 1;
    return .{
        0x02,
        0x54,
        0x4E,
        0x56,
        @truncate(seq >> 8),
        @truncate(seq & 0xFF),
    };
}

/// Transmit callback for veth interfaces (`netdev.transmitRawL2` -> peer `deliverRxL2`).
pub fn transmitOnVeth(src_dev_idx: usize, frame: []const u8, meta_in: ?phy.PhyFrameMeta) bool {
    if (frame.len == 0) return false;

    const src = netdev.get(src_dev_idx) orelse return false;
    if (src.kind != .veth or !src.isUp()) return false;
    const peer_idx = src.peer_dev_idx orelse {
        src.stats.tx_dropped += 1;
        return false;
    };
    const peer = netdev.get(peer_idx) orelse {
        src.stats.tx_dropped += 1;
        return false;
    };

    const src_link_mode = src.link_mode;
    const src_phy_mode = src.phy_mode;
    const src_phy_cfg = src.phy_cfg;
    const peer_phy_cfg = peer.phy_cfg;

    // Check L1 link-partner compatibility when carrier/link_up is active
    const compat = phy.checkLinkPartner(&src_phy_cfg, &peer_phy_cfg);
    if (!compat.compatible) {
        src.stats.tx_dropped += 1;
        return false;
    }

    src.stats.tx_packets += 1;
    src.stats.tx_bytes += frame.len;
    if (meta_in) |m| {
        if (m.hasErrors()) {
            src.stats.tx_errored_frames += 1;
        }
    }

    var meta: phy.PhyFrameMeta = meta_in orelse .{};
    if (meta.magic != phy.PHY_META_MAGIC) {
        meta.magic = phy.PHY_META_MAGIC;
    }

    const allow_undersize = meta.allowsUndersize() or
        ((src_phy_mode & phy.PHY_MODE_TX_ALLOW_UNDERSIZE) != 0) or
        (src_link_mode == .raw_phy_wire);
    const has_fcs = (meta.flags & (phy.PHY_FLAG_HAS_FCS | phy.PHY_FLAG_TX_RAW_FCS)) != 0 or
        ((src_phy_mode & phy.PHY_MODE_TX_RAW_FCS) != 0);

    if (has_fcs) {
        meta.flags |= phy.PHY_FLAG_HAS_FCS;
    }

    if (!allow_undersize and !has_fcs and frame.len < 60) {
        // Normal IEEE 802.3 MAC TX zero-pads short frames to 60 bytes (64B incl 4B FCS).
        var padded: [60]u8 = @splat(0);
        @memcpy(padded[0..frame.len], frame);
        if (meta.fcs_computed == 0) {
            meta.fcs_computed = crc32.computeFcs(&padded);
        }
        if (meta.fcs_wire == 0) {
            meta.fcs_wire = if ((meta.flags & phy.PHY_FLAG_BAD_CRC) != 0)
                (meta.fcs_computed ^ 0xDEAD_BEEF)
            else
                meta.fcs_computed;
        }
        if (meta.wire_bit_len == 0) {
            meta.wire_bit_len = 64 * 8;
        }
        netdev.deliverRxL2(peer_idx, &padded, meta);
        return true;
    }

    // Raw / exact-length transmission (preserves undersize, oversize, bad CRC, dribble, alignment)
    if (meta.wire_bit_len == 0) {
        const wire_bytes = if (has_fcs) frame.len else frame.len + 4;
        meta.wire_bit_len = @intCast(@min(wire_bytes * 8, std.math.maxInt(u32)));
    }
    netdev.deliverRxL2(peer_idx, frame, meta);
    return true;
}

pub const VethPairIndices = struct {
    a_idx: usize,
    b_idx: usize,
};

pub fn createVethPair(name_a: []const u8, name_b: []const u8) ?VethPairIndices {
    netdev.ensureInit();
    if (name_a.len == 0 or name_b.len == 0 or std.mem.eql(u8, name_a, name_b)) {
        return null;
    }
    if (netdev.lookupByName(name_a) != null or netdev.lookupByName(name_b) != null) {
        return null;
    }

    const guard = veth_lock.acquire();
    const mac_a = nextVethMac();
    const mac_b = nextVethMac();
    guard.release();

    const default_phy = phy.PhyConfig{
        .speed_mbps = 400_000,
        .duplex = .full,
        .media = .tp,
        .autoneg = true,
        .signaling = .auto,
        .fec = .auto,
        .link_up = true,
        .max_speed_mbps = 800_000,
    };

    const a_idx = netdev.registerDevice(.{
        .name = name_a,
        .kind = .veth,
        .mtu = netdev.DEFAULT_ETHER_MTU,
        .mac = mac_a,
        .phy_cfg = default_phy,
        .link_mode = .ieee8023_mac_filter,
        .tx_fn = transmitOnVeth,
    }) orelse return null;

    const b_idx = netdev.registerDevice(.{
        .name = name_b,
        .kind = .veth,
        .mtu = netdev.DEFAULT_ETHER_MTU,
        .mac = mac_b,
        .phy_cfg = default_phy,
        .link_mode = .ieee8023_mac_filter,
        .tx_fn = transmitOnVeth,
    }) orelse {
        _ = netdev.unregisterDevice(a_idx);
        return null;
    };

    if (netdev.get(a_idx)) |da| {
        da.peer_dev_idx = b_idx;
    }
    if (netdev.get(b_idx)) |db| {
        db.peer_dev_idx = a_idx;
    }

    return .{ .a_idx = a_idx, .b_idx = b_idx };
}

pub fn deleteVeth(dev_idx: usize) bool {
    const dev = netdev.get(dev_idx) orelse return false;
    if (dev.kind != .veth) return false;
    const peer_opt = dev.peer_dev_idx;

    _ = netdev.unregisterDevice(dev_idx);
    if (peer_opt) |peer_idx| {
        if (netdev.get(peer_idx)) |peer| {
            if (peer.kind == .veth) {
                _ = netdev.unregisterDevice(peer_idx);
            }
        }
    }
    return true;
}

pub fn getPeerIdx(dev_idx: usize) ?usize {
    const dev = netdev.getConst(dev_idx) orelse return null;
    if (dev.kind != .veth) return null;
    return dev.peer_dev_idx;
}

pub fn init() void {
    netdev.ensureInit();
    const need_pair = (netdev.lookupByName("veth0") == null and netdev.lookupByName("veth1") == null);
    if (need_pair) {
        {
            const guard = veth_lock.acquire();
            defer guard.release();
            next_mac_seq = 0;
        }
        _ = createVethPair("veth0", "veth1");
    }
    @atomicStore(bool, &initialized, true, .release);
}

pub fn ensureInit() void {
    if (!@atomicLoad(bool, &initialized, .acquire)) {
        init();
    }
}

pub fn resetForTests() void {
    @atomicStore(bool, &initialized, false, .release);
    {
        const guard = veth_lock.acquire();
        defer guard.release();
        next_mac_seq = 0;
    }
    init();
}

test "veth raw_phy_wire vs ieee8023_mac_filter errored frame handling" {
    netdev.init();
    resetForTests();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    try std.testing.expectEqual(v1, getPeerIdx(v0).?);

    const TapCounter = struct {
        rx_count: usize = 0,
        last_flags: u32 = 0,
        fn onRx(_: usize, _: []const u8, meta: *const phy.PhyFrameMeta, ctx: ?*anyopaque) netdev.RxTapResult {
            const c = @as(*@This(), @ptrCast(@alignCast(ctx.?)));
            c.rx_count += 1;
            c.last_flags = meta.flags;
            return .pass;
        }
    };
    var counter: TapCounter = .{};
    const tap_id = netdev.registerRxTap(v1, TapCounter.onRx, &counter).?;
    defer netdev.unregisterRxTap(tap_id);

    // 1. Both in raw_phy_wire: undersize + bad CRC frame passes through to veth1 tap
    try std.testing.expect(netdev.setLinkMode(v0, .raw_phy_wire));
    try std.testing.expect(netdev.setLinkMode(v1, .raw_phy_wire));
    var short_frame: [40]u8 = @splat(0xAB);
    try std.testing.expect(netdev.transmitRawL2(v0, &short_frame, .{
        .flags = phy.PHY_FLAG_UNDERSIZE | phy.PHY_FLAG_BAD_CRC,
    }));
    try std.testing.expectEqual(@as(usize, 1), counter.rx_count);
    try std.testing.expect((counter.last_flags & phy.PHY_FLAG_UNDERSIZE) != 0);
    try std.testing.expect((counter.last_flags & phy.PHY_FLAG_BAD_CRC) != 0);

    // 2. veth1 in ieee8023_mac_filter (DUT): drops undersize and bad-CRC frames and increments counters
    try std.testing.expect(netdev.setLinkMode(v1, .ieee8023_mac_filter));
    try std.testing.expect(netdev.transmitRawL2(v0, &short_frame, .{
        .flags = phy.PHY_FLAG_UNDERSIZE,
    }));
    try std.testing.expectEqual(@as(usize, 1), counter.rx_count);
    try std.testing.expectEqual(@as(u64, 1), netdev.getConst(v1).?.stats.rx_length_errors);

    var wire_bad_crc: [64]u8 = @splat(0xCD);
    _ = crc32.appendFcs(&wire_bad_crc, wire_bad_crc[0..60]).?;
    wire_bad_crc[60] ^= 0xFF;
    try std.testing.expect(netdev.transmitRawL2(v0, &wire_bad_crc, .{
        .flags = phy.PHY_FLAG_HAS_FCS,
    }));
    try std.testing.expectEqual(@as(usize, 1), counter.rx_count);
    try std.testing.expectEqual(@as(u64, 1), netdev.getConst(v1).?.stats.rx_crc_errors);
    try std.testing.expectEqual(@as(u64, 2), netdev.getConst(v1).?.stats.rx_errors);

    // 3. Valid 64B frame with good FCS passes through ieee8023_mac_filter
    wire_bad_crc[60] ^= 0xFF;
    try std.testing.expect(netdev.transmitRawL2(v0, &wire_bad_crc, .{
        .flags = phy.PHY_FLAG_HAS_FCS,
    }));
    try std.testing.expectEqual(@as(usize, 2), counter.rx_count);
}
