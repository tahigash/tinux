// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// PCI configuration space access, 64-bit BAR probing, capabilities & MSI-X programming.

const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const vmm = @import("../mm/vmm.zig");
const dma = @import("../mm/dma.zig");

pub const CONFIG_ADDRESS: u16 = 0x0CF8;
pub const CONFIG_DATA: u16 = 0x0CFC;

pub const PCI_CAP_ID_MSI: u8 = 0x05;
pub const PCI_CAP_ID_VENDOR: u8 = 0x09;
pub const PCI_CAP_ID_MSIX: u8 = 0x11;

pub const PCI_CMD_IO: u32 = 1 << 0;
pub const PCI_CMD_MEMORY: u32 = 1 << 1;
pub const PCI_CMD_BUS_MASTER: u32 = 1 << 2;
pub const PCI_CMD_INTX_DISABLE: u32 = 1 << 10;

pub const MAX_CAP_HOPS: usize = 48;

pub const PciDeviceInfo = struct {
    bus: u8,
    slot: u8,
    func: u8,
    vendor_id: u16,
    device_id: u16,
    io_base: u16,
    irq_line: u8,
};

pub const PciBarKind = enum {
    none,
    io,
    mmio32,
    mmio64,
};

pub const PciBar = struct {
    index: u8 = 0,
    kind: PciBarKind = .none,
    base: u64 = 0,
    size: u64 = 0,
};

pub const MsixInfo = struct {
    cap_off: u8 = 0,
    table_size: u16 = 0,
    table_bir: u8 = 0,
    pba_bir: u8 = 0,
    table_offset: u32 = 0,
    pba_offset: u32 = 0,
    table_virt: usize = 0,
    enabled: bool = false,
};

pub fn readConfig32(bus: u8, slot: u8, func: u8, offset: u8) u32 {
    const addr: u32 = 0x8000_0000 |
        (@as(u32, bus) << 16) |
        (@as(u32, slot) << 11) |
        (@as(u32, func) << 8) |
        (@as(u32, offset) & 0xFC);
    io.outl(CONFIG_ADDRESS, addr);
    return io.inl(CONFIG_DATA);
}

pub fn writeConfig32(bus: u8, slot: u8, func: u8, offset: u8, val: u32) void {
    const addr: u32 = 0x8000_0000 |
        (@as(u32, bus) << 16) |
        (@as(u32, slot) << 11) |
        (@as(u32, func) << 8) |
        (@as(u32, offset) & 0xFC);
    io.outl(CONFIG_ADDRESS, addr);
    io.outl(CONFIG_DATA, val);
}

pub fn readConfig16(bus: u8, slot: u8, func: u8, offset: u8) u16 {
    const val = readConfig32(bus, slot, func, offset & 0xFC);
    const shift: u5 = @intCast((offset & 2) * 8);
    return @truncate(val >> shift);
}

pub fn readConfig8(bus: u8, slot: u8, func: u8, offset: u8) u8 {
    const val = readConfig32(bus, slot, func, offset & 0xFC);
    const shift: u5 = @intCast((offset & 3) * 8);
    return @truncate(val >> shift);
}

pub fn writeConfig16(bus: u8, slot: u8, func: u8, offset: u8, val: u16) void {
    const aligned = offset & 0xFC;
    const cur = readConfig32(bus, slot, func, aligned);
    const shift: u5 = @intCast((offset & 2) * 8);
    const mask: u32 = @as(u32, 0xFFFF) << shift;
    const next = (cur & ~mask) | (@as(u32, val) << shift);
    writeConfig32(bus, slot, func, aligned, next);
}

/// Pure host-testable PCI BAR size decoder per PCI Local Bus Spec 3.0 Sec 6.2.5.1.
pub fn decodeBarSize(mask_lo: u32, mask_hi: u32, is_io: bool, is_64bit: bool) u64 {
    if (is_io) {
        const masked = mask_lo & ~@as(u32, 0x3);
        if (masked == 0) return 0;
        if ((masked & 0xFFFF_0000) == 0) {
            return @as(u64, (~@as(u16, @truncate(masked))) +% 1);
        }
        return @as(u64, (~masked) +% 1);
    }
    if (is_64bit) {
        const masked: u64 = (@as(u64, mask_hi) << 32) | @as(u64, mask_lo & ~@as(u32, 0xF));
        if (masked == 0) return 0;
        return (~masked) +% 1;
    }
    const masked = mask_lo & ~@as(u32, 0xF);
    if (masked == 0) return 0;
    return @as(u64, (~masked) +% 1);
}

