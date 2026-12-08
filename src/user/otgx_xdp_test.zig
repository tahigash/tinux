// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-045 verifier: AF_XDP Zero-Copy (UMEM + 4 mmap rings + 32B TinuxPhyMeta headroom),
// SYS_BPF (321) XSKMAP/ARRAY/PERCPU_ARRAY/BPF_PROG_TYPE_XDP/BPF_LINK_CREATE,
// and XDP_TINUX_ATTACH_NATIVE (0x7F20) split-path classifier.

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_POLL: usize = 7;
const SYS_MMAP: usize = 9;
const SYS_MUNMAP: usize = 11;
const SYS_IOCTL: usize = 16;
const SYS_SOCKET: usize = 41;
const SYS_SENDTO: usize = 44;
const SYS_RECVFROM: usize = 45;
const SYS_BIND: usize = 49;
const SYS_SETSOCKOPT: usize = 54;
const SYS_GETSOCKOPT: usize = 55;
const SYS_EXIT_GROUP: usize = 231;
const SYS_BPF: usize = 321;

const AF_PACKET: u16 = 17;
const AF_XDP: u16 = 44;
const SOCK_RAW: usize = 3;
const ETH_P_ALL_BE: u16 = 0x0300;
const MSG_DONTWAIT: usize = 0x40;

const SOL_PACKET: usize = 263;
const PACKET_TINUX_LINK_MODE: usize = 0x7F02;

const SOL_XDP: usize = 283;
const XDP_MMAP_OFFSETS: usize = 1;
const XDP_RX_RING: usize = 2;
const XDP_TX_RING: usize = 3;
const XDP_UMEM_REG: usize = 4;
const XDP_UMEM_FILL_RING: usize = 5;
const XDP_UMEM_COMPLETION_RING: usize = 6;
const XDP_STATISTICS: usize = 7;
const XDP_OPTIONS: usize = 8;
const XDP_TINUX_ATTACH_NATIVE: usize = 0x7F20;

const XDP_OPTIONS_ZEROCOPY: u32 = 1 << 0;
const XDP_ZEROCOPY: u16 = 1 << 2;

const XDP_PGOFF_RX_RING: usize = 0x0000_0000;
const XDP_PGOFF_TX_RING: usize = 0x8000_0000;
const XDP_UMEM_PGOFF_FILL_RING: usize = 0x1_0000_0000;
const XDP_UMEM_PGOFF_COMPLETION_RING: usize = 0x1_8000_0000;

const BPF_MAP_CREATE: usize = 0;
const BPF_MAP_LOOKUP_ELEM: usize = 1;
const BPF_MAP_UPDATE_ELEM: usize = 2;
const BPF_PROG_LOAD: usize = 5;
const BPF_OBJ_GET_INFO_BY_FD: usize = 15;
const BPF_LINK_CREATE: usize = 28;

const BPF_MAP_TYPE_ARRAY: u32 = 2;
const BPF_MAP_TYPE_PERCPU_ARRAY: u32 = 6;
const BPF_MAP_TYPE_XSKMAP: u32 = 17;
const BPF_PROG_TYPE_XDP: u32 = 6;

const PHY_META_MAGIC: u32 = 0x544E_584D;
const PHY_FLAG_HAS_FCS: u32 = 1 << 0;
const PHY_FLAG_BAD_CRC: u32 = 1 << 1;
const PHY_FLAG_UNDERSIZE: u32 = 1 << 2;
const PHY_FLAG_TX_RAW_FCS: u32 = 1 << 6;
const PHY_FLAG_HW_TIMESTAMP: u32 = 1 << 7;

const PROT_READ: usize = 1;
const PROT_WRITE: usize = 2;
const MAP_SHARED: usize = 1;
const MAP_PRIVATE: usize = 2;
const MAP_ANONYMOUS: usize = 0x20;
const POLLIN: i16 = 1;
const SIOCGIFINDEX: usize = 0x8933;

