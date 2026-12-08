// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// AF_XDP (44) Zero-Copy UMEM page pinning, 4-ring lockless descriptors, and 32B TinuxPhyMeta headroom.

const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const spinlock = @import("../sync/spinlock.zig");
const heap = @import("../mm/heap.zig");
const pmm = @import("../mm/pmm.zig");
const vmm = @import("../mm/vmm.zig");
const uaccess = @import("../mm/uaccess.zig");
const clock = @import("../drivers/clock.zig");
const task = @import("../proc/task.zig");
const phy = @import("phy.zig");
const netdev = @import("netdev.zig");
const tpacket = @import("tpacket.zig");

pub const MAX_XDP_SOCKETS: usize = 32;
pub const MAX_UMEM_PAGES: usize = 16384; // up to 64 MiB UMEM
pub const XDP_RING_HDR_SIZE: usize = 64;

const RING_OFF_PRODUCER: usize = 0;
const RING_OFF_CONSUMER: usize = 4;
const RING_OFF_FLAGS: usize = 8;

fn xdpAllocSlice(comptime T: type, n: usize) ?[]T {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(T, n) catch null;
    } else {
        return std.heap.page_allocator.alloc(T, n) catch null;
    }
}

fn xdpFreeSlice(comptime T: type, s: []T) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(s);
    } else {
        std.heap.page_allocator.free(s);
    }
}

pub const XdpUmem = struct {
    registered: bool = false,
    user_addr: u64 = 0,
    len: u64 = 0,
    chunk_size: u32 = 0,
    headroom: u32 = 0,
    flags: u32 = 0,
    num_pages: usize = 0,
    phys_pages: ?[]usize = null,
    host_buf: ?[]u8 = null,

    pub fn deinit(self: *XdpUmem) void {
        if (comptime builtin.os.tag == .freestanding) {
            if (self.phys_pages) |pages| {
                for (pages) |p| {
                    if (p != 0) pmm.decRef(p);
                }
                xdpFreeSlice(usize, pages);
                self.phys_pages = null;
            }
        } else {
            self.host_buf = null;
        }
        self.* = .{};
    }

    pub fn readBytes(self: *const XdpUmem, offset: u64, dst: []u8) bool {
        if (!self.registered) return false;
        const end = std.math.add(u64, offset, dst.len) catch return false;
        if (end > self.len) return false;

        if (comptime builtin.os.tag != .freestanding) {
            const hb = self.host_buf orelse return false;
            const off_u: usize = @intCast(offset);
            @memcpy(dst, hb[off_u .. off_u + dst.len]);
            return true;
        }

        const pages = self.phys_pages orelse return false;
        var done: usize = 0;
        while (done < dst.len) {
            const cur: usize = @intCast(offset + done);
            const pg = cur / vmm.PAGE_SIZE;
            const pg_off = cur % vmm.PAGE_SIZE;
            const chunk = @min(dst.len - done, vmm.PAGE_SIZE - pg_off);
            const kv = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(pages[pg])));
            @memcpy(dst[done .. done + chunk], kv[pg_off .. pg_off + chunk]);
            done += chunk;
        }
        return true;
    }

    pub fn writeBytes(self: *XdpUmem, offset: u64, src: []const u8) bool {
        if (!self.registered) return false;
        const end = std.math.add(u64, offset, src.len) catch return false;
        if (end > self.len) return false;

        if (comptime builtin.os.tag != .freestanding) {
            const hb = self.host_buf orelse return false;
            const off_u: usize = @intCast(offset);
            @memcpy(hb[off_u .. off_u + src.len], src);
            return true;
        }

        const pages = self.phys_pages orelse return false;
        var done: usize = 0;
        while (done < src.len) {
            const cur: usize = @intCast(offset + done);
            const pg = cur / vmm.PAGE_SIZE;
            const pg_off = cur % vmm.PAGE_SIZE;
            const chunk = @min(src.len - done, vmm.PAGE_SIZE - pg_off);
            const kv = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(pages[pg])));
            @memcpy(kv[pg_off .. pg_off + chunk], src[done .. done + chunk]);
            done += chunk;
        }
        return true;
    }
};