pub fn readBar(bus: u8, slot: u8, func: u8, bar_idx: u8) PciBar {
    if (bar_idx >= 6) return .{};
    const bar_off: u8 = 0x10 + bar_idx * 4;
    const orig_lo = readConfig32(bus, slot, func, bar_off);
    if (orig_lo == 0 or orig_lo == 0xFFFF_FFFF) return .{ .index = bar_idx };

    const is_io = (orig_lo & 0x1) != 0;
    const mem_type = (orig_lo >> 1) & 0x3;
    const is_64bit = (!is_io) and (mem_type == 2) and (bar_idx < 5);

    const orig_hi: u32 = if (is_64bit) readConfig32(bus, slot, func, bar_off + 4) else 0;

    // Temporarily disable I/O & Memory decode while probing BAR size mask
    const orig_cmd = readConfig32(bus, slot, func, 0x04);
    writeConfig32(bus, slot, func, 0x04, orig_cmd & ~(PCI_CMD_IO | PCI_CMD_MEMORY));

    writeConfig32(bus, slot, func, bar_off, 0xFFFF_FFFF);
    const mask_lo = readConfig32(bus, slot, func, bar_off);
    writeConfig32(bus, slot, func, bar_off, orig_lo);

    var mask_hi: u32 = 0;
    if (is_64bit) {
        writeConfig32(bus, slot, func, bar_off + 4, 0xFFFF_FFFF);
        mask_hi = readConfig32(bus, slot, func, bar_off + 4);
        writeConfig32(bus, slot, func, bar_off + 4, orig_hi);
    }

    writeConfig32(bus, slot, func, 0x04, orig_cmd);

    const size = decodeBarSize(mask_lo, mask_hi, is_io, is_64bit);
    if (is_io) {
        return .{
            .index = bar_idx,
            .kind = .io,
            .base = @as(u64, orig_lo & ~@as(u32, 0x3)),
            .size = size,
        };
    }
    const base: u64 = if (is_64bit)
        ((@as(u64, orig_hi) << 32) | @as(u64, orig_lo & ~@as(u32, 0xF)))
    else
        @as(u64, orig_lo & ~@as(u32, 0xF));

    return .{
        .index = bar_idx,
        .kind = if (is_64bit) .mmio64 else .mmio32,
        .base = base,
        .size = size,
    };
}

pub fn findAllMatchingDevicesAndEnableDma(
    target_vendor: u16,
    target_devices: []const u16,
    out: []PciDeviceInfo,
) usize {
    var count: usize = 0;
    if (out.len == 0) return 0;

    for (0..32) |slot| {
        for (0..8) |func| {
            const id_reg = readConfig32(0, @intCast(slot), @intCast(func), 0x00);
            const vendor: u16 = @truncate(id_reg);
            if (vendor == 0xFFFF) {
                if (func == 0) break;
                continue;
            }
            const device: u16 = @truncate(id_reg >> 16);

            var matched = false;
            for (target_devices) |cand| {
                if (device == cand) {
                    matched = true;
                    break;
                }
            }
            if (vendor == target_vendor and matched) {
                const cmd_reg = readConfig32(0, @intCast(slot), @intCast(func), 0x04);
                writeConfig32(0, @intCast(slot), @intCast(func), 0x04, cmd_reg | PCI_CMD_IO | PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER);

                const bar0 = readConfig32(0, @intCast(slot), @intCast(func), 0x10);
                const io_base: u16 = if ((bar0 & 0x1) != 0) @truncate(bar0 & ~@as(u32, 0x3)) else 0;

                const intr = readConfig32(0, @intCast(slot), @intCast(func), 0x3C);
                const irq_line: u8 = @truncate(intr);

                out[count] = PciDeviceInfo{
                    .bus = 0,
                    .slot = @intCast(slot),
                    .func = @intCast(func),
                    .vendor_id = vendor,
                    .device_id = device,
                    .io_base = io_base,
                    .irq_line = irq_line,
                };
                count += 1;
                if (count >= out.len) return count;
            }

            if (func == 0) {
                const hdr_type = readConfig8(0, @intCast(slot), 0, 0x0E);
                if ((hdr_type & 0x80) == 0) break;
            }
        }
    }
    return count;
}

pub fn findMatchingDeviceAndEnableDma(target_vendor: u16, target_devices: []const u16) ?PciDeviceInfo {
    var single: [1]PciDeviceInfo = undefined;
    if (findAllMatchingDevicesAndEnableDma(target_vendor, target_devices, &single) > 0) {
        return single[0];
    }
    return null;
}

pub fn findDeviceAndEnableDma(target_vendor: u16, target_device: u16) ?PciDeviceInfo {
    const ids = [_]u16{target_device};
    return findMatchingDeviceAndEnableDma(target_vendor, &ids);
}

