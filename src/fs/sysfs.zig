// Linux /sys pseudo-filesystem exposing kernel, CPU, network (dynamic NetDev), block, and device nodes.
const std = @import("std");
const vfs = @import("vfs.zig");
const task = @import("../proc/task.zig");
const hal = @import("../arch/hal.zig");
const virtio_blk = @import("../drivers/virtio_blk.zig");
const virtio_net = @import("../drivers/virtio_net.zig");
const netdev = @import("../net/netdev.zig");
const sec_ns = @import("../security/ns.zig");

var hostname_buf: [68]u8 = undefined;
var cpu_online_buf: [32]u8 = undefined;
var eth_mac_buf: [32]u8 = undefined;
var vda_size_buf: [32]u8 = undefined;

const NetSysfsBufs = struct {
    active_name: [netdev.MAX_IFNAME_LEN]u8 = @splat(0),
    active_name_len: usize = 0,
    ifindex: [16]u8 = undefined,
    operstate: [16]u8 = undefined,
    mtu: [16]u8 = undefined,
    address: [32]u8 = undefined,
    flags: [24]u8 = undefined,
    dev_type: [16]u8 = undefined,
    carrier: [8]u8 = undefined,
    speed: [24]u8 = undefined,
    duplex: [16]u8 = undefined,
    rx_packets: [32]u8 = undefined,
    tx_packets: [32]u8 = undefined,
    rx_bytes: [32]u8 = undefined,
    tx_bytes: [32]u8 = undefined,
    rx_errors: [32]u8 = undefined,
    rx_dropped: [32]u8 = undefined,
    rx_crc_errors: [32]u8 = undefined,
    rx_length_errors: [32]u8 = undefined,
    rx_frame_errors: [32]u8 = undefined,
    rx_over_errors: [32]u8 = undefined,
};

var net_sysfs_bufs: [netdev.MAX_NETDEVS]NetSysfsBufs = @splat(.{});

fn registerNetAttr(ifname: []const u8, attr: []const u8, content: []const u8) void {
    var path_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "sys/class/net/{s}/{s}", .{ ifname, attr }) catch return;
    _ = vfs.registerNode(path, vfs.S_IFREG | 0o444, content);
}

fn purgeStaleNetSysfs(ifname: []const u8) void {
    const attrs = [_][]const u8{
        "ifindex",
        "operstate",
        "mtu",
        "address",
        "flags",
        "type",
        "carrier",
        "speed",
        "duplex",
        "statistics/rx_packets",
        "statistics/tx_packets",
        "statistics/rx_bytes",
        "statistics/tx_bytes",
        "statistics/rx_errors",
        "statistics/rx_dropped",
        "statistics/rx_crc_errors",
        "statistics/rx_length_errors",
        "statistics/rx_frame_errors",
        "statistics/rx_over_errors",
        "statistics",
    };
    for (attrs) |attr| {
        var path_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "sys/class/net/{s}/{s}", .{ ifname, attr }) catch continue;
        if (vfs.lookupExact(path)) |idx| {
            vfs.clearNodeSlot(idx);
        }
    }
    var dir_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "sys/class/net/{s}", .{ifname}) catch return;
    if (vfs.lookupExact(dir_path)) |idx| {
        vfs.clearNodeSlot(idx);
    }
}

fn formatU64(buf: *[32]u8, val: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}\n", .{val}) catch "0\n";
}

