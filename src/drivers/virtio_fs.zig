// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Modern VirtIO 1.0 PCI VirtIO-FS driver (native 0x105A & 0x1043 FUSE-over-serial bridge) with MSI-X Vector 53.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;
const pci = @import("pci.zig");
const virtio_pci = @import("virtio_pci.zig");
const virtqueue = @import("virtqueue.zig");
const serial = @import("serial.zig");
const timer = @import("timer.zig");
const dma = @import("../mm/dma.zig");
const vmm = @import("../mm/vmm.zig");
const spinlock = @import("../sync/spinlock.zig");
const fuse = @import("../fs/fuse.zig");

pub const VirtioFsConfig = extern struct {
    tag: [36]u8 = @splat(0),
    num_request_queues: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtioFsConfig) == 40);
        std.debug.assert(@offsetOf(VirtioFsConfig, "num_request_queues") == 36);
    }
};

pub const DriverMode = enum {
    none,
    native_fs,
    serial_bridge,
};

pub const VirtioFsDrvTelemetry = struct {
    ready: bool = false,
    mode_str: []const u8 = "none",
    irq_mode_str: []const u8 = "none",
    pci_device_id: u16 = 0,
    tag_buf: [36]u8 = @splat(0),
    tag_len: usize = 0,
    irq_count: u64 = 0,
    tx_packets: u64 = 0,
    rx_packets: u64 = 0,
};

const MAX_IO_DMA_BYTES: usize = 32768;
const RX_SLOT_BYTES: usize = 4096;
const NUM_RX_SLOTS: usize = MAX_IO_DMA_BYTES / RX_SLOT_BYTES;

var drv_lock: spinlock.IrqSpinLock = .init(.device);
var dev_ready: bool = false;
var drv_mode: DriverMode = .none;
var vdev: virtio_pci.VirtioPciDevice = undefined;

var q0: virtio_pci.ConfiguredQueue = .{}; // hiprio (native) or receiveq (serial bridge)
var q1: virtio_pci.ConfiguredQueue = .{}; // requestq (native) or transmitq (serial bridge)

var tx_dma: dma.DmaRegion = .{};
var rx_dma: dma.DmaRegion = .{};

var desc_to_rx_slot: [virtqueue.MAX_QUEUE_SIZE]u8 = @splat(0xFF);
var active_tx_head: u16 = 0xFFFF;
var req_resp_len: u32 = 0;

var tx_done: std.atomic.Value(bool) = .init(false);
var req_done: std.atomic.Value(bool) = .init(false);
var rx_seq: std.atomic.Value(u64) = .init(0);

var rx_accum: [MAX_IO_DMA_BYTES]u8 = @splat(0);
var rx_accum_len: usize = 0;

var tag_buf: [36]u8 = @splat(0);
var tag_len: usize = 0;
var irq_dest_cpu: usize = 0;

var irq_count: u64 = 0;
var tx_packets: u64 = 0;
var rx_packets: u64 = 0;

fn setTag(src: []const u8) void {
    const n = @min(src.len, tag_buf.len);
    if (n > 0) @memcpy(tag_buf[0..n], src[0..n]);
    tag_len = n;
}

fn postRxSlotLocked(slot_idx: usize) bool {
    const seg = virtqueue.DescSegment{
        .phys = rx_dma.physAt(slot_idx * RX_SLOT_BYTES),
        .len = RX_SLOT_BYTES,
        .device_writable = true,
    };
    const head = q0.vq.submitChain(&[_]virtqueue.DescSegment{seg}) orelse return false;
    desc_to_rx_slot[head] = @intCast(slot_idx);
    return true;
}

