// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-044 verifier: AF_PACKET SOCK_RAW + TPACKET_V3 RX / TPACKET_V2 TX mmap rings
// + Tinux Raw-PHY ABI (PACKET_TINUX_PHY_CAP=0x7F00, PACKET_TINUX_PHY_MODE=0x7F01,
// PACKET_TINUX_LINK_MODE=0x7F02, SCM_TINUX_PHY_META=0x7F10, SCM_TINUX_PHY_TX=0x7F11, SO_NOFCS)
// sending & receiving Bad CRC, Undersize (<64B), Oversize, Dribble, Alignment, and raw FCS frames.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_POLL: usize = 7;
const SYS_MMAP: usize = 9;
const SYS_MUNMAP: usize = 11;
const SYS_IOCTL: usize = 16;
const SYS_SOCKET: usize = 41;
const SYS_SENDTO: usize = 44;
const SYS_SENDMSG: usize = 46;
const SYS_RECVMSG: usize = 47;
const SYS_BIND: usize = 49;
const SYS_SETSOCKOPT: usize = 54;
const SYS_GETSOCKOPT: usize = 55;
const SYS_EXIT_GROUP: usize = 231;

const AF_PACKET: u16 = 17;
const SOCK_RAW: usize = 3;
const ETH_P_ALL_BE: u16 = 0x0300;

const SOL_SOCKET: usize = 1;
const SO_NOFCS: usize = 43;

const SOL_PACKET: usize = 263;
const PACKET_RX_RING: usize = 5;
const PACKET_STATISTICS: usize = 6;
const PACKET_VERSION: usize = 10;
const PACKET_TX_RING: usize = 13;
const PACKET_TINUX_PHY_CAP: usize = 0x7F00;
const PACKET_TINUX_PHY_MODE: usize = 0x7F01;
const PACKET_TINUX_LINK_MODE: usize = 0x7F02;
const SCM_TINUX_PHY_META: i32 = 0x7F10;
const SCM_TINUX_PHY_TX: i32 = 0x7F11;

const TPACKET_V2: u32 = 1;
const TPACKET_V3: u32 = 2;
const TP_STATUS_KERNEL: u32 = 0;
const TP_STATUS_USER: u32 = 1 << 0;
const TP_STATUS_SEND_REQUEST: u32 = 1 << 0;
const TP_STATUS_TS_RAW_HARDWARE: u32 = 1 << 31;

const PHY_META_MAGIC: u32 = 0x544E_584D;
const PHY_CAP_MAGIC: u32 = 0x544E_5850;
const PHY_FLAG_HAS_FCS: u32 = 1 << 0;
const PHY_FLAG_BAD_CRC: u32 = 1 << 1;
const PHY_FLAG_UNDERSIZE: u32 = 1 << 2;
const PHY_FLAG_OVERSIZE: u32 = 1 << 3;
const PHY_FLAG_DRIBBLE: u32 = 1 << 4;
const PHY_FLAG_ALIGNMENT: u32 = 1 << 5;
const PHY_FLAG_TX_RAW_FCS: u32 = 1 << 6;

const PHY_MODE_RX_ERRORED: u32 = 1 << 0;
const PHY_MODE_RX_FCS: u32 = 1 << 1;
const PHY_MODE_TX_RAW_FCS: u32 = 1 << 2;
const PHY_MODE_TX_ALLOW_UNDERSIZE: u32 = 1 << 3;

const PROT_READ: usize = 1;
const PROT_WRITE: usize = 2;
const MAP_SHARED: usize = 1;
const POLLIN: i16 = 1;
const SIOCGIFINDEX: usize = 0x8933;

const SockAddrLl = extern struct {
    sll_family: u16 = AF_PACKET,
    sll_protocol: u16 = ETH_P_ALL_BE,
    sll_ifindex: i32 = 0,
    sll_hatype: u16 = 0,
    sll_pkttype: u8 = 0,
    sll_halen: u8 = 0,
    sll_addr: [8]u8 = @splat(0),
};

const IfReq = extern struct {
    ifr_name: [16]u8 = @splat(0),
    ifr_ifru: extern union {
        ifindex: i32,
        raw: [24]u8,
    } = .{ .raw = @splat(0) },
};

