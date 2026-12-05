// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Ring 3 TASK-037 verifier: Pseudoterminals (/dev/ptmx, /dev/pts/[n],
// TIOCGPTN/TIOCSPTLCK, interactive /bin/sh over PTY, SIGWINCH, Ctrl-C SIGINT,
// /dev/tty ctty routing), ChaCha20 /dev/urandom + getrandom(318), and /sys.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_POLL: usize = 7;
const SYS_RT_SIGACTION: usize = 13;
const SYS_IOCTL: usize = 16;
const SYS_DUP2: usize = 33;
const SYS_NANOSLEEP: usize = 35;
const SYS_GETPID: usize = 39;
const SYS_FORK: usize = 57;
const SYS_EXECVE: usize = 59;
const SYS_WAIT4: usize = 61;
const SYS_SETSID: usize = 112;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_GETRANDOM: usize = 318;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const O_RDWR: usize = 2;

const POLLIN: i16 = 0x0001;
const POLLHUP: i16 = 0x0010;

const EIO: isize = -5;
const EINVAL: isize = -22;

const SIGINT: usize = 2;
const SIGWINCH: usize = 28;
const SA_RESTART: u64 = 0x1000_0000;

const TCGETS: usize = 0x5401;
const TCSETS: usize = 0x5402;
const TIOCSCTTY: usize = 0x540E;
const TIOCSPGRP: usize = 0x5410;
const TIOCGWINSZ: usize = 0x5413;
const TIOCSWINSZ: usize = 0x5414;
const TIOCGPTN: usize = 0x80045430;
const TIOCSPTLCK: usize = 0x40045431;

const KernelTermios = extern struct {
    c_iflag: u32 = 0,
    c_oflag: u32 = 0,
    c_cflag: u32 = 0,
    c_lflag: u32 = 0,
    c_line: u8 = 0,
    c_cc: [19]u8 = @splat(0),
};

const Winsize = extern struct {
    ws_row: u16 = 0,
    ws_col: u16 = 0,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,
};

const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,
};

const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

var master_acc: [2048]u8 = undefined;
var master_chunk: [256]u8 = undefined;
var pts_path_buf: [32]u8 = @splat(0);
var sys_buf: [1024]u8 = undefined;
var rng_a: [64]u8 = undefined;
var rng_b: [64]u8 = undefined;
var rng_gr: [64]u8 = undefined;
var rng_bulk: [512]u8 = undefined;
var wait_status: i32 = 0;
var winch_hits: usize = 0;
var sigint_hits: usize = 0;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call ptyRngSysTestMain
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

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[TINUX_PTY_TEST] FAIL code={d}: {s}\n", .{ code, msg }) catch "[TINUX_PTY_TEST] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn formatPtsPath(ptn: u32) [*:0]const u8 {
    @memset(&pts_path_buf, 0);
    _ = std.fmt.bufPrint(&pts_path_buf, "/dev/pts/{d}", .{ptn}) catch fail(1, "fmt pts");
    return @ptrCast(&pts_path_buf);
}

fn readMasterUntilContains(mfd: usize, needle: []const u8) void {
    var total: usize = 0;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        var pfd = PollFd{ .fd = @intCast(mfd), .events = POLLIN };
        const pr = sys3(SYS_POLL, @intFromPtr(&pfd), 1, 50);
        if (pr > 0 and (pfd.revents & POLLIN) != 0) {
            const n = sys3(SYS_READ, mfd, @intFromPtr(&master_chunk), master_chunk.len);
            if (n > 0) {
                const un: usize = @intCast(n);
                const take = @min(un, master_acc.len - total);
                @memcpy(master_acc[total .. total + take], master_chunk[0..take]);
                total += take;
                if (std.mem.findPos(u8, master_acc[0..total], 0, needle) != null) {
                    return;
                }
            }
        }
    }
    fail(99, needle);
}

