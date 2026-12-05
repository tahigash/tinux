// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-023 verifier: Dynamic PMM, HHDM, VMA, CoW fork, demand paging, and #PF -> SIGSEGV.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_MMAP: usize = 9;
const SYS_MPROTECT: usize = 10;
const SYS_MUNMAP: usize = 11;
const SYS_RT_SIGACTION: usize = 13;
const SYS_FORK: usize = 57;
const SYS_WAIT4: usize = 61;
const SYS_CLOCK_GETTIME: usize = 228;
const SYS_EXIT_GROUP: usize = 231;
const SYS_PIPE2: usize = 293;

const O_RDONLY: usize = 0;
const ENOMEM: isize = -12;

const PROT_NONE: usize = 0x0;
const PROT_READ: usize = 0x1;
const PROT_WRITE: usize = 0x2;

const MAP_PRIVATE: usize = 0x02;
const MAP_ANONYMOUS: usize = 0x20;

const SIGSEGV: usize = 11;
const CLOCK_MONOTONIC: usize = 1;

const LinuxTimespec = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_nsec: i64 align(1) = 0,
};

const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call cowVmaTestMain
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

fn print(s: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(s.ptr), s.len);
}

fn printNum(n: usize) void {
    var buf: [24]u8 = undefined;
    var i: usize = buf.len;
    var v = n;
    if (v == 0) {
        print("0");
        return;
    }
    while (v > 0) : (i -= 1) {
        buf[i - 1] = @truncate('0' + (v % 10));
        v /= 10;
    }
    print(buf[i..]);
}

