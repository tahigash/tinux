// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Unified Network Device (NetDev) registry, L2 TX/RX dispatch, and raw L2 RX tap hooks.

const std = @import("std");
const builtin = @import("builtin");
const spinlock = @import("../sync/spinlock.zig");
const clock = @import("../drivers/clock.zig");
const phy = @import("phy.zig");

pub const MAX_NETDEVS: usize = 16; // ifindex 1..16
pub const MAX_IFNAME_LEN: usize = 16;
pub const MAX_RX_TAPS: usize = 32;

/// Linux net/if.h interface flags.
pub const IFF_UP: u32 = 1 << 0;
pub const IFF_BROADCAST: u32 = 1 << 1;
pub const IFF_DEBUG: u32 = 1 << 2;
pub const IFF_LOOPBACK: u32 = 1 << 3;
pub const IFF_POINTOPOINT: u32 = 1 << 4;
pub const IFF_NOTRAILERS: u32 = 1 << 5;
pub const IFF_RUNNING: u32 = 1 << 6;
pub const IFF_NOARP: u32 = 1 << 7;
pub const IFF_PROMISC: u32 = 1 << 8;
pub const IFF_ALLMULTI: u32 = 1 << 9;
pub const IFF_MULTICAST: u32 = 1 << 12;

/// Linux if_arp.h hardware types (/sys/class/net/<dev>/type).
pub const ARPHRD_ETHER: u16 = 1;
pub const ARPHRD_LOOPBACK: u16 = 772;

/// Minimum/maximum Ethernet MTU (jumbo frames up to 9600B).
pub const MIN_ETHER_MTU: u32 = 68;
pub const DEFAULT_ETHER_MTU: u32 = 1500;
pub const MAX_ETHER_MTU: u32 = 9600;
pub const LOOPBACK_MTU: u32 = 65536;

pub const DevKind = enum(u8) {
    loopback = 0,
    virtio_net = 1,
    veth = 2,
    bridge = 3,

    pub fn name(self: DevKind) []const u8 {
        return switch (self) {
            .loopback => "loopback",
            .virtio_net => "virtio-net",
            .veth => "veth",
            .bridge => "bridge",
        };
    }
};

pub const LinkMode = enum(u8) {
    /// Passes all frames including Bad CRC / Undersize / Oversize / Dribble / Alignment with PhyFrameMeta.
    raw_phy_wire = 0,
    /// Enforces IEEE 802.3 validation, drops errored frames, updates error counters.
    ieee8023_mac_filter = 1,

    pub fn name(self: LinkMode) []const u8 {
        return switch (self) {
            .raw_phy_wire => "raw_phy_wire",
            .ieee8023_mac_filter => "ieee8023_mac_filter",
        };
    }
};

pub const RxTapResult = enum(u8) {
    pass = 0,
    consumed = 1,
};

pub const RxTapFn = *const fn (
    dev_idx: usize,
    frame: []const u8,
    meta: *const phy.PhyFrameMeta,
    ctx: ?*anyopaque,
) RxTapResult;

pub const TxFrameFn = *const fn (
    dev_idx: usize,
    frame: []const u8,
    meta: ?phy.PhyFrameMeta,
) bool;

pub const RxTapEntry = struct {
    active: bool = false,
    dev_filter: ?usize = null, // null = match all interfaces
    raw_phy_monitor: bool = false,
    callback: ?RxTapFn = null,
    ctx: ?*anyopaque = null,
};

pub const NetDev = struct {
    in_use: bool = false,
    ifindex: u32 = 0, // 1..MAX_NETDEVS
    name_buf: [MAX_IFNAME_LEN]u8 = @splat(0),
    name_len: usize = 0,
    kind: DevKind = .virtio_net,
    flags: u32 = IFF_UP | IFF_BROADCAST | IFF_RUNNING | IFF_MULTICAST,
    arp_type: u16 = ARPHRD_ETHER,
    mtu: u32 = DEFAULT_ETHER_MTU,
    mac: [6]u8 = @splat(0),
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    netmask: [4]u8 = .{ 0, 0, 0, 0 },
    phy_cfg: phy.PhyConfig = .{},
    stats: phy.PhyStats = .{},
    link_mode: LinkMode = .ieee8023_mac_filter,
    phy_mode: u32 = 0,
    peer_dev_idx: ?usize = null,
    bridge_master_idx: ?usize = null,
    nic_slot: ?usize = null,
    tx_fn: ?TxFrameFn = null,

    pub fn name(self: *const NetDev) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isUp(self: *const NetDev) bool {
        return (self.flags & IFF_UP) != 0;
    }

    pub fn hasCarrier(self: *const NetDev) bool {
        return self.isUp() and self.phy_cfg.link_up;
    }

    pub fn isPromisc(self: *const NetDev) bool {
        return (self.flags & IFF_PROMISC) != 0;
    }
};

