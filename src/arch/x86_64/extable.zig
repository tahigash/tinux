// Clean-sheet kernel exception table (.tinux_extable) lookup and fault recovery accounting.
const std = @import("std");
const builtin = @import("builtin");

pub const ExTableEntry = extern struct {
    fault_rip: u64,
    fixup_rip: u64,

    comptime {
        std.debug.assert(@sizeOf(ExTableEntry) == 16);
        std.debug.assert(@offsetOf(ExTableEntry, "fault_rip") == 0);
        std.debug.assert(@offsetOf(ExTableEntry, "fixup_rip") == 8);
    }
};

var extable_recoveries: std.atomic.Value(u64) = .init(0);

pub fn lookupFixup(entries: []const ExTableEntry, rip: u64) ?u64 {
    for (entries) |e| {
        if (e.fault_rip == rip) return e.fixup_rip;
    }
    return null;
}

pub fn recordRecovery() void {
    _ = extable_recoveries.fetchAdd(1, .monotonic);
}

pub fn getRecoveryCount() u64 {
    return extable_recoveries.load(.monotonic);
}

const linker_symbols = if (builtin.os.tag == .freestanding) struct {
    extern const __extable_start: u8;
    extern const __extable_end: u8;
} else struct {};

pub fn kernelEntries() []const ExTableEntry {
    if (comptime builtin.os.tag != .freestanding) return &.{};
    const start_addr = @intFromPtr(&linker_symbols.__extable_start);
    const end_addr = @intFromPtr(&linker_symbols.__extable_end);
    if (end_addr <= start_addr) return &.{};
    const byte_len = end_addr - start_addr;
    const count = byte_len / @sizeOf(ExTableEntry);
    if (count == 0) return &.{};
    const ptr = @as([*]const ExTableEntry, @ptrFromInt(start_addr));
    return ptr[0..count];
}

pub fn entryCount() usize {
    return kernelEntries().len;
}

pub fn lookupKernelFixup(rip: u64) ?u64 {
    return lookupFixup(kernelEntries(), rip);
}
