// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Ring 3 TASK-034 verifier: User NX (stack & RW mmap), W^X mprotect
// transitions, kernel-pointer/PROT_NONE/straddling uaccess -EFAULT isolation,
// non-exec stack signal return via SIGTRAMP_VADDR, and /proc/security audit.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_MMAP: usize = 9;
const SYS_MPROTECT: usize = 10;
const SYS_MUNMAP: usize = 11;
const SYS_RT_SIGACTION: usize = 13;
const SYS_FORK: usize = 57;
const SYS_WAIT4: usize = 61;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const PROT_NONE: usize = 0x0;
const PROT_READ: usize = 0x1;
const PROT_WRITE: usize = 0x2;
const PROT_EXEC: usize = 0x4;
const MAP_PRIVATE: usize = 0x02;
const MAP_ANONYMOUS: usize = 0x20;
const SIGSEGV: usize = 11;
const EFAULT: isize = -14;

const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,
};

var proc_sec_buf: [2048]u8 = undefined;
var fault_page_addr: usize = 0;
var segv_handler_hits: usize = 0;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call securityHardeningTestMain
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

inline fn sys2(num: usize, a1: usize, a2: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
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

inline fn sys6(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize, a6: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
          [a6] "{r9}" (a6),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[TINUX_SEC_TEST] FAIL code={d}: {s}\n", .{ code, msg }) catch "[TINUX_SEC_TEST] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

export fn sigsegvRecoveryHandler(sig: i32) callconv(.c) void {
    if (sig != @as(i32, @intCast(SIGSEGV))) return;
    segv_handler_hits += 1;
    if (fault_page_addr != 0) {
        _ = sys3(SYS_MPROTECT, fault_page_addr, 4096, PROT_READ | PROT_WRITE);
    }
}

export fn securityHardeningTestMain() callconv(.c) noreturn {
    // -------------------------------------------------------------------------
    // Suite 1: Non-Executable User Stack (NX)
    // -------------------------------------------------------------------------
    {
        var stack_code: [16]u8 align(16) = @splat(0x90);
        stack_code[0] = 0xC3; // ret
        const pid = sys0(SYS_FORK);
        check(pid >= 0, 10, "Suite 1 fork failed");
        if (pid == 0) {
            const func: *const fn () callconv(.c) void = @ptrCast(&stack_code);
            func();
            _ = sys1(SYS_EXIT_GROUP, 99);
            unreachable;
        }
        var st: i32 = 0;
        check(sys4(SYS_WAIT4, @intCast(pid), @intFromPtr(&st), 0, 0) == pid, 11, "Suite 1 wait4 failed");
        check((st & 0x7F) == SIGSEGV, 12, "Suite 1 stack execution was NOT blocked with SIGSEGV");
        writeStdout("  [PASS] Suite 1: Non-executable user stack (NX -> SIGSEGV)\n");
    }

    // -------------------------------------------------------------------------
    // Suite 2: Heap/mmap NX & W^X mprotect(PROT_READ | PROT_EXEC) transition
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        check(pg > 0, 20, "Suite 2 mmap failed");
        const addr: usize = @intCast(pg);
        const bytes = @as([*]volatile u8, @ptrFromInt(addr));
        // mov eax, 42; ret
        bytes[0] = 0xB8;
        bytes[1] = 0x2A;
        bytes[2] = 0x00;
        bytes[3] = 0x00;
        bytes[4] = 0x00;
        bytes[5] = 0xC3;

        const p_exec_rw = sys0(SYS_FORK);
        check(p_exec_rw >= 0, 21, "Suite 2 fork1 failed");
        if (p_exec_rw == 0) {
            const fn_rw: *const fn () callconv(.c) u32 = @ptrFromInt(addr);
            _ = fn_rw();
            _ = sys1(SYS_EXIT_GROUP, 98);
            unreachable;
        }
        var st1: i32 = 0;
        check(sys4(SYS_WAIT4, @intCast(p_exec_rw), @intFromPtr(&st1), 0, 0) == p_exec_rw, 22, "Suite 2 wait4 child1 failed");
        check((st1 & 0x7F) == SIGSEGV, 23, "Suite 2 RW- mmap execution was NOT blocked with SIGSEGV");

        check(sys3(SYS_MPROTECT, addr, 4096, PROT_READ | PROT_EXEC) == 0, 24, "Suite 2 mprotect R-X failed");
        const fn_rx: *const fn () callconv(.c) u32 = @ptrFromInt(addr);
        check(fn_rx() == 42, 25, "Suite 2 R-X execution returned wrong value");

        const p_wr_rx = sys0(SYS_FORK);
        check(p_wr_rx >= 0, 26, "Suite 2 fork2 failed");
        if (p_wr_rx == 0) {
            bytes[0] = 0x90;
            _ = sys1(SYS_EXIT_GROUP, 97);
            unreachable;
        }
        var st2: i32 = 0;
        check(sys4(SYS_WAIT4, @intCast(p_wr_rx), @intFromPtr(&st2), 0, 0) == p_wr_rx, 27, "Suite 2 wait4 child2 failed");
        check((st2 & 0x7F) == SIGSEGV, 28, "Suite 2 write to R-X page did NOT fault with SIGSEGV");

        check(sys2(SYS_MUNMAP, addr, 4096) == 0, 29, "Suite 2 munmap failed");
        writeStdout("  [PASS] Suite 2: RW- mmap NX & mprotect(R-X) W^X enforcement\n");
    }

    // -------------------------------------------------------------------------
    // Suite 3: Kernel pointer, unmapped, PROT_NONE & straddling uaccess -> -EFAULT
    // -------------------------------------------------------------------------
    {
        check(sys3(SYS_WRITE, 1, 0xFFFF_8880_0000_0000, 16) == EFAULT, 30, "Suite 3 HHDM write did not return EFAULT");
        check(sys3(SYS_READ, 0, 0x0000_0000_0010_0000, 16) == EFAULT, 31, "Suite 3 kernel-id read did not return EFAULT");
        check(sys4(SYS_OPENAT, @bitCast(AT_FDCWD), 0x0000_0000_5555_0000, O_RDONLY, 0) == EFAULT, 32, "Suite 3 bad openat path did not return EFAULT");

        const pg = sys6(SYS_MMAP, 0, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        check(pg > 0, 33, "Suite 3 mmap failed");
        const base: usize = @intCast(pg);
        const first_ptr = @as([*]volatile u8, @ptrFromInt(base));
        first_ptr[4092] = 'A';
        first_ptr[4093] = 'B';
        first_ptr[4094] = 'C';
        first_ptr[4095] = 'D';
        check(sys3(SYS_MPROTECT, base + 4096, 4096, PROT_NONE) == 0, 34, "Suite 3 mprotect PROT_NONE failed");
        check(sys3(SYS_WRITE, 1, base + 4096, 16) == EFAULT, 35, "Suite 3 PROT_NONE write did not return EFAULT");
        check(sys3(SYS_WRITE, 1, base + 4092, 8) == EFAULT, 36, "Suite 3 straddling write did not return EFAULT");
        check(sys2(SYS_MUNMAP, base, 8192) == 0, 37, "Suite 3 munmap failed");
        writeStdout("  [PASS] Suite 3: SMAP uaccess boundary & PROT_NONE straddle -EFAULT\n");
    }

    // -------------------------------------------------------------------------
    // Suite 4: Non-exec stack signal return via kernel SIGTRAMP_VADDR
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        check(pg > 0, 40, "Suite 4 mmap failed");
        fault_page_addr = @intCast(pg);
        segv_handler_hits = 0;

        const act = KernelSigAction{
            .sa_handler = @intFromPtr(&sigsegvRecoveryHandler),
            .sa_flags = 0,
            .sa_restorer = 0,
            .sa_mask = 0,
        };
        check(sys4(SYS_RT_SIGACTION, SIGSEGV, @intFromPtr(&act), 0, 8) == 0, 41, "Suite 4 rt_sigaction failed");

        const magic: u64 = 0x5A34_CAFE_1234_ABCD;
        asm volatile ("movq %[val], (%[ptr])"
            :
            : [ptr] "{rdi}" (fault_page_addr),
              [val] "{rdx}" (magic),
            : .{ .memory = true }
        );
        check(segv_handler_hits == 1, 42, "Suite 4 signal handler hit mismatch");
        check(@as(*volatile u64, @ptrFromInt(fault_page_addr)).* == magic, 43, "Suite 4 recovery value mismatch");
        check(sys2(SYS_MUNMAP, fault_page_addr, 4096) == 0, 44, "Suite 4 munmap failed");
        writeStdout("  [PASS] Suite 4: Non-exec stack signal return via SIGTRAMP_VADDR\n");
    }

    // -------------------------------------------------------------------------
    // Suite 5: /proc/security Hardware Telemetry Audit
    // -------------------------------------------------------------------------
    {
        const path = "/proc/security\x00";
        const fd_r = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path.ptr), O_RDONLY, 0);
        check(fd_r >= 0, 50, "Suite 5 open /proc/security failed");
        const fd: usize = @intCast(fd_r);
        const nr = sys3(SYS_READ, fd, @intFromPtr(&proc_sec_buf), proc_sec_buf.len);
        _ = sys1(SYS_CLOSE, fd);
        check(nr > 0, 51, "Suite 5 read /proc/security failed");
        const doc = proc_sec_buf[0..@intCast(nr)];

        const required = [_][]const u8{
            "cr0_wp: 1",
            "efer_nxe: 1",
            "cr4_smep: 1",
            "cr4_smap: 1",
            "ap_hardened_cpus: 2",
            "kernel_wx_violations: 0",
            "selftest_ran: 1",
            "selftest_wp_ro_blocked: 1",
            "selftest_smap_blocked: 1",
            "selftest_smep_blocked: 1",
            "selftest_kstack_guard_blocked: 1",
            "selftest_uaccess_efault_recovered: 1",
        };
        for (required, 0..) |needle, i| {
            check(std.mem.find(u8, doc, needle) != null, 52 + i, needle);
        }
        writeStdout("  [PASS] Suite 5: /proc/security live telemetry audit passed\n");
    }

    writeStdout("[TINUX_SEC_TEST] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
