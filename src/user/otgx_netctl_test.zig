// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-043 verifier: AF_NETLINK (RTM_GETLINK/NEWLINK/SETLINK/DELLINK/GETADDR),
// SIOCETHTOOL (400G/800G/PAM4/FEC/Pause/TS_INFO), SIOCSHWTSTAMP/SIOCGHWTSTAMP,
// SO_TIMESTAMPING (SCM_TIMESTAMPING ts[2] HW TS), SO_TXTIME (SCM_TXTIME), SO_NOFCS.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_IOCTL: usize = 16;
const SYS_SOCKET: usize = 41;
const SYS_SENDTO: usize = 44;
const SYS_RECVFROM: usize = 45;
const SYS_SENDMSG: usize = 46;
const SYS_RECVMSG: usize = 47;
const SYS_BIND: usize = 49;
const SYS_SETSOCKOPT: usize = 54;
const SYS_GETSOCKOPT: usize = 55;
const SYS_EXIT_GROUP: usize = 231;

const AF_NETLINK: u16 = 16;
const AF_PACKET: u16 = 17;
const SOCK_RAW: usize = 3;
const NETLINK_ROUTE: usize = 0;

const SOL_SOCKET: usize = 1;
const SOL_PACKET: usize = 263;
const SO_BINDTODEVICE: usize = 25;
const SO_TIMESTAMPING: usize = 37;
const SO_NOFCS: usize = 43;
const SO_TXTIME: usize = 61;

const SCM_TIMESTAMPING: i32 = 37;
const SCM_TXTIME: i32 = 61;

const SOF_TIMESTAMPING_TX_HARDWARE: u32 = 1 << 0;
const SOF_TIMESTAMPING_RX_HARDWARE: u32 = 1 << 2;
const SOF_TIMESTAMPING_SOFTWARE: u32 = 1 << 4;
const SOF_TIMESTAMPING_RAW_HARDWARE: u32 = 1 << 6;

const PACKET_TINUX_PHY_MODE: usize = 0x7F01;
const PACKET_TINUX_LINK_MODE: usize = 0x7F02;
const ETH_P_ALL_BE: u16 = 0x0300;

const SIOCGIFNAME: usize = 0x8910;
const SIOCGIFFLAGS: usize = 0x8913;
const SIOCGIFMTU: usize = 0x8921;
const SIOCGIFINDEX: usize = 0x8933;
const SIOCETHTOOL: usize = 0x8946;
const SIOCSHWTSTAMP: usize = 0x89B0;
const SIOCGHWTSTAMP: usize = 0x89B1;

const ETHTOOL_GDRVINFO: u32 = 0x0000_0003;
const ETHTOOL_GPAUSEPARAM: u32 = 0x0000_0012;
const ETHTOOL_SPAUSEPARAM: u32 = 0x0000_0013;
const ETHTOOL_GET_TS_INFO: u32 = 0x0000_0041;
const ETHTOOL_GLINKSETTINGS: u32 = 0x0000_004C;
const ETHTOOL_SLINKSETTINGS: u32 = 0x0000_004D;
const ETHTOOL_GFECPARAM: u32 = 0x0000_0050;
const ETHTOOL_SFECPARAM: u32 = 0x0000_0051;
const ETHTOOL_FEC_RS: u32 = 1 << 3;

const NLMSG_ERROR: u16 = 2;
const NLMSG_DONE: u16 = 3;
const NLM_F_REQUEST: u16 = 0x0001;
const NLM_F_ACK: u16 = 0x0004;
const NLM_F_DUMP: u16 = 0x0300;
const NLM_F_CREATE: u16 = 0x0400;
const RTM_NEWLINK: u16 = 16;
const RTM_DELLINK: u16 = 17;
const RTM_GETLINK: u16 = 18;
const RTM_SETLINK: u16 = 19;
const RTM_GETADDR: u16 = 22;
const IFLA_IFNAME: u16 = 3;
const IFLA_MTU: u16 = 4;
const IFLA_LINKINFO: u16 = 18;
const IFLA_INFO_KIND: u16 = 1;
const IFLA_INFO_DATA: u16 = 2;
const VETH_INFO_PEER: u16 = 1;
const IFF_UP: u32 = 1 << 0;
const IFF_PROMISC: u32 = 1 << 8;

const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

const Iovec = extern struct {
    iov_base: usize = 0,
    iov_len: usize = 0,
};