fn testSuite1InteractivePtyShell() void {
    const mfd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/dev/ptmx".ptr), O_RDWR, 0);
    check(mfd_s >= 0, 100, "open /dev/ptmx");
    const mfd: usize = @intCast(mfd_s);

    var ptn: u32 = 999;
    check(sys3(SYS_IOCTL, mfd, TIOCGPTN, @intFromPtr(&ptn)) == 0, 101, "TIOCGPTN");
    const pts_z = formatPtsPath(ptn);

    // Slave must fail with -EIO while locked
    check(sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(pts_z), O_RDWR, 0) == EIO, 102, "locked pts EIO");

    var unlock: i32 = 0;
    check(sys3(SYS_IOCTL, mfd, TIOCSPTLCK, @intFromPtr(&unlock)) == 0, 103, "TIOCSPTLCK(0)");

    const sfd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(pts_z), O_RDWR, 0);
    check(sfd_s >= 0, 104, "open unlocked /dev/pts/N");
    const sfd: usize = @intCast(sfd_s);

    // Termios + Winsize ioctl round-trip
    var tio: KernelTermios = .{};
    check(sys3(SYS_IOCTL, sfd, TCGETS, @intFromPtr(&tio)) == 0, 105, "TCGETS");
    check(sys3(SYS_IOCTL, sfd, TCSETS, @intFromPtr(&tio)) == 0, 106, "TCSETS");
    var ws = Winsize{ .ws_row = 40, .ws_col = 120 };
    check(sys3(SYS_IOCTL, mfd, TIOCSWINSZ, @intFromPtr(&ws)) == 0, 107, "TIOCSWINSZ");
    var ws_out: Winsize = .{};
    check(sys3(SYS_IOCTL, sfd, TIOCGWINSZ, @intFromPtr(&ws_out)) == 0, 108, "TIOCGWINSZ");
    check(ws_out.ws_row == 40 and ws_out.ws_col == 120, 109, "winsize mismatch");

    // Spawn interactive /bin/sh child bound to PTY slave
    const pid = sys0(SYS_FORK);
    check(pid >= 0, 110, "fork pty sh");
    if (pid == 0) {
        _ = sys1(SYS_CLOSE, mfd);
        check(sys0(SYS_SETSID) >= 0, 111, "setsid");
        check(sys3(SYS_IOCTL, sfd, TIOCSCTTY, 0) == 0, 112, "TIOCSCTTY");
        _ = sys2(SYS_DUP2, sfd, 0);
        _ = sys2(SYS_DUP2, sfd, 1);
        _ = sys2(SYS_DUP2, sfd, 2);
        if (sfd > 2) _ = sys1(SYS_CLOSE, sfd);

        const sh_path = "/bin/sh";
        const argv = [_]?[*:0]const u8{ sh_path.ptr, null };
        const envp = [_]?[*:0]const u8{ "PATH=/bin", "TERM=vt100", null };
        _ = sys3(SYS_EXECVE, @intFromPtr(sh_path.ptr), @intFromPtr(&argv), @intFromPtr(&envp));
        _ = sys1(SYS_EXIT_GROUP, 127);
        unreachable;
    }
    _ = sys1(SYS_CLOSE, sfd);

    // Wait for /bin/sh banner/prompt, execute echo + exit
    readMasterUntilContains(mfd, "Tinux Shell");
    const cmd1 = "echo PTY_SHELL_ECHO_42\n";
    check(sys3(SYS_WRITE, mfd, @intFromPtr(cmd1.ptr), cmd1.len) == @as(isize, @intCast(cmd1.len)), 113, "write cmd1");
    readMasterUntilContains(mfd, "PTY_SHELL_ECHO_42");
    const cmd2 = "exit 0\n";
    check(sys3(SYS_WRITE, mfd, @intFromPtr(cmd2.ptr), cmd2.len) == @as(isize, @intCast(cmd2.len)), 114, "write cmd2");

    wait_status = 0;
    check(sys4(SYS_WAIT4, @bitCast(pid), @intFromPtr(&wait_status), 0, 0) == pid, 115, "wait4 sh");
    check((wait_status & 0x7F) == 0 and ((wait_status >> 8) & 0xFF) == 0, 116, "sh exit 0");

    // Drain any buffered output then verify POLLHUP and -EIO after slave closes
    var drain_tries: usize = 0;
    while (drain_tries < 16) : (drain_tries += 1) {
        const dr = sys3(SYS_READ, mfd, @intFromPtr(&master_chunk), master_chunk.len);
        if (dr == EIO) break;
    }
    var pfd_hup = PollFd{ .fd = @intCast(mfd), .events = POLLIN };
    check(sys3(SYS_POLL, @intFromPtr(&pfd_hup), 1, 50) >= 1 and (pfd_hup.revents & POLLHUP) != 0, 117, "POLLHUP");
    check(sys3(SYS_READ, mfd, @intFromPtr(&master_chunk), 16) == EIO, 118, "master read EIO after hup");

    _ = sys1(SYS_CLOSE, mfd);
    writeStdout("[PTY_S1] Interactive PTY /bin/sh session, TIOCGPTN/TIOCSPTLCK & hangup OK\n");
}

