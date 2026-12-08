// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// IRQ-driven Multi-NIC Modern VirtIO 1.0 PCI Network Driver (eth0..eth3, MSI-X / IOAPIC / Polling)
// with Zero-Copy PacketPool, NetDev registration, PHC timestamping, and Raw-PHY TX support.

const std = @import("std");
const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const percpu = hal.percpu;
const pci = @import("pci.zig");
const virtio_pci = @import("virtio_pci.zig");
const virtqueue = @import("virtqueue.zig");
const serial = @import("serial.zig");
const timer = @import("timer.zig");
const clock = @import("clock.zig");
const dma = @import("../mm/dma.zig");
const vmm = @import("../mm/vmm.zig");
const spinlock = @import("../sync/spinlock.zig");
const pktbuf = @import("../net/pktbuf.zig");
const phy = @import("../net/phy.zig");
const crc32 = @import("../net/crc32.zig");
const netdev = @import("../net/netdev.zig");
const veth = @import("../net/veth.zig");

pub const VIRTIO_VENDOR_ID: u16 = virtio_pci.VIRTIO_VENDOR_ID;
pub const VIRTIO_NET_DEVICE_ID: u16 = virtio_pci.VIRTIO_PCI_NET_TRANSITIONAL;

pub const VIRTIO_NET_F_MAC: u32 = 1 << 5;
pub const VIRTIO_NET_F_STATUS: u32 = 1 << 16;
pub const VIRTIO_F_ANY_LAYOUT: u32 = 1 << 27;

pub const PACKET_BUF_SIZE: usize = pktbuf.PKT_BUF_SIZE;
pub const MAX_NICS: usize = 4; // eth0..eth3

pub const VirtioNetHdrLegacy = extern struct {
    flags: u8 align(1) = 0,
    gso_type: u8 align(1) = 0,
    hdr_len: u16 align(1) = 0,
    gso_size: u16 align(1) = 0,
    csum_start: u16 align(1) = 0,
    csum_offset: u16 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtioNetHdrLegacy) == 10);
    }
};

pub const VirtioNetHdrModern = extern struct {
    flags: u8 align(1) = 0,
    gso_type: u8 align(1) = 0,
    hdr_len: u16 align(1) = 0,
    gso_size: u16 align(1) = 0,
    csum_start: u16 align(1) = 0,
    csum_offset: u16 align(1) = 0,
    num_buffers: u16 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtioNetHdrModern) == 12);
        std.debug.assert(@offsetOf(VirtioNetHdrModern, "num_buffers") == 10);
    }
};

pub const NetTelemetry = struct {
    ready: bool = false,
    transport_str: []const u8 = "none",
    irq_mode_str: []const u8 = "none",
    pci_device_id: u16 = 0,
    rx_queue_size: u16 = 0,
    tx_queue_size: u16 = 0,
    hdr_len: usize = 0,
    irq_count: u64 = 0,
    rx_packets: u64 = 0,
    tx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    pool_stats: pktbuf.PktPoolStats = .{},
};

