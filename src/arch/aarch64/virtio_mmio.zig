// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet OASIS VirtIO 1.2 MMIO Block Driver for QEMU virt (0x0A00_0000).

const std = @import("std");
const builtin = @import("builtin");
const mmu = @import("mmu.zig");

pub const VIRTIO_MMIO_BASE: usize = 0x0A00_0000;
pub const VIRTIO_MMIO_STRIDE: usize = 0x0200;
pub const MAX_SLOTS: usize = 32;
pub const VIRTIO_MMIO_IRQ_BASE: u32 = 48; // GIC SPI 16 (32 + 16)

pub const VIRTIO_MAGIC: u32 = 0x7472_6976; // "virt" little-endian
pub const VIRTIO_VERSION_MODERN: u32 = 2;
pub const VIRTIO_DEV_BLK: u32 = 2;

pub const REG_MAGIC_VALUE: usize = 0x000;
pub const REG_VERSION: usize = 0x004;
pub const REG_DEVICE_ID: usize = 0x008;
pub const REG_VENDOR_ID: usize = 0x00C;
pub const REG_DEVICE_FEATURES: usize = 0x010;
pub const REG_DEVICE_FEATURES_SEL: usize = 0x014;
pub const REG_DRIVER_FEATURES: usize = 0x020;
pub const REG_DRIVER_FEATURES_SEL: usize = 0x024;
pub const REG_QUEUE_SEL: usize = 0x030;
pub const REG_QUEUE_NUM_MAX: usize = 0x034;
pub const REG_QUEUE_NUM: usize = 0x038;
pub const REG_QUEUE_READY: usize = 0x044;
pub const REG_QUEUE_NOTIFY: usize = 0x050;
pub const REG_INTERRUPT_STATUS: usize = 0x060;
pub const REG_INTERRUPT_ACK: usize = 0x064;
pub const REG_STATUS: usize = 0x070;
pub const REG_QUEUE_DESC_LOW: usize = 0x080;
pub const REG_QUEUE_DESC_HIGH: usize = 0x084;
pub const REG_QUEUE_DRIVER_LOW: usize = 0x090;
pub const REG_QUEUE_DRIVER_HIGH: usize = 0x094;
pub const REG_QUEUE_DEVICE_LOW: usize = 0x0A0;
pub const REG_QUEUE_DEVICE_HIGH: usize = 0x0A4;
pub const REG_CONFIG_BASE: usize = 0x100;

pub const STATUS_ACK: u32 = 1;
pub const STATUS_DRIVER: u32 = 2;
pub const STATUS_DRIVER_OK: u32 = 4;
pub const STATUS_FEATURES_OK: u32 = 8;

pub const VRING_DESC_F_NEXT: u16 = 1;
pub const VRING_DESC_F_WRITE: u16 = 2;

pub const VIRTIO_BLK_T_IN: u32 = 0;
pub const VIRTIO_BLK_T_OUT: u32 = 1;

pub const QUEUE_SIZE: u16 = 16;

pub const VirtqDesc = extern struct {
    addr: u64 = 0,
    len: u32 = 0,
    flags: u16 = 0,
    next: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtqDesc) == 16);
    }
};

pub const VirtqAvail = extern struct {
    flags: u16 = 0,
    idx: u16 = 0,
    ring: [QUEUE_SIZE]u16 = @splat(0),
    used_event: u16 = 0,
};

pub const VirtqUsedElem = extern struct {
    id: u32 = 0,
    len: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtqUsedElem) == 8);
    }
};

pub const VirtqUsed = extern struct {
    flags: u16 = 0,
    idx: u16 = 0,
    ring: [QUEUE_SIZE]VirtqUsedElem = @splat(.{}),
    avail_event: u16 = 0,
};

pub const VirtioBlkReq = extern struct {
    req_type: u32 = 0,
    reserved: u32 = 0,
    sector: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(VirtioBlkReq) == 16);
    }
};

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

pub inline fn slotBase(slot_idx: usize) usize {
    return VIRTIO_MMIO_BASE + slot_idx * VIRTIO_MMIO_STRIDE;
}

pub inline fn slotIrq(slot_idx: usize) u32 {
    return VIRTIO_MMIO_IRQ_BASE + @as(u32, @intCast(slot_idx));
}

