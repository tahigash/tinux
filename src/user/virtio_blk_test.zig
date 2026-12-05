// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-028 verifier: Pure Modern VirtIO 1.0 PCI transport, MSI-X Vector 51 IRQs,
// multi-sector scatter-gather (up to 64 KiB), concurrent SMP disk I/O & DMA leak checks.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_LSEEK: usize = 8;
const SYS_PREAD64: usize = 17;
const SYS_CLONE: usize = 56;
const SYS_EXIT: usize = 60;
const SYS_FSYNC: usize = 74;
const SYS_SYNC: usize = 162;
const SYS_FUTEX: usize = 202;
const SYS_SCHED_SETAFFINITY: usize = 203;
const SYS_EXIT_GROUP: usize = 231;

const O_RDONLY: usize = 0;
const O_RDWR: usize = 2;
const SEEK_SET: usize = 0;
const FUTEX_WAIT: usize = 0;

const CLONE_VM: usize = 0x0000_0100;
const CLONE_FS: usize = 0x0000_0200;
const CLONE_FILES: usize = 0x0000_0400;
const CLONE_SIGHAND: usize = 0x0000_0800;
const CLONE_THREAD: usize = 0x0001_0000;
const CLONE_CHILD_CLEARTID: usize = 0x0020_0000;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call virtioBlkTestMain
    );
}

