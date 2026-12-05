// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Root module entry point for AArch64 freestanding kernel builds (-Darch=aarch64).

const std = @import("std");
const hal = @import("arch/hal.zig");
const kernel = hal.aarch64.kernel_main;

pub const panic = std.debug.FullPanic(kernel.aarch64Panic);

comptime {
    hal.validateBackend(hal.aarch64);
    std.testing.refAllDecls(kernel);
}
