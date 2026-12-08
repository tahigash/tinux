// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// TPACKET_V3 RX block ring and TPACKET_V2 TX frame ring with PMM page-backed mmap sharing.

const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const pmm = @import("../mm/pmm.zig");
const vmm = @import("../mm/vmm.zig");
const heap = @import("../mm/heap.zig");
const clock = @import("../drivers/clock.zig");
const phy = @import("phy.zig");
const netdev = @import("netdev.zig");

pub const MAX_RING_PAGES: usize = 4096; // up to 16 MiB per ring

fn allocSlice(comptime T: type, n: usize) ?[]T {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(T, n) catch null;
    } else {
        return std.heap.page_allocator.alloc(T, n) catch null;
    }
}

fn freeSlice(comptime T: type, s: []T) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(s);
    } else {
        std.heap.page_allocator.free(s);
    }
}

pub const RingMemory = struct {
    total_bytes: usize = 0,
    num_pages: usize = 0,
    phys_pages: ?[]usize = null,
    host_buf: ?[]u8 = null,

    pub fn init(total_bytes: usize) Errno!RingMemory {
        if (total_bytes == 0 or (total_bytes & (vmm.PAGE_SIZE - 1)) != 0) {
            return Errno.EINVAL;
        }
        const num_pages = total_bytes / vmm.PAGE_SIZE;
        if (num_pages == 0 or num_pages > MAX_RING_PAGES) {
            return Errno.ENOMEM;
        }

        if (comptime builtin.os.tag == .freestanding) {
            const pages = allocSlice(usize, num_pages) orelse return Errno.ENOMEM;
            var allocated: usize = 0;
            errdefer {
                for (pages[0..allocated]) |p| pmm.decRef(p);
                freeSlice(usize, pages);
            }
            while (allocated < num_pages) : (allocated += 1) {
                pages[allocated] = pmm.allocZeroedPage() orelse return Errno.ENOMEM;
            }
            return .{
                .total_bytes = total_bytes,
                .num_pages = num_pages,
                .phys_pages = pages,
            };
        } else {
            const buf = allocSlice(u8, total_bytes) orelse return Errno.ENOMEM;
            @memset(buf, 0);
            return .{
                .total_bytes = total_bytes,
                .num_pages = num_pages,
                .host_buf = buf,
            };
        }
    }

    pub fn deinit(self: *RingMemory) void {
        if (comptime builtin.os.tag == .freestanding) {
            if (self.phys_pages) |pages| {
                for (pages) |p| {
                    if (p != 0) pmm.decRef(p);
                }
                freeSlice(usize, pages);
                self.phys_pages = null;
            }
        } else {
            if (self.host_buf) |buf| {
                freeSlice(u8, buf);
                self.host_buf = null;
            }
        }
        self.total_bytes = 0;
        self.num_pages = 0;
    }

    pub fn pagePhys(self: *const RingMemory, page_idx: usize) ?usize {
        if (page_idx >= self.num_pages) return null;
        if (comptime builtin.os.tag == .freestanding) {
            const pages = self.phys_pages orelse return null;
            return pages[page_idx];
        } else {
            return null;
        }
    }

    pub fn readBytes(self: *const RingMemory, offset: usize, dst: []u8) bool {
        if (offset + dst.len > self.total_bytes) return false;
        if (comptime builtin.os.tag != .freestanding) {
            const buf = self.host_buf orelse return false;
            @memcpy(dst, buf[offset .. offset + dst.len]);
            return true;
        }
        const pages = self.phys_pages orelse return false;
        var done: usize = 0;
        while (done < dst.len) {
            const cur = offset + done;
            const pg = cur / vmm.PAGE_SIZE;
            const pg_off = cur % vmm.PAGE_SIZE;
            const chunk = @min(dst.len - done, vmm.PAGE_SIZE - pg_off);
            const kv = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(pages[pg])));
            @memcpy(dst[done .. done + chunk], kv[pg_off .. pg_off + chunk]);
            done += chunk;
        }
        return true;
    }

    pub fn writeBytes(self: *RingMemory, offset: usize, src: []const u8) bool {
        if (offset + src.len > self.total_bytes) return false;
        if (comptime builtin.os.tag != .freestanding) {
            const buf = self.host_buf orelse return false;
            @memcpy(buf[offset .. offset + src.len], src);
            return true;
        }
        const pages = self.phys_pages orelse return false;
        var done: usize = 0;
        while (done < src.len) {
            const cur = offset + done;
            const pg = cur / vmm.PAGE_SIZE;
            const pg_off = cur % vmm.PAGE_SIZE;
            const chunk = @min(src.len - done, vmm.PAGE_SIZE - pg_off);
            const kv = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(pages[pg])));
            @memcpy(kv[pg_off .. pg_off + chunk], src[done .. done + chunk]);
            done += chunk;
        }
        return true;
    }

    pub fn readU32Acquire(self: *const RingMemory, offset: usize) ?u32 {
        if (offset + 4 > self.total_bytes or (offset & 3) != 0) return null;
        if (comptime builtin.os.tag != .freestanding) {
            const buf = self.host_buf orelse return null;
            const ptr = @as(*const u32, @ptrCast(@alignCast(&buf[offset])));
            return @atomicLoad(u32, ptr, .acquire);
        }
        const pages = self.phys_pages orelse return null;
        const pg = offset / vmm.PAGE_SIZE;
        const pg_off = offset % vmm.PAGE_SIZE;
        const ptr = @as(*const u32, @ptrFromInt(vmm.physToKernelVirt(pages[pg]) + pg_off));
        return @atomicLoad(u32, ptr, .acquire);
    }

    pub fn writeU32Release(self: *RingMemory, offset: usize, val: u32) bool {
        if (offset + 4 > self.total_bytes or (offset & 3) != 0) return false;
        if (comptime builtin.os.tag != .freestanding) {
            const buf = self.host_buf orelse return false;
            const ptr = @as(*u32, @ptrCast(@alignCast(&buf[offset])));
            @atomicStore(u32, ptr, val, .release);
            return true;
        }
        const pages = self.phys_pages orelse return false;
        const pg = offset / vmm.PAGE_SIZE;
        const pg_off = offset % vmm.PAGE_SIZE;
        const ptr = @as(*u32, @ptrFromInt(vmm.physToKernelVirt(pages[pg]) + pg_off));
        @atomicStore(u32, ptr, val, .release);
        return true;
    }
};