const TinuxPhyCap = extern struct {
    magic: u32 = 0,
    version: u32 = 0,
    caps: u64 = 0,
    max_speed_mbps: u32 = 0,
    phc_clock_id: u32 = 0,
    reserved: [2]u32 = @splat(0),
};

const TinuxPhyMeta = extern struct {
    magic: u32 = PHY_META_MAGIC,
    flags: u32 = 0,
    fcs_wire: u32 = 0,
    fcs_computed: u32 = 0,
    wire_bit_len: u32 = 0,
    reserved: u32 = 0,
    hw_ts_ns: u64 = 0,
};

const TinuxLinkModeReq = extern struct {
    ifindex: u32 = 0,
    mode: u32 = 0,
};

const TpacketReq = extern struct {
    tp_block_size: u32 = 0,
    tp_block_nr: u32 = 0,
    tp_frame_size: u32 = 0,
    tp_frame_nr: u32 = 0,
};

const TpacketReq3 = extern struct {
    tp_block_size: u32 = 0,
    tp_block_nr: u32 = 0,
    tp_frame_size: u32 = 0,
    tp_frame_nr: u32 = 0,
    tp_retire_blk_tov: u32 = 0,
    tp_sizeof_priv: u32 = 0,
    tp_feature_req_word: u32 = 0,
};

const Tpacket2Hdr = extern struct {
    tp_status: u32 = 0,
    tp_len: u32 = 0,
    tp_snaplen: u32 = 0,
    tp_mac: u16 = 0,
    tp_net: u16 = 0,
    tp_sec: u32 = 0,
    tp_nsec: u32 = 0,
    tp_vlan_tci: u16 = 0,
    tp_vlan_tpid: u16 = 0,
    tp_padding: [4]u8 = @splat(0),
};

const TpacketHdrV1 = extern struct {
    block_status: u32 = 0,
    num_pkts: u32 = 0,
    offset_to_first_pkt: u32 = 0,
    blk_len: u32 = 0,
    seq_num: u64 = 0,
    ts_first_pkt_sec: u32 = 0,
    ts_first_pkt_nsec: u32 = 0,
    ts_last_pkt_sec: u32 = 0,
    ts_last_pkt_nsec: u32 = 0,
};

const TpacketBlockDesc = extern struct {
    version: u32 = 0,
    offset_to_priv: u32 = 0,
    hdr: TpacketHdrV1 = .{},
};

const Tpacket3Hdr = extern struct {
    tp_next_offset: u32 = 0,
    tp_sec: u32 = 0,
    tp_nsec: u32 = 0,
    tp_snaplen: u32 = 0,
    tp_len: u32 = 0,
    tp_status: u32 = 0,
    tp_mac: u16 = 0,
    tp_net: u16 = 0,
    tp_rxhash: u32 = 0,
    tp_vlan_tci: u32 = 0,
    tp_vlan_tpid: u16 = 0,
    tp_padding_hv1: u16 = 0,
    tp_padding: [8]u8 = @splat(0),
};

const TpacketStats = extern struct {
    tp_packets: u32 = 0,
    tp_drops: u32 = 0,
};

const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,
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

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call otgxPacketTestMain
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
    const line = std.fmt.bufPrint(&buf, "[OTGX_044] FAIL code={d}: {s}\n", .{ code, msg }) catch "[OTGX_044] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn crc32Ieee(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= b;
        for (0..8) |_| {
            crc = if ((crc & 1) != 0) (0xEDB8_8320 ^ (crc >> 1)) else (crc >> 1);
        }
    }
    return ~crc;
}

fn getIfindex(fd: usize, name: []const u8) u32 {
    var req = IfReq{};
    @memcpy(req.ifr_name[0..name.len], name);
    check(sys3(SYS_IOCTL, fd, SIOCGIFINDEX, @intFromPtr(&req)) == 0, 10, "SIOCGIFINDEX");
    return @intCast(req.ifr_ifru.ifindex);
}

fn align8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}

