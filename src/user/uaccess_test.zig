// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 Framekernel uaccess TCB and modular Linux personality verifier for TASK-022.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_STAT: usize = 4;
const SYS_FSTAT: usize = 5;
const SYS_MMAP: usize = 9;
const SYS_BRK: usize = 12;
const SYS_RT_SIGACTION: usize = 13;
const SYS_IOCTL: usize = 16;
const SYS_NANOSLEEP: usize = 35;
const SYS_GETPID: usize = 39;
const SYS_SENDTO: usize = 44;
const SYS_RECVFROM: usize = 45;
const SYS_SOCKETPAIR: usize = 53;
const SYS_FORK: usize = 57;
const SYS_EXECVE: usize = 59;
const SYS_WAIT4: usize = 61;
const SYS_UNAME: usize = 63;
const SYS_GETCWD: usize = 79;
const SYS_GETTIMEOFDAY: usize = 96;
const SYS_CLOCK_GETTIME: usize = 228;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_EPOLL_CREATE1: usize = 291;
const SYS_PIPE2: usize = 293;
const SYS_GETRANDOM: usize = 318;

const EFAULT: isize = -14;
const ENAMETOOLONG: isize = -36;

const PROT_READ: usize = 0x1;
const PROT_WRITE: usize = 0x2;
const MAP_PRIVATE: usize = 0x02;
const MAP_FIXED: usize = 0x10;
const MAP_ANONYMOUS: usize = 0x20;
const TIOCGWINSZ: usize = 0x5413;
const AF_UNIX: usize = 1;
const SOCK_STREAM: usize = 1;