pub const XdpRing = struct {
    configured: bool = false,
    entries: u32 = 0,
    mask: u32 = 0,
    elem_size: usize = 0,
    mem: tpacket.RingMemory = .{},
    cached_prod: u32 = 0,
    cached_cons: u32 = 0,

    pub fn setup(self: *XdpRing, entries: u32, elem_size: usize) Errno!void {
        if (self.configured) return Errno.EBUSY;
        if (entries == 0 or entries > 4096 or (entries & (entries - 1)) != 0) {
            return Errno.EINVAL;
        }
        const raw_bytes = XDP_RING_HDR_SIZE + @as(usize, entries) * elem_size;
        const total = std.mem.alignForward(usize, raw_bytes, vmm.PAGE_SIZE);
        const mem = try tpacket.RingMemory.init(total);
        self.* = .{
            .configured = true,
            .entries = entries,
            .mask = entries - 1,
            .elem_size = elem_size,
            .mem = mem,
            .cached_prod = 0,
            .cached_cons = 0,
        };
    }

    pub fn deinit(self: *XdpRing) void {
        self.mem.deinit();
        self.* = .{};
    }

    pub fn producerLoad(self: *const XdpRing) u32 {
        return self.mem.readU32Acquire(RING_OFF_PRODUCER) orelse 0;
    }

    pub fn consumerLoad(self: *const XdpRing) u32 {
        return self.mem.readU32Acquire(RING_OFF_CONSUMER) orelse 0;
    }

    pub fn producerStore(self: *XdpRing, val: u32) void {
        _ = self.mem.writeU32Release(RING_OFF_PRODUCER, val);
    }

    pub fn consumerStore(self: *XdpRing, val: u32) void {
        _ = self.mem.writeU32Release(RING_OFF_CONSUMER, val);
    }

    pub fn setNeedWakeup(self: *XdpRing, need: bool) void {
        const val: u32 = if (need) linux.XDP_RING_NEED_WAKEUP else 0;
        _ = self.mem.writeU32Release(RING_OFF_FLAGS, val);
    }

    pub fn pushU64(self: *XdpRing, val: u64) bool {
        if (!self.configured) return false;
        const prod = self.cached_prod;
        const cons = self.consumerLoad();
        if (prod -% cons >= self.entries) return false;
        const off = XDP_RING_HDR_SIZE + @as(usize, prod & self.mask) * @sizeOf(u64);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, val, .little);
        if (!self.mem.writeBytes(off, &bytes)) return false;
        self.cached_prod = prod +% 1;
        self.producerStore(self.cached_prod);
        return true;
    }

    pub fn popU64(self: *XdpRing) ?u64 {
        if (!self.configured) return null;
        const prod = self.producerLoad();
        const cons = self.cached_cons;
        if (prod == cons) return null;
        const off = XDP_RING_HDR_SIZE + @as(usize, cons & self.mask) * @sizeOf(u64);
        var bytes: [8]u8 = undefined;
        if (!self.mem.readBytes(off, &bytes)) return null;
        self.cached_cons = cons +% 1;
        self.consumerStore(self.cached_cons);
        return std.mem.readInt(u64, &bytes, .little);
    }

    pub fn hasRxFree(self: *const XdpRing) bool {
        if (!self.configured) return false;
        return (self.cached_prod -% self.consumerLoad()) < self.entries;
    }

    pub fn hasRxPending(self: *const XdpRing) bool {
        if (!self.configured) return false;
        return self.producerLoad() != self.consumerLoad();
    }

    pub fn pushDesc(self: *XdpRing, desc: linux.XdpDesc) bool {
        if (!self.configured) return false;
        const prod = self.cached_prod;
        const cons = self.consumerLoad();
        if (prod -% cons >= self.entries) return false;
        const off = XDP_RING_HDR_SIZE + @as(usize, prod & self.mask) * @sizeOf(linux.XdpDesc);
        if (!self.mem.writeBytes(off, std.mem.asBytes(&desc))) return false;
        self.cached_prod = prod +% 1;
        self.producerStore(self.cached_prod);
        return true;
    }

    pub fn popDesc(self: *XdpRing) ?linux.XdpDesc {
        if (!self.configured) return null;
        const prod = self.producerLoad();
        const cons = self.cached_cons;
        if (prod == cons) return null;
        const off = XDP_RING_HDR_SIZE + @as(usize, cons & self.mask) * @sizeOf(linux.XdpDesc);
        var desc: linux.XdpDesc = undefined;
        if (!self.mem.readBytes(off, std.mem.asBytes(&desc))) return null;
        self.cached_cons = cons +% 1;
        self.consumerStore(self.cached_cons);
        return desc;
    }

    pub fn hasTxPending(self: *const XdpRing) bool {
        if (!self.configured) return false;
        return self.producerLoad() != self.cached_cons;
    }
};