fn align16(v: usize) usize {
    return (v + 15) & ~@as(usize, 15);
}

fn align8(v: usize) usize {
    return (v + 7) & ~@as(usize, 7);
}

pub const TpacketRxRing = struct {
    configured: bool = false,
    mem: RingMemory = .{},
    block_size: usize = 0,
    block_nr: usize = 0,
    frame_size: usize = 0,
    frame_nr: usize = 0,
    sizeof_priv: usize = 0,
    retire_tov_ns: u64 = 10_000_000,

    curr_blk: usize = 0,
    curr_blk_open: bool = false,
    curr_blk_off: usize = 0,
    curr_blk_pkts: u32 = 0,
    prev_pkt_off: usize = 0,
    seq_num: u64 = 1,
    ts_first_sec: u32 = 0,
    ts_first_nsec: u32 = 0,
    ts_last_sec: u32 = 0,
    ts_last_nsec: u32 = 0,
    open_mono_ns: u64 = 0,

    pub fn setup(self: *TpacketRxRing, req: linux.TpacketReq3) Errno!void {
        if (self.configured) return Errno.EBUSY;
        if (req.tp_block_size < vmm.PAGE_SIZE or (req.tp_block_size & (vmm.PAGE_SIZE - 1)) != 0) {
            return Errno.EINVAL;
        }
        if (req.tp_block_nr == 0 or req.tp_frame_size < linux.TPACKET3_HDRLEN_ALIGNED or req.tp_frame_nr == 0) {
            return Errno.EINVAL;
        }
        const total = std.math.mul(usize, req.tp_block_size, req.tp_block_nr) catch return Errno.ENOMEM;
        const priv_aligned = align8(req.tp_sizeof_priv);
        if (@sizeOf(linux.TpacketBlockDesc) + priv_aligned + linux.TPACKET3_HDRLEN_ALIGNED + 64 > req.tp_block_size) {
            return Errno.EINVAL;
        }

        const mem = try RingMemory.init(total);
        self.* = .{
            .configured = true,
            .mem = mem,
            .block_size = req.tp_block_size,
            .block_nr = req.tp_block_nr,
            .frame_size = req.tp_frame_size,
            .frame_nr = req.tp_frame_nr,
            .sizeof_priv = priv_aligned,
            .retire_tov_ns = @as(u64, req.tp_retire_blk_tov) * 1_000_000,
        };
    }

    pub fn deinit(self: *TpacketRxRing) void {
        self.mem.deinit();
        self.* = .{};
    }

    fn blkStatusOffset(self: *const TpacketRxRing, blk_idx: usize) usize {
        return blk_idx * self.block_size + @offsetOf(linux.TpacketBlockDesc, "hdr") + @offsetOf(linux.TpacketHdrV1, "block_status");
    }

    fn countKernelFreeBlocks(self: *const TpacketRxRing) usize {
        var free: usize = 0;
        for (0..self.block_nr) |b| {
            const st = self.mem.readU32Acquire(self.blkStatusOffset(b)) orelse continue;
            if (st == linux.TP_STATUS_KERNEL) free += 1;
        }
        return free;
    }

    pub fn retireCurrentBlock(self: *TpacketRxRing) void {
        if (!self.configured or !self.curr_blk_open or self.curr_blk_pkts == 0) return;

        const blk_base = self.curr_blk * self.block_size;
        const first_off: u32 = @intCast(@sizeOf(linux.TpacketBlockDesc) + self.sizeof_priv);
        var desc = linux.TpacketBlockDesc{
            .version = linux.TPACKET_V3,
            .offset_to_priv = @sizeOf(linux.TpacketBlockDesc),
            .hdr = .{
                .block_status = linux.TP_STATUS_KERNEL,
                .num_pkts = self.curr_blk_pkts,
                .offset_to_first_pkt = first_off,
                .blk_len = @intCast(self.curr_blk_off),
                .seq_num = self.seq_num,
                .ts_first_pkt_sec = self.ts_first_sec,
                .ts_first_pkt_nsec = self.ts_first_nsec,
                .ts_last_pkt_sec = self.ts_last_sec,
                .ts_last_pkt_nsec = self.ts_last_nsec,
            },
        };
        _ = self.mem.writeBytes(blk_base, std.mem.asBytes(&desc));
        _ = self.mem.writeU32Release(self.blkStatusOffset(self.curr_blk), linux.TP_STATUS_USER);

        self.seq_num +%= 1;
        self.curr_blk = (self.curr_blk + 1) % self.block_nr;
        self.curr_blk_open = false;
        self.curr_blk_off = 0;
        self.curr_blk_pkts = 0;
        self.prev_pkt_off = 0;
    }

    pub fn hasReadableBlocks(self: *TpacketRxRing) bool {
        if (!self.configured) return false;
        if (self.curr_blk_open and self.curr_blk_pkts > 0) {
            self.retireCurrentBlock();
        }
        for (0..self.block_nr) |b| {
            const st = self.mem.readU32Acquire(self.blkStatusOffset(b)) orelse continue;
            if ((st & linux.TP_STATUS_USER) != 0) return true;
        }
        return false;
    }

    pub fn pushFrame(self: *TpacketRxRing, frame: []const u8, meta: *const phy.PhyFrameMeta, fcs_append: ?u32) bool {
        if (!self.configured) return false;

        const wire_len = frame.len + (if (fcs_append != null) @as(usize, 4) else 0);
        const hdr_size = linux.TPACKET3_HDRLEN_ALIGNED;
        const max_payload = self.block_size - (@sizeOf(linux.TpacketBlockDesc) + self.sizeof_priv + hdr_size);
        const snap_len = @min(wire_len, max_payload);
        const pkt_total = align16(hdr_size + snap_len);

        if (self.curr_blk_open and self.curr_blk_off + pkt_total > self.block_size) {
            self.retireCurrentBlock();
        }

        if (!self.curr_blk_open) {
            const st = self.mem.readU32Acquire(self.blkStatusOffset(self.curr_blk)) orelse return false;
            if (st != linux.TP_STATUS_KERNEL) {
                return false;
            }
            self.curr_blk_open = true;
            self.curr_blk_off = @sizeOf(linux.TpacketBlockDesc) + self.sizeof_priv;
            self.curr_blk_pkts = 0;
            self.prev_pkt_off = 0;
            self.open_mono_ns = clock.nowMonotonicNs();
        }

        const blk_base = self.curr_blk * self.block_size;
        const pkt_off = blk_base + self.curr_blk_off;
        const ts_ns = if (meta.hw_ts_ns != 0) meta.hw_ts_ns else clock.nowPhcNs();
        const sec: u32 = @truncate(ts_ns / clock.NS_PER_SEC);
        const nsec: u32 = @truncate(ts_ns % clock.NS_PER_SEC);

        if (self.curr_blk_pkts == 0) {
            self.ts_first_sec = sec;
            self.ts_first_nsec = nsec;
        } else {
            // Link previous packet's tp_next_offset to this packet
            const delta: u32 = @intCast(pkt_off - self.prev_pkt_off);
            var delta_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &delta_bytes, delta, .little);
            _ = self.mem.writeBytes(self.prev_pkt_off, &delta_bytes);
        }
        self.ts_last_sec = sec;
        self.ts_last_nsec = nsec;

        var status: u32 = linux.TP_STATUS_USER;
        if ((meta.flags & phy.PHY_FLAG_HW_TIMESTAMP) != 0 or meta.hw_ts_ns != 0) {
            status |= linux.TP_STATUS_TS_RAW_HARDWARE;
        } else {
            status |= linux.TP_STATUS_TS_SOFTWARE;
        }

        const tp3 = linux.Tpacket3Hdr{
            .tp_next_offset = 0,
            .tp_sec = sec,
            .tp_nsec = nsec,
            .tp_snaplen = @intCast(snap_len),
            .tp_len = @intCast(wire_len),
            .tp_status = status,
            .tp_mac = @intCast(hdr_size),
            .tp_net = @intCast(if (snap_len >= 14) hdr_size + 14 else hdr_size),
            .hv1 = .{
                .tp_rxhash = meta.flags,
                .tp_vlan_tci = 0,
                .tp_vlan_tpid = 0,
                .tp_padding = 0,
            },
        };
        _ = self.mem.writeBytes(pkt_off, std.mem.asBytes(&tp3));

        const copy_frame = @min(frame.len, snap_len);
        _ = self.mem.writeBytes(pkt_off + hdr_size, frame[0..copy_frame]);
        if (fcs_append) |fcs_val| {
            if (copy_frame + 4 <= snap_len) {
                var fcs_bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &fcs_bytes, fcs_val, .little);
                _ = self.mem.writeBytes(pkt_off + hdr_size + copy_frame, &fcs_bytes);
            }
        }

        self.prev_pkt_off = pkt_off;
        self.curr_blk_off += pkt_total;
        self.curr_blk_pkts += 1;

        // Retire immediately when plenty of free blocks remain (zero-latency busy-poll & poll())
        // or when retire timeout elapsed, while still packing bursts when ring is half-full.
        const free_blks = self.countKernelFreeBlocks();
        const now_mono = clock.nowMonotonicNs();
        if (self.retire_tov_ns == 0 or
            free_blks > (self.block_nr / 2) or
            (now_mono -% self.open_mono_ns) >= self.retire_tov_ns)
        {
            self.retireCurrentBlock();
        }
        return true;
    }
};