pub fn init() bool {
    var mode: DriverMode = .none;
    var dev_opt = pci.findMatchingDeviceAndEnableDma(
        virtio_pci.VIRTIO_VENDOR_ID,
        &[_]u16{virtio_pci.VIRTIO_PCI_FS_MODERN},
    );
    if (dev_opt != null) {
        mode = .native_fs;
    } else {
        dev_opt = pci.findMatchingDeviceAndEnableDma(
            virtio_pci.VIRTIO_VENDOR_ID,
            &[_]u16{virtio_pci.VIRTIO_PCI_CONSOLE_MODERN},
        );
        if (dev_opt != null) {
            mode = .serial_bridge;
        }
    }

    const dev = dev_opt orelse return false;
    const probed = virtio_pci.VirtioPciDevice.probe(dev) orelse return false;
    if (probed.transport != .modern_pci) return false;
    vdev = probed;

    tx_dma = dma.allocCoherent(MAX_IO_DMA_BYTES) orelse return false;
    rx_dma = dma.allocCoherent(MAX_IO_DMA_BYTES) orelse {
        dma.freeCoherent(tx_dma);
        return false;
    };

    desc_to_rx_slot = @splat(0xFF);
    rx_accum_len = 0;
    @atomicStore(u64, &irq_count, 0, .seq_cst);
    @atomicStore(u64, &tx_packets, 0, .seq_cst);
    @atomicStore(u64, &rx_packets, 0, .seq_cst);
    rx_seq.store(0, .seq_cst);

    const enable_irq = hal.irq.isIoapicActive();
    irq_dest_cpu = if (vmm.isHhdmActive()) percpu.currentCpuId() else 0;

    if (vdev.resetAndInitModern(0, hal.irq.VIRTIO_FS_VECTOR, enable_irq) == null) {
        dma.freeCoherent(rx_dma);
        dma.freeCoherent(tx_dma);
        return false;
    }

    const msix_vec: ?u16 = if (vdev.irq_mode == .msix) 0 else null;
    q0 = vdev.setupModernQueue(0, 64, msix_vec) orelse {
        dma.freeCoherent(rx_dma);
        dma.freeCoherent(tx_dma);
        return false;
    };
    q1 = vdev.setupModernQueue(1, 64, msix_vec) orelse {
        dma.freeCoherent(q0.dma_region);
        dma.freeCoherent(rx_dma);
        dma.freeCoherent(tx_dma);
        return false;
    };

    if (mode == .native_fs) {
        if (vdev.device_cfg_virt != 0 and vdev.device_cfg_len >= 36) {
            var raw_tag: [36]u8 = @splat(0);
            for (0..36) |i| {
                raw_tag[i] = @as(*volatile u8, @ptrFromInt(vdev.device_cfg_virt + i)).*;
            }
            const end_i = std.mem.findScalar(u8, &raw_tag, 0) orelse 36;
            setTag(raw_tag[0..end_i]);
        } else {
            setTag("tinux_host");
        }
    } else {
        setTag("tinux_host");
    }

    vdev.setDriverOk();
    drv_mode = mode;
    dev_ready = true;

    if (mode == .serial_bridge) {
        const guard = drv_lock.acquire();
        defer guard.release();
        for (0..NUM_RX_SLOTS) |slot_idx| {
            _ = postRxSlotLocked(slot_idx);
        }
        vdev.notifyQueue(0, q0.notify_virt);
    }

    const mode_str: []const u8 = if (mode == .native_fs) "native-virtiofs" else "virtio-serial-fuse";
    const irq_str: []const u8 = switch (vdev.irq_mode) {
        .msix => "msix-vec53",
        .ioapic_intx => "ioapic-vec53",
        .polling => "polling",
    };
    serial.print("[TINUX_VFS_DRV] VirtIO-FS PCI device initialized ({s}, {s}, id=0x{x}, tag={s})\n", .{
        mode_str,
        irq_str,
        vdev.pci_dev.device_id,
        tag_buf[0..tag_len],
    });
    return true;
}

fn drainLocked() void {
    if (drv_mode == .native_fs) {
        while (q1.vq.popUsed()) |elem| {
            const head_id: u16 = @truncate(elem.id);
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                q1.vq.freeChain(head_id);
            }
            req_resp_len = elem.len;
            req_done.store(true, .release);
            _ = @atomicRmw(u64, &rx_packets, .Add, 1, .monotonic);
        }
        return;
    }

    if (drv_mode == .serial_bridge) {
        while (q1.vq.popUsed()) |elem| {
            const head_id: u16 = @truncate(elem.id);
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                q1.vq.freeChain(head_id);
            }
            if (head_id == active_tx_head) {
                active_tx_head = 0xFFFF;
                tx_done.store(true, .release);
            }
        }

        var reposted = false;
        while (q0.vq.popUsed()) |elem| {
            const head_id: u16 = @truncate(elem.id);
            const slot_idx: usize = if (head_id < virtqueue.MAX_QUEUE_SIZE) desc_to_rx_slot[head_id] else 0xFF;
            if (head_id < virtqueue.MAX_QUEUE_SIZE) {
                desc_to_rx_slot[head_id] = 0xFF;
                q0.vq.freeChain(head_id);
            }
            if (slot_idx < NUM_RX_SLOTS) {
                const rx_n = @min(@as(usize, elem.len), RX_SLOT_BYTES);
                if (rx_n > 0 and rx_accum_len + rx_n <= rx_accum.len) {
                    const src_ptr = @as([*]const u8, @ptrFromInt(rx_dma.virt + slot_idx * RX_SLOT_BYTES));
                    @memcpy(rx_accum[rx_accum_len .. rx_accum_len + rx_n], src_ptr[0..rx_n]);
                    rx_accum_len += rx_n;
                    _ = @atomicRmw(u64, &rx_packets, .Add, 1, .monotonic);
                }
                if (postRxSlotLocked(slot_idx)) {
                    reposted = true;
                }
            }
        }
        if (reposted) {
            vdev.notifyQueue(0, q0.notify_virt);
            _ = rx_seq.fetchAdd(1, .release);
        }
    }
}

