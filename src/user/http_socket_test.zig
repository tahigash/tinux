// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Ring 3 TASK-033 verifier: BSD socket options, SO_REUSEADDR,
// non-blocking connect (-EINPROGRESS/-EALREADY) + epoll, shutdown(SHUT_WR)
// half-close HTTP POST, and epoll multiplexed HTTP/1.1 + UDP + AF_UNIX server.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_SOCKET: usize = 41;
const SYS_CONNECT: usize = 42;
const SYS_ACCEPT: usize = 43;
const SYS_SENDTO: usize = 44;
const SYS_RECVFROM: usize = 45;
const SYS_SHUTDOWN: usize = 48;
const SYS_BIND: usize = 49;
const SYS_LISTEN: usize = 50;
const SYS_GETSOCKNAME: usize = 51;
const SYS_GETPEERNAME: usize = 52;
const SYS_SOCKETPAIR: usize = 53;
const SYS_SETSOCKOPT: usize = 54;
const SYS_GETSOCKOPT: usize = 55;
const SYS_EXIT_GROUP: usize = 231;
const SYS_EPOLL_WAIT: usize = 232;
const SYS_EPOLL_CTL: usize = 233;
const SYS_ACCEPT4: usize = 288;
const SYS_EPOLL_CREATE1: usize = 291;

const AF_UNIX: u16 = 1;
const AF_INET: u16 = 2;
const SOCK_STREAM: usize = 1;
const SOCK_DGRAM: usize = 2;
const SOCK_NONBLOCK: usize = 0x800;
const SOCK_CLOEXEC: usize = 0x80000;

const SOL_SOCKET: usize = 1;
const SO_REUSEADDR: usize = 2;
const SO_TYPE: usize = 3;
const SO_ERROR: usize = 4;
const SO_ACCEPTCONN: usize = 30;
const IPPROTO_TCP: usize = 6;
const TCP_NODELAY: usize = 1;

const SHUT_RD: usize = 0;
const SHUT_WR: usize = 1;

const EPOLLIN: u32 = 0x0001;
const EPOLLOUT: u32 = 0x0004;
const EPOLLERR: u32 = 0x0008;
const EPOLLHUP: u32 = 0x0010;
const EPOLL_CTL_ADD: usize = 1;
const EPOLL_CTL_DEL: usize = 2;
const EPOLL_CTL_MOD: usize = 3;
const EPOLL_CLOEXEC: usize = 0x80000;

const EAGAIN: isize = -11;
const EINVAL: isize = -22;
const EPIPE: isize = -32;
const ENOPROTOOPT: isize = -92;
const EADDRINUSE: isize = -98;
const EALREADY: isize = -114;
const EINPROGRESS: isize = -115;

const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: [4]u8 = .{ 0, 0, 0, 0 },
    sin_zero: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrIn) == 16);
    }
};

const EpollEvent = extern struct {
    events: u32 align(1) = 0,
    data: u64 align(1) = 0,
};

const ConnSlot = struct {
    active: bool = false,
    fd: i32 = -1,
    rx_len: usize = 0,
};

var rx_buf: [65536]u8 = undefined;
var tx_buf: [4096]u8 = undefined;
var ep_events: [32]EpollEvent = undefined;
var client_slots: [8]ConnSlot = @splat(.{});
var client_rx: [8][4096]u8 = undefined;
var client_tx: [8][1024]u8 = undefined;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %rsp, %rdi
        \\ andq $-16, %rsp
        \\ call httpSocketTestMain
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

fn failExit(code: usize) noreturn {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[TINUX_HTTP] FAIL code={d}\n", .{code}) catch "[TINUX_HTTP] FAIL\n";
    writeStdout(msg);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize) void {
    if (!cond) failExit(code);
}