pub inline fn isValidVirtioBlkHeader(magic: u32, version: u32, device_id: u32) bool {
    return magic == VIRTIO_MAGIC and version == VIRTIO_VERSION_MODERN and device_id == VIRTIO_DEV_BLK;
}

inline fn dmbSy() void {
    if (comptime is_a64_freestanding) {
        asm volatile ("dmb sy" ::: .{ .memory = true });
    }
}

inline fn regRead(base: usize, off: usize) u32 {
    if (comptime is_a64_freestanding) {
        return @as(*const volatile u32, @ptrFromInt(base + off)).*;
    }
    return 0;
}

inline fn regWrite(base: usize, off: usize, val: u32) void {
    if (comptime is_a64_freestanding) {
        @as(*volatile u32, @ptrFromInt(base + off)).* = val;
    }
}

var dev_ready: bool = false;
var dev_base: usize = 0;
var dev_slot: usize = 0;
var dev_irq: u32 = 0;
var capacity_sectors: u64 = 0;

var desc_pa: usize = 0;
var avail_pa: usize = 0;
var used_pa: usize = 0;
var req_buf_pa: usize = 0;
var last_used_idx: u16 = 0;

pub fn isReady() bool {
    return dev_ready;
}

pub fn getSlot() usize {
    return dev_slot;
}

pub fn getIrq() u32 {
    return dev_irq;
}

pub fn getCapacitySectors() u64 {
    return capacity_sectors;
}

pub fn init() bool {
    if (comptime !is_a64_freestanding) return false;
    dev_ready = false;

    var found_slot: ?usize = null;
    for (0..MAX_SLOTS) |slot| {
        const b = slotBase(slot);
        const magic = regRead(b, REG_MAGIC_VALUE);
        const ver = regRead(b, REG_VERSION);
        const dev_id = regRead(b, REG_DEVICE_ID);
        if (isValidVirtioBlkHeader(magic, ver, dev_id)) {
            found_slot = slot;
            break;
        }
    }

    const slot = found_slot orelse return false;
    const base = slotBase(slot);

    // 1. Reset device
    regWrite(base, REG_STATUS, 0);
    dmbSy();

    // 2. ACKNOWLEDGE + DRIVER
    regWrite(base, REG_STATUS, STATUS_ACK | STATUS_DRIVER);

    // 3. Negotiate minimal features (keep defaults + VERSION_1 bit 32)
    regWrite(base, REG_DEVICE_FEATURES_SEL, 0);
    _ = regRead(base, REG_DEVICE_FEATURES);
    regWrite(base, REG_DEVICE_FEATURES_SEL, 1);
    const feat_hi = regRead(base, REG_DEVICE_FEATURES);
    regWrite(base, REG_DRIVER_FEATURES_SEL, 0);
    regWrite(base, REG_DRIVER_FEATURES, 0);
    regWrite(base, REG_DRIVER_FEATURES_SEL, 1);
    regWrite(base, REG_DRIVER_FEATURES, feat_hi & 1); // VIRTIO_F_VERSION_1

    regWrite(base, REG_STATUS, STATUS_ACK | STATUS_DRIVER | STATUS_FEATURES_OK);
    if ((regRead(base, REG_STATUS) & STATUS_FEATURES_OK) == 0) {
        return false;
    }

    // 4. Configure Queue 0
    regWrite(base, REG_QUEUE_SEL, 0);
    const max_q = regRead(base, REG_QUEUE_NUM_MAX);
    if (max_q < QUEUE_SIZE) return false;
    regWrite(base, REG_QUEUE_NUM, QUEUE_SIZE);

    const ring_page = mmu.allocZeroedPage() orelse return false;
    const io_page = mmu.allocZeroedPage() orelse return false;

    // Partition ring_page cleanly into aligned desc (+0), avail (+512), used (+1024)
    desc_pa = ring_page;
    avail_pa = ring_page + 512;
    used_pa = ring_page + 1024;
    req_buf_pa = io_page; // +0: VirtioBlkReq (16B), +512: 512B sector data, +1024: status u8
    last_used_idx = 0;

    regWrite(base, REG_QUEUE_DESC_LOW, @truncate(desc_pa));
    regWrite(base, REG_QUEUE_DESC_HIGH, @truncate(desc_pa >> 32));
    regWrite(base, REG_QUEUE_DRIVER_LOW, @truncate(avail_pa));
    regWrite(base, REG_QUEUE_DRIVER_HIGH, @truncate(avail_pa >> 32));
    regWrite(base, REG_QUEUE_DEVICE_LOW, @truncate(used_pa));
    regWrite(base, REG_QUEUE_DEVICE_HIGH, @truncate(used_pa >> 32));
    regWrite(base, REG_QUEUE_READY, 1);

    // 5. DRIVER_OK
    regWrite(base, REG_STATUS, STATUS_ACK | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK);
    dmbSy();

    const cap_lo: u64 = regRead(base, REG_CONFIG_BASE);
    const cap_hi: u64 = regRead(base, REG_CONFIG_BASE + 4);
    capacity_sectors = cap_lo | (cap_hi << 32);
    dev_base = base;
    dev_slot = slot;
    dev_irq = slotIrq(slot);
    dev_ready = true;
    return true;
}