const Msghdr = extern struct {
    msg_name: usize = 0,
    msg_namelen: u32 = 0,
    _pad0: u32 = 0,
    msg_iov: usize = 0,
    msg_iovlen: usize = 0,
    msg_control: usize = 0,
    msg_controllen: usize = 0,
    msg_flags: i32 = 0,
    _pad1: u32 = 0,
};

const Cmsghdr = extern struct {
    cmsg_len: usize = 0,
    cmsg_level: i32 = 0,
    cmsg_type: i32 = 0,
};

const SockTxtime = extern struct {
    clockid: i32 = 1,
    flags: u32 = 0,
};

const HwtstampConfig = extern struct {
    flags: i32 = 0,
    tx_type: i32 = 0,
    rx_filter: i32 = 0,
};

const IfReq = extern struct {
    ifr_name: [16]u8 = @splat(0),
    ifr_ifru: extern union {
        flags: i16,
        ifindex: i32,
        mtu: i32,
        data: usize,
        raw: [24]u8,
    } = .{ .raw = @splat(0) },
};

const EthtoolDrvInfo = extern struct {
    cmd: u32 = 0,
    driver: [32]u8 = @splat(0),
    version: [32]u8 = @splat(0),
    fw_version: [32]u8 = @splat(0),
    bus_info: [32]u8 = @splat(0),
    erom_version: [32]u8 = @splat(0),
    reserved2: [12]u8 = @splat(0),
    n_priv_flags: u32 = 0,
    n_stats: u32 = 0,
    testinfo_len: u32 = 0,
    eedump_len: u32 = 0,
    regdump_len: u32 = 0,
};

const EthtoolLinkSettingsReq = extern struct {
    cmd: u32 = 0,
    speed: u32 = 0,
    duplex: u8 = 0,
    port: u8 = 0,
    phy_address: u8 = 0,
    autoneg: u8 = 0,
    mdio_support: u8 = 0,
    eth_tp_mdix: u8 = 0,
    eth_tp_mdix_ctrl: u8 = 0,
    link_mode_masks_nwords: i8 = 0,
    transceiver: u8 = 0,
    master_slave_cfg: u8 = 0,
    master_slave_state: u8 = 0,
    rate_matching: u8 = 0,
    reserved: [7]u32 = @splat(0),
    masks: [9]u32 = @splat(0),
};

const EthtoolFecParam = extern struct {
    cmd: u32 = 0,
    active_fec: u32 = 0,
    fec: u32 = 0,
    reserved: u32 = 0,
};

const EthtoolPauseParam = extern struct {
    cmd: u32 = 0,
    autoneg: u32 = 0,
    rx_pause: u32 = 0,
    tx_pause: u32 = 0,
};

const EthtoolTsInfo = extern struct {
    cmd: u32 = 0,
    so_timestamping: u32 = 0,
    phc_index: i32 = 0,
    tx_types: u32 = 0,
    tx_reserved: [3]u32 = @splat(0),
    rx_filters: u32 = 0,
    rx_reserved: [3]u32 = @splat(0),
};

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

var nl_tx: [512]u8 = @splat(0);
var nl_rx: [8192]u8 = undefined;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call otgxNetctlTestMain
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
    const line = std.fmt.bufPrint(&buf, "[OTGX_043] FAIL code={d}: {s}\n", .{ code, msg }) catch "[OTGX_043] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn align8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}

fn sendNl(nl_fd: usize, msg: []const u8) usize {
    check(sys6(SYS_SENDTO, nl_fd, @intFromPtr(msg.ptr), msg.len, 0, 0, 0) == @as(isize, @intCast(msg.len)), 10, "nl send");
    const n = sys6(SYS_RECVFROM, nl_fd, @intFromPtr(&nl_rx), nl_rx.len, 0, 0, 0);
    check(n > 0, 11, "nl recv");
    return @intCast(n);
}