pub const RegisterSpec = struct {
    name: []const u8,
    kind: DevKind,
    flags: u32 = IFF_UP | IFF_BROADCAST | IFF_RUNNING | IFF_MULTICAST,
    arp_type: u16 = ARPHRD_ETHER,
    mtu: u32 = DEFAULT_ETHER_MTU,
    mac: [6]u8 = @splat(0),
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    netmask: [4]u8 = .{ 0, 0, 0, 0 },
    phy_cfg: phy.PhyConfig = .{},
    link_mode: LinkMode = .ieee8023_mac_filter,
    nic_slot: ?usize = null,
    tx_fn: ?TxFrameFn = null,
};

var reg_lock: spinlock.IrqSpinLock = .init(.device);
var tap_lock: spinlock.IrqSpinLock = .init(.device);
var initialized: bool = false;

pub var devices: [MAX_NETDEVS]NetDev = @splat(.{});
var rx_taps: [MAX_RX_TAPS]RxTapEntry = @splat(.{});

fn phcTimestampNs() u64 {
    return clock.nowPhcNs();
}

fn loopbackTx(dev_idx: usize, frame: []const u8, meta_opt: ?phy.PhyFrameMeta) bool {
    if (dev_idx >= MAX_NETDEVS or !devices[dev_idx].in_use) return false;
    devices[dev_idx].stats.tx_packets += 1;
    devices[dev_idx].stats.tx_bytes += frame.len;
    if (meta_opt) |m| {
        if (m.hasErrors()) {
            devices[dev_idx].stats.tx_errored_frames += 1;
        }
    }
    deliverRxL2(dev_idx, frame, meta_opt);
    return true;
}

fn initLoopbackLocked() void {
    devices[0] = .{
        .in_use = true,
        .ifindex = 1,
        .name_len = 2,
        .kind = .loopback,
        .flags = IFF_UP | IFF_LOOPBACK | IFF_RUNNING,
        .arp_type = ARPHRD_LOOPBACK,
        .mtu = LOOPBACK_MTU,
        .mac = .{ 0, 0, 0, 0, 0, 0 },
        .ip = .{ 127, 0, 0, 1 },
        .netmask = .{ 255, 0, 0, 0 },
        .phy_cfg = .{
            .speed_mbps = 10_000,
            .duplex = .full,
            .media = .other,
            .autoneg = false,
            .link_up = true,
        },
        .link_mode = .ieee8023_mac_filter,
        .tx_fn = loopbackTx,
    };
    devices[0].name_buf[0] = 'l';
    devices[0].name_buf[1] = 'o';
}

pub fn init() void {
    {
        const guard = reg_lock.acquire();
        defer guard.release();
        for (&devices) |*d| {
            d.* = .{};
        }
        initLoopbackLocked();
        initialized = true;
    }
    {
        const tguard = tap_lock.acquire();
        defer tguard.release();
        for (&rx_taps) |*t| {
            t.* = .{};
        }
    }
}

pub fn ensureInit() void {
    if (!@atomicLoad(bool, &initialized, .acquire)) {
        init();
    }
}

pub fn registerDevice(spec: RegisterSpec) ?usize {
    ensureInit();
    if (spec.name.len == 0 or spec.name.len >= MAX_IFNAME_LEN) return null;

    const guard = reg_lock.acquire();
    defer guard.release();

    // Prevent duplicate interface names
    for (&devices) |*d| {
        if (d.in_use and std.mem.eql(u8, d.name(), spec.name)) {
            return null;
        }
    }

    for (&devices, 0..) |*d, idx| {
        if (!d.in_use) {
            d.* = .{
                .in_use = true,
                .ifindex = @intCast(idx + 1),
                .name_len = spec.name.len,
                .kind = spec.kind,
                .flags = spec.flags,
                .arp_type = spec.arp_type,
                .mtu = spec.mtu,
                .mac = spec.mac,
                .ip = spec.ip,
                .netmask = spec.netmask,
                .phy_cfg = spec.phy_cfg,
                .link_mode = spec.link_mode,
                .nic_slot = spec.nic_slot,
                .tx_fn = spec.tx_fn,
            };
            @memcpy(d.name_buf[0..spec.name.len], spec.name);
            return idx;
        }
    }
    return null;
}

