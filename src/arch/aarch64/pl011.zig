// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Arm PrimeCell PL011 UART console driver for QEMU virt (0x0900_0000).

const std = @import("std");
const builtin = @import("builtin");

pub const PL011_BASE: usize = 0x0900_0000;

pub const UART_DR: usize = 0x000;
pub const UART_FR: usize = 0x018;
pub const UART_IBRD: usize = 0x024;
pub const UART_FBRD: usize = 0x028;
pub const UART_LCR_H: usize = 0x02C;
pub const UART_CR: usize = 0x030;
pub const UART_IMSC: usize = 0x038;
pub const UART_ICR: usize = 0x044;

pub const FR_RXFE: u32 = 1 << 4;
pub const FR_TXFF: u32 = 1 << 5;

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

inline fn mmioRead(offset: usize) u32 {
    if (comptime is_a64_freestanding) {
        return @as(*const volatile u32, @ptrFromInt(PL011_BASE + offset)).*;
    }
    return 0;
}

inline fn mmioWrite(offset: usize, val: u32) void {
    if (comptime is_a64_freestanding) {
        @as(*volatile u32, @ptrFromInt(PL011_BASE + offset)).* = val;
    }
}

pub fn init() void {
    if (comptime !is_a64_freestanding) return;
    mmioWrite(UART_CR, 0); // Disable UART before reconfiguration
    mmioWrite(UART_ICR, 0x7FF); // Clear pending interrupts
    // 24 MHz reference clock -> 115200 baud: divisor = 13 + 1/64
    mmioWrite(UART_IBRD, 13);
    mmioWrite(UART_FBRD, 1);
    mmioWrite(UART_LCR_H, (0b11 << 5) | (1 << 4)); // 8N1 + FIFO enable
    mmioWrite(UART_IMSC, 0); // Polled RX/TX in TASK-040
    mmioWrite(UART_CR, (1 << 0) | (1 << 8) | (1 << 9)); // UARTEN | TXE | RXE
}

pub fn writeByte(b: u8) void {
    if (comptime !is_a64_freestanding) return;
    while ((mmioRead(UART_FR) & FR_TXFF) != 0) {
        asm volatile ("yield");
    }
    mmioWrite(UART_DR, b);
}

pub fn writeString(s: []const u8) void {
    for (s) |b| {
        if (b == '\n') writeByte('\r');
        writeByte(b);
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const out = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeString(out);
}

pub fn readByteNonBlocking() ?u8 {
    if (comptime !is_a64_freestanding) return null;
    if ((mmioRead(UART_FR) & FR_RXFE) != 0) return null;
    return @truncate(mmioRead(UART_DR) & 0xFF);
}