pub const TpacketTxRing = struct {
    configured: bool = false,
    mem: RingMemory = .{},
    block_size: usize = 0,
    block_nr: usize = 0,
    frame_size: usize = 0,
    frame_nr: usize = 0,
    frames_per_block: usize = 0,
    cursor: usize = 0,

    pub fn setup(self: *TpacketTxRing, req: linux.TpacketReq) Errno!void {
        if (self.configured) return Errno.EBUSY;
        if (req.tp_block_size < vmm.PAGE_SIZE or (req.tp_block_size & (vmm.PAGE_SIZE - 1)) != 0) {
            return Errno.EINVAL;
        }
        if (req.tp_block_nr == 0 or req.tp_frame_size < linux.TPACKET2_HDRLEN_ALIGNED or req.tp_frame_nr == 0) {
            return Errno.EINVAL;
        }
        const fpb = req.tp_block_size / req.tp_frame_size;
        if (fpb == 0 or fpb * req.tp_block_nr < req.tp_frame_nr) {
            return Errno.EINVAL;
        }
        const total = std.math.mul(usize, req.tp_block_size, req.tp_block_nr) catch return Errno.ENOMEM;
        const mem = try RingMemory.init(total);
        self.* = .{
            .configured = true,
            .mem = mem,
            .block_size = req.tp_block_size,
            .block_nr = req.tp_block_nr,
            .frame_size = req.tp_frame_size,
            .frame_nr = req.tp_frame_nr,
            .frames_per_block = fpb,
            .cursor = 0,
        };
    }

    pub fn deinit(self: *TpacketTxRing) void {
        self.mem.deinit();
        self.* = .{};
    }

    fn slotOffset(self: *const TpacketTxRing, idx: usize) usize {
        const blk = idx / self.frames_per_block;
        const rem = idx % self.frames_per_block;
        return blk * self.block_size + rem * self.frame_size;
    }

    pub fn hasTxSpace(self: *const TpacketTxRing) bool {
        if (!self.configured) return false;
        const off = self.slotOffset(self.cursor);
        const st = self.mem.readU32Acquire(off) orelse return false;
        return st == linux.TP_STATUS_AVAILABLE;
    }

    pub const PoppedTx = struct {
        len: usize,
        meta: phy.PhyFrameMeta,
    };

    pub fn popNextTx(self: *TpacketTxRing, out_buf: []u8, phy_mode: u32, so_nofcs: bool) ?PoppedTx {
        if (!self.configured) return null;
        var checked: usize = 0;
        while (checked < self.frame_nr) : (checked += 1) {
            const off = self.slotOffset(self.cursor);
            const st = self.mem.readU32Acquire(off) orelse return null;
            if ((st & linux.TP_STATUS_SEND_REQUEST) == 0) return null;

            var hdr: linux.Tpacket2Hdr = undefined;
            if (!self.mem.readBytes(off, std.mem.asBytes(&hdr))) return null;

            const data_off: usize = if (hdr.tp_mac >= linux.TPACKET2_HDRLEN_ALIGNED and hdr.tp_mac < self.frame_size)
                hdr.tp_mac
            else
                linux.TPACKET2_HDRLEN_ALIGNED;
            const max_len = self.frame_size - data_off;
            if (hdr.tp_len == 0 or hdr.tp_len > max_len or hdr.tp_len > out_buf.len) {
                _ = self.mem.writeU32Release(off, linux.TP_STATUS_WRONG_FORMAT);
                self.cursor = (self.cursor + 1) % self.frame_nr;
                continue;
            }

            if (!self.mem.readBytes(off + data_off, out_buf[0..hdr.tp_len])) return null;

            var meta = phy.PhyFrameMeta{};
            if ((phy_mode & phy.PHY_MODE_TX_RAW_FCS) != 0 or so_nofcs) {
                meta.flags |= phy.PHY_FLAG_TX_RAW_FCS | phy.PHY_FLAG_HAS_FCS;
            }
            if ((phy_mode & phy.PHY_MODE_TX_ALLOW_UNDERSIZE) != 0 and hdr.tp_len < 60) {
                meta.flags |= phy.PHY_FLAG_UNDERSIZE;
            }
            if (hdr.tp_sec != 0 or hdr.tp_nsec != 0) {
                meta.hw_ts_ns = @as(u64, hdr.tp_sec) * clock.NS_PER_SEC + hdr.tp_nsec;
            }

            _ = self.mem.writeU32Release(off, linux.TP_STATUS_AVAILABLE);
            self.cursor = (self.cursor + 1) % self.frame_nr;
            return .{ .len = hdr.tp_len, .meta = meta };
        }
        return null;
    }

    pub fn flush(self: *TpacketTxRing, dev_idx: usize, phy_mode: u32, so_nofcs: bool) usize {
        if (!self.configured) return 0;
        var sent: usize = 0;
        var frame_buf: [phy.MAX_JUMBO_WIRE_BYTES]u8 = undefined;
        while (sent < self.frame_nr) {
            const popped = self.popNextTx(&frame_buf, phy_mode, so_nofcs) orelse break;
            _ = netdev.transmitRawL2(dev_idx, frame_buf[0..popped.len], popped.meta);
            sent += 1;
        }
        return sent;
    }
};