pub fn unregisterDevice(dev_idx: usize) bool {
    if (dev_idx == 0 or dev_idx >= MAX_NETDEVS) return false;
    const guard = reg_lock.acquire();
    defer guard.release();
    if (!devices[dev_idx].in_use) return false;
    devices[dev_idx] = .{};
    return true;
}

pub fn lookupByName(ifname: []const u8) ?usize {
    ensureInit();
    const guard = reg_lock.acquire();
    defer guard.release();
    for (&devices, 0..) |*d, idx| {
        if (d.in_use and std.mem.eql(u8, d.name(), ifname)) {
            return idx;
        }
    }
    return null;
}

pub fn lookupByIfindex(ifindex: u32) ?usize {
    ensureInit();
    if (ifindex == 0 or ifindex > MAX_NETDEVS) return null;
    const idx: usize = @intCast(ifindex - 1);
    const guard = reg_lock.acquire();
    defer guard.release();
    if (devices[idx].in_use) return idx;
    return null;
}

pub fn get(dev_idx: usize) ?*NetDev {
    if (dev_idx >= MAX_NETDEVS) return null;
    if (!devices[dev_idx].in_use) return null;
    return &devices[dev_idx];
}

pub fn getConst(dev_idx: usize) ?*const NetDev {
    if (dev_idx >= MAX_NETDEVS) return null;
    if (!devices[dev_idx].in_use) return null;
    return &devices[dev_idx];
}

pub fn getByName(ifname: []const u8) ?*NetDev {
    const idx = lookupByName(ifname) orelse return null;
    return &devices[idx];
}

pub fn getByIfindex(ifindex: u32) ?*NetDev {
    const idx = lookupByIfindex(ifindex) orelse return null;
    return &devices[idx];
}

pub fn setFlags(dev_idx: usize, flags: u32) bool {
    const guard = reg_lock.acquire();
    defer guard.release();
    if (dev_idx >= MAX_NETDEVS or !devices[dev_idx].in_use) return false;
    devices[dev_idx].flags = flags;
    return true;
}

pub fn setMtu(dev_idx: usize, mtu: u32) bool {
    const guard = reg_lock.acquire();
    defer guard.release();
    if (dev_idx >= MAX_NETDEVS or !devices[dev_idx].in_use) return false;
    if (devices[dev_idx].kind == .loopback) {
        if (mtu < MIN_ETHER_MTU or mtu > LOOPBACK_MTU) return false;
    } else {
        if (mtu < MIN_ETHER_MTU or mtu > MAX_ETHER_MTU) return false;
    }
    devices[dev_idx].mtu = mtu;
    return true;
}

pub fn setLinkMode(dev_idx: usize, mode: LinkMode) bool {
    const guard = reg_lock.acquire();
    defer guard.release();
    if (dev_idx >= MAX_NETDEVS or !devices[dev_idx].in_use) return false;
    devices[dev_idx].link_mode = mode;
    return true;
}

pub fn setPhyMode(dev_idx: usize, mode_mask: u32) bool {
    const guard = reg_lock.acquire();
    defer guard.release();
    if (dev_idx >= MAX_NETDEVS or !devices[dev_idx].in_use) return false;
    devices[dev_idx].phy_mode = mode_mask;
    return true;
}

pub fn countDevices() usize {
    ensureInit();
    const guard = reg_lock.acquire();
    defer guard.release();
    var count: usize = 0;
    for (&devices) |*d| {
        if (d.in_use) count += 1;
    }
    return count;
}

pub fn registerRxTap(dev_filter: ?usize, cb: RxTapFn, ctx: ?*anyopaque) ?usize {
    ensureInit();
    const guard = tap_lock.acquire();
    defer guard.release();
    for (&rx_taps, 0..) |*t, idx| {
        if (!t.active) {
            t.* = .{
                .active = true,
                .dev_filter = dev_filter,
                .callback = cb,
                .ctx = ctx,
            };
            return idx;
        }
    }
    return null;
}

pub fn unregisterRxTap(tap_id: usize) void {
    if (tap_id >= MAX_RX_TAPS) return;
    const guard = tap_lock.acquire();
    defer guard.release();
    rx_taps[tap_id] = .{};
}

