// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Ring 3 TASK-035 verifier: Capability bitsets, bounding set,
// no_new_privs, UTS/PID/Mount namespaces, chroot jail, chained seccomp
// syscall policy filter (ERRNO + SIGSYS), and /proc/domain telemetry.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_SOCKET: usize = 41;
const SYS_BIND: usize = 49;
const SYS_FORK: usize = 57;
const SYS_WAIT4: usize = 61;
const SYS_KILL: usize = 62;
const SYS_UNAME: usize = 63;
const SYS_GETCWD: usize = 79;
const SYS_MKDIR: usize = 83;
const SYS_GETPID: usize = 39;
const SYS_GETPPID: usize = 110;
const SYS_CAPGET: usize = 125;
const SYS_CAPSET: usize = 126;
const SYS_PRCTL: usize = 157;
const SYS_CHROOT: usize = 161;
const SYS_MOUNT: usize = 165;
const SYS_UMOUNT2: usize = 166;
const SYS_SETHOSTNAME: usize = 170;
const SYS_SETDOMAINNAME: usize = 171;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_UNSHARE: usize = 272;
const SYS_SECCOMP: usize = 317;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const O_WRONLY: usize = 1;
const O_CREAT: usize = 0o100;

const AF_INET: usize = 2;
const SOCK_DGRAM: usize = 2;
const SOCK_RAW: usize = 3;

const SIGSYS: i32 = 31;

const EPERM: isize = -1;
const ENOENT: isize = -2;
const ESRCH: isize = -3;
const EACCES: isize = -13;
const EEXIST: isize = -17;
const EINVAL: isize = -22;
const EROFS: isize = -30;

const CLONE_NEWNS: usize = 0x0002_0000;
const CLONE_NEWUTS: usize = 0x0400_0000;
const CLONE_NEWPID: usize = 0x2000_0000;

const MS_RDONLY: usize = 0x1;
const MS_BIND: usize = 0x1000;

const PR_GET_SECCOMP: usize = 21;
const PR_SET_SECCOMP: usize = 22;
const PR_CAPBSET_READ: usize = 23;
const PR_CAPBSET_DROP: usize = 24;
const PR_SET_NO_NEW_PRIVS: usize = 38;
const PR_GET_NO_NEW_PRIVS: usize = 39;

const LINUX_CAPABILITY_VERSION_3: u32 = 0x20080522;
const SECCOMP_MODE_STRICT: usize = 1;
const SECCOMP_MODE_FILTER: usize = 2;
const SECCOMP_SET_MODE_STRICT: usize = 0;
const SECCOMP_SET_MODE_FILTER: usize = 1;
const TINUX_POLICY_MAGIC: u32 = 0x5450_4F4C;

const CAP_NET_BIND_SERVICE: u6 = 10;
const CAP_NET_RAW: u6 = 13;
const CAP_SYS_CHROOT: u6 = 18;
const CAP_SYS_ADMIN: u6 = 21;

const CapUserHeader = extern struct {
    version: u32 = 0,
    pid: i32 = 0,
};

const CapUserData = extern struct {
    effective: u32 = 0,
    permitted: u32 = 0,
    inheritable: u32 = 0,
};

const PolicyRule = extern struct {
    syscall_nr: u32 = 0,
    action: u16 = 0,
    errno_val: u16 = 0,
};

const TinuxSyscallPolicy = extern struct {
    magic: u32 = TINUX_POLICY_MAGIC,
    version: u32 = 1,
    default_action: u16 = 0,
    default_errno: u16 = 1,
    rule_count: u32 = 0,
    rules_ptr: u64 = 0,
};

const UtsName = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),
};

const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};

var uts_parent: UtsName = .{};
var uts_child: UtsName = .{};
var io_buf: [1024]u8 = undefined;
var cwd_buf: [256]u8 = undefined;
var wait_status: i32 = 0;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call securityDomainTestMain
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

inline fn sys5(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[TINUX_DOMAIN_TEST] FAIL code={d}: {s}\n", .{ code, msg }) catch "[TINUX_DOMAIN_TEST] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn cstrLen(buf: []const u8) usize {
    return std.mem.findScalar(u8, buf, 0) orelse buf.len;
}

fn cstrEql(buf: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, buf[0..cstrLen(buf)], expected);
}

fn waitChildExitOk(pid: isize, fail_base: usize, name: []const u8) void {
    wait_status = 0;
    const rc = sys4(SYS_WAIT4, @bitCast(pid), @intFromPtr(&wait_status), 0, 0);
    check(rc == pid, fail_base, name);
    check((wait_status & 0x7F) == 0, fail_base + 1, name);
    const code = (wait_status >> 8) & 0xFF;
    check(code == 0, fail_base + 2, name);
}