fn refreshNetDevices() void {
    netdev.ensureInit();

    for (0..netdev.MAX_NETDEVS) |idx| {
        const bufs = &net_sysfs_bufs[idx];
        const dev_opt = netdev.getConst(idx);

        if (bufs.active_name_len > 0) {
            const prev_name = bufs.active_name[0..bufs.active_name_len];
            const changed = if (dev_opt) |d| !std.mem.eql(u8, prev_name, d.name()) else true;
            if (changed) {
                purgeStaleNetSysfs(prev_name);
                bufs.active_name_len = 0;
            }
        }

        const d = dev_opt orelse continue;
        const ifname = d.name();
        if (ifname.len == 0) continue;

        @memcpy(bufs.active_name[0..ifname.len], ifname);
        bufs.active_name_len = ifname.len;

        const ifindex_s = std.fmt.bufPrint(&bufs.ifindex, "{d}\n", .{d.ifindex}) catch "1\n";
        const oper_s = std.fmt.bufPrint(&bufs.operstate, "{s}\n", .{if (d.hasCarrier()) "up" else "down"}) catch "down\n";
        const mtu_s = std.fmt.bufPrint(&bufs.mtu, "{d}\n", .{d.mtu}) catch "1500\n";
        const m = d.mac;
        const mac_s = std.fmt.bufPrint(
            &bufs.address,
            "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n",
            .{ m[0], m[1], m[2], m[3], m[4], m[5] },
        ) catch "00:00:00:00:00:00\n";
        const flags_s = std.fmt.bufPrint(&bufs.flags, "0x{x}\n", .{d.flags}) catch "0x0\n";
        const type_s = std.fmt.bufPrint(&bufs.dev_type, "{d}\n", .{d.arp_type}) catch "1\n";
        const carrier_s = std.fmt.bufPrint(&bufs.carrier, "{d}\n", .{@intFromBool(d.hasCarrier())}) catch "0\n";
        const speed_s = std.fmt.bufPrint(&bufs.speed, "{d}\n", .{d.phy_cfg.speed_mbps}) catch "10000\n";
        const duplex_s = std.fmt.bufPrint(&bufs.duplex, "{s}\n", .{d.phy_cfg.duplex.name()}) catch "full\n";

        registerNetAttr(ifname, "ifindex", ifindex_s);
        registerNetAttr(ifname, "operstate", oper_s);
        registerNetAttr(ifname, "mtu", mtu_s);
        registerNetAttr(ifname, "address", mac_s);
        registerNetAttr(ifname, "flags", flags_s);
        registerNetAttr(ifname, "type", type_s);
        registerNetAttr(ifname, "carrier", carrier_s);
        registerNetAttr(ifname, "speed", speed_s);
        registerNetAttr(ifname, "duplex", duplex_s);

        registerNetAttr(ifname, "statistics/rx_packets", formatU64(&bufs.rx_packets, d.stats.rx_packets));
        registerNetAttr(ifname, "statistics/tx_packets", formatU64(&bufs.tx_packets, d.stats.tx_packets));
        registerNetAttr(ifname, "statistics/rx_bytes", formatU64(&bufs.rx_bytes, d.stats.rx_bytes));
        registerNetAttr(ifname, "statistics/tx_bytes", formatU64(&bufs.tx_bytes, d.stats.tx_bytes));
        registerNetAttr(ifname, "statistics/rx_errors", formatU64(&bufs.rx_errors, d.stats.rx_errors));
        registerNetAttr(ifname, "statistics/rx_dropped", formatU64(&bufs.rx_dropped, d.stats.rx_dropped));
        registerNetAttr(ifname, "statistics/rx_crc_errors", formatU64(&bufs.rx_crc_errors, d.stats.rx_crc_errors));
        registerNetAttr(ifname, "statistics/rx_length_errors", formatU64(&bufs.rx_length_errors, d.stats.rx_length_errors));
        registerNetAttr(ifname, "statistics/rx_frame_errors", formatU64(&bufs.rx_frame_errors, d.stats.rx_frame_errors));
        registerNetAttr(ifname, "statistics/rx_over_errors", formatU64(&bufs.rx_over_errors, d.stats.rx_over_errors));
    }

    // Preserve fallback eth0 node when booted without a VirtIO-Net PCI NIC (e.g., TASK-038).
    if (netdev.lookupByName("eth0") == null) {
        const m = virtio_net.mac_addr;
        const mac_slice = std.fmt.bufPrint(
            &eth_mac_buf,
            "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n",
            .{ m[0], m[1], m[2], m[3], m[4], m[5] },
        ) catch "52:54:00:12:34:56\n";
        _ = vfs.registerNode("sys/class/net/eth0/address", vfs.S_IFREG | 0o444, mac_slice);
        _ = vfs.registerNode("sys/class/net/eth0/operstate", vfs.S_IFREG | 0o444, "down\n");
        _ = vfs.registerNode("sys/class/net/eth0/mtu", vfs.S_IFREG | 0o444, "1500\n");
    }
}

pub fn initAndRegister() void {
    _ = vfs.registerNode("sys/kernel/ostype", vfs.S_IFREG | 0o444, "Linux\n");
    _ = vfs.registerNode("sys/kernel/osrelease", vfs.S_IFREG | 0o444, "6.6.0-tinux\n");
    _ = vfs.registerNode("sys/kernel/version", vfs.S_IFREG | 0o444, "#1 SMP PREEMPT Tinux 2026\n");

    _ = vfs.registerNode("sys/class/tty/ptmx/dev", vfs.S_IFREG | 0o444, "5:2\n");
    _ = vfs.registerNode("sys/class/misc/urandom/dev", vfs.S_IFREG | 0o444, "1:9\n");

    refreshDynamic();
}

pub fn refreshDynamic() void {
    const cur_opt = task.getTaskAt(task.currentTaskIndex());
    const uts_idx = if (cur_opt) |t| t.uts_ns_idx else sec_ns.ROOT_NS_IDX;
    var node_name: [65]u8 = @splat(0);
    var dom_name: [65]u8 = @splat(0);
    sec_ns.copyUtsNames(uts_idx, &node_name, &dom_name);
    const hname = std.mem.sliceTo(&node_name, 0);
    const hslice = std.fmt.bufPrint(&hostname_buf, "{s}\n", .{hname}) catch "tinux\n";
    _ = vfs.registerNode("sys/kernel/hostname", vfs.S_IFREG | 0o444, hslice);

    const cpus = @max(hal.smp.getOnlineCpuCount(), 1);
    const online_slice = if (cpus > 1)
        std.fmt.bufPrint(&cpu_online_buf, "0-{d}\n", .{cpus - 1}) catch "0\n"
    else
        std.fmt.bufPrint(&cpu_online_buf, "0\n", .{}) catch "0\n";
    _ = vfs.registerNode("sys/devices/system/cpu/online", vfs.S_IFREG | 0o444, online_slice);
    _ = vfs.registerNode("sys/devices/system/cpu/possible", vfs.S_IFREG | 0o444, online_slice);
    _ = vfs.registerNode("sys/devices/system/cpu/present", vfs.S_IFREG | 0o444, online_slice);

    for (0..cpus) |i| {
        var pbuf: [64]u8 = undefined;
        const ppath = std.fmt.bufPrint(&pbuf, "sys/devices/system/cpu/cpu{d}/online", .{i}) catch continue;
        _ = vfs.registerNode(ppath, vfs.S_IFREG | 0o444, "1\n");
    }

    refreshNetDevices();

    const sectors = virtio_blk.getCapacityBytes() / 512;
    const sec_slice = std.fmt.bufPrint(&vda_size_buf, "{d}\n", .{sectors}) catch "0\n";
    _ = vfs.registerNode("sys/class/block/vda/size", vfs.S_IFREG | 0o444, sec_slice);
}
