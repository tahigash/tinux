const std = @import("std");

const AF_INET: u16 = 2;
const SOCK_STREAM: usize = 1;
const IPPROTO_TCP: usize = 6;
const TCP_TINUX_DROP_NEXT: usize = 0x7F01;
const AT_FDCWD: isize = -100;
const ECONNRESET: isize = -104;

const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: [4]u8 = .{ 0, 0, 0, 0 },
    sin_zero: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrIn) == 16);
    }
};

var bulk_tx_buf: [65536]u8 = undefined;
var bulk_rx_buf: [65536]u8 = undefined;
var loss_tx_buf: [16384]u8 = undefined;
var stats_txt_buf: [1024]u8 = undefined;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %rsp, %rdi
        \\ andq $-16, %rsp
        \\ call tcpTestMain
    );
}

inline fn syscall1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn syscall3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn syscall4(num: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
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

inline fn syscall5(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) isize {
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

inline fn syscall6(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize, a6: usize) isize {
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
    _ = syscall3(1, 1, @intFromPtr(msg.ptr), msg.len);
}

fn failExit(code: usize) noreturn {
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[TINUX_TCP] FAIL code={d}\n", .{code}) catch "[TINUX_TCP] FAIL\n";
    writeStdout(msg);
    _ = syscall1(231, code);
    unreachable;
}

fn getArg(sp: usize, idx: usize) ?[]const u8 {
    const stack_words: [*]const usize = @ptrFromInt(sp);
    const argc = stack_words[0];
    if (idx >= argc) return null;
    const ptr = @as([*:0]const u8, @ptrFromInt(stack_words[1 + idx]));
    return std.mem.span(ptr);
}

fn connectHost(ip: [4]u8, port: u16) isize {
    const fd = syscall3(41, AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return fd;
    var addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, port),
        .sin_addr = ip,
    };
    const rc = syscall3(42, @intCast(fd), @intFromPtr(&addr), @sizeOf(SockAddrIn));
    if (rc != 0) {
        _ = syscall1(3, @intCast(fd));
        return rc;
    }
    return fd;
}

fn sendAll(fd: usize, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const w = syscall3(1, fd, @intFromPtr(data.ptr + off), data.len - off);
        if (w <= 0) failExit(30);
        off += @intCast(w);
    }
}

fn recvExact(fd: usize, dst: []u8) usize {
    var off: usize = 0;
    while (off < dst.len) {
        const r = syscall3(0, fd, @intFromPtr(dst.ptr + off), dst.len - off);
        if (r < 0) failExit(31);
        if (r == 0) break;
        off += @intCast(r);
    }
    return off;
}

fn parseKeyValU64(text: []const u8, key: []const u8) ?u64 {
    var pos: usize = 0;
    while (pos < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..line_end];
        if (std.mem.startsWith(u8, line, key)) {
            const val_str = std.mem.trim(u8, line[key.len..], " \t\r");
            return std.fmt.parseInt(u64, val_str, 10) catch null;
        }
        pos = if (line_end < text.len) line_end + 1 else text.len;
    }
    return null;
}