fn getArg(sp: usize, idx: usize) ?[]const u8 {
    const stack_words: [*]const usize = @ptrFromInt(sp);
    const argc = stack_words[0];
    if (idx >= argc) return null;
    const ptr = @as([*:0]const u8, @ptrFromInt(stack_words[1 + idx]));
    return std.mem.span(ptr);
}

fn epollAdd(ep_fd: usize, fd: usize, events: u32, tag: u64) void {
    var ev = EpollEvent{ .events = events, .data = tag };
    check(sys4(SYS_EPOLL_CTL, ep_fd, EPOLL_CTL_ADD, fd, @intFromPtr(&ev)) == 0, 10);
}

fn epollMod(ep_fd: usize, fd: usize, events: u32, tag: u64) void {
    var ev = EpollEvent{ .events = events, .data = tag };
    check(sys4(SYS_EPOLL_CTL, ep_fd, EPOLL_CTL_MOD, fd, @intFromPtr(&ev)) == 0, 11);
}

fn epollDel(ep_fd: usize, fd: usize) void {
    _ = sys4(SYS_EPOLL_CTL, ep_fd, EPOLL_CTL_DEL, fd, 0);
}

fn nbConnectAndWait(ep_fd: usize, ip: [4]u8, port: u16, verify_einprogress: bool) usize {
    const fd_r = sys3(SYS_SOCKET, AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, IPPROTO_TCP);
    check(fd_r >= 0, 20);
    const fd: usize = @intCast(fd_r);

    var one: i32 = 1;
    check(sys5(SYS_SETSOCKOPT, fd, IPPROTO_TCP, TCP_NODELAY, @intFromPtr(&one), 4) == 0, 21);

    var addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, port),
        .sin_addr = ip,
    };

    const rc1 = sys3(SYS_CONNECT, fd, @intFromPtr(&addr), @sizeOf(SockAddrIn));
    if (verify_einprogress) {
        check(rc1 == EINPROGRESS, 22);
        const rc2 = sys3(SYS_CONNECT, fd, @intFromPtr(&addr), @sizeOf(SockAddrIn));
        check(rc2 == EALREADY or rc2 == 0, 23);
    } else {
        check(rc1 == 0 or rc1 == EINPROGRESS, 24);
    }

    if (rc1 == EINPROGRESS) {
        epollAdd(ep_fd, fd, EPOLLOUT | EPOLLERR | EPOLLHUP, fd);
        var connected = false;
        var tries: usize = 0;
        while (!connected and tries < 100) : (tries += 1) {
            const n = sys4(SYS_EPOLL_WAIT, ep_fd, @intFromPtr(&ep_events[0]), ep_events.len, 100);
            if (n < 0) failExit(25);
            const cnt: usize = @intCast(n);
            for (0..cnt) |i| {
                if (ep_events[i].data == fd and (ep_events[i].events & (EPOLLOUT | EPOLLERR | EPOLLHUP)) != 0) {
                    var so_err: i32 = -1;
                    var slen: u32 = 4;
                    check(sys5(SYS_GETSOCKOPT, fd, SOL_SOCKET, SO_ERROR, @intFromPtr(&so_err), @intFromPtr(&slen)) == 0, 26);
                    check(so_err == 0, 27);
                    connected = true;
                }
            }
        }
        check(connected, 28);
        epollDel(ep_fd, fd);
    }

    return fd;
}

fn sendAllNb(ep_fd: usize, fd: usize, data: []const u8) void {
    var off: usize = 0;
    var tries: usize = 0;
    while (off < data.len) : (tries += 1) {
        const w = sys6(SYS_SENDTO, fd, @intFromPtr(data.ptr + off), data.len - off, 0, 0, 0);
        if (w > 0) {
            off += @intCast(w);
            continue;
        }
        if (w == EAGAIN and tries < 100) {
            epollAdd(ep_fd, fd, EPOLLOUT, fd);
            _ = sys4(SYS_EPOLL_WAIT, ep_fd, @intFromPtr(&ep_events[0]), 4, 50);
            epollDel(ep_fd, fd);
            continue;
        }
        failExit(30);
    }
}

