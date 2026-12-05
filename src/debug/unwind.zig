// Clean-sheet kernel stack frame unwinder, System V AMD64 .eh_frame scanner,
// raw panic/trap backtrace printer, and boot self-test.
const std = @import("std");
const builtin = @import("builtin");
const hal = @import("../arch/hal.zig");
const serial = @import("../drivers/serial.zig");
const vmm = @import("../mm/vmm.zig");
const kstack = @import("../mm/kstack.zig");

pub const MAX_FRAMES: usize = 32;

pub const Frame = struct {
    rbp: usize = 0,
    rip: usize = 0,
};

pub const EhFrameSummary = struct {
    cie_count: usize = 0,
    fde_count: usize = 0,
    bytes: usize = 0,
    valid: bool = false,
};

const SelfTestSnapshot = struct {
    passed: bool = false,
    frame_count: usize = 0,
    eh_summary: EhFrameSummary = .{},
    frames: [MAX_FRAMES]Frame = @splat(.{}),
};

var selftest_snapshot: SelfTestSnapshot = .{};

pub const ReadU64Fn = *const fn (addr: usize) ?u64;

pub fn walkFramesWithReader(
    start_rbp: usize,
    start_rip: usize,
    stack_low: usize,
    stack_high: usize,
    read_u64: ReadU64Fn,
    out: []Frame,
) usize {
    if (out.len == 0) return 0;
    var count: usize = 0;

    if (start_rip != 0) {
        out[0] = .{ .rbp = start_rbp, .rip = start_rip };
        count = 1;
    }

    var cur_rbp = start_rbp;
    while (count < out.len) {
        if (cur_rbp == 0 or (cur_rbp & 7) != 0) break;
        if (cur_rbp < stack_low) break;
        const end_pair = std.math.add(usize, cur_rbp, 16) catch break;
        if (end_pair > stack_high) break;

        const next_rbp_raw = read_u64(cur_rbp) orelse break;
        const ret_ip_raw = read_u64(cur_rbp + 8) orelse break;
        const next_rbp: usize = @intCast(next_rbp_raw);
        const ret_ip: usize = @intCast(ret_ip_raw);

        if (ret_ip == 0) break;
        out[count] = .{ .rbp = next_rbp, .rip = ret_ip };
        count += 1;

        if (next_rbp <= cur_rbp) break;
        cur_rbp = next_rbp;
    }

    return count;
}

pub fn parseEhFrame(bytes: []const u8) EhFrameSummary {
    var summary = EhFrameSummary{
        .bytes = bytes.len,
        .valid = false,
    };
    if (bytes.len < 4) return summary;

    var pos: usize = 0;
    while (pos + 4 <= bytes.len) {
        const len32 = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        pos += 4;
        if (len32 == 0) {
            summary.valid = true;
            break;
        }

        var rec_len: usize = len32;
        if (len32 == 0xFFFF_FFFF) {
            if (pos + 8 > bytes.len) return summary;
            const len64 = std.mem.readInt(u64, bytes[pos..][0..8], .little);
            pos += 8;
            if (len64 == 0) {
                summary.valid = true;
                break;
            }
            if (len64 > bytes.len - pos) return summary;
            rec_len = @intCast(len64);
        } else if (rec_len > bytes.len - pos) {
            return summary;
        }

        if (rec_len < 4) return summary;
        const cie_id = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        if (cie_id == 0) {
            summary.cie_count += 1;
        } else {
            summary.fde_count += 1;
        }
        pos += rec_len;
    }

    if (pos == bytes.len and (summary.cie_count > 0 or summary.fde_count > 0)) {
        summary.valid = true;
    }
    return summary;
}

const StackBounds = struct {
    low: usize,
    high: usize,
};

extern var __text_start: u8;
extern var __text_end: u8;
extern var __data_start: u8;
extern var __kernel_end: u8;
extern var __eh_frame_start: u8;
extern var __eh_frame_end: u8;
extern var boot_stack_top: u8;

fn kernelTextRange() StackBounds {
    if (comptime builtin.os.tag != .freestanding) return .{ .low = 0, .high = 0 };
    return .{
        .low = @intFromPtr(&__text_start),
        .high = @intFromPtr(&__text_end),
    };
}

fn kernelEhFrameSlice() []const u8 {
    if (comptime builtin.os.tag != .freestanding) return &.{};
    const start = @intFromPtr(&__eh_frame_start);
    const end = @intFromPtr(&__eh_frame_end);
    if (end <= start) return &.{};
    return @as([*]const u8, @ptrFromInt(start))[0 .. end - start];
}