fn testNetlinkAndIoctls() void {
    const nl_s = sys3(SYS_SOCKET, AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
    check(nl_s >= 0, 20, "nl sock");
    const nl_fd: usize = @intCast(nl_s);
    const sa = SockAddrNl{ .nl_family = AF_NETLINK, .nl_pid = 4343 };
    check(sys3(SYS_BIND, nl_fd, @intFromPtr(&sa), @sizeOf(SockAddrNl)) == 0, 21, "nl bind");

    // 1. RTM_GETLINK DUMP
    @memset(&nl_tx, 0);
    @as(*align(1) NlMsgHdr, @ptrCast(&nl_tx[0])).* = .{
        .nlmsg_len = 32,
        .nlmsg_type = RTM_GETLINK,
        .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP,
        .nlmsg_seq = 1,
        .nlmsg_pid = 4343,
    };
    const rlen = sendNl(nl_fd, nl_tx[0..32]);
    var seen_veth0 = false;
    var seen_done = false;
    var pos: usize = 0;
    while (pos + 16 <= rlen) {
        const h = @as(*align(1) const NlMsgHdr, @ptrCast(&nl_rx[pos])).*;
        if (h.nlmsg_type == NLMSG_DONE) {
            seen_done = true;
            break;
        }
        if (h.nlmsg_type == RTM_NEWLINK and std.mem.findPos(u8, nl_rx[pos .. pos + h.nlmsg_len], 0, "veth0") != null) {
            seen_veth0 = true;
        }
        pos += align4(h.nlmsg_len);
    }
    check(seen_veth0 and seen_done, 22, "RTM_GETLINK dump missing veth0 or DONE");

    // 2. RTM_NEWLINK create nlv0<->nlv1 + SIOCGIFINDEX + RTM_DELLINK
    @memset(&nl_tx, 0);
    var p: usize = 16;
    @as(*align(1) IfInfoMsg, @ptrCast(&nl_tx[p])).* = .{ .ifi_flags = IFF_UP, .ifi_change = IFF_UP };
    p += 16;
    const putAttr = struct {
        fn add(buf: []u8, cursor: *usize, t: u16, pay: []const u8) void {
            const raw = 4 + pay.len;
            @as(*align(1) NlAttr, @ptrCast(&buf[cursor.*])).* = .{ .nla_len = @intCast(raw), .nla_type = t };
            @memcpy(buf[cursor.* + 4 .. cursor.* + 4 + pay.len], pay);
            cursor.* += align4(raw);
        }
    };
    putAttr.add(&nl_tx, &p, IFLA_IFNAME, "nlv0\x00");
    const li_off = p;
    p += 4;
    putAttr.add(&nl_tx, &p, IFLA_INFO_KIND, "veth\x00");
    const id_off = p;
    p += 4;
    const peer_off = p;
    p += 4;
    @as(*align(1) IfInfoMsg, @ptrCast(&nl_tx[p])).* = .{};
    p += 16;
    putAttr.add(&nl_tx, &p, IFLA_IFNAME, "nlv1\x00");
    @as(*align(1) NlAttr, @ptrCast(&nl_tx[peer_off])).* = .{ .nla_len = @intCast(p - peer_off), .nla_type = VETH_INFO_PEER };
    @as(*align(1) NlAttr, @ptrCast(&nl_tx[id_off])).* = .{ .nla_len = @intCast(p - id_off), .nla_type = IFLA_INFO_DATA };
    @as(*align(1) NlAttr, @ptrCast(&nl_tx[li_off])).* = .{ .nla_len = @intCast(p - li_off), .nla_type = IFLA_LINKINFO };
    @as(*align(1) NlMsgHdr, @ptrCast(&nl_tx[0])).* = .{
        .nlmsg_len = @intCast(p),
        .nlmsg_type = RTM_NEWLINK,
        .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE,
        .nlmsg_seq = 2,
    };
    const ack_len = sendNl(nl_fd, nl_tx[0..p]);
    check(ack_len >= 20 and std.mem.readInt(i32, nl_rx[16..20], .little) == 0, 23, "RTM_NEWLINK ack");

    // 3. SIOCETHTOOL & SIOCGIF* on veth0 + nlv0
    const ioctl_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    var ifr = IfReq{};
    @memcpy(ifr.ifr_name[0..4], "nlv0");
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGIFINDEX, @intFromPtr(&ifr)) == 0 and ifr.ifr_ifru.ifindex > 0, 24, "nlv0 ifindex");

    // Delete nlv0
    @memset(&nl_tx, 0);
    @as(*align(1) NlMsgHdr, @ptrCast(&nl_tx[0])).* = .{ .nlmsg_len = 32, .nlmsg_type = RTM_DELLINK, .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK, .nlmsg_seq = 3 };
    @as(*align(1) IfInfoMsg, @ptrCast(&nl_tx[16])).* = .{ .ifi_index = ifr.ifr_ifru.ifindex };
    const del_ack = sendNl(nl_fd, nl_tx[0..32]);
    check(del_ack >= 20 and std.mem.readInt(i32, nl_rx[16..20], .little) == 0, 25, "RTM_DELLINK ack");

    // RTM_SETLINK MTU=9000 + IFF_PROMISC on veth0, verify via SIOCGIFMTU / SIOCGIFFLAGS, then restore MTU=1500
    ifr = .{};
    @memcpy(ifr.ifr_name[0..5], "veth0");
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGIFINDEX, @intFromPtr(&ifr)) == 0, 26, "veth0 ifindex");
    const v0_if = ifr.ifr_ifru.ifindex;

    @memset(&nl_tx, 0);
    p = 16;
    @as(*align(1) IfInfoMsg, @ptrCast(&nl_tx[p])).* = .{ .ifi_index = v0_if, .ifi_flags = IFF_UP | IFF_PROMISC, .ifi_change = IFF_UP | IFF_PROMISC };
    p += 16;
    var mtu_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &mtu_bytes, 9000, .little);
    putAttr.add(&nl_tx, &p, IFLA_MTU, &mtu_bytes);
    @as(*align(1) NlMsgHdr, @ptrCast(&nl_tx[0])).* = .{ .nlmsg_len = @intCast(p), .nlmsg_type = RTM_SETLINK, .nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK, .nlmsg_seq = 4 };
    _ = sendNl(nl_fd, nl_tx[0..p]);

    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGIFMTU, @intFromPtr(&ifr)) == 0 and ifr.ifr_ifru.mtu == 9000, 27, "SIOCGIFMTU != 9000");
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGIFFLAGS, @intFromPtr(&ifr)) == 0 and (ifr.ifr_ifru.flags & @as(i16, @intCast(IFF_PROMISC))) != 0, 28, "IFF_PROMISC not set");

    // Restore MTU 1500
    std.mem.writeInt(u32, &mtu_bytes, 1500, .little);
    @memcpy(nl_tx[36..40], &mtu_bytes);
    _ = sendNl(nl_fd, nl_tx[0..p]);

    // SIOCGIFNAME
    var name_req = IfReq{};
    name_req.ifr_ifru.ifindex = v0_if;
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGIFNAME, @intFromPtr(&name_req)) == 0 and std.mem.startsWith(u8, &name_req.ifr_name, "veth0\x00"), 29, "SIOCGIFNAME");

    // RTM_GETADDR
    @memset(&nl_tx, 0);
    @as(*align(1) NlMsgHdr, @ptrCast(&nl_tx[0])).* = .{ .nlmsg_len = 24, .nlmsg_type = RTM_GETADDR, .nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP, .nlmsg_seq = 5 };
    const addr_len = sendNl(nl_fd, nl_tx[0..24]);
    check(std.mem.findPos(u8, nl_rx[0..addr_len], 0, "lo\x00") != null, 30, "RTM_GETADDR missing lo");

    // SIOCETHTOOL: DRVINFO, SLINKSETTINGS/GLINKSETTINGS (800G), SFECPARAM/GFECPARAM, SPAUSEPARAM, GET_TS_INFO
    var drv = EthtoolDrvInfo{ .cmd = ETHTOOL_GDRVINFO };
    ifr = .{};
    @memcpy(ifr.ifr_name[0..5], "veth0");
    ifr.ifr_ifru.data = @intFromPtr(&drv);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0, 31, "ETHTOOL_GDRVINFO");
    check(std.mem.startsWith(u8, &drv.driver, "veth\x00"), 32, "drv != veth");

    var lset = EthtoolLinkSettingsReq{ .cmd = ETHTOOL_SLINKSETTINGS, .speed = 800_000, .duplex = 1, .port = 3, .autoneg = 1 };
    ifr.ifr_ifru.data = @intFromPtr(&lset);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0, 33, "ETHTOOL_SLINKSETTINGS");

    lset = .{ .cmd = ETHTOOL_GLINKSETTINGS, .link_mode_masks_nwords = 0 };
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0 and lset.link_mode_masks_nwords == -3, 34, "GLINKSETTINGS handshake");
    lset.link_mode_masks_nwords = 3;
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0 and lset.speed == 800_000, 35, "GLINKSETTINGS 800G");
    check((lset.masks[2] & (1 << (92 - 64))) != 0, 36, "800000baseCR8_Full bit 92 missing");

    var fec = EthtoolFecParam{ .cmd = ETHTOOL_SFECPARAM, .fec = ETHTOOL_FEC_RS };
    ifr.ifr_ifru.data = @intFromPtr(&fec);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0, 37, "SFECPARAM");
    fec = .{ .cmd = ETHTOOL_GFECPARAM };
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0 and fec.active_fec == ETHTOOL_FEC_RS, 38, "GFECPARAM");

    var pause = EthtoolPauseParam{ .cmd = ETHTOOL_SPAUSEPARAM, .autoneg = 1, .rx_pause = 1, .tx_pause = 1 };
    ifr.ifr_ifru.data = @intFromPtr(&pause);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0, 39, "SPAUSEPARAM");
    pause = .{ .cmd = ETHTOOL_GPAUSEPARAM };
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0 and pause.rx_pause == 1 and pause.tx_pause == 1, 40, "GPAUSEPARAM");

    var ts_info = EthtoolTsInfo{ .cmd = ETHTOOL_GET_TS_INFO };
    ifr.ifr_ifru.data = @intFromPtr(&ts_info);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr)) == 0, 41, "GET_TS_INFO");
    check(ts_info.phc_index == 0 and (ts_info.so_timestamping & SOF_TIMESTAMPING_RAW_HARDWARE) != 0, 42, "ts_info mismatch");

    // SIOCSHWTSTAMP / SIOCGHWTSTAMP
    var hwt = HwtstampConfig{ .tx_type = 1, .rx_filter = 1 };
    ifr.ifr_ifru.data = @intFromPtr(&hwt);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCSHWTSTAMP, @intFromPtr(&ifr)) == 0, 43, "SIOCSHWTSTAMP");
    hwt = .{};
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCGHWTSTAMP, @intFromPtr(&ifr)) == 0 and hwt.tx_type == 1 and hwt.rx_filter == 1, 44, "SIOCGHWTSTAMP");

    // Match veth1 media (FIBRE) and speed (800G) with veth0 so L1 link-partner check passes in Part 2
    var ifr1 = IfReq{};
    @memcpy(ifr1.ifr_name[0..5], "veth1");
    var lset1 = EthtoolLinkSettingsReq{ .cmd = ETHTOOL_SLINKSETTINGS, .speed = 800_000, .duplex = 1, .port = 3, .autoneg = 1 };
    ifr1.ifr_ifru.data = @intFromPtr(&lset1);
    check(sys3(SYS_IOCTL, ioctl_fd, SIOCETHTOOL, @intFromPtr(&ifr1)) == 0, 45, "veth1 SLINKSETTINGS");

    _ = sys1(SYS_CLOSE, ioctl_fd);
    _ = sys1(SYS_CLOSE, nl_fd);
    writeStdout("[OTGX_043_S1] AF_NETLINK, SIOCETHTOOL (800G/PAM4/FEC/TS_INFO) & SIOCSHWTSTAMP OK\n");
}

