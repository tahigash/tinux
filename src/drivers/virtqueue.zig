// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Split Virtqueue descriptor ring allocator, scatter-gather submission & used-ring reclaim (VirtIO 1.2 Sec 2.7).

const std = @import("std");
const dma = @import("../mm/dma.zig");

pub const MAX_QUEUE_SIZE: usize = 256;

pub const VRING_DESC_F_NEXT: u16 = 1;
pub const VRING_DESC_F_WRITE: u16 = 2;
pub const VRING_DESC_F_INDIRECT: u16 = 4;

pub const VirtqDesc = extern struct {
    addr: u64 = 0,
    len: u32 = 0,
    flags: u16 = 0,
    next: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtqDesc) == 16);
        std.debug.assert(@offsetOf(VirtqDesc, "len") == 8);
        std.debug.assert(@offsetOf(VirtqDesc, "flags") == 12);
        std.debug.assert(@offsetOf(VirtqDesc, "next") == 14);
    }
};

pub const VirtqUsedElem = extern struct {
    id: u32 = 0,
    len: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtqUsedElem) == 8);
        std.debug.assert(@offsetOf(VirtqUsedElem, "len") == 4);
    }
};

pub const DescSegment = struct {
    phys: u64,
    len: u32,
    device_writable: bool,
};

pub const SplitRingLayout = struct {
    queue_size: u16,
    used_align: usize,
    desc_offset: usize,
    avail_offset: usize,
    used_offset: usize,
    total_bytes: usize,
};

/// Pure host-testable Split Virtqueue ring byte layout calculator.
pub fn computeSplitRingLayout(queue_size: u16, used_align: usize) SplitRingLayout {
    const q: usize = @intCast(queue_size);
    const desc_bytes = @sizeOf(VirtqDesc) * q;
    const avail_offset = desc_bytes;
    const avail_bytes = 6 + 2 * q;
    const align_used = @max(used_align, 4);
    const used_offset = std.mem.alignForward(usize, avail_offset + avail_bytes, align_used);
    const used_bytes = 6 + @sizeOf(VirtqUsedElem) * q;
    return .{
        .queue_size = queue_size,
        .used_align = align_used,
        .desc_offset = 0,
        .avail_offset = avail_offset,
        .used_offset = used_offset,
        .total_bytes = used_offset + used_bytes,
    };
}

pub const VirtqueueState = struct {
    queue_size: u16 = 0,
    free_head: u16 = 0,
    num_free: u16 = 0,
    last_used_idx: u16 = 0,
    free_next: [MAX_QUEUE_SIZE]u16 = @splat(0xFFFF),

    desc_phys: u64 = 0,
    avail_phys: u64 = 0,
    used_phys: u64 = 0,

    desc_table: [*]volatile VirtqDesc = undefined,
    avail_flags: *volatile u16 = undefined,
    avail_idx: *volatile u16 = undefined,
    avail_ring: [*]volatile u16 = undefined,
    used_flags: *volatile u16 = undefined,
    used_idx: *volatile u16 = undefined,
    used_ring: [*]volatile VirtqUsedElem = undefined,

    pub fn initFromMemory(
        queue_size: u16,
        mem_virt: usize,
        mem_phys: u64,
        layout: SplitRingLayout,
    ) VirtqueueState {
        std.debug.assert(queue_size > 0 and queue_size <= MAX_QUEUE_SIZE);
        const mem_slice = @as([*]u8, @ptrFromInt(mem_virt))[0..layout.total_bytes];
        @memset(mem_slice, 0);

        var st = VirtqueueState{
            .queue_size = queue_size,
            .free_head = 0,
            .num_free = queue_size,
            .last_used_idx = 0,
            .desc_phys = mem_phys + @as(u64, @intCast(layout.desc_offset)),
            .avail_phys = mem_phys + @as(u64, @intCast(layout.avail_offset)),
            .used_phys = mem_phys + @as(u64, @intCast(layout.used_offset)),
            .desc_table = @as([*]volatile VirtqDesc, @ptrFromInt(mem_virt + layout.desc_offset)),
            .avail_flags = @as(*volatile u16, @ptrFromInt(mem_virt + layout.avail_offset + 0)),
            .avail_idx = @as(*volatile u16, @ptrFromInt(mem_virt + layout.avail_offset + 2)),
            .avail_ring = @as([*]volatile u16, @ptrFromInt(mem_virt + layout.avail_offset + 4)),
            .used_flags = @as(*volatile u16, @ptrFromInt(mem_virt + layout.used_offset + 0)),
            .used_idx = @as(*volatile u16, @ptrFromInt(mem_virt + layout.used_offset + 2)),
            .used_ring = @as([*]volatile VirtqUsedElem, @ptrFromInt(mem_virt + layout.used_offset + 4)),
        };

        var i: usize = 0;
        while (i < queue_size) : (i += 1) {
            st.free_next[i] = if (i + 1 < queue_size) @intCast(i + 1) else 0xFFFF;
        }
        return st;
    }

    pub fn submitChain(self: *VirtqueueState, segments: []const DescSegment) ?u16 {
        if (segments.len == 0 or segments.len > self.num_free) return null;

        var head_id: u16 = 0xFFFF;
        var prev_id: u16 = 0xFFFF;

        for (segments, 0..) |seg, i| {
            const idx = self.free_head;
            if (idx >= self.queue_size) return null;
            self.free_head = self.free_next[idx];
            self.free_next[idx] = 0xFFFF;
            self.num_free -= 1;

            if (i == 0) {
                head_id = idx;
            } else {
                self.desc_table[prev_id].flags |= VRING_DESC_F_NEXT;
                self.desc_table[prev_id].next = idx;
            }

            self.desc_table[idx].addr = seg.phys;
            self.desc_table[idx].len = seg.len;
            self.desc_table[idx].flags = if (seg.device_writable) VRING_DESC_F_WRITE else 0;
            self.desc_table[idx].next = 0;
            prev_id = idx;
        }

        const a_idx = self.avail_idx.*;
        self.avail_ring[a_idx % self.queue_size] = head_id;
        dma.writeBarrier();
        self.avail_idx.* = a_idx +% 1;
        dma.fullBarrier();
        return head_id;
    }

    pub fn hasUsed(self: *const VirtqueueState) bool {
        dma.readBarrier();
        return self.used_idx.* != self.last_used_idx;
    }

    pub fn popUsed(self: *VirtqueueState) ?VirtqUsedElem {
        dma.readBarrier();
        const cur_used = self.used_idx.*;
        if (cur_used == self.last_used_idx) return null;

        const slot = self.last_used_idx % self.queue_size;
        const elem = VirtqUsedElem{
            .id = self.used_ring[slot].id,
            .len = self.used_ring[slot].len,
        };
        self.last_used_idx +%= 1;
        return elem;
    }

    pub fn freeChain(self: *VirtqueueState, head_id: u16) void {
        var cur = head_id;
        var steps: usize = 0;
        while (cur < self.queue_size and steps < self.queue_size) : (steps += 1) {
            const has_next = (self.desc_table[cur].flags & VRING_DESC_F_NEXT) != 0;
            const next_id = self.desc_table[cur].next;
            self.desc_table[cur].addr = 0;
            self.desc_table[cur].len = 0;
            self.desc_table[cur].flags = 0;
            self.desc_table[cur].next = 0;

            self.free_next[cur] = self.free_head;
            self.free_head = cur;
            self.num_free += 1;

            if (!has_next) break;
            cur = next_id;
        }
    }
};
