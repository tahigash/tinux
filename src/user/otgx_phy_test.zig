// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-042 verifier: Multi-NIC VirtIO-Net (eth0, eth1), veth0<->veth1,
// Virtual PHY 400G/800G/PAM4/FEC, IEEE 802.3 bridge DUT filtering & error counters,
// /sys/class/net/*, /proc/net/dev, and /proc/tinux_phy.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_IOCTL: usize = 16;
const SYS_SOCKET: usize = 41;
const SYS_SENDTO: usize = 44;
const SYS_RECVFROM: usize = 45;
const SYS_BIND: usize = 49;
const SYS_SETSOCKOPT: usize = 54;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const O_WRONLY: usize = 1;
const O_TRUNC: usize = 0x200;

const AF_NETLINK: u16 = 16;
const AF_PACKET: u16 = 17;
const SOCK_RAW: usize = 3;
const NETLINK_ROUTE: usize = 0;

const SOL_PACKET: usize = 263;
const PACKET_TINUX_PHY_MODE: usize = 0x7F01;
const PACKET_TINUX_LINK_MODE: usize = 0x7F02;
const ETH_P_ALL_BE: u16 = 0x0300;

const PHY_MODE_RX_ERRORED: u32 = 1 << 0;
const PHY_MODE_RX_FCS: u32 = 1 << 1;
const PHY_MODE_TX_RAW_FCS: u32 = 1 << 2;
const PHY_MODE_TX_ALLOW_UNDERSIZE: u32 = 1 << 3;

const SIOCGIFINDEX: usize = 0x8933;

const RTM_NEWLINK: u16 = 16;
const RTM_DELLINK: u16 = 17;
const RTM_SETLINK: u16 = 19;
const NLM_F_REQUEST: u16 = 0x0001;
const NLM_F_ACK: u16 = 0x0004;
const NLM_F_CREATE: u16 = 0x0400;

const IFLA_IFNAME: u16 = 3;
const IFLA_MASTER: u16 = 10;
const IFLA_LINKINFO: u16 = 18;
const IFLA_INFO_KIND: u16 = 1;
const IFLA_INFO_DATA: u16 = 2;
const VETH_INFO_PEER: u16 = 1;
const IFF_UP: u32 = 1 << 0;

const SockAddrNl = extern struct {
    nl_family: u16 = AF_NETLINK,
    nl_pad: u16 = 0,
    nl_pid: u32 = 0,
    nl_groups: u32 = 0,
};

const NlMsgHdr = extern struct {
    nlmsg_len: u32 = 0,
    nlmsg_type: u16 = 0,
    nlmsg_flags: u16 = 0,
    nlmsg_seq: u32 = 0,
    nlmsg_pid: u32 = 0,
};

const IfInfoMsg = extern struct {
    ifi_family: u8 = 0,
    __ifi_pad: u8 = 0,
    ifi_type: u16 = 0,
    ifi_index: i32 = 0,
    ifi_flags: u32 = 0,
    ifi_change: u32 = 0,
};

const NlAttr = extern struct {
    nla_len: u16 = 0,
    nla_type: u16 = 0,
};

const SockAddrLl = extern struct {
    sll_family: u16 = AF_PACKET,
    sll_protocol: u16 = ETH_P_ALL_BE,
    sll_ifindex: i32 = 0,
    sll_hatype: u16 = 0,
    sll_pkttype: u8 = 0,
    sll_halen: u8 = 0,
    sll_addr: [8]u8 = @splat(0),
};

const TinuxLinkModeReq = extern struct {
    ifindex: u32 = 0,
    mode: u32 = 0,
};

const IfReq = extern struct {
    ifr_name: [16]u8 = @splat(0),
    ifr_ifru: extern union {
        ifindex: i32,
        raw: [24]u8,
    } = .{ .raw = @splat(0) },
};