pub const XdpSocket = struct {
    in_use: bool = false,
    owner_sock_idx: usize = 0,
    bound: bool = false,
    bound_dev_idx: ?usize = null,
    ifindex: u32 = 0,
    queue_id: u32 = 0,
    bind_flags: u16 = 0,
    phy_mode: u32 = 0,
    native_attached: bool = false,
    umem: XdpUmem = .{},
    rx_ring: XdpRing = .{},
    tx_ring: XdpRing = .{},
    fill_ring: XdpRing = .{},
    comp_ring: XdpRing = .{},
    stats: linux.XdpStatistics = .{},
};

var xdp_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var xdp_sockets: [MAX_XDP_SOCKETS]XdpSocket = @splat(.{});

pub fn init() void {
    const guard = xdp_lock.acquire();
    defer guard.release();
    for (&xdp_sockets) |*x| {
        x.rx_ring.deinit();
        x.tx_ring.deinit();
        x.fill_ring.deinit();
        x.comp_ring.deinit();
        x.umem.deinit();
        x.* = .{};
    }
}

pub fn alloc(owner_sock_idx: usize) ?usize {
    const guard = xdp_lock.acquire();
    defer guard.release();
    for (&xdp_sockets, 0..) |*x, idx| {
        if (!x.in_use) {
            x.* = .{
                .in_use = true,
                .owner_sock_idx = owner_sock_idx,
            };
            return idx;
        }
    }
    return null;
}

pub fn close(xsk_idx: usize) void {
    var dev_to_detach: ?usize = null;
    {
        const guard = xdp_lock.acquire();
        defer guard.release();
        if (xsk_idx >= MAX_XDP_SOCKETS or !xdp_sockets[xsk_idx].in_use) return;
        if (xdp_sockets[xsk_idx].native_attached) {
            dev_to_detach = xdp_sockets[xsk_idx].bound_dev_idx;
        }
        xdp_sockets[xsk_idx].rx_ring.deinit();
        xdp_sockets[xsk_idx].tx_ring.deinit();
        xdp_sockets[xsk_idx].fill_ring.deinit();
        xdp_sockets[xsk_idx].comp_ring.deinit();
        xdp_sockets[xsk_idx].umem.deinit();
        xdp_sockets[xsk_idx] = .{};
    }
    if (dev_to_detach) |d_idx| {
        @import("bpf_xdp.zig").detachNativeXsk(d_idx, xsk_idx);
    }
}