fn resolveKernelStackBounds(rbp: usize) ?StackBounds {
    if (comptime builtin.os.tag != .freestanding) return null;
    if (rbp >= kstack.KERNEL_STACK_BASE) {
        const span = kstack.MAX_KSTACK_SLOTS * kstack.SLOT_STRIDE_BYTES;
        if (rbp < kstack.KERNEL_STACK_BASE + span) {
            const slot = (rbp - kstack.KERNEL_STACK_BASE) / kstack.SLOT_STRIDE_BYTES;
            return .{
                .low = kstack.usableBottomAddr(slot),
                .high = kstack.stackTopAddr(slot),
            };
        }
    }
    const boot_top = @intFromPtr(&boot_stack_top);
    const boot_low = boot_top -| 65536;
    if (rbp >= boot_low and rbp < boot_top) {
        return .{ .low = boot_low, .high = boot_top };
    }
    const data_start = @intFromPtr(&__data_start);
    const kernel_end = @intFromPtr(&__kernel_end);
    if (rbp >= data_start and rbp < kernel_end) {
        return .{ .low = data_start, .high = kernel_end };
    }
    return null;
}

fn readKernelU64Safe(addr: usize) ?u64 {
    if (comptime builtin.os.tag != .freestanding) return null;
    if ((addr & 7) != 0) return null;
    const end_addr = std.math.add(usize, addr, 8) catch return null;
    const pml4 = vmm.readCr3();
    if (vmm.translate(pml4, addr) == null) return null;
    if (vmm.translate(pml4, end_addr - 1) == null) return null;
    return @as(*const u64, @ptrFromInt(addr)).*;
}

pub fn captureFrom(start_rbp: usize, start_rip: usize, out: []Frame) usize {
    if (comptime builtin.os.tag != .freestanding) return 0;
    const bounds = resolveKernelStackBounds(start_rbp) orelse {
        if (out.len > 0 and start_rip != 0) {
            out[0] = .{ .rbp = start_rbp, .rip = start_rip };
            return 1;
        }
        return 0;
    };
    return walkFramesWithReader(start_rbp, start_rip, bounds.low, bounds.high, readKernelU64Safe, out);
}

pub fn currentRbp() usize {
    return hal.cpu.framePointer();
}

pub noinline fn captureCurrent(out: []Frame) usize {
    return captureFrom(currentRbp(), @returnAddress(), out);
}

pub noinline fn printBacktraceRaw(start_rbp: usize, start_rip: usize) void {
    if (comptime builtin.os.tag != .freestanding) return;
    var frames: [MAX_FRAMES]Frame = @splat(.{});
    const count = captureFrom(start_rbp, start_rip, &frames);
    serial.printRaw("[TINUX_BT] Kernel stack backtrace ({d} frames):\n", .{count});
    for (frames[0..count], 0..) |f, i| {
        serial.printRaw("  [TINUX_BT] #{d:0>2} rip=0x{x} rbp=0x{x}\n", .{ i, f.rip, f.rbp });
    }
}

noinline fn unwindProbeL3() usize {
    return captureCurrent(&selftest_snapshot.frames);
}

noinline fn unwindProbeL2() usize {
    return unwindProbeL3();
}

noinline fn unwindProbeL1() usize {
    return unwindProbeL2();
}

pub noinline fn runKernelUnwindSelfTest() void {
    if (comptime builtin.os.tag != .freestanding) return;
    selftest_snapshot = .{};
    const n = unwindProbeL1();
    selftest_snapshot.frame_count = n;
    selftest_snapshot.eh_summary = parseEhFrame(kernelEhFrameSlice());

    const text = kernelTextRange();
    var text_ok = (n >= 3);
    for (selftest_snapshot.frames[0..n]) |f| {
        if (f.rip < text.low or f.rip >= text.high) {
            text_ok = false;
            break;
        }
    }
    selftest_snapshot.passed = text_ok and (selftest_snapshot.eh_summary.bytes > 0);
}

pub fn getSelfTestSnapshot() SelfTestSnapshot {
    return selftest_snapshot;
}

pub fn formatProcUnwind(buf: []u8) []const u8 {
    const s = selftest_snapshot;
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        buf,
        "selftest_passed: {d}\n" ++
            "captured_frames: {d}\n" ++
            "eh_frame_bytes: {d}\n" ++
            "eh_cies: {d}\n" ++
            "eh_fdes: {d}\n" ++
            "eh_valid: {d}\n",
        .{
            @intFromBool(s.passed),
            s.frame_count,
            s.eh_summary.bytes,
            s.eh_summary.cie_count,
            s.eh_summary.fde_count,
            @intFromBool(s.eh_summary.valid),
        },
    ) catch return "selftest_passed: 0\n";
    pos = hdr.len;

    for (s.frames[0..s.frame_count], 0..) |f, i| {
        const line = std.fmt.bufPrint(buf[pos..], "#{d:0>2}: rip=0x{x} rbp=0x{x}\n", .{ i, f.rip, f.rbp }) catch break;
        pos += line.len;
    }
    return buf[0..pos];
}
