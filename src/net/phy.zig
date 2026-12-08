// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Virtual Layer 1 PHY, IEEE 802.3 RX validation, L1 capability/FEC/PAM4/Pause/PFC/PTP config.

const std = @import("std");
const crc32 = @import("crc32.zig");

/// Magic values for frozen Tinux Raw-PHY ABI ('TNXM' and 'TNXP').
pub const PHY_META_MAGIC: u32 = 0x544E_584D;
pub const PHY_CAP_MAGIC: u32 = 0x544E_5850;
pub const PHY_CAP_VERSION: u32 = 1;

/// TinuxPhyMeta.flags bit definitions (bits 0..7).
pub const PHY_FLAG_HAS_FCS: u32 = 1 << 0;
pub const PHY_FLAG_BAD_CRC: u32 = 1 << 1;
pub const PHY_FLAG_UNDERSIZE: u32 = 1 << 2;
pub const PHY_FLAG_OVERSIZE: u32 = 1 << 3;
pub const PHY_FLAG_DRIBBLE: u32 = 1 << 4;
pub const PHY_FLAG_ALIGNMENT: u32 = 1 << 5;
pub const PHY_FLAG_TX_RAW_FCS: u32 = 1 << 6;
pub const PHY_FLAG_HW_TIMESTAMP: u32 = 1 << 7;

/// Bitmask of all IEEE 802.3 L1/L2 error flags in PhyFrameMeta.flags.
pub const PHY_ERROR_FLAGS_MASK: u32 =
    PHY_FLAG_BAD_CRC |
    PHY_FLAG_UNDERSIZE |
    PHY_FLAG_OVERSIZE |
    PHY_FLAG_DRIBBLE |
    PHY_FLAG_ALIGNMENT;

/// PACKET_TINUX_PHY_MODE (0x7F01) per-socket mode mask bits.
pub const PHY_MODE_RX_ERRORED: u32 = 1 << 0;
pub const PHY_MODE_RX_FCS: u32 = 1 << 1;
pub const PHY_MODE_TX_RAW_FCS: u32 = 1 << 2;
pub const PHY_MODE_TX_ALLOW_UNDERSIZE: u32 = 1 << 3;

/// TinuxPhyCap.caps bits 0..9.
pub const PHY_CAP_RX_ERRORED: u64 = 1 << 0;
pub const PHY_CAP_RX_FCS: u64 = 1 << 1;
pub const PHY_CAP_TX_RAW_FCS: u64 = 1 << 2;
pub const PHY_CAP_TX_ALLOW_UNDERSIZE: u64 = 1 << 3;
pub const PHY_CAP_TX_BAD_CRC: u64 = 1 << 4;
pub const PHY_CAP_TX_DRIBBLE: u64 = 1 << 5;
pub const PHY_CAP_HW_TIMESTAMP: u64 = 1 << 6;
pub const PHY_CAP_400G_800G_L1: u64 = 1 << 7;
pub const PHY_CAP_FEC_CONFIG: u64 = 1 << 8;
pub const PHY_CAP_PFC_PAUSE: u64 = 1 << 9;

pub const ALL_TINUX_PHY_CAPS: u64 =
    PHY_CAP_RX_ERRORED |
    PHY_CAP_RX_FCS |
    PHY_CAP_TX_RAW_FCS |
    PHY_CAP_TX_ALLOW_UNDERSIZE |
    PHY_CAP_TX_BAD_CRC |
    PHY_CAP_TX_DRIBBLE |
    PHY_CAP_HW_TIMESTAMP |
    PHY_CAP_400G_800G_L1 |
    PHY_CAP_FEC_CONFIG |
    PHY_CAP_PFC_PAUSE;

/// IEEE 802.3 minimum wire frame length including 4-byte FCS (64 bytes = 512 bits).
pub const MIN_WIRE_FRAME_BYTES: usize = 64;
/// Standard Ethernet header (14 bytes) + trailing FCS (4 bytes).
pub const ETH_HDR_AND_FCS_BYTES: usize = 18;
/// Maximum supported jumbo wire frame size (9600 MTU + 18B header/FCS + 4B VLAN headroom).
pub const MAX_JUMBO_WIRE_BYTES: usize = 9622;