fn recvAllUntilEofNb(ep_fd: usize, fd: usize, dst: []u8) usize {
    epollAdd(ep_fd, fd, EPOLLIN | EPOLLHUP, fd);
    defer epollDel(ep_fd, fd);

    var off: usize = 0;
    var tries: usize = 0;
    while (off < dst.len and tries < 200) : (tries += 1) {
        const r = sys6(SYS_RECVFROM, fd, @intFromPtr(dst.ptr + off), dst.len - off, 0, 0, 0);
        if (r > 0) {
            off += @intCast(r);
            continue;
        }
        if (r == 0) break;
        if (r == EAGAIN) {
            _ = sys4(SYS_EPOLL_WAIT, ep_fd, @intFromPtr(&ep_events[0]), 8, 50);
            continue;
        }
        failExit(31);
    }
    return off;
}

fn testBsdSocketSemantics() void {
    const s = sys3(SYS_SOCKET, AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, IPPROTO_TCP);
    check(s >= 0, 40);
    const fd: usize = @intCast(s);
    defer _ = sys1(SYS_CLOSE, fd);

    var val: i32 = 0;
    var vlen: u32 = 4;
    check(sys5(SYS_GETSOCKOPT, fd, SOL_SOCKET, SO_TYPE, @intFromPtr(&val), @intFromPtr(&vlen)) == 0, 41);
    check(val == @as(i32, SOCK_STREAM), 42);

    var one: i32 = 1;
    check(sys5(SYS_SETSOCKOPT, fd, SOL_SOCKET, SO_REUSEADDR, @intFromPtr(&one), 4) == 0, 43);
    val = 0;
    check(sys5(SYS_GETSOCKOPT, fd, SOL_SOCKET, SO_REUSEADDR, @intFromPtr(&val), @intFromPtr(&vlen)) == 0, 44);
    check(val == 1, 45);

    check(sys5(SYS_GETSOCKOPT, fd, SOL_SOCKET, 9999, @intFromPtr(&val), @intFromPtr(&vlen)) == ENOPROTOOPT, 46);

    var addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, 18090),
        .sin_addr = .{ 0, 0, 0, 0 },
    };
    check(sys3(SYS_BIND, fd, @intFromPtr(&addr), @sizeOf(SockAddrIn)) == 0, 47);

    // Non-SO_REUSEADDR socket on same port fails with EADDRINUSE; active LISTEN fails even with SO_REUSEADDR.
    const s2 = sys3(SYS_SOCKET, AF_INET, SOCK_STREAM | SOCK_NONBLOCK, IPPROTO_TCP);
    check(s2 >= 0, 48);
    const fd2: usize = @intCast(s2);
    defer _ = sys1(SYS_CLOSE, fd2);
    check(sys3(SYS_BIND, fd2, @intFromPtr(&addr), @sizeOf(SockAddrIn)) == EADDRINUSE, 49);

    check(sys2(SYS_LISTEN, fd, 4) == 0, 50);
    val = 0;
    check(sys5(SYS_GETSOCKOPT, fd, SOL_SOCKET, SO_ACCEPTCONN, @intFromPtr(&val), @intFromPtr(&vlen)) == 0, 51);
    check(val == 1, 52);

    check(sys5(SYS_SETSOCKOPT, fd2, SOL_SOCKET, SO_REUSEADDR, @intFromPtr(&one), 4) == 0, 53);
    check(sys3(SYS_BIND, fd2, @intFromPtr(&addr), @sizeOf(SockAddrIn)) == EADDRINUSE, 54);

    // accept4 invalid flags and non-blocking EAGAIN
    var peer = SockAddrIn{};
    var plen: u32 = @sizeOf(SockAddrIn);
    check(sys4(SYS_ACCEPT4, fd, @intFromPtr(&peer), @intFromPtr(&plen), 0x1234) == EINVAL, 55);
    check(sys4(SYS_ACCEPT4, fd, @intFromPtr(&peer), @intFromPtr(&plen), SOCK_NONBLOCK | SOCK_CLOEXEC) == EAGAIN, 56);

    // shutdown SHUT_RD enforces EOF on AF_UNIX socketpair
    var sv: [2]i32 = .{ -1, -1 };
    check(sys4(SYS_SOCKETPAIR, AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, @intFromPtr(&sv)) == 0, 57);
    defer _ = sys1(SYS_CLOSE, @intCast(sv[0]));
    defer _ = sys1(SYS_CLOSE, @intCast(sv[1]));
    check(sys2(SYS_SHUTDOWN, @intCast(sv[0]), SHUT_RD) == 0, 58);
    var tiny: [8]u8 = undefined;
    check(sys3(SYS_READ, @intCast(sv[0]), @intFromPtr(&tiny), tiny.len) == 0, 59);

    writeStdout("[HTTP_TEST] BSD sockopt + reuseaddr + accept4 + shutdown OK\n");
}

