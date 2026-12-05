// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet ARM Generic Timer driver (CNTP_EL0, PPI 30) at 100 Hz.

const std = @import("std");
const builtin = @import("builtin");
const gicv2 = @import("gicv2.zig");

pub const HZ: u32 = 100;
pub const TIMER_INTID: u32 = gicv2.INTID_TIMER_PPI;

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

var ticks: std.atomic.Value(u64) = .init(0);
var reload_val: u32 = 625_000;
var freq_hz: u64 = 62_500_000;

pub fn computeReloadTicks(cntfrq: u64, target_hz: u32) u32 {
    const hz: u64 = if (target_hz == 0) 100 else target_hz;
    const safe_freq: u64 = if (cntfrq == 0) 62_500_000 else cntfrq;
    const raw = safe_freq / hz;
    const clamped = @min(@max(raw, 1000), 0x7FFF_FFFF);
    return @intCast(clamped);
}

pub fn readFreq() u64 {
    if (comptime is_a64_freestanding) {
        return asm volatile ("mrs %[ret], cntfrq_el0"
            : [ret] "=r" (-> u64),
        );
    }
    return 62_500_000;
}

pub fn readCounter() u64 {
    if (comptime is_a64_freestanding) {
        return asm volatile ("mrs %[ret], cntvct_el0"
            : [ret] "=r" (-> u64),
        );
    }
    return 0;
}

pub fn init() void {
    freq_hz = readFreq();
    reload_val = computeReloadTicks(freq_hz, HZ);
    ticks.store(0, .release);

    if (comptime !is_a64_freestanding) return;

    gicv2.enableIrq(TIMER_INTID);
    const rv: u64 = reload_val;
    asm volatile ("msr cntp_tval_el0, %[val]"
        :
        : [val] "r" (rv),
        : .{ .memory = true }
    );
    const ctl: u64 = 1; // ENABLE=1, IMASK=0
    asm volatile ("msr cntp_ctl_el0, %[val]\n isb"
        :
        : [val] "r" (ctl),
        : .{ .memory = true }
    );
}

pub fn onTick() void {
    _ = ticks.fetchAdd(1, .acq_rel);
    if (comptime !is_a64_freestanding) return;
    const rv: u64 = reload_val;
    asm volatile ("msr cntp_tval_el0, %[val]"
        :
        : [val] "r" (rv),
        : .{ .memory = true }
    );
}

pub fn getTicks() u64 {
    return ticks.load(.acquire);
}

pub fn getFreq() u64 {
    return freq_hz;
}

pub fn monotonicNs() u64 {
    if (comptime !is_a64_freestanding) return getTicks() * 10_000_000;
    const cnt = readCounter();
    const f = if (freq_hz == 0) 62_500_000 else freq_hz;
    const secs = cnt / f;
    const rem = cnt % f;
    return secs * 1_000_000_000 + (rem * 1_000_000_000) / f;
}