fn mkdirOk(path: [*:0]const u8) void {
    const r = sys2(SYS_MKDIR, @intFromPtr(path), 0o755);
    check(r == 0 or r == EEXIST, 400, "mkdir");
}

fn writeFile(path: [*:0]const u8, data: []const u8) void {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_CREAT | O_WRONLY, 0o644);
    check(fd >= 0, 401, "create file");
    const ufd: usize = @intCast(fd);
    const wr = sys3(SYS_WRITE, ufd, @intFromPtr(data.ptr), data.len);
    check(wr == @as(isize, @intCast(data.len)), 402, "write file");
    _ = sys1(SYS_CLOSE, ufd);
}

fn readFileIntoIoBuf(path: [*:0]const u8) isize {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_RDONLY, 0);
    if (fd < 0) return fd;
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_READ, ufd, @intFromPtr(&io_buf), io_buf.len);
    _ = sys1(SYS_CLOSE, ufd);
    return n;
}

fn testSuite1Capabilities() void {
    var hdr = CapUserHeader{ .version = 0x19980330, .pid = 0 };
    var data: [2]CapUserData = @splat(.{});
    check(sys2(SYS_CAPGET, @intFromPtr(&hdr), @intFromPtr(&data)) == EINVAL, 10, "capget bad version");
    check(hdr.version == LINUX_CAPABILITY_VERSION_3, 11, "capget writes v3");
    check(sys2(SYS_CAPGET, @intFromPtr(&hdr), @intFromPtr(&data)) == 0, 12, "capget v3");

    const pid = sys0(SYS_FORK);
    check(pid >= 0, 13, "suite1 fork");
    if (pid == 0) {
        var chdr = CapUserHeader{ .version = LINUX_CAPABILITY_VERSION_3, .pid = 0 };
        var cdata: [2]CapUserData = @splat(.{});
        check(sys2(SYS_CAPGET, @intFromPtr(&chdr), @intFromPtr(&cdata)) == 0, 14, "child capget");

        const drop_mask: u32 = (@as(u32, 1) << @intCast(CAP_NET_BIND_SERVICE)) |
            (@as(u32, 1) << @intCast(CAP_NET_RAW)) |
            (@as(u32, 1) << @intCast(CAP_SYS_CHROOT)) |
            (@as(u32, 1) << @intCast(CAP_SYS_ADMIN));
        const saved_prm = cdata[0].permitted;
        cdata[0].effective &= ~drop_mask;
        cdata[0].permitted &= ~drop_mask;
        check(sys2(SYS_CAPSET, @intFromPtr(&chdr), @intFromPtr(&cdata)) == 0, 15, "capset drop");

        // Escalation attempt must fail with -EPERM
        cdata[0].permitted = saved_prm;
        cdata[0].effective = saved_prm;
        check(sys2(SYS_CAPSET, @intFromPtr(&chdr), @intFromPtr(&cdata)) == EPERM, 16, "capset re-add blocked");

        // Privilege-gated syscalls must fail once caps are dropped
        check(sys2(SYS_SETHOSTNAME, @intFromPtr("badhost".ptr), 7) == EPERM, 17, "sethostname EPERM");
        check(sys1(SYS_CHROOT, @intFromPtr("/".ptr)) == EPERM, 18, "chroot EPERM");
        check(sys1(SYS_UNSHARE, CLONE_NEWUTS) == EPERM, 19, "unshare EPERM");
        check(sys3(SYS_SOCKET, AF_INET, SOCK_RAW, 1) == EPERM, 20, "raw socket EPERM");

        const udp_fd = sys3(SYS_SOCKET, AF_INET, SOCK_DGRAM, 0);
        check(udp_fd >= 0, 21, "dgram socket ok");
        var sa = SockAddrIn{
            .sin_family = AF_INET,
            .sin_port = @byteSwap(@as(u16, 80)),
            .sin_addr = 0,
        };
        check(sys3(SYS_BIND, @intCast(udp_fd), @intFromPtr(&sa), @sizeOf(SockAddrIn)) == EACCES, 22, "priv port bind EACCES");
        _ = sys1(SYS_CLOSE, @intCast(udp_fd));

        // Reset CAP_SETPCAP check in fresh drop: bounding set drop requires CAP_SETPCAP or CAP_SYS_ADMIN
        check(sys5(SYS_PRCTL, PR_CAPBSET_DROP, CAP_NET_RAW, 0, 0, 0) == 0, 23, "prctl capbset drop");
        check(sys5(SYS_PRCTL, PR_CAPBSET_READ, CAP_NET_RAW, 0, 0, 0) == 0, 24, "prctl capbset read=0");

        check(sys5(SYS_PRCTL, PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 0, 25, "nnp initially 0");
        check(sys5(SYS_PRCTL, PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0, 26, "nnp set=1");
        check(sys5(SYS_PRCTL, PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1, 27, "nnp get=1");

        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    waitChildExitOk(pid, 28, "suite1 child");
    writeStdout("[DOMAIN_S1] Capabilities & no_new_privs OK\n");
}

fn testSuite2UtsNamespace() void {
    check(sys1(SYS_UNAME, @intFromPtr(&uts_parent)) == 0, 100, "parent uname before");
    check(cstrEql(&uts_parent.nodename, "tinux"), 101, "parent initial nodename");

    const pid = sys0(SYS_FORK);
    check(pid >= 0, 102, "suite2 fork");
    if (pid == 0) {
        check(sys1(SYS_UNSHARE, CLONE_NEWUTS) == 0, 103, "unshare CLONE_NEWUTS");
        const new_host = "container-alpha";
        const new_dom = "tinux.local";
        check(sys2(SYS_SETHOSTNAME, @intFromPtr(new_host.ptr), new_host.len) == 0, 104, "sethostname");
        check(sys2(SYS_SETDOMAINNAME, @intFromPtr(new_dom.ptr), new_dom.len) == 0, 105, "setdomainname");
        check(sys1(SYS_UNAME, @intFromPtr(&uts_child)) == 0, 106, "child uname");
        check(cstrEql(&uts_child.nodename, new_host), 107, "child nodename isolated");
        check(cstrEql(&uts_child.domainname, new_dom), 108, "child domainname isolated");
        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    waitChildExitOk(pid, 109, "suite2 child");

    uts_parent = .{};
    check(sys1(SYS_UNAME, @intFromPtr(&uts_parent)) == 0, 112, "parent uname after");
    check(cstrEql(&uts_parent.nodename, "tinux"), 113, "parent nodename preserved");
    check(cstrEql(&uts_parent.domainname, "(none)"), 114, "parent domainname preserved");
    writeStdout("[DOMAIN_S2] UTS namespace isolation OK\n");
}

fn testSuite3PidNamespace() void {
    const host_pid = sys0(SYS_GETPID);
    check(host_pid > 1, 200, "host pid > 1");

    const outer = sys0(SYS_FORK);
    check(outer >= 0, 201, "suite3 fork outer");
    if (outer == 0) {
        check(sys1(SYS_UNSHARE, CLONE_NEWPID) == 0, 202, "unshare CLONE_NEWPID");
        const init_child = sys0(SYS_FORK);
        check(init_child >= 0, 203, "fork ns init");
        if (init_child == 0) {
            check(sys0(SYS_GETPID) == 1, 204, "ns init vpid == 1");
            check(sys0(SYS_GETPPID) == 0, 205, "ns init vppid == 0");
            // Host parent PID outside namespace must be invisible to kill()
            check(sys2(SYS_KILL, @bitCast(host_pid), 0) == ESRCH, 206, "cross-ns kill ESRCH");

            const grand = sys0(SYS_FORK);
            check(grand >= 0, 207, "fork grandchild");
            if (grand == 0) {
                check(sys0(SYS_GETPID) == 2, 208, "grandchild vpid == 2");
                check(sys0(SYS_GETPPID) == 1, 209, "grandchild vppid == 1");
                _ = sys1(SYS_EXIT_GROUP, 0);
                unreachable;
            }
            check(grand == 2, 210, "ns fork returns vpid 2");
            waitChildExitOk(2, 211, "reap grandchild vpid 2");
            // Container PID 1 exiting MUST NOT shut down QEMU
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }
        waitChildExitOk(init_child, 214, "reap ns init");
        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    waitChildExitOk(outer, 217, "suite3 outer");
    writeStdout("[DOMAIN_S3] PID namespace isolation OK\n");
}

fn testSuite4MountNsAndChroot() void {
    mkdirOk("/tmp");
    mkdirOk("/tmp/jail");
    mkdirOk("/tmp/jail/priv");
    mkdirOk("/tmp/ro_src");
    mkdirOk("/tmp/ro_mnt");
    writeFile("/tmp/jail/secret.txt", "JAIL_DATA");
    writeFile("/tmp/host_only.txt", "HOST_ONLY");
    writeFile("/tmp/ro_src/data.txt", "RO_PAYLOAD");

    const pid = sys0(SYS_FORK);
    check(pid >= 0, 410, "suite4 fork");
    if (pid == 0) {
        check(sys1(SYS_UNSHARE, CLONE_NEWNS) == 0, 411, "unshare CLONE_NEWNS");
        const tmpfs_str = "tmpfs";
        check(sys5(SYS_MOUNT, @intFromPtr(tmpfs_str.ptr), @intFromPtr("/tmp/jail/priv".ptr), @intFromPtr(tmpfs_str.ptr), 0, 0) == 0, 412, "mount private tmpfs");
        writeFile("/tmp/jail/priv/inside.txt", "NS_PRIVATE");
        const rn = readFileIntoIoBuf("/tmp/jail/priv/inside.txt");
        check(rn == 10 and std.mem.eql(u8, io_buf[0..10], "NS_PRIVATE"), 413, "read inside tmpfs");

        // MS_BIND | MS_RDONLY test
        check(sys5(SYS_MOUNT, @intFromPtr("/tmp/ro_src".ptr), @intFromPtr("/tmp/ro_mnt".ptr), 0, MS_BIND | MS_RDONLY, 0) == 0, 414, "mount ro bind");
        const ron = readFileIntoIoBuf("/tmp/ro_mnt/data.txt");
        check(ron == 10 and std.mem.eql(u8, io_buf[0..10], "RO_PAYLOAD"), 415, "read ro bind");
        const wfd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/tmp/ro_mnt/w.txt".ptr), O_CREAT | O_WRONLY, 0o644);
        check(wfd == EROFS, 416, "ro bind write EROFS");
        check(sys2(SYS_UMOUNT2, @intFromPtr("/tmp/ro_mnt".ptr), 0) == 0, 417, "umount2 private");

        // Chroot jail test
        check(sys1(SYS_CHROOT, @intFromPtr("/tmp/jail".ptr)) == 0, 418, "chroot /tmp/jail");
        const cwd_len = sys2(SYS_GETCWD, @intFromPtr(&cwd_buf), cwd_buf.len);
        check(cwd_len >= 2 and cstrEql(&cwd_buf, "/"), 419, "chroot cwd=/");

        const sn = readFileIntoIoBuf("/secret.txt");
        check(sn == 9 and std.mem.eql(u8, io_buf[0..9], "JAIL_DATA"), 420, "read /secret.txt inside jail");

        const pn = readFileIntoIoBuf("/priv/inside.txt");
        check(pn == 10 and std.mem.eql(u8, io_buf[0..10], "NS_PRIVATE"), 421, "read /priv/inside.txt inside jail+mntns");

        // Escape traversal cannot reach /tmp/host_only.txt
        check(readFileIntoIoBuf("/../../tmp/host_only.txt") == ENOENT, 422, "chroot blocked .. escape");

        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    waitChildExitOk(pid, 425, "suite4 child");

    // Host namespace must NOT see container's private mount file
    check(readFileIntoIoBuf("/tmp/jail/priv/inside.txt") == ENOENT, 428, "host ns clean");
    writeStdout("[DOMAIN_S4] Mount namespace, RO bind & chroot jail OK\n");
}

fn testSuite5SyscallPolicy() void {
    // Child 1: no_new_privs gate + monotonic chained filter + /proc/domain audit
    const pid1 = sys0(SYS_FORK);
    check(pid1 >= 0, 500, "suite5 fork1");
    if (pid1 == 0) {
        // Drop CAP_SYS_ADMIN so seccomp filter initially requires no_new_privs
        var hdr = CapUserHeader{ .version = LINUX_CAPABILITY_VERSION_3, .pid = 0 };
        var data: [2]CapUserData = @splat(.{});
        check(sys2(SYS_CAPGET, @intFromPtr(&hdr), @intFromPtr(&data)) == 0, 501, "capget");
        const admin_bit: u32 = @as(u32, 1) << @intCast(CAP_SYS_ADMIN);
        data[0].effective &= ~admin_bit;
        data[0].permitted &= ~admin_bit;
        check(sys2(SYS_CAPSET, @intFromPtr(&hdr), @intFromPtr(&data)) == 0, 502, "drop sys_admin");

        const parent_rules = [_]PolicyRule{
            .{ .syscall_nr = @truncate(SYS_UNAME), .action = 1, .errno_val = 1 },
            .{ .syscall_nr = @truncate(SYS_SETHOSTNAME), .action = 2, .errno_val = 0 },
        };
        const p_pol = TinuxSyscallPolicy{
            .default_action = 0,
            .default_errno = 1,
            .rule_count = parent_rules.len,
            .rules_ptr = @intFromPtr(&parent_rules),
        };
        check(sys3(SYS_SECCOMP, SECCOMP_SET_MODE_FILTER, 0, @intFromPtr(&p_pol)) == EACCES, 503, "seccomp requires nnp");
        check(sys5(SYS_PRCTL, PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0, 504, "set nnp");
        check(sys3(SYS_SECCOMP, SECCOMP_SET_MODE_FILTER, 0, @intFromPtr(&p_pol)) == 0, 505, "install parent filter");
        check(sys5(SYS_PRCTL, PR_GET_SECCOMP, 0, 0, 0, 0) == SECCOMP_MODE_FILTER, 506, "get seccomp=2");
        check(sys1(SYS_UNAME, @intFromPtr(&uts_child)) == EPERM, 507, "uname blocked EPERM");

        // Second child filter attempting to ALLOW SYS_UNAME must stay blocked by parent rule!
        const child_rules = [_]PolicyRule{
            .{ .syscall_nr = @truncate(SYS_UNAME), .action = 0, .errno_val = 0 },
        };
        const c_pol = TinuxSyscallPolicy{
            .default_action = 0,
            .default_errno = 1,
            .rule_count = child_rules.len,
            .rules_ptr = @intFromPtr(&child_rules),
        };
        check(sys3(SYS_SECCOMP, SECCOMP_SET_MODE_FILTER, 0, @intFromPtr(&c_pol)) == 0, 508, "install child filter");
        check(sys1(SYS_UNAME, @intFromPtr(&uts_child)) == EPERM, 509, "monotonic filter keeps uname EPERM");

        const dn = readFileIntoIoBuf("/proc/domain");
        check(dn > 0, 510, "read /proc/domain");
        const ds = io_buf[0..@intCast(dn)];
        check(std.mem.findPos(u8, ds, 0, "seccomp_mode: 2") != null, 511, "/proc/domain seccomp_mode=2");
        check(std.mem.findPos(u8, ds, 0, "no_new_privs: 1") != null, 512, "/proc/domain no_new_privs=1");

        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    waitChildExitOk(pid1, 515, "suite5 child1");

    // Child 2: filter kill rule -> SIGSYS (31)
    const pid2 = sys0(SYS_FORK);
    check(pid2 >= 0, 520, "suite5 fork2");
    if (pid2 == 0) {
        const kill_rules = [_]PolicyRule{
            .{ .syscall_nr = @truncate(SYS_GETPPID), .action = 2, .errno_val = 0 },
        };
        const k_pol = TinuxSyscallPolicy{
            .default_action = 0,
            .default_errno = 1,
            .rule_count = kill_rules.len,
            .rules_ptr = @intFromPtr(&kill_rules),
        };
        check(sys3(SYS_SECCOMP, SECCOMP_SET_MODE_FILTER, 0, @intFromPtr(&k_pol)) == 0, 521, "install kill filter");
        _ = sys0(SYS_GETPPID);
        _ = sys1(SYS_EXIT_GROUP, 99);
        unreachable;
    }
    wait_status = 0;
    check(sys4(SYS_WAIT4, @bitCast(pid2), @intFromPtr(&wait_status), 0, 0) == pid2, 522, "wait kill child");
    check((wait_status & 0x7F) == SIGSYS, 523, "filter kill SIGSYS");

    // Child 3: SECCOMP_MODE_STRICT kills disallowed syscall with SIGSYS (31)
    const pid3 = sys0(SYS_FORK);
    check(pid3 >= 0, 524, "suite5 fork3");
    if (pid3 == 0) {
        check(sys5(SYS_PRCTL, PR_SET_SECCOMP, SECCOMP_MODE_STRICT, 0, 0, 0) == 0, 525, "strict seccomp");
        _ = sys0(SYS_GETPID);
        _ = sys1(SYS_EXIT_GROUP, 99);
        unreachable;
    }
    wait_status = 0;
    check(sys4(SYS_WAIT4, @bitCast(pid3), @intFromPtr(&wait_status), 0, 0) == pid3, 526, "wait strict child");
    check((wait_status & 0x7F) == SIGSYS, 527, "strict seccomp SIGSYS");

    writeStdout("[DOMAIN_S5] Seccomp filter chaining & SIGSYS enforcement OK\n");
}

export fn securityDomainTestMain() noreturn {
    testSuite1Capabilities();
    testSuite2UtsNamespace();
    testSuite3PidNamespace();
    testSuite4MountNsAndChroot();
    testSuite5SyscallPolicy();
    writeStdout("[TINUX_DOMAIN_TEST] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