pub fn findCapability(dev: PciDeviceInfo, target_id: u8, start_after: ?u8) ?u8 {
    const status = readConfig16(dev.bus, dev.slot, dev.func, 0x06);
    if ((status & 0x0010) == 0) return null;

    var ptr: u8 = if (start_after) |prev|
        readConfig8(dev.bus, dev.slot, dev.func, prev + 1) & 0xFC
    else
        readConfig8(dev.bus, dev.slot, dev.func, 0x34) & 0xFC;

    var hops: usize = 0;
    while (ptr >= 0x40 and hops < MAX_CAP_HOPS) : (hops += 1) {
        const cap_id = readConfig8(dev.bus, dev.slot, dev.func, ptr);
        if (cap_id == target_id) return ptr;
        const next = readConfig8(dev.bus, dev.slot, dev.func, ptr + 1) & 0xFC;
        if (next == ptr) break;
        ptr = next;
    }
    return null;
}

/// Pure x86_64 Local APIC MSI/MSI-X Message Address encoder (Intel SDM Vol. 3A Sec 10.11.1).
pub fn encodeMsiAddress(dest_apic_id: u8) u32 {
    return 0xFEE0_0000 | (@as(u32, dest_apic_id) << 12);
}

/// Pure x86_64 Local APIC MSI/MSI-X Message Data encoder (Fixed, Edge-Triggered).
pub fn encodeMsiData(vector: u8) u32 {
    return @as(u32, vector);
}

pub fn initMsix(dev: PciDeviceInfo) ?MsixInfo {
    const cap_off = findCapability(dev, PCI_CAP_ID_MSIX, null) orelse return null;
    const msg_ctrl = readConfig16(dev.bus, dev.slot, dev.func, cap_off + 2);
    const table_size: u16 = (msg_ctrl & 0x07FF) + 1;
    if (table_size == 0) return null;

    const table_reg = readConfig32(dev.bus, dev.slot, dev.func, cap_off + 4);
    const pba_reg = readConfig32(dev.bus, dev.slot, dev.func, cap_off + 8);
    const table_bir: u8 = @truncate(table_reg & 0x7);
    const pba_bir: u8 = @truncate(pba_reg & 0x7);
    const table_offset: u32 = table_reg & ~@as(u32, 0x7);
    const pba_offset: u32 = pba_reg & ~@as(u32, 0x7);

    const bar = readBar(dev.bus, dev.slot, dev.func, table_bir);
    if ((bar.kind != .mmio32 and bar.kind != .mmio64) or bar.base == 0) return null;

    const map_bytes = @as(usize, table_size) * 16;
    const table_virt = vmm.mapMmioRange(bar.base + @as(u64, table_offset), map_bytes) orelse return null;

    // Mask all entries under Function Mask while enabling MSI-X
    writeConfig16(dev.bus, dev.slot, dev.func, cap_off + 2, msg_ctrl | 0xC000);
    var i: usize = 0;
    while (i < table_size) : (i += 1) {
        const entry_ctrl = @as(*volatile u32, @ptrFromInt(table_virt + i * 16 + 12));
        entry_ctrl.* = 1;
    }
    dma.fullBarrier();

    // Clear Function Mask (bit 14), keep MSI-X Enable (bit 15)
    writeConfig16(dev.bus, dev.slot, dev.func, cap_off + 2, (msg_ctrl & ~@as(u16, 0x4000)) | 0x8000);

    // Suppress legacy INTx delivery (PCI Command bit 10)
    const cmd = readConfig32(dev.bus, dev.slot, dev.func, 0x04);
    writeConfig32(dev.bus, dev.slot, dev.func, 0x04, cmd | PCI_CMD_INTX_DISABLE | PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER);

    return .{
        .cap_off = cap_off,
        .table_size = table_size,
        .table_bir = table_bir,
        .pba_bir = pba_bir,
        .table_offset = table_offset,
        .pba_offset = pba_offset,
        .table_virt = table_virt,
        .enabled = true,
    };
}

pub fn programMsixEntry(msix: *const MsixInfo, entry_idx: u16, dest_apic_id: u8, vector: u8) bool {
    if (!msix.enabled or msix.table_virt == 0 or entry_idx >= msix.table_size) return false;
    const base = msix.table_virt + @as(usize, entry_idx) * 16;
    const addr_lo = @as(*volatile u32, @ptrFromInt(base + 0));
    const addr_hi = @as(*volatile u32, @ptrFromInt(base + 4));
    const msg_data = @as(*volatile u32, @ptrFromInt(base + 8));
    const vec_ctrl = @as(*volatile u32, @ptrFromInt(base + 12));

    vec_ctrl.* = 1; // Mask entry while updating address & data
    addr_lo.* = encodeMsiAddress(dest_apic_id);
    addr_hi.* = 0;
    msg_data.* = encodeMsiData(vector);
    dma.fullBarrier();
    vec_ctrl.* = 0; // Unmask entry
    _ = vec_ctrl.*;
    return true;
}