pub fn registerUmem(xsk_idx: usize, reg: linux.XdpUmemReg) Errno!void {
    if (xsk_idx >= MAX_XDP_SOCKETS) return Errno.EBADF;
    if (reg.chunk_size < 2048 or reg.headroom >= reg.chunk_size or reg.len < reg.chunk_size) {
        return Errno.EINVAL;
    }
    if ((reg.addr & (vmm.PAGE_SIZE - 1)) != 0 or (reg.len & (vmm.PAGE_SIZE - 1)) != 0) {
        return Errno.EINVAL;
    }

    const num_pages: usize = @intCast(reg.len / vmm.PAGE_SIZE);
    if (num_pages == 0 or num_pages > MAX_UMEM_PAGES) return Errno.ENOMEM;

    var new_umem = XdpUmem{
        .registered = true,
        .user_addr = reg.addr,
        .len = reg.len,
        .chunk_size = reg.chunk_size,
        .headroom = reg.headroom,
        .flags = reg.flags,
        .num_pages = num_pages,
    };

    if (comptime builtin.os.tag == .freestanding) {
        const pml4 = vmm.readCr3();
        if (!uaccess.validateUserRangeIn(pml4, @intCast(reg.addr), @intCast(reg.len), .write)) {
            return Errno.EFAULT;
        }
        const pages = xdpAllocSlice(usize, num_pages) orelse return Errno.ENOMEM;
        var pinned: usize = 0;
        errdefer {
            for (pages[0..pinned]) |p| pmm.decRef(p);
            xdpFreeSlice(usize, pages);
        }
        while (pinned < num_pages) : (pinned += 1) {
            const uva: usize = @intCast(reg.addr + pinned * vmm.PAGE_SIZE);
            const phys = vmm.translate(pml4, uva) orelse return Errno.EFAULT;
            pmm.incRef(phys);
            pages[pinned] = phys;
        }
        new_umem.phys_pages = pages;
    } else {
        // Host tests pass host pointer as `reg.addr`
        if (reg.addr == 0) return Errno.EFAULT;
        const ptr = @as([*]u8, @ptrFromInt(@as(usize, @intCast(reg.addr))));
        new_umem.host_buf = ptr[0..@as(usize, @intCast(reg.len))];
    }

    const guard = xdp_lock.acquire();
    defer guard.release();
    if (!xdp_sockets[xsk_idx].in_use) {
        new_umem.deinit();
        return Errno.EBADF;
    }
    if (xdp_sockets[xsk_idx].umem.registered) {
        new_umem.deinit();
        return Errno.EBUSY;
    }
    xdp_sockets[xsk_idx].umem = new_umem;
}

pub fn bind(xsk_idx: usize, sxdp: linux.SockaddrXdp) Errno!void {
    if (xsk_idx >= MAX_XDP_SOCKETS) return Errno.EBADF;
    if (sxdp.sxdp_family != linux.AF_XDP or sxdp.sxdp_ifindex == 0) return Errno.EINVAL;
    netdev.ensureInit();
    const d_idx = netdev.lookupByIfindex(sxdp.sxdp_ifindex) orelse return Errno.ENODEV;

    const guard = xdp_lock.acquire();
    defer guard.release();
    var x = &xdp_sockets[xsk_idx];
    if (!x.in_use) return Errno.EBADF;
    if (!x.umem.registered) return Errno.EINVAL;
    x.bound = true;
    x.bound_dev_idx = d_idx;
    x.ifindex = sxdp.sxdp_ifindex;
    x.queue_id = sxdp.sxdp_queue_id;
    x.bind_flags = sxdp.sxdp_flags;

    if ((sxdp.sxdp_flags & linux.XDP_USE_NEED_WAKEUP) != 0) {
        x.fill_ring.setNeedWakeup(true);
        x.tx_ring.setNeedWakeup(true);
    }
}

pub fn getAddr(xsk_idx: usize) linux.SockaddrXdp {
    const guard = xdp_lock.acquire();
    defer guard.release();
    if (xsk_idx >= MAX_XDP_SOCKETS or !xdp_sockets[xsk_idx].in_use) return .{};
    const x = &xdp_sockets[xsk_idx];
    return .{
        .sxdp_family = linux.AF_XDP,
        .sxdp_flags = x.bind_flags,
        .sxdp_ifindex = x.ifindex,
        .sxdp_queue_id = x.queue_id,
        .sxdp_shared_umem_fd = 0,
    };
}

