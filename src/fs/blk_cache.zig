// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Generic hardware-agnostic Block Buffer Cache with pin-safe LRU eviction & sorted writeback.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;

pub const MAX_CACHE_BLOCK_SIZE: usize = 4096;
pub const DEFAULT_CACHE_SLOTS: usize = 64;

pub const BlockDevice = struct {
    ctx: *anyopaque,
    readBlocks: *const fn (ctx: *anyopaque, sector_start: u64, dst: []u8) bool,
    writeBlocks: *const fn (ctx: *anyopaque, sector_start: u64, src: []const u8) bool,
    flush: *const fn (ctx: *anyopaque) bool,
    capacityBytes: *const fn (ctx: *anyopaque) u64,
};

pub const CacheEntry = struct {
    valid: bool = false,
    dirty: bool = false,
    pin_count: u32 = 0,
    block_num: u64 = 0,
    last_used_seq: u64 = 0,
    data: [MAX_CACHE_BLOCK_SIZE]u8 = @splat(0),

    pub fn slice(self: *CacheEntry, block_size: usize) []u8 {
        return self.data[0..block_size];
    }

    pub fn sliceConst(self: *const CacheEntry, block_size: usize) []const u8 {
        return self.data[0..block_size];
    }
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    writebacks: u64 = 0,
    dirty_count: usize = 0,
    capacity: usize = 0,
};

pub const BlockCache = struct {
    allocator: std.mem.Allocator,
    dev: BlockDevice,
    block_size: usize,
    sectors_per_block: u64,
    entries: []CacheEntry,
    seq_counter: u64 = 0,
    stats: CacheStats = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        dev: BlockDevice,
        block_size: usize,
        max_slots: usize,
    ) Errno!BlockCache {
        if ((block_size != 1024 and block_size != 2048 and block_size != 4096) or max_slots < 2) {
            return Errno.EINVAL;
        }
        const entries = allocator.alloc(CacheEntry, max_slots) catch return Errno.ENOMEM;
        for (entries) |*e| {
            e.* = .{};
        }
        return .{
            .allocator = allocator,
            .dev = dev,
            .block_size = block_size,
            .sectors_per_block = @intCast(block_size / 512),
            .entries = entries,
            .seq_counter = 0,
            .stats = .{ .capacity = max_slots },
        };
    }

    pub fn deinit(self: *BlockCache) void {
        if (self.entries.len > 0) {
            self.allocator.free(self.entries);
            self.entries = &[_]CacheEntry{};
        }
        self.stats.capacity = 0;
    }

    fn checkBlockInRange(self: *const BlockCache, block_num: u64) Errno!void {
        const cap = self.dev.capacityBytes(self.dev.ctx);
        const start_byte = std.math.mul(u64, block_num, @as(u64, self.block_size)) catch return Errno.EINVAL;
        const end_byte = std.math.add(u64, start_byte, @as(u64, self.block_size)) catch return Errno.EINVAL;
        if (end_byte > cap) return Errno.EIO;
    }

    fn findOrEvictSlot(self: *BlockCache, block_num: u64) Errno!struct { entry: *CacheEntry, hit: bool } {
        for (self.entries) |*e| {
            if (e.valid and e.block_num == block_num) {
                e.pin_count += 1;
                self.seq_counter += 1;
                e.last_used_seq = self.seq_counter;
                self.stats.hits += 1;
                return .{ .entry = e, .hit = true };
            }
        }

        var victim_opt: ?*CacheEntry = null;
        for (self.entries) |*e| {
            if (!e.valid) {
                victim_opt = e;
                break;
            }
        }
        if (victim_opt == null) {
            for (self.entries) |*e| {
                if (e.pin_count == 0) {
                    if (victim_opt == null or e.last_used_seq < victim_opt.?.last_used_seq) {
                        victim_opt = e;
                    }
                }
            }
        }

        const victim = victim_opt orelse return Errno.EBUSY;
        if (victim.valid) {
            if (victim.dirty) {
                const sector = victim.block_num * self.sectors_per_block;
                if (!self.dev.writeBlocks(self.dev.ctx, sector, victim.data[0..self.block_size])) {
                    return Errno.EIO;
                }
                victim.dirty = false;
                self.stats.writebacks += 1;
            }
            victim.valid = false;
            self.stats.evictions += 1;
        }
        return .{ .entry = victim, .hit = false };
    }

    pub fn acquire(self: *BlockCache, block_num: u64) Errno!*CacheEntry {
        const res = try self.findOrEvictSlot(block_num);
        if (res.hit) return res.entry;

        try self.checkBlockInRange(block_num);
        const slot = res.entry;
        const sector = block_num * self.sectors_per_block;
        if (!self.dev.readBlocks(self.dev.ctx, sector, slot.data[0..self.block_size])) {
            slot.valid = false;
            return Errno.EIO;
        }

        slot.valid = true;
        slot.dirty = false;
        slot.pin_count = 1;
        slot.block_num = block_num;
        self.seq_counter += 1;
        slot.last_used_seq = self.seq_counter;
        self.stats.misses += 1;
        return slot;
    }

    pub fn acquireZeroed(self: *BlockCache, block_num: u64) Errno!*CacheEntry {
        const res = try self.findOrEvictSlot(block_num);
        const slot = res.entry;
        try self.checkBlockInRange(block_num);
        @memset(slot.data[0..self.block_size], 0);
        slot.valid = true;
        slot.dirty = true;
        if (!res.hit) {
            slot.pin_count = 1;
            slot.block_num = block_num;
            self.seq_counter += 1;
            slot.last_used_seq = self.seq_counter;
            self.stats.misses += 1;
        }
        return slot;
    }

    pub fn markDirty(_: *BlockCache, entry: *CacheEntry) void {
        entry.dirty = true;
    }

    pub fn release(_: *BlockCache, entry: *CacheEntry) void {
        std.debug.assert(entry.pin_count > 0);
        entry.pin_count -= 1;
    }

    pub fn flushAll(self: *BlockCache) Errno!void {
        while (true) {
            var min_slot: ?*CacheEntry = null;
            for (self.entries) |*e| {
                if (!e.valid or !e.dirty) continue;
                if (min_slot == null or e.block_num < min_slot.?.block_num) {
                    min_slot = e;
                }
            }
            const target = min_slot orelse break;
            const sector = target.block_num * self.sectors_per_block;
            if (!self.dev.writeBlocks(self.dev.ctx, sector, target.data[0..self.block_size])) {
                return Errno.EIO;
            }
            target.dirty = false;
            self.stats.writebacks += 1;
        }

        if (!self.dev.flush(self.dev.ctx)) {
            return Errno.EIO;
        }
    }

    pub fn invalidateAll(self: *BlockCache) void {
        for (self.entries) |*e| {
            std.debug.assert(e.pin_count == 0);
            e.* = .{};
        }
    }

    pub fn getStats(self: *const BlockCache) CacheStats {
        var st = self.stats;
        var dirty_cnt: usize = 0;
        for (self.entries) |e| {
            if (e.valid and e.dirty) dirty_cnt += 1;
        }
        st.dirty_count = dirty_cnt;
        return st;
    }
};