/// 32-byte extern struct matching TinuxPhyMeta (ABI frozen for SCM_TINUX_PHY_META/TX & XDP headroom).
pub const PhyFrameMeta = extern struct {
    magic: u32 = PHY_META_MAGIC,
    flags: u32 = 0,
    fcs_wire: u32 = 0,
    fcs_computed: u32 = 0,
    wire_bit_len: u32 = 0,
    reserved: u32 = 0,
    hw_ts_ns: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(PhyFrameMeta) == 32);
        std.debug.assert(@offsetOf(PhyFrameMeta, "magic") == 0);
        std.debug.assert(@offsetOf(PhyFrameMeta, "flags") == 4);
        std.debug.assert(@offsetOf(PhyFrameMeta, "fcs_wire") == 8);
        std.debug.assert(@offsetOf(PhyFrameMeta, "fcs_computed") == 12);
        std.debug.assert(@offsetOf(PhyFrameMeta, "wire_bit_len") == 16);
        std.debug.assert(@offsetOf(PhyFrameMeta, "reserved") == 20);
        std.debug.assert(@offsetOf(PhyFrameMeta, "hw_ts_ns") == 24);
    }

    pub fn isValidMagic(self: PhyFrameMeta) bool {
        return self.magic == PHY_META_MAGIC;
    }

    pub fn hasErrors(self: PhyFrameMeta) bool {
        return (self.flags & PHY_ERROR_FLAGS_MASK) != 0;
    }

    pub fn allowsUndersize(self: PhyFrameMeta) bool {
        return (self.flags & (PHY_FLAG_UNDERSIZE | PHY_FLAG_TX_RAW_FCS)) != 0;
    }
};

/// 32-byte extern struct matching TinuxPhyCap (PACKET_TINUX_PHY_CAP = 0x7F00).
pub const TinuxPhyCap = extern struct {
    magic: u32 = PHY_CAP_MAGIC,
    version: u32 = PHY_CAP_VERSION,
    caps: u64 = ALL_TINUX_PHY_CAPS,
    max_speed_mbps: u32 = 800_000,
    phc_clock_id: u32 = 0,
    reserved: [2]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(TinuxPhyCap) == 32);
        std.debug.assert(@offsetOf(TinuxPhyCap, "magic") == 0);
        std.debug.assert(@offsetOf(TinuxPhyCap, "version") == 4);
        std.debug.assert(@offsetOf(TinuxPhyCap, "caps") == 8);
        std.debug.assert(@offsetOf(TinuxPhyCap, "max_speed_mbps") == 16);
        std.debug.assert(@offsetOf(TinuxPhyCap, "phc_clock_id") == 20);
    }
};

pub const PhyStats = struct {
    rx_packets: u64 = 0,
    tx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    rx_errors: u64 = 0,
    rx_dropped: u64 = 0,
    rx_crc_errors: u64 = 0,
    rx_length_errors: u64 = 0,
    rx_frame_errors: u64 = 0,
    rx_over_errors: u64 = 0,
    tx_errored_frames: u64 = 0,
    tx_dropped: u64 = 0,
};

pub const Duplex = enum(u8) {
    half = 0,
    full = 1,

    pub fn name(self: Duplex) []const u8 {
        return switch (self) {
            .half => "half",
            .full => "full",
        };
    }
};

pub const MediaPort = enum(u8) {
    tp = 0,
    mii = 1,
    fibre = 2,
    da = 3,
    other = 4,

    pub fn name(self: MediaPort) []const u8 {
        return switch (self) {
            .tp => "TP",
            .mii => "MII",
            .fibre => "FIBRE",
            .da => "DA",
            .other => "OTHER",
        };
    }
};

pub const Signaling = enum(u8) {
    auto = 0,
    nrz = 1,
    pam4_53g = 2,
    pam4_106g = 3,

    pub fn name(self: Signaling) []const u8 {
        return switch (self) {
            .auto => "auto",
            .nrz => "NRZ",
            .pam4_53g => "PAM4_53G",
            .pam4_106g => "PAM4_106G",
        };
    }
};