pub fn onIrq() void {
    if (!dev_ready) return;
    const guard = drv_lock.acquire();
    defer guard.release();
    if (vdev.irq_mode == .ioapic_intx) {
        _ = vdev.readIsr();
    }
    _ = @atomicRmw(u64, &irq_count, .Add, 1, .monotonic);
    drainLocked();
}

fn waitUntilFlag(flag: *std.atomic.Value(bool)) bool {
    const entry_flags = hal.irq.saveFlags();
    defer hal.irq.restoreFlags(entry_flags);

    const start_tick = timer.getTicks();
    var spins: usize = 0;
    while (!flag.load(.acquire)) : (spins += 1) {
        if (timer.getTicks() -% start_tick >= 500 or spins >= 50_000_000) {
            const guard = drv_lock.acquire();
            defer guard.release();
            drainLocked();
            return flag.load(.acquire);
        }

        const safe_for_irq = (vdev.irq_mode != .polling) and
            (percpu.current().lock_rank_top < @intFromEnum(spinlock.LockRank.device));

        if (!safe_for_irq) {
            {
                const guard = drv_lock.acquire();
                defer guard.release();
                drainLocked();
            }
            if (flag.load(.acquire)) break;
            hal.cpu.relax();
        } else if (percpu.currentCpuId() == irq_dest_cpu) {
            hal.irq.disable();
            if (flag.load(.acquire)) break;
            hal.irq.waitForInterruptDisabled();
        } else {
            hal.irq.pollInterruptDisabled();
        }
    }
    return true;
}

fn waitForRxSeqChange(prev_seq: u64) bool {
    const entry_flags = hal.irq.saveFlags();
    defer hal.irq.restoreFlags(entry_flags);

    const start_tick = timer.getTicks();
    var spins: usize = 0;
    while (rx_seq.load(.acquire) == prev_seq) : (spins += 1) {
        if (timer.getTicks() -% start_tick >= 500 or spins >= 50_000_000) {
            const guard = drv_lock.acquire();
            defer guard.release();
            drainLocked();
            return rx_seq.load(.acquire) != prev_seq;
        }

        const safe_for_irq = (vdev.irq_mode != .polling) and
            (percpu.current().lock_rank_top < @intFromEnum(spinlock.LockRank.device));

        if (!safe_for_irq) {
            {
                const guard = drv_lock.acquire();
                defer guard.release();
                drainLocked();
            }
            if (rx_seq.load(.acquire) != prev_seq) break;
            hal.cpu.relax();
        } else if (percpu.currentCpuId() == irq_dest_cpu) {
            hal.irq.disable();
            if (rx_seq.load(.acquire) != prev_seq) break;
            hal.irq.waitForInterruptDisabled();
        } else {
            hal.irq.pollInterruptDisabled();
        }
    }
    return true;
}

fn transactNative(req: []const u8, resp_buf: []u8) Errno!usize {
    const max_in = @min(resp_buf.len, rx_dma.bytes);
    if (req.len > tx_dma.bytes or max_in < @sizeOf(fuse.FuseOutHeader)) return Errno.E2BIG;

    @memcpy(tx_dma.slice()[0..req.len], req);
    @memset(rx_dma.slice()[0..@min(64, max_in)], 0);

    {
        const guard = drv_lock.acquire();
        defer guard.release();
        req_resp_len = 0;
        req_done.store(false, .release);

        const segs = [_]virtqueue.DescSegment{
            .{ .phys = tx_dma.phys, .len = @intCast(req.len), .device_writable = false },
            .{ .phys = rx_dma.phys, .len = @intCast(max_in), .device_writable = true },
        };
        _ = q1.vq.submitChain(&segs) orelse return Errno.EBUSY;
        vdev.notifyQueue(1, q1.notify_virt);
        _ = @atomicRmw(u64, &tx_packets, .Add, 1, .monotonic);
    }

    if (!waitUntilFlag(&req_done)) return Errno.EIO;

    const n = @min(@as(usize, req_resp_len), max_in);
    @memcpy(resp_buf[0..n], rx_dma.slice()[0..n]);
    return n;
}