pub fn setRxTapRawMonitor(tap_id: usize, raw_monitor: bool) void {
    if (tap_id >= MAX_RX_TAPS) return;
    const guard = tap_lock.acquire();
    defer guard.release();
    if (rx_taps[tap_id].active) {
        rx_taps[tap_id].raw_phy_monitor = raw_monitor;
    }
}

pub fn unregisterRxTapByCtx(cb: RxTapFn, ctx: ?*anyopaque) void {
    const guard = tap_lock.acquire();
    defer guard.release();
    for (&rx_taps) |*t| {
        if (t.active and t.callback == cb and t.ctx == ctx) {
            t.* = .{};
        }
    }
}

pub fn transmitRawL2(dev_idx: usize, frame: []const u8, meta_in: ?phy.PhyFrameMeta) bool {
    ensureInit();
    if (frame.len == 0 or dev_idx >= MAX_NETDEVS) return false;

    var tx_fn_opt: ?TxFrameFn = null;
    {
        const guard = reg_lock.acquire();
        defer guard.release();
        const dev = &devices[dev_idx];
        if (!dev.in_use) return false;
        if (!dev.isUp()) {
            dev.stats.tx_dropped += 1;
            return false;
        }
        tx_fn_opt = dev.tx_fn;
    }

    const tx_fn = tx_fn_opt orelse return false;
    return tx_fn(dev_idx, frame, meta_in);
}

fn snapshotTaps(out: *[MAX_RX_TAPS]RxTapEntry) usize {
    const guard = tap_lock.acquire();
    defer guard.release();
    var count: usize = 0;
    for (&rx_taps) |t| {
        if (t.active and t.callback != null) {
            out[count] = t;
            count += 1;
        }
    }
    return count;
}

pub fn deliverRxL2(dev_idx: usize, frame: []const u8, meta_in: ?phy.PhyFrameMeta) void {
    ensureInit();
    if (dev_idx >= MAX_NETDEVS) return;

    var meta: phy.PhyFrameMeta = meta_in orelse .{};
    if (meta.magic != phy.PHY_META_MAGIC) {
        meta.magic = phy.PHY_META_MAGIC;
    }
    if (meta.hw_ts_ns == 0) {
        const ts = phcTimestampNs();
        if (ts != 0) {
            meta.hw_ts_ns = ts;
            meta.flags |= phy.PHY_FLAG_HW_TIMESTAMP;
        }
    } else {
        meta.flags |= phy.PHY_FLAG_HW_TIMESTAMP;
    }

    var dev_kind: DevKind = .virtio_net;
    var nic_slot: ?usize = null;
    var bridge_master: ?usize = null;
    var is_raw_wire = false;
    {
        const guard = reg_lock.acquire();
        defer guard.release();
        const dev = &devices[dev_idx];
        if (!dev.in_use) return;
        if (!dev.isUp()) {
            dev.stats.rx_dropped += 1;
            return;
        }
        dev_kind = dev.kind;
        nic_slot = dev.nic_slot;
        bridge_master = dev.bridge_master_idx;
        is_raw_wire = (dev.link_mode == .raw_phy_wire);

        const mtu16: u16 = @intCast(@min(dev.mtu, std.math.maxInt(u16)));
        const has_fcs = (meta.flags & phy.PHY_FLAG_HAS_FCS) != 0;

        if (is_raw_wire) {
            // Raw PHY wire mode: compute metadata flags without dropping errored frames.
            const vres = phy.validateRxFrame(frame, meta, mtu16);
            meta = vres.meta;
        } else if (dev.kind == .virtio_net and !has_fcs and !meta.hasErrors()) {
            // VirtIO-Net QEMU SLIRP strips FCS and may emit 42B ARP frames < 60B.
            // Validate oversize only so legacy SLIRP traffic is never dropped.
            const max_wire: usize = @as(usize, mtu16) + phy.ETH_HDR_AND_FCS_BYTES;
            if (frame.len + 4 > max_wire) {
                const vres = phy.validateRxFrame(frame, meta, mtu16);
                phy.recordRxErrorStats(&dev.stats, vres);
                return;
            }
            if (meta.wire_bit_len == 0) {
                meta.wire_bit_len = @intCast(@min((frame.len + 4) * 8, std.math.maxInt(u32)));
            }
        } else if (dev.kind != .loopback) {
            // IEEE 802.3 MAC-filter / DUT mode: validate and drop errored frames.
            const vres = phy.validateRxFrame(frame, meta, mtu16);
            meta = vres.meta;
            if (!vres.valid) {
                phy.recordRxErrorStats(&dev.stats, vres);
                return;
            }
        }

        dev.stats.rx_packets += 1;
        dev.stats.rx_bytes += frame.len;
    }

    // Invoke registered raw L2 RX taps (AF_PACKET / TPACKET / AF_XDP / XDP).
    var taps_snap: [MAX_RX_TAPS]RxTapEntry = undefined;
    const tap_count = snapshotTaps(&taps_snap);
    var consumed = false;
    for (0..tap_count) |i| {
        const entry = taps_snap[i];
        if (entry.dev_filter) |f_idx| {
            if (f_idx != dev_idx) continue;
        }
        if (consumed and !entry.raw_phy_monitor) continue;
        if (entry.callback) |cb| {
            if (cb(dev_idx, frame, &meta, entry.ctx) == .consumed) {
                consumed = true;
            }
        }
    }
    if (consumed) return;

    // If enslaved to an L2 bridge, forward valid frames through bridge MAC table.
    if (bridge_master != null and !meta.hasErrors()) {
        const bridge = @import("bridge.zig");
        bridge.onPortRx(dev_idx, frame, &meta);
        return;
    }

    // Deliver valid eth0 frames to the kernel L3 network stack (non-freestanding host tests skip netstack).
    if (builtin.os.tag == .freestanding and dev_kind == .virtio_net and nic_slot == @as(?usize, 0) and !meta.hasErrors()) {
        const netstack = @import("netstack.zig");
        const l2_frame = if ((meta.flags & phy.PHY_FLAG_HAS_FCS) != 0 and frame.len >= 4)
            frame[0 .. frame.len - 4]
        else
            frame;
        netstack.onReceiveFrame(l2_frame);
    }
}