pub const FecMode = enum(u8) {
    no_fec = 0,
    rs_fec = 1,
    rs_fec_kp4 = 2,
    baser_fec = 3,
    llrs_fec = 4,
    auto = 5,

    pub fn name(self: FecMode) []const u8 {
        return switch (self) {
            .no_fec => "none",
            .rs_fec => "rs-fec",
            .rs_fec_kp4 => "rs-fec-kp4",
            .baser_fec => "baser-fec",
            .llrs_fec => "llrs-fec",
            .auto => "auto",
        };
    }
};

/// IEEE 802.3x symmetric/asymmetric flow-control pause settings.
pub const PauseConfig = struct {
    autoneg: bool = true,
    rx_pause: bool = false,
    tx_pause: bool = false,
};

/// IEEE 802.1Qbb Priority Flow Control (PFC) configuration across 8 CoS priorities.
pub const PfcConfig = struct {
    enabled: bool = false,
    priority_mask: u8 = 0,
};

/// Linux SIOCSHWTSTAMP / SIOCGHWTSTAMP compatible hardware timestamping config.
pub const HwtstampConfig = extern struct {
    flags: i32 = 0,
    tx_type: i32 = 0,
    rx_filter: i32 = 0,

    comptime {
        std.debug.assert(@sizeOf(HwtstampConfig) == 12);
    }
};

pub const HWTSTAMP_TX_OFF: i32 = 0;
pub const HWTSTAMP_TX_ON: i32 = 1;
pub const HWTSTAMP_FILTER_NONE: i32 = 0;
pub const HWTSTAMP_FILTER_ALL: i32 = 1;
pub const HWTSTAMP_FILTER_PTP_V2_L2_EVENT: i32 = 9;
pub const HWTSTAMP_FILTER_PTP_V2_EVENT: i32 = 12;

pub const SUPPORTED_SPEEDS_MBPS = [_]u32{
    10,
    100,
    1000,
    2500,
    5000,
    10_000,
    25_000,
    40_000,
    50_000,
    100_000,
    200_000,
    400_000,
    800_000,
};

pub fn isValidSpeedMbps(speed_mbps: u32) bool {
    for (SUPPORTED_SPEEDS_MBPS) |s| {
        if (s == speed_mbps) return true;
    }
    return false;
}

pub fn defaultSignalingForSpeed(speed_mbps: u32) Signaling {
    if (speed_mbps >= 400_000) return .pam4_106g;
    if (speed_mbps >= 50_000) return .pam4_53g;
    return .nrz;
}

pub fn defaultFecForSpeed(speed_mbps: u32) FecMode {
    if (speed_mbps >= 200_000) return .rs_fec_kp4;
    if (speed_mbps >= 50_000) return .rs_fec;
    if (speed_mbps >= 25_000) return .baser_fec;
    return .no_fec;
}

pub const PhyConfig = struct {
    speed_mbps: u32 = 10_000,
    duplex: Duplex = .full,
    media: MediaPort = .tp,
    autoneg: bool = true,
    signaling: Signaling = .auto,
    fec: FecMode = .auto,
    pause: PauseConfig = .{},
    pfc: PfcConfig = .{},
    hwtstamp_cfg: HwtstampConfig = .{},
    link_up: bool = true,
    max_speed_mbps: u32 = 800_000,

    pub fn effectiveSignaling(self: *const PhyConfig) Signaling {
        if (self.signaling != .auto) return self.signaling;
        return defaultSignalingForSpeed(self.speed_mbps);
    }

    pub fn effectiveFec(self: *const PhyConfig) FecMode {
        if (self.fec != .auto) return self.fec;
        return defaultFecForSpeed(self.speed_mbps);
    }

    pub fn setSpeed(self: *PhyConfig, speed_mbps: u32) bool {
        if (!isValidSpeedMbps(speed_mbps) or speed_mbps > self.max_speed_mbps) return false;
        self.speed_mbps = speed_mbps;
        return true;
    }
};