const Winsize = extern struct {
    ws_row: u16 = 0,
    ws_col: u16 = 0,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

const LinuxTimespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

const LinuxTimeval = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i64 = 0,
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
        \\ call uaccessTestMain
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

fn puts(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    puts("[UACCESS_FAIL] ");
    puts(msg);
    puts("\n");
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn assertEq(actual: isize, expected: isize, code: usize, msg: []const u8) void {
    if (actual != expected) fail(code, msg);
}

export fn uaccessTestMain() callconv(.c) noreturn {
    var st_buf: [144]u8 = undefined;

    // 1. NULL / low-guard pointers return -EFAULT
    assertEq(sys3(SYS_WRITE, 1, 0, 8), EFAULT, 1, "write(NULL) != -EFAULT");
    assertEq(sys3(SYS_WRITE, 1, 0x100, 8), EFAULT, 2, "write(0x100) != -EFAULT");
    assertEq(sys3(SYS_READ, 0, 0x100, 8), EFAULT, 3, "read(0x100) != -EFAULT");
    assertEq(sys2(SYS_STAT, 0, @intFromPtr(&st_buf)), EFAULT, 4, "stat(NULL path) != -EFAULT");
    assertEq(sys2(SYS_STAT, @intFromPtr("/etc/motd"), 0x100), EFAULT, 5, "stat(low buf) != -EFAULT");

    // 2. Non-canonical / kernel high-half pointers return -EFAULT
    assertEq(sys3(SYS_WRITE, 1, 0x0000_8000_0000_0000, 8), EFAULT, 6, "write(non-canon) != -EFAULT");
    assertEq(sys3(SYS_WRITE, 1, 0xFFFF_8000_0000_0000, 8), EFAULT, 7, "write(kernel) != -EFAULT");

    // 3. Integer-overflow buffer crosses canonical limit -> -EFAULT
    assertEq(sys3(SYS_WRITE, 1, 0x0000_7FFF_FFFF_F000, 8192), EFAULT, 8, "write(overflow) != -EFAULT");

    // 4. Page-straddling buffer ending in unmapped guard page -> -EFAULT
    const guarded_base: usize = 0x3000_0000;
    assertEq(
        sys6(SYS_MMAP, guarded_base, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, @bitCast(@as(isize, -1)), 0),
        @intCast(guarded_base),
        9,
        "mmap guarded_base failed",
    );
    assertEq(sys3(SYS_WRITE, 1, guarded_base + 0xFF8, 32), EFAULT, 10, "write straddling unmapped page != -EFAULT");

    // 5. Read-only PROT_READ mapping: kernel read (copyFromUser) allowed, kernel write (copyToUser) -> -EFAULT
    var pipe_fds: [2]i32 = .{ -1, -1 };
    assertEq(sys2(SYS_PIPE2, @intFromPtr(&pipe_fds), 0), 0, 11, "pipe2 failed");
    const rfd: usize = @intCast(pipe_fds[0]);
    const wfd: usize = @intCast(pipe_fds[1]);
    assertEq(sys3(SYS_WRITE, wfd, @intFromPtr("TINUX_PIPE_DATA!"), 16), 16, 12, "pipe write failed");

    const ro_map = sys6(SYS_MMAP, 0, 4096, PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
    if (ro_map < 0) fail(13, "mmap PROT_READ failed");
    const ro_addr: usize = @intCast(ro_map);

    assertEq(sys3(SYS_READ, rfd, ro_addr, 16), EFAULT, 14, "read into PROT_READ page != -EFAULT");
    assertEq(sys3(SYS_WRITE, wfd, ro_addr, 16), 16, 15, "write from PROT_READ page failed");

    // 6. Unaligned struct copies (addr | 1) must succeed cleanly
    var uts_raw: [512]u8 align(16) = @splat(0);
    assertEq(sys1(SYS_UNAME, @intFromPtr(&uts_raw) + 1), 0, 16, "unaligned uname failed");
    if (!std.mem.eql(u8, uts_raw[1..6], "Linux")) fail(17, "unaligned uname payload mismatch");

    var ts_raw: [32]u8 align(16) = @splat(0);
    assertEq(sys2(SYS_CLOCK_GETTIME, 1, @intFromPtr(&ts_raw) + 1), 0, 18, "unaligned clock_gettime failed");

    var pipe_unaligned: [16]u8 align(16) = @splat(0);
    assertEq(sys2(SYS_PIPE2, @intFromPtr(&pipe_unaligned) + 1, 0), 0, 19, "unaligned pipe2 failed");
    var pfds2: [2]i32 = undefined;
    @memcpy(std.mem.asBytes(&pfds2), pipe_unaligned[1..9]);
    if (pfds2[0] < 0 or pfds2[1] < 0) fail(20, "unaligned pipe2 invalid fds");
    _ = sys1(SYS_CLOSE, @intCast(pfds2[0]));
    _ = sys1(SYS_CLOSE, @intCast(pfds2[1]));

    // 7. Zero-length read/write preserves POSIX 0
    assertEq(sys3(SYS_READ, rfd, 0, 0), 0, 21, "zero-len read != 0");
    assertEq(sys3(SYS_WRITE, wfd, 0, 0), 0, 22, "zero-len write != 0");
    _ = sys1(SYS_CLOSE, rfd);
    _ = sys1(SYS_CLOSE, wfd);

    // 8. Overlong C-string returns -ENAMETOOLONG (-36)
    var long_path: [300]u8 = @splat('a');
    assertEq(sys3(SYS_OPEN, @intFromPtr(&long_path), 0, 0), ENAMETOOLONG, 23, "open overlong path != -ENAMETOOLONG");
    assertEq(sys2(SYS_STAT, @intFromPtr(&long_path), @intFromPtr(&st_buf)), ENAMETOOLONG, 24, "stat overlong path != -ENAMETOOLONG");

    // 9. Invalid argv / envp pointers in execve return -EFAULT without crash
    assertEq(sys3(SYS_EXECVE, @intFromPtr("/bin/sh"), 0xFFFF_8000_0000_0000, 0), EFAULT, 25, "execve bad argv != -EFAULT");
    var bad_argv: [2]usize = .{ 0xFFFF_8000_0000_0000, 0 };
    assertEq(sys3(SYS_EXECVE, @intFromPtr("/bin/sh"), @intFromPtr(&bad_argv), 0), EFAULT, 26, "execve bad argv[0] != -EFAULT");
    assertEq(sys3(SYS_EXECVE, @intFromPtr("/bin/sh"), 0, 0xFFFF_8000_0000_0000), EFAULT, 27, "execve bad envp != -EFAULT");

    // 10. ioctl TIOCGWINSZ rejects invalid/RO pointers and succeeds on valid user struct
    assertEq(sys3(SYS_IOCTL, 1, TIOCGWINSZ, ro_addr), EFAULT, 28, "ioctl RO winsize != -EFAULT");
    assertEq(sys3(SYS_IOCTL, 1, TIOCGWINSZ, 0x2000), EFAULT, 29, "ioctl unmapped winsize != -EFAULT");
    var ws = Winsize{};
    assertEq(sys3(SYS_IOCTL, 1, TIOCGWINSZ, @intFromPtr(&ws)), 0, 30, "ioctl TIOCGWINSZ failed");
    if (ws.ws_row != 24 or ws.ws_col != 80) fail(31, "ioctl winsize unexpected dimensions");

    // 11. Cross-domain smoke checks across all 6 personality modules
    // 11a. sys_fs: openat/fstat/read/getcwd/close
    const motd_fd = sys4(SYS_OPENAT, @bitCast(@as(isize, -100)), @intFromPtr("/etc/motd"), 0, 0);
    if (motd_fd < 0) fail(32, "openat /etc/motd failed");
    assertEq(sys2(SYS_FSTAT, @intCast(motd_fd), @intFromPtr(&st_buf)), 0, 33, "fstat /etc/motd failed");
    var motd_buf: [64]u8 = @splat(0);
    const motd_n = sys3(SYS_READ, @intCast(motd_fd), @intFromPtr(&motd_buf), motd_buf.len);
    if (motd_n <= 0) fail(34, "read /etc/motd failed");
    _ = sys1(SYS_CLOSE, @intCast(motd_fd));
    var cwd_buf: [64]u8 = @splat(0);
    if (sys2(SYS_GETCWD, @intFromPtr(&cwd_buf), cwd_buf.len) <= 0) fail(35, "getcwd failed");

    // 11b. sys_mm: brk + rw anonymous mmap
    const cur_brk = sys1(SYS_BRK, 0);
    if (cur_brk <= 0) fail(36, "brk(0) failed");
    const rw_map = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
    if (rw_map < 0) fail(37, "rw mmap failed");
    const rw_ptr = @as(*volatile u64, @ptrFromInt(@as(usize, @intCast(rw_map))));
    rw_ptr.* = 0x1122_3344_5566_7788;
    if (rw_ptr.* != 0x1122_3344_5566_7788) fail(38, "rw mmap readback failed");

    // 11c. sys_ipc: pipe2 + rt_sigaction + epoll_create1
    const act = KernelSigAction{ .sa_handler = 1 }; // SIG_IGN
    assertEq(sys4(SYS_RT_SIGACTION, 10, @intFromPtr(&act), 0, 8), 0, 39, "rt_sigaction failed");
    const epfd = sys1(SYS_EPOLL_CREATE1, 0);
    if (epfd < 0) fail(40, "epoll_create1 failed");
    _ = sys1(SYS_CLOSE, @intCast(epfd));

    // 11d. sys_net: socketpair AF_UNIX roundtrip
    var sv: [2]i32 = .{ -1, -1 };
    assertEq(sys4(SYS_SOCKETPAIR, AF_UNIX, SOCK_STREAM, 0, @intFromPtr(&sv)), 0, 41, "socketpair failed");
    assertEq(sys6(SYS_SENDTO, @intCast(sv[0]), @intFromPtr("PING"), 4, 0, 0, 0), 4, 42, "socketpair send failed");
    var srx: [8]u8 = @splat(0);
    assertEq(sys6(SYS_RECVFROM, @intCast(sv[1]), @intFromPtr(&srx), srx.len, 0, 0, 0), 4, 43, "socketpair recv failed");
    if (!std.mem.eql(u8, srx[0..4], "PING")) fail(44, "socketpair payload mismatch");
    _ = sys1(SYS_CLOSE, @intCast(sv[0]));
    _ = sys1(SYS_CLOSE, @intCast(sv[1]));

    // 11e. sys_time: gettimeofday + nanosleep
    var tv = LinuxTimeval{};
    assertEq(sys2(SYS_GETTIMEOFDAY, @intFromPtr(&tv), 0), 0, 45, "gettimeofday failed");
    const sleep_req = LinuxTimespec{ .tv_sec = 0, .tv_nsec = 1_000_000 };
    assertEq(sys2(SYS_NANOSLEEP, @intFromPtr(&sleep_req), 0), 0, 46, "nanosleep failed");

    // 11f. sys_proc: getpid, getrandom, fork + wait4
    if (sys0(SYS_GETPID) <= 0) fail(47, "getpid failed");
    var rnd: [16]u8 = @splat(0);
    assertEq(sys3(SYS_GETRANDOM, @intFromPtr(&rnd), rnd.len, 0), 16, 48, "getrandom failed");
    const cpid = sys0(SYS_FORK);
    if (cpid < 0) fail(49, "fork failed");
    if (cpid == 0) {
        _ = sys1(SYS_EXIT_GROUP, 42);
        unreachable;
    }
    var wstatus: i32 = 0;
    assertEq(sys4(SYS_WAIT4, @intCast(cpid), @intFromPtr(&wstatus), 0, 0), cpid, 50, "wait4 failed");
    if (((wstatus >> 8) & 0xFF) != 42) fail(51, "wait4 child status mismatch");

    puts("[TINUX_UACCESS] Framekernel uaccess boundary & modular Linux personality verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