fn transactSerialBridge(req: []const u8, resp_buf: []u8) Errno!usize {
    if (req.len > tx_dma.bytes or resp_buf.len < @sizeOf(fuse.FuseOutHeader)) return Errno.E2BIG;
    @memcpy(tx_dma.slice()[0..req.len], req);

    {
        const guard = drv_lock.acquire();
        defer guard.release();
        tx_done.store(false, .release);

        const seg = virtqueue.DescSegment{
            .phys = tx_dma.phys,
            .len = @intCast(req.len),
            .device_writable = false,
        };
        const head = q1.vq.submitChain(&[_]virtqueue.DescSegment{seg}) orelse return Errno.EBUSY;
        active_tx_head = head;
        vdev.notifyQueue(1, q1.notify_virt);
        _ = @atomicRmw(u64, &tx_packets, .Add, 1, .monotonic);
    }

    if (!waitUntilFlag(&tx_done)) return Errno.EIO;

    // Wait for complete self-framed FUSE response frame
    while (true) {
        var obs_seq: u64 = 0;
        {
            const guard = drv_lock.acquire();
            defer guard.release();
            drainLocked();
            if (rx_accum_len >= @sizeOf(fuse.FuseOutHeader)) {
                const frame_len = std.mem.readInt(u32, rx_accum[0..4], .little);
                if (frame_len < @sizeOf(fuse.FuseOutHeader) or frame_len > rx_accum.len) {
                    rx_accum_len = 0;
                    return Errno.EIO;
                }
                if (rx_accum_len >= frame_len) {
                    const flen: usize = @intCast(frame_len);
                    const copy_n = @min(flen, resp_buf.len);
                    @memcpy(resp_buf[0..copy_n], rx_accum[0..copy_n]);
                    const rem = rx_accum_len - flen;
                    if (rem > 0) {
                        std.mem.copyForwards(u8, rx_accum[0..rem], rx_accum[flen..rx_accum_len]);
                    }
                    rx_accum_len = rem;
                    return if (flen > resp_buf.len) Errno.EIO else flen;
                }
            }
            obs_seq = rx_seq.load(.acquire);
        }
        if (!waitForRxSeqChange(obs_seq)) return Errno.EIO;
    }
}

pub fn isReady() bool {
    return dev_ready;
}

fn transportTransact(_: *anyopaque, req: []const u8, resp_buf: []u8) Errno!usize {
    if (!dev_ready) return Errno.ENODEV;
    return switch (drv_mode) {
        .native_fs => transactNative(req, resp_buf),
        .serial_bridge => transactSerialBridge(req, resp_buf),
        .none => Errno.ENODEV,
    };
}

fn transportTag(_: *const anyopaque) []const u8 {
    return tag_buf[0..tag_len];
}

fn transportMaxPayload(_: *const anyopaque) usize {
    return MAX_IO_DMA_BYTES;
}

var drv_dummy: u8 = 0;
const DRV_TRANSPORT: fuse.FuseTransport = .{
    .ctx = @ptrCast(&drv_dummy),
    .transact = transportTransact,
    .getTag = transportTag,
    .maxPayload = transportMaxPayload,
};

pub fn transport() fuse.FuseTransport {
    return DRV_TRANSPORT;
}

pub fn getTelemetry() VirtioFsDrvTelemetry {
    var tel = VirtioFsDrvTelemetry{
        .ready = dev_ready,
        .mode_str = switch (drv_mode) {
            .native_fs => "native-virtiofs",
            .serial_bridge => "virtio-serial-fuse",
            .none => "none",
        },
        .irq_mode_str = if (!dev_ready) "none" else switch (vdev.irq_mode) {
            .msix => "msix-vec53",
            .ioapic_intx => "ioapic-vec53",
            .polling => "polling",
        },
        .pci_device_id = if (dev_ready) vdev.pci_dev.device_id else 0,
        .tag_len = tag_len,
        .irq_count = @atomicLoad(u64, &irq_count, .monotonic),
        .tx_packets = @atomicLoad(u64, &tx_packets, .monotonic),
        .rx_packets = @atomicLoad(u64, &rx_packets, .monotonic),
    };
    if (tag_len > 0) @memcpy(tel.tag_buf[0..tag_len], tag_buf[0..tag_len]);
    return tel;
}