pub const LinkCompatReason = enum(u8) {
    ok = 0,
    link_down,
    invalid_speed,
    speed_mismatch,
    duplex_mismatch,
    media_mismatch,
    signaling_mismatch,
    fec_mismatch,
    fec_required_for_pam4,
};

pub const LinkCompatResult = struct {
    compatible: bool = false,
    reason: LinkCompatReason = .ok,
    negotiated_speed_mbps: u32 = 0,
    negotiated_duplex: Duplex = .full,
    negotiated_signaling: Signaling = .nrz,
    negotiated_fec: FecMode = .no_fec,
    rx_pause: bool = false,
    tx_pause: bool = false,
    pfc_mask: u8 = 0,
};

/// Check Layer 1 link-partner compatibility across speed, duplex, media, PAM4 signaling, FEC, Pause, and PFC.
pub fn checkLinkPartner(local: *const PhyConfig, partner: *const PhyConfig) LinkCompatResult {
    if (!local.link_up or !partner.link_up) {
        return .{ .compatible = false, .reason = .link_down };
    }
    if (!isValidSpeedMbps(local.speed_mbps) or !isValidSpeedMbps(partner.speed_mbps)) {
        return .{ .compatible = false, .reason = .invalid_speed };
    }

    // Speed & duplex negotiation
    var neg_speed: u32 = 0;
    var neg_duplex: Duplex = .full;
    if (local.autoneg and partner.autoneg) {
        neg_speed = @min(local.speed_mbps, partner.speed_mbps);
        neg_duplex = if (local.duplex == .half or partner.duplex == .half) .half else .full;
    } else {
        if (local.speed_mbps != partner.speed_mbps) {
            return .{ .compatible = false, .reason = .speed_mismatch };
        }
        if (local.duplex != partner.duplex) {
            return .{ .compatible = false, .reason = .duplex_mismatch };
        }
        neg_speed = local.speed_mbps;
        neg_duplex = local.duplex;
    }

    // Media compatibility (MII and OTHER act as virtual/universal media adapters)
    if (local.media != partner.media and
        local.media != .mii and partner.media != .mii and
        local.media != .other and partner.media != .other)
    {
        return .{ .compatible = false, .reason = .media_mismatch };
    }

    // Signaling compatibility (NRZ / PAM4_53G / PAM4_106G)
    const neg_sig: Signaling = blk: {
        if (local.signaling != .auto and partner.signaling != .auto) {
            if (local.signaling != partner.signaling) {
                return .{ .compatible = false, .reason = .signaling_mismatch };
            }
            break :blk local.signaling;
        }
        if (local.signaling != .auto) break :blk local.signaling;
        if (partner.signaling != .auto) break :blk partner.signaling;
        break :blk defaultSignalingForSpeed(neg_speed);
    };

    // FEC compatibility
    const neg_fec: FecMode = blk: {
        if (local.fec != .auto and partner.fec != .auto) {
            if (local.fec != partner.fec) {
                return .{ .compatible = false, .reason = .fec_mismatch };
            }
            break :blk local.fec;
        }
        if (local.fec != .auto) break :blk local.fec;
        if (partner.fec != .auto) break :blk partner.fec;
        break :blk defaultFecForSpeed(neg_speed);
    };

    // IEEE 802.3bs/ck/df: >= 200G PAM4 links require FEC (RS-FEC / KP4 / LLRS-FEC)
    if (neg_speed >= 200_000 and (neg_sig == .pam4_53g or neg_sig == .pam4_106g) and neg_fec == .no_fec) {
        return .{ .compatible = false, .reason = .fec_required_for_pam4 };
    }

    const pfc_mask: u8 = if (local.pfc.enabled and partner.pfc.enabled)
        (local.pfc.priority_mask & partner.pfc.priority_mask)
    else
        0;

    return .{
        .compatible = true,
        .reason = .ok,
        .negotiated_speed_mbps = neg_speed,
        .negotiated_duplex = neg_duplex,
        .negotiated_signaling = neg_sig,
        .negotiated_fec = neg_fec,
        .rx_pause = local.pause.rx_pause and partner.pause.tx_pause,
        .tx_pause = local.pause.tx_pause and partner.pause.rx_pause,
        .pfc_mask = pfc_mask,
    };
}

