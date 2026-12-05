// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Modern VirtIO 1.0 PCI transport capability discovery, common config & queue setup (VirtIO 1.2 Sec 4.1).

const std = @import("std");
const pci = @import("pci.zig");
const dma = @import("../mm/dma.zig");
const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const vmm = @import("../mm/vmm.zig");
const virtqueue = @import("virtqueue.zig");

pub const VIRTIO_VENDOR_ID: u16 = 0x1AF4;
pub const VIRTIO_PCI_NET_TRANSITIONAL: u16 = 0x1000;
pub const VIRTIO_PCI_BLK_TRANSITIONAL: u16 = 0x1001;
pub const VIRTIO_PCI_NET_MODERN: u16 = 0x1041;
pub const VIRTIO_PCI_BLK_MODERN: u16 = 0x1042;
pub const VIRTIO_PCI_CONSOLE_MODERN: u16 = 0x1043;
pub const VIRTIO_PCI_FS_MODERN: u16 = 0x105A;

pub const VIRTIO_PCI_CAP_COMMON_CFG: u8 = 1;
pub const VIRTIO_PCI_CAP_NOTIFY_CFG: u8 = 2;
pub const VIRTIO_PCI_CAP_ISR_CFG: u8 = 3;
pub const VIRTIO_PCI_CAP_DEVICE_CFG: u8 = 4;
pub const VIRTIO_PCI_CAP_PCI_CFG: u8 = 5;

pub const VIRTIO_STATUS_ACKNOWLEDGE: u8 = 1;
pub const VIRTIO_STATUS_DRIVER: u8 = 2;
pub const VIRTIO_STATUS_DRIVER_OK: u8 = 4;
pub const VIRTIO_STATUS_FEATURES_OK: u8 = 8;
pub const VIRTIO_STATUS_DEVICE_NEEDS_RESET: u8 = 64;
pub const VIRTIO_STATUS_FAILED: u8 = 128;

pub const VIRTIO_F_VERSION_1_HI_BIT: u32 = 1 << 0; // Bit 32 overall (feature select word 1)
pub const VIRTIO_MSI_NO_VECTOR: u16 = 0xFFFF;

pub const VirtioPciCommonCfg = extern struct {
    device_feature_select: u32,
    device_feature: u32,
    driver_feature_select: u32,
    driver_feature: u32,
    config_msix_vector: u16,
    num_queues: u16,
    device_status: u8,
    config_generation: u8,
    queue_select: u16,
    queue_size: u16,
    queue_msix_vector: u16,
    queue_enable: u16,
    queue_notify_off: u16,
    queue_desc_lo: u32,
    queue_desc_hi: u32,
    queue_driver_lo: u32,
    queue_driver_hi: u32,
    queue_device_lo: u32,
    queue_device_hi: u32,

    comptime {
        std.debug.assert(@sizeOf(VirtioPciCommonCfg) == 56);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "device_status") == 20);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_select") == 22);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_enable") == 28);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_desc_lo") == 32);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_device_hi") == 52);
    }
};

pub const TransportKind = enum {
    modern_pci,
    legacy_io,
};

pub const IrqMode = enum {
    polling,
    ioapic_intx,
    msix,
};

pub const ConfiguredQueue = struct {
    vq: virtqueue.VirtqueueState = .{},
    dma_region: dma.DmaRegion = .{},
    notify_virt: usize = 0,
    queue_index: u16 = 0,
};

