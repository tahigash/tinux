// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Layer 2 RFC 2131 / RFC 2132 DHCPv4 wire codec and client state machine.

const std = @import("std");

pub const DHCP_CLIENT_PORT: u16 = 68;
pub const DHCP_SERVER_PORT: u16 = 67;
pub const DHCP_MAGIC_COOKIE: [4]u8 = .{ 99, 130, 83, 99 };
pub const DHCP_MIN_PACKET_LEN: usize = 300;

pub const BOOTREQUEST: u8 = 1;
pub const BOOTREPLY: u8 = 2;
pub const HTYPE_ETHERNET: u8 = 1;
pub const HLEN_ETHERNET: u8 = 6;
pub const FLAG_BROADCAST: u16 = 0x8000;

pub const DHCP_MSG_DISCOVER: u8 = 1;
pub const DHCP_MSG_OFFER: u8 = 2;
pub const DHCP_MSG_REQUEST: u8 = 3;
pub const DHCP_MSG_DECLINE: u8 = 4;
pub const DHCP_MSG_ACK: u8 = 5;
pub const DHCP_MSG_NAK: u8 = 6;
pub const DHCP_MSG_RELEASE: u8 = 7;

pub const OPT_PAD: u8 = 0;
pub const OPT_SUBNET_MASK: u8 = 1;
pub const OPT_ROUTER: u8 = 3;
pub const OPT_DNS_SERVER: u8 = 6;
pub const OPT_REQUESTED_IP: u8 = 50;
pub const OPT_LEASE_TIME: u8 = 51;
pub const OPT_MSG_TYPE: u8 = 53;
pub const OPT_SERVER_ID: u8 = 54;
pub const OPT_PARAM_REQ_LIST: u8 = 55;
pub const OPT_END: u8 = 255;

pub const DhcpHeader = extern struct {
    op: u8 align(1) = BOOTREQUEST,
    htype: u8 align(1) = HTYPE_ETHERNET,
    hlen: u8 align(1) = HLEN_ETHERNET,
    hops: u8 align(1) = 0,
    xid: u32 align(1) = 0, // Big Endian
    secs: u16 align(1) = 0, // Big Endian
    flags: u16 align(1) = 0, // Big Endian
    ciaddr: [4]u8 align(1) = .{ 0, 0, 0, 0 },
    yiaddr: [4]u8 align(1) = .{ 0, 0, 0, 0 },
    siaddr: [4]u8 align(1) = .{ 0, 0, 0, 0 },
    giaddr: [4]u8 align(1) = .{ 0, 0, 0, 0 },
    chaddr: [16]u8 align(1) = @splat(0),
    sname: [64]u8 align(1) = @splat(0),
    file: [128]u8 align(1) = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(DhcpHeader) == 236);
        std.debug.assert(@offsetOf(DhcpHeader, "xid") == 4);
        std.debug.assert(@offsetOf(DhcpHeader, "yiaddr") == 16);
        std.debug.assert(@offsetOf(DhcpHeader, "siaddr") == 20);
        std.debug.assert(@offsetOf(DhcpHeader, "chaddr") == 28);
    }
};

pub const DhcpState = enum {
    init,
    selecting,
    requesting,
    bound,
};

pub const DhcpLease = struct {
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    netmask: [4]u8 = .{ 255, 255, 255, 0 },
    gateway: [4]u8 = .{ 0, 0, 0, 0 },
    dns_server: [4]u8 = .{ 0, 0, 0, 0 },
    server_id: [4]u8 = .{ 0, 0, 0, 0 },
    lease_secs: u32 = 0,
};

pub const ParsedDhcpReply = struct {
    msg_type: u8,
    yiaddr: [4]u8,
    netmask: [4]u8,
    gateway: [4]u8,
    dns_server: [4]u8,
    server_id: [4]u8,
    lease_secs: u32,
};