pub const ValidationResult = struct {
    valid: bool = true,
    bad_crc: bool = false,
    undersize: bool = false,
    oversize: bool = false,
    dribble: bool = false,
    alignment: bool = false,
    meta: PhyFrameMeta = .{},
};

/// IEEE 802.3 RX frame validator checking wire length (<64B incl 4B FCS, >MTU+18B),
/// CRC-32 FCS integrity, nibble dribble, and alignment errors.
pub fn validateRxFrame(frame: []const u8, meta_in: ?PhyFrameMeta, mtu: u16) ValidationResult {
    var meta: PhyFrameMeta = meta_in orelse .{};
    if (meta.magic != PHY_META_MAGIC) {
        meta.magic = PHY_META_MAGIC;
    }

    const has_fcs = (meta.flags & PHY_FLAG_HAS_FCS) != 0;
    const wire_len: usize = if (has_fcs) frame.len else frame.len + 4;

    if (meta.wire_bit_len == 0) {
        meta.wire_bit_len = @intCast(@min(wire_len * 8, std.math.maxInt(u32)));
    }

    const dribble = ((meta.flags & PHY_FLAG_DRIBBLE) != 0) or ((meta.wire_bit_len % 8) != 0);
    const undersize = (wire_len < MIN_WIRE_FRAME_BYTES) or ((meta.flags & PHY_FLAG_UNDERSIZE) != 0);
    const max_wire: usize = @as(usize, mtu) + ETH_HDR_AND_FCS_BYTES;
    const oversize = (wire_len > max_wire) or ((meta.flags & PHY_FLAG_OVERSIZE) != 0);

    var bad_crc = (meta.flags & PHY_FLAG_BAD_CRC) != 0;
    if (has_fcs) {
        if (frame.len < 4) {
            bad_crc = true;
            meta.fcs_wire = 0;
            meta.fcs_computed = crc32.computeFcs(frame);
        } else {
            const payload = frame[0 .. frame.len - 4];
            const fcs_wire = crc32.readWireFcs(frame) orelse 0;
            const fcs_comp = crc32.computeFcs(payload);
            meta.fcs_wire = fcs_wire;
            meta.fcs_computed = fcs_comp;
            if (fcs_wire != fcs_comp) {
                bad_crc = true;
            }
        }
    } else {
        const comp = crc32.computeFcs(frame);
        if (meta.fcs_computed == 0) {
            meta.fcs_computed = comp;
        }
        if (meta.fcs_wire == 0) {
            meta.fcs_wire = if (bad_crc) (meta.fcs_computed ^ 0xDEAD_BEEF) else meta.fcs_computed;
        } else if (meta.fcs_wire != meta.fcs_computed) {
            bad_crc = true;
        }
    }

    const alignment = ((meta.flags & PHY_FLAG_ALIGNMENT) != 0) or (dribble and bad_crc);

    if (bad_crc) meta.flags |= PHY_FLAG_BAD_CRC;
    if (undersize) meta.flags |= PHY_FLAG_UNDERSIZE;
    if (oversize) meta.flags |= PHY_FLAG_OVERSIZE;
    if (dribble) meta.flags |= PHY_FLAG_DRIBBLE;
    if (alignment) meta.flags |= PHY_FLAG_ALIGNMENT;

    const any_err = bad_crc or undersize or oversize or dribble or alignment;
    return .{
        .valid = !any_err,
        .bad_crc = bad_crc,
        .undersize = undersize,
        .oversize = oversize,
        .dribble = dribble,
        .alignment = alignment,
        .meta = meta,
    };
}

/// Record IEEE 802.3 validation errors into `stats` per Linux net_device_stats conventions.
pub fn recordRxErrorStats(stats: *PhyStats, res: ValidationResult) void {
    stats.rx_errors += 1;
    stats.rx_dropped += 1;
    if (res.bad_crc) stats.rx_crc_errors += 1;
    if (res.undersize) stats.rx_length_errors += 1;
    if (res.oversize) {
        stats.rx_length_errors += 1;
        stats.rx_over_errors += 1;
    }
    if (res.dribble or res.alignment) stats.rx_frame_errors += 1;
}