fn onWinch(_: i32) callconv(.c) void {
    winch_hits += 1;
}

fn onSigint(_: i32) callconv(.c) void {
    sigint_hits += 1;
}

fn testSuite2PtySignalsAndDevTty() void {
    const mfd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/dev/ptmx".ptr), O_RDWR, 0);
    check(mfd_s >= 0, 200, "ptmx2");
    const mfd: usize = @intCast(mfd_s);
    var ptn: u32 = 0;
    check(sys3(SYS_IOCTL, mfd, TIOCGPTN, @intFromPtr(&ptn)) == 0, 201, "ptn2");
    var unlock: i32 = 0;
    check(sys3(SYS_IOCTL, mfd, TIOCSPTLCK, @intFromPtr(&unlock)) == 0, 202, "unlock2");
    const pts_z = formatPtsPath(ptn);
    const sfd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(pts_z), O_RDWR, 0);
    check(sfd_s >= 0, 203, "open slave2");
    const sfd: usize = @intCast(sfd_s);

    const pid = sys0(SYS_FORK);
    check(pid >= 0, 204, "fork2");
    if (pid == 0) {
        _ = sys1(SYS_CLOSE, mfd);
        _ = sys0(SYS_SETSID);
        check(sys3(SYS_IOCTL, sfd, TIOCSCTTY, 0) == 0, 205, "sctty2");
        var my_pg: i32 = @intCast(sys0(SYS_GETPID));
        check(sys3(SYS_IOCTL, sfd, TIOCSPGRP, @intFromPtr(&my_pg)) == 0, 206, "TIOCSPGRP");

        const act_w = KernelSigAction{ .sa_handler = @intFromPtr(&onWinch), .sa_flags = SA_RESTART };
        const act_i = KernelSigAction{ .sa_handler = @intFromPtr(&onSigint), .sa_flags = SA_RESTART };
        check(sys4(SYS_RT_SIGACTION, SIGWINCH, @intFromPtr(&act_w), 0, 8) == 0, 207, "sigaction WINCH");
        check(sys4(SYS_RT_SIGACTION, SIGINT, @intFromPtr(&act_i), 0, 8) == 0, 208, "sigaction INT");

        const tty_fd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/dev/tty".ptr), O_RDWR, 0);
        check(tty_fd_s >= 0, 209, "open /dev/tty");
        const tty_fd: usize = @intCast(tty_fd_s);

        const rdy = "RDY\n";
        _ = sys3(SYS_WRITE, tty_fd, @intFromPtr(rdy.ptr), rdy.len);

        var spins: usize = 0;
        while ((@atomicLoad(usize, &winch_hits, .seq_cst) == 0 or @atomicLoad(usize, &sigint_hits, .seq_cst) == 0) and spins < 200) : (spins += 1) {
            const ts = Timespec{ .tv_sec = 0, .tv_nsec = 10_000_000 };
            _ = sys2(SYS_NANOSLEEP, @intFromPtr(&ts), 0);
        }
        check(@atomicLoad(usize, &winch_hits, .seq_cst) >= 1, 210, "winch received");
        check(@atomicLoad(usize, &sigint_hits, .seq_cst) >= 1, 211, "sigint received");

        const ok = "SIGS_OK\n";
        _ = sys3(SYS_WRITE, tty_fd, @intFromPtr(ok.ptr), ok.len);
        _ = sys1(SYS_CLOSE, tty_fd);
        _ = sys1(SYS_CLOSE, sfd);
        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    _ = sys1(SYS_CLOSE, sfd);

    readMasterUntilContains(mfd, "RDY");
    var nws = Winsize{ .ws_row = 50, .ws_col = 132 };
    check(sys3(SYS_IOCTL, mfd, TIOCSWINSZ, @intFromPtr(&nws)) == 0, 212, "TIOCSWINSZ signal");
    const ctrl_c = [1]u8{0x03};
    check(sys3(SYS_WRITE, mfd, @intFromPtr(&ctrl_c), 1) == 1, 213, "write Ctrl-C");

    // Child writes "SIGS_OK\n" which OPOST|ONLCR expands to "SIGS_OK\r\n"
    readMasterUntilContains(mfd, "SIGS_OK\r\n");

    wait_status = 0;
    check(sys4(SYS_WAIT4, @bitCast(pid), @intFromPtr(&wait_status), 0, 0) == pid, 214, "wait2");
    check((wait_status & 0x7F) == 0 and ((wait_status >> 8) & 0xFF) == 0, 215, "child2 exit 0");
    _ = sys1(SYS_CLOSE, mfd);
    writeStdout("[PTY_S2] Controlling /dev/tty, SIGWINCH, Ctrl-C SIGINT & ONLCR OK\n");
}

