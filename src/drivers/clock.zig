// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Calibrated nanosecond clock source (CPUID 0x15/0x16 + PIT Ch2 fallback + CMOS RTC + CLOCK_TAI + /dev/ptp0).

const std = @import("std");
const builtin = @import("builtin");
const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const Errno = @import("../uapi/errno.zig").Errno;
const linux = @import("../uapi/linux.zig");
const uaccess = @import("../mm/uaccess.zig");
const ops = @import("../fs/ops.zig");

pub const NS_PER_SEC: u64 = 1_000_000_000;
pub const NS_PER_MS: u64 = 1_000_000;
pub const NS_PER_US: u64 = 1_000;

/// Current IERS UTC-to-TAI leap second offset (+37s since 2017-01-01).
pub const TAI_UTC_OFFSET_SEC: i64 = 37;
pub const TAI_UTC_OFFSET_NS: i64 = TAI_UTC_OFFSET_SEC * @as(i64, NS_PER_SEC);

/// Fallback epoch (2026-01-01T00:00:00Z) when CMOS RTC is unavailable (e.g. host tests).
pub const FALLBACK_EPOCH_SEC: u64 = 1767225600;
pub const DEFAULT_TSC_HZ: u64 = 2_000_000_000;
pub const MIN_VALID_TSC_HZ: u64 = 1_000_000;
pub const MAX_VALID_TSC_HZ: u64 = 20_000_000_000;

const PIT_FREQ_HZ: u64 = 1_193_182;
const PIT_CALIB_MS: u64 = 10;
const PIT_CALIB_DIVISOR: u16 = 11932; // ~10.00015 ms at 1.193182 MHz

const CMOS_ADDR_PORT: u16 = 0x70;
const CMOS_DATA_PORT: u16 = 0x71;

// Linux PTP character device ioctl numbers and ABI structs (<linux/ptp_clock.h>)
pub const PTP_MAX_SAMPLES: usize = 25;
pub const PTP_CLOCK_GETCAPS: usize = 0x8050_3D01; // _IOR('=', 1, struct ptp_clock_caps)
pub const PTP_CLOCK_GETCAPS2: usize = 0x8050_3D0A; // _IOR('=', 10, struct ptp_clock_caps)
pub const PTP_SYS_OFFSET: usize = 0x4340_3D05; // _IOW('=', 5, struct ptp_sys_offset)
pub const PTP_SYS_OFFSET_RW: usize = 0xC340_3D05; // _IOWR variant
pub const PTP_SYS_OFFSET2: usize = 0x4340_3D0A; // _IOW('=', 10, struct ptp_sys_offset)
pub const PTP_SYS_OFFSET_PRECISE: usize = 0xC040_3D08; // _IOWR('=', 8, struct ptp_sys_offset_precise)

pub const PtpClockCaps = extern struct {
    max_adj: i32 = 500_000_000,
    n_alarm: i32 = 0,
    n_ext_ts: i32 = 0,
    n_per_out: i32 = 0,
    pps: i32 = 1,
    n_pins: i32 = 0,
    cross_timestamping: i32 = 1,
    adjust_phase: i32 = 0,
    max_phase_adj: i32 = 0,
    rsv: [11]i32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(PtpClockCaps) == 80);
    }
};

pub const PtpClockTime = extern struct {
    sec: i64 = 0,
    nsec: u32 = 0,
    reserved: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(PtpClockTime) == 16);
    }
};

pub const PtpSysOffset = extern struct {
    n_samples: u32 = 0,
    rsv: [3]u32 = @splat(0),
    ts: [2 * PTP_MAX_SAMPLES + 1]PtpClockTime = @splat(.{}),

    comptime {
        std.debug.assert(@sizeOf(PtpSysOffset) == 832);
    }
};

pub const PtpSysOffsetPrecise = extern struct {
    device: PtpClockTime = .{},
    sys_realtime: PtpClockTime = .{},
    sys_monoraw: PtpClockTime = .{},
    rsv: [4]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(PtpSysOffsetPrecise) == 64);
    }
};

