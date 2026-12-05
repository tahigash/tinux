const std = @import("std");

const AF_INET: u16 = 2;
const SOCK_DGRAM: usize = 2;
const IPPROTO_ICMP: usize = 1;
const IPPROTO_UDP: usize = 17;
const AT_FDCWD: isize = -100;

const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: [4]u8 = .{ 0, 0, 0, 0 },
    sin_zero: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrIn) == 16);
    }
};

const IcmpEchoPkt = extern struct {
    icmp_type: u8 = 8,
    code: u8 = 0,
    checksum: u16 align(1) = 0,
    id: u16 align(1) = 0x5231,
    sequence: u16 align(1) = 0,
    payload: [16]u8 = "TINUX_DHCP_PING!".*,
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call dhcpNetMain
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
    const msg = std.fmt.bufPrint(&buf, "[TINUX_DHCP_NET] FAIL code={d}\n", .{code}) catch "[TINUX_DHCP_NET] FAIL\n";
    writeStdout(msg);
    _ = syscall1(231, code);
    unreachable;
}

fn readProcFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = syscall4(257, @bitCast(AT_FDCWD), @intFromPtr(path), 0, 0);
    if (fd < 0) failExit(10);
    defer _ = syscall1(3, @intCast(fd));
    const n = syscall3(0, @intCast(fd), @intFromPtr(buf.ptr), buf.len);
    if (n <= 0) failExit(11);
    return buf[0..@intCast(n)];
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

