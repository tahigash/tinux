// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Flattened Device Tree (Devicetree v0.4) parser for /memory probing.

const std = @import("std");

pub const FDT_MAGIC: u32 = 0xD00D_FEED;
pub const FDT_BEGIN_NODE: u32 = 1;
pub const FDT_END_NODE: u32 = 2;
pub const FDT_PROP: u32 = 3;
pub const FDT_NOP: u32 = 4;
pub const FDT_END: u32 = 9;

pub const DEFAULT_RAM_BASE: u64 = 0x4000_0000;
pub const DEFAULT_RAM_SIZE: u64 = 256 * 1024 * 1024;

pub const MemoryRegion = struct {
    base: u64 = DEFAULT_RAM_BASE,
    size: u64 = DEFAULT_RAM_SIZE,
    valid: bool = false,
};

fn readBe32(bytes: []const u8, off: usize) ?u32 {
    if (off + 4 > bytes.len) return null;
    return std.mem.readInt(u32, bytes[off..][0..4], .big);
}

fn readBe64(bytes: []const u8, off: usize) ?u64 {
    if (off + 8 > bytes.len) return null;
    return std.mem.readInt(u64, bytes[off..][0..8], .big);
}

fn readCString(bytes: []const u8, off: usize) []const u8 {
    if (off >= bytes.len) return "";
    return std.mem.sliceTo(bytes[off..], 0);
}

pub fn parseMemoryFromSlice(blob: []const u8) MemoryRegion {
    if (blob.len < 40) return .{};
    const magic = readBe32(blob, 0) orelse return .{};
    if (magic != FDT_MAGIC) return .{};

    const totalsize = readBe32(blob, 4) orelse return .{};
    const off_dt_struct = readBe32(blob, 8) orelse return .{};
    const off_dt_strings = readBe32(blob, 12) orelse return .{};
    if (totalsize < 40 or totalsize > blob.len) return .{};
    if (off_dt_struct >= totalsize or off_dt_strings >= totalsize) return .{};

    const struct_end: usize = totalsize;
    var pos: usize = off_dt_struct;
    var depth: usize = 0;
    var addr_cells: u32 = 2;
    var size_cells: u32 = 2;
    var in_memory_node = false;
    var memory_depth: usize = 0;

    while (pos + 4 <= struct_end) {
        const token = readBe32(blob, pos) orelse break;
        pos += 4;

        switch (token) {
            FDT_BEGIN_NODE => {
                depth += 1;
                const name = readCString(blob, pos);
                pos = std.mem.alignForward(usize, pos + name.len + 1, 4);
                if (depth == 2 and (std.mem.eql(u8, name, "memory") or std.mem.startsWith(u8, name, "memory@"))) {
                    in_memory_node = true;
                    memory_depth = depth;
                }
            },
            FDT_END_NODE => {
                if (in_memory_node and depth == memory_depth) {
                    in_memory_node = false;
                }
                if (depth > 0) depth -= 1;
            },
            FDT_PROP => {
                const len = readBe32(blob, pos) orelse break;
                const nameoff = readBe32(blob, pos + 4) orelse break;
                pos += 8;
                if (pos + len > struct_end) break;
                const val = blob[pos .. pos + len];
                pos = std.mem.alignForward(usize, pos + len, 4);

                const prop_name = readCString(blob, @as(usize, off_dt_strings) + @as(usize, nameoff));
                if (depth == 1) {
                    if (std.mem.eql(u8, prop_name, "#address-cells") and val.len >= 4) {
                        addr_cells = readBe32(val, 0) orelse 2;
                    } else if (std.mem.eql(u8, prop_name, "#size-cells") and val.len >= 4) {
                        size_cells = readBe32(val, 0) orelse 2;
                    }
                } else if (in_memory_node and std.mem.eql(u8, prop_name, "reg")) {
                    const ac: usize = @intCast(@max(@min(addr_cells, 2), 1));
                    const sc: usize = @intCast(@max(@min(size_cells, 2), 1));
                    const need: usize = (ac + sc) * 4;
                    if (val.len >= need) {
                        const base: u64 = if (ac == 2) (readBe64(val, 0) orelse DEFAULT_RAM_BASE) else (readBe32(val, 0) orelse 0);
                        const sz_off: usize = ac * 4;
                        const size: u64 = if (sc == 2) (readBe64(val, sz_off) orelse DEFAULT_RAM_SIZE) else (readBe32(val, sz_off) orelse 0);
                        if (size >= 16 * 1024 * 1024) {
                            return .{
                                .base = base,
                                .size = size,
                                .valid = true,
                            };
                        }
                    }
                }
            },
            FDT_NOP => {},
            FDT_END => break,
            else => break,
        }
    }
    return .{};
}

pub fn parseMemoryPhys(dtb_phys: usize) MemoryRegion {
    const addr = if (dtb_phys == 0) @as(usize, @intCast(DEFAULT_RAM_BASE)) else dtb_phys;
    if (addr >= 0xFFFF_0000_0000_0000) return .{};
    const hdr = @as([*]const u8, @ptrFromInt(addr))[0..16];
    const magic = readBe32(hdr, 0) orelse return .{};
    if (magic != FDT_MAGIC) return .{};
    const totalsize = readBe32(hdr, 4) orelse return .{};
    if (totalsize < 40 or totalsize > 4 * 1024 * 1024) return .{};
    const full = @as([*]const u8, @ptrFromInt(addr))[0..totalsize];
    return parseMemoryFromSlice(full);
}