pub const CalibrationSource = enum(u8) {
    uncalibrated = 0,
    cpuid_15 = 1,
    cpuid_16 = 2,
    pit_ch2 = 3,
    fallback_default = 4,

    pub fn name(self: CalibrationSource) []const u8 {
        return switch (self) {
            .uncalibrated => "uncalibrated",
            .cpuid_15 => "cpuid-0x15",
            .cpuid_16 => "cpuid-0x16",
            .pit_ch2 => "pit-ch2",
            .fallback_default => "default-2ghz",
        };
    }
};

var initialized: std.atomic.Value(bool) = .init(false);
var tsc_freq_hz: u64 = DEFAULT_TSC_HZ;
var boot_tsc: u64 = 0;
var boot_epoch_sec: u64 = FALLBACK_EPOCH_SEC;
var boot_realtime_ns: u64 = FALLBACK_EPOCH_SEC * NS_PER_SEC;
var calib_source: CalibrationSource = .uncalibrated;
var last_mono_ns: std.atomic.Value(u64) = .init(0);

fn bcdToBin(v: u8) u8 {
    return ((v >> 4) * 10) + (v & 0x0F);
}

fn readCmos(reg: u8) u8 {
    io.outb(CMOS_ADDR_PORT, reg & 0x7F);
    return io.inb(CMOS_DATA_PORT);
}

fn waitCmosNotUpdating() void {
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        if ((readCmos(0x0A) & 0x80) == 0) break;
        hal.cpu.relax();
    }
}

/// Converts a UTC civil date/time to Unix epoch seconds using Howard Hinnant's algorithm.
pub fn dateTimeToUnixSec(year: u32, month: u8, day: u8, hour: u8, minute: u8, second: u8) ?u64 {
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;

    var y: i64 = @intCast(year);
    const m: i64 = @intCast(month);
    const d: i64 = @intCast(day);
    if (m <= 2) y -= 1;

    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400; // [0, 399]
    const adj_m: i64 = m + (if (m > 2) @as(i64, -3) else @as(i64, 9));
    const doy: i64 = @divFloor(153 * adj_m + 2, 5) + d - 1; // [0, 365]
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; // [0, 146096]
    const days: i64 = era * 146097 + doe - 719468;
    if (days < 0) return null;

    const total_sec = days * 86400 +
        @as(i64, hour) * 3600 +
        @as(i64, minute) * 60 +
        @as(i64, second);
    if (total_sec < 0) return null;
    return @intCast(total_sec);
}

const RtcSample = struct {
    sec: u8,
    min: u8,
    hour: u8,
    day: u8,
    month: u8,
    year: u8,
    century: u8,
    reg_b: u8,

    fn eql(a: RtcSample, b: RtcSample) bool {
        return a.sec == b.sec and
            a.min == b.min and
            a.hour == b.hour and
            a.day == b.day and
            a.month == b.month and
            a.year == b.year and
            a.century == b.century and
            a.reg_b == b.reg_b;
    }
};

fn sampleRtcOnce() RtcSample {
    waitCmosNotUpdating();
    return .{
        .sec = readCmos(0x00),
        .min = readCmos(0x02),
        .hour = readCmos(0x04),
        .day = readCmos(0x07),
        .month = readCmos(0x08),
        .year = readCmos(0x09),
        .century = readCmos(0x32),
        .reg_b = readCmos(0x0B),
    };
}

fn readCmosEpochSec() u64 {
    if (comptime builtin.os.tag != .freestanding or builtin.cpu.arch != .x86_64) {
        return FALLBACK_EPOCH_SEC;
    }

    var s1 = sampleRtcOnce();
    var attempts: usize = 0;
    while (attempts < 16) : (attempts += 1) {
        const s2 = sampleRtcOnce();
        if (s1.eql(s2)) break;
        s1 = s2;
    }

    const is_binary = (s1.reg_b & 0x04) != 0;
    const is_24h = (s1.reg_b & 0x02) != 0;

    const sec = if (is_binary) s1.sec else bcdToBin(s1.sec);
    const min = if (is_binary) s1.min else bcdToBin(s1.min);
    const raw_hr_pm = (s1.hour & 0x80) != 0;
    const raw_hr_masked = s1.hour & 0x7F;
    var hour = if (is_binary) raw_hr_masked else bcdToBin(raw_hr_masked);
    if (!is_24h) {
        if (raw_hr_pm) {
            hour = if (hour == 12) 12 else hour + 12;
        } else if (hour == 12) {
            hour = 0;
        }
    }
    const day = if (is_binary) s1.day else bcdToBin(s1.day);
    const month = if (is_binary) s1.month else bcdToBin(s1.month);
    const year_low = if (is_binary) s1.year else bcdToBin(s1.year);
    const century_val = if (is_binary) s1.century else bcdToBin(s1.century);
    const full_year: u32 = if (century_val >= 19 and century_val <= 21)
        @as(u32, century_val) * 100 + @as(u32, year_low)
    else
        2000 + @as(u32, year_low);

    return dateTimeToUnixSec(full_year, month, day, hour, min, sec) orelse FALLBACK_EPOCH_SEC;
}