fn fail(code: usize, msg: []const u8) noreturn {
    print("[COW_VMA_TEST] FAIL (");
    printNum(code);
    print("): ");
    print(msg);
    print("\n");
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn readMemFreeKb() usize {
    const fd = sys3(SYS_OPEN, @intFromPtr("/proc/meminfo\x00".ptr), O_RDONLY, 0);
    if (fd < 0) fail(10, "Failed to open /proc/meminfo");
    var buf: [256]u8 = @splat(0);
    const n = sys3(SYS_READ, @intCast(fd), @intFromPtr(&buf), buf.len);
    _ = sys1(SYS_CLOSE, @intCast(fd));
    if (n <= 0) fail(11, "Failed to read /proc/meminfo");

    const text = buf[0..@intCast(n)];
    const needle = "MemFree:";
    const pos = std.mem.find(u8, text, needle) orelse fail(12, "MemFree missing from /proc/meminfo");
    var idx = pos + needle.len;
    while (idx < text.len and (text[idx] == ' ' or text[idx] == '\t')) : (idx += 1) {}
    var val: usize = 0;
    while (idx < text.len and text[idx] >= '0' and text[idx] <= '9') : (idx += 1) {
        val = val * 10 + @as(usize, text[idx] - '0');
    }
    return val;
}

noinline fn probeDeepStack(depth: usize, seed: usize) usize {
    var pad: [4096]u8 = undefined;
    pad[0] = @truncate(depth ^ seed);
    pad[pad.len - 1] = @truncate((depth * 3) ^ seed);
    var acc: usize = @as(usize, pad[0]) + @as(usize, pad[pad.len - 1]);
    if (depth > 1) {
        acc += probeDeepStack(depth - 1, seed +% 17);
    }
    return acc +% @as(usize, pad[0]);
}

var g_fault_page: usize = 0;
var g_segv_hits: usize = 0;

export fn sigsegvHandler(sig: i32) callconv(.c) void {
    if (sig != @as(i32, @intCast(SIGSEGV))) return;
    g_segv_hits += 1;
    if (g_fault_page != 0) {
        _ = sys3(SYS_MPROTECT, g_fault_page, 4096, PROT_READ | PROT_WRITE);
    }
}

export fn cowVmaTestMain() callconv(.c) noreturn {
    print("[COW_VMA_TEST] Starting TASK-023 verification suite...\n");

    // -------------------------------------------------------------------------
    // Suite 1: CoW fork memory sharing & write isolation (128 pages = 512 KiB)
    // -------------------------------------------------------------------------
    {
        const pages: usize = 128;
        const size: usize = pages * 4096;
        const map_res = sys6(SYS_MMAP, 0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (map_res < 0) fail(101, "Suite 1 mmap failed");
        const base: usize = @intCast(map_res);

        for (0..pages) |i| {
            const p = @as(*volatile u64, @ptrFromInt(base + i * 4096));
            p.* = 0x5A00_0000_0000_0000 | @as(u64, i * 0x101);
        }

        const free_before = readMemFreeKb();
        const pid = sys0(SYS_FORK);
        if (pid < 0) fail(102, "Suite 1 fork failed");
        if (pid == 0) {
            const free_after_fork = readMemFreeKb();
            if (free_before > free_after_fork and (free_before - free_after_fork) >= 256) {
                fail(103, "Suite 1 CoW fork consumed >= 256 KiB instead of sharing frames");
            }
            for (0..pages) |i| {
                const p = @as(*volatile u64, @ptrFromInt(base + i * 4096));
                const expected: u64 = 0x5A00_0000_0000_0000 | @as(u64, i * 0x101);
                if (p.* != expected) fail(104, "Suite 1 child pattern mismatch");
            }
            // Mutate subset to force CoW write breaks
            for (0..16) |i| {
                const p = @as(*volatile u64, @ptrFromInt(base + i * 4096));
                p.* = 0xC000_1111_0000_0000 | @as(u64, i);
            }
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }

        var st: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(pid), @intFromPtr(&st), 0, 0) != pid) fail(105, "Suite 1 wait4 failed");
        if (((st >> 8) & 0xFF) != 0) fail(106, "Suite 1 child exited non-zero");

        for (0..pages) |i| {
            const p = @as(*volatile u64, @ptrFromInt(base + i * 4096));
            const expected: u64 = 0x5A00_0000_0000_0000 | @as(u64, i * 0x101);
            if (p.* != expected) fail(107, "Suite 1 parent buffer corrupted across CoW fork");
        }
        if (sys2(SYS_MUNMAP, base, size) != 0) fail(108, "Suite 1 munmap failed");
        print("  [PASS] Suite 1: CoW fork memory conservation & write isolation\n");
    }

    // -------------------------------------------------------------------------
    // Suite 2: PMM reference-count reclaim across repeated fork/exit cycles
    // -------------------------------------------------------------------------
    {
        const base_free = readMemFreeKb();
        for (0..4) |_| {
            const pid = sys0(SYS_FORK);
            if (pid < 0) fail(201, "Suite 2 fork failed");
            if (pid == 0) {
                const c_map = sys6(SYS_MMAP, 0, 32 * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
                if (c_map < 0) fail(202, "Suite 2 child mmap failed");
                const c_base: usize = @intCast(c_map);
                for (0..32) |i| {
                    @as(*volatile u64, @ptrFromInt(c_base + i * 4096)).* = 0xBEEF_0000 | i;
                }
                _ = sys1(SYS_EXIT_GROUP, 0);
                unreachable;
            }
            var st: i32 = 0;
            if (sys4(SYS_WAIT4, @intCast(pid), @intFromPtr(&st), 0, 0) != pid) fail(203, "Suite 2 wait4 failed");
        }
        const after_free = readMemFreeKb();
        if (base_free > after_free and (base_free - after_free) > 16) {
            fail(204, "Suite 2 physical frames leaked across fork/exit/wait4");
        }
        print("  [PASS] Suite 2: PMM refcount page reclamation on process exit\n");
    }

    // -------------------------------------------------------------------------
    // Suite 3: CoW + uaccess syscall write isolation
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (pg < 0) fail(301, "Suite 3 mmap failed");
        const buf_addr: usize = @intCast(pg);
        const buf = @as([*]u8, @ptrFromInt(buf_addr))[0..16];
        @memcpy(buf, "PARENT_ORIG_DATA");
        if (!std.mem.eql(u8, buf, "PARENT_ORIG_DATA")) fail(300, "Suite 3 pre-fork copy mismatch");

        var pipe_fds: [2]i32 = .{ -1, -1 };
        if (sys2(SYS_PIPE2, @intFromPtr(&pipe_fds), 0) != 0) fail(302, "Suite 3 pipe2 failed");
        const payload = "CHILD_PIPE_BYTES";
        if (sys3(SYS_WRITE, @intCast(pipe_fds[1]), @intFromPtr(payload.ptr), payload.len) != 16) {
            fail(303, "Suite 3 pipe write failed");
        }

        const pid = sys0(SYS_FORK);
        if (pid < 0) fail(304, "Suite 3 fork failed");
        if (pid == 0) {
            if (!std.mem.eql(u8, buf, "PARENT_ORIG_DATA")) fail(310, "Suite 3 child pre-read mismatch");
            _ = sys1(SYS_CLOSE, @intCast(pipe_fds[1]));
            const rn = sys3(SYS_READ, @intCast(pipe_fds[0]), buf_addr, 16);
            if (rn != 16) fail(305, "Suite 3 child read into CoW page failed");
            if (!std.mem.eql(u8, buf, "CHILD_PIPE_BYTES")) fail(306, "Suite 3 child pipe buffer mismatch");
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }
        if (!std.mem.eql(u8, buf, "PARENT_ORIG_DATA")) fail(311, "Suite 3 parent pre-wait mismatch");
        _ = sys1(SYS_CLOSE, @intCast(pipe_fds[0]));
        _ = sys1(SYS_CLOSE, @intCast(pipe_fds[1]));
        var st: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(pid), @intFromPtr(&st), 0, 0) != pid) fail(307, "Suite 3 wait4 failed");
        if (((st >> 8) & 0xFF) != 0) fail(308, "Suite 3 child failed");
        if (!std.mem.eql(u8, buf, "PARENT_ORIG_DATA")) fail(309, "Suite 3 parent CoW buffer mutated by child syscall");
        _ = sys2(SYS_MUNMAP, buf_addr, 4096);
        print("  [PASS] Suite 3: CoW break inside uaccess sys_read isolation\n");
    }

    // -------------------------------------------------------------------------
    // Suite 4: Lazy anonymous mmap (2 MiB) & uaccess demand paging
    // -------------------------------------------------------------------------
    {
        const size: usize = 512 * 4096; // 2 MiB
        const before_kb = readMemFreeKb();
        const res = sys6(SYS_MMAP, 0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (res < 0) fail(401, "Suite 4 mmap failed");
        const base: usize = @intCast(res);
        const after_kb = readMemFreeKb();
        if (before_kb > after_kb and (before_kb - after_kb) > 32) {
            fail(402, "Suite 4 anonymous mmap eagerly allocated frames");
        }

        // Kernel syscall writing into untouched lazy page must demand-page it cleanly
        const ts_vaddr = base + 10 * 4096;
        if (sys2(SYS_CLOCK_GETTIME, CLOCK_MONOTONIC, ts_vaddr) != 0) fail(403, "Suite 4 uaccess lazy mmap clock_gettime failed");
        const ts_ptr = @as(*const LinuxTimespec, @ptrFromInt(ts_vaddr));
        if (ts_ptr.tv_sec < 0) fail(404, "Suite 4 negative clock value");

        const tail_ptr = @as(*volatile u64, @ptrFromInt(base + 511 * 4096));
        if (tail_ptr.* != 0) fail(405, "Suite 4 demand-paged frame not zero-initialized");
        tail_ptr.* = 0x1357_2468_ACEF_0001;
        if (tail_ptr.* != 0x1357_2468_ACEF_0001) fail(406, "Suite 4 tail demand page readback failed");

        if (sys2(SYS_MUNMAP, base, size) != 0) fail(407, "Suite 4 munmap failed");
        print("  [PASS] Suite 4: Lazy anonymous 2 MiB mmap & uaccess demand paging\n");
    }

    // -------------------------------------------------------------------------
    // Suite 5: User stack demand auto-growth (> 32 KiB initial stack)
    // -------------------------------------------------------------------------
    {
        const sum = probeDeepStack(16, 42); // > 64 KiB stack depth across 16 x 4 KiB frames
        if (sum == 0) fail(501, "Suite 5 impossible stack checksum");
        print("  [PASS] Suite 5: Downward user stack demand growth (> 64 KiB)\n");
    }

    // -------------------------------------------------------------------------
    // Suite 6: Real sys_munmap + #PF -> child SIGSEGV termination
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (pg < 0) fail(601, "Suite 6 mmap failed");
        const target: usize = @intCast(pg);
        @as(*volatile u64, @ptrFromInt(target)).* = 0xAA11;
        if (sys2(SYS_MUNMAP, target, 4096) != 0) fail(602, "Suite 6 munmap failed");

        const pid = sys0(SYS_FORK);
        if (pid < 0) fail(603, "Suite 6 fork failed");
        if (pid == 0) {
            const val = @as(*volatile u64, @ptrFromInt(target)).*;
            _ = sys1(SYS_EXIT_GROUP, @intCast(val & 0x7F));
            unreachable;
        }
        var st: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(pid), @intFromPtr(&st), 0, 0) != pid) fail(604, "Suite 6 wait4 failed");
        if ((st & 0x7F) != SIGSEGV or ((st >> 8) & 0xFF) != 128 + SIGSEGV) {
            fail(605, "Suite 6 unmapped read did not terminate child with SIGSEGV");
        }
        print("  [PASS] Suite 6: sys_munmap + #PF -> SIGSEGV child termination\n");
    }

    // -------------------------------------------------------------------------
    // Suite 7: Real sys_mprotect (PROT_READ, PROT_NONE, PROT_RW, & CoW safety)
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (pg < 0) fail(701, "Suite 7 mmap failed");
        const addr: usize = @intCast(pg);
        const ptr = @as(*volatile u64, @ptrFromInt(addr));
        ptr.* = 0x1122_3344_5566_7788;

        // 7.1 PROT_READ rejects writes with SIGSEGV
        if (sys3(SYS_MPROTECT, addr, 4096, PROT_READ) != 0) fail(702, "Suite 7 mprotect(PROT_READ) failed");
        if (ptr.* != 0x1122_3344_5566_7788) fail(703, "Suite 7 PROT_READ content mismatch");
        const p_ro = sys0(SYS_FORK);
        if (p_ro < 0) fail(704, "Suite 7 fork RO failed");
        if (p_ro == 0) {
            ptr.* = 0xBAD0;
            _ = sys1(SYS_EXIT_GROUP, 99);
            unreachable;
        }
        var st_ro: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(p_ro), @intFromPtr(&st_ro), 0, 0) != p_ro) fail(705, "Suite 7 wait4 RO failed");
        if ((st_ro & 0x7F) != SIGSEGV) fail(706, "Suite 7 write to PROT_READ did not raise SIGSEGV");

        // 7.2 PROT_NONE rejects reads with SIGSEGV, and restoring RW preserves frame data
        if (sys3(SYS_MPROTECT, addr, 4096, PROT_NONE) != 0) fail(707, "Suite 7 mprotect(PROT_NONE) failed");
        const p_none = sys0(SYS_FORK);
        if (p_none < 0) fail(708, "Suite 7 fork PROT_NONE failed");
        if (p_none == 0) {
            _ = ptr.*;
            _ = sys1(SYS_EXIT_GROUP, 98);
            unreachable;
        }
        var st_none: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(p_none), @intFromPtr(&st_none), 0, 0) != p_none) fail(709, "Suite 7 wait4 NONE failed");
        if ((st_none & 0x7F) != SIGSEGV) fail(710, "Suite 7 read of PROT_NONE did not raise SIGSEGV");

        if (sys3(SYS_MPROTECT, addr, 4096, PROT_READ | PROT_WRITE) != 0) fail(711, "Suite 7 mprotect restore RW failed");
        if (ptr.* != 0x1122_3344_5566_7788) fail(712, "Suite 7 PROT_NONE->RW roundtrip lost frame contents");

        // 7.3 CoW child toggling mprotect(PROT_READ) -> mprotect(PROT_RW) MUST NOT bypass CoW!
        const p_cow = sys0(SYS_FORK);
        if (p_cow < 0) fail(713, "Suite 7 fork CoW mprotect failed");
        if (p_cow == 0) {
            if (sys3(SYS_MPROTECT, addr, 4096, PROT_READ) != 0) fail(714, "Child mprotect RO failed");
            if (sys3(SYS_MPROTECT, addr, 4096, PROT_READ | PROT_WRITE) != 0) fail(715, "Child mprotect RW failed");
            ptr.* = 0xDEAD_BEEF_CAFE_0001;
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }
        var st_cow: i32 = 0;
        if (sys4(SYS_WAIT4, @intCast(p_cow), @intFromPtr(&st_cow), 0, 0) != p_cow) fail(716, "Suite 7 wait4 CoW failed");
        if (((st_cow >> 8) & 0xFF) != 0) fail(717, "Suite 7 CoW mprotect child failed");
        if (ptr.* != 0x1122_3344_5566_7788) fail(718, "Suite 7 CoW bypassed by mprotect!");

        // 7.4 Unmapped mprotect must return -ENOMEM (-12)
        if (sys3(SYS_MPROTECT, 0x3F00_0000, 4096, PROT_READ) != ENOMEM) fail(719, "Suite 7 unmapped mprotect did not return -ENOMEM");
        _ = sys2(SYS_MUNMAP, addr, 4096);
        print("  [PASS] Suite 7: sys_mprotect PROT_READ, PROT_NONE, & CoW preservation\n");
    }

    // -------------------------------------------------------------------------
    // Suite 8: Custom Ring 3 SIGSEGV handler recovery + rt_sigreturn
    // -------------------------------------------------------------------------
    {
        const pg = sys6(SYS_MMAP, 0, 4096, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
        if (pg < 0) fail(801, "Suite 8 mmap failed");
        const fault_addr: usize = @intCast(pg);
        g_fault_page = fault_addr;
        g_segv_hits = 0;

        const act = KernelSigAction{
            .sa_handler = @intFromPtr(&sigsegvHandler),
            .sa_flags = 0,
            .sa_restorer = 0,
            .sa_mask = 0,
        };
        if (sys4(SYS_RT_SIGACTION, SIGSEGV, @intFromPtr(&act), 0, 8) != 0) fail(802, "Suite 8 rt_sigaction failed");

        const recovery_magic: u64 = 0x5E6F_CAFE_BABE_1234;
        asm volatile ("movq %[val], (%[ptr])"
            :
            : [ptr] "{rdi}" (fault_addr),
              [val] "{rdx}" (recovery_magic),
            : .{ .memory = true }
        );

        if (g_segv_hits != 1) fail(803, "Suite 8 SIGSEGV handler hit count mismatch");
        const stored = @as(*volatile u64, @ptrFromInt(fault_addr)).*;
        if (stored != recovery_magic) fail(804, "Suite 8 stored value mismatch after rt_sigreturn recovery");
        _ = sys2(SYS_MUNMAP, fault_addr, 4096);
        print("  [PASS] Suite 8: Ring 3 SIGSEGV handler recovery via mprotect + rt_sigreturn\n");
    }

    print("[TINUX_COW_VMA] Dynamic PMM, HHDM, VMA, CoW fork, demand paging & #PF->SIGSEGV verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