const IfReq = extern struct {
    ifr_name: [16]u8 = @splat(0),
    ifr_ifru: extern union {
        ifindex: i32,
        raw: [24]u8,
    } = .{ .raw = @splat(0) },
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

const TinuxPhyMeta = extern struct {
    magic: u32 = PHY_META_MAGIC,
    flags: u32 = 0,
    fcs_wire: u32 = 0,
    fcs_computed: u32 = 0,
    wire_bit_len: u32 = 0,
    reserved: u32 = 0,
    hw_ts_ns: u64 = 0,
};

const SockaddrXdp = extern struct {
    sxdp_family: u16 = AF_XDP,
    sxdp_flags: u16 = 0,
    sxdp_ifindex: u32 = 0,
    sxdp_queue_id: u32 = 0,
    sxdp_shared_umem_fd: u32 = 0,
};

const XdpUmemReg = extern struct {
    addr: u64 = 0,
    len: u64 = 0,
    chunk_size: u32 = 0,
    headroom: u32 = 0,
    flags: u32 = 0,
    tx_metadata_len: u32 = 0,
};

const XdpRingOffset = extern struct {
    producer: u64 = 0,
    consumer: u64 = 0,
    desc: u64 = 0,
    flags: u64 = 0,
};

const XdpMmapOffsets = extern struct {
    rx: XdpRingOffset = .{},
    tx: XdpRingOffset = .{},
    fr: XdpRingOffset = .{},
    cr: XdpRingOffset = .{},
};

const XdpDesc = extern struct {
    addr: u64 = 0,
    len: u32 = 0,
    options: u32 = 0,
};

const PollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,
};

const BpfAttrMapCreate = extern struct {
    map_type: u32 = 0,
    key_size: u32 = 0,
    value_size: u32 = 0,
    max_entries: u32 = 0,
    map_flags: u32 = 0,
    inner_map_fd: u32 = 0,
    numa_node: u32 = 0,
    map_name: [16]u8 = @splat(0),
    map_ifindex: u32 = 0,
    btf_fd: u32 = 0,
    btf_key_type_id: u32 = 0,
    btf_value_type_id: u32 = 0,
    btf_vmlinux_value_type_id: u32 = 0,
    map_extra: u64 = 0,
};

const BpfAttrMapElem = extern struct {
    map_fd: u32 = 0,
    _pad0: u32 = 0,
    key: u64 = 0,
    value_or_next_key: u64 = 0,
    flags: u64 = 0,
};

const BpfAttrProgLoad = extern struct {
    prog_type: u32 = 0,
    insn_cnt: u32 = 0,
    insns: u64 = 0,
    license: u64 = 0,
    log_level: u32 = 0,
    log_size: u32 = 0,
    log_buf: u64 = 0,
    kern_version: u32 = 0,
    prog_flags: u32 = 0,
    prog_name: [16]u8 = @splat(0),
    prog_ifindex: u32 = 0,
    expected_attach_type: u32 = 0,
};

const BpfAttrGetInfo = extern struct {
    bpf_fd: u32 = 0,
    info_len: u32 = 0,
    info: u64 = 0,
};

const BpfAttrLinkCreate = extern struct {
    prog_fd: u32 = 0,
    target_fd: u32 = 0,
    attach_type: u32 = 0,
    flags: u32 = 0,
};