fn containsStr(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

export fn dhcpNetMain() callconv(.c) noreturn {
    var vnet_buf: [1024]u8 = undefined;
    const vnet_before = readProcFile("/proc/virtio_net", &vnet_buf);
    writeStdout(vnet_before);

    if (!containsStr(vnet_before, "transport: virtio-1.0-modern")) failExit(20);
    if (!containsStr(vnet_before, "pci_device_id: 0x1041")) failExit(21);
    if (!containsStr(vnet_before, "irq_mode: msix-vec52")) failExit(22);
    if (!containsStr(vnet_before, "hdr_len: 12")) failExit(23);
    if (!containsStr(vnet_before, "pkt_pool_cap: 64")) failExit(24);
    if (!containsStr(vnet_before, "pkt_pool_drops: 0")) failExit(25);

    const irq_before = parseKeyValU64(vnet_before, "irq_count:") orelse failExit(26);
    if (irq_before == 0) failExit(27);

    var dhcp_buf: [512]u8 = undefined;
    const dhcp_txt = readProcFile("/proc/net/dhcp", &dhcp_buf);
    writeStdout(dhcp_txt);
    if (!containsStr(dhcp_txt, "state: BOUND")) failExit(30);
    if (!containsStr(dhcp_txt, "ip: 10.0.3.20")) failExit(31);
    if (!containsStr(dhcp_txt, "netmask: 255.255.255.0")) failExit(32);
    if (!containsStr(dhcp_txt, "gateway: 10.0.3.2")) failExit(33);
    if (!containsStr(dhcp_txt, "dns: 10.0.3.3")) failExit(34);
    const lease_secs = parseKeyValU64(dhcp_txt, "lease_secs:") orelse failExit(35);
    if (lease_secs == 0) failExit(36);

    var resolv_buf: [128]u8 = undefined;
    const resolv_txt = readProcFile("/etc/resolv.conf", &resolv_buf);
    writeStdout("[TINUX_DHCP_NET] /etc/resolv.conf: ");
    writeStdout(resolv_txt);
    if (!containsStr(resolv_txt, "nameserver 10.0.3.3")) failExit(37);

    var route_buf: [1024]u8 = undefined;
    const route_txt = readProcFile("/proc/net/route", &route_buf);
    writeStdout(route_txt);
    if (!containsStr(route_txt, "0003000A\t00000000\t0001")) failExit(38);
    if (!containsStr(route_txt, "00000000\t0203000A\t0003")) failExit(39);

    // 4x ICMP Echo requests to leased gateway 10.0.3.2
    const ping_fd = syscall3(41, AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
    if (ping_fd < 0) failExit(40);
    var gw_addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = 0,
        .sin_addr = .{ 10, 0, 3, 2 },
    };

    var seq: u16 = 1;
    while (seq <= 4) : (seq += 1) {
        var req = IcmpEchoPkt{
            .sequence = std.mem.nativeToBig(u16, seq),
        };
        const sent = syscall6(44, @intCast(ping_fd), @intFromPtr(&req), @sizeOf(IcmpEchoPkt), 0, @intFromPtr(&gw_addr), @sizeOf(SockAddrIn));
        if (sent != @sizeOf(IcmpEchoPkt)) failExit(41);

        var rep: IcmpEchoPkt = undefined;
        var src: SockAddrIn = undefined;
        var srclen: u32 = @sizeOf(SockAddrIn);
        const recvd = syscall6(45, @intCast(ping_fd), @intFromPtr(&rep), @sizeOf(IcmpEchoPkt), 0, @intFromPtr(&src), @intFromPtr(&srclen));
        if (recvd < 8) failExit(42);
        if (rep.icmp_type != 0 or rep.code != 0) failExit(43);
        if (rep.sequence != std.mem.nativeToBig(u16, seq)) failExit(44);
        if (src.sin_addr[0] != 10 or src.sin_addr[2] != 3 or src.sin_addr[3] != 2) failExit(45);
    }
    _ = syscall1(3, @intCast(ping_fd));
    writeStdout("[TINUX_DHCP_NET] 4x ICMP Echo to leased gateway 10.0.3.2 verified!\n");

    // DNS A-record query to leased DNS server 10.0.3.3:53
    const dns_fd = syscall3(41, AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (dns_fd < 0) failExit(50);
    var dns_srv = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, 53),
        .sin_addr = .{ 10, 0, 3, 3 },
    };
    if (syscall3(42, @intCast(dns_fd), @intFromPtr(&dns_srv), @sizeOf(SockAddrIn)) != 0) failExit(51);
    const dns_query = [29]u8{
        0x52, 0x31, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x07, 'e',  'x',  'a',  'm',  'p',  'l',  'e',  0x03, 'c',  'o',  'm',
        0x00, 0x00, 0x01, 0x00, 0x01,
    };
    if (syscall3(1, @intCast(dns_fd), @intFromPtr(&dns_query), dns_query.len) != dns_query.len) failExit(52);
    var dns_resp: [256]u8 = undefined;
    var dns_from: SockAddrIn = undefined;
    var dns_from_len: u32 = @sizeOf(SockAddrIn);
    const rlen = syscall6(45, @intCast(dns_fd), @intFromPtr(&dns_resp), dns_resp.len, 0, @intFromPtr(&dns_from), @intFromPtr(&dns_from_len));
    _ = syscall1(3, @intCast(dns_fd));
    if (rlen < 33) failExit(53);
    if (dns_resp[0] != 0x52 or dns_resp[1] != 0x31 or (dns_resp[2] & 0x80) == 0) failExit(54);
    const ancount = (@as(u16, dns_resp[6]) << 8) | dns_resp[7];
    if (ancount == 0) failExit(55);

    var vnet_after_buf: [1024]u8 = undefined;
    const vnet_after = readProcFile("/proc/virtio_net", &vnet_after_buf);
    const irq_after = parseKeyValU64(vnet_after, "irq_count:") orelse failExit(60);
    const rx_pkts = parseKeyValU64(vnet_after, "rx_packets:") orelse failExit(61);
    const tx_pkts = parseKeyValU64(vnet_after, "tx_packets:") orelse failExit(62);
    const drops = parseKeyValU64(vnet_after, "pkt_pool_drops:") orelse failExit(63);
    const in_use = parseKeyValU64(vnet_after, "pkt_pool_in_use:") orelse failExit(64);
    if (irq_after <= irq_before or rx_pkts == 0 or tx_pkts == 0 or drops != 0 or in_use > 32) failExit(65);

    writeStdout("[TINUX_DHCP_NET] Modern VirtIO-Net MSI-X Vector 52, Packet Pool, IPv4 Routing & DHCPv4 Lease verified!\n");
    _ = syscall1(231, 0);
    unreachable;
}
