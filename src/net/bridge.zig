// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Layer 2 Learning Bridge & IEEE 802.3 DUT (errored-frame filtering & MAC forwarding).

const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const timer = @import("../drivers/timer.zig");
const phy = @import("phy.zig");
const netdev = @import("netdev.zig");

pub const MAX_BRIDGE_PORTS: usize = 8;
pub const MAC_TABLE_SIZE: usize = 64;
pub const DEFAULT_MAC_AGE_TICKS: u64 = 300 * timer.HZ;

pub const BridgeMacEntry = struct {
    valid: bool = false,
    mac: [6]u8 = @splat(0),
    port_dev_idx: usize = 0,
    last_seen_tick: u64 = 0,
    is_static: bool = false,
};

pub const BridgeStats = struct {
    forwarded_frames: u64 = 0,
    flooded_frames: u64 = 0,
    dropped_errored: u64 = 0,
    hairpin_drops: u64 = 0,
    learned_macs: usize = 0,
};

var bridge_lock: spinlock.IrqSpinLock = .init(.device);
var bridge_dev_idx: ?usize = null;
var ports: [MAX_BRIDGE_PORTS]?usize = @splat(null);
var mac_table: [MAC_TABLE_SIZE]BridgeMacEntry = @splat(.{});
var stats: BridgeStats = .{};

pub fn init() void {
    const guard = bridge_lock.acquire();
    defer guard.release();
    bridge_dev_idx = null;
    ports = @splat(null);
    mac_table = @splat(.{});
    stats = .{};
}

fn isMulticastOrBroadcast(mac: [6]u8) bool {
    return (mac[0] & 0x01) != 0;
}

fn isZeroMac(mac: [6]u8) bool {
    return std.mem.eql(u8, &mac, &[_]u8{ 0, 0, 0, 0, 0, 0 });
}

fn learnMacLocked(mac: [6]u8, port_idx: usize, now_tick: u64) void {
    if (isMulticastOrBroadcast(mac) or isZeroMac(mac)) return;

    var free_slot: ?usize = null;
    var oldest_slot: usize = 0;
    var oldest_tick: u64 = std.math.maxInt(u64);

    for (&mac_table, 0..) |*e, i| {
        if (e.valid and std.mem.eql(u8, &e.mac, &mac)) {
            if (!e.is_static) {
                e.port_dev_idx = port_idx;
                e.last_seen_tick = now_tick;
            }
            return;
        }
        if (!e.valid and free_slot == null) {
            free_slot = i;
        }
        if (e.valid and !e.is_static and e.last_seen_tick < oldest_tick) {
            oldest_tick = e.last_seen_tick;
            oldest_slot = i;
        }
    }

    const target = free_slot orelse oldest_slot;
    mac_table[target] = .{
        .valid = true,
        .mac = mac,
        .port_dev_idx = port_idx,
        .last_seen_tick = now_tick,
        .is_static = false,
    };
}

pub fn learnMac(mac: [6]u8, port_dev_idx: usize, now_tick: u64) void {
    const guard = bridge_lock.acquire();
    defer guard.release();
    learnMacLocked(mac, port_dev_idx, now_tick);
}

pub fn lookupMac(mac: [6]u8) ?usize {
    const guard = bridge_lock.acquire();
    defer guard.release();
    for (&mac_table) |*e| {
        if (e.valid and std.mem.eql(u8, &e.mac, &mac)) {
            return e.port_dev_idx;
        }
    }
    return null;
}

pub fn addStaticMac(mac: [6]u8, port_dev_idx: usize) bool {
    if (isMulticastOrBroadcast(mac) or isZeroMac(mac)) return false;
    const guard = bridge_lock.acquire();
    defer guard.release();
    for (&mac_table) |*e| {
        if (e.valid and std.mem.eql(u8, &e.mac, &mac)) {
            e.port_dev_idx = port_dev_idx;
            e.is_static = true;
            return true;
        }
    }
    for (&mac_table) |*e| {
        if (!e.valid) {
            e.* = .{
                .valid = true,
                .mac = mac,
                .port_dev_idx = port_dev_idx,
                .last_seen_tick = 0,
                .is_static = true,
            };
            return true;
        }
    }
    return false;
}

pub fn ageMacTable(now_tick: u64, max_age_ticks: u64) void {
    const guard = bridge_lock.acquire();
    defer guard.release();
    for (&mac_table) |*e| {
        if (e.valid and !e.is_static) {
            if (now_tick -% e.last_seen_tick >= max_age_ticks) {
                e.* = .{};
            }
        }
    }
}

pub fn flushMacTable() void {
    const guard = bridge_lock.acquire();
    defer guard.release();
    for (&mac_table) |*e| {
        if (e.valid and !e.is_static) {
            e.* = .{};
        }
    }
}

pub fn getStats() BridgeStats {
    const guard = bridge_lock.acquire();
    defer guard.release();
    var out = stats;
    var cnt: usize = 0;
    for (&mac_table) |*e| {
        if (e.valid) cnt += 1;
    }
    out.learned_macs = cnt;
    return out;
}

