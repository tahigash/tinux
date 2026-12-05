// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Unified physically contiguous DMA allocator, slot pools & ordering barriers.

const std = @import("std");
const hal = @import("../arch/hal.zig");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");

pub const DmaRegion = struct {
    phys: u64 = 0,
    virt: usize = 0,
    bytes: usize = 0,
    num_pages: usize = 0,

    pub fn isValid(self: DmaRegion) bool {
        return self.num_pages > 0 and self.virt != 0;
    }

    pub fn slice(self: DmaRegion) []u8 {
        return @as([*]u8, @ptrFromInt(self.virt))[0..self.bytes];
    }

    pub fn sliceConst(self: DmaRegion) []const u8 {
        return @as([*]const u8, @ptrFromInt(self.virt))[0..self.bytes];
    }

    pub fn ptr(self: DmaRegion, comptime T: type, offset: usize) *T {
        std.debug.assert(offset + @sizeOf(T) <= self.bytes);
        return @as(*T, @ptrFromInt(self.virt + offset));
    }

    pub fn physAt(self: DmaRegion, offset: usize) u64 {
        return self.phys + @as(u64, @intCast(offset));
    }
};

pub const DmaStats = struct {
    total_allocs: u64 = 0,
    total_frees: u64 = 0,
    active_regions: u64 = 0,
    active_pages: u64 = 0,
    peak_pages: u64 = 0,
};

var stat_total_allocs: u64 = 0;
var stat_total_frees: u64 = 0;
var stat_active_regions: u64 = 0;
var stat_active_pages: u64 = 0;
var stat_peak_pages: u64 = 0;

pub inline fn readBarrier() void {
    hal.barrier.read();
}

pub inline fn writeBarrier() void {
    hal.barrier.write();
}

pub inline fn fullBarrier() void {
    hal.barrier.full();
}

fn updatePeakPages(cur_active: u64) void {
    var observed = @atomicLoad(u64, &stat_peak_pages, .monotonic);
    while (cur_active > observed) {
        observed = @cmpxchgWeak(u64, &stat_peak_pages, observed, cur_active, .monotonic, .monotonic) orelse break;
    }
}

pub fn allocCoherent(bytes: usize) ?DmaRegion {
    const req_bytes = @max(bytes, 1);
    const span = std.mem.alignForward(usize, req_bytes, pmm.PAGE_SIZE);
    const num_pages = span / pmm.PAGE_SIZE;
    const phys = pmm.allocZeroedContiguousPages(num_pages) orelse return null;
    const virt = vmm.physToKernelVirt(phys);

    _ = @atomicRmw(u64, &stat_total_allocs, .Add, 1, .monotonic);
    _ = @atomicRmw(u64, &stat_active_regions, .Add, 1, .monotonic);
    const new_active = @atomicRmw(u64, &stat_active_pages, .Add, @as(u64, @intCast(num_pages)), .monotonic) + @as(u64, @intCast(num_pages));
    updatePeakPages(new_active);

    return .{
        .phys = @intCast(phys),
        .virt = virt,
        .bytes = req_bytes,
        .num_pages = num_pages,
    };
}

pub fn freeCoherent(region: DmaRegion) void {
    if (!region.isValid()) return;
    pmm.freeContiguousPages(@intCast(region.phys), region.num_pages);
    _ = @atomicRmw(u64, &stat_total_frees, .Add, 1, .monotonic);
    _ = @atomicRmw(u64, &stat_active_regions, .Sub, 1, .monotonic);
    _ = @atomicRmw(u64, &stat_active_pages, .Sub, @as(u64, @intCast(region.num_pages)), .monotonic);
}

pub fn getStats() DmaStats {
    return .{
        .total_allocs = @atomicLoad(u64, &stat_total_allocs, .monotonic),
        .total_frees = @atomicLoad(u64, &stat_total_frees, .monotonic),
        .active_regions = @atomicLoad(u64, &stat_active_regions, .monotonic),
        .active_pages = @atomicLoad(u64, &stat_active_pages, .monotonic),
        .peak_pages = @atomicLoad(u64, &stat_peak_pages, .monotonic),
    };
}

/// Pure host-testable fixed-slot pool for cache-line-aligned DMA headers/descriptors.
pub fn DmaSlotPool(comptime N: usize) type {
    if (N == 0 or N > 64) @compileError("DmaSlotPool supports 1..64 slots");
    return struct {
        const Self = @This();
        pub const SlotHandle = struct {
            idx: usize,
            phys: u64,
            virt: usize,
        };

        base_phys: u64 = 0,
        base_virt: usize = 0,
        stride: usize = 64,
        used_mask: u64 = 0,

        pub fn init(base_phys: u64, base_virt: usize, slot_stride: usize) Self {
            std.debug.assert(slot_stride >= 64);
            return .{
                .base_phys = base_phys,
                .base_virt = base_virt,
                .stride = slot_stride,
                .used_mask = 0,
            };
        }

        pub fn allocSlot(self: *Self) ?SlotHandle {
            var i: usize = 0;
            while (i < N) : (i += 1) {
                const bit = @as(u64, 1) << @intCast(i);
                if ((self.used_mask & bit) == 0) {
                    self.used_mask |= bit;
                    const off = i * self.stride;
                    return .{
                        .idx = i,
                        .phys = self.base_phys + @as(u64, @intCast(off)),
                        .virt = self.base_virt + off,
                    };
                }
            }
            return null;
        }

        pub fn freeSlot(self: *Self, idx: usize) bool {
            if (idx >= N) return false;
            const bit = @as(u64, 1) << @intCast(idx);
            if ((self.used_mask & bit) == 0) return false;
            self.used_mask &= ~bit;
            return true;
        }

        pub fn usedCount(self: *const Self) usize {
            return @popCount(self.used_mask);
        }
    };
}