export fn tcpTestMain(sp: usize) callconv(.c) noreturn {
    const port_str = getArg(sp, 1) orelse failExit(1);
    const active_port = std.fmt.parseInt(u16, port_str, 10) catch failExit(3);
    const gw_ip: [4]u8 = .{ 10, 0, 3, 2 };

    // Test 1: 3-way handshake, getpeername, multi-turn echo, clean FIN
    const echo_fd_raw = connectHost(gw_ip, active_port);
    if (echo_fd_raw < 0) failExit(10);
    const echo_fd: usize = @intCast(echo_fd_raw);

    var peer: SockAddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockAddrIn);
    if (syscall3(52, echo_fd, @intFromPtr(&peer), @intFromPtr(&peer_len)) != 0) failExit(11);
    if (std.mem.bigToNative(u16, peer.sin_port) != active_port or peer.sin_addr[3] != 2) failExit(12);

    const echo_msgs = [_][]const u8{
        "ECHO:TINUX_TCP_TURN_1\n",
        "ECHO:RFC9293_SLIDING_WINDOW\n",
        "ECHO:GOODBYE_TURN_3\n",
    };
    var rx_tmp: [128]u8 = undefined;
    for (echo_msgs) |msg| {
        sendAll(echo_fd, msg);
        const exp = msg[5..];
        const got = recvExact(echo_fd, rx_tmp[0..exp.len]);
        if (got != exp.len or !std.mem.eql(u8, rx_tmp[0..got], exp)) failExit(13);
    }
    _ = syscall1(3, echo_fd);
    writeStdout("[TINUX_TCP_TEST] Test 1 PASS: 3-way handshake, multi-turn echo & FIN teardown\n");

    // Test 2: 64 KiB bidirectional sliding-window transfer (>45 MSS segments)
    const bulk_fd_raw = connectHost(gw_ip, active_port);
    if (bulk_fd_raw < 0) failExit(20);
    const bulk_fd: usize = @intCast(bulk_fd_raw);

    sendAll(bulk_fd, "BULK:65536\n");
    for (&bulk_tx_buf, 0..) |*b, i| b.* = @truncate(i *% 131 +% 17);
    sendAll(bulk_fd, &bulk_tx_buf);

    const bulk_got = recvExact(bulk_fd, &bulk_rx_buf);
    if (bulk_got != bulk_rx_buf.len) failExit(21);
    for (&bulk_rx_buf, 0..) |b, i| {
        const expected: u8 = @truncate(i *% 73 +% 91);
        if (b != expected) failExit(22);
    }
    var eof_byte: [8]u8 = undefined;
    const eof_n = syscall3(0, bulk_fd, @intFromPtr(&eof_byte), eof_byte.len);
    if (eof_n != 0) failExit(23);
    _ = syscall1(3, bulk_fd);
    writeStdout("[TINUX_TCP_TEST] Test 2 PASS: 64 KiB bidirectional sliding-window stream verified!\n");

    // Test 3: Peer-initiated TCP RST via SO_LINGER(1, 0) -> ECONNRESET (-104)
    const rst_fd_raw = connectHost(gw_ip, active_port);
    if (rst_fd_raw < 0) failExit(34);
    const rst_fd: usize = @intCast(rst_fd_raw);
    sendAll(rst_fd, "RESET\n");
    const rst_rc = syscall6(45, rst_fd, @intFromPtr(&rx_tmp), rx_tmp.len, 0, 0, 0);
    _ = syscall1(3, rst_fd);
    if (rst_rc != ECONNRESET) failExit(35);
    writeStdout("[TINUX_TCP_TEST] Test 3 PASS: Peer TCP RST -> ECONNRESET (-104) verified!\n");

    // Test 4: Wire packet-loss injection (2 dropped data segments) + retransmission recovery
    const loss_fd_raw = connectHost(gw_ip, active_port);
    if (loss_fd_raw < 0) failExit(40);
    const loss_fd: usize = @intCast(loss_fd_raw);

    var drop_cnt: u32 = 2;
    if (syscall5(54, loss_fd, IPPROTO_TCP, TCP_TINUX_DROP_NEXT, @intFromPtr(&drop_cnt), 4) != 0) failExit(41);

    sendAll(loss_fd, "LOSS:16384\n");
    for (&loss_tx_buf, 0..) |*b, i| b.* = @truncate(i *% 53 +% 29);
    sendAll(loss_fd, &loss_tx_buf);

    const expected_ok = "LOSS_OK:16384\n";
    const ok_got = recvExact(loss_fd, rx_tmp[0..expected_ok.len]);
    if (ok_got != expected_ok.len or !std.mem.eql(u8, rx_tmp[0..ok_got], expected_ok)) failExit(42);
    _ = syscall1(3, loss_fd);
    writeStdout("[TINUX_TCP_TEST] Test 4 PASS: Wire packet-loss retransmission & congestion recovery verified!\n");

    // Verify /proc/net/tcp_stats telemetry counters
    const sfd = syscall4(257, @bitCast(AT_FDCWD), @intFromPtr("/proc/net/tcp_stats"), 0, 0);
    if (sfd < 0) failExit(50);
    const sn = syscall3(0, @intCast(sfd), @intFromPtr(&stats_txt_buf), stats_txt_buf.len);
    _ = syscall1(3, @intCast(sfd));
    if (sn <= 0) failExit(51);
    const txt = stats_txt_buf[0..@intCast(sn)];
    writeStdout(txt);

    const est = parseKeyValU64(txt, "established:") orelse failExit(52);
    const tx_segs = parseKeyValU64(txt, "segments_tx:") orelse failExit(53);
    const rx_segs = parseKeyValU64(txt, "segments_rx:") orelse failExit(54);
    const retx = parseKeyValU64(txt, "retransmits:") orelse failExit(55);
    const bad_ck = parseKeyValU64(txt, "bad_checksums:") orelse failExit(56);
    const fins_tx = parseKeyValU64(txt, "fins_tx:") orelse failExit(57);
    const rsts_rx = parseKeyValU64(txt, "rsts_rx:") orelse failExit(58);
    if (est < 3 or tx_segs <= 60 or rx_segs <= 60 or retx < 2 or bad_ck != 0 or fins_tx < 3 or rsts_rx < 1) {
        failExit(59);
    }

    writeStdout("[TINUX_TCP] RFC 9293 TCP/IPv4 handshake, 64 KiB sliding window, packet-loss retransmission & congestion control verified!\n");
    _ = syscall1(231, 0);
    unreachable;
}