var file_buf: [4096]u8 = undefined;
var nl_buf: [512]u8 = @splat(0);
var nl_rx: [512]u8 = undefined;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call otgxPhyTestMain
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

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[OTGX_042] FAIL code={d}: {s}\n", .{ code, msg }) catch "[OTGX_042] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn readFile(path: [*:0]const u8) []const u8 {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_RDONLY, 0);
    check(fd >= 0, 10, "open readFile");
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_READ, ufd, @intFromPtr(&file_buf), file_buf.len);
    _ = sys1(SYS_CLOSE, ufd);
    check(n > 0, 11, "read readFile");
    return file_buf[0..@intCast(n)];
}

fn writeFile(path: [*:0]const u8, data: []const u8) void {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_WRONLY | O_TRUNC, 0);
    check(fd >= 0, 12, "open writeFile");
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_WRITE, ufd, @intFromPtr(data.ptr), data.len);
    _ = sys1(SYS_CLOSE, ufd);
    check(n == @as(isize, @intCast(data.len)), 13, "write writeFile");
}

fn parseU64Trim(s: []const u8) u64 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return std.fmt.parseInt(u64, t, 10) catch fail(14, "parseU64Trim");
}

fn getIfindex(sock: usize, name: []const u8) u32 {
    var req = IfReq{};
    @memcpy(req.ifr_name[0..name.len], name);
    check(sys3(SYS_IOCTL, sock, SIOCGIFINDEX, @intFromPtr(&req)) == 0, 15, "SIOCGIFINDEX");
    return @intCast(req.ifr_ifru.ifindex);
}

fn crc32Ieee(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= b;
        for (0..8) |_| {
            if ((crc & 1) != 0) {
                crc = 0xEDB8_8320 ^ (crc >> 1);
            } else {
                crc = crc >> 1;
            }
        }
    }
    return ~crc;
}

const NlBuilder = struct {
    buf: []u8,
    pos: usize = 0,

    fn align4(n: usize) usize {
        return (n + 3) & ~@as(usize, 3);
    }

    fn beginMsg(self: *NlBuilder, msg_type: u16, flags: u16, seq: u32) void {
        self.pos = 0;
        const h = @as(*align(1) NlMsgHdr, @ptrCast(&self.buf[0]));
        h.* = .{ .nlmsg_len = 16, .nlmsg_type = msg_type, .nlmsg_flags = flags, .nlmsg_seq = seq, .nlmsg_pid = 1 };
        self.pos = 16;
    }

    fn addBytes(self: *NlBuilder, data: []const u8) void {
        @memcpy(self.buf[self.pos .. self.pos + data.len], data);
        self.pos += data.len;
    }

    fn addAttr(self: *NlBuilder, attr_type: u16, payload: []const u8) void {
        const raw = 4 + payload.len;
        const aligned = align4(raw);
        const a = @as(*align(1) NlAttr, @ptrCast(&self.buf[self.pos]));
        a.* = .{ .nla_len = @intCast(raw), .nla_type = attr_type };
        @memcpy(self.buf[self.pos + 4 .. self.pos + 4 + payload.len], payload);
        if (aligned > raw) @memset(self.buf[self.pos + raw .. self.pos + aligned], 0);
        self.pos += aligned;
    }

    fn beginNested(self: *NlBuilder, attr_type: u16) usize {
        const start = self.pos;
        const a = @as(*align(1) NlAttr, @ptrCast(&self.buf[start]));
        a.* = .{ .nla_len = 4, .nla_type = attr_type };
        self.pos += 4;
        return start;
    }

    fn endNested(self: *NlBuilder, start: usize) void {
        const a = @as(*align(1) NlAttr, @ptrCast(&self.buf[start]));
        a.nla_len = @intCast(self.pos - start);
        const aligned = start + align4(self.pos - start);
        if (aligned > self.pos) {
            @memset(self.buf[self.pos..aligned], 0);
            self.pos = aligned;
        }
    }

    fn endMsg(self: *NlBuilder) []const u8 {
        const aligned = align4(self.pos);
        if (aligned > self.pos) {
            @memset(self.buf[self.pos..aligned], 0);
            self.pos = aligned;
        }
        const h = @as(*align(1) NlMsgHdr, @ptrCast(&self.buf[0]));
        h.nlmsg_len = @intCast(self.pos);
        return self.buf[0..self.pos];
    }
};