fn readCmsgMeta(rx_cmsg_fd: usize, buf: []u8) struct { len: usize, meta: TinuxPhyMeta } {
    var iov = Iovec{ .iov_base = @intFromPtr(buf.ptr), .iov_len = buf.len };
    var ctrl: [128]u8 align(8) = @splat(0);
    var msg = Msghdr{
        .msg_iov = @intFromPtr(&iov),
        .msg_iovlen = 1,
        .msg_control = @intFromPtr(&ctrl),
        .msg_controllen = ctrl.len,
    };
    const r = sys3(SYS_RECVMSG, rx_cmsg_fd, @intFromPtr(&msg), 0);
    check(r > 0, 70, "recvmsg cmsg");

    var pos: usize = 0;
    while (pos + 16 <= msg.msg_controllen) {
        const ch = @as(*align(1) const Cmsghdr, @ptrCast(&ctrl[pos])).*;
        if (ch.cmsg_len < 16 or pos + ch.cmsg_len > msg.msg_controllen) break;
        if (ch.cmsg_level == SOL_PACKET and ch.cmsg_type == SCM_TINUX_PHY_META and ch.cmsg_len >= 16 + 32) {
            const meta = @as(*align(1) const TinuxPhyMeta, @ptrCast(&ctrl[pos + 16])).*;
            return .{ .len = @intCast(r), .meta = meta };
        }
        pos += align8(ch.cmsg_len);
    }
    fail(71, "missing SCM_TINUX_PHY_META");
}

fn sendWithTxMeta(tx_fd: usize, frame: []const u8, meta: TinuxPhyMeta) void {
    var iov = Iovec{ .iov_base = @intFromPtr(frame.ptr), .iov_len = frame.len };
    var ctrl: [64]u8 align(8) = @splat(0);
    @as(*Cmsghdr, @ptrCast(&ctrl[0])).* = .{
        .cmsg_len = 16 + 32,
        .cmsg_level = SOL_PACKET,
        .cmsg_type = SCM_TINUX_PHY_TX,
    };
    @memcpy(ctrl[16..48], std.mem.asBytes(&meta));
    var msg = Msghdr{
        .msg_iov = @intFromPtr(&iov),
        .msg_iovlen = 1,
        .msg_control = @intFromPtr(&ctrl),
        .msg_controllen = 48,
    };
    check(sys3(SYS_SENDMSG, tx_fd, @intFromPtr(&msg), 0) == @as(isize, @intCast(frame.len)), 75, "sendmsg SCM_TINUX_PHY_TX");
}