const VirtioNic = struct {
    lock: spinlock.IrqSpinLock = .init(.device),
    ready: bool = false,
    vdev: virtio_pci.VirtioPciDevice = undefined,
    rx_q: virtio_pci.ConfiguredQueue = .{},
    tx_q: virtio_pci.ConfiguredQueue = .{},
    pkt_slab_dma: dma.DmaRegion = .{},
    pkt_pool: pktbuf.PacketPool = .{},
    rx_desc_to_buf: [virtqueue.MAX_QUEUE_SIZE]u16 = @splat(pktbuf.FREE_NONE),
    tx_desc_to_buf: [virtqueue.MAX_QUEUE_SIZE]u16 = @splat(pktbuf.FREE_NONE),
    rx_target_prefill: u16 = 0,
    rx_posted: u16 = 0,
    net_hdr_len: usize = @sizeOf(VirtioNetHdrLegacy),
    irq_dest_cpu: usize = 0,
    irq_count: u64 = 0,
    rx_seq: std.atomic.Value(u64) = .init(0),
    mac_addr: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    rx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_packets: u64 = 0,
    tx_bytes: u64 = 0,
    netdev_idx: ?usize = null,

    fn resetState(self: *VirtioNic, idx: usize) void {
        self.ready = false;
        self.rx_q = .{};
        self.tx_q = .{};
        self.pkt_slab_dma = .{};
        self.pkt_pool = .{};
        self.rx_desc_to_buf = @splat(pktbuf.FREE_NONE);
        self.tx_desc_to_buf = @splat(pktbuf.FREE_NONE);
        self.rx_target_prefill = 0;
        self.rx_posted = 0;
        self.net_hdr_len = @sizeOf(VirtioNetHdrLegacy);
        self.irq_dest_cpu = 0;
        @atomicStore(u64, &self.irq_count, 0, .seq_cst);
        @atomicStore(u64, &self.rx_packets, 0, .seq_cst);
        @atomicStore(u64, &self.rx_bytes, 0, .seq_cst);
        @atomicStore(u64, &self.tx_packets, 0, .seq_cst);
        @atomicStore(u64, &self.tx_bytes, 0, .seq_cst);
        self.rx_seq.store(0, .seq_cst);
        self.mac_addr = .{ 0x52, 0x54, 0x00, 0x12, 0x34, @as(u8, @intCast(0x56 + idx)) };
        self.netdev_idx = null;
    }

    fn refillRxLocked(self: *VirtioNic) bool {
        var added = false;
        while (self.rx_posted < self.rx_target_prefill and self.rx_q.vq.num_free > 0) {
            const buf_idx = self.pkt_pool.alloc() orelse break;
            const seg = virtqueue.DescSegment{
                .phys = self.pkt_pool.bufPhys(buf_idx),
                .len = pktbuf.PKT_BUF_SIZE,
                .device_writable = true,
            };
            const head = self.rx_q.vq.submitChain(&[_]virtqueue.DescSegment{seg}) orelse {
                _ = self.pkt_pool.release(buf_idx);
                break;
            };
            self.rx_desc_to_buf[head] = buf_idx;
            self.rx_posted += 1;
            added = true;
        }
        return added;
    }

    fn reclaimTxLocked(self: *VirtioNic) void {
        while (self.tx_q.vq.popUsed()) |elem| {
            const head_id: u16 = @truncate(elem.id);
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                self.tx_q.vq.freeChain(head_id);
                const buf_idx = self.tx_desc_to_buf[head_id];
                self.tx_desc_to_buf[head_id] = pktbuf.FREE_NONE;
                if (buf_idx != pktbuf.FREE_NONE) {
                    _ = self.pkt_pool.release(buf_idx);
                }
            }
        }
    }
};

var nics: [MAX_NICS]VirtioNic = @splat(.{});
var active_nic_count: usize = 0;

/// Legacy singleton globals for eth0 (TASK-017/019/031/032/033 compatibility).
pub var mac_addr: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
pub var rx_packets: u64 = 0;
pub var rx_bytes: u64 = 0;
pub var tx_packets: u64 = 0;
pub var tx_bytes: u64 = 0;

fn phcTimestampNs() u64 {
    return clock.nowPhcNs();
}

fn setupLegacyQueue(io_base: u16, q_idx: u16) ?virtio_pci.ConfiguredQueue {
    io.outw(io_base + 0x0E, q_idx);
    const hw_qsize = io.inw(io_base + 0x0C);
    if (hw_qsize == 0) return null;

    const chosen_qsize: u16 = @min(hw_qsize, @as(u16, 64));
    const layout = virtqueue.computeSplitRingLayout(chosen_qsize, 4096);
    const region = dma.allocCoherent(layout.total_bytes) orelse return null;
    const vq = virtqueue.VirtqueueState.initFromMemory(chosen_qsize, region.virt, region.phys, layout);

    io.outl(io_base + 0x08, @as(u32, @intCast(region.phys >> 12)));
    return .{
        .vq = vq,
        .dma_region = region,
        .notify_virt = 0,
        .queue_index = q_idx,
    };
}

fn initLegacyIo(nic: *VirtioNic, dev: pci.PciDeviceInfo) bool {
    const io_base = dev.io_base;
    if (io_base == 0) return false;

    io.outb(io_base + 0x12, 0x00); // Reset
    io.outb(io_base + 0x12, 0x01); // ACKNOWLEDGE
    io.outb(io_base + 0x12, 0x03); // DRIVER

    const host_features = io.inl(io_base + 0x00);
    const guest_features = host_features & (VIRTIO_NET_F_MAC | VIRTIO_F_ANY_LAYOUT);
    io.outl(io_base + 0x04, guest_features);

    for (0..6) |i| {
        nic.mac_addr[i] = io.inb(io_base + 0x14 + @as(u16, @intCast(i)));
    }

    nic.rx_q = setupLegacyQueue(io_base, 0) orelse return false;
    nic.tx_q = setupLegacyQueue(io_base, 1) orelse {
        dma.freeCoherent(nic.rx_q.dma_region);
        return false;
    };

    io.outb(io_base + 0x12, 0x07); // DRIVER_OK
    nic.vdev.irq_mode = .polling;
    nic.net_hdr_len = @sizeOf(VirtioNetHdrLegacy);
    return true;
}