pub fn setSockopt(xsk_idx: usize, optname: u32, optval_bytes: []const u8) Errno!void {
    if (xsk_idx >= MAX_XDP_SOCKETS) return Errno.EBADF;

    switch (optname) {
        linux.XDP_UMEM_REG => {
            if (optval_bytes.len < @sizeOf(linux.XdpUmemReg)) return Errno.EINVAL;
            const reg = @as(*align(1) const linux.XdpUmemReg, @ptrCast(optval_bytes.ptr)).*;
            try registerUmem(xsk_idx, reg);
        },
        linux.XDP_RX_RING => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const n = std.mem.readInt(u32, optval_bytes[0..4], .little);
            const guard = xdp_lock.acquire();
            defer guard.release();
            try xdp_sockets[xsk_idx].rx_ring.setup(n, @sizeOf(linux.XdpDesc));
        },
        linux.XDP_TX_RING => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const n = std.mem.readInt(u32, optval_bytes[0..4], .little);
            const guard = xdp_lock.acquire();
            defer guard.release();
            try xdp_sockets[xsk_idx].tx_ring.setup(n, @sizeOf(linux.XdpDesc));
        },
        linux.XDP_UMEM_FILL_RING => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const n = std.mem.readInt(u32, optval_bytes[0..4], .little);
            const guard = xdp_lock.acquire();
            defer guard.release();
            try xdp_sockets[xsk_idx].fill_ring.setup(n, @sizeOf(u64));
        },
        linux.XDP_UMEM_COMPLETION_RING => {
            if (optval_bytes.len < 4) return Errno.EINVAL;
            const n = std.mem.readInt(u32, optval_bytes[0..4], .little);
            const guard = xdp_lock.acquire();
            defer guard.release();
            try xdp_sockets[xsk_idx].comp_ring.setup(n, @sizeOf(u64));
        },
        linux.XDP_TINUX_ATTACH_NATIVE => {
            var dev_idx_opt: ?usize = null;
            {
                const guard = xdp_lock.acquire();
                defer guard.release();
                var x = &xdp_sockets[xsk_idx];
                if (!x.in_use) return Errno.EBADF;
                x.native_attached = true;
                x.phy_mode |= phy.PHY_MODE_RX_ERRORED | phy.PHY_MODE_RX_FCS;
                dev_idx_opt = x.bound_dev_idx;
            }
            const d_idx = dev_idx_opt orelse return Errno.EINVAL;
            @import("bpf_xdp.zig").attachNativeXsk(d_idx, xsk_idx, optval_bytes);
        },
        else => return Errno.ENOPROTOOPT,
    }
}

pub fn getSockopt(xsk_idx: usize, optname: u32, out_buf: []u8) Errno!usize {
    if (xsk_idx >= MAX_XDP_SOCKETS) return Errno.EBADF;
    const guard = xdp_lock.acquire();
    defer guard.release();
    const x = &xdp_sockets[xsk_idx];
    if (!x.in_use) return Errno.EBADF;

    switch (optname) {
        linux.XDP_MMAP_OFFSETS => {
            if (out_buf.len < @sizeOf(linux.XdpMmapOffsets)) return Errno.EINVAL;
            const ring_off = linux.XdpRingOffset{
                .producer = RING_OFF_PRODUCER,
                .consumer = RING_OFF_CONSUMER,
                .desc = XDP_RING_HDR_SIZE,
                .flags = RING_OFF_FLAGS,
            };
            const offs = linux.XdpMmapOffsets{
                .rx = ring_off,
                .tx = ring_off,
                .fr = ring_off,
                .cr = ring_off,
            };
            @memcpy(out_buf[0..@sizeOf(linux.XdpMmapOffsets)], std.mem.asBytes(&offs));
            return @sizeOf(linux.XdpMmapOffsets);
        },
        linux.XDP_STATISTICS => {
            if (out_buf.len < 24) return Errno.EINVAL;
            const copy_len = @min(out_buf.len, @sizeOf(linux.XdpStatistics));
            @memcpy(out_buf[0..copy_len], std.mem.asBytes(&x.stats)[0..copy_len]);
            return copy_len;
        },
        linux.XDP_OPTIONS => {
            if (out_buf.len < 4) return Errno.EINVAL;
            const opts: u32 = if (x.bound and (x.bind_flags & linux.XDP_COPY) == 0)
                linux.XDP_OPTIONS_ZEROCOPY
            else
                0;
            std.mem.writeInt(u32, out_buf[0..4], opts, .little);
            return 4;
        },
        else => return Errno.ENOPROTOOPT,
    }
}

