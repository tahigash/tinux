// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// IRQ-driven Modern VirtIO 1.0 PCI Network Driver (MSI-X Vector 52, Zero-Copy PacketPool) & Legacy I/O fallback.

const std = @import("std");
const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const percpu = hal.percpu;
const pci = @import("pci.zig");
const virtio_pci = @import("virtio_pci.zig");
const virtqueue = @import("virtqueue.zig");
const serial = @import("serial.zig");
const timer = @import("timer.zig");
const dma = @import("../mm/dma.zig");
const vmm = @import("../mm/vmm.zig");
const spinlock = @import("../sync/spinlock.zig");
const pktbuf = @import("../net/pktbuf.zig");

pub const VIRTIO_VENDOR_ID: u16 = virtio_pci.VIRTIO_VENDOR_ID;
pub const VIRTIO_NET_DEVICE_ID: u16 = virtio_pci.VIRTIO_PCI_NET_TRANSITIONAL;

pub const VIRTIO_NET_F_MAC: u32 = 1 << 5;
pub const VIRTIO_NET_F_STATUS: u32 = 1 << 16;
pub const VIRTIO_F_ANY_LAYOUT: u32 = 1 << 27;

pub const PACKET_BUF_SIZE: usize = pktbuf.PKT_BUF_SIZE;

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

var net_lock: spinlock.IrqSpinLock = .init(.device);
var dev_ready: bool = false;
var vdev: virtio_pci.VirtioPciDevice = undefined;

var rx_q: virtio_pci.ConfiguredQueue = .{};
var tx_q: virtio_pci.ConfiguredQueue = .{};
var pkt_slab_dma: dma.DmaRegion = .{};
var pkt_pool: pktbuf.PacketPool = .{};

var rx_desc_to_buf: [virtqueue.MAX_QUEUE_SIZE]u16 = @splat(pktbuf.FREE_NONE);
var tx_desc_to_buf: [virtqueue.MAX_QUEUE_SIZE]u16 = @splat(pktbuf.FREE_NONE);

var rx_target_prefill: u16 = 0;
var rx_posted: u16 = 0;
var net_hdr_len: usize = @sizeOf(VirtioNetHdrLegacy);
var irq_dest_cpu: usize = 0;

var irq_count: u64 = 0;
var rx_seq: std.atomic.Value(u64) = .init(0);

pub var mac_addr: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
pub var rx_packets: u64 = 0;
pub var rx_bytes: u64 = 0;
pub var tx_packets: u64 = 0;
pub var tx_bytes: u64 = 0;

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

fn initLegacyIo(dev: pci.PciDeviceInfo) bool {
    const io_base = dev.io_base;
    if (io_base == 0) return false;

    io.outb(io_base + 0x12, 0x00); // Reset
    io.outb(io_base + 0x12, 0x01); // ACKNOWLEDGE
    io.outb(io_base + 0x12, 0x03); // DRIVER

    const host_features = io.inl(io_base + 0x00);
    const guest_features = host_features & (VIRTIO_NET_F_MAC | VIRTIO_F_ANY_LAYOUT);
    io.outl(io_base + 0x04, guest_features);

    for (0..6) |i| {
        mac_addr[i] = io.inb(io_base + 0x14 + @as(u16, @intCast(i)));
    }

    rx_q = setupLegacyQueue(io_base, 0) orelse return false;
    tx_q = setupLegacyQueue(io_base, 1) orelse {
        dma.freeCoherent(rx_q.dma_region);
        return false;
    };

    io.outb(io_base + 0x12, 0x07); // DRIVER_OK
    vdev.irq_mode = .polling;
    net_hdr_len = @sizeOf(VirtioNetHdrLegacy);
    return true;
}