pub fn computeTscHzFromCpuid15(eax_denom: u32, ebx_numer: u32, ecx_crystal_hz: u32, leaf16_base_mhz: u32) ?u64 {
    if (eax_denom != 0 and ebx_numer != 0) {
        if (ecx_crystal_hz != 0) {
            const hz = (@as(u64, ecx_crystal_hz) * @as(u64, ebx_numer)) / @as(u64, eax_denom);
            if (hz >= MIN_VALID_TSC_HZ and hz <= MAX_VALID_TSC_HZ) return hz;
        }
        if (leaf16_base_mhz != 0) {
            const hz = @as(u64, leaf16_base_mhz) * 1_000_000;
            if (hz >= MIN_VALID_TSC_HZ and hz <= MAX_VALID_TSC_HZ) return hz;
        }
    }
    return null;
}

fn calibrateTscViaCpuid() ?struct { hz: u64, src: CalibrationSource } {
    if (comptime builtin.os.tag != .freestanding or builtin.cpu.arch != .x86_64) {
        return null;
    }
    const max_leaf = hal.time.cpuid(0, 0).eax;
    var base_mhz: u32 = 0;
    if (max_leaf >= 0x16) {
        base_mhz = hal.time.cpuid(0x16, 0).eax & 0xFFFF;
    }
    if (max_leaf >= 0x15) {
        const r15 = hal.time.cpuid(0x15, 0);
        if (computeTscHzFromCpuid15(r15.eax, r15.ebx, r15.ecx, base_mhz)) |hz| {
            return .{ .hz = hz, .src = .cpuid_15 };
        }
    }
    if (base_mhz != 0) {
        const hz = @as(u64, base_mhz) * 1_000_000;
        if (hz >= MIN_VALID_TSC_HZ and hz <= MAX_VALID_TSC_HZ) {
            return .{ .hz = hz, .src = .cpuid_16 };
        }
    }
    return null;
}

fn calibrateTscViaPitCh2() ?u64 {
    if (comptime builtin.os.tag != .freestanding or builtin.cpu.arch != .x86_64) {
        return null;
    }
    const orig_61 = io.inb(0x61);
    const gate_base: u8 = (orig_61 & 0xFD) | 0x01; // Speaker off, Gate2 mask
    io.outb(0x61, gate_base & ~@as(u8, 0x01)); // Gate2 LOW before loading divisor
    io.outb(0x43, 0xB0); // PIT Ch2, lobyte/hibyte, Mode 0, binary
    io.outb(0x42, @truncate(PIT_CALIB_DIVISOR & 0xFF));
    io.outb(0x42, @truncate((PIT_CALIB_DIVISOR >> 8) & 0xFF));

    // Rising edge on Gate2 starts down-counter
    io.outb(0x61, gate_base | 0x01);
    const t0 = hal.time.readCycles();

    var polls: usize = 0;
    while ((io.inb(0x61) & 0x20) == 0 and polls < 20_000_000) : (polls += 1) {
        hal.cpu.relax();
    }
    const t1 = hal.time.readCycles();

    // Restore port 0x61 with Gate2 disabled
    io.outb(0x61, orig_61 & ~@as(u8, 0x01));

    if (polls >= 20_000_000) return null;
    const delta = t1 -% t0;
    if (delta < 10_000) return null;

    // exact_hz = delta * PIT_FREQ_HZ / PIT_CALIB_DIVISOR
    const hz_u128 = (@as(u128, delta) * @as(u128, PIT_FREQ_HZ)) / @as(u128, PIT_CALIB_DIVISOR);
    if (hz_u128 < MIN_VALID_TSC_HZ or hz_u128 > MAX_VALID_TSC_HZ) return null;
    return @intCast(hz_u128);
}