export fn otgxPacketTestMain() noreturn {
    const rx_ring_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    const tx_ring_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    const rx_cmsg_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    const tx_cmsg_fd: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));

    const v0_if = getIfindex(tx_ring_fd, "veth0");
    const v1_if = getIfindex(rx_ring_fd, "veth1");

    // 1. Check PACKET_TINUX_PHY_CAP (0x7F00)
    var cap = TinuxPhyCap{};
    var cap_len: u32 = @sizeOf(TinuxPhyCap);
    check(sys5(SYS_GETSOCKOPT, rx_ring_fd, SOL_PACKET, PACKET_TINUX_PHY_CAP, @intFromPtr(&cap), @intFromPtr(&cap_len)) == 0, 20, "PHY_CAP");
    check(cap.magic == PHY_CAP_MAGIC and cap.version == 1 and cap.caps == 0x3FF and cap.max_speed_mbps == 800_000, 21, "PHY_CAP mismatch");

    // 2. Bind and enable raw_phy_wire + PHY_MODE + SO_NOFCS
    check(sys3(SYS_BIND, rx_ring_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(v1_if) }), @sizeOf(SockAddrLl)) == 0, 22, "bind rx_ring");
    check(sys3(SYS_BIND, tx_ring_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(v0_if) }), @sizeOf(SockAddrLl)) == 0, 23, "bind tx_ring");
    check(sys3(SYS_BIND, rx_cmsg_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(v1_if) }), @sizeOf(SockAddrLl)) == 0, 24, "bind rx_cmsg");
    check(sys3(SYS_BIND, tx_cmsg_fd, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(v0_if) }), @sizeOf(SockAddrLl)) == 0, 25, "bind tx_cmsg");

    var lm0 = TinuxLinkModeReq{ .ifindex = v0_if, .mode = 0 };
    var lm1 = TinuxLinkModeReq{ .ifindex = v1_if, .mode = 0 };
    check(sys5(SYS_SETSOCKOPT, tx_ring_fd, SOL_PACKET, PACKET_TINUX_LINK_MODE, @intFromPtr(&lm0), @sizeOf(TinuxLinkModeReq)) == 0, 26, "lm0");
    check(sys5(SYS_SETSOCKOPT, rx_ring_fd, SOL_PACKET, PACKET_TINUX_LINK_MODE, @intFromPtr(&lm1), @sizeOf(TinuxLinkModeReq)) == 0, 27, "lm1");

    var pmode: u32 = PHY_MODE_RX_ERRORED | PHY_MODE_RX_FCS | PHY_MODE_TX_RAW_FCS | PHY_MODE_TX_ALLOW_UNDERSIZE;
    for ([_]usize{ rx_ring_fd, tx_ring_fd, rx_cmsg_fd, tx_cmsg_fd }) |fd| {
        check(sys5(SYS_SETSOCKOPT, fd, SOL_PACKET, PACKET_TINUX_PHY_MODE, @intFromPtr(&pmode), 4) == 0, 28, "PHY_MODE");
    }
    var nofcs: i32 = 1;
    check(sys5(SYS_SETSOCKOPT, tx_ring_fd, SOL_SOCKET, SO_NOFCS, @intFromPtr(&nofcs), 4) == 0, 29, "SO_NOFCS");

    // 3. Setup TPACKET_V3 RX ring (4 blocks * 4096 = 16384B) & TPACKET_V2 TX ring (2 blocks * 4096 = 8192B)
    var v3: u32 = TPACKET_V3;
    var v2: u32 = TPACKET_V2;
    check(sys5(SYS_SETSOCKOPT, rx_ring_fd, SOL_PACKET, PACKET_VERSION, @intFromPtr(&v3), 4) == 0, 30, "TPACKET_V3");
    check(sys5(SYS_SETSOCKOPT, tx_ring_fd, SOL_PACKET, PACKET_VERSION, @intFromPtr(&v2), 4) == 0, 31, "TPACKET_V2");

    const rx_req = TpacketReq3{ .tp_block_size = 4096, .tp_block_nr = 4, .tp_frame_size = 2048, .tp_frame_nr = 8, .tp_retire_blk_tov = 0 };
    const tx_req = TpacketReq{ .tp_block_size = 4096, .tp_block_nr = 2, .tp_frame_size = 2048, .tp_frame_nr = 4 };
    check(sys5(SYS_SETSOCKOPT, rx_ring_fd, SOL_PACKET, PACKET_RX_RING, @intFromPtr(&rx_req), @sizeOf(TpacketReq3)) == 0, 32, "PACKET_RX_RING");
    check(sys5(SYS_SETSOCKOPT, tx_ring_fd, SOL_PACKET, PACKET_TX_RING, @intFromPtr(&tx_req), @sizeOf(TpacketReq)) == 0, 33, "PACKET_TX_RING");

    const rx_map_s = sys6(SYS_MMAP, 0, 4 * 4096, PROT_READ | PROT_WRITE, MAP_SHARED, rx_ring_fd, 0);
    const tx_map_s = sys6(SYS_MMAP, 0, 2 * 4096, PROT_READ | PROT_WRITE, MAP_SHARED, tx_ring_fd, 0);
    check(rx_map_s > 0 and tx_map_s > 0, 34, "mmap tpacket rings");
    const rx_base: usize = @intCast(rx_map_s);
    const tx_base: usize = @intCast(tx_map_s);

    // 4. Send 3 frames via TPACKET_V2 TX ring: (a) Bad CRC 64B, (b) Undersize 40B, (c) Oversize 1524B
    // Slot 0: Bad CRC 64B
    var f_badcrc: [64]u8 = @splat(0xAA);
    f_badcrc[12] = 0x08;
    f_badcrc[13] = 0x00;
    const crc_good = crc32Ieee(f_badcrc[0..60]);
    std.mem.writeInt(u32, f_badcrc[60..64], crc_good ^ 0xDEAD_BEEF, .little);
    const tx0 = @as(*Tpacket2Hdr, @ptrFromInt(tx_base));
    tx0.* = .{ .tp_status = 0, .tp_len = 64, .tp_snaplen = 64, .tp_mac = 32 };
    @memcpy(@as([*]u8, @ptrFromInt(tx_base + 32))[0..64], &f_badcrc);
    @atomicStore(u32, &tx0.tp_status, TP_STATUS_SEND_REQUEST, .release);

    // Slot 1: Undersize 40B
    var f_under: [40]u8 = @splat(0xBB);
    f_under[12] = 0x08;
    f_under[13] = 0x00;
    std.mem.writeInt(u32, f_under[36..40], crc32Ieee(f_under[0..36]), .little);
    const tx1 = @as(*Tpacket2Hdr, @ptrFromInt(tx_base + 2048));
    tx1.* = .{ .tp_status = 0, .tp_len = 40, .tp_snaplen = 40, .tp_mac = 32 };
    @memcpy(@as([*]u8, @ptrFromInt(tx_base + 2048 + 32))[0..40], &f_under);
    @atomicStore(u32, &tx1.tp_status, TP_STATUS_SEND_REQUEST, .release);

    // Slot 2: Oversize 1524B
    var f_over: [1524]u8 = @splat(0xCC);
    f_over[12] = 0x08;
    f_over[13] = 0x00;
    std.mem.writeInt(u32, f_over[1520..1524], crc32Ieee(f_over[0..1520]), .little);
    const tx2 = @as(*Tpacket2Hdr, @ptrFromInt(tx_base + 4096));
    tx2.* = .{ .tp_status = 0, .tp_len = 1524, .tp_snaplen = 1524, .tp_mac = 32 };
    @memcpy(@as([*]u8, @ptrFromInt(tx_base + 4096 + 32))[0..1524], &f_over);
    @atomicStore(u32, &tx2.tp_status, TP_STATUS_SEND_REQUEST, .release);

    // Flush TPACKET_V2 TX ring
    check(sys6(SYS_SENDTO, tx_ring_fd, 0, 0, 0, 0, 0) == 0, 35, "tpacket_v2 sendto flush");

    // Verify all 3 appear in TPACKET_V3 RX ring with HW timestamps and expected lengths/flags
    var pfd = PollFd{ .fd = @intCast(rx_ring_fd), .events = POLLIN };
    check(sys3(SYS_POLL, @intFromPtr(&pfd), 1, 1000) >= 1 and (pfd.revents & POLLIN) != 0, 36, "poll rx_ring");

    var seen_ring_pkts: usize = 0;
    var ring_saw_badcrc = false;
    var ring_saw_under = false;
    var ring_saw_over = false;
    var blk_i: usize = 0;
    while (blk_i < 4) : (blk_i += 1) {
        const bdesc = @as(*TpacketBlockDesc, @ptrFromInt(rx_base + blk_i * 4096));
        const st = @atomicLoad(u32, &bdesc.hdr.block_status, .acquire);
        if ((st & TP_STATUS_USER) == 0) continue;
        var p_off = rx_base + blk_i * 4096 + bdesc.hdr.offset_to_first_pkt;
        var pi: u32 = 0;
        while (pi < bdesc.hdr.num_pkts) : (pi += 1) {
            const p3 = @as(*const Tpacket3Hdr, @ptrFromInt(p_off));
            check((p3.tp_status & TP_STATUS_TS_RAW_HARDWARE) != 0, 37, "missing TS_RAW_HARDWARE");
            if (p3.tp_len == 64 and (p3.tp_rxhash & PHY_FLAG_BAD_CRC) != 0) ring_saw_badcrc = true;
            if (p3.tp_len == 40 and (p3.tp_rxhash & PHY_FLAG_UNDERSIZE) != 0) ring_saw_under = true;
            if (p3.tp_len == 1524 and (p3.tp_rxhash & PHY_FLAG_OVERSIZE) != 0) ring_saw_over = true;
            seen_ring_pkts += 1;
            if (p3.tp_next_offset == 0) break;
            p_off += p3.tp_next_offset;
        }
        @atomicStore(u32, &bdesc.hdr.block_status, TP_STATUS_KERNEL, .release);
    }
    check(seen_ring_pkts == 3 and ring_saw_badcrc and ring_saw_under and ring_saw_over, 38, "TPACKET_V3 missing error classes");

    // Verify rx_cmsg_fd received the same 3 via SCM_TINUX_PHY_META
    var cmsg_buf: [2048]u8 = undefined;
    const m0 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m0.len == 64 and (m0.meta.flags & PHY_FLAG_BAD_CRC) != 0 and m0.meta.fcs_wire != m0.meta.fcs_computed and m0.meta.hw_ts_ns != 0, 40, "cmsg bad_crc");
    const m1 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m1.len == 40 and (m1.meta.flags & PHY_FLAG_UNDERSIZE) != 0, 41, "cmsg undersize");
    const m2 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m2.len == 1524 and (m2.meta.flags & PHY_FLAG_OVERSIZE) != 0, 42, "cmsg oversize");

    // 5. Send Dribble, Alignment, and valid Raw-FCS frames via SCM_TINUX_PHY_TX
    var f_valid: [64]u8 = f_badcrc;
    std.mem.writeInt(u32, f_valid[60..64], crc_good, .little);

    // (d) Dribble (wire_bit_len = 64*8 + 4, valid FCS)
    sendWithTxMeta(tx_cmsg_fd, &f_valid, .{
        .flags = PHY_FLAG_HAS_FCS | PHY_FLAG_TX_RAW_FCS | PHY_FLAG_DRIBBLE,
        .wire_bit_len = 64 * 8 + 4,
    });
    const m3 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m3.len == 64 and (m3.meta.flags & PHY_FLAG_DRIBBLE) != 0, 43, "cmsg dribble");

    // (e) Alignment (wire_bit_len = 64*8 + 4, bad FCS)
    sendWithTxMeta(tx_cmsg_fd, &f_badcrc, .{
        .flags = PHY_FLAG_HAS_FCS | PHY_FLAG_TX_RAW_FCS | PHY_FLAG_BAD_CRC | PHY_FLAG_DRIBBLE | PHY_FLAG_ALIGNMENT,
        .wire_bit_len = 64 * 8 + 4,
    });
    const m4 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m4.len == 64 and (m4.meta.flags & (PHY_FLAG_ALIGNMENT | PHY_FLAG_BAD_CRC | PHY_FLAG_DRIBBLE)) == (PHY_FLAG_ALIGNMENT | PHY_FLAG_BAD_CRC | PHY_FLAG_DRIBBLE), 44, "cmsg alignment");

    // (f) Clean Raw FCS 64B frame
    sendWithTxMeta(tx_cmsg_fd, &f_valid, .{
        .flags = PHY_FLAG_HAS_FCS | PHY_FLAG_TX_RAW_FCS,
    });
    const m5 = readCmsgMeta(rx_cmsg_fd, &cmsg_buf);
    check(m5.len == 64 and m5.meta.fcs_wire == m5.meta.fcs_computed and (m5.meta.flags & PHY_FLAG_BAD_CRC) == 0, 45, "cmsg raw valid fcs");

    var pstats = TpacketStats{};
    var pslen: u32 = @sizeOf(TpacketStats);
    check(sys5(SYS_GETSOCKOPT, rx_ring_fd, SOL_PACKET, PACKET_STATISTICS, @intFromPtr(&pstats), @intFromPtr(&pslen)) == 0, 46, "PACKET_STATISTICS");
    check(pstats.tp_packets >= 6 and pstats.tp_drops == 0, 47, "unexpected drops");

    _ = sys2(SYS_MUNMAP, rx_base, 4 * 4096);
    _ = sys2(SYS_MUNMAP, tx_base, 2 * 4096);
    _ = sys1(SYS_CLOSE, rx_ring_fd);
    _ = sys1(SYS_CLOSE, tx_ring_fd);
    _ = sys1(SYS_CLOSE, rx_cmsg_fd);
    _ = sys1(SYS_CLOSE, tx_cmsg_fd);

    writeStdout("[OTGX_044] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