fn netdevTxBridge(dev_idx: usize, frame: []const u8, meta_opt: ?phy.PhyFrameMeta) bool {
    const dev = netdev.getConst(dev_idx) orelse return false;
    const slot = dev.nic_slot orelse return false;
    return transmitFrameOnNic(slot, frame, meta_opt);
}

fn initSingleNic(nic_idx: usize, dev: pci.PciDeviceInfo) bool {
    const nic = &nics[nic_idx];
    nic.resetState(nic_idx);

    const probed = virtio_pci.VirtioPciDevice.probe(dev) orelse {
        serial.print("[TINUX_NETDRV] VirtIO-Net PCI transport probe failed (slot {d})\n", .{nic_idx});
        return false;
    };
    nic.vdev = probed;

    nic.pkt_slab_dma = dma.allocCoherent(pktbuf.PKT_SLAB_BYTES) orelse {
        serial.print("[TINUX_NETDRV] Failed to allocate DMA packet pool slab (slot {d})\n", .{nic_idx});
        return false;
    };
    nic.pkt_pool.initFromSlab(nic.pkt_slab_dma.virt, nic.pkt_slab_dma.phys);

    const enable_irq = hal.irq.isIoapicActive();
    nic.irq_dest_cpu = if (vmm.isHhdmActive()) percpu.currentCpuId() else 0;

    if (nic.vdev.transport == .modern_pci) {
        if (nic.vdev.resetAndInitModern(VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS, hal.irq.VIRTIO_NET_VECTOR, enable_irq) == null) {
            dma.freeCoherent(nic.pkt_slab_dma);
            serial.print("[TINUX_NETDRV] Modern VirtIO 1.0 net init failed (slot {d})\n", .{nic_idx});
            return false;
        }
        const msix_vec: ?u16 = if (nic.vdev.irq_mode == .msix) 0 else null;
        nic.rx_q = nic.vdev.setupModernQueue(0, 64, msix_vec) orelse {
            dma.freeCoherent(nic.pkt_slab_dma);
            return false;
        };
        nic.tx_q = nic.vdev.setupModernQueue(1, 64, msix_vec) orelse {
            dma.freeCoherent(nic.rx_q.dma_region);
            dma.freeCoherent(nic.pkt_slab_dma);
            return false;
        };

        if (nic.vdev.device_cfg_virt != 0 and nic.vdev.device_cfg_len >= 6) {
            for (0..6) |i| {
                nic.mac_addr[i] = @as(*volatile u8, @ptrFromInt(nic.vdev.device_cfg_virt + i)).*;
            }
        }
        nic.vdev.setDriverOk();
        nic.net_hdr_len = @sizeOf(VirtioNetHdrModern);
    } else {
        if (!initLegacyIo(nic, dev)) {
            dma.freeCoherent(nic.pkt_slab_dma);
            serial.print("[TINUX_NETDRV] Legacy VirtIO-Net init failed (slot {d})\n", .{nic_idx});
            return false;
        }
    }

    nic.rx_target_prefill = @min(@as(u16, 32), @max(@as(u16, 1), nic.rx_q.vq.queue_size / 2));

    {
        const guard = nic.lock.acquire();
        defer guard.release();
        if (nic.refillRxLocked()) {
            nic.vdev.notifyQueue(0, nic.rx_q.notify_virt);
        }
    }

    nic.ready = true;

    var name_buf: [8]u8 = undefined;
    const ifname = std.fmt.bufPrint(&name_buf, "eth{d}", .{nic_idx}) catch "eth0";
    nic.netdev_idx = netdev.registerDevice(.{
        .name = ifname,
        .kind = .virtio_net,
        .mtu = netdev.DEFAULT_ETHER_MTU,
        .mac = nic.mac_addr,
        .phy_cfg = .{
            .speed_mbps = 10_000,
            .duplex = .full,
            .media = .tp,
            .autoneg = true,
            .signaling = .auto,
            .fec = .auto,
            .link_up = true,
            .max_speed_mbps = 800_000,
        },
        .link_mode = .ieee8023_mac_filter,
        .nic_slot = nic_idx,
        .tx_fn = netdevTxBridge,
    });

    if (nic_idx == 0) {
        mac_addr = nic.mac_addr;
    }

    const tname: []const u8 = if (nic.vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io";
    const mname: []const u8 = switch (nic.vdev.irq_mode) {
        .msix => "msix-vec52",
        .ioapic_intx => "ioapic-vec52",
        .polling => "polling",
    };
    serial.print("[TINUX_NETDRV] VirtIO-Net PCI device ({s}) initialized ({s}, {s}, id=0x{x}, hdr={d})\n", .{
        ifname,
        tname,
        mname,
        nic.vdev.pci_dev.device_id,
        nic.net_hdr_len,
    });
    return true;
}

pub fn init() bool {
    netdev.ensureInit();

    @atomicStore(u64, &rx_packets, 0, .seq_cst);
    @atomicStore(u64, &rx_bytes, 0, .seq_cst);
    @atomicStore(u64, &tx_packets, 0, .seq_cst);
    @atomicStore(u64, &tx_bytes, 0, .seq_cst);
    active_nic_count = 0;

    const candidate_ids = [_]u16{
        virtio_pci.VIRTIO_PCI_NET_MODERN,
        virtio_pci.VIRTIO_PCI_NET_TRANSITIONAL,
    };
    var pci_devs: [MAX_NICS]pci.PciDeviceInfo = undefined;
    const found = pci.findAllMatchingDevicesAndEnableDma(VIRTIO_VENDOR_ID, &candidate_ids, &pci_devs);
    if (found == 0) {
        serial.writeString("[TINUX_NETDRV] VirtIO-Net PCI device not found\n");
        veth.ensureInit();
        return false;
    }

    var slot: usize = 0;
    for (0..found) |i| {
        if (initSingleNic(slot, pci_devs[i])) {
            slot += 1;
        }
    }
    active_nic_count = slot;
    veth.ensureInit();
    return nics[0].ready;
}

pub fn nicCount() usize {
    return active_nic_count;
}

pub fn isReady() bool {
    return nics[0].ready;
}

pub fn isNicReady(nic_idx: usize) bool {
    if (nic_idx >= MAX_NICS) return false;
    return nics[nic_idx].ready;
}

pub fn isPollingMode() bool {
    if (!nics[0].ready) return true;
    for (0..MAX_NICS) |i| {
        if (nics[i].ready and nics[i].vdev.irq_mode == .polling) return true;
    }
    return false;
}

pub fn rxSeq() u64 {
    return nics[0].rx_seq.load(.acquire);
}

pub fn getTelemetryForNic(nic_idx: usize) NetTelemetry {
    if (nic_idx >= MAX_NICS or !nics[nic_idx].ready) return .{};
    const nic = &nics[nic_idx];
    const guard = nic.lock.acquire();
    defer guard.release();
    return .{
        .ready = nic.ready,
        .transport_str = if (nic.vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io",
        .irq_mode_str = switch (nic.vdev.irq_mode) {
            .msix => "msix-vec52",
            .ioapic_intx => "ioapic-vec52",
            .polling => "polling",
        },
        .pci_device_id = nic.vdev.pci_dev.device_id,
        .rx_queue_size = nic.rx_q.vq.queue_size,
        .tx_queue_size = nic.tx_q.vq.queue_size,
        .hdr_len = nic.net_hdr_len,
        .irq_count = @atomicLoad(u64, &nic.irq_count, .monotonic),
        .rx_packets = @atomicLoad(u64, &nic.rx_packets, .monotonic),
        .tx_packets = @atomicLoad(u64, &nic.tx_packets, .monotonic),
        .rx_bytes = @atomicLoad(u64, &nic.rx_bytes, .monotonic),
        .tx_bytes = @atomicLoad(u64, &nic.tx_bytes, .monotonic),
        .pool_stats = nic.pkt_pool.getStats(),
    };
}

pub fn getTelemetry() NetTelemetry {
    return getTelemetryForNic(0);
}

pub fn transmitFrameOnNic(nic_idx: usize, eth_frame: []const u8, meta_opt: ?phy.PhyFrameMeta) bool {
    if (nic_idx >= MAX_NICS) return false;
    const nic = &nics[nic_idx];
    if (!nic.ready or eth_frame.len == 0) return false;

    var allow_undersize = if (meta_opt) |m| m.allowsUndersize() else false;
    var has_errors = if (meta_opt) |m| m.hasErrors() else false;
    if (nic.netdev_idx) |nd_idx| {
        if (netdev.getConst(nd_idx)) |nd| {
            if ((nd.phy_mode & (phy.PHY_MODE_TX_ALLOW_UNDERSIZE | phy.PHY_MODE_TX_RAW_FCS)) != 0) {
                allow_undersize = true;
            }
            if (nd.link_mode == .raw_phy_wire) {
                allow_undersize = true;
            }
        }
    }

    const eth_len = if (allow_undersize) eth_frame.len else @max(eth_frame.len, 60);
    const total_len = nic.net_hdr_len + eth_len;
    if (total_len > pktbuf.PKT_BUF_SIZE) return false;

    var buf_idx: u16 = pktbuf.FREE_NONE;
    var spins: usize = 0;
    while (spins < 10_000) : (spins += 1) {
        const guard = nic.lock.acquire();
        nic.reclaimTxLocked();
        if (nic.tx_q.vq.num_free > 0) {
            if (nic.pkt_pool.alloc()) |allocated| {
                buf_idx = allocated;
                const raw = nic.pkt_pool.rawSlice(buf_idx);
                @memset(raw[0..nic.net_hdr_len], 0);
                @memcpy(raw[nic.net_hdr_len .. nic.net_hdr_len + eth_frame.len], eth_frame);
                if (!allow_undersize and eth_frame.len < 60) {
                    @memset(raw[nic.net_hdr_len + eth_frame.len .. total_len], 0);
                }

                const seg = virtqueue.DescSegment{
                    .phys = nic.pkt_pool.bufPhys(buf_idx),
                    .len = @intCast(total_len),
                    .device_writable = false,
                };
                if (nic.tx_q.vq.submitChain(&[_]virtqueue.DescSegment{seg})) |head| {
                    nic.tx_desc_to_buf[head] = buf_idx;
                    nic.vdev.notifyQueue(1, nic.tx_q.notify_virt);
                    guard.release();

                    _ = @atomicRmw(u64, &nic.tx_packets, .Add, 1, .monotonic);
                    _ = @atomicRmw(u64, &nic.tx_bytes, .Add, eth_frame.len, .monotonic);
                    if (nic_idx == 0) {
                        _ = @atomicRmw(u64, &tx_packets, .Add, 1, .monotonic);
                        _ = @atomicRmw(u64, &tx_bytes, .Add, eth_frame.len, .monotonic);
                    }
                    if (nic.netdev_idx) |nd_idx| {
                        if (netdev.get(nd_idx)) |nd| {
                            nd.stats.tx_packets += 1;
                            nd.stats.tx_bytes += eth_frame.len;
                            if (has_errors) {
                                nd.stats.tx_errored_frames += 1;
                            }
                        }
                    }
                    return true;
                } else {
                    _ = nic.pkt_pool.release(buf_idx);
                    buf_idx = pktbuf.FREE_NONE;
                }
            }
        }
        guard.release();
        hal.cpu.relax();
    }
    _ = &has_errors;
    return false;
}

pub fn transmitFrame(eth_frame: []const u8) bool {
    return transmitFrameOnNic(0, eth_frame, null);
}

fn drainNicAndDispatch(nic_idx: usize, from_irq: bool) void {
    const nic = &nics[nic_idx];
    if (!nic.ready) return;

    var batch: [16]u16 = @splat(pktbuf.FREE_NONE);
    var batch_len: usize = 0;

    {
        const guard = nic.lock.acquire();
        defer guard.release();

        if (from_irq) {
            if (nic.vdev.irq_mode == .ioapic_intx) {
                _ = nic.vdev.readIsr();
            }
            _ = @atomicRmw(u64, &nic.irq_count, .Add, 1, .monotonic);
        } else if (nic.vdev.irq_mode == .polling and nic.vdev.pci_dev.io_base != 0) {
            _ = nic.vdev.readIsr();
        }

        nic.reclaimTxLocked();

        while (batch_len < batch.len) {
            const elem = nic.rx_q.vq.popUsed() orelse break;
            const head_id: u16 = @truncate(elem.id);
            const buf_idx: u16 = if (head_id < virtqueue.MAX_QUEUE_SIZE) nic.rx_desc_to_buf[head_id] else pktbuf.FREE_NONE;
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                nic.rx_desc_to_buf[head_id] = pktbuf.FREE_NONE;
                nic.rx_q.vq.freeChain(head_id);
                if (nic.rx_posted > 0) nic.rx_posted -= 1;
            }
            if (buf_idx < pktbuf.PKT_POOL_CAP) {
                const total_len = @min(@as(usize, elem.len), pktbuf.PKT_BUF_SIZE);
                if (total_len > nic.net_hdr_len) {
                    const frame_len = total_len - nic.net_hdr_len;
                    _ = nic.pkt_pool.setFrameBounds(buf_idx, @intCast(nic.net_hdr_len), @intCast(frame_len));
                    batch[batch_len] = buf_idx;
                    batch_len += 1;

                    const frame = nic.pkt_pool.frameSlice(buf_idx);
                    var stat_len = frame_len;
                    if (frame_len >= 14) {
                        const ethertype = (@as(u16, frame[12]) << 8) | frame[13];
                        if (ethertype == 0x0806) {
                            stat_len = @min(frame_len, 42);
                        } else if (ethertype == 0x0800 and frame_len >= 18) {
                            const ip_tot = (@as(usize, frame[16]) << 8) | frame[17];
                            stat_len = @max(@min(frame_len, 14 + ip_tot), @min(frame_len, 60));
                        }
                    }
                    _ = @atomicRmw(u64, &nic.rx_packets, .Add, 1, .monotonic);
                    _ = @atomicRmw(u64, &nic.rx_bytes, .Add, stat_len, .monotonic);
                    if (nic_idx == 0) {
                        _ = @atomicRmw(u64, &rx_packets, .Add, 1, .monotonic);
                        _ = @atomicRmw(u64, &rx_bytes, .Add, stat_len, .monotonic);
                    }
                } else {
                    _ = nic.pkt_pool.release(buf_idx);
                }
            }
        }

        if (nic.refillRxLocked()) {
            nic.vdev.notifyQueue(0, nic.rx_q.notify_virt);
        }
    }

    if (batch_len == 0) return;

    const netstack = @import("../net/netstack.zig");
    for (0..batch_len) |i| {
        const buf_idx = batch[i];
        const frame = nic.pkt_pool.frameSlice(buf_idx);

        if (nic.netdev_idx) |nd_idx| {
            const ts_ns = phcTimestampNs();
            const fcs = crc32.computeFcs(frame);
            const meta = phy.PhyFrameMeta{
                .magic = phy.PHY_META_MAGIC,
                .flags = if (ts_ns != 0) phy.PHY_FLAG_HW_TIMESTAMP else 0,
                .fcs_wire = fcs,
                .fcs_computed = fcs,
                .wire_bit_len = @intCast(@min((frame.len + 4) * 8, std.math.maxInt(u32))),
                .hw_ts_ns = ts_ns,
            };
            netdev.deliverRxL2(nd_idx, frame, meta);
        } else if (nic_idx == 0) {
            netstack.onReceiveFrame(frame);
        }

        const guard = nic.lock.acquire();
        _ = nic.pkt_pool.release(buf_idx);
        if (nic.refillRxLocked()) {
            nic.vdev.notifyQueue(0, nic.rx_q.notify_virt);
        }
        guard.release();
    }

    _ = nic.rx_seq.fetchAdd(1, .release);
}

pub fn onIrq() void {
    for (0..MAX_NICS) |i| {
        if (nics[i].ready) {
            drainNicAndDispatch(i, true);
        }
    }
}

pub fn pollRx() void {
    for (0..MAX_NICS) |i| {
        if (nics[i].ready) {
            drainNicAndDispatch(i, false);
        }
    }
}

pub fn waitForRxActivity(since_seq: u64, timeout_ticks: u64) bool {
    if (!nics[0].ready) return false;
    if (rxSeq() != since_seq) return true;

    const entry_flags = hal.irq.saveFlags();
    defer hal.irq.restoreFlags(entry_flags);

    const start_tick = timer.getTicks();
    var spins: usize = 0;
    while (rxSeq() == since_seq) : (spins += 1) {
        if (timer.getTicks() -% start_tick >= timeout_ticks or spins >= 20_000_000) {
            pollRx();
            return rxSeq() != since_seq;
        }

        const safe_for_irq = (nics[0].vdev.irq_mode != .polling) and
            (percpu.current().lock_rank_top == 0);

        if (!safe_for_irq) {
            pollRx();
            if (rxSeq() != since_seq) return true;
            hal.cpu.relax();
        } else if (!vmm.isHhdmActive() or percpu.currentCpuId() == nics[0].irq_dest_cpu) {
            hal.irq.disable();
            if (rxSeq() != since_seq) return true;
            hal.irq.waitForInterruptDisabled();
        } else {
            hal.irq.enable();
            hal.cpu.relax();
        }
    }
    return true;
}