const BpfProgInfo = extern struct {
    type: u32 = 0,
    id: u32 = 0,
    tag: [8]u8 = @splat(0),
    jited_prog_len: u32 = 0,
    xlated_prog_len: u32 = 0,
    jited_prog_insns: u64 = 0,
    xlated_prog_insns: u64 = 0,
    load_time: u64 = 0,
    created_by_uid: u32 = 0,
    nr_map_ids: u32 = 0,
    map_ids: u64 = 0,
    name: [16]u8 = @splat(0),
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call otgxXdpTestMain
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
    const line = std.fmt.bufPrint(&buf, "[OTGX_045] FAIL code={d}: {s}\n", .{ code, msg }) catch "[OTGX_045] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn getIfindex(fd: usize, name: []const u8) u32 {
    var req = IfReq{};
    @memcpy(req.ifr_name[0..name.len], name);
    check(sys3(SYS_IOCTL, fd, SIOCGIFINDEX, @intFromPtr(&req)) == 0, 10, "SIOCGIFINDEX");
    return @intCast(req.ifr_ifru.ifindex);
}

const MappedXdp = struct {
    fd: usize,
    umem: usize,
    umem_len: usize,
    rx_ring: usize,
    tx_ring: usize,
    fill_ring: usize,
    comp_ring: usize,
    offs: XdpMmapOffsets,
};

fn setupXdpSocket(ifindex: u32) MappedXdp {
    const fd_s = sys3(SYS_SOCKET, AF_XDP, SOCK_RAW, 0);
    check(fd_s >= 0, 20, "socket AF_XDP");
    const fd: usize = @intCast(fd_s);

    const umem_len: usize = 8 * 4096;
    const umem_s = sys6(SYS_MMAP, 0, umem_len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, @bitCast(@as(isize, -1)), 0);
    check(umem_s > 0, 21, "mmap umem");
    const umem: usize = @intCast(umem_s);

    // Pre-fault all UMEM pages so kernel vmm.translate pins every physical frame
    var p: usize = 0;
    while (p < umem_len) : (p += 4096) {
        @as(*volatile u8, @ptrFromInt(umem + p)).* = 0;
    }

    const reg = XdpUmemReg{ .addr = umem, .len = umem_len, .chunk_size = 4096, .headroom = 256 };
    check(sys5(SYS_SETSOCKOPT, fd, SOL_XDP, XDP_UMEM_REG, @intFromPtr(&reg), @sizeOf(XdpUmemReg)) == 0, 22, "XDP_UMEM_REG");

    var n_entries: u32 = 8;
    check(sys5(SYS_SETSOCKOPT, fd, SOL_XDP, XDP_RX_RING, @intFromPtr(&n_entries), 4) == 0, 23, "XDP_RX_RING");
    check(sys5(SYS_SETSOCKOPT, fd, SOL_XDP, XDP_TX_RING, @intFromPtr(&n_entries), 4) == 0, 24, "XDP_TX_RING");
    check(sys5(SYS_SETSOCKOPT, fd, SOL_XDP, XDP_UMEM_FILL_RING, @intFromPtr(&n_entries), 4) == 0, 25, "XDP_UMEM_FILL_RING");
    check(sys5(SYS_SETSOCKOPT, fd, SOL_XDP, XDP_UMEM_COMPLETION_RING, @intFromPtr(&n_entries), 4) == 0, 26, "XDP_UMEM_COMPLETION_RING");

    var offs = XdpMmapOffsets{};
    var olen: u32 = @sizeOf(XdpMmapOffsets);
    check(sys5(SYS_GETSOCKOPT, fd, SOL_XDP, XDP_MMAP_OFFSETS, @intFromPtr(&offs), @intFromPtr(&olen)) == 0, 27, "XDP_MMAP_OFFSETS");

    const rx_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, XDP_PGOFF_RX_RING);
    const tx_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, XDP_PGOFF_TX_RING);
    const fr_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, XDP_UMEM_PGOFF_FILL_RING);
    const cr_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, XDP_UMEM_PGOFF_COMPLETION_RING);
    check(rx_s > 0 and tx_s > 0 and fr_s > 0 and cr_s > 0, 28, "mmap 4 xdp rings");

    const sa = SockaddrXdp{ .sxdp_family = AF_XDP, .sxdp_flags = XDP_ZEROCOPY, .sxdp_ifindex = ifindex, .sxdp_queue_id = 0 };
    check(sys3(SYS_BIND, fd, @intFromPtr(&sa), @sizeOf(SockaddrXdp)) == 0, 29, "bind AF_XDP");

    var xopts: u32 = 0;
    var xolen: u32 = 4;
    check(sys5(SYS_GETSOCKOPT, fd, SOL_XDP, XDP_OPTIONS, @intFromPtr(&xopts), @intFromPtr(&xolen)) == 0, 30, "XDP_OPTIONS");
    check((xopts & XDP_OPTIONS_ZEROCOPY) != 0, 31, "missing XDP_OPTIONS_ZEROCOPY");

    return .{
        .fd = fd,
        .umem = umem,
        .umem_len = umem_len,
        .rx_ring = @intCast(rx_s),
        .tx_ring = @intCast(tx_s),
        .fill_ring = @intCast(fr_s),
        .comp_ring = @intCast(cr_s),
        .offs = offs,
    };
}