fn refillRxLocked() bool {
    var added = false;
    while (rx_posted < rx_target_prefill and rx_q.vq.num_free > 0) {
        const buf_idx = pkt_pool.alloc() orelse break;
        const seg = virtqueue.DescSegment{
            .phys = pkt_pool.bufPhys(buf_idx),
            .len = pktbuf.PKT_BUF_SIZE,
            .device_writable = true,
        };
        const head = rx_q.vq.submitChain(&[_]virtqueue.DescSegment{seg}) orelse {
            _ = pkt_pool.release(buf_idx);
            break;
        };
        rx_desc_to_buf[head] = buf_idx;
        rx_posted += 1;
        added = true;
    }
    return added;
}

fn reclaimTxLocked() void {
    while (tx_q.vq.popUsed()) |elem| {
        const head_id: u16 = @truncate(elem.id);
        if (head_id < virtqueue.MAX_QUEUE_SIZE) {
            tx_q.vq.freeChain(head_id);
            const buf_idx = tx_desc_to_buf[head_id];
            tx_desc_to_buf[head_id] = pktbuf.FREE_NONE;
            if (buf_idx != pktbuf.FREE_NONE) {
                _ = pkt_pool.release(buf_idx);
            }
        }
    }
}

pub fn init() bool {
    const candidate_ids = [_]u16{
        virtio_pci.VIRTIO_PCI_NET_MODERN,
        virtio_pci.VIRTIO_PCI_NET_TRANSITIONAL,
    };
    const dev = pci.findMatchingDeviceAndEnableDma(VIRTIO_VENDOR_ID, &candidate_ids) orelse {
        serial.writeString("[TINUX_NETDRV] VirtIO-Net PCI device not found\n");
        return false;
    };

    const probed = virtio_pci.VirtioPciDevice.probe(dev) orelse {
        serial.writeString("[TINUX_NETDRV] VirtIO-Net PCI transport probe failed\n");
        return false;
    };
    vdev = probed;

    pkt_slab_dma = dma.allocCoherent(pktbuf.PKT_SLAB_BYTES) orelse {
        serial.writeString("[TINUX_NETDRV] Failed to allocate DMA packet pool slab\n");
        return false;
    };
    pkt_pool.initFromSlab(pkt_slab_dma.virt, pkt_slab_dma.phys);

    rx_desc_to_buf = @splat(pktbuf.FREE_NONE);
    tx_desc_to_buf = @splat(pktbuf.FREE_NONE);
    rx_posted = 0;
    @atomicStore(u64, &irq_count, 0, .seq_cst);
    @atomicStore(u64, &rx_packets, 0, .seq_cst);
    @atomicStore(u64, &rx_bytes, 0, .seq_cst);
    @atomicStore(u64, &tx_packets, 0, .seq_cst);
    @atomicStore(u64, &tx_bytes, 0, .seq_cst);
    rx_seq.store(0, .seq_cst);

    const enable_irq = hal.irq.isIoapicActive();
    irq_dest_cpu = if (vmm.isHhdmActive()) percpu.currentCpuId() else 0;

    if (vdev.transport == .modern_pci) {
        if (vdev.resetAndInitModern(VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS, hal.irq.VIRTIO_NET_VECTOR, enable_irq) == null) {
            dma.freeCoherent(pkt_slab_dma);
            serial.writeString("[TINUX_NETDRV] Modern VirtIO 1.0 net init failed\n");
            return false;
        }
        const msix_vec: ?u16 = if (vdev.irq_mode == .msix) 0 else null;
        rx_q = vdev.setupModernQueue(0, 64, msix_vec) orelse {
            dma.freeCoherent(pkt_slab_dma);
            return false;
        };
        tx_q = vdev.setupModernQueue(1, 64, msix_vec) orelse {
            dma.freeCoherent(rx_q.dma_region);
            dma.freeCoherent(pkt_slab_dma);
            return false;
        };

        if (vdev.device_cfg_virt != 0 and vdev.device_cfg_len >= 6) {
            for (0..6) |i| {
                mac_addr[i] = @as(*volatile u8, @ptrFromInt(vdev.device_cfg_virt + i)).*;
            }
        }
        vdev.setDriverOk();
        net_hdr_len = @sizeOf(VirtioNetHdrModern);
    } else {
        if (!initLegacyIo(dev)) {
            dma.freeCoherent(pkt_slab_dma);
            serial.writeString("[TINUX_NETDRV] Legacy VirtIO-Net init failed\n");
            return false;
        }
    }

    rx_target_prefill = @min(@as(u16, 32), @max(@as(u16, 1), rx_q.vq.queue_size / 2));

    {
        const guard = net_lock.acquire();
        defer guard.release();
        if (refillRxLocked()) {
            vdev.notifyQueue(0, rx_q.notify_virt);
        }
    }

    dev_ready = true;
    const tname: []const u8 = if (vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io";
    const mname: []const u8 = switch (vdev.irq_mode) {
        .msix => "msix-vec52",
        .ioapic_intx => "ioapic-vec52",
        .polling => "polling",
    };
    serial.print("[TINUX_NETDRV] VirtIO-Net PCI device (eth0) initialized ({s}, {s}, id=0x{x}, hdr={d})\n", .{
        tname,
        mname,
        vdev.pci_dev.device_id,
        net_hdr_len,
    });
    return true;
}

pub fn isReady() bool {
    return dev_ready;
}

pub fn isPollingMode() bool {
    return !dev_ready or vdev.irq_mode == .polling;
}

pub fn rxSeq() u64 {
    return rx_seq.load(.acquire);
}

pub fn getTelemetry() NetTelemetry {
    if (!dev_ready) return .{};
    const guard = net_lock.acquire();
    defer guard.release();
    return .{
        .ready = dev_ready,
        .transport_str = if (vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io",
        .irq_mode_str = switch (vdev.irq_mode) {
            .msix => "msix-vec52",
            .ioapic_intx => "ioapic-vec52",
            .polling => "polling",
        },
        .pci_device_id = vdev.pci_dev.device_id,
        .rx_queue_size = rx_q.vq.queue_size,
        .tx_queue_size = tx_q.vq.queue_size,
        .hdr_len = net_hdr_len,
        .irq_count = @atomicLoad(u64, &irq_count, .monotonic),
        .rx_packets = @atomicLoad(u64, &rx_packets, .monotonic),
        .tx_packets = @atomicLoad(u64, &tx_packets, .monotonic),
        .rx_bytes = @atomicLoad(u64, &rx_bytes, .monotonic),
        .tx_bytes = @atomicLoad(u64, &tx_bytes, .monotonic),
        .pool_stats = pkt_pool.getStats(),
    };
}

pub fn transmitFrame(eth_frame: []const u8) bool {
    if (!dev_ready or eth_frame.len == 0) return false;

    const eth_len = @max(eth_frame.len, 60);
    const total_len = net_hdr_len + eth_len;
    if (total_len > pktbuf.PKT_BUF_SIZE) return false;

    var buf_idx: u16 = pktbuf.FREE_NONE;
    var spins: usize = 0;
    while (spins < 10_000) : (spins += 1) {
        const guard = net_lock.acquire();
        reclaimTxLocked();
        if (tx_q.vq.num_free > 0) {
            if (pkt_pool.alloc()) |allocated| {
                buf_idx = allocated;
                const raw = pkt_pool.rawSlice(buf_idx);
                @memset(raw[0..net_hdr_len], 0);
                @memcpy(raw[net_hdr_len .. net_hdr_len + eth_frame.len], eth_frame);
                if (eth_frame.len < 60) {
                    @memset(raw[net_hdr_len + eth_frame.len .. total_len], 0);
                }

                const seg = virtqueue.DescSegment{
                    .phys = pkt_pool.bufPhys(buf_idx),
                    .len = @intCast(total_len),
                    .device_writable = false,
                };
                if (tx_q.vq.submitChain(&[_]virtqueue.DescSegment{seg})) |head| {
                    tx_desc_to_buf[head] = buf_idx;
                    vdev.notifyQueue(1, tx_q.notify_virt);
                    guard.release();

                    _ = @atomicRmw(u64, &tx_packets, .Add, 1, .monotonic);
                    _ = @atomicRmw(u64, &tx_bytes, .Add, eth_frame.len, .monotonic);
                    return true;
                } else {
                    _ = pkt_pool.release(buf_idx);
                    buf_idx = pktbuf.FREE_NONE;
                }
            }
        }
        guard.release();
        hal.cpu.relax();
    }
    return false;
}

fn drainAndDispatch(from_irq: bool) void {
    if (!dev_ready) return;

    var batch: [16]u16 = @splat(pktbuf.FREE_NONE);
    var batch_len: usize = 0;

    {
        const guard = net_lock.acquire();
        defer guard.release();

        if (from_irq) {
            if (vdev.irq_mode == .ioapic_intx) {
                _ = vdev.readIsr();
            }
            _ = @atomicRmw(u64, &irq_count, .Add, 1, .monotonic);
        } else if (vdev.irq_mode == .polling and vdev.pci_dev.io_base != 0) {
            _ = vdev.readIsr();
        }

        reclaimTxLocked();

        while (batch_len < batch.len) {
            const elem = rx_q.vq.popUsed() orelse break;
            const head_id: u16 = @truncate(elem.id);
            const buf_idx: u16 = if (head_id < virtqueue.MAX_QUEUE_SIZE) rx_desc_to_buf[head_id] else pktbuf.FREE_NONE;
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                rx_desc_to_buf[head_id] = pktbuf.FREE_NONE;
                rx_q.vq.freeChain(head_id);
                if (rx_posted > 0) rx_posted -= 1;
            }
            if (buf_idx < pktbuf.PKT_POOL_CAP) {
                const total_len = @min(@as(usize, elem.len), pktbuf.PKT_BUF_SIZE);
                if (total_len > net_hdr_len) {
                    const frame_len = total_len - net_hdr_len;
                    _ = pkt_pool.setFrameBounds(buf_idx, @intCast(net_hdr_len), @intCast(frame_len));
                    batch[batch_len] = buf_idx;
                    batch_len += 1;

                    const frame = pkt_pool.frameSlice(buf_idx);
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
                    _ = @atomicRmw(u64, &rx_packets, .Add, 1, .monotonic);
                    _ = @atomicRmw(u64, &rx_bytes, .Add, stat_len, .monotonic);
                } else {
                    _ = pkt_pool.release(buf_idx);
                }
            }
        }

        if (refillRxLocked()) {
            vdev.notifyQueue(0, rx_q.notify_virt);
        }
    }

    if (batch_len == 0) return;

    const netstack = @import("../net/netstack.zig");
    for (0..batch_len) |i| {
        const buf_idx = batch[i];
        netstack.onReceiveFrame(pkt_pool.frameSlice(buf_idx));

        const guard = net_lock.acquire();
        _ = pkt_pool.release(buf_idx);
        if (refillRxLocked()) {
            vdev.notifyQueue(0, rx_q.notify_virt);
        }
        guard.release();
    }

    _ = rx_seq.fetchAdd(1, .release);
}

pub fn onIrq() void {
    drainAndDispatch(true);
}

pub fn pollRx() void {
    drainAndDispatch(false);
}

pub fn waitForRxActivity(since_seq: u64, timeout_ticks: u64) bool {
    if (!dev_ready) return false;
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

        const safe_for_irq = !isPollingMode() and
            (percpu.current().lock_rank_top == 0);

        if (!safe_for_irq) {
            pollRx();
            if (rxSeq() != since_seq) return true;
            hal.cpu.relax();
        } else if (!vmm.isHhdmActive() or percpu.currentCpuId() == irq_dest_cpu) {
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
