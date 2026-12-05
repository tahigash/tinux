// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Layer 2 zero-copy refcounted packet buffer pool (64 x 2048B DMA/heap slab).

const std = @import("std");

pub const PKT_BUF_SIZE: usize = 2048;
pub const PKT_POOL_CAP: usize = 64;
pub const PKT_SLAB_BYTES: usize = PKT_POOL_CAP * PKT_BUF_SIZE;
pub const FREE_NONE: u16 = 0xFFFF;

pub const PktMeta = struct {
    in_use: bool = false,
    ref_count: u16 = 0,
    headroom: u16 = 0,
    data_len: u16 = 0,
    next_free: u16 = FREE_NONE,
};

pub const PktPoolStats = struct {
    capacity: u16 = PKT_POOL_CAP,
    alloc_count: u64 = 0,
    free_count: u64 = 0,
    in_use: u16 = 0,
    peak_in_use: u16 = 0,
    exhausted_drops: u64 = 0,
};

pub const PacketPool = struct {
    base_virt: usize = 0,
    base_phys: u64 = 0,
    initialized: bool = false,
    free_head: u16 = FREE_NONE,
    meta: [PKT_POOL_CAP]PktMeta = @splat(.{}),
    alloc_count: u64 = 0,
    free_count: u64 = 0,
    in_use: u16 = 0,
    peak_in_use: u16 = 0,
    exhausted_drops: u64 = 0,

    pub fn initFromSlab(self: *PacketPool, base_virt: usize, base_phys: u64) void {
        self.base_virt = base_virt;
        self.base_phys = base_phys;
        self.alloc_count = 0;
        self.free_count = 0;
        self.in_use = 0;
        self.peak_in_use = 0;
        self.exhausted_drops = 0;

        var i: usize = 0;
        while (i < PKT_POOL_CAP) : (i += 1) {
            self.meta[i] = .{
                .in_use = false,
                .ref_count = 0,
                .headroom = 0,
                .data_len = 0,
                .next_free = if (i + 1 < PKT_POOL_CAP) @intCast(i + 1) else FREE_NONE,
            };
        }
        self.free_head = 0;
        self.initialized = (base_virt != 0);
    }

    pub fn alloc(self: *PacketPool) ?u16 {
        if (!self.initialized or self.free_head >= PKT_POOL_CAP) {
            self.exhausted_drops += 1;
            return null;
        }
        const idx = self.free_head;
        self.free_head = self.meta[idx].next_free;
        self.meta[idx] = .{
            .in_use = true,
            .ref_count = 1,
            .headroom = 0,
            .data_len = 0,
            .next_free = FREE_NONE,
        };
        self.in_use += 1;
        if (self.in_use > self.peak_in_use) {
            self.peak_in_use = self.in_use;
        }
        self.alloc_count += 1;
        return idx;
    }

    pub fn retain(self: *PacketPool, idx: u16) bool {
        if (idx >= PKT_POOL_CAP or !self.meta[idx].in_use or self.meta[idx].ref_count == 0) {
            return false;
        }
        self.meta[idx].ref_count += 1;
        return true;
    }

    pub fn release(self: *PacketPool, idx: u16) bool {
        if (idx >= PKT_POOL_CAP or !self.meta[idx].in_use or self.meta[idx].ref_count == 0) {
            return false;
        }
        self.meta[idx].ref_count -= 1;
        if (self.meta[idx].ref_count == 0) {
            self.meta[idx] = .{
                .in_use = false,
                .ref_count = 0,
                .headroom = 0,
                .data_len = 0,
                .next_free = self.free_head,
            };
            self.free_head = idx;
            self.in_use -= 1;
            self.free_count += 1;
        }
        return true;
    }

    pub fn bufVirt(self: *const PacketPool, idx: u16) usize {
        std.debug.assert(idx < PKT_POOL_CAP and self.initialized);
        return self.base_virt + @as(usize, idx) * PKT_BUF_SIZE;
    }

    pub fn bufPhys(self: *const PacketPool, idx: u16) u64 {
        std.debug.assert(idx < PKT_POOL_CAP and self.initialized);
        return self.base_phys + @as(u64, idx) * PKT_BUF_SIZE;
    }

    pub fn rawSlice(self: *const PacketPool, idx: u16) []u8 {
        const v = self.bufVirt(idx);
        return @as([*]u8, @ptrFromInt(v))[0..PKT_BUF_SIZE];
    }

    pub fn setFrameBounds(self: *PacketPool, idx: u16, headroom: u16, data_len: u16) bool {
        if (idx >= PKT_POOL_CAP or !self.meta[idx].in_use) return false;
        const end = @as(usize, headroom) + @as(usize, data_len);
        if (end > PKT_BUF_SIZE) return false;
        self.meta[idx].headroom = headroom;
        self.meta[idx].data_len = data_len;
        return true;
    }

    pub fn frameSlice(self: *const PacketPool, idx: u16) []u8 {
        std.debug.assert(idx < PKT_POOL_CAP and self.meta[idx].in_use);
        const start = @as(usize, self.meta[idx].headroom);
        const len = @as(usize, self.meta[idx].data_len);
        std.debug.assert(start + len <= PKT_BUF_SIZE);
        return @as([*]u8, @ptrFromInt(self.bufVirt(idx) + start))[0..len];
    }

    pub fn getStats(self: *const PacketPool) PktPoolStats {
        return .{
            .capacity = PKT_POOL_CAP,
            .alloc_count = self.alloc_count,
            .free_count = self.free_count,
            .in_use = self.in_use,
            .peak_in_use = self.peak_in_use,
            .exhausted_drops = self.exhausted_drops,
        };
    }
};
