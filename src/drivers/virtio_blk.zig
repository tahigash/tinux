// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// IRQ-driven Modern VirtIO 1.0 PCI Block Driver with MSI-X, multi-sector scatter-gather & polling fallback.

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

pub const VIRTIO_VENDOR_ID: u16 = virtio_pci.VIRTIO_VENDOR_ID;
pub const VIRTIO_BLK_DEVICE_ID: u16 = virtio_pci.VIRTIO_PCI_BLK_TRANSITIONAL;
pub const SECTOR_SIZE: usize = 512;

pub const VRING_DESC_F_NEXT: u16 = virtqueue.VRING_DESC_F_NEXT;
pub const VRING_DESC_F_WRITE: u16 = virtqueue.VRING_DESC_F_WRITE;

pub const VIRTIO_BLK_T_IN: u32 = 0;
pub const VIRTIO_BLK_T_OUT: u32 = 1;
pub const VIRTIO_BLK_T_FLUSH: u32 = 4;
pub const VIRTIO_BLK_F_FLUSH: u32 = 1 << 9;

pub const MAX_INFLIGHT: usize = 16;
pub const MAX_MULTI_SECTORS: usize = 128; // 64 KiB max chunk per request
pub const SMALL_BOUNCE_SIZE: usize = 4096;

pub const VirtqDesc = virtqueue.VirtqDesc;

pub const VirtioBlkReqHeader = extern struct {
    req_type: u32,
    reserved: u32 = 0,
    sector: u64,

    comptime {
        std.debug.assert(@sizeOf(VirtioBlkReqHeader) == 16);
        std.debug.assert(@offsetOf(VirtioBlkReqHeader, "sector") == 8);
    }
};

pub const BlkTelemetry = struct {
    ready: bool = false,
    transport_str: []const u8 = "none",
    irq_mode_str: []const u8 = "none",
    pci_device_id: u16 = 0,
    queue_size: u16 = 0,
    capacity_sectors: u64 = 0,
    irq_count: u64 = 0,
    requests_completed: u64 = 0,
    sectors_read: u64 = 0,
    sectors_written: u64 = 0,
};

const RequestSlot = struct {
    in_use: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    status: u8 = 0xFF,
    head_desc_id: u16 = 0xFFFF,
};

var blk_lock: spinlock.IrqSpinLock = .init(.device);
var dev_ready: bool = false;
var vdev: virtio_pci.VirtioPciDevice = undefined;
var vq: virtqueue.VirtqueueState = .{};
var vq_dma: dma.DmaRegion = .{};
var notify_virt: usize = 0;

var hdr_pool_dma: dma.DmaRegion = .{};

var slots: [MAX_INFLIGHT]RequestSlot = @splat(.{});
var desc_to_slot: [virtqueue.MAX_QUEUE_SIZE]u8 = @splat(0xFF);

var total_sectors: u64 = 0;
var supports_flush: bool = false;
var irq_dest_cpu: usize = 0;

var irq_count: u64 = 0;
var requests_completed: u64 = 0;
var sectors_read_count: u64 = 0;
var sectors_written_count: u64 = 0;

inline fn slotHeaderPtr(slot_idx: usize) *VirtioBlkReqHeader {
    return @as(*VirtioBlkReqHeader, @ptrFromInt(hdr_pool_dma.virt + slot_idx * 64));
}

inline fn slotHeaderPhys(slot_idx: usize) u64 {
    return hdr_pool_dma.physAt(slot_idx * 64);
}

inline fn slotStatusPtr(slot_idx: usize) *volatile u8 {
    return @as(*volatile u8, @ptrFromInt(hdr_pool_dma.virt + slot_idx * 64 + 32));
}

inline fn slotStatusPhys(slot_idx: usize) u64 {
    return hdr_pool_dma.physAt(slot_idx * 64 + 32);
}

