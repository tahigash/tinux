// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Layer 2 IPv4 CIDR longest-prefix routing table & /proc/net/route formatter.

const std = @import("std");

pub const MAX_ROUTES: usize = 16;
pub const RTF_UP: u16 = 0x0001;
pub const RTF_GATEWAY: u16 = 0x0002;
pub const DEFAULT_MTU: u32 = 1500;

pub const RouteEntry = struct {
    valid: bool = false,
    network: [4]u8 = .{ 0, 0, 0, 0 },
    netmask: [4]u8 = .{ 0, 0, 0, 0 },
    gateway: [4]u8 = .{ 0, 0, 0, 0 },
    metric: u32 = 0,
    flags: u16 = 0,
    prefix_len: u8 = 0,
    mtu: u32 = DEFAULT_MTU,
};

pub const RouteLookup = struct {
    next_hop: [4]u8,
    direct: bool,
    prefix_len: u8,
    metric: u32,
};

pub fn netmaskToPrefixLen(mask: [4]u8) ?u8 {
    const val = std.mem.readInt(u32, &mask, .big);
    const inv = ~val;
    if ((inv & (inv +% 1)) != 0) return null;
    return @intCast(@clz(inv));
}

pub fn ipToLittleHex(ip: [4]u8) u32 {
    return std.mem.readInt(u32, &ip, .little);
}

pub const RouteTable = struct {
    entries: [MAX_ROUTES]RouteEntry = @splat(.{}),

    pub fn clear(self: *RouteTable) void {
        for (&self.entries) |*e| {
            e.* = .{};
        }
    }

    pub fn addRoute(
        self: *RouteTable,
        network: [4]u8,
        netmask: [4]u8,
        gateway: [4]u8,
        metric: u32,
    ) bool {
        const pfx = netmaskToPrefixLen(netmask) orelse return false;
        const masked_net = [4]u8{
            network[0] & netmask[0],
            network[1] & netmask[1],
            network[2] & netmask[2],
            network[3] & netmask[3],
        };
        const has_gw = !std.mem.eql(u8, &gateway, &[_]u8{ 0, 0, 0, 0 });
        const flags: u16 = RTF_UP | (if (has_gw) RTF_GATEWAY else 0);

        for (&self.entries) |*e| {
            if (e.valid and std.mem.eql(u8, &e.network, &masked_net) and std.mem.eql(u8, &e.netmask, &netmask)) {
                e.gateway = gateway;
                e.metric = metric;
                e.flags = flags;
                e.prefix_len = pfx;
                e.mtu = DEFAULT_MTU;
                return true;
            }
        }

        for (&self.entries) |*e| {
            if (!e.valid) {
                e.* = .{
                    .valid = true,
                    .network = masked_net,
                    .netmask = netmask,
                    .gateway = gateway,
                    .metric = metric,
                    .flags = flags,
                    .prefix_len = pfx,
                    .mtu = DEFAULT_MTU,
                };
                return true;
            }
        }
        return false;
    }

    pub fn delRoute(self: *RouteTable, network: [4]u8, netmask: [4]u8) bool {
        const masked_net = [4]u8{
            network[0] & netmask[0],
            network[1] & netmask[1],
            network[2] & netmask[2],
            network[3] & netmask[3],
        };
        for (&self.entries) |*e| {
            if (e.valid and std.mem.eql(u8, &e.network, &masked_net) and std.mem.eql(u8, &e.netmask, &netmask)) {
                e.* = .{};
                return true;
            }
        }
        return false;
    }

    pub fn lookup(self: *const RouteTable, dst_ip: [4]u8) ?RouteLookup {
        var best: ?*const RouteEntry = null;
        for (&self.entries) |*e| {
            if (!e.valid) continue;
            if ((dst_ip[0] & e.netmask[0]) != e.network[0]) continue;
            if ((dst_ip[1] & e.netmask[1]) != e.network[1]) continue;
            if ((dst_ip[2] & e.netmask[2]) != e.network[2]) continue;
            if ((dst_ip[3] & e.netmask[3]) != e.network[3]) continue;

            if (best) |b| {
                if (e.prefix_len > b.prefix_len or (e.prefix_len == b.prefix_len and e.metric < b.metric)) {
                    best = e;
                }
            } else {
                best = e;
            }
        }

        const winner = best orelse return null;
        const is_direct = (winner.flags & RTF_GATEWAY) == 0;
        return .{
            .next_hop = if (is_direct) dst_ip else winner.gateway,
            .direct = is_direct,
            .prefix_len = winner.prefix_len,
            .metric = winner.metric,
        };
    }

    pub fn formatProcRoute(self: *const RouteTable, out: []u8) []const u8 {
        const hdr = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n";
        if (out.len < hdr.len) return out[0..0];
        @memcpy(out[0..hdr.len], hdr);
        var pos: usize = hdr.len;

        for (&self.entries) |*e| {
            if (!e.valid) continue;
            var row_buf: [160]u8 = undefined;
            const row = std.fmt.bufPrint(
                &row_buf,
                "eth0\t{X:0>8}\t{X:0>8}\t{X:0>4}\t0\t0\t{d}\t{X:0>8}\t{d}\t0\t0\n",
                .{
                    ipToLittleHex(e.network),
                    ipToLittleHex(e.gateway),
                    e.flags,
                    e.metric,
                    ipToLittleHex(e.netmask),
                    e.mtu,
                },
            ) catch continue;
            if (pos + row.len <= out.len) {
                @memcpy(out[pos .. pos + row.len], row);
                pos += row.len;
            }
        }
        return out[0..pos];
    }
};
