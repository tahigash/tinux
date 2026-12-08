// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Linux SIOCETHTOOL (0x8946) handler mapped to NetDev Virtual PHY (10M..800G, PAM4, FEC, Pause, PHC).

const std = @import("std");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const uaccess = @import("../mm/uaccess.zig");
const netdev = @import("netdev.zig");
const phy = @import("phy.zig");

const LINK_MODE_WORDS: usize = 3;

fn copyCStringFixed(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(dst.len - 1, src.len);
    @memcpy(dst[0..n], src[0..n]);
}

fn mediaToPort(media: phy.MediaPort) u8 {
    return switch (media) {
        .tp => 0,
        .mii => 1,
        .fibre => 3,
        .da => 5,
        .other => 0xFF,
    };
}

fn portToMedia(port: u8) phy.MediaPort {
    return switch (port) {
        0 => .tp,
        1 => .mii,
        3 => .fibre,
        5 => .da,
        else => .other,
    };
}

fn fecModeToEthtoolMask(fec: phy.FecMode) u32 {
    return switch (fec) {
        .no_fec => linux.ETHTOOL_FEC_OFF,
        .rs_fec, .rs_fec_kp4 => linux.ETHTOOL_FEC_RS,
        .baser_fec => linux.ETHTOOL_FEC_BASER,
        .llrs_fec => linux.ETHTOOL_FEC_LLRS,
        .auto => linux.ETHTOOL_FEC_AUTO,
    };
}

fn ethtoolMaskToFecMode(mask: u32, current_speed: u32) ?phy.FecMode {
    if ((mask & linux.ETHTOOL_FEC_AUTO) != 0) return .auto;
    if ((mask & linux.ETHTOOL_FEC_RS) != 0) {
        return if (current_speed >= 200_000) .rs_fec_kp4 else .rs_fec;
    }
    if ((mask & linux.ETHTOOL_FEC_BASER) != 0) return .baser_fec;
    if ((mask & linux.ETHTOOL_FEC_LLRS) != 0) return .llrs_fec;
    if ((mask & (linux.ETHTOOL_FEC_OFF | linux.ETHTOOL_FEC_NONE)) != 0) return .no_fec;
    return null;
}

fn setBit(words: *[LINK_MODE_WORDS]u32, bit: u32) void {
    const w = bit / 32;
    const b: u5 = @intCast(bit % 32);
    if (w < LINK_MODE_WORDS) {
        words[w] |= (@as(u32, 1) << b);
    }
}

fn fillLinkModeMasks(cfg: *const phy.PhyConfig, supported: *[LINK_MODE_WORDS]u32, advertising: *[LINK_MODE_WORDS]u32, lp: *[LINK_MODE_WORDS]u32) void {
    supported.* = @splat(0);
    advertising.* = @splat(0);
    lp.* = @splat(0);

    // Speed bits across 10M..800G (standard Linux ethtool_link_mode_bit_indices)
    const common_bits = [_]u32{
        0,  1,  2,  3,  5,  // 10/100/1000
        6,  7,  9,  10,     // Autoneg, TP, MII, FIBRE
        12, 13, 14,         // 10000baseT_Full, Pause, Asym_Pause
        24, 25,             // 40000baseCR4/SR4_Full
        31, 34, 38,         // 25000, 50000, 100000
        47, 48,             // 2500baseT, 5000baseT
        49, 50, 51,         // FEC_NONE, FEC_RS, FEC_BASER
        62, 65, 74,         // 200000, 400000, FEC_LLRS
        92,                 // 800000baseCR8_Full
    };
    for (common_bits) |b| {
        setBit(supported, b);
        setBit(advertising, b);
        if (cfg.link_up) setBit(lp, b);
    }
}