test "PhyFrameMeta ABI and IEEE 802.3 RX validation" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(PhyFrameMeta));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(TinuxPhyCap));

    // Valid 64B wire frame with FCS
    var good_wire: [64]u8 = @splat(0x11);
    _ = crc32.appendFcs(&good_wire, good_wire[0..60]).?;
    const good_res = validateRxFrame(&good_wire, .{ .flags = PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(good_res.valid);
    try std.testing.expect(!good_res.bad_crc);
    try std.testing.expect(!good_res.undersize);
    try std.testing.expect(!good_res.oversize);

    // Bad CRC detection
    var bad_crc_wire = good_wire;
    bad_crc_wire[60] ^= 0xFF;
    const bad_crc_res = validateRxFrame(&bad_crc_wire, .{ .flags = PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!bad_crc_res.valid);
    try std.testing.expect(bad_crc_res.bad_crc);

    // Undersize (<64B wire incl 4B FCS)
    var short_wire: [48]u8 = @splat(0x22);
    _ = crc32.appendFcs(&short_wire, short_wire[0..44]).?;
    const short_res = validateRxFrame(&short_wire, .{ .flags = PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!short_res.valid);
    try std.testing.expect(short_res.undersize);

    // Oversize (>MTU+18B)
    var jumbo: [1520]u8 = @splat(0x33);
    _ = crc32.appendFcs(&jumbo, jumbo[0..1516]).?;
    const over_res = validateRxFrame(&jumbo, .{ .flags = PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!over_res.valid);
    try std.testing.expect(over_res.oversize);

    // Nibble dribble + bad CRC -> alignment error
    const drib_res = validateRxFrame(&bad_crc_wire, .{ .flags = PHY_FLAG_HAS_FCS, .wire_bit_len = 64 * 8 + 4 }, 1500);
    try std.testing.expect(!drib_res.valid);
    try std.testing.expect(drib_res.dribble);
    try std.testing.expect(drib_res.alignment);
}

test "L1 link-partner compatibility across 400G/800G PAM4 and FEC" {
    const a = PhyConfig{
        .speed_mbps = 800_000,
        .duplex = .full,
        .media = .fibre,
        .autoneg = true,
        .signaling = .pam4_106g,
        .fec = .rs_fec_kp4,
        .pause = .{ .rx_pause = true, .tx_pause = false },
        .pfc = .{ .enabled = true, .priority_mask = 0x0F },
    };
    const b = PhyConfig{
        .speed_mbps = 400_000,
        .duplex = .full,
        .media = .fibre,
        .autoneg = true,
        .signaling = .auto,
        .fec = .auto,
        .pause = .{ .rx_pause = false, .tx_pause = true },
        .pfc = .{ .enabled = true, .priority_mask = 0x03 },
    };
    const compat = checkLinkPartner(&a, &b);
    try std.testing.expect(compat.compatible);
    try std.testing.expectEqual(@as(u32, 400_000), compat.negotiated_speed_mbps);
    try std.testing.expectEqual(Signaling.pam4_106g, compat.negotiated_signaling);
    try std.testing.expectEqual(FecMode.rs_fec_kp4, compat.negotiated_fec);
    try std.testing.expect(compat.rx_pause);
    try std.testing.expect(!compat.tx_pause);
    try std.testing.expectEqual(@as(u8, 0x03), compat.pfc_mask);

    // 400G PAM4 without FEC must fail
    var no_fec = b;
    no_fec.fec = .no_fec;
    var a_auto_fec = a;
    a_auto_fec.fec = .auto;
    const bad_fec = checkLinkPartner(&a_auto_fec, &no_fec);
    try std.testing.expect(!bad_fec.compatible);
    try std.testing.expectEqual(LinkCompatReason.fec_required_for_pam4, bad_fec.reason);
}