fn bridgeTx(br_idx: usize, frame: []const u8, meta_opt: ?phy.PhyFrameMeta) bool {
    if (frame.len < 14) return false;
    const dst_mac: [6]u8 = frame[0..6].*;

    var egress_list: [MAX_BRIDGE_PORTS]usize = undefined;
    var egress_count: usize = 0;

    {
        const guard = bridge_lock.acquire();
        defer guard.release();
        if (bridge_dev_idx != @as(?usize, br_idx)) return false;

        if (!isMulticastOrBroadcast(dst_mac)) {
            for (&mac_table) |*e| {
                if (e.valid and std.mem.eql(u8, &e.mac, &dst_mac)) {
                    egress_list[0] = e.port_dev_idx;
                    egress_count = 1;
                    stats.forwarded_frames += 1;
                    break;
                }
            }
        }
        if (egress_count == 0) {
            for (ports) |p_opt| {
                if (p_opt) |p| {
                    egress_list[egress_count] = p;
                    egress_count += 1;
                }
            }
            stats.flooded_frames += 1;
        }
    }

    if (netdev.get(br_idx)) |br| {
        br.stats.tx_packets += 1;
        br.stats.tx_bytes += frame.len;
    }

    var any_ok = false;
    for (0..egress_count) |i| {
        if (netdev.transmitRawL2(egress_list[i], frame, meta_opt)) {
            any_ok = true;
        }
    }
    return any_ok;
}

pub fn createBridge(name: []const u8) ?usize {
    netdev.ensureInit();
    var existing_opt: ?usize = null;
    {
        const guard = bridge_lock.acquire();
        defer guard.release();
        existing_opt = bridge_dev_idx;
    }
    if (existing_opt) |existing| {
        if (netdev.getConst(existing) != null) return existing;
        const guard = bridge_lock.acquire();
        defer guard.release();
        if (bridge_dev_idx == @as(?usize, existing)) {
            bridge_dev_idx = null;
        }
    }

    const idx = netdev.registerDevice(.{
        .name = name,
        .kind = .bridge,
        .mtu = netdev.DEFAULT_ETHER_MTU,
        .mac = .{ 0x02, 0x54, 0x4E, 0x42, 0x00, 0x01 },
        .phy_cfg = .{
            .speed_mbps = 400_000,
            .duplex = .full,
            .media = .other,
            .autoneg = false,
            .link_up = true,
            .max_speed_mbps = 800_000,
        },
        .link_mode = .ieee8023_mac_filter,
        .tx_fn = bridgeTx,
    }) orelse return null;

    const guard = bridge_lock.acquire();
    defer guard.release();
    bridge_dev_idx = idx;
    return idx;
}

pub fn ensureBridge() ?usize {
    return createBridge("br0");
}

pub fn addPort(br_idx: usize, port_dev_idx: usize) bool {
    if (br_idx == port_dev_idx) return false;
    const br = netdev.get(br_idx) orelse return false;
    const port = netdev.get(port_dev_idx) orelse return false;
    if (br.kind != .bridge) return false;

    const guard = bridge_lock.acquire();
    defer guard.release();
    if (bridge_dev_idx != @as(?usize, br_idx)) return false;

    for (ports) |p_opt| {
        if (p_opt == @as(?usize, port_dev_idx)) return true;
    }
    for (&ports) |*slot| {
        if (slot.* == null) {
            slot.* = port_dev_idx;
            port.bridge_master_idx = br_idx;
            port.link_mode = .ieee8023_mac_filter;
            return true;
        }
    }
    return false;
}

pub fn removePort(br_idx: usize, port_dev_idx: usize) bool {
    var removed = false;
    {
        const guard = bridge_lock.acquire();
        defer guard.release();
        if (bridge_dev_idx != @as(?usize, br_idx)) return false;

        for (&ports) |*slot| {
            if (slot.* == @as(?usize, port_dev_idx)) {
                slot.* = null;
                for (&mac_table) |*e| {
                    if (e.valid and e.port_dev_idx == port_dev_idx) {
                        e.* = .{};
                    }
                }
                removed = true;
                break;
            }
        }
    }
    if (removed) {
        if (netdev.get(port_dev_idx)) |port| {
            port.bridge_master_idx = null;
        }
    }
    return removed;
}

