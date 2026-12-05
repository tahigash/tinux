// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Arm GICv2 Distributor (GICD) & CPU Interface (GICC) driver for QEMU virt.

const std = @import("std");
const builtin = @import("builtin");

pub const GICD_BASE: usize = 0x0800_0000;
pub const GICC_BASE: usize = 0x0801_0000;

pub const GICD_CTLR: usize = 0x000;
pub const GICD_TYPER: usize = 0x004;
pub const GICD_IGROUPR0: usize = 0x080;
pub const GICD_ISENABLER0: usize = 0x100;
pub const GICD_ICPENDR0: usize = 0x280;
pub const GICD_IPRIORITYR0: usize = 0x400;
pub const GICD_ITARGETSR0: usize = 0x800;
pub const GICD_ICFGR0: usize = 0xC00;
pub const GICD_SGIR: usize = 0xF00;

pub const GICC_CTLR: usize = 0x000;
pub const GICC_PMR: usize = 0x004;
pub const GICC_IAR: usize = 0x00C;
pub const GICC_EOIR: usize = 0x010;

pub const INTID_SPURIOUS: u32 = 1023;
pub const INTID_TIMER_PPI: u32 = 30;
pub const INTID_PL011_SPI: u32 = 33;

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

pub inline fn gicdIsenablerOffset(intid: u32) usize {
    return GICD_ISENABLER0 + (@as(usize, intid / 32) * 4);
}

pub inline fn gicdItargetsrOffset(intid: u32) usize {
    return GICD_ITARGETSR0 + (@as(usize, intid / 4) * 4);
}

pub inline fn encodeSgir(target_list_filter: u2, cpu_target_mask: u8, sgi_id: u4) u32 {
    return (@as(u32, target_list_filter) << 24) | (@as(u32, cpu_target_mask) << 16) | @as(u32, sgi_id);
}

inline fn gicdRead(off: usize) u32 {
    if (comptime is_a64_freestanding) {
        return @as(*const volatile u32, @ptrFromInt(GICD_BASE + off)).*;
    }
    return 0;
}

inline fn gicdWrite(off: usize, val: u32) void {
    if (comptime is_a64_freestanding) {
        @as(*volatile u32, @ptrFromInt(GICD_BASE + off)).* = val;
    }
}

inline fn giccRead(off: usize) u32 {
    if (comptime is_a64_freestanding) {
        return @as(*const volatile u32, @ptrFromInt(GICC_BASE + off)).*;
    }
    return 0;
}

inline fn giccWrite(off: usize, val: u32) void {
    if (comptime is_a64_freestanding) {
        @as(*volatile u32, @ptrFromInt(GICC_BASE + off)).* = val;
    }
}

var max_irqs: u32 = 64;
var gic_initialized: bool = false;

pub fn init() void {
    if (comptime !is_a64_freestanding) return;

    gicdWrite(GICD_CTLR, 0);
    giccWrite(GICC_CTLR, 0);

    const typer = gicdRead(GICD_TYPER);
    max_irqs = ((typer & 0x1F) + 1) * 32;

    // Default priorities & CPU0 target for SPIs (INTID >= 32)
    var i: u32 = 32;
    while (i < max_irqs and i < 256) : (i += 4) {
        gicdWrite(GICD_IPRIORITYR0 + @as(usize, i), 0xA0A0_A0A0);
        gicdWrite(gicdItargetsrOffset(i), 0x0101_0101);
    }

    // Configure PPIs/SGIs (0..31) priority
    var p: u32 = 0;
    while (p < 32) : (p += 4) {
        gicdWrite(GICD_IPRIORITYR0 + @as(usize, p), 0x8080_8080);
    }

    // Enable Distributor Group 0
    gicdWrite(GICD_CTLR, 1);

    // Enable CPU Interface with full priority mask
    giccWrite(GICC_PMR, 0xF0);
    giccWrite(GICC_CTLR, 1);
    @atomicStore(bool, &gic_initialized, true, .release);
}

pub fn enableIrq(intid: u32) void {
    if (comptime !is_a64_freestanding) return;
    if (intid >= max_irqs) return;
    const reg_off = gicdIsenablerOffset(intid);
    const bit: u5 = @intCast(intid & 31);
    gicdWrite(reg_off, @as(u32, 1) << bit);
}

pub fn acknowledge() u32 {
    if (comptime !is_a64_freestanding) return INTID_SPURIOUS;
    return giccRead(GICC_IAR);
}

pub fn endOfInterrupt(iar: u32) void {
    if (comptime !is_a64_freestanding) return;
    if ((iar & 0x3FF) < 1020) {
        giccWrite(GICC_EOIR, iar);
    }
}

pub fn sendSgi(sgi_id: u4, cpu_mask: u8) void {
    if (comptime !is_a64_freestanding) return;
    gicdWrite(GICD_SGIR, encodeSgir(0, cpu_mask, sgi_id));
}

pub fn getMaxIrqs() u32 {
    return max_irqs;
}

pub fn isInitialized() bool {
    return @atomicLoad(bool, &gic_initialized, .acquire);
}