export fn otgxXdpTestMain() noreturn {
    const ctl_pkt: usize = @intCast(sys3(SYS_SOCKET, AF_PACKET, SOCK_RAW, ETH_P_ALL_BE));
    const v0_if = getIfindex(ctl_pkt, "veth0");
    const v1_if = getIfindex(ctl_pkt, "veth1");

    // Put veth0/veth1 into raw_phy_wire mode and attach a fallback AF_PACKET socket on veth1 to verify XDP_PASS for TCP
    var lm0 = TinuxLinkModeReq{ .ifindex = v0_if, .mode = 0 };
    var lm1 = TinuxLinkModeReq{ .ifindex = v1_if, .mode = 0 };
    check(sys5(SYS_SETSOCKOPT, ctl_pkt, SOL_PACKET, PACKET_TINUX_LINK_MODE, @intFromPtr(&lm0), @sizeOf(TinuxLinkModeReq)) == 0, 11, "lm0");
    check(sys5(SYS_SETSOCKOPT, ctl_pkt, SOL_PACKET, PACKET_TINUX_LINK_MODE, @intFromPtr(&lm1), @sizeOf(TinuxLinkModeReq)) == 0, 12, "lm1");
    check(sys3(SYS_BIND, ctl_pkt, @intFromPtr(&SockAddrLl{ .sll_ifindex = @intCast(v1_if) }), @sizeOf(SockAddrLl)) == 0, 13, "bind ctl_pkt");

    const xsk_tx = setupXdpSocket(v0_if);
    const xsk_rx = setupXdpSocket(v1_if);

    // 1. SYS_BPF (321): create XSKMAP, ARRAY, PERCPU_ARRAY, update XSKMAP[0]=xsk_rx, load XDP prog, attach
    var m_xsk = BpfAttrMapCreate{ .map_type = BPF_MAP_TYPE_XSKMAP, .key_size = 4, .value_size = 4, .max_entries = 8 };
    const xsk_map_fd_s = sys3(SYS_BPF, BPF_MAP_CREATE, @intFromPtr(&m_xsk), @sizeOf(BpfAttrMapCreate));
    var m_stats = BpfAttrMapCreate{ .map_type = BPF_MAP_TYPE_PERCPU_ARRAY, .key_size = 4, .value_size = 32, .max_entries = 4 };
    const stats_map_fd_s = sys3(SYS_BPF, BPF_MAP_CREATE, @intFromPtr(&m_stats), @sizeOf(BpfAttrMapCreate));
    var m_cfg = BpfAttrMapCreate{ .map_type = BPF_MAP_TYPE_ARRAY, .key_size = 4, .value_size = 16, .max_entries = 4 };
    const cfg_map_fd_s = sys3(SYS_BPF, BPF_MAP_CREATE, @intFromPtr(&m_cfg), @sizeOf(BpfAttrMapCreate));
    check(xsk_map_fd_s >= 0 and stats_map_fd_s >= 0 and cfg_map_fd_s >= 0, 40, "BPF_MAP_CREATE");

    const xsk_map_fd: u32 = @intCast(xsk_map_fd_s);
    const stats_map_fd: u32 = @intCast(stats_map_fd_s);
    const cfg_map_fd: u32 = @intCast(cfg_map_fd_s);

    var key0: u32 = 0;
    var val_fd: i32 = @intCast(xsk_rx.fd);
    var upd = BpfAttrMapElem{ .map_fd = xsk_map_fd, .key = @intFromPtr(&key0), .value_or_next_key = @intFromPtr(&val_fd) };
    check(sys3(SYS_BPF, BPF_MAP_UPDATE_ELEM, @intFromPtr(&upd), @sizeOf(BpfAttrMapElem)) == 0, 41, "XSKMAP update");

    // Minimal eBPF insn stream referencing xsk_map_fd & stats_map_fd via BPF_PSEUDO_MAP_FD (0x18, src=1) + EXIT (0x95)
    var insns: [6][8]u8 = @splat(@splat(0));
    insns[0][0] = 0x18;
    insns[0][1] = 0x11;
    std.mem.writeInt(i32, insns[0][4..8], @intCast(xsk_map_fd), .little);
    insns[2][0] = 0x18;
    insns[2][1] = 0x12;
    std.mem.writeInt(i32, insns[2][4..8], @intCast(stats_map_fd), .little);
    insns[4][0] = 0xB7; // mov64 r0, 2 (XDP_PASS)
    std.mem.writeInt(i32, insns[4][4..8], 2, .little);
    insns[5][0] = 0x95; // exit

    const lic = "Dual MIT/Apache-2.0\x00";
    var pload = BpfAttrProgLoad{
        .prog_type = BPF_PROG_TYPE_XDP,
        .insn_cnt = 6,
        .insns = @intFromPtr(&insns),
        .license = @intFromPtr(lic.ptr),
    };
    @memcpy(pload.prog_name[0..8], "otgx_xdp");
    const prog_fd_s = sys3(SYS_BPF, BPF_PROG_LOAD, @intFromPtr(&pload), @sizeOf(BpfAttrProgLoad));
    check(prog_fd_s >= 0, 42, "BPF_PROG_LOAD");
    const prog_fd: u32 = @intCast(prog_fd_s);

    var pinfo = BpfProgInfo{};
    var ginfo = BpfAttrGetInfo{ .bpf_fd = prog_fd, .info_len = @sizeOf(BpfProgInfo), .info = @intFromPtr(&pinfo) };
    check(sys3(SYS_BPF, BPF_OBJ_GET_INFO_BY_FD, @intFromPtr(&ginfo), @sizeOf(BpfAttrGetInfo)) == 0, 43, "BPF_OBJ_GET_INFO_BY_FD");
    check(pinfo.type == BPF_PROG_TYPE_XDP and pinfo.id > 0, 44, "prog info mismatch");

    var lcreate = BpfAttrLinkCreate{ .prog_fd = prog_fd, .target_fd = v1_if };
    check(sys3(SYS_BPF, BPF_LINK_CREATE, @intFromPtr(&lcreate), @sizeOf(BpfAttrLinkCreate)) == 0, 45, "BPF_LINK_CREATE");

    // 2. Populate xsk_rx Fill Ring with chunk 0, 4096, and 8192
    const fr_desc = @as([*]u64, @ptrFromInt(xsk_rx.fill_ring + xsk_rx.offs.fr.desc));
    fr_desc[0] = 0;
    fr_desc[1] = 4096;
    fr_desc[2] = 8192;
    @atomicStore(u32, @as(*u32, @ptrFromInt(xsk_rx.fill_ring + xsk_rx.offs.fr.producer)), 3, .release);

    // 3. Zero-copy TX on xsk_tx: 40B undersize bad-CRC frame with 32B TinuxPhyMeta headroom at addr - 32
    const tx_data_off: u64 = 4 * 4096 + 256;
    const tx_meta = @as(*TinuxPhyMeta, @ptrFromInt(xsk_tx.umem + tx_data_off - 32));
    tx_meta.* = .{
        .magic = PHY_META_MAGIC,
        .flags = PHY_FLAG_BAD_CRC | PHY_FLAG_UNDERSIZE | PHY_FLAG_TX_RAW_FCS | PHY_FLAG_HAS_FCS,
        .fcs_wire = 0xDEAD_BEEF,
    };
    const tx_pkt = @as([*]u8, @ptrFromInt(xsk_tx.umem + tx_data_off))[0..40];
    @memset(tx_pkt, 0x77);
    tx_pkt[12] = 0x88;
    tx_pkt[13] = 0xB5; // IEEE 802.11 / raw L2 experimental EtherType -> XDP_REDIRECT

    const tx_descs = @as([*]XdpDesc, @ptrFromInt(xsk_tx.tx_ring + xsk_tx.offs.tx.desc));
    tx_descs[0] = .{ .addr = tx_data_off, .len = 40, .options = 0 };

    // Also push an IPv4/TCP control-plane packet into TX slot 1 -> must XDP_PASS to ctl_pkt!
    const tcp_data_off: u64 = 5 * 4096 + 256;
    const tcp_pkt = @as([*]u8, @ptrFromInt(xsk_tx.umem + tcp_data_off))[0..60];
    @memset(tcp_pkt, 0);
    tcp_pkt[12] = 0x08;
    tcp_pkt[13] = 0x00;
    tcp_pkt[14] = 0x45;
    tcp_pkt[23] = 6; // IPPROTO_TCP
    tx_descs[1] = .{ .addr = tcp_data_off, .len = 60, .options = 0 };

    @atomicStore(u32, @as(*u32, @ptrFromInt(xsk_tx.tx_ring + xsk_tx.offs.tx.producer)), 2, .release);
    check(sys6(SYS_SENDTO, xsk_tx.fd, 0, 0, MSG_DONTWAIT, 0, 0) >= 0, 50, "xsk_tx kick");

    // Check Completion Ring received both completed chunk addresses
    const cr_prod = @atomicLoad(u32, @as(*const u32, @ptrFromInt(xsk_tx.comp_ring + xsk_tx.offs.cr.producer)), .acquire);
    check(cr_prod == 2, 51, "comp_ring prod != 2");
    const cr_descs = @as([*]const u64, @ptrFromInt(xsk_tx.comp_ring + xsk_tx.offs.cr.desc));
    check(cr_descs[0] == tx_data_off and cr_descs[1] == tcp_data_off, 52, "comp_ring addrs mismatch");

    // 4. Verify xsk_rx received the raw OTG frame with 32B TinuxPhyMeta headroom
    var pfd = PollFd{ .fd = @intCast(xsk_rx.fd), .events = POLLIN };
    check(sys3(SYS_POLL, @intFromPtr(&pfd), 1, 1000) >= 1 and (pfd.revents & POLLIN) != 0, 53, "poll xsk_rx");

    const rx_prod = @atomicLoad(u32, @as(*const u32, @ptrFromInt(xsk_rx.rx_ring + xsk_rx.offs.rx.producer)), .acquire);
    check(rx_prod == 1, 54, "xsk_rx should redirect 1 raw frame (TCP must XDP_PASS)");
    const rx_desc = @as([*]const XdpDesc, @ptrFromInt(xsk_rx.rx_ring + xsk_rx.offs.rx.desc))[0];
    check(rx_desc.addr == 256 and rx_desc.len == 40, 55, "rx_desc addr/len mismatch");

    const rx_meta = @as(*align(1) const TinuxPhyMeta, @ptrFromInt(xsk_rx.umem + rx_desc.addr - 32)).*;
    check(rx_meta.magic == PHY_META_MAGIC, 56, "rx headroom magic");
    check((rx_meta.flags & PHY_FLAG_BAD_CRC) != 0 and (rx_meta.flags & PHY_FLAG_UNDERSIZE) != 0, 57, "rx headroom error flags");
    check((rx_meta.flags & PHY_FLAG_HW_TIMESTAMP) != 0 and rx_meta.hw_ts_ns != 0, 58, "rx headroom hw_ts_ns");
    @atomicStore(u32, @as(*u32, @ptrFromInt(xsk_rx.rx_ring + xsk_rx.offs.rx.consumer)), 1, .release);

    // 5. Verify TCP packet took XDP_PASS to ctl_pkt and BPF PERCPU_ARRAY stats counted 1 pass
    var tcp_rx: [128]u8 = undefined;
    check(sys6(SYS_RECVFROM, ctl_pkt, @intFromPtr(&tcp_rx), tcp_rx.len, MSG_DONTWAIT, 0, 0) >= 60, 59, "TCP XDP_PASS missing on ctl_pkt");

    var stats_val: [32]u8 = @splat(0);
    var lkp = BpfAttrMapElem{ .map_fd = stats_map_fd, .key = @intFromPtr(&key0), .value_or_next_key = @intFromPtr(&stats_val) };
    check(sys3(SYS_BPF, BPF_MAP_LOOKUP_ELEM, @intFromPtr(&lkp), @sizeOf(BpfAttrMapElem)) == 0, 60, "BPF stats lookup");
    const total_pkts = std.mem.readInt(u64, stats_val[0..8], .little);
    const redir_pkts = std.mem.readInt(u64, stats_val[16..24], .little);
    const pass_pkts = std.mem.readInt(u64, stats_val[24..32], .little);
    check(total_pkts >= 2 and redir_pkts >= 1 and pass_pkts >= 1, 61, "BPF split-path stats mismatch");

    // 6. Verify XDP_TINUX_ATTACH_NATIVE (0x7F20) native split-path on xsk_rx
    var enable: u32 = 1;
    check(sys5(SYS_SETSOCKOPT, xsk_rx.fd, SOL_XDP, XDP_TINUX_ATTACH_NATIVE, @intFromPtr(&enable), 4) == 0, 62, "XDP_TINUX_ATTACH_NATIVE");
    tx_descs[2] = .{ .addr = tx_data_off, .len = 40, .options = 0 };
    @atomicStore(u32, @as(*u32, @ptrFromInt(xsk_tx.tx_ring + xsk_tx.offs.tx.producer)), 3, .release);
    check(sys6(SYS_SENDTO, xsk_tx.fd, 0, 0, MSG_DONTWAIT, 0, 0) >= 0, 63, "xsk_tx native kick");
    const rx_prod2 = @atomicLoad(u32, @as(*const u32, @ptrFromInt(xsk_rx.rx_ring + xsk_rx.offs.rx.producer)), .acquire);
    check(rx_prod2 == 2, 64, "native fast-path rx_prod != 2");
    @atomicStore(u32, @as(*u32, @ptrFromInt(xsk_rx.rx_ring + xsk_rx.offs.rx.consumer)), 2, .release);

    _ = sys1(SYS_CLOSE, cfg_map_fd);
    _ = sys1(SYS_CLOSE, stats_map_fd);
    _ = sys1(SYS_CLOSE, xsk_map_fd);
    _ = sys1(SYS_CLOSE, prog_fd);
    _ = sys1(SYS_CLOSE, ctl_pkt);
    _ = sys2(SYS_MUNMAP, xsk_rx.umem, xsk_rx.umem_len);
    _ = sys2(SYS_MUNMAP, xsk_tx.umem, xsk_tx.umem_len);
    _ = sys1(SYS_CLOSE, xsk_rx.fd);
    _ = sys1(SYS_CLOSE, xsk_tx.fd);

    writeStdout("[OTGX_045] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