pub fn parseReply(
    pkt: []const u8,
    expected_xid: u32,
    expected_mac: [6]u8,
    ip_src: [4]u8,
) ?ParsedDhcpReply {
    if (pkt.len < @sizeOf(DhcpHeader) + DHCP_MAGIC_COOKIE.len) return null;

    const hdr = @as(*align(1) const DhcpHeader, @ptrCast(&pkt[0])).*;
    if (hdr.op != BOOTREPLY or hdr.htype != HTYPE_ETHERNET or hdr.hlen != HLEN_ETHERNET) return null;
    if (std.mem.bigToNative(u32, hdr.xid) != expected_xid) return null;
    if (!std.mem.eql(u8, hdr.chaddr[0..6], &expected_mac)) return null;

    const cookie_off = @sizeOf(DhcpHeader);
    if (!std.mem.eql(u8, pkt[cookie_off .. cookie_off + 4], &DHCP_MAGIC_COOKIE)) return null;

    var res = ParsedDhcpReply{
        .msg_type = 0,
        .yiaddr = hdr.yiaddr,
        .netmask = .{ 255, 255, 255, 0 },
        .gateway = hdr.siaddr,
        .dns_server = hdr.siaddr,
        .server_id = hdr.siaddr,
        .lease_secs = 86400,
    };
    var saw_server_id = false;

    var i: usize = cookie_off + 4;
    while (i < pkt.len) {
        const code = pkt[i];
        if (code == OPT_PAD) {
            i += 1;
            continue;
        }
        if (code == OPT_END) break;
        if (i + 1 >= pkt.len) return null;
        const opt_len: usize = pkt[i + 1];
        i += 2;
        if (i + opt_len > pkt.len) return null;
        const opt_val = pkt[i .. i + opt_len];

        switch (code) {
            OPT_MSG_TYPE => {
                if (opt_len == 1) res.msg_type = opt_val[0];
            },
            OPT_SUBNET_MASK => {
                if (opt_len >= 4) res.netmask = opt_val[0..4].*;
            },
            OPT_ROUTER => {
                if (opt_len >= 4) res.gateway = opt_val[0..4].*;
            },
            OPT_DNS_SERVER => {
                if (opt_len >= 4) res.dns_server = opt_val[0..4].*;
            },
            OPT_LEASE_TIME => {
                if (opt_len >= 4) {
                    res.lease_secs = std.mem.readInt(u32, opt_val[0..4], .big);
                }
            },
            OPT_SERVER_ID => {
                if (opt_len >= 4) {
                    res.server_id = opt_val[0..4].*;
                    saw_server_id = true;
                }
            },
            else => {},
        }
        i += opt_len;
    }

    if (res.msg_type == 0) return null;
    if (!saw_server_id and std.mem.eql(u8, &res.server_id, &[_]u8{ 0, 0, 0, 0 })) {
        res.server_id = ip_src;
    }
    return res;
}

