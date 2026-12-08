// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// IEEE 802.3 Ethernet FCS / CRC-32 (reflected polynomial 0xEDB88320).

const std = @import("std");

/// IEEE 802.3 reflected CRC-32 polynomial (bit-reversed 0x04C11DB7).
pub const IEEE8023_POLY_REFLECTED: u32 = 0xEDB8_8320;

/// Magic residue (before final inversion) when CRC-32 is run over frame || LE_FCS.
pub const IEEE8023_CRC32_RESIDUE: u32 = 0xDEBB_20E3;

const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(4096);
    var table: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            if ((c & 1) != 0) {
                c = IEEE8023_POLY_REFLECTED ^ (c >> 1);
            } else {
                c = c >> 1;
            }
        }
        table[i] = c;
    }
    break :blk table;
};

/// Compute raw un-inverted running CRC-32 state starting from `init_crc`.
pub fn updateRaw(init_crc: u32, data: []const u8) u32 {
    var crc = init_crc;
    for (data) |b| {
        const idx: usize = @intCast((crc ^ b) & 0xFF);
        crc = crc_table[idx] ^ (crc >> 8);
    }
    return crc;
}

/// Compute the IEEE 802.3 32-bit Frame Check Sequence (FCS) over `data`.
/// On the wire, the 4-byte FCS is transmitted in little-endian byte order.
pub fn computeFcs(data: []const u8) u32 {
    return ~updateRaw(0xFFFF_FFFF, data);
}

/// Read the trailing 4-byte little-endian FCS from a wire frame, or null if < 4 bytes.
pub fn readWireFcs(frame_with_fcs: []const u8) ?u32 {
    if (frame_with_fcs.len < 4) return null;
    const fcs_slice = frame_with_fcs[frame_with_fcs.len - 4 ..][0..4];
    return std.mem.readInt(u32, fcs_slice, .little);
}

/// Write the 4-byte little-endian FCS of `data` into `dst` (must be >= data.len + 4).
pub fn appendFcs(dst: []u8, data: []const u8) ?usize {
    if (dst.len < data.len + 4) return null;
    if (dst.ptr != data.ptr) {
        @memcpy(dst[0..data.len], data);
    }
    const fcs = computeFcs(data);
    std.mem.writeInt(u32, dst[data.len .. data.len + 4][0..4], fcs, .little);
    return data.len + 4;
}

/// Verify an IEEE 802.3 frame that includes its trailing 4-byte little-endian FCS.
pub fn verifyFcs(frame_with_fcs: []const u8) bool {
    if (frame_with_fcs.len < 4) return false;
    const payload = frame_with_fcs[0 .. frame_with_fcs.len - 4];
    const wire_fcs = readWireFcs(frame_with_fcs) orelse return false;
    return computeFcs(payload) == wire_fcs;
}

test "IEEE 802.3 CRC-32 standard test vector and FCS verification" {
    // Standard IEEE 802.3 / PKZIP CRC-32 check value for "123456789"
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), computeFcs("123456789"));

    var frame: [64]u8 = @splat(0xAA);
    frame[0] = 0xFF;
    frame[1] = 0xFF;
    frame[12] = 0x08;
    frame[13] = 0x00;

    const total = appendFcs(&frame, frame[0..60]).?;
    try std.testing.expectEqual(@as(usize, 64), total);
    try std.testing.expect(verifyFcs(&frame));

    // Flip 1 bit in payload -> verifyFcs must reject
    frame[20] ^= 0x01;
    try std.testing.expect(!verifyFcs(&frame));

    // Restore payload, flip 1 bit in FCS -> verifyFcs must reject
    frame[20] ^= 0x01;
    frame[63] ^= 0x80;
    try std.testing.expect(!verifyFcs(&frame));

    // Short slice < 4 bytes -> verifyFcs returns false
    try std.testing.expect(!verifyFcs(frame[0..3]));
}