test "NetDev registry lookup, flags, MTU, and RX tap hooks" {
    init();
    const lo_idx = lookupByName("lo").?;
    try std.testing.expectEqual(@as(usize, 0), lo_idx);
    try std.testing.expectEqual(@as(usize, 0), lookupByIfindex(1).?);
    try std.testing.expectEqual(@as(u32, LOOPBACK_MTU), getConst(lo_idx).?.mtu);

    const eth0_idx = registerDevice(.{
        .name = "eth0",
        .kind = .virtio_net,
        .mac = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    }).?;
    try std.testing.expectEqual(@as(u32, 2), getConst(eth0_idx).?.ifindex);
    try std.testing.expect(setMtu(eth0_idx, 9000));
    try std.testing.expect(!setMtu(eth0_idx, 9601));
    try std.testing.expectEqual(@as(u32, 9000), getConst(eth0_idx).?.mtu);

    const TapState = struct {
        count: usize = 0,
        last_len: usize = 0,
        fn onRx(_: usize, frame: []const u8, _: *const phy.PhyFrameMeta, ctx: ?*anyopaque) RxTapResult {
            const st = @as(*@This(), @ptrCast(@alignCast(ctx.?)));
            st.count += 1;
            st.last_len = frame.len;
            return .pass;
        }
    };
    var st: TapState = .{};
    const tap_id = registerRxTap(lo_idx, TapState.onRx, &st).?;
    defer unregisterRxTap(tap_id);

    var pkt: [64]u8 = @splat(0x55);
    try std.testing.expect(transmitRawL2(lo_idx, &pkt, null));
    try std.testing.expectEqual(@as(usize, 1), st.count);
    try std.testing.expectEqual(@as(usize, 64), st.last_len);

    // Verify raw_phy_monitor lets raw-PHY monitor taps see frames consumed by XDP
    const XdpConsumer = struct {
        fn onRx(_: usize, _: []const u8, _: *const phy.PhyFrameMeta, _: ?*anyopaque) RxTapResult {
            return .consumed;
        }
    };
    const tap_xdp = registerRxTap(eth0_idx, XdpConsumer.onRx, null).?;
    defer unregisterRxTap(tap_xdp);
    var plain_st: TapState = .{};
    const tap_plain = registerRxTap(eth0_idx, TapState.onRx, &plain_st).?;
    defer unregisterRxTap(tap_plain);
    var mon_st: TapState = .{};
    const tap_mon = registerRxTap(eth0_idx, TapState.onRx, &mon_st).?;
    defer unregisterRxTap(tap_mon);
    setRxTapRawMonitor(tap_mon, true);

    deliverRxL2(eth0_idx, &pkt, null);
    try std.testing.expectEqual(@as(usize, 0), plain_st.count);
    try std.testing.expectEqual(@as(usize, 1), mon_st.count);
}