fn sendNlAndCheckAck(nl_fd: usize, msg: []const u8) void {
    check(sys6(SYS_SENDTO, nl_fd, @intFromPtr(msg.ptr), msg.len, 0, 0, 0) == @as(isize, @intCast(msg.len)), 20, "nl sendto");
    const n = sys6(SYS_RECVFROM, nl_fd, @intFromPtr(&nl_rx), nl_rx.len, 0, 0, 0);
    check(n >= 20, 21, "nl recv ack");
    const err_code = std.mem.readInt(i32, nl_rx[16..20], .little);
    check(err_code == 0, 22, "nl ack nonzero");
}

fn testSysfsAndProcPhy() void {
    check(std.mem.eql(u8, readFile("/sys/class/net/lo/operstate"), "up\n"), 30, "lo up");
    check(std.mem.eql(u8, readFile("/sys/class/net/eth0/operstate"), "up\n"), 31, "eth0 up");
    check(std.mem.eql(u8, readFile("/sys/class/net/eth1/operstate"), "up\n"), 32, "eth1 up");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth0/operstate"), "up\n"), 33, "veth0 up");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth1/operstate"), "up\n"), 34, "veth1 up");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth0/carrier"), "1\n"), 35, "veth0 carrier");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth0/speed"), "400000\n"), 36, "veth0 400G");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth0/duplex"), "full\n"), 37, "veth0 duplex");

    const ndev = readFile("/proc/net/dev");
    check(std.mem.findPos(u8, ndev, 0, "eth0:") != null, 38, "/proc/net/dev eth0");
    check(std.mem.findPos(u8, ndev, 0, "eth1:") != null, 39, "/proc/net/dev eth1");
    check(std.mem.findPos(u8, ndev, 0, "veth0:") != null, 40, "/proc/net/dev veth0");
    check(std.mem.findPos(u8, ndev, 0, "veth1:") != null, 41, "/proc/net/dev veth1");

    const phy0 = readFile("/proc/tinux_phy");
    check(std.mem.findPos(u8, phy0, 0, "tinux_phy_abi: 1") != null, 42, "tinux_phy_abi");
    check(std.mem.findPos(u8, phy0, 0, "magic: 0x544e5850") != null, 43, "tinux_phy magic");

    // Reconfigure veth0/veth1 to 800G PAM4_106G RS-FEC-KP4 via /proc/tinux_phy
    writeFile("/proc/tinux_phy", "set veth0 speed 800000\nset veth0 signaling pam4_106g\nset veth0 fec rs_fec_kp4\nset veth1 speed 800000\n");
    const phy1 = readFile("/proc/tinux_phy");
    check(std.mem.findPos(u8, phy1, 0, "speed_mbps=800000") != null, 44, "800G in /proc/tinux_phy");
    check(std.mem.findPos(u8, phy1, 0, "signaling=PAM4_106G") != null, 45, "PAM4_106G in /proc/tinux_phy");
    check(std.mem.findPos(u8, phy1, 0, "fec=rs-fec-kp4") != null, 46, "rs-fec-kp4 in /proc/tinux_phy");
    check(std.mem.eql(u8, readFile("/sys/class/net/veth0/speed"), "800000\n"), 47, "sysfs veth0 800G");

    writeStdout("[OTGX_042_S1] Multi-NIC eth0/eth1, veth0<->veth1, 400G/800G PAM4/FEC & /sys+/proc verified\n");
}