pub fn getMmapPhysPage(xsk_idx: usize, offset: u64) Errno!usize {
    const guard = xdp_lock.acquire();
    defer guard.release();
    if (xsk_idx >= MAX_XDP_SOCKETS or !xdp_sockets[xsk_idx].in_use) return Errno.EBADF;
    const x = &xdp_sockets[xsk_idx];

    if (offset >= linux.XDP_UMEM_PGOFF_COMPLETION_RING) {
        const pg: usize = @intCast((offset - linux.XDP_UMEM_PGOFF_COMPLETION_RING) / vmm.PAGE_SIZE);
        return x.comp_ring.mem.pagePhys(pg) orelse Errno.EINVAL;
    } else if (offset >= linux.XDP_UMEM_PGOFF_FILL_RING) {
        const pg: usize = @intCast((offset - linux.XDP_UMEM_PGOFF_FILL_RING) / vmm.PAGE_SIZE);
        return x.fill_ring.mem.pagePhys(pg) orelse Errno.EINVAL;
    } else if (offset >= linux.XDP_PGOFF_TX_RING) {
        const pg: usize = @intCast((offset - linux.XDP_PGOFF_TX_RING) / vmm.PAGE_SIZE);
        return x.tx_ring.mem.pagePhys(pg) orelse Errno.EINVAL;
    } else {
        const pg: usize = @intCast(offset / vmm.PAGE_SIZE);
        return x.rx_ring.mem.pagePhys(pg) orelse Errno.EINVAL;
    }
}

/// Zero-copy RX delivery into an AF_XDP socket's Fill->RX rings with 32B TinuxPhyMeta headroom.
pub fn deliverRx(xsk_idx: usize, frame: []const u8, meta: *const phy.PhyFrameMeta) bool {
    var wake_sock: ?usize = null;
    {
        const guard = xdp_lock.acquire();
        defer guard.release();
        if (xsk_idx >= MAX_XDP_SOCKETS or !xdp_sockets[xsk_idx].in_use) return false;
        var x = &xdp_sockets[xsk_idx];
        if (!x.umem.registered or !x.rx_ring.configured or !x.fill_ring.configured) return false;

        if (!x.rx_ring.hasRxFree()) {
            x.stats.rx_ring_full +%= 1;
            x.stats.rx_dropped +%= 1;
            return false;
        }

        const chunk_addr = x.fill_ring.popU64() orelse {
            x.stats.rx_fill_ring_empty_descs +%= 1;
            x.stats.rx_dropped +%= 1;
            return false;
        };

        const headroom: u64 = x.umem.headroom;
        const data_addr = std.math.add(u64, chunk_addr, headroom) catch {
            x.stats.rx_invalid_descs +%= 1;
            return false;
        };
        const end_addr = std.math.add(u64, data_addr, frame.len) catch {
            x.stats.rx_invalid_descs +%= 1;
            return false;
        };
        if (end_addr > x.umem.len or frame.len > x.umem.chunk_size - headroom) {
            x.stats.rx_invalid_descs +%= 1;
            return false;
        }

        if (!x.umem.writeBytes(data_addr, frame)) {
            x.stats.rx_invalid_descs +%= 1;
            return false;
        }

        // Frozen Tinux Raw-PHY ABI: write 32B TinuxPhyMeta at desc.addr - 32 when headroom >= 32
        if (headroom >= @sizeOf(phy.PhyFrameMeta) and data_addr >= @sizeOf(phy.PhyFrameMeta)) {
            var m = meta.*;
            m.magic = phy.PHY_META_MAGIC;
            if (m.hw_ts_ns == 0) {
                m.hw_ts_ns = clock.nowPhcNs();
                m.flags |= phy.PHY_FLAG_HW_TIMESTAMP;
            }
            _ = x.umem.writeBytes(data_addr - @sizeOf(phy.PhyFrameMeta), std.mem.asBytes(&m));
        }

        if (!x.rx_ring.pushDesc(.{
            .addr = data_addr,
            .len = @intCast(frame.len),
            .options = 0,
        })) {
            x.stats.rx_ring_full +%= 1;
            return false;
        }
        wake_sock = x.owner_sock_idx;
    }

    if (wake_sock) |s_idx| {
        task.wakeSocketReadWaiters(s_idx);
        task.wakeEpollWaiters();
    }
    return true;
}