fn initLegacyIo(pdev: pci.PciDeviceInfo) bool {
    const io_base = pdev.io_base;
    if (io_base == 0) return false;

    io.outb(io_base + 0x12, 0x00); // Reset
    io.outb(io_base + 0x12, 0x01); // ACKNOWLEDGE
    io.outb(io_base + 0x12, 0x03); // DRIVER

    const host_features = io.inl(io_base + 0x00);
    const guest_features = host_features & VIRTIO_BLK_F_FLUSH;
    supports_flush = (guest_features & VIRTIO_BLK_F_FLUSH) != 0;
    io.outl(io_base + 0x04, guest_features);

    io.outw(io_base + 0x0E, 0);
    const qsize = io.inw(io_base + 0x0C);
    if (qsize < 3) return false;

    const chosen_qsize: u16 = @min(qsize, @as(u16, virtqueue.MAX_QUEUE_SIZE));
    const layout = virtqueue.computeSplitRingLayout(chosen_qsize, 4096);
    vq_dma = dma.allocCoherent(layout.total_bytes) orelse return false;
    vq = virtqueue.VirtqueueState.initFromMemory(chosen_qsize, vq_dma.virt, vq_dma.phys, layout);

    io.outl(io_base + 0x08, @as(u32, @intCast(vq_dma.phys >> 12)));

    const cap_lo = io.inl(io_base + 0x14);
    const cap_hi = io.inl(io_base + 0x18);
    total_sectors = (@as(u64, cap_hi) << 32) | @as(u64, cap_lo);

    io.outb(io_base + 0x12, 0x07); // DRIVER_OK
    vdev.irq_mode = .polling;
    return true;
}