pub const DhcpClient = struct {
    state: DhcpState = .init,
    mac: [6]u8 = @splat(0),
    xid: u32 = 0,
    offered_ip: [4]u8 = .{ 0, 0, 0, 0 },
    offered_server_id: [4]u8 = .{ 0, 0, 0, 0 },
    lease: DhcpLease = .{},
    discovers_sent: u32 = 0,
    requests_sent: u32 = 0,
    offers_received: u32 = 0,
    acks_received: u32 = 0,

    pub fn init(mac: [6]u8, xid: u32) DhcpClient {
        return .{
            .state = .init,
            .mac = mac,
            .xid = xid,
        };
    }

    fn initBasePacket(self: *const DhcpClient, out: []u8) usize {
        const pkt_len = DHCP_MIN_PACKET_LEN;
        @memset(out[0..pkt_len], 0);
        const hdr = @as(*align(1) DhcpHeader, @ptrCast(&out[0]));
        hdr.* = .{
            .op = BOOTREQUEST,
            .htype = HTYPE_ETHERNET,
            .hlen = HLEN_ETHERNET,
            .hops = 0,
            .xid = std.mem.nativeToBig(u32, self.xid),
            .secs = 0,
            .flags = std.mem.nativeToBig(u16, FLAG_BROADCAST),
        };
        @memcpy(hdr.chaddr[0..6], &self.mac);
        const cookie_off = @sizeOf(DhcpHeader);
        @memcpy(out[cookie_off .. cookie_off + 4], &DHCP_MAGIC_COOKIE);
        return cookie_off + 4;
    }

    pub fn buildDiscover(self: *DhcpClient, out: []u8) ?usize {
        if (out.len < DHCP_MIN_PACKET_LEN) return null;
        var pos = self.initBasePacket(out);

        const opts = [_]u8{
            OPT_MSG_TYPE,       1, DHCP_MSG_DISCOVER,
            OPT_PARAM_REQ_LIST, 4, OPT_SUBNET_MASK, OPT_ROUTER, OPT_DNS_SERVER, OPT_LEASE_TIME,
            OPT_END,
        };
        if (pos + opts.len > out.len) return null;
        @memcpy(out[pos .. pos + opts.len], &opts);
        pos += opts.len;

        self.state = .selecting;
        self.discovers_sent += 1;
        return @max(pos, DHCP_MIN_PACKET_LEN);
    }

    pub fn buildRequest(self: *DhcpClient, out: []u8) ?usize {
        if (out.len < DHCP_MIN_PACKET_LEN) return null;
        if (std.mem.eql(u8, &self.offered_ip, &[_]u8{ 0, 0, 0, 0 })) return null;
        if (std.mem.eql(u8, &self.offered_server_id, &[_]u8{ 0, 0, 0, 0 })) return null;

        var pos = self.initBasePacket(out);
        const head_opts = [_]u8{ OPT_MSG_TYPE, 1, DHCP_MSG_REQUEST };
        @memcpy(out[pos .. pos + head_opts.len], &head_opts);
        pos += head_opts.len;

        out[pos] = OPT_REQUESTED_IP;
        out[pos + 1] = 4;
        @memcpy(out[pos + 2 .. pos + 6], &self.offered_ip);
        pos += 6;

        out[pos] = OPT_SERVER_ID;
        out[pos + 1] = 4;
        @memcpy(out[pos + 2 .. pos + 6], &self.offered_server_id);
        pos += 6;

        const tail_opts = [_]u8{
            OPT_PARAM_REQ_LIST, 4, OPT_SUBNET_MASK, OPT_ROUTER, OPT_DNS_SERVER, OPT_LEASE_TIME,
            OPT_END,
        };
        if (pos + tail_opts.len > out.len) return null;
        @memcpy(out[pos .. pos + tail_opts.len], &tail_opts);
        pos += tail_opts.len;

        self.state = .requesting;
        self.requests_sent += 1;
        return @max(pos, DHCP_MIN_PACKET_LEN);
    }

    pub fn handleReply(self: *DhcpClient, pkt: []const u8, ip_src: [4]u8) bool {
        const reply = parseReply(pkt, self.xid, self.mac, ip_src) orelse return false;

        switch (self.state) {
            .selecting => {
                if (reply.msg_type == DHCP_MSG_OFFER) {
                    if (std.mem.eql(u8, &reply.yiaddr, &[_]u8{ 0, 0, 0, 0 })) return false;
                    self.offered_ip = reply.yiaddr;
                    self.offered_server_id = reply.server_id;
                    self.lease = .{
                        .ip = reply.yiaddr,
                        .netmask = reply.netmask,
                        .gateway = reply.gateway,
                        .dns_server = reply.dns_server,
                        .server_id = reply.server_id,
                        .lease_secs = reply.lease_secs,
                    };
                    self.offers_received += 1;
                    self.state = .requesting;
                    return true;
                }
            },
            .requesting => {
                if (reply.msg_type == DHCP_MSG_ACK) {
                    if (std.mem.eql(u8, &reply.yiaddr, &[_]u8{ 0, 0, 0, 0 })) return false;
                    self.lease = .{
                        .ip = reply.yiaddr,
                        .netmask = reply.netmask,
                        .gateway = reply.gateway,
                        .dns_server = reply.dns_server,
                        .server_id = reply.server_id,
                        .lease_secs = reply.lease_secs,
                    };
                    self.acks_received += 1;
                    self.state = .bound;
                    return true;
                } else if (reply.msg_type == DHCP_MSG_NAK) {
                    self.state = .init;
                    return false;
                }
            },
            else => {},
        }
        return false;
    }

    pub fn stateName(self: *const DhcpClient) []const u8 {
        return switch (self.state) {
            .init => "INIT",
            .selecting => "SELECTING",
            .requesting => "REQUESTING",
            .bound => "BOUND",
        };
    }
};