pub fn init() void {
    const saved_irq = hal.irq.saveAndDisable();
    defer hal.irq.restore(saved_irq);

    boot_epoch_sec = readCmosEpochSec();
    boot_realtime_ns = boot_epoch_sec *| NS_PER_SEC;

    if (calibrateTscViaCpuid()) |res| {
        tsc_freq_hz = res.hz;
        calib_source = res.src;
    } else if (calibrateTscViaPitCh2()) |pit_hz| {
        tsc_freq_hz = pit_hz;
        calib_source = .pit_ch2;
    } else {
        tsc_freq_hz = DEFAULT_TSC_HZ;
        calib_source = .fallback_default;
    }

    boot_tsc = hal.time.readCycles();
    last_mono_ns.store(0, .release);
    initialized.store(true, .release);
}

pub fn isCalibrated() bool {
    return initialized.load(.acquire);
}

pub fn tscHz() u64 {
    return tsc_freq_hz;
}

pub fn calibrationMethod() []const u8 {
    return calib_source.name();
}

pub fn bootEpochSec() u64 {
    return boot_epoch_sec;
}

pub fn cyclesToNs(delta_cycles: u64, hz: u64) u64 {
    if (hz == 0) return 0;
    const ns_u128 = (@as(u128, delta_cycles) * @as(u128, NS_PER_SEC)) / @as(u128, hz);
    if (ns_u128 > std.math.maxInt(u64)) return std.math.maxInt(u64);
    return @intCast(ns_u128);
}

pub fn nowMonotonicNs() u64 {
    if (!initialized.load(.acquire)) {
        return 0;
    }
    if (comptime builtin.os.tag != .freestanding) {
        return 0;
    }
    const cur = hal.time.readCycles();
    const delta = if (cur > boot_tsc) (cur - boot_tsc) else 0;
    const raw_ns = cyclesToNs(delta, tsc_freq_hz);

    var prev = last_mono_ns.load(.acquire);
    while (raw_ns > prev) {
        if (last_mono_ns.cmpxchgWeak(prev, raw_ns, .acq_rel, .acquire)) |actual| {
            prev = actual;
        } else {
            return raw_ns;
        }
    }
    return prev;
}

pub fn nowBoottimeNs() u64 {
    return nowMonotonicNs();
}

pub fn nowRealtimeNs() u64 {
    return boot_realtime_ns +| nowMonotonicNs();
}

pub fn realtimeToTaiOffsetNs() i64 {
    return TAI_UTC_OFFSET_NS;
}

pub fn nowTaiNs() u64 {
    return nowRealtimeNs() +| @as(u64, @intCast(TAI_UTC_OFFSET_NS));
}

pub fn nowPhcNs() u64 {
    return nowTaiNs();
}

pub fn nsToPtpTime(ns: u64) PtpClockTime {
    return .{
        .sec = @intCast(ns / NS_PER_SEC),
        .nsec = @intCast(ns % NS_PER_SEC),
        .reserved = 0,
    };
}

// --- /dev/ptp0 Character Device FileOps ---

fn ptpRead(_: *anyopaque, _: []u8, _: bool) ops.IoStatus {
    return .{ .err = Errno.EINVAL };
}

fn ptpWrite(_: *anyopaque, _: []const u8, _: bool) ops.IoStatus {
    return .{ .err = Errno.EINVAL };
}

fn ptpPread(_: *const anyopaque, _: []u8, _: usize) ops.IoStatus {
    return .{ .err = Errno.ESPIPE };
}

fn ptpLseek(_: *anyopaque, _: i64, _: u32) Errno!usize {
    return Errno.ESPIPE;
}

fn ptpStat(_: *const anyopaque, out: *linux.LinuxStat) Errno!void {
    out.* = .{
        .st_dev = 1,
        .st_ino = 249,
        .st_nlink = 1,
        .st_mode = 0o020000 | 0o666, // S_IFCHR | 0666
        .st_rdev = (249 << 8) | 0,
    };
}