fn transactSector(sector: u64, buf: *[512]u8, is_write: bool) bool {
    if (!dev_ready or comptime !is_a64_freestanding) return false;

    const descs = @as([*]volatile VirtqDesc, @ptrFromInt(mmu.physToVirt(desc_pa)));
    const avail = @as(*volatile VirtqAvail, @ptrFromInt(mmu.physToVirt(avail_pa)));
    const used = @as(*volatile VirtqUsed, @ptrFromInt(mmu.physToVirt(used_pa)));

    const req = @as(*volatile VirtioBlkReq, @ptrFromInt(mmu.physToVirt(req_buf_pa)));
    const data_virt = @as([*]u8, @ptrFromInt(mmu.physToVirt(req_buf_pa + 512)))[0..512];
    const status_virt = @as(*volatile u8, @ptrFromInt(mmu.physToVirt(req_buf_pa + 1024)));

    req.req_type = if (is_write) VIRTIO_BLK_T_OUT else VIRTIO_BLK_T_IN;
    req.reserved = 0;
    req.sector = sector;
    if (is_write) {
        @memcpy(data_virt, buf);
    } else {
        @memset(data_virt, 0);
    }
    status_virt.* = 0xFF;

    // 3-descriptor chain: 0 (hdr dev-RO) -> 1 (512B data) -> 2 (1B status dev-WO)
    descs[0] = .{
        .addr = @intCast(req_buf_pa),
        .len = @sizeOf(VirtioBlkReq),
        .flags = VRING_DESC_F_NEXT,
        .next = 1,
    };
    descs[1] = .{
        .addr = @intCast(req_buf_pa + 512),
        .len = 512,
        .flags = VRING_DESC_F_NEXT | (if (is_write) @as(u16, 0) else VRING_DESC_F_WRITE),
        .next = 2,
    };
    descs[2] = .{
        .addr = @intCast(req_buf_pa + 1024),
        .len = 1,
        .flags = VRING_DESC_F_WRITE,
        .next = 0,
    };

    const slot = avail.idx % QUEUE_SIZE;
    avail.ring[slot] = 0;
    dmbSy();
    avail.idx +%= 1;
    dmbSy();

    regWrite(dev_base, REG_QUEUE_NOTIFY, 0);

    var spins: usize = 0;
    while (used.idx == last_used_idx and spins < 50_000_000) : (spins += 1) {
        asm volatile ("yield");
        dmbSy();
    }
    if (used.idx == last_used_idx) return false;
    last_used_idx +%= 1;

    const ist = regRead(dev_base, REG_INTERRUPT_STATUS);
    if (ist != 0) regWrite(dev_base, REG_INTERRUPT_ACK, ist);

    if (status_virt.* != 0) return false;
    if (!is_write) {
        @memcpy(buf, data_virt);
    }
    return true;
}

pub fn readSector(sector: u64, out_buf: *[512]u8) bool {
    return transactSector(sector, out_buf, false);
}

pub fn writeSector(sector: u64, in_buf: *const [512]u8) bool {
    var tmp: [512]u8 = in_buf.*;
    return transactSector(sector, &tmp, true);
}