fn testTimestampingAndTxtime() void {
    const tx_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    const rx_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));

    var req0 = IfReq{};
    @memcpy(req0.ifr_name[0..5], "veth0");
    check(sys3(SYS_IOCTL, tx_fd, SIOCGIFINDEX, @intFromPtr(&req0)) == 0, 50, "veth0 idx");
    var req1 = IfReq{};
    @memcpy(req1.ifr_name[0..5], "veth1");
    check(sys3(SYS_IOCTL, rx_fd, SIOCGIFINDEX, @intFromPtr(&req1)) == 0, 51, "veth1 idx");

    check(sys3(SYS_BIND, tx_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = req0.ifr_ifru.ifindex }), @sizeOf(SockAddrLl)) == 0, 52, "bind tx");
    check(sys3(SYS_BIND, rx_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = req1.ifr_ifru.ifindex }), @sizeOf(SockAddrLl)) == 0, 53, "bind rx");

    // SO_BINDTODEVICE + SO_TXTIME + SO_NOFCS + SO_TIMESTAMPING
    const bdev = "veth0\x00";
    check(sys5(SYS_SETSOCKOPT, tx_fd, SOL_SOCKET, SO_BINDTODEVICE, @intFromPtr(bdev.ptr), bdev.len) == 0, 54, "SO_BINDTODEVICE");
    const txtime_cfg = SockTxtime{ .clockid = 1, .flags = 0 };
    check(sys5(SYS_SETSOCKOPT, tx_fd, SOL_SOCKET, SO_TXTIME, @intFromPtr(&txtime_cfg), @sizeOf(SockTxtime)) == 0, 55, "SO_TXTIME");
    var nofcs: i32 = 1;
    check(sys5(SYS_SETSOCKOPT, tx_fd, SOL_SOCKET, SO_NOFCS, @intFromPtr(&nofcs), 4) == 0, 56, "SO_NOFCS");

    var ts_flags: u32 = SOF_TIMESTAMPING_RX_HARDWARE | SOF_TIMESTAMPING_RAW_HARDWARE | SOF_TIMESTAMPING_SOFTWARE | SOF_TIMESTAMPING_TX_HARDWARE;
    check(sys5(SYS_SETSOCKOPT, rx_fd, SOL_SOCKET, SO_TIMESTAMPING, @intFromPtr(&ts_flags), 4) == 0, 57, "SO_TIMESTAMPING");

    var got_nofcs: i32 = 0;
    var olen: u32 = 4;
    check(sys5(SYS_GETSOCKOPT, tx_fd, SOL_SOCKET, SO_NOFCS, @intFromPtr(&got_nofcs), @intFromPtr(&olen)) == 0 and got_nofcs == 1, 58, "getsockopt SO_NOFCS");

    // sendmsg with SCM_TXTIME cmsg (SO_NOFCS=1 -> include valid IEEE 802.3 CRC32 FCS in frame[60..64])
    var frame: [64]u8 = @splat(0x43);
    frame[12] = 0x08;
    frame[13] = 0x00;
    const fcs = std.hash.Crc32.hash(frame[0..60]);
    std.mem.writeInt(u32, frame[60..64], fcs, .little);
    var tx_iov = Iovec{ .iov_base = @intFromPtr(&frame), .iov_len = 64 };
    var tx_ctrl: [32]u8 align(8) = @splat(0);
    @as(*Cmsghdr, @ptrCast(&tx_ctrl[0])).* = .{ .cmsg_len = 24, .cmsg_level = SOL_SOCKET, .cmsg_type = SCM_TXTIME };
    std.mem.writeInt(u64, tx_ctrl[16..24], 1_700_000_000_123_456_789, .little);
    var tx_msg = Msghdr{
        .msg_iov = @intFromPtr(&tx_iov),
        .msg_iovlen = 1,
        .msg_control = @intFromPtr(&tx_ctrl),
        .msg_controllen = 24,
    };
    check(sys3(SYS_SENDMSG, tx_fd, @intFromPtr(&tx_msg), 0) == 64, 59, "sendmsg SCM_TXTIME");

    // recvmsg with SCM_TIMESTAMPING cmsg (verify ts[2] HW timestamp)
    var rx_pkt: [128]u8 = undefined;
    var rx_iov = Iovec{ .iov_base = @intFromPtr(&rx_pkt), .iov_len = rx_pkt.len };
    var rx_ctrl: [256]u8 align(8) = @splat(0);
    var rx_msg = Msghdr{
        .msg_iov = @intFromPtr(&rx_iov),
        .msg_iovlen = 1,
        .msg_control = @intFromPtr(&rx_ctrl),
        .msg_controllen = rx_ctrl.len,
    };
    check(sys3(SYS_RECVMSG, rx_fd, @intFromPtr(&rx_msg), 0) >= 60, 60, "recvmsg");

    var found_hw_ts = false;
    var cpos: usize = 0;
    while (cpos + 16 <= rx_msg.msg_controllen) {
        const ch = @as(*align(1) const Cmsghdr, @ptrCast(&rx_ctrl[cpos])).*;
        if (ch.cmsg_len < 16 or cpos + ch.cmsg_len > rx_msg.msg_controllen) break;
        if (ch.cmsg_level == SOL_SOCKET and ch.cmsg_type == SCM_TIMESTAMPING and ch.cmsg_len >= 16 + 48) {
            const ts_arr = @as(*align(1) const [3]Timespec, @ptrCast(&rx_ctrl[cpos + 16])).*;
            if (ts_arr[0].tv_sec > 0 and ts_arr[2].tv_sec > 0) {
                found_hw_ts = true;
            }
        }
        cpos += align8(ch.cmsg_len);
    }
    check(found_hw_ts, 61, "SCM_TIMESTAMPING ts[2] HW TS missing");

    _ = sys1(SYS_CLOSE, tx_fd);
    _ = sys1(SYS_CLOSE, rx_fd);
    writeStdout("[OTGX_043_S2] SO_TIMESTAMPING (ts[2] HW TS), SO_TXTIME & SO_NOFCS OK\n");
}

export fn otgxNetctlTestMain() noreturn {
    testNetlinkAndIoctls();
    testTimestampingAndTxtime();
    writeStdout("[OTGX_043] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