fn ptpGetdents(_: *anyopaque, _: []u8) Errno!usize {
    return Errno.ENOTDIR;
}

fn ptpIoctl(_: *anyopaque, req: usize, arg: usize) Errno!usize {
    const cmd: u32 = @truncate(req);
    switch (cmd) {
        PTP_CLOCK_GETCAPS, PTP_CLOCK_GETCAPS2 => {
            if (arg == 0) return Errno.EFAULT;
            const caps = PtpClockCaps{};
            uaccess.writeStruct(PtpClockCaps, arg, &caps) catch return Errno.EFAULT;
            return 0;
        },
        PTP_SYS_OFFSET, PTP_SYS_OFFSET_RW, PTP_SYS_OFFSET2 => {
            if (arg == 0) return Errno.EFAULT;
            var sys_off = uaccess.readStruct(PtpSysOffset, arg) catch return Errno.EFAULT;
            if (sys_off.n_samples == 0 or sys_off.n_samples > PTP_MAX_SAMPLES) {
                return Errno.EINVAL;
            }
            const n: usize = sys_off.n_samples;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                sys_off.ts[2 * i] = nsToPtpTime(nowRealtimeNs());
                sys_off.ts[2 * i + 1] = nsToPtpTime(nowPhcNs());
            }
            sys_off.ts[2 * n] = nsToPtpTime(nowRealtimeNs());
            uaccess.writeStruct(PtpSysOffset, arg, &sys_off) catch return Errno.EFAULT;
            return 0;
        },
        PTP_SYS_OFFSET_PRECISE => {
            if (arg == 0) return Errno.EFAULT;
            const precise = PtpSysOffsetPrecise{
                .device = nsToPtpTime(nowPhcNs()),
                .sys_realtime = nsToPtpTime(nowRealtimeNs()),
                .sys_monoraw = nsToPtpTime(nowMonotonicNs()),
            };
            uaccess.writeStruct(PtpSysOffsetPrecise, arg, &precise) catch return Errno.EFAULT;
            return 0;
        },
        else => return Errno.ENOTTY,
    }
}

fn ptpRetain(_: *const anyopaque) void {}
fn ptpClose(_: *anyopaque) ?usize {
    return null;
}
fn ptpPoll(_: *const anyopaque, _: u64, _: u64) u32 {
    return 0;
}

pub const PTP_OPS: ops.FileOps = .{
    .read = ptpRead,
    .write = ptpWrite,
    .pread = ptpPread,
    .lseek = ptpLseek,
    .stat = ptpStat,
    .getdents = ptpGetdents,
    .ioctl = ptpIoctl,
    .retain = ptpRetain,
    .close = ptpClose,
    .poll = ptpPoll,
};

const _pit_calib_ms_check = PIT_CALIB_MS;

test "clock dateTimeToUnixSec and CPUID 0x15/0x16 math" {
    try std.testing.expectEqual(@as(?u64, 0), dateTimeToUnixSec(1970, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(@as(?u64, 1767225600), dateTimeToUnixSec(2026, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(@as(?u64, 1709164800), dateTimeToUnixSec(2024, 2, 29, 0, 0, 0)); // leap day
    try std.testing.expectEqual(@as(?u64, null), dateTimeToUnixSec(1969, 12, 31, 23, 59, 59));

    // CPUID leaf 0x15: 25 MHz crystal * 120 / 1 = 3.0 GHz
    try std.testing.expectEqual(@as(?u64, 3_000_000_000), computeTscHzFromCpuid15(1, 120, 25_000_000, 0));
    // CPUID leaf 0x15 with ECX=0 falls back to leaf 0x16 base MHz
    try std.testing.expectEqual(@as(?u64, 2_400_000_000), computeTscHzFromCpuid15(2, 100, 0, 2400));

    // cyclesToNs precision at 2.5 GHz
    try std.testing.expectEqual(@as(u64, 400_000_000), cyclesToNs(1_000_000_000, 2_500_000_000));
    try std.testing.expectEqual(@as(i64, 37_000_000_000), realtimeToTaiOffsetNs());
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(PtpClockCaps));
    try std.testing.expectEqual(@as(usize, 832), @sizeOf(PtpSysOffset));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(PtpSysOffsetPrecise));
}