/// Drain TX descriptors from AF_XDP TX ring, apply 32B headroom TinuxPhyMeta if present,
/// transmit via NetDev, and push completed chunk addresses to Completion Ring.
pub fn kickTx(xsk_idx: usize, so_nofcs: bool) Errno!usize {
    if (xsk_idx >= MAX_XDP_SOCKETS) return Errno.EBADF;
    var tx_batch: [32]struct {
        addr: u64,
        len: usize,
        meta: phy.PhyFrameMeta,
    } = undefined;
    var batch_count: usize = 0;
    var dev_idx: usize = 0;
    var umem_copy: XdpUmem = .{};

    {
        const guard = xdp_lock.acquire();
        defer guard.release();
        var x = &xdp_sockets[xsk_idx];
        if (!x.in_use) return Errno.EBADF;
        if (!x.bound or x.bound_dev_idx == null) return Errno.ENODEV;
        if (!x.umem.registered or !x.tx_ring.configured) return 0;
        dev_idx = x.bound_dev_idx.?;
        umem_copy = x.umem;

        while (batch_count < tx_batch.len) {
            const desc = x.tx_ring.popDesc() orelse break;
            if (desc.len == 0 or desc.len > phy.MAX_JUMBO_WIRE_BYTES or desc.addr + desc.len > x.umem.len) {
                x.stats.tx_invalid_descs +%= 1;
                if (x.comp_ring.configured) _ = x.comp_ring.pushU64(desc.addr);
                continue;
            }

            var meta = phy.PhyFrameMeta{};
            if (desc.addr >= @sizeOf(phy.PhyFrameMeta)) {
                var maybe_meta: phy.PhyFrameMeta = undefined;
                if (x.umem.readBytes(desc.addr - @sizeOf(phy.PhyFrameMeta), std.mem.asBytes(&maybe_meta))) {
                    if (maybe_meta.magic == phy.PHY_META_MAGIC) {
                        meta = maybe_meta;
                    }
                }
            }
            if (so_nofcs or (x.phy_mode & phy.PHY_MODE_TX_RAW_FCS) != 0) {
                meta.flags |= phy.PHY_FLAG_TX_RAW_FCS | phy.PHY_FLAG_HAS_FCS;
            }
            if ((x.phy_mode & phy.PHY_MODE_TX_ALLOW_UNDERSIZE) != 0 and desc.len < 60) {
                meta.flags |= phy.PHY_FLAG_UNDERSIZE;
            }

            tx_batch[batch_count] = .{
                .addr = desc.addr,
                .len = desc.len,
                .meta = meta,
            };
            batch_count += 1;
        }
    }

    if (batch_count == 0) return 0;

    var frame_buf: [phy.MAX_JUMBO_WIRE_BYTES]u8 = undefined;
    for (tx_batch[0..batch_count]) |item| {
        if (umem_copy.readBytes(item.addr, frame_buf[0..item.len])) {
            _ = netdev.transmitRawL2(dev_idx, frame_buf[0..item.len], item.meta);
        }
        const guard = xdp_lock.acquire();
        defer guard.release();
        if (xdp_sockets[xsk_idx].in_use and xdp_sockets[xsk_idx].comp_ring.configured) {
            _ = xdp_sockets[xsk_idx].comp_ring.pushU64(item.addr);
        }
    }
    return batch_count;
}