test "TPACKET_V3 RX block ring and TPACKET_V2 TX ring round-trip" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    _ = netdev.setLinkMode(v0, .raw_phy_wire);
    _ = netdev.setLinkMode(v1, .raw_phy_wire);

    var rx_ring = TpacketRxRing{};
    defer rx_ring.deinit();
    try rx_ring.setup(.{
        .tp_block_size = 4096,
        .tp_block_nr = 4,
        .tp_frame_size = 2048,
        .tp_frame_nr = 8,
        .tp_retire_blk_tov = 10,
    });

    var tx_ring = TpacketTxRing{};
    defer tx_ring.deinit();
    try tx_ring.setup(.{
        .tp_block_size = 4096,
        .tp_block_nr = 2,
        .tp_frame_size = 2048,
        .tp_frame_nr = 4,
    });

    const TapCtx = struct {
        ring: *TpacketRxRing,
        fn onRx(_: usize, frame: []const u8, meta: *const phy.PhyFrameMeta, ctx: ?*anyopaque) netdev.RxTapResult {
            const self = @as(*@This(), @ptrCast(@alignCast(ctx.?)));
            _ = self.ring.pushFrame(frame, meta, null);
            return .pass;
        }
    };
    var tap_ctx = TapCtx{ .ring = &rx_ring };
    const tap_id = netdev.registerRxTap(v1, TapCtx.onRx, &tap_ctx).?;
    defer netdev.unregisterRxTap(tap_id);

    // Enqueue 40B undersize frame into TPACKET_V2 TX ring
    var hdr = linux.Tpacket2Hdr{
        .tp_status = linux.TP_STATUS_SEND_REQUEST,
        .tp_len = 40,
        .tp_snaplen = 40,
        .tp_mac = linux.TPACKET2_HDRLEN_ALIGNED,
    };
    var payload: [40]u8 = @splat(0x7A);
    try std.testing.expect(tx_ring.mem.writeBytes(0, std.mem.asBytes(&hdr)));
    try std.testing.expect(tx_ring.mem.writeBytes(linux.TPACKET2_HDRLEN_ALIGNED, &payload));
    _ = tx_ring.mem.writeU32Release(0, linux.TP_STATUS_SEND_REQUEST);

    const flushed = tx_ring.flush(v0, phy.PHY_MODE_TX_ALLOW_UNDERSIZE, false);
    try std.testing.expectEqual(@as(usize, 1), flushed);
    try std.testing.expect(rx_ring.hasReadableBlocks());

    var bdesc: linux.TpacketBlockDesc = undefined;
    try std.testing.expect(rx_ring.mem.readBytes(0, std.mem.asBytes(&bdesc)));
    try std.testing.expect((bdesc.hdr.block_status & linux.TP_STATUS_USER) != 0);
    try std.testing.expectEqual(@as(u32, 1), bdesc.hdr.num_pkts);

    var p3: linux.Tpacket3Hdr = undefined;
    try std.testing.expect(rx_ring.mem.readBytes(bdesc.hdr.offset_to_first_pkt, std.mem.asBytes(&p3)));
    try std.testing.expectEqual(@as(u32, 40), p3.tp_len);
    try std.testing.expect((p3.tp_status & linux.TP_STATUS_TS_RAW_HARDWARE) != 0);
}