fn testSuite3ChaChaRandom() void {
    const ufd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/dev/urandom".ptr), O_RDWR, 0);
    check(ufd_s >= 0, 300, "open /dev/urandom");
    const ufd: usize = @intCast(ufd_s);

    check(sys3(SYS_READ, ufd, @intFromPtr(&rng_a), rng_a.len) == 64, 301, "read rng_a");
    check(sys3(SYS_READ, ufd, @intFromPtr(&rng_b), rng_b.len) == 64, 302, "read rng_b");
    check(!std.mem.eql(u8, &rng_a, &rng_b), 303, "rng blocks distinct");

    const seed = "TINUX_USER_SEED_037";
    check(sys3(SYS_WRITE, ufd, @intFromPtr(seed.ptr), seed.len) == @as(isize, @intCast(seed.len)), 304, "mix seed");
    check(sys3(SYS_READ, ufd, @intFromPtr(&rng_bulk), rng_bulk.len) == 512, 305, "read rng_bulk");
    _ = sys1(SYS_CLOSE, ufd);

    var seen: [256]bool = @splat(false);
    var distinct: usize = 0;
    for (rng_bulk) |b| {
        if (!seen[b]) {
            seen[b] = true;
            distinct += 1;
        }
    }
    check(distinct >= 150, 306, "chacha20 byte diversity");

    check(sys3(SYS_GETRANDOM, @intFromPtr(&rng_gr), rng_gr.len, 0) == 64, 307, "getrandom");
    check(!std.mem.eql(u8, &rng_gr, &rng_a), 308, "getrandom distinct");
    check(sys3(SYS_GETRANDOM, @intFromPtr(&rng_gr), 8, 0xFF) == EINVAL, 309, "getrandom bad flags");

    writeStdout("[PTY_S3] ChaCha20 /dev/urandom & getrandom entropy OK\n");
}

fn readEntireFile(path: [*:0]const u8) []const u8 {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_RDONLY, 0);
    check(fd >= 0, 400, "open sysfs/proc file");
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_READ, ufd, @intFromPtr(&sys_buf), sys_buf.len);
    _ = sys1(SYS_CLOSE, ufd);
    check(n > 0, 401, "read sysfs/proc file");
    return sys_buf[0..@intCast(n)];
}

fn testSuite4SysfsHierarchy() void {
    check(std.mem.eql(u8, readEntireFile("/sys/kernel/ostype"), "Linux\n"), 410, "ostype");
    check(std.mem.eql(u8, readEntireFile("/sys/kernel/osrelease"), "6.6.0-tinux\n"), 411, "osrelease");
    check(std.mem.eql(u8, readEntireFile("/sys/devices/system/cpu/online"), "0-1\n"), 412, "cpu online");
    check(std.mem.eql(u8, readEntireFile("/sys/devices/system/cpu/cpu0/online"), "1\n"), 413, "cpu0 online");
    check(std.mem.eql(u8, readEntireFile("/sys/class/net/lo/operstate"), "up\n"), 414, "lo operstate");
    const mac = readEntireFile("/sys/class/net/eth0/address");
    check(mac.len == 18 and mac[2] == ':' and mac[5] == ':', 415, "eth0 mac");
    const vda_sz = readEntireFile("/sys/class/block/vda/size");
    check(vda_sz.len >= 2 and vda_sz[0] >= '1' and vda_sz[0] <= '9', 416, "vda size");
    check(std.mem.eql(u8, readEntireFile("/sys/class/tty/ptmx/dev"), "5:2\n"), 417, "ptmx dev");
    check(std.mem.eql(u8, readEntireFile("/sys/class/misc/urandom/dev"), "1:9\n"), 418, "urandom dev");

    const mounts = readEntireFile("/proc/mounts");
    check(std.mem.findPos(u8, mounts, 0, "devpts") != null, 419, "mounts devpts");
    check(std.mem.findPos(u8, mounts, 0, "sysfs") != null, 420, "mounts sysfs");

    writeStdout("[PTY_S4] Minimal /sys hierarchy & mounts OK\n");
}

export fn ptyRngSysTestMain() noreturn {
    testSuite1InteractivePtyShell();
    testSuite2PtySignalsAndDevTty();
    testSuite3ChaChaRandom();
    testSuite4SysfsHierarchy();
    writeStdout("[TINUX_PTY_TEST] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
