// Lock-free per-CPU syscall profiler preserving aggregated /proc/syscalls
// and exposing per-CPU breakdowns at /proc/syscalls_cpu.
const std = @import("std");
const builtin = @import("builtin");
const strace = @import("strace.zig");
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;

pub const MAX_TRACKED_SYSCALLS: usize = 512;

pub const SyscallStat = struct {
    calls: u64 = 0,
    errors: u64 = 0,
    total_cycles: u64 = 0,
    min_cycles: u64 = std.math.maxInt(u64),
    max_cycles: u64 = 0,
};

const CpuBucket = struct {
    stats: [MAX_TRACKED_SYSCALLS]SyscallStat align(64) = @splat(.{}),
    total_calls: u64 = 0,
    total_errors: u64 = 0,
    total_cycles: u64 = 0,
};

var per_cpu: [percpu.MAX_CPUS]CpuBucket align(64) = @splat(.{});
var profiler_enabled: bool = true;

/// Reads the 64-bit x86_64 Time Stamp Counter (TSC) via the Layer 1 hardware boundary
pub inline fn readTsc() u64 {
    return hal.time.readCycles();
}

pub fn resetStats() void {
    for (&per_cpu) |*b| {
        b.* = .{};
    }
}

pub fn parseControlCommand(input: []const u8) void {
    const cmd = std.mem.trim(u8, input, " \t\r\n");
    if (std.mem.eql(u8, cmd, "reset") or std.mem.eql(u8, cmd, "clear") or std.mem.eql(u8, cmd, "0")) {
        resetStats();
    } else if (std.mem.eql(u8, cmd, "off") or std.mem.eql(u8, cmd, "disable")) {
        @atomicStore(bool, &profiler_enabled, false, .release);
    } else if (std.mem.eql(u8, cmd, "on") or std.mem.eql(u8, cmd, "enable") or std.mem.eql(u8, cmd, "1")) {
        @atomicStore(bool, &profiler_enabled, true, .release);
    }
}

pub fn recordSampleForCpu(cpu_id: usize, syscall_num: u64, elapsed_cycles: u64, ret_val: isize) void {
    if (!@atomicLoad(bool, &profiler_enabled, .monotonic)) return;
    if (cpu_id >= percpu.MAX_CPUS or syscall_num >= MAX_TRACKED_SYSCALLS) return;
    const b = &per_cpu[cpu_id];
    const idx: usize = @intCast(syscall_num);
    var s = &b.stats[idx];
    const is_err = (ret_val < 0 and ret_val >= -4095);

    _ = @atomicRmw(u64, &s.calls, .Add, 1, .monotonic);
    _ = @atomicRmw(u64, &s.total_cycles, .Add, elapsed_cycles, .monotonic);
    _ = @atomicRmw(u64, &s.min_cycles, .Min, elapsed_cycles, .monotonic);
    _ = @atomicRmw(u64, &s.max_cycles, .Max, elapsed_cycles, .monotonic);
    _ = @atomicRmw(u64, &b.total_calls, .Add, 1, .monotonic);
    _ = @atomicRmw(u64, &b.total_cycles, .Add, elapsed_cycles, .monotonic);
    if (is_err) {
        _ = @atomicRmw(u64, &s.errors, .Add, 1, .monotonic);
        _ = @atomicRmw(u64, &b.total_errors, .Add, 1, .monotonic);
    }
}

pub fn recordSample(syscall_num: u64, elapsed_cycles: u64, ret_val: isize) void {
    const cpu_id: usize = if (comptime builtin.os.tag == .freestanding)
        (if (percpu.isInitialized()) percpu.currentCpuId() else 0)
    else
        0;
    recordSampleForCpu(cpu_id, syscall_num, elapsed_cycles, ret_val);
}

fn aggregateSyscall(idx: usize) SyscallStat {
    var agg = SyscallStat{};
    for (&per_cpu) |*b| {
        const c = @atomicLoad(u64, &b.stats[idx].calls, .acquire);
        if (c == 0) continue;
        const cyc = @atomicLoad(u64, &b.stats[idx].total_cycles, .acquire);
        const err = @atomicLoad(u64, &b.stats[idx].errors, .acquire);
        const mn = @atomicLoad(u64, &b.stats[idx].min_cycles, .acquire);
        const mx = @atomicLoad(u64, &b.stats[idx].max_cycles, .acquire);
        agg.calls += c;
        agg.total_cycles += cyc;
        agg.errors += err;
        if (mn < agg.min_cycles) agg.min_cycles = mn;
        if (mx > agg.max_cycles) agg.max_cycles = mx;
    }
    return agg;
}

pub const generateProcReport = formatReport;