pub fn pollMask(xsk_idx: usize) u32 {
    const guard = xdp_lock.acquire();
    defer guard.release();
    if (xsk_idx >= MAX_XDP_SOCKETS or !xdp_sockets[xsk_idx].in_use) return linux.EPOLLERR;
    const x = &xdp_sockets[xsk_idx];
    var mask: u32 = linux.EPOLLOUT;
    if (x.rx_ring.hasRxPending()) mask |= linux.EPOLLIN;
    return mask;
}

test "AF_XDP 4-ring UMEM zero-copy RX/TX with 32B TinuxPhyMeta headroom" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();
    init();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    const v0_if = netdev.getConst(v0).?.ifindex;
    const v1_if = netdev.getConst(v1).?.ifindex;
    _ = netdev.setLinkMode(v0, .raw_phy_wire);
    _ = netdev.setLinkMode(v1, .raw_phy_wire);

    const umem_mem = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(4096), 8 * 4096);
    defer std.heap.page_allocator.free(umem_mem);
    @memset(umem_mem, 0);

    const xsk_rx = alloc(10).?;
    defer close(xsk_rx);

    const reg = linux.XdpUmemReg{
        .addr = @intFromPtr(umem_mem.ptr),
        .len = umem_mem.len,
        .chunk_size = 4096,
        .headroom = 256,
    };
    try registerUmem(xsk_rx, reg);
    var n_entries: [4]u8 = undefined;
    std.mem.writeInt(u32, &n_entries, 4, .little);
    try setSockopt(xsk_rx, linux.XDP_RX_RING, &n_entries);
    try setSockopt(xsk_rx, linux.XDP_TX_RING, &n_entries);
    try setSockopt(xsk_rx, linux.XDP_UMEM_FILL_RING, &n_entries);
    try setSockopt(xsk_rx, linux.XDP_UMEM_COMPLETION_RING, &n_entries);
    try bind(xsk_rx, .{ .sxdp_family = linux.AF_XDP, .sxdp_flags = linux.XDP_ZEROCOPY, .sxdp_ifindex = v1_if, .sxdp_queue_id = 0 });

    // Push chunk 0 into Fill Ring
    try std.testing.expect(xdp_sockets[xsk_rx].fill_ring.pushU64(0));

    // Attach native split-path classifier on veth1
    const one: [4]u8 = .{ 1, 0, 0, 0 };
    try setSockopt(xsk_rx, linux.XDP_TINUX_ATTACH_NATIVE, &one);

    // Transmit an errored bad-CRC undersize frame from veth0 -> veth1
    var pkt: [40]u8 = @splat(0x99);
    try std.testing.expect(netdev.transmitRawL2(v0, &pkt, .{
        .flags = phy.PHY_FLAG_BAD_CRC | phy.PHY_FLAG_UNDERSIZE,
        .fcs_wire = 0x1234_5678,
    }));

    // Verify RX ring received descriptor at offset 256 and 32B TinuxPhyMeta at 256 - 32 = 224
    try std.testing.expect((pollMask(xsk_rx) & linux.EPOLLIN) != 0);
    const rx_desc = xdp_sockets[xsk_rx].rx_ring.popDesc().?;
    try std.testing.expectEqual(@as(u64, 256), rx_desc.addr);
    try std.testing.expectEqual(@as(u32, 40), rx_desc.len);

    const meta_ptr = @as(*align(1) const phy.PhyFrameMeta, @ptrCast(&umem_mem[224])).*;
    try std.testing.expectEqual(phy.PHY_META_MAGIC, meta_ptr.magic);
    try std.testing.expect((meta_ptr.flags & phy.PHY_FLAG_BAD_CRC) != 0);
    try std.testing.expect((meta_ptr.flags & phy.PHY_FLAG_UNDERSIZE) != 0);
    try std.testing.expect(meta_ptr.hw_ts_ns != 0);
    _ = v0_if;
}