pub fn handleIoctl(dev_idx: usize, data_ptr: usize) Errno!void {
    if (data_ptr == 0) return Errno.EFAULT;
    const cmd = uaccess.readStruct(u32, data_ptr) catch return Errno.EFAULT;
    const dev = netdev.get(dev_idx) orelse return Errno.ENODEV;

    switch (cmd) {
        linux.ETHTOOL_GSET => {
            var res: linux.EthtoolCmd = .{
                .cmd = linux.ETHTOOL_GSET,
                .supported = 0x0000_FFFF,
                .advertising = 0x0000_FFFF,
                .speed = @truncate(dev.phy_cfg.speed_mbps),
                .duplex = @intFromEnum(dev.phy_cfg.duplex),
                .port = mediaToPort(dev.phy_cfg.media),
                .autoneg = @intFromBool(dev.phy_cfg.autoneg),
                .speed_hi = @truncate(dev.phy_cfg.speed_mbps >> 16),
                .lp_advertising = if (dev.hasCarrier()) 0x0000_FFFF else 0,
            };
            uaccess.writeStruct(linux.EthtoolCmd, data_ptr, &res) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_SSET => {
            const req = uaccess.readStruct(linux.EthtoolCmd, data_ptr) catch return Errno.EFAULT;
            const full_speed = (@as(u32, req.speed_hi) << 16) | @as(u32, req.speed);
            if (full_speed != 0 and !dev.phy_cfg.setSpeed(full_speed)) {
                return Errno.EINVAL;
            }
            if (req.duplex <= 1) {
                dev.phy_cfg.duplex = @enumFromInt(req.duplex);
            }
            dev.phy_cfg.media = portToMedia(req.port);
            dev.phy_cfg.autoneg = (req.autoneg != 0);
        },
        linux.ETHTOOL_GDRVINFO => {
            var info: linux.EthtoolDrvInfo = .{ .cmd = linux.ETHTOOL_GDRVINFO };
            const drv_name = switch (dev.kind) {
                .virtio_net => "virtio_net",
                .veth => "veth",
                .bridge => "bridge",
                .loopback => "loopback",
            };
            copyCStringFixed(&info.driver, drv_name);
            copyCStringFixed(&info.version, "1.0.0-tinux");
            copyCStringFixed(&info.fw_version, "tinux-phy-800g-v1");
            copyCStringFixed(&info.bus_info, dev.name());
            uaccess.writeStruct(linux.EthtoolDrvInfo, data_ptr, &info) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_GLINK => {
            const val: linux.EthtoolValue = .{
                .cmd = linux.ETHTOOL_GLINK,
                .data = if (dev.hasCarrier()) 1 else 0,
            };
            uaccess.writeStruct(linux.EthtoolValue, data_ptr, &val) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_GLINKSETTINGS => {
            var req = uaccess.readStruct(linux.EthtoolLinkSettings, data_ptr) catch return Errno.EFAULT;
            const caller_nwords = req.link_mode_masks_nwords;
            req.speed = dev.phy_cfg.speed_mbps;
            req.duplex = @intFromEnum(dev.phy_cfg.duplex);
            req.port = mediaToPort(dev.phy_cfg.media);
            req.autoneg = @intFromBool(dev.phy_cfg.autoneg);
            req.transceiver = 1; // internal

            if (caller_nwords <= 0) {
                // Linux ethtool handshake: negative nwords tells caller expected word count
                req.link_mode_masks_nwords = -@as(i8, @intCast(LINK_MODE_WORDS));
                uaccess.writeStruct(linux.EthtoolLinkSettings, data_ptr, &req) catch return Errno.EFAULT;
                return;
            }

            const nwords: usize = @min(@as(usize, @intCast(caller_nwords)), LINK_MODE_WORDS);
            req.link_mode_masks_nwords = @intCast(nwords);
            uaccess.writeStruct(linux.EthtoolLinkSettings, data_ptr, &req) catch return Errno.EFAULT;

            var sup: [LINK_MODE_WORDS]u32 = undefined;
            var adv: [LINK_MODE_WORDS]u32 = undefined;
            var lp: [LINK_MODE_WORDS]u32 = undefined;
            fillLinkModeMasks(&dev.phy_cfg, &sup, &adv, &lp);

            const base = data_ptr + @sizeOf(linux.EthtoolLinkSettings);
            const word_bytes = nwords * @sizeOf(u32);
            uaccess.copyToUser(base, std.mem.sliceAsBytes(sup[0..nwords])) catch return Errno.EFAULT;
            uaccess.copyToUser(base + word_bytes, std.mem.sliceAsBytes(adv[0..nwords])) catch return Errno.EFAULT;
            uaccess.copyToUser(base + 2 * word_bytes, std.mem.sliceAsBytes(lp[0..nwords])) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_SLINKSETTINGS => {
            const req = uaccess.readStruct(linux.EthtoolLinkSettings, data_ptr) catch return Errno.EFAULT;
            if (req.speed != 0 and !dev.phy_cfg.setSpeed(req.speed)) {
                return Errno.EINVAL;
            }
            if (req.duplex <= 1) {
                dev.phy_cfg.duplex = @enumFromInt(req.duplex);
            }
            dev.phy_cfg.media = portToMedia(req.port);
            dev.phy_cfg.autoneg = (req.autoneg != 0);
        },
        linux.ETHTOOL_GPAUSEPARAM => {
            const out: linux.EthtoolPauseParam = .{
                .cmd = linux.ETHTOOL_GPAUSEPARAM,
                .autoneg = @intFromBool(dev.phy_cfg.pause.autoneg),
                .rx_pause = @intFromBool(dev.phy_cfg.pause.rx_pause),
                .tx_pause = @intFromBool(dev.phy_cfg.pause.tx_pause),
            };
            uaccess.writeStruct(linux.EthtoolPauseParam, data_ptr, &out) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_SPAUSEPARAM => {
            const req = uaccess.readStruct(linux.EthtoolPauseParam, data_ptr) catch return Errno.EFAULT;
            dev.phy_cfg.pause.autoneg = (req.autoneg != 0);
            dev.phy_cfg.pause.rx_pause = (req.rx_pause != 0);
            dev.phy_cfg.pause.tx_pause = (req.tx_pause != 0);
        },
        linux.ETHTOOL_GFECPARAM => {
            const out: linux.EthtoolFecParam = .{
                .cmd = linux.ETHTOOL_GFECPARAM,
                .active_fec = fecModeToEthtoolMask(dev.phy_cfg.effectiveFec()),
                .fec = fecModeToEthtoolMask(dev.phy_cfg.fec),
                .reserved = 0,
            };
            uaccess.writeStruct(linux.EthtoolFecParam, data_ptr, &out) catch return Errno.EFAULT;
        },
        linux.ETHTOOL_SFECPARAM => {
            const req = uaccess.readStruct(linux.EthtoolFecParam, data_ptr) catch return Errno.EFAULT;
            const new_fec = ethtoolMaskToFecMode(req.fec, dev.phy_cfg.speed_mbps) orelse return Errno.EINVAL;
            dev.phy_cfg.fec = new_fec;
        },
        linux.ETHTOOL_GFEATURES => {
            var hdr = uaccess.readStruct(linux.EthtoolGFeatures, data_ptr) catch return Errno.EFAULT;
            const caller_sz = hdr.size;
            hdr.size = 1;
            uaccess.writeStruct(linux.EthtoolGFeatures, data_ptr, &hdr) catch return Errno.EFAULT;
            if (caller_sz >= 1) {
                const fcs_bit: u32 = if ((dev.phy_mode & phy.PHY_MODE_RX_FCS) != 0) 1 << 21 else 0;
                const rxall_bit: u32 = if ((dev.phy_mode & phy.PHY_MODE_RX_ERRORED) != 0) 1 << 20 else 0;
                const blk: linux.EthtoolGetFeaturesBlock = .{
                    .available = (1 << 0) | (1 << 1) | (1 << 20) | (1 << 21),
                    .requested = (1 << 0) | rxall_bit | fcs_bit,
                    .active = (1 << 0) | rxall_bit | fcs_bit,
                    .never_changed = 0,
                };
                uaccess.writeStruct(linux.EthtoolGetFeaturesBlock, data_ptr + @sizeOf(linux.EthtoolGFeatures), &blk) catch return Errno.EFAULT;
            }
        },
        linux.ETHTOOL_SFEATURES => {
            const hdr = uaccess.readStruct(linux.EthtoolGFeatures, data_ptr) catch return Errno.EFAULT;
            if (hdr.size >= 1) {
                const blk = uaccess.readStruct(linux.EthtoolSetFeaturesBlock, data_ptr + @sizeOf(linux.EthtoolGFeatures)) catch return Errno.EFAULT;
                if ((blk.valid & (1 << 20)) != 0) {
                    if ((blk.requested & (1 << 20)) != 0) {
                        dev.phy_mode |= phy.PHY_MODE_RX_ERRORED;
                    } else {
                        dev.phy_mode &= ~phy.PHY_MODE_RX_ERRORED;
                    }
                }
                if ((blk.valid & (1 << 21)) != 0) {
                    if ((blk.requested & (1 << 21)) != 0) {
                        dev.phy_mode |= phy.PHY_MODE_RX_FCS;
                    } else {
                        dev.phy_mode &= ~phy.PHY_MODE_RX_FCS;
                    }
                }
            }
        },
        linux.ETHTOOL_GET_TS_INFO => {
            const info: linux.EthtoolTsInfo = .{
                .cmd = linux.ETHTOOL_GET_TS_INFO,
                .so_timestamping =
                    linux.SOF_TIMESTAMPING_TX_HARDWARE |
                    linux.SOF_TIMESTAMPING_TX_SOFTWARE |
                    linux.SOF_TIMESTAMPING_RX_HARDWARE |
                    linux.SOF_TIMESTAMPING_RX_SOFTWARE |
                    linux.SOF_TIMESTAMPING_SOFTWARE |
                    linux.SOF_TIMESTAMPING_RAW_HARDWARE,
                .phc_index = 0, // /dev/ptp0
                .tx_types = (@as(u32, 1) << @intCast(phy.HWTSTAMP_TX_OFF)) |
                    (@as(u32, 1) << @intCast(phy.HWTSTAMP_TX_ON)),
                .rx_filters = (@as(u32, 1) << @intCast(phy.HWTSTAMP_FILTER_NONE)) |
                    (@as(u32, 1) << @intCast(phy.HWTSTAMP_FILTER_ALL)) |
                    (@as(u32, 1) << @intCast(phy.HWTSTAMP_FILTER_PTP_V2_L2_EVENT)) |
                    (@as(u32, 1) << @intCast(phy.HWTSTAMP_FILTER_PTP_V2_EVENT)),
            };
            uaccess.writeStruct(linux.EthtoolTsInfo, data_ptr, &info) catch return Errno.EFAULT;
        },
        else => return Errno.EOPNOTSUPP,
    }
}