inline fn sys0(num: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys4(num: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn failExit(code: usize) noreturn {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[VIRTIO_BLK_TEST] FAIL code={d}\n", .{code}) catch "[VIRTIO_BLK_TEST] FAIL\n";
    writeStdout(msg);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn readProcFile(path_z: [*:0]const u8, out_buf: []u8) []const u8 {
    const fd = sys3(SYS_OPEN, @intFromPtr(path_z), O_RDONLY, 0);
    if (fd < 0) failExit(901);
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_READ, ufd, @intFromPtr(out_buf.ptr), out_buf.len);
    _ = sys1(SYS_CLOSE, ufd);
    if (n <= 0) failExit(902);
    return out_buf[0..@intCast(n)];
}

fn parseU64Field(haystack: []const u8, key: []const u8) u64 {
    const pos = std.mem.find(u8, haystack, key) orelse failExit(903);
    const after = haystack[pos + key.len ..];
    const end = std.mem.findScalar(u8, after, '\n') orelse after.len;
    const trimmed = std.mem.trim(u8, after[0..end], " \t\r");
    return std.fmt.parseInt(u64, trimmed, 10) catch failExit(904);
}

fn spawnThread(entry: *const fn () callconv(.c) noreturn, stack_buf: []u8, ctid_ptr: *i32) isize {
    const stack_top = @intFromPtr(stack_buf.ptr) + stack_buf.len;
    const flags = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_CHILD_CLEARTID;
    return asm volatile (
        \\ syscall
        \\ testq %%rax, %%rax
        \\ jnz 1f
        \\ xorq %%rbp, %%rbp
        \\ call *%[entry]
        \\ 1:
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (SYS_CLONE),
          [a1] "{rdi}" (flags),
          [a2] "{rsi}" (stack_top),
          [a3] "{rdx}" (@as(usize, 0)),
          [a4] "{r10}" (@intFromPtr(ctid_ptr)),
          [a5] "{r8}" (@as(usize, 0)),
          [entry] "{r9}" (entry),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn joinThreadFutex(ctid_ptr: *i32) void {
    while (true) {
        const cur = @atomicLoad(i32, ctid_ptr, .acquire);
        if (cur == 0) break;
        _ = sys4(SYS_FUTEX, @intFromPtr(ctid_ptr), FUTEX_WAIT, @as(u32, @bitCast(cur)), 0);
    }
}

fn fillPattern(buf: []u8, salt: u32) void {
    for (buf, 0..) |*b, i| {
        const v = (@as(u32, @truncate(i)) *% 73) ^ (salt *% 197) ^ (@as(u32, @truncate(i >> 8)));
        b.* = @truncate(v);
    }
}

fn checkPattern(buf: []const u8, salt: u32, err_code: usize) void {
    for (buf, 0..) |b, i| {
        const expected: u8 = @truncate((@as(u32, @truncate(i)) *% 73) ^ (salt *% 197) ^ (@as(u32, @truncate(i >> 8))));
        if (b != expected) failExit(err_code);
    }
}

// Shared large buffers in static BSS to avoid user stack overflow
var s_wbuf: [65536]u8 align(16) = undefined;
var s_rbuf: [65536]u8 align(16) = undefined;
var s_proc_buf: [1024]u8 = undefined;

var smp_stack_a: [16384]u8 align(16) = undefined;
var smp_stack_b: [16384]u8 align(16) = undefined;
var smp_tid_a: i32 align(4) = 1;
var smp_tid_b: i32 align(4) = 1;
var smp_fd_a: usize = 0;
var smp_fd_b: usize = 0;
var smp_err_a: u32 = 0;
var smp_err_b: u32 = 0;
var smp_buf_wa: [32768]u8 align(16) = undefined;
var smp_buf_ra: [32768]u8 align(16) = undefined;
var smp_buf_wb: [32768]u8 align(16) = undefined;
var smp_buf_rb: [32768]u8 align(16) = undefined;

export fn smpWorkerA() callconv(.c) noreturn {
    var mask: u64 = 0x01;
    _ = sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&mask));

    var round: u32 = 0;
    while (round < 16) : (round += 1) {
        const salt = 0xA000 +% round;
        fillPattern(&smp_buf_wa, salt);
        if (sys3(SYS_LSEEK, smp_fd_a, 1024 * 1024, SEEK_SET) != 1024 * 1024) {
            smp_err_a = 31;
            break;
        }
        if (sys3(SYS_WRITE, smp_fd_a, @intFromPtr(&smp_buf_wa), smp_buf_wa.len) != smp_buf_wa.len) {
            smp_err_a = 32;
            break;
        }
        @memset(&smp_buf_ra, 0);
        if (sys4(SYS_PREAD64, smp_fd_a, @intFromPtr(&smp_buf_ra), smp_buf_ra.len, 1024 * 1024) != smp_buf_ra.len) {
            smp_err_a = 33;
            break;
        }
        for (&smp_buf_ra, 0..) |b, i| {
            const exp: u8 = @truncate((@as(u32, @truncate(i)) *% 73) ^ (salt *% 197) ^ (@as(u32, @truncate(i >> 8))));
            if (b != exp) {
                smp_err_a = 34;
                break;
            }
        }
        if (smp_err_a != 0) break;
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

export fn smpWorkerB() callconv(.c) noreturn {
    var mask: u64 = 0x02;
    _ = sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&mask));

    var round: u32 = 0;
    while (round < 16) : (round += 1) {
        const salt = 0xB000 +% round;
        fillPattern(&smp_buf_wb, salt);
        if (sys3(SYS_LSEEK, smp_fd_b, 2 * 1024 * 1024, SEEK_SET) != 2 * 1024 * 1024) {
            smp_err_b = 41;
            break;
        }
        if (sys3(SYS_WRITE, smp_fd_b, @intFromPtr(&smp_buf_wb), smp_buf_wb.len) != smp_buf_wb.len) {
            smp_err_b = 42;
            break;
        }
        @memset(&smp_buf_rb, 0);
        if (sys4(SYS_PREAD64, smp_fd_b, @intFromPtr(&smp_buf_rb), smp_buf_rb.len, 2 * 1024 * 1024) != smp_buf_rb.len) {
            smp_err_b = 43;
            break;
        }
        for (&smp_buf_rb, 0..) |b, i| {
            const exp: u8 = @truncate((@as(u32, @truncate(i)) *% 73) ^ (salt *% 197) ^ (@as(u32, @truncate(i >> 8))));
            if (b != exp) {
                smp_err_b = 44;
                break;
            }
        }
        if (smp_err_b != 0) break;
    }
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runSuite1ModernTransport() usize {
    const part = readProcFile("/proc/partitions", &s_proc_buf);
    if (std.mem.find(u8, part, "4096 vda") == null) failExit(10);

    const vtxt = readProcFile("/proc/virtio", &s_proc_buf);
    if (std.mem.find(u8, vtxt, "transport: virtio-1.0-modern") == null) failExit(11);
    if (std.mem.find(u8, vtxt, "pci_device_id: 0x1042") == null) failExit(12);
    if (std.mem.find(u8, vtxt, "irq_mode: msix-vec51") == null) failExit(13);

    const fd = sys3(SYS_OPEN, @intFromPtr("/dev/vda"), O_RDWR, 0);
    if (fd < 0) failExit(14);
    const ufd: usize = @intCast(fd);

    @memset(s_rbuf[0..512], 0);
    if (sys3(SYS_READ, ufd, @intFromPtr(&s_rbuf), 512) != 512) failExit(15);
    if (std.mem.find(u8, s_rbuf[0..512], "[TINUX_VIRTIO10_SEED]") == null) failExit(16);

    const vtxt2 = readProcFile("/proc/virtio", &s_proc_buf);
    if (parseU64Field(vtxt2, "irq_count:") == 0) failExit(17);

    writeStdout("[VIRTIO_BLK_TEST] PASS: Pure Modern VirtIO 1.0 transport & MSI-X Vector 51 IRQs verified\n");
    return ufd;
}

fn runSuite2MultiSector(ufd: usize) void {
    const vbefore = readProcFile("/proc/virtio", &s_proc_buf);
    const irq_before = parseU64Field(vbefore, "irq_count:");

    // 1. Aligned multi-sector transfers: 512B, 4 KiB, 16 KiB, 64 KiB
    const sizes = [_]usize{ 512, 4096, 16384, 65536 };
    const offsets = [_]usize{ 64 * 1024, 128 * 1024, 256 * 1024, 512 * 1024 };
    for (sizes, offsets, 0..) |sz, off, idx| {
        const salt: u32 = @intCast(0x5500 + idx);
        fillPattern(s_wbuf[0..sz], salt);
        if (sys3(SYS_LSEEK, ufd, off, SEEK_SET) != @as(isize, @intCast(off))) failExit(20 + idx);
        if (sys3(SYS_WRITE, ufd, @intFromPtr(&s_wbuf), sz) != @as(isize, @intCast(sz))) failExit(210 + idx);

        @memset(s_rbuf[0..sz], 0);
        if (sys4(SYS_PREAD64, ufd, @intFromPtr(&s_rbuf), sz, off) != @as(isize, @intCast(sz))) failExit(220 + idx);
        checkPattern(s_rbuf[0..sz], salt, 230 + idx);
    }

    // 2. Unaligned offset (137 bytes past sector) + unaligned length (9123 bytes) read-modify-write
    const unaligned_off: usize = 384 * 1024 + 137;
    const unaligned_len: usize = 9123;
    fillPattern(s_wbuf[0..unaligned_len], 0xBEEF);
    if (sys3(SYS_LSEEK, ufd, unaligned_off, SEEK_SET) != @as(isize, @intCast(unaligned_off))) failExit(240);
    if (sys3(SYS_WRITE, ufd, @intFromPtr(&s_wbuf), unaligned_len) != unaligned_len) failExit(241);

    @memset(s_rbuf[0..unaligned_len], 0);
    if (sys4(SYS_PREAD64, ufd, @intFromPtr(&s_rbuf), unaligned_len, unaligned_off) != unaligned_len) failExit(242);
    checkPattern(s_rbuf[0..unaligned_len], 0xBEEF, 243);

    const vafter = readProcFile("/proc/virtio", &s_proc_buf);
    const irq_after = parseU64Field(vafter, "irq_count:");
    if (irq_after <= irq_before) failExit(244);

    writeStdout("[VIRTIO_BLK_TEST] PASS: Multi-sector (up to 64 KiB) read/write/pread/pwrite verified\n");
}

fn runSuite3ConcurrentSmpDma() void {
    const vbase = readProcFile("/proc/virtio", &s_proc_buf);
    const base_active_regions = parseU64Field(vbase, "dma_active_regions:");
    const base_irqs = parseU64Field(vbase, "irq_count:");

    const fda = sys3(SYS_OPEN, @intFromPtr("/dev/vda"), O_RDWR, 0);
    const fdb = sys3(SYS_OPEN, @intFromPtr("/dev/vda"), O_RDWR, 0);
    if (fda < 0 or fdb < 0) failExit(300);
    smp_fd_a = @intCast(fda);
    smp_fd_b = @intCast(fdb);

    smp_tid_a = 1;
    smp_tid_b = 1;
    smp_err_a = 0;
    smp_err_b = 0;

    if (spawnThread(smpWorkerA, &smp_stack_a, &smp_tid_a) <= 0) failExit(301);
    if (spawnThread(smpWorkerB, &smp_stack_b, &smp_tid_b) <= 0) failExit(302);

    joinThreadFutex(&smp_tid_a);
    joinThreadFutex(&smp_tid_b);

    _ = sys1(SYS_CLOSE, smp_fd_a);
    _ = sys1(SYS_CLOSE, smp_fd_b);

    if (smp_err_a != 0) failExit(310 + smp_err_a);
    if (smp_err_b != 0) failExit(320 + smp_err_b);

    const vend = readProcFile("/proc/virtio", &s_proc_buf);
    const end_active_regions = parseU64Field(vend, "dma_active_regions:");
    const end_irqs = parseU64Field(vend, "irq_count:");
    if (end_active_regions != base_active_regions) failExit(330);
    if (end_irqs <= base_irqs) failExit(331);

    writeStdout("[VIRTIO_BLK_TEST] PASS: Concurrent SMP multi-thread /dev/vda stress & DMA stats verified\n");
}

fn runSuite4FsyncPersist(ufd: usize) void {
    const marker = "[TINUX_VIRTIO10_PERSIST_OK]\n";
    @memset(s_wbuf[0..512], 0);
    @memcpy(s_wbuf[0..marker.len], marker);

    if (sys3(SYS_LSEEK, ufd, 0, SEEK_SET) != 0) failExit(40);
    if (sys3(SYS_WRITE, ufd, @intFromPtr(&s_wbuf), 512) != 512) failExit(41);
    if (sys1(SYS_FSYNC, ufd) != 0) failExit(42);
    if (sys0(SYS_SYNC) != 0) failExit(43);

    @memset(s_rbuf[0..512], 0);
    if (sys4(SYS_PREAD64, ufd, @intFromPtr(&s_rbuf), 512, 0) != 512) failExit(44);
    if (std.mem.find(u8, s_rbuf[0..marker.len], "TINUX_VIRTIO10_PERSIST_OK") == null) failExit(45);

    _ = sys1(SYS_CLOSE, ufd);
    writeStdout("[VIRTIO_BLK_TEST] PASS: fsync & Sector 0 host persistence marker written\n");
}

export fn virtioBlkTestMain() callconv(.c) noreturn {
    const ufd = runSuite1ModernTransport();
    runSuite2MultiSector(ufd);
    runSuite3ConcurrentSmpDma();
    runSuite4FsyncPersist(ufd);

    writeStdout("[TINUX_VIRTIO_MODERN] Modern VirtIO 1.0 PCI transport, MSI-X IRQs & Unified DMA verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