fn testBridgeDutFiltering() void {
    const nl_s = sys3(SYS_SOCKET, AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
    check(nl_s >= 0, 50, "nl socket");
    const nl_fd: usize = @intCast(nl_s);
    const sa = SockAddrNl{ .nl_family = AF_NETLINK, .nl_pid = 1, .nl_groups = 0 };
    check(sys3(SYS_BIND, nl_fd, @intFromPtr(&sa), @sizeOf(SockAddrNl)) == 0, 51, "nl bind");

    var b = NlBuilder{ .buf = &nl_buf };

    // Create br0 bridge
    b.beginMsg(RTM_NEWLINK, NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE, 1);
    b.addBytes(std.mem.asBytes(&IfInfoMsg{ .ifi_flags = IFF_UP, .ifi_change = IFF_UP }));
    b.addAttr(IFLA_IFNAME, "br0\x00");
    const li_br = b.beginNested(IFLA_LINKINFO);
    b.addAttr(IFLA_INFO_KIND, "bridge\x00");
    b.endNested(li_br);
    sendNlAndCheckAck(nl_fd, b.endMsg());

    // Create dut0<->gen0 and dut1<->gen1
    inline for (.{ .{ "dut0\x00", "gen0\x00", 2 }, .{ "dut1\x00", "gen1\x00", 3 } }) |pair| {
        b.beginMsg(RTM_NEWLINK, NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE, pair[2]);
        b.addBytes(std.mem.asBytes(&IfInfoMsg{ .ifi_flags = IFF_UP, .ifi_change = IFF_UP }));
        b.addAttr(IFLA_IFNAME, pair[0]);
        const li = b.beginNested(IFLA_LINKINFO);
        b.addAttr(IFLA_INFO_KIND, "veth\x00");
        const idata = b.beginNested(IFLA_INFO_DATA);
        const peer = b.beginNested(VETH_INFO_PEER);
        b.addBytes(std.mem.asBytes(&IfInfoMsg{}));
        b.addAttr(IFLA_IFNAME, pair[1]);
        b.endNested(peer);
        b.endNested(idata);
        b.endNested(li);
        sendNlAndCheckAck(nl_fd, b.endMsg());
    }

    const pkt_tx_s = sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE);
    const pkt_rx_s = sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE);
    check(pkt_tx_s >= 0 and pkt_rx_s >= 0, 52, "packet sockets");
    const pkt_tx: usize = @intCast(pkt_tx_s);
    const pkt_rx: usize = @intCast(pkt_rx_s);

    const br0_if = getIfindex(pkt_tx, "br0");
    const dut0_if = getIfindex(pkt_tx, "dut0");
    const dut1_if = getIfindex(pkt_tx, "dut1");
    const gen0_if = getIfindex(pkt_tx, "gen0");
    const gen1_if = getIfindex(pkt_tx, "gen1");

    // Enslave dut0 & dut1 to br0
    for ([_]u32{ dut0_if, dut1_if }, 4..) |dif, seq| {
        b.beginMsg(RTM_SETLINK, NLM_F_REQUEST | NLM_F_ACK, @intCast(seq));
        b.addBytes(std.mem.asBytes(&IfInfoMsg{ .ifi_index = @intCast(dif), .ifi_flags = IFF_UP, .ifi_change = IFF_UP }));
        var mbytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &mbytes, br0_if, .little);
        b.addAttr(IFLA_MASTER, &mbytes);
        sendNlAndCheckAck(nl_fd, b.endMsg());
    }

    // Bind gen0 (TX raw_phy_wire) and gen1 (RX)
    check(sys3(SYS_BIND, pkt_tx, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(gen0_if) }), @sizeOf(SockAddrLl)) == 0, 53, "bind gen0");
    check(sys3(SYS_BIND, pkt_rx, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(gen1_if) }), @sizeOf(SockAddrLl)) == 0, 54, "bind gen1");

    var lm0 = TinuxLinkModeReq{ .ifindex = gen0_if, .mode = 0 }; // raw_phy_wire
    check(sys5(SYS_SETSOCKOPT, pkt_tx, SOL_PACKET, PACKET_TINUX_LINK_MODE, @intFromPtr(&lm0), @sizeOf(TinuxLinkModeReq)) == 0, 55, "gen0 raw_phy_wire");
    var tx_mode: u32 = PHY_MODE_TX_RAW_FCS | PHY_MODE_TX_ALLOW_UNDERSIZE;
    check(sys5(SYS_SETSOCKOPT, pkt_tx, SOL_PACKET, PACKET_TINUX_PHY_MODE, @intFromPtr(&tx_mode), 4) == 0, 56, "tx phy_mode");
    var rx_mode: u32 = PHY_MODE_RX_ERRORED | PHY_MODE_RX_FCS;
    check(sys5(SYS_SETSOCKOPT, pkt_rx, SOL_PACKET, PACKET_TINUX_PHY_MODE, @intFromPtr(&rx_mode), 4) == 0, 57, "rx phy_mode");

    // 1) Send Bad CRC 64B frame on gen0 -> dut0 -> br0 must drop it!
    var frame64: [64]u8 = @splat(0x11);
    @memcpy(frame64[0..6], &[_]u8{ 0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x02 });
    @memcpy(frame64[6..12], &[_]u8{ 0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x01 });
    frame64[12] = 0x08;
    frame64[13] = 0x00;
    const fcs_good = crc32Ieee(frame64[0..60]);
    std.mem.writeInt(u32, frame64[60..64], fcs_good ^ 0xFFFF_FFFF, .little);
    check(sys6(SYS_SENDTO, pkt_tx, @intFromPtr(&frame64), 64, 0, 0, 0) == 64, 58, "send bad crc");

    // 2) Send 40B undersize frame on gen0 -> dut0 -> br0 must drop it!
    var frame40: [40]u8 = @splat(0x22);
    @memcpy(frame40[0..12], frame64[0..12]);
    frame40[12] = 0x08;
    frame40[13] = 0x00;
    const fcs40 = crc32Ieee(frame40[0..36]);
    std.mem.writeInt(u32, frame40[36..40], fcs40, .little);
    check(sys6(SYS_SENDTO, pkt_tx, @intFromPtr(&frame40), 40, 0, 0, 0) == 40, 59, "send undersize");

    // Verify dut0 sysfs counters incremented
    const rx_errs = parseU64Trim(readFile("/sys/class/net/dut0/statistics/rx_errors"));
    const crc_errs = parseU64Trim(readFile("/sys/class/net/dut0/statistics/rx_crc_errors"));
    const len_errs = parseU64Trim(readFile("/sys/class/net/dut0/statistics/rx_length_errors"));
    check(rx_errs >= 2 and crc_errs >= 1 and len_errs >= 1, 60, "dut0 error counters not incremented");

    // 3) Send valid 64B frame -> br0 must forward to dut1 -> gen1!
    std.mem.writeInt(u32, frame64[60..64], fcs_good, .little);
    check(sys6(SYS_SENDTO, pkt_tx, @intFromPtr(&frame64), 64, 0, 0, 0) == 64, 61, "send valid");

    var rx_buf: [256]u8 = undefined;
    const r = sys6(SYS_RECVFROM, pkt_rx, @intFromPtr(&rx_buf), rx_buf.len, 0x40, 0, 0); // MSG_DONTWAIT
    check(r >= 60, 62, "gen1 did not receive valid forwarded frame");

    // Cleanup dut pairs so MAX_NETDEVS stays clean
    for ([_]u32{ dut0_if, dut1_if }, 10..) |dif, seq| {
        b.beginMsg(RTM_DELLINK, NLM_F_REQUEST | NLM_F_ACK, @intCast(seq));
        b.addBytes(std.mem.asBytes(&IfInfoMsg{ .ifi_index = @intCast(dif) }));
        sendNlAndCheckAck(nl_fd, b.endMsg());
    }

    _ = sys1(SYS_CLOSE, pkt_tx);
    _ = sys1(SYS_CLOSE, pkt_rx);
    _ = sys1(SYS_CLOSE, nl_fd);
    writeStdout("[OTGX_042_S2] IEEE 802.3 bridge DUT filtering & sysfs error counters verified\n");
}

export fn otgxPhyTestMain() noreturn {
    testSysfsAndProcPhy();
    testBridgeDutFiltering();
    writeStdout("[OTGX_042] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