export fn httpSocketTestMain(sp: usize) callconv(.c) noreturn {
    const port_str = getArg(sp, 1) orelse failExit(1);
    const host_port = std.fmt.parseInt(u16, port_str, 10) catch failExit(2);
    const host_ip = [4]u8{ 10, 0, 3, 2 };

    // 1. BSD socket options & syscall validation
    testBsdSocketSemantics();

    // 2. Prepare epoll and start :8080 HTTP listener BEFORE triggering inbound burst
    const ep_r = sys1(SYS_EPOLL_CREATE1, EPOLL_CLOEXEC);
    check(ep_r >= 0, 60);
    const ep_fd: usize = @intCast(ep_r);
    defer _ = sys1(SYS_CLOSE, ep_fd);

    const srv_r = sys3(SYS_SOCKET, AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, IPPROTO_TCP);
    check(srv_r >= 0, 61);
    const srv_fd: usize = @intCast(srv_r);
    defer _ = sys1(SYS_CLOSE, srv_fd);

    var one: i32 = 1;
    check(sys5(SYS_SETSOCKOPT, srv_fd, SOL_SOCKET, SO_REUSEADDR, @intFromPtr(&one), 4) == 0, 62);
    var bind_addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, 8080),
        .sin_addr = .{ 0, 0, 0, 0 },
    };
    check(sys3(SYS_BIND, srv_fd, @intFromPtr(&bind_addr), @sizeOf(SockAddrIn)) == 0, 63);
    check(sys2(SYS_LISTEN, srv_fd, 16) == 0, 64);

    // 3. Outbound HTTP GET /api/info with explicit non-blocking -EINPROGRESS & -EALREADY
    {
        const fd = nbConnectAndWait(ep_fd, host_ip, host_port, true);
        defer _ = sys1(SYS_CLOSE, fd);

        var peer = SockAddrIn{};
        var plen: u32 = @sizeOf(SockAddrIn);
        check(sys3(SYS_GETPEERNAME, fd, @intFromPtr(&peer), @intFromPtr(&plen)) == 0, 65);
        check(std.mem.bigToNative(u16, peer.sin_port) == host_port, 66);

        const req = "GET /api/info HTTP/1.1\r\nHost: 10.0.3.2\r\nConnection: close\r\n\r\n";
        sendAllNb(ep_fd, fd, req);
        const n = recvAllUntilEofNb(ep_fd, fd, &rx_buf);
        const resp = rx_buf[0..n];
        check(std.mem.indexOf(u8, resp, "HTTP/1.1 200 OK") != null, 67);
        check(std.mem.indexOf(u8, resp, "\"TASK-033\"") != null, 68);
        writeStdout("[HTTP_CLIENT] GET /api/info ok\n");
    }

    // 4. Outbound HTTP POST /api/echo + shutdown(SHUT_WR) half-close + -EPIPE check
    {
        const fd = nbConnectAndWait(ep_fd, host_ip, host_port, false);
        defer _ = sys1(SYS_CLOSE, fd);

        const body = "tinux-halfclose-payload!";
        const req = std.fmt.bufPrint(
            &tx_buf,
            "POST /api/echo HTTP/1.1\r\nHost: 10.0.3.2\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ) catch failExit(69);
        sendAllNb(ep_fd, fd, req);

        check(sys2(SYS_SHUTDOWN, fd, SHUT_WR) == 0, 70);
        const probe = "x";
        check(sys6(SYS_SENDTO, fd, @intFromPtr(probe.ptr), 1, 0, 0, 0) == EPIPE, 71);

        const n = recvAllUntilEofNb(ep_fd, fd, &rx_buf);
        const resp = rx_buf[0..n];
        check(std.mem.indexOf(u8, resp, "HTTP/1.1 200 OK") != null, 72);
        check(std.mem.indexOf(u8, resp, "ECHO:tinux-halfclose-payload!") != null, 73);
        writeStdout("[HTTP_CLIENT] POST /api/echo halfclose ok\n");
    }

    // 5. Register listener + UDP + AF_UNIX sockets in unified epoll
    const udp_r = sys3(SYS_SOCKET, AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    check(udp_r >= 0, 74);
    const udp_fd: usize = @intCast(udp_r);
    defer _ = sys1(SYS_CLOSE, udp_fd);

    var sv: [2]i32 = .{ -1, -1 };
    check(sys4(SYS_SOCKETPAIR, AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, @intFromPtr(&sv)) == 0, 75);
    defer _ = sys1(SYS_CLOSE, @intCast(sv[0]));
    defer _ = sys1(SYS_CLOSE, @intCast(sv[1]));

    const TAG_SRV: u64 = 1000;
    const TAG_UDP: u64 = 1001;
    const TAG_UNIX: u64 = 1002;
    epollAdd(ep_fd, srv_fd, EPOLLIN, TAG_SRV);
    epollAdd(ep_fd, udp_fd, EPOLLOUT, TAG_UDP);
    epollAdd(ep_fd, @intCast(sv[0]), EPOLLIN, TAG_UNIX);
    const unix_msg = "wake";
    check(sys3(SYS_WRITE, @intCast(sv[1]), @intFromPtr(unix_msg.ptr), unix_msg.len) == 4, 76);

    // 6. Trigger 4 concurrent inbound HTTP requests from Python harness
    {
        const fd = nbConnectAndWait(ep_fd, host_ip, host_port, false);
        defer _ = sys1(SYS_CLOSE, fd);
        sendAllNb(ep_fd, fd, "GET /trigger_inbound HTTP/1.1\r\nHost: 10.0.3.2\r\nConnection: close\r\n\r\n");
        const n = recvAllUntilEofNb(ep_fd, fd, &rx_buf);
        check(std.mem.indexOf(u8, rx_buf[0..n], "TRIGGERED") != null, 77);
    }

    // 7. Unified epoll loop serving 4 concurrent inbound HTTP connections + UDP + AF_UNIX
    var served_inbound: usize = 0;
    var udp_seen = false;
    var unix_seen = false;
    var loops: usize = 0;

    while ((served_inbound < 4 or !udp_seen or !unix_seen) and loops < 400) : (loops += 1) {
        const n = sys4(SYS_EPOLL_WAIT, ep_fd, @intFromPtr(&ep_events[0]), ep_events.len, 100);
        if (n < 0) failExit(80);
        const cnt: usize = @intCast(n);
        for (0..cnt) |i| {
            const ev = ep_events[i];
            if (ev.data == TAG_UDP) {
                if ((ev.events & EPOLLOUT) != 0) {
                    udp_seen = true;
                    epollDel(ep_fd, udp_fd);
                }
            } else if (ev.data == TAG_UNIX) {
                var ubuf: [32]u8 = undefined;
                const ur = sys3(SYS_READ, @intCast(sv[0]), @intFromPtr(&ubuf), ubuf.len);
                if (ur == 4 and std.mem.eql(u8, ubuf[0..4], "wake")) {
                    unix_seen = true;
                    epollDel(ep_fd, @intCast(sv[0]));
                }
            } else if (ev.data == TAG_SRV) {
                while (true) {
                    var cli_addr = SockAddrIn{};
                    var alen: u32 = @sizeOf(SockAddrIn);
                    const cfd_r = sys4(SYS_ACCEPT4, srv_fd, @intFromPtr(&cli_addr), @intFromPtr(&alen), SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (cfd_r == EAGAIN) break;
                    if (cfd_r < 0) failExit(81);
                    check(alen == @sizeOf(SockAddrIn) and cli_addr.sin_family == AF_INET, 82);
                    const cfd: i32 = @intCast(cfd_r);
                    var assigned = false;
                    for (&client_slots, 0..) |*slot, sidx| {
                        if (!slot.active) {
                            slot.* = .{ .active = true, .fd = cfd, .rx_len = 0 };
                            epollAdd(ep_fd, @intCast(cfd), EPOLLIN, @intCast(sidx));
                            assigned = true;
                            break;
                        }
                    }
                    check(assigned, 83);
                }
            } else if (ev.data < client_slots.len) {
                const sidx: usize = @intCast(ev.data);
                if (!client_slots[sidx].active) continue;
                const cfd: usize = @intCast(client_slots[sidx].fd);

                while (client_slots[sidx].rx_len < client_rx[sidx].len) {
                    const off = client_slots[sidx].rx_len;
                    const rr = sys6(SYS_RECVFROM, cfd, @intFromPtr(&client_rx[sidx][off]), client_rx[sidx].len - off, 0, 0, 0);
                    if (rr > 0) {
                        client_slots[sidx].rx_len += @intCast(rr);
                        continue;
                    }
                    if (rr == EAGAIN or rr == 0) break;
                    failExit(84);
                }

                const req_data = client_rx[sidx][0..client_slots[sidx].rx_len];
                if (std.mem.indexOf(u8, req_data, "\r\n\r\n") != null) {
                    var wid: u8 = '0';
                    if (std.mem.indexOf(u8, req_data, "/worker/")) |wpos| {
                        if (wpos + 8 < req_data.len) wid = req_data[wpos + 8];
                    }
                    var body_buf: [64]u8 = undefined;
                    const body = std.fmt.bufPrint(&body_buf, "worker={c};status=ok\n", .{wid}) catch failExit(85);
                    const resp = std.fmt.bufPrint(
                        &client_tx[sidx],
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch failExit(86);

                    var sent: usize = 0;
                    var tx_tries: usize = 0;
                    while (sent < resp.len and tx_tries < 64) : (tx_tries += 1) {
                        const w = sys6(SYS_SENDTO, cfd, @intFromPtr(resp.ptr + sent), resp.len - sent, 0, 0, 0);
                        if (w > 0) {
                            sent += @intCast(w);
                        } else if (w != EAGAIN) {
                            failExit(87);
                        }
                    }
                    check(sent == resp.len, 88);

                    _ = sys2(SYS_SHUTDOWN, cfd, SHUT_WR);
                    epollDel(ep_fd, cfd);
                    _ = sys1(SYS_CLOSE, cfd);
                    client_slots[sidx].active = false;
                    served_inbound += 1;
                }
            }
        }
    }

    check(udp_seen, 90);
    check(unix_seen, 91);
    check(served_inbound == 4, 92);

    writeStdout("[HTTP_SERVER] served=4 unix_epoll=1 udp_epoll=1\n");
    writeStdout("[TINUX_HTTP] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