/// Generates a `strace -c` style table sorted by total_cycles descending for `/proc/syscalls`
pub fn formatReport(buf: []u8) []const u8 {
    var active_indices: [128]u16 = undefined;
    var active_totals: [128]SyscallStat = undefined;
    var active_count: usize = 0;
    var grand_total_cycles: u64 = 0;
    var grand_total_calls: u64 = 0;
    var grand_total_errors: u64 = 0;

    for (0..MAX_TRACKED_SYSCALLS) |i| {
        const agg = aggregateSyscall(i);
        if (agg.calls > 0) {
            grand_total_calls += agg.calls;
            grand_total_cycles += agg.total_cycles;
            grand_total_errors += agg.errors;
            if (active_count < active_indices.len) {
                active_indices[active_count] = @intCast(i);
                active_totals[active_count] = agg;
                active_count += 1;
            }
        }
    }

    var i: usize = 1;
    while (i < active_count) : (i += 1) {
        const key_idx = active_indices[i];
        const key_stat = active_totals[i];
        var j: usize = i;
        while (j > 0 and active_totals[j - 1].total_cycles < key_stat.total_cycles) : (j -= 1) {
            active_indices[j] = active_indices[j - 1];
            active_totals[j] = active_totals[j - 1];
        }
        active_indices[j] = key_idx;
        active_totals[j] = key_stat;
    }

    var pos: usize = 0;
    const hdr =
        "SYSCALL            NUM  %TIME     CALLS   ERRORS     AVG_CYC     MIN_CYC     MAX_CYC   TOTAL_CYC\n" ++
        "--------------------------------------------------------------------------------------------------\n";
    if (pos + hdr.len < buf.len) {
        @memcpy(buf[pos .. pos + hdr.len], hdr);
        pos += hdr.len;
    }

    const safe_grand_cycles = if (grand_total_cycles == 0) 1 else grand_total_cycles;

    for (0..active_count) |k| {
        const sys_idx = active_indices[k];
        const s = active_totals[k];
        const avg = s.total_cycles / @max(s.calls, 1);
        const pct_tenths = (s.total_cycles * 1000) / safe_grand_cycles;
        const pct_int = pct_tenths / 10;
        const pct_frac = pct_tenths % 10;
        const min_c = if (s.min_cycles == std.math.maxInt(u64)) 0 else s.min_cycles;
        const line = std.fmt.bufPrint(
            buf[pos..],
            "{s: <18} {d: >5} {d: >3}.{d}% {d: >8} {d: >8} {d: >11} {d: >11} {d: >11} {d: >11}\n",
            .{
                strace.syscallName(sys_idx),
                sys_idx,
                pct_int,
                pct_frac,
                s.calls,
                s.errors,
                avg,
                min_c,
                s.max_cycles,
                s.total_cycles,
            },
        ) catch break;
        pos += line.len;
    }

    const footer = std.fmt.bufPrint(
        buf[pos..],
        "--------------------------------------------------------------------------------------------------\n" ++
        "TOTAL                  100.0% {d: >8} {d: >8}             {d: >11}\n",
        .{ grand_total_calls, grand_total_errors, grand_total_cycles },
    ) catch "";
    pos += footer.len;
    return buf[0..pos];
}

pub fn formatPerCpuReport(buf: []u8) []const u8 {
    var pos: usize = 0;
    const hdr = "CPU  CALLS     ERRORS    TOTAL_CYC     AVG_CYC  TOP_SYSCALL\n";
    if (hdr.len < buf.len) {
        @memcpy(buf[0..hdr.len], hdr);
        pos = hdr.len;
    }
    var grand_calls: u64 = 0;
    for (0..percpu.MAX_CPUS) |cpu_id| {
        const calls = @atomicLoad(u64, &per_cpu[cpu_id].total_calls, .acquire);
        if (calls == 0) continue;
        const errors = @atomicLoad(u64, &per_cpu[cpu_id].total_errors, .acquire);
        const cyc = @atomicLoad(u64, &per_cpu[cpu_id].total_cycles, .acquire);
        const avg = cyc / @max(calls, 1);
        grand_calls += calls;

        var top_idx: usize = 0;
        var top_calls: u64 = 0;
        for (0..MAX_TRACKED_SYSCALLS) |si| {
            const sc = @atomicLoad(u64, &per_cpu[cpu_id].stats[si].calls, .acquire);
            if (sc > top_calls) {
                top_calls = sc;
                top_idx = si;
            }
        }
        const line = std.fmt.bufPrint(
            buf[pos..],
            "cpu{d}: calls={d} errors={d} total_cyc={d} avg_cyc={d} top={s}({d})\n",
            .{ cpu_id, calls, errors, cyc, avg, strace.syscallName(top_idx), top_calls },
        ) catch break;
        pos += line.len;
    }
    const tail = std.fmt.bufPrint(buf[pos..], "total_calls_all: {d}\n", .{grand_calls}) catch "";
    pos += tail.len;
    return buf[0..pos];
}