pub const VirtioPciDevice = struct {
    pci_dev: pci.PciDeviceInfo,
    transport: TransportKind = .legacy_io,
    irq_mode: IrqMode = .polling,
    irq_vector: u8 = 0,
    mapped_bars: [6]usize = @splat(0),
    bar_sizes: [6]usize = @splat(0),
    common_cfg: ?*volatile VirtioPciCommonCfg = null,
    notify_base: usize = 0,
    notify_off_multiplier: u32 = 0,
    isr_virt: usize = 0,
    device_cfg_virt: usize = 0,
    device_cfg_len: usize = 0,
    msix: ?pci.MsixInfo = null,

    fn mapCapWindow(self: *VirtioPciDevice, bar_idx: u8, offset: u32, length: u32) ?usize {
        if (bar_idx >= 6) return null;
        if (self.mapped_bars[bar_idx] == 0) {
            const bar = pci.readBar(self.pci_dev.bus, self.pci_dev.slot, self.pci_dev.func, bar_idx);
            if ((bar.kind != .mmio32 and bar.kind != .mmio64) or bar.base == 0) return null;
            const req_end = @as(u64, offset) + @max(@as(u64, length), 1);
            const raw_span = @max(bar.size, req_end);
            const map_span: usize = @intCast(@min(raw_span, 4 * 1024 * 1024));
            const virt = vmm.mapMmioRange(bar.base, map_span) orelse return null;
            self.mapped_bars[bar_idx] = virt;
            self.bar_sizes[bar_idx] = map_span;
        }
        const need_end = @as(usize, offset) + @as(usize, length);
        if (need_end > self.bar_sizes[bar_idx]) return null;
        return self.mapped_bars[bar_idx] + @as(usize, offset);
    }

    pub fn probe(dev: pci.PciDeviceInfo) ?VirtioPciDevice {
        var vdev = VirtioPciDevice{ .pci_dev = dev };
        var has_common = false;
        var has_notify = false;

        var cap_opt = pci.findCapability(dev, pci.PCI_CAP_ID_VENDOR, null);
        var cap_hops: usize = 0;
        while (cap_opt) |cap_off| : (cap_hops += 1) {
            if (cap_hops >= pci.MAX_CAP_HOPS) break;
            const cap_len = pci.readConfig8(dev.bus, dev.slot, dev.func, cap_off + 2);
            if (cap_len >= 16) {
                const cfg_type = pci.readConfig8(dev.bus, dev.slot, dev.func, cap_off + 3);
                const bar_idx = pci.readConfig8(dev.bus, dev.slot, dev.func, cap_off + 4);
                const offset = pci.readConfig32(dev.bus, dev.slot, dev.func, cap_off + 8);
                const length = pci.readConfig32(dev.bus, dev.slot, dev.func, cap_off + 12);

                switch (cfg_type) {
                    VIRTIO_PCI_CAP_COMMON_CFG => {
                        if (length >= @sizeOf(VirtioPciCommonCfg)) {
                            if (vdev.mapCapWindow(bar_idx, offset, length)) |virt| {
                                vdev.common_cfg = @as(*volatile VirtioPciCommonCfg, @ptrFromInt(virt));
                                has_common = true;
                            }
                        }
                    },
                    VIRTIO_PCI_CAP_NOTIFY_CFG => {
                        if (cap_len >= 20) {
                            if (vdev.mapCapWindow(bar_idx, offset, @max(length, 4))) |virt| {
                                vdev.notify_base = virt;
                                vdev.notify_off_multiplier = pci.readConfig32(dev.bus, dev.slot, dev.func, cap_off + 16);
                                has_notify = true;
                            }
                        }
                    },
                    VIRTIO_PCI_CAP_ISR_CFG => {
                        if (vdev.mapCapWindow(bar_idx, offset, @max(length, 1))) |virt| {
                            vdev.isr_virt = virt;
                        }
                    },
                    VIRTIO_PCI_CAP_DEVICE_CFG => {
                        if (vdev.mapCapWindow(bar_idx, offset, @max(length, 4))) |virt| {
                            vdev.device_cfg_virt = virt;
                            vdev.device_cfg_len = @intCast(length);
                        }
                    },
                    else => {},
                }
            }
            cap_opt = pci.findCapability(dev, pci.PCI_CAP_ID_VENDOR, cap_off);
        }

        if (has_common and has_notify) {
            vdev.transport = .modern_pci;
            return vdev;
        }
        if (dev.io_base != 0) {
            vdev.transport = .legacy_io;
            return vdev;
        }
        return null;
    }

    pub fn resetAndInitModern(
        self: *VirtioPciDevice,
        desired_features_lo: u32,
        irq_vector: u8,
        enable_irq: bool,
    ) ?u64 {
        const cfg = self.common_cfg orelse return null;

        // 1. Reset and wait for status == 0 (VirtIO 1.2 Sec 4.1.4.3)
        cfg.device_status = 0;
        dma.fullBarrier();
        var reset_spins: usize = 0;
        while (cfg.device_status != 0 and reset_spins < 1_000_000) : (reset_spins += 1) {
            hal.cpu.relax();
        }
        if (cfg.device_status != 0) return null;

        // 2-3. Set ACKNOWLEDGE | DRIVER
        cfg.device_status = VIRTIO_STATUS_ACKNOWLEDGE;
        dma.fullBarrier();
        cfg.device_status = VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER;
        dma.fullBarrier();

        // 4. Negotiate 64-bit features including mandatory VIRTIO_F_VERSION_1 (bit 32)
        cfg.device_feature_select = 0;
        dma.fullBarrier();
        const host_lo = cfg.device_feature;

        cfg.device_feature_select = 1;
        dma.fullBarrier();
        const host_hi = cfg.device_feature;
        if ((host_hi & VIRTIO_F_VERSION_1_HI_BIT) == 0) {
            cfg.device_status = VIRTIO_STATUS_FAILED;
            return null;
        }

        const guest_lo = host_lo & desired_features_lo;
        const guest_hi: u32 = VIRTIO_F_VERSION_1_HI_BIT;

        cfg.driver_feature_select = 0;
        dma.fullBarrier();
        cfg.driver_feature = guest_lo;
        dma.fullBarrier();

        cfg.driver_feature_select = 1;
        dma.fullBarrier();
        cfg.driver_feature = guest_hi;
        dma.fullBarrier();

        // 5. Set FEATURES_OK and verify hardware accepted
        cfg.device_status = VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER | VIRTIO_STATUS_FEATURES_OK;
        dma.fullBarrier();
        if ((cfg.device_status & VIRTIO_STATUS_FEATURES_OK) == 0) {
            cfg.device_status = VIRTIO_STATUS_FAILED;
            return null;
        }

        // 6. Configure interrupt delivery when IOAPIC/LAPIC is active
        self.irq_vector = irq_vector;
        self.irq_mode = .polling;
        cfg.config_msix_vector = VIRTIO_MSI_NO_VECTOR;
        if (enable_irq and hal.irq.isIoapicActive()) {
            if (pci.initMsix(self.pci_dev)) |msix| {
                const dest_apic = hal.irq.currentIrqTargetId();
                if (pci.programMsixEntry(&msix, 0, dest_apic, irq_vector)) {
                    self.msix = msix;
                    self.irq_mode = .msix;
                }
            }
            if (self.irq_mode != .msix and self.pci_dev.irq_line < 24) {
                const dest_apic = hal.irq.currentIrqTargetId();
                hal.irq.routeLevelLowIrq(self.pci_dev.irq_line, irq_vector, dest_apic, false);
                self.irq_mode = .ioapic_intx;
            }
        }

        return (@as(u64, guest_hi) << 32) | @as(u64, guest_lo);
    }

    pub fn setupModernQueue(
        self: *VirtioPciDevice,
        q_idx: u16,
        max_qsize: u16,
        msix_entry: ?u16,
    ) ?ConfiguredQueue {
        const cfg = self.common_cfg orelse return null;

        cfg.queue_select = q_idx;
        dma.fullBarrier();
        const hw_qsize = cfg.queue_size;
        if (hw_qsize == 0) return null;

        const chosen_size = @min(hw_qsize, @min(max_qsize, @as(u16, virtqueue.MAX_QUEUE_SIZE)));
        cfg.queue_size = chosen_size;

        const layout = virtqueue.computeSplitRingLayout(chosen_size, 4);
        const region = dma.allocCoherent(layout.total_bytes) orelse return null;
        const vq = virtqueue.VirtqueueState.initFromMemory(chosen_size, region.virt, region.phys, layout);

        // Mandatory 32-bit _lo/_hi writes per VirtIO 1.2 Sec 4.1.3.1
        cfg.queue_desc_lo = @truncate(vq.desc_phys);
        cfg.queue_desc_hi = @truncate(vq.desc_phys >> 32);
        cfg.queue_driver_lo = @truncate(vq.avail_phys);
        cfg.queue_driver_hi = @truncate(vq.avail_phys >> 32);
        cfg.queue_device_lo = @truncate(vq.used_phys);
        cfg.queue_device_hi = @truncate(vq.used_phys >> 32);

        if (self.irq_mode == .msix) {
            const vec = msix_entry orelse VIRTIO_MSI_NO_VECTOR;
            cfg.queue_msix_vector = vec;
            dma.fullBarrier();
            if (msix_entry != null and cfg.queue_msix_vector == VIRTIO_MSI_NO_VECTOR) {
                dma.freeCoherent(region);
                return null;
            }
        } else {
            cfg.queue_msix_vector = VIRTIO_MSI_NO_VECTOR;
        }

        const notify_off = cfg.queue_notify_off;
        const notify_virt = self.notify_base + @as(usize, notify_off) * @as(usize, self.notify_off_multiplier);

        dma.fullBarrier();
        cfg.queue_enable = 1;
        dma.fullBarrier();

        return .{
            .vq = vq,
            .dma_region = region,
            .notify_virt = notify_virt,
            .queue_index = q_idx,
        };
    }

    pub fn setDriverOk(self: *const VirtioPciDevice) void {
        if (self.common_cfg) |cfg| {
            cfg.device_status = VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER | VIRTIO_STATUS_FEATURES_OK | VIRTIO_STATUS_DRIVER_OK;
            dma.fullBarrier();
        }
    }

    pub fn notifyQueue(self: *const VirtioPciDevice, q_idx: u16, notify_virt: usize) void {
        if (self.transport == .modern_pci) {
            @as(*volatile u16, @ptrFromInt(notify_virt)).* = q_idx;
        } else {
            io.outw(self.pci_dev.io_base + 0x10, q_idx);
        }
    }

    pub fn readIsr(self: *const VirtioPciDevice) u8 {
        if (self.transport == .modern_pci and self.isr_virt != 0) {
            return @as(*volatile u8, @ptrFromInt(self.isr_virt)).*;
        }
        if (self.pci_dev.io_base != 0) {
            return io.inb(self.pci_dev.io_base + 0x13);
        }
        return 0;
    }

    pub fn readDeviceConfigU64Atomic(self: *const VirtioPciDevice, offset: usize) u64 {
        const cfg = self.common_cfg orelse return 0;
        if (self.device_cfg_virt == 0 or offset + 8 > self.device_cfg_len) return 0;

        var spins: usize = 0;
        while (spins < 1024) : (spins += 1) {
            const gen1 = cfg.config_generation;
            dma.readBarrier();
            const lo = @as(*volatile u32, @ptrFromInt(self.device_cfg_virt + offset)).*;
            const hi = @as(*volatile u32, @ptrFromInt(self.device_cfg_virt + offset + 4)).*;
            dma.readBarrier();
            const gen2 = cfg.config_generation;
            if (gen1 == gen2) {
                return (@as(u64, hi) << 32) | @as(u64, lo);
            }
        }
        return 0;
    }
};