pub fn init() bool {
    const candidate_ids = [_]u16{
        virtio_pci.VIRTIO_PCI_BLK_MODERN,
        virtio_pci.VIRTIO_PCI_BLK_TRANSITIONAL,
    };
    const dev = pci.findMatchingDeviceAndEnableDma(VIRTIO_VENDOR_ID, &candidate_ids) orelse {
        serial.writeString("[TINUX_BLK] VirtIO-Block PCI device not found\n");
        return false;
    };

    vdev = virtio_pci.VirtioPciDevice.probe(dev) orelse {
        serial.writeString("[TINUX_BLK] VirtIO-Block PCI transport probe failed\n");
        return false;
    };

    hdr_pool_dma = dma.allocCoherent(MAX_INFLIGHT * 64) orelse {
        serial.writeString("[TINUX_BLK] Failed to allocate header DMA pool\n");
        return false;
    };

    for (&slots) |*s| {
        s.* = .{};
    }
    desc_to_slot = @splat(0xFF);
    @atomicStore(u64, &irq_count, 0, .seq_cst);
    @atomicStore(u64, &requests_completed, 0, .seq_cst);
    @atomicStore(u64, &sectors_read_count, 0, .seq_cst);
    @atomicStore(u64, &sectors_written_count, 0, .seq_cst);

    const enable_irq = hal.irq.isIoapicActive();
    irq_dest_cpu = if (vmm.isHhdmActive()) percpu.currentCpuId() else 0;

    if (vdev.transport == .modern_pci) {
        const neg = vdev.resetAndInitModern(VIRTIO_BLK_F_FLUSH, hal.irq.VIRTIO_BLK_VECTOR, enable_irq) orelse {
            serial.writeString("[TINUX_BLK] Modern VirtIO 1.0 init failed\n");
            return false;
        };
        supports_flush = (neg & VIRTIO_BLK_F_FLUSH) != 0;

        const msix_vec: ?u16 = if (vdev.irq_mode == .msix) 0 else null;
        const cq = vdev.setupModernQueue(0, 256, msix_vec) orelse {
            serial.writeString("[TINUX_BLK] Modern VirtIO 1.0 queue 0 setup failed\n");
            return false;
        };
        vq = cq.vq;
        vq_dma = cq.dma_region;
        notify_virt = cq.notify_virt;
        total_sectors = vdev.readDeviceConfigU64Atomic(0);
        vdev.setDriverOk();
    } else {
        if (!initLegacyIo(dev)) {
            serial.writeString("[TINUX_BLK] Legacy VirtIO-Block init failed\n");
            return false;
        }
    }

    dev_ready = true;
    const tname: []const u8 = if (vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io";
    const mname: []const u8 = switch (vdev.irq_mode) {
        .msix => "msix-vec51",
        .ioapic_intx => "ioapic-intx-vec51",
        .polling => "polling",
    };
    serial.print("[TINUX_BLK] VirtIO-Block PCI device (/dev/vda) initialized ({s}, {s}, id=0x{x}, sectors={d})\n", .{
        tname,
        mname,
        vdev.pci_dev.device_id,
        total_sectors,
    });
    return true;
}

pub fn isReady() bool {
    return dev_ready;
}

pub fn getCapacityBytes() usize {
    return @as(usize, @intCast(total_sectors)) * SECTOR_SIZE;
}

fn drainUsedLocked() void {
    while (vq.popUsed()) |elem| {
        const head_id: u16 = @truncate(elem.id);
        if (head_id < virtqueue.MAX_QUEUE_SIZE) {
            const slot_idx = desc_to_slot[head_id];
            desc_to_slot[head_id] = 0xFF;
            vq.freeChain(head_id);
            if (slot_idx < MAX_INFLIGHT) {
                const st_val = slotStatusPtr(slot_idx).*;
                slots[slot_idx].status = st_val;
                slots[slot_idx].done.store(true, .release);
                _ = @atomicRmw(u64, &requests_completed, .Add, 1, .monotonic);
            }
        }
    }
}

pub fn onIrq() void {
    if (!dev_ready) return;
    const guard = blk_lock.acquire();
    defer guard.release();
    if (vdev.irq_mode == .ioapic_intx) {
        _ = vdev.readIsr();
    }
    _ = @atomicRmw(u64, &irq_count, .Add, 1, .monotonic);
    drainUsedLocked();
}

fn waitForSlot(slot_idx: usize) bool {
    const entry_flags = hal.irq.saveFlags();
    defer hal.irq.restoreFlags(entry_flags);

    const start_tick = timer.getTicks();
    var spins: usize = 0;
    while (!slots[slot_idx].done.load(.acquire)) : (spins += 1) {
        if (timer.getTicks() -% start_tick >= 500 or spins >= 50_000_000) {
            const guard = blk_lock.acquire();
            defer guard.release();
            drainUsedLocked();
            if (slots[slot_idx].done.load(.acquire)) break;
            serial.writeString("[TINUX_BLK] Error: request timeout\n");
            return false;
        }

        const safe_for_irq = (vdev.irq_mode != .polling) and
            (percpu.current().lock_rank_top < @intFromEnum(spinlock.LockRank.device));

        if (!safe_for_irq) {
            {
                const guard = blk_lock.acquire();
                defer guard.release();
                drainUsedLocked();
            }
            if (slots[slot_idx].done.load(.acquire)) break;
            hal.cpu.relax();
        } else if (percpu.currentCpuId() == irq_dest_cpu) {
            // Re-check with IF=0 before atomic sti;hlt;cli so Vector 51 cannot be lost
            hal.irq.disable();
            if (slots[slot_idx].done.load(.acquire)) break;
            hal.irq.waitForInterruptDisabled();
        } else {
            // Peer CPUs spin cleanly while remaining preemptible by Vector 50/48
            hal.irq.pollInterruptDisabled();
        }
    }
    return true;
}

fn submitAndWait(
    req_type: u32,
    sector: u64,
    dma_data_phys: u64,
    data_len: usize,
    is_write: bool,
) bool {
    const needed_data_segs: usize = if (data_len == 0)
        0
    else
        (data_len + vmm.PAGE_SIZE - 1) / vmm.PAGE_SIZE;
    const needed_descs: usize = 2 + needed_data_segs;

    var slot_opt: ?usize = null;
    var alloc_spins: usize = 0;
    const start_tick = timer.getTicks();

    while (slot_opt == null) : (alloc_spins += 1) {
        {
            const guard = blk_lock.acquire();
            defer guard.release();
            if (vdev.irq_mode == .polling) {
                drainUsedLocked();
            }
            if (vq.num_free >= needed_descs) {
                for (&slots, 0..) |*s, i| {
                    if (!s.in_use) {
                        s.in_use = true;
                        s.done.store(false, .release);
                        s.status = 0xFF;
                        s.head_desc_id = 0xFFFF;
                        slot_opt = i;
                        break;
                    }
                }
            }
        }
        if (slot_opt != null) break;
        if (timer.getTicks() -% start_tick >= 500 or alloc_spins >= 20_000_000) {
            return false;
        }
        hal.cpu.relax();
    }

    const slot_idx = slot_opt.?;

    // Populate slot request header & status byte in DMA pool
    const hdr = slotHeaderPtr(slot_idx);
    hdr.req_type = req_type;
    hdr.reserved = 0;
    hdr.sector = sector;
    slotStatusPtr(slot_idx).* = 0xFF;

    var segs: [20]virtqueue.DescSegment = undefined;
    segs[0] = .{
        .phys = slotHeaderPhys(slot_idx),
        .len = @sizeOf(VirtioBlkReqHeader),
        .device_writable = false,
    };

    var seg_count: usize = 1;
    var rem = data_len;
    var off: usize = 0;
    while (rem > 0 and seg_count + 1 < segs.len) {
        const chunk = @min(rem, vmm.PAGE_SIZE);
        segs[seg_count] = .{
            .phys = dma_data_phys + @as(u64, @intCast(off)),
            .len = @intCast(chunk),
            .device_writable = !is_write,
        };
        seg_count += 1;
        off += chunk;
        rem -= chunk;
    }

    segs[seg_count] = .{
        .phys = slotStatusPhys(slot_idx),
        .len = 1,
        .device_writable = true,
    };
    seg_count += 1;

    var submitted = false;
    {
        const guard = blk_lock.acquire();
        defer guard.release();
        if (vq.submitChain(segs[0..seg_count])) |head_id| {
            slots[slot_idx].head_desc_id = head_id;
            desc_to_slot[head_id] = @intCast(slot_idx);
            vdev.notifyQueue(0, notify_virt);
            submitted = true;
        }
    }

    if (!submitted) {
        const guard = blk_lock.acquire();
        defer guard.release();
        slots[slot_idx].in_use = false;
        return false;
    }

    const ok = waitForSlot(slot_idx);

    var final_status: u8 = 0xFF;
    {
        const guard = blk_lock.acquire();
        defer guard.release();
        if (!ok and slots[slot_idx].head_desc_id < virtqueue.MAX_QUEUE_SIZE) {
            const hid = slots[slot_idx].head_desc_id;
            if (desc_to_slot[hid] == slot_idx) {
                desc_to_slot[hid] = 0xFF;
                vq.freeChain(hid);
            }
        }
        final_status = slots[slot_idx].status;
        slots[slot_idx] = .{};
    }

    return ok and (final_status == 0);
}

fn doSectorTransfer(start_sector: u64, buf: []u8, is_write: bool) bool {
    if (!dev_ready or buf.len == 0 or (buf.len % SECTOR_SIZE) != 0) return false;
    const sec_cnt = buf.len / SECTOR_SIZE;
    if (start_sector >= total_sectors or sec_cnt > total_sectors - start_sector) return false;

    const max_chunk_sectors = @min(MAX_MULTI_SECTORS, (@max(vq.queue_size / 2, 3) -| 2) * (vmm.PAGE_SIZE / SECTOR_SIZE));
    const chunk_cap_sectors = @max(max_chunk_sectors, 1);

    var done_sectors: usize = 0;
    while (done_sectors < sec_cnt) {
        const this_sectors = @min(sec_cnt - done_sectors, chunk_cap_sectors);
        const byte_off = done_sectors * SECTOR_SIZE;
        const byte_len = this_sectors * SECTOR_SIZE;

        const region = dma.allocCoherent(byte_len) orelse return false;
        defer dma.freeCoherent(region);
        if (is_write) {
            @memcpy(region.slice(), buf[byte_off .. byte_off + byte_len]);
        }
        const req_type: u32 = if (is_write) VIRTIO_BLK_T_OUT else VIRTIO_BLK_T_IN;
        if (!submitAndWait(req_type, start_sector + done_sectors, region.phys, byte_len, is_write)) {
            return false;
        }
        if (!is_write) {
            @memcpy(buf[byte_off .. byte_off + byte_len], region.sliceConst());
        }

        if (is_write) {
            _ = @atomicRmw(u64, &sectors_written_count, .Add, @as(u64, @intCast(this_sectors)), .monotonic);
        } else {
            _ = @atomicRmw(u64, &sectors_read_count, .Add, @as(u64, @intCast(this_sectors)), .monotonic);
        }
        done_sectors += this_sectors;
    }

    return true;
}

pub fn readSectors(start_sector: u64, dst: []u8) bool {
    return doSectorTransfer(start_sector, dst, false);
}

pub fn writeSectors(start_sector: u64, src: []const u8) bool {
    return doSectorTransfer(start_sector, @constCast(src), true);
}

pub fn flush() bool {
    if (!dev_ready) return false;
    if (!supports_flush) return true;
    return submitAndWait(VIRTIO_BLK_T_FLUSH, 0, 0, 0, false);
}

pub fn rwSector(sector: u64, buf: *[SECTOR_SIZE]u8, is_write: bool) bool {
    return doSectorTransfer(sector, buf[0..SECTOR_SIZE], is_write);
}

pub fn readBytes(offset: usize, dst: []u8) usize {
    if (!dev_ready or dst.len == 0) return 0;
    const cap = getCapacityBytes();
    if (offset >= cap) return 0;

    const count = @min(dst.len, cap - offset);
    var transferred: usize = 0;

    // 1. Unaligned leading partial sector
    if ((offset % SECTOR_SIZE) != 0 or count < SECTOR_SIZE) {
        const sector = offset / SECTOR_SIZE;
        const sec_off = offset % SECTOR_SIZE;
        const chunk = @min(SECTOR_SIZE - sec_off, count);
        var tmp: [SECTOR_SIZE]u8 = undefined;
        if (!rwSector(sector, &tmp, false)) return 0;
        @memcpy(dst[0..chunk], tmp[sec_off .. sec_off + chunk]);
        transferred += chunk;
    }

    // 2. Sector-aligned multi-sector bulk middle run
    while (transferred + SECTOR_SIZE <= count) {
        const cur_off = offset + transferred;
        const avail_sectors = (count - transferred) / SECTOR_SIZE;
        const batch_sectors = @min(avail_sectors, MAX_MULTI_SECTORS);
        const batch_bytes = batch_sectors * SECTOR_SIZE;
        if (!readSectors(@intCast(cur_off / SECTOR_SIZE), dst[transferred .. transferred + batch_bytes])) {
            return transferred;
        }
        transferred += batch_bytes;
    }

    // 3. Trailing partial sector
    if (transferred < count) {
        const cur_off = offset + transferred;
        const chunk = count - transferred;
        var tmp: [SECTOR_SIZE]u8 = undefined;
        if (!rwSector(@intCast(cur_off / SECTOR_SIZE), &tmp, false)) return transferred;
        @memcpy(dst[transferred .. transferred + chunk], tmp[0..chunk]);
        transferred += chunk;
    }

    return transferred;
}

pub fn writeBytes(offset: usize, src: []const u8) usize {
    if (!dev_ready or src.len == 0) return 0;
    const cap = getCapacityBytes();
    if (offset >= cap) return 0;

    const count = @min(src.len, cap - offset);
    var transferred: usize = 0;

    // 1. Unaligned leading partial sector (read-modify-write)
    if ((offset % SECTOR_SIZE) != 0 or count < SECTOR_SIZE) {
        const sector = offset / SECTOR_SIZE;
        const sec_off = offset % SECTOR_SIZE;
        const chunk = @min(SECTOR_SIZE - sec_off, count);
        var tmp: [SECTOR_SIZE]u8 = undefined;
        if (!rwSector(sector, &tmp, false)) return 0;
        @memcpy(tmp[sec_off .. sec_off + chunk], src[0..chunk]);
        if (!rwSector(sector, &tmp, true)) return 0;
        transferred += chunk;
    }

    // 2. Sector-aligned multi-sector bulk middle run
    while (transferred + SECTOR_SIZE <= count) {
        const cur_off = offset + transferred;
        const avail_sectors = (count - transferred) / SECTOR_SIZE;
        const batch_sectors = @min(avail_sectors, MAX_MULTI_SECTORS);
        const batch_bytes = batch_sectors * SECTOR_SIZE;
        if (!writeSectors(@intCast(cur_off / SECTOR_SIZE), src[transferred .. transferred + batch_bytes])) {
            return transferred;
        }
        transferred += batch_bytes;
    }

    // 3. Trailing partial sector (read-modify-write)
    if (transferred < count) {
        const cur_off = offset + transferred;
        const chunk = count - transferred;
        var tmp: [SECTOR_SIZE]u8 = undefined;
        if (!rwSector(@intCast(cur_off / SECTOR_SIZE), &tmp, false)) return transferred;
        @memcpy(tmp[0..chunk], src[transferred .. transferred + chunk]);
        if (!rwSector(@intCast(cur_off / SECTOR_SIZE), &tmp, true)) return transferred;
        transferred += chunk;
    }

    return transferred;
}

pub fn getTelemetry() BlkTelemetry {
    if (!dev_ready) return .{};
    const tstr: []const u8 = if (vdev.transport == .modern_pci) "virtio-1.0-modern" else "virtio-legacy-io";
    const mstr: []const u8 = switch (vdev.irq_mode) {
        .msix => "msix-vec51",
        .ioapic_intx => "ioapic-intx-vec51",
        .polling => "polling",
    };
    return .{
        .ready = true,
        .transport_str = tstr,
        .irq_mode_str = mstr,
        .pci_device_id = vdev.pci_dev.device_id,
        .queue_size = vq.queue_size,
        .capacity_sectors = total_sectors,
        .irq_count = @atomicLoad(u64, &irq_count, .monotonic),
        .requests_completed = @atomicLoad(u64, &requests_completed, .monotonic),
        .sectors_read = @atomicLoad(u64, &sectors_read_count, .monotonic),
        .sectors_written = @atomicLoad(u64, &sectors_written_count, .monotonic),
    };
}