/// Process an ingress frame received on a bridge port (IEEE 802.3 DUT validation + MAC learning + forwarding).
pub fn onPortRx(ingress_dev_idx: usize, frame: []const u8, meta_in: *const phy.PhyFrameMeta) void {
    const ingress = netdev.get(ingress_dev_idx) orelse return;
    const mtu16: u16 = @intCast(@min(ingress.mtu, std.math.maxInt(u16)));

    // Strict IEEE 802.3 DUT check (drops bad CRC, <64B wire incl FCS, >MTU+18B, dribble, alignment).
    const vres = phy.validateRxFrame(frame, meta_in.*, mtu16);
    if (!vres.valid) {
        phy.recordRxErrorStats(&ingress.stats, vres);
        const guard = bridge_lock.acquire();
        defer guard.release();
        stats.dropped_errored += 1;
        return;
    }

    const l2_frame = if ((vres.meta.flags & phy.PHY_FLAG_HAS_FCS) != 0 and frame.len >= 4)
        frame[0 .. frame.len - 4]
    else
        frame;
    if (l2_frame.len < 14) {
        const guard = bridge_lock.acquire();
        defer guard.release();
        stats.dropped_errored += 1;
        return;
    }

    const dst_mac: [6]u8 = l2_frame[0..6].*;
    const src_mac: [6]u8 = l2_frame[6..12].*;
    const now_tick = timer.getTicks();

    var egress_list: [MAX_BRIDGE_PORTS]usize = undefined;
    var egress_count: usize = 0;
    var br_idx_opt: ?usize = null;

    {
        const guard = bridge_lock.acquire();
        defer guard.release();
        br_idx_opt = bridge_dev_idx;
        learnMacLocked(src_mac, ingress_dev_idx, now_tick);

        if (!isMulticastOrBroadcast(dst_mac)) {
            for (&mac_table) |*e| {
                if (e.valid and std.mem.eql(u8, &e.mac, &dst_mac)) {
                    if (e.port_dev_idx == ingress_dev_idx) {
                        stats.hairpin_drops += 1;
                        return;
                    }
                    egress_list[0] = e.port_dev_idx;
                    egress_count = 1;
                    stats.forwarded_frames += 1;
                    break;
                }
            }
        }

        if (egress_count == 0) {
            for (ports) |p_opt| {
                if (p_opt) |p| {
                    if (p != ingress_dev_idx) {
                        egress_list[egress_count] = p;
                        egress_count += 1;
                    }
                }
            }
            if (egress_count > 0) {
                stats.flooded_frames += 1;
            }
        }
    }

    var fwd_meta = vres.meta;
    fwd_meta.flags &= ~(phy.PHY_FLAG_HAS_FCS | phy.PHY_FLAG_TX_RAW_FCS);
    fwd_meta.fcs_wire = 0;
    fwd_meta.fcs_computed = 0;
    fwd_meta.wire_bit_len = 0;

    if (br_idx_opt) |br_idx| {
        if (netdev.getConst(br_idx)) |br| {
            if (isMulticastOrBroadcast(dst_mac) or std.mem.eql(u8, &dst_mac, &br.mac)) {
                netdev.deliverRxL2(br_idx, l2_frame, fwd_meta);
            }
        }
    }

    for (0..egress_count) |i| {
        _ = netdev.transmitRawL2(egress_list[i], l2_frame, fwd_meta);
    }
}

test "L2 bridge DUT drops errored frames and forwards valid learned MACs" {
    const crc32 = @import("crc32.zig");
    const veth = @import("veth.zig");

    netdev.init();
    veth.resetForTests();
    init();

    const p1 = veth.createVethPair("dut0", "gen0").?;
    const p2 = veth.createVethPair("dut1", "gen1").?;
    const br = ensureBridge().?;
    try std.testing.expect(addPort(br, p1.a_idx));
    try std.testing.expect(addPort(br, p2.a_idx));
    try std.testing.expect(netdev.setLinkMode(p1.b_idx, .raw_phy_wire));

    const TapRec = struct {
        count: usize = 0,
        fn onRx(_: usize, _: []const u8, _: *const phy.PhyFrameMeta, ctx: ?*anyopaque) netdev.RxTapResult {
            const r = @as(*@This(), @ptrCast(@alignCast(ctx.?)));
            r.count += 1;
            return .pass;
        }
    };
    var gen1_rx: TapRec = .{};
    const tap_id = netdev.registerRxTap(p2.b_idx, TapRec.onRx, &gen1_rx).?;
    defer netdev.unregisterRxTap(tap_id);

    // Send bad CRC frame from gen0 -> dut0 -> bridge must drop before reaching gen1
    var frame: [64]u8 = @splat(0);
    @memcpy(frame[0..6], &[_]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x02 });
    @memcpy(frame[6..12], &[_]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 });
    frame[12] = 0x08;
    frame[13] = 0x00;
    _ = crc32.appendFcs(&frame, frame[0..60]).?;
    frame[62] ^= 0x55;
    try std.testing.expect(netdev.transmitRawL2(p1.b_idx, &frame, .{ .flags = phy.PHY_FLAG_HAS_FCS }));
    try std.testing.expectEqual(@as(usize, 0), gen1_rx.count);
    try std.testing.expectEqual(@as(u64, 1), netdev.getConst(p1.a_idx).?.stats.rx_crc_errors);

    // Fix CRC and set TX_RAW_FCS | HAS_FCS -> bridge strips FCS and forwards valid 60B L2 frame to dut1 -> gen1
    frame[62] ^= 0x55;
    try std.testing.expect(netdev.transmitRawL2(p1.b_idx, &frame, .{
        .flags = phy.PHY_FLAG_HAS_FCS | phy.PHY_FLAG_TX_RAW_FCS,
    }));
    try std.testing.expectEqual(@as(usize, 1), gen1_rx.count);
    try std.testing.expectEqual(@as(u64, 0), netdev.getConst(p2.b_idx).?.stats.rx_errors);
    try std.testing.expectEqual(p1.a_idx, lookupMac(.{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 }).?);
}
