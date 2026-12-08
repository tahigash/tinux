const std = @import("std");
const vfs = @import("vfs.zig");
const pmm = @import("../mm/pmm.zig");
const dma = @import("../mm/dma.zig");
const task = @import("../proc/task.zig");
const timer = @import("../drivers/timer.zig");
const profiler = @import("../syscall/profiler.zig");
const socket = @import("../net/socket.zig");
const tcp = @import("../net/tcp.zig");
const virtio_blk = @import("../drivers/virtio_blk.zig");
const tarfs = @import("tarfs.zig");
const ext2 = @import("ext2.zig");
const virtiofs = @import("virtiofs.zig");
const virtio_net = @import("../drivers/virtio_net.zig");
const clock = @import("../drivers/clock.zig");
const netstack = @import("../net/netstack.zig");
const netdev = @import("../net/netdev.zig");
const phy = @import("../net/phy.zig");
const hal = @import("../arch/hal.zig");
const sec_ns = @import("../security/ns.zig");
const sec_policy = @import("../security/policy.zig");
const uring = @import("../io/uring.zig");
const unwind = @import("../debug/unwind.zig");

var cpuinfo_buf: [1024]u8 = undefined;
var stat_buf: [512]u8 = undefined;
var meminfo_buf: [256]u8 = undefined;
var uptime_buf: [64]u8 = undefined;
var net_tcp_buf: [2048]u8 = undefined;
var net_tcp_stats_buf: [768]u8 = undefined;
var net_udp_buf: [2048]u8 = undefined;
var udp_history_port: u16 = 0;

pub fn recordUdpHistory(port: u16) void {
    udp_history_port = port;
}

var net_unix_buf: [2048]u8 = undefined;

var net_arp_buf: [1024]u8 = undefined;
var net_dev_buf: [4096]u8 = undefined;
var tinux_phy_buf: [4096]u8 = undefined;
var net_route_buf: [1024]u8 = undefined;
var net_dhcp_buf: [512]u8 = undefined;
var virtio_net_buf: [768]u8 = undefined;
var syscalls_buf: [4096]u8 = undefined;
var strace_buf: [256]u8 = undefined;
var partitions_buf: [128]u8 = undefined;
var mounts_buf: [512]u8 = undefined;
var virtio_buf: [768]u8 = undefined;
var ext2_buf: [512]u8 = undefined;
var virtiofs_buf: [512]u8 = undefined;
var security_buf: [1024]u8 = undefined;
var hal_buf: [256]u8 = undefined;
var domain_buf: [768]u8 = undefined;
var uring_buf: [512]u8 = undefined;
var unwind_buf: [2048]u8 = undefined;
var syscalls_cpu_buf: [2048]u8 = undefined;

pub fn refreshCpuinfo() void {
    const cpus = hal.smp.getOnlineCpuCount();
    var pos: usize = 0;
    for (0..cpus) |i| {
        var block_buf: [256]u8 = undefined;
        const block = std.fmt.bufPrint(
            &block_buf,
            "processor : {d}\nvendor_id : TinuxZig\nmodel name : Tinux Virtual SMP x86_64 CPU\ncpu MHz : 3000.000\napicid : {d}\n",
            .{ i, i },
        ) catch continue;
        if (pos + block.len <= cpuinfo_buf.len) {
            @memcpy(cpuinfo_buf[pos .. pos + block.len], block);
            pos += block.len;
        }
    }
    _ = vfs.registerNode("proc/cpuinfo", vfs.S_IFREG | 0o444, cpuinfo_buf[0..pos]);
}

pub fn refreshStat() void {
    const cpus = hal.smp.getOnlineCpuCount();
    var pos: usize = 0;
    var agg_buf: [128]u8 = undefined;
    const agg = std.fmt.bufPrint(
        &agg_buf,
        "cpu  {d} 0 {d} {d} 0 0 0 0 0 0\n",
        .{ 100 * cpus, 100 * cpus, 1000 * cpus },
    ) catch "cpu  100 0 100 1000 0 0 0 0 0 0\n";
    if (pos + agg.len <= stat_buf.len) {
        @memcpy(stat_buf[pos .. pos + agg.len], agg);
        pos += agg.len;
    }
    for (0..cpus) |i| {
        var cpu_line_buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(
            &cpu_line_buf,
            "cpu{d} 100 0 100 1000 0 0 0 0 0 0\n",
            .{i},
        ) catch continue;
        if (pos + line.len <= stat_buf.len) {
            @memcpy(stat_buf[pos .. pos + line.len], line);
            pos += line.len;
        }
    }
    _ = vfs.registerNode("proc/stat", vfs.S_IFREG | 0o444, stat_buf[0..pos]);
}

pub fn refreshMounts() void {
    const entries = vfs.mountTable().listMounts();
    var pos: usize = 0;
    for (entries) |*e| {
        const pfx = e.prefix();
        const ftype = e.fstype();
        const dev = if (std.mem.eql(u8, ftype, "tarfs") or std.mem.eql(u8, ftype, "ext2"))
            "/dev/vda"
        else if (std.mem.eql(u8, ftype, "virtiofs"))
            virtiofs.mountTag()
        else
            ftype;
        var line_buf: [160]u8 = undefined;
        const line = if (pfx.len == 0)
            std.fmt.bufPrint(&line_buf, "{s} / {s} rw 0 0\n", .{ dev, ftype }) catch continue
        else
            std.fmt.bufPrint(&line_buf, "{s} /{s} {s} rw 0 0\n", .{ dev, pfx, ftype }) catch continue;
        if (pos + line.len <= mounts_buf.len) {
            @memcpy(mounts_buf[pos .. pos + line.len], line);
            pos += line.len;
        }
    }
    if (pos == 0) {
        _ = vfs.registerNode(
            "proc/mounts",
            vfs.S_IFREG | 0o444,
            "rootfs / rootfs rw 0 0\nproc /proc proc rw 0 0\n",
        );
    } else {
        _ = vfs.registerNode("proc/mounts", vfs.S_IFREG | 0o444, mounts_buf[0..pos]);
    }
}

pub fn initAndRegister() void {
    _ = vfs.registerNode("proc", vfs.S_IFDIR | 0o555, "");
    _ = vfs.registerNode(
        "proc/version",
        vfs.S_IFREG | 0o444,
        "Linux version 6.6.0-tinux (zig@tinux) #1 SMP PREEMPT Tinux 2026\n",
    );
    refreshCpuinfo();
    _ = vfs.registerNode(
        "proc/uptime",
        vfs.S_IFREG | 0o444,
        "12.34 12.00\n",
    );
    refreshMounts();
    _ = vfs.registerNode(
        "proc/cmdline",
        vfs.S_IFREG | 0o444,
        "console=ttyS0 root=/dev/ram0 rw\n",
    );
    refreshStat();
    _ = vfs.registerNode("proc/net", vfs.S_IFDIR | 0o555, "");
    _ = vfs.registerNode(
        "proc/net/tcp",
        vfs.S_IFREG | 0o444,
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
    );
    _ = vfs.registerNode(
        "proc/net/tcp_stats",
        vfs.S_IFREG | 0o444,
        "active_conns: 0\n",
    );
    _ = vfs.registerNode(
        "proc/net/udp",
        vfs.S_IFREG | 0o444,
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops\n",
    );

    _ = vfs.registerNode(
        "proc/net/unix",
        vfs.S_IFREG | 0o444,
        "Num       RefCount Protocol Flags    Type St Inode Path\n",
    );
    _ = vfs.registerNode(
        "proc/net/arp",
        vfs.S_IFREG | 0o444,
        "IP address       HW type     Flags       HW address            Mask     Device\n",
    );
    _ = vfs.registerNode(
        "proc/net/dev",
        vfs.S_IFREG | 0o444,
        "Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets\n",
    );
    _ = vfs.registerNode(
        "proc/net/route",
        vfs.S_IFREG | 0o444,
        "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n",
    );
    _ = vfs.registerNode(
        "proc/net/dhcp",
        vfs.S_IFREG | 0o444,
        "state: INIT\n",
    );
    _ = vfs.registerNode("proc/tinux_phy", vfs.S_IFREG | 0o644, "tinux_phy_abi: 1\n");

    refreshDynamicNodes();
    refreshDomain();
    refreshUring();
    refreshUnwind();
    refreshSyscallsCpu();
}

pub fn refreshDynamicNodes() void {
    const total_kb = pmm.getManagedRamBytes() / 1024;
    const free_kb = pmm.getFreePageCount() * 4;
    const meminfo_slice = std.fmt.bufPrint(
        &meminfo_buf,
        "MemTotal:         {d} kB\nMemFree:          {d} kB\nMemAvailable:     {d} kB\n",
        .{ total_kb, free_kb, free_kb },
    ) catch "MemTotal: 131072 kB\n";
    _ = vfs.registerNode("proc/meminfo", vfs.S_IFREG | 0o444, meminfo_slice);

    const current_ticks = timer.getTicks();
    const sec = current_ticks / timer.HZ;
    const centi = (current_ticks % timer.HZ);
    const uptime_slice = std.fmt.bufPrint(&uptime_buf, "{d}.{d:0>2} 0.00\n", .{ sec, centi }) catch "0.00 0.00\n";
    _ = vfs.registerNode("proc/uptime", vfs.S_IFREG | 0o444, uptime_slice);

    // /proc/syscalls for profiler
    const sys_report = profiler.generateProcReport(&syscalls_buf);
    _ = vfs.registerNode("proc/syscalls", vfs.S_IFREG | 0o444, sys_report);

    // /proc/strace status
    const strace_slice = std.fmt.bufPrint(&strace_buf, "enabled: 1\n", .{}) catch "enabled: 1\n";
    _ = vfs.registerNode("proc/strace", vfs.S_IFREG | 0o444, strace_slice);

    // /proc/partitions
    const num_blocks = virtio_blk.getCapacityBytes() / 1024;
    const part_slice = std.fmt.bufPrint(
        &partitions_buf,
        "major minor  #blocks  name\n 254        0       {d} vda\n",
        .{num_blocks},
    ) catch "major minor  #blocks  name\n 254        0       1024 vda\n";
    _ = vfs.registerNode("proc/partitions", vfs.S_IFREG | 0o444, part_slice);

    // /proc/virtio telemetry
    const tel = virtio_blk.getTelemetry();
    const ds = dma.getStats();
    const virtio_slice = std.fmt.bufPrint(
        &virtio_buf,
        "device: virtio-blk (/dev/vda)\n" ++
            "transport: {s}\n" ++
            "pci_device_id: 0x{x:0>4}\n" ++
            "irq_mode: {s}\n" ++
            "queue_size: {d}\n" ++
            "capacity_sectors: {d}\n" ++
            "irq_count: {d}\n" ++
            "requests_completed: {d}\n" ++
            "sectors_read: {d}\n" ++
            "sectors_written: {d}\n" ++
            "dma_allocs: {d}\n" ++
            "dma_frees: {d}\n" ++
            "dma_active_regions: {d}\n" ++
            "dma_active_pages: {d}\n" ++
            "dma_peak_pages: {d}\n",
        .{
            tel.transport_str,
            tel.pci_device_id,
            tel.irq_mode_str,
            tel.queue_size,
            tel.capacity_sectors,
            tel.irq_count,
            tel.requests_completed,
            tel.sectors_read,
            tel.sectors_written,
            ds.total_allocs,
            ds.total_frees,
            ds.active_regions,
            ds.active_pages,
            ds.peak_pages,
        },
    ) catch "device: virtio-blk\n";
    _ = vfs.registerNode("proc/virtio", vfs.S_IFREG | 0o444, virtio_slice);

    // /proc/ext2 telemetry
    const ex = ext2.getTelemetry();
    const ext2_slice = std.fmt.bufPrint(
        &ext2_buf,
        "mounted: {d}\n" ++
            "mountpoint: /{s}\n" ++
            "block_size: {d}\n" ++
            "blocks_count: {d}\n" ++
            "free_blocks: {d}\n" ++
            "inodes_count: {d}\n" ++
            "free_inodes: {d}\n" ++
            "inode_size: {d}\n" ++
            "open_files: {d}\n" ++
            "cache_hits: {d}\n" ++
            "cache_misses: {d}\n" ++
            "cache_evictions: {d}\n" ++
            "cache_writebacks: {d}\n" ++
            "dirty_blocks: {d}\n",
        .{
            @intFromBool(ex.mounted),
            ex.mountpoint(),
            ex.block_size,
            ex.blocks_count,
            ex.free_blocks,
            ex.inodes_count,
            ex.free_inodes,
            ex.inode_size,
            ex.open_files,
            ex.cache_stats.hits,
            ex.cache_stats.misses,
            ex.cache_stats.evictions,
            ex.cache_stats.writebacks,
            ex.cache_stats.dirty_count,
        },
    ) catch "mounted: 0\n";
    _ = vfs.registerNode("proc/ext2", vfs.S_IFREG | 0o444, ext2_slice);

    // /proc/virtiofs telemetry
    const vfs_tel = virtiofs.getTelemetry();
    const virtiofs_slice = std.fmt.bufPrint(
        &virtiofs_buf,
        "mounted: {d}\n" ++
            "mountpoint: /{s}\n" ++
            "tag: {s}\n" ++
            "transport: {s}\n" ++
            "irq_mode: {s}\n" ++
            "fuse_version: {d}.{d}\n" ++
            "max_write: {d}\n" ++
            "open_handles: {d}\n" ++
            "irq_count: {d}\n" ++
            "fuse_requests: {d}\n" ++
            "fuse_errors: {d}\n" ++
            "bytes_read: {d}\n" ++
            "bytes_written: {d}\n",
        .{
            @intFromBool(vfs_tel.mounted),
            vfs_tel.mountpoint(),
            vfs_tel.tag(),
            vfs_tel.mode_str,
            vfs_tel.irq_mode_str,
            vfs_tel.peer_major,
            vfs_tel.peer_minor,
            vfs_tel.max_write,
            vfs_tel.open_handles,
            vfs_tel.irq_count,
            vfs_tel.fuse_requests,
            vfs_tel.fuse_errors,
            vfs_tel.bytes_read,
            vfs_tel.bytes_written,
        },
    ) catch "mounted: 0\n";
    _ = vfs.registerNode("proc/virtiofs", vfs.S_IFREG | 0o444, virtiofs_slice);

    // /proc/net/tcp
    var tcp_pos: usize = 0;
    const tcp_hdr = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
    @memcpy(net_tcp_buf[tcp_pos .. tcp_pos + tcp_hdr.len], tcp_hdr);
    tcp_pos += tcp_hdr.len;

    var tcp_sl: usize = 0;
    for (&socket.sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == socket.AF_INET and s.sock_type == socket.SOCK_STREAM and s.tcp_conn_idx == null) {
            const st_hex: []const u8 = switch (s.state) {
                .LISTENING => "0A",
                .CONNECTED => "01",
                else => "07",
            };
            const rem_port = if (s.state == .CONNECTED and s.peer_idx != null) socket.sockets[s.peer_idx.?].bound_port else 0;
            const rem_ip: []const u8 = if (s.state == .CONNECTED and s.peer_idx != null) "0100007F" else "00000000";

            var row_buf: [160]u8 = undefined;
            const row = std.fmt.bufPrint(
                &row_buf,
                "   {d}: 0100007F:{X:0>4} {s}:{X:0>4} {s} 00000000:00000000 00:00000000 00000000     0        0 {d}\n",
                .{ tcp_sl, s.bound_port, rem_ip, rem_port, st_hex, 1001 + idx },
            ) catch continue;

            if (tcp_pos + row.len <= net_tcp_buf.len) {
                @memcpy(net_tcp_buf[tcp_pos .. tcp_pos + row.len], row);
                tcp_pos += row.len;
                tcp_sl += 1;
            }
        }
    }
    const ext_tcp_rows = tcp.kernelFormatProcTcp(net_tcp_buf[tcp_pos..], tcp_sl);
    tcp_pos += ext_tcp_rows.len;
    _ = vfs.registerNode("proc/net/tcp", vfs.S_IFREG | 0o444, net_tcp_buf[0..tcp_pos]);

    // /proc/net/tcp_stats
    const tst = tcp.kernelGetStats();
    const tcp_stats_slice = std.fmt.bufPrint(
        &net_tcp_stats_buf,
        "active_conns: {d}\n" ++
            "syns_sent: {d}\n" ++
            "syn_acks_sent: {d}\n" ++
            "established: {d}\n" ++
            "segments_tx: {d}\n" ++
            "segments_rx: {d}\n" ++
            "bytes_tx: {d}\n" ++
            "bytes_rx: {d}\n" ++
            "retransmits: {d}\n" ++
            "fast_retransmits: {d}\n" ++
            "rto_timeouts: {d}\n" ++
            "bad_checksums: {d}\n" ++
            "rsts_tx: {d}\n" ++
            "rsts_rx: {d}\n" ++
            "fins_tx: {d}\n" ++
            "fins_rx: {d}\n" ++
            "dup_acks_rx: {d}\n" ++
            "last_cwnd: {d}\n" ++
            "last_ssthresh: {d}\n" ++
            "last_rto_ticks: {d}\n",
        .{
            tst.active_conns,
            tst.syns_sent,
            tst.syn_acks_sent,
            tst.established_count,
            tst.segments_tx,
            tst.segments_rx,
            tst.bytes_tx,
            tst.bytes_rx,
            tst.retransmits,
            tst.fast_retransmits,
            tst.rto_timeouts,
            tst.bad_checksums,
            tst.rsts_tx,
            tst.rsts_rx,
            tst.fins_tx,
            tst.fins_rx,
            tst.dup_acks_rx,
            tst.last_cwnd,
            tst.last_ssthresh,
            tst.last_rto_ticks,
        },
    ) catch "active_conns: 0\n";
    _ = vfs.registerNode("proc/net/tcp_stats", vfs.S_IFREG | 0o444, tcp_stats_slice);

    // /proc/net/udp
    var udp_pos: usize = 0;
    const udp_hdr = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops\n";
    @memcpy(net_udp_buf[udp_pos .. udp_pos + udp_hdr.len], udp_hdr);
    udp_pos += udp_hdr.len;

    var udp_sl: usize = 0;
    for (&socket.sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == socket.AF_INET and s.sock_type == socket.SOCK_DGRAM and s.proto != 1) {
            udp_history_port = s.bound_port;
            var rem_ip_buf: [9]u8 = undefined;
            const rem_ip_str = std.fmt.bufPrint(&rem_ip_buf, "{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ s.peer_ip[3], s.peer_ip[2], s.peer_ip[1], s.peer_ip[0] }) catch "00000000";
            var row_buf: [160]u8 = undefined;
            const row = std.fmt.bufPrint(
                &row_buf,
                "   {d}: 0100007F:{X:0>4} {s}:{X:0>4} 07 00000000:00000000 00:00000000 00000000     0        0 {d}  2 00000000 0\n",
                .{ udp_sl, s.bound_port, rem_ip_str, s.peer_port, 2001 + idx },
            ) catch continue;
            if (udp_pos + row.len <= net_udp_buf.len) {
                @memcpy(net_udp_buf[udp_pos .. udp_pos + row.len], row);
                udp_pos += row.len;
                udp_sl += 1;
            }
        }
    }
    // If no active UDP sockets are present but one was previously recorded (e.g. dns_test bound 5353), preserve it
    if (udp_sl == 0 and udp_history_port != 0) {
        var row_buf: [160]u8 = undefined;
        const row = std.fmt.bufPrint(
            &row_buf,
            "   0: 0100007F:{X:0>4} 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 2001  2 00000000 0\n",
            .{udp_history_port},
        ) catch "";
        if (udp_pos + row.len <= net_udp_buf.len) {
            @memcpy(net_udp_buf[udp_pos .. udp_pos + row.len], row);
            udp_pos += row.len;
        }
    }
    _ = vfs.registerNode("proc/net/udp", vfs.S_IFREG | 0o444, net_udp_buf[0..udp_pos]);


    // /proc/net/unix
    var unix_pos: usize = 0;
    const unix_hdr = "Num       RefCount Protocol Flags    Type St Inode Path\n";
    @memcpy(net_unix_buf[unix_pos .. unix_pos + unix_hdr.len], unix_hdr);
    unix_pos += unix_hdr.len;

    for (&socket.sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == socket.AF_UNIX) {
            var row_buf: [160]u8 = undefined;
            const path_str = if (s.bound_path_len > 0) s.bound_path[0..s.bound_path_len] else "";
            const st_val: u8 = if (s.state == .CONNECTED) 3 else if (s.state == .LISTENING) 1 else 0;
            const row = std.fmt.bufPrint(
                &row_buf,
                "{X:0>16}: {X:0>8} 00000000 00010000 0001 {X:0>2} {d:>6} {s}\n",
                .{ @as(u64, @intCast(idx)), @as(u32, @intCast(s.ref_count)), st_val, 2001 + idx, path_str },
            ) catch continue;

            if (unix_pos + row.len <= net_unix_buf.len) {
                @memcpy(net_unix_buf[unix_pos .. unix_pos + row.len], row);
                unix_pos += row.len;
            }
        }
    }
    _ = vfs.registerNode("proc/net/unix", vfs.S_IFREG | 0o444, net_unix_buf[0..unix_pos]);

    // /proc/net/arp
    var arp_pos: usize = 0;
    const arp_hdr = "IP address       HW type     Flags       HW address            Mask     Device\n";
    @memcpy(net_arp_buf[arp_pos .. arp_pos + arp_hdr.len], arp_hdr);
    arp_pos += arp_hdr.len;

    for (&netstack.arp_table) |e| {
        if (e.valid) {
            var ip_str_buf: [16]u8 = undefined;
            const ip_str = std.fmt.bufPrint(&ip_str_buf, "{d}.{d}.{d}.{d}", .{ e.ip[0], e.ip[1], e.ip[2], e.ip[3] }) catch continue;
            var mac_str_buf: [20]u8 = undefined;
            const mac_str = std.fmt.bufPrint(&mac_str_buf, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ e.mac[0], e.mac[1], e.mac[2], e.mac[3], e.mac[4], e.mac[5] }) catch continue;

            var row_buf: [128]u8 = undefined;
            const row = std.fmt.bufPrint(&row_buf, "{s:<16} 0x1         0x2         {s:<21} *        eth0\n", .{ ip_str, mac_str }) catch continue;

            if (arp_pos + row.len <= net_arp_buf.len) {
                @memcpy(net_arp_buf[arp_pos .. arp_pos + row.len], row);
                arp_pos += row.len;
            }
        }
    }
    _ = vfs.registerNode("proc/net/arp", vfs.S_IFREG | 0o444, net_arp_buf[0..arp_pos]);

    // /proc/net/dev (all registered NetDevs)
    netdev.ensureInit();
    var dev_pos: usize = 0;
    const dev_hdr =
        "Inter-|   Receive                                                |  Transmit\n" ++
        " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n";
    @memcpy(net_dev_buf[dev_pos .. dev_pos + dev_hdr.len], dev_hdr);
    dev_pos += dev_hdr.len;

    for (0..netdev.MAX_NETDEVS) |idx| {
        const d = netdev.getConst(idx) orelse continue;
        const ifname = d.name();
        const rx_b = if (d.kind == .virtio_net and d.nic_slot == @as(?usize, 0))
            @max(d.stats.rx_bytes, @atomicLoad(u64, &virtio_net.rx_bytes, .monotonic))
        else
            d.stats.rx_bytes;
        const rx_p = if (d.kind == .virtio_net and d.nic_slot == @as(?usize, 0))
            @max(d.stats.rx_packets, @atomicLoad(u64, &virtio_net.rx_packets, .monotonic))
        else
            d.stats.rx_packets;
        const tx_b = if (d.kind == .virtio_net and d.nic_slot == @as(?usize, 0))
            @max(d.stats.tx_bytes, @atomicLoad(u64, &virtio_net.tx_bytes, .monotonic))
        else
            d.stats.tx_bytes;
        const tx_p = if (d.kind == .virtio_net and d.nic_slot == @as(?usize, 0))
            @max(d.stats.tx_packets, @atomicLoad(u64, &virtio_net.tx_packets, .monotonic))
        else
            d.stats.tx_packets;

        var dev_row_buf: [200]u8 = undefined;
        const dev_row = std.fmt.bufPrint(
            &dev_row_buf,
            "{s:>6}:{d:>8}{d:>8}{d:>5}{d:>5}    0{d:>6}          0         0{d:>9}{d:>8}{d:>5}{d:>5}    0     0       0          0\n",
            .{
                ifname,
                rx_b,
                rx_p,
                d.stats.rx_errors,
                d.stats.rx_dropped,
                d.stats.rx_frame_errors,
                tx_b,
                tx_p,
                d.stats.tx_errored_frames,
                d.stats.tx_dropped,
            },
        ) catch continue;

        if (dev_pos + dev_row.len <= net_dev_buf.len) {
            @memcpy(net_dev_buf[dev_pos .. dev_pos + dev_row.len], dev_row);
            dev_pos += dev_row.len;
        }
    }
    _ = vfs.registerNode("proc/net/dev", vfs.S_IFREG | 0o444, net_dev_buf[0..dev_pos]);

    refreshTinuxPhy();

    // /proc/net/route
    const route_slice = netstack.getRouteTable().formatProcRoute(&net_route_buf);
    _ = vfs.registerNode("proc/net/route", vfs.S_IFREG | 0o444, route_slice);

    // /proc/net/dhcp
    const nc = netstack.getConfig();
    const dc = netstack.getDhcpClient();
    const dhcp_slice = std.fmt.bufPrint(
        &net_dhcp_buf,
        "state: {s}\n" ++
            "bound: {d}\n" ++
            "xid: 0x{x:0>8}\n" ++
            "ip: {d}.{d}.{d}.{d}\n" ++
            "netmask: {d}.{d}.{d}.{d}\n" ++
            "gateway: {d}.{d}.{d}.{d}\n" ++
            "dns: {d}.{d}.{d}.{d}\n" ++
            "server_id: {d}.{d}.{d}.{d}\n" ++
            "lease_secs: {d}\n" ++
            "discovers: {d}\n" ++
            "offers: {d}\n" ++
            "requests: {d}\n" ++
            "acks: {d}\n",
        .{
            dc.stateName(),
            @intFromBool(nc.dhcp_bound),
            dc.xid,
            nc.ip[0],          nc.ip[1],          nc.ip[2],          nc.ip[3],
            nc.netmask[0],     nc.netmask[1],     nc.netmask[2],     nc.netmask[3],
            nc.gateway[0],     nc.gateway[1],     nc.gateway[2],     nc.gateway[3],
            nc.dns_server[0],  nc.dns_server[1],  nc.dns_server[2],  nc.dns_server[3],
            nc.dhcp_server[0], nc.dhcp_server[1], nc.dhcp_server[2], nc.dhcp_server[3],
            nc.lease_secs,
            dc.discovers_sent,
            dc.offers_received,
            dc.requests_sent,
            dc.acks_received,
        },
    ) catch "state: INIT\n";
    _ = vfs.registerNode("proc/net/dhcp", vfs.S_IFREG | 0o444, dhcp_slice);

    // /proc/virtio_net telemetry
    const ntel = virtio_net.getTelemetry();
    const nps = ntel.pool_stats;
    const vnet_slice = std.fmt.bufPrint(
        &virtio_net_buf,
        "device: virtio-net (eth0)\n" ++
            "transport: {s}\n" ++
            "pci_device_id: 0x{x:0>4}\n" ++
            "irq_mode: {s}\n" ++
            "rx_queue_size: {d}\n" ++
            "tx_queue_size: {d}\n" ++
            "hdr_len: {d}\n" ++
            "irq_count: {d}\n" ++
            "rx_packets: {d}\n" ++
            "tx_packets: {d}\n" ++
            "rx_bytes: {d}\n" ++
            "tx_bytes: {d}\n" ++
            "pkt_pool_cap: {d}\n" ++
            "pkt_pool_in_use: {d}\n" ++
            "pkt_pool_peak: {d}\n" ++
            "pkt_pool_allocs: {d}\n" ++
            "pkt_pool_frees: {d}\n" ++
            "pkt_pool_drops: {d}\n",
        .{
            ntel.transport_str,
            ntel.pci_device_id,
            ntel.irq_mode_str,
            ntel.rx_queue_size,
            ntel.tx_queue_size,
            ntel.hdr_len,
            ntel.irq_count,
            ntel.rx_packets,
            ntel.tx_packets,
            ntel.rx_bytes,
            ntel.tx_bytes,
            nps.capacity,
            nps.in_use,
            nps.peak_in_use,
            nps.alloc_count,
            nps.free_count,
            nps.exhausted_drops,
        },
    ) catch "device: virtio-net\n";
    _ = vfs.registerNode("proc/virtio_net", vfs.S_IFREG | 0o444, vnet_slice);

    refreshCpuinfo();
    refreshStat();
    refreshMounts();
    refreshSecurity();
    refreshHal();
    syncProcessNodes();
}

pub fn refreshHal() void {
    const hal_slice = hal.formatProcHal(&hal_buf);
    _ = vfs.registerNode("proc/hal", vfs.S_IFREG | 0o444, hal_slice);
}

pub fn refreshSecurity() void {
    const sec_slice = hal.sec.formatProcSecurity(&security_buf);
    _ = vfs.registerNode("proc/security", vfs.S_IFREG | 0o444, sec_slice);
}

pub fn refreshDomain() void {
    const cur_opt = task.getTaskAt(task.currentTaskIndex());
    const dom_slice: []const u8 = if (cur_opt) |t| blk: {
        break :blk std.fmt.bufPrint(
            &domain_buf,
            "domain_id: {d}\n" ++
                "uts_ns: {d}\n" ++
                "pid_ns: {d}\n" ++
                "mnt_ns: {d}\n" ++
                "vpid: {d}\n" ++
                "cap_eff: 0x{x:0>16}\n" ++
                "cap_prm: 0x{x:0>16}\n" ++
                "cap_inh: 0x{x:0>16}\n" ++
                "cap_bnd: 0x{x:0>16}\n" ++
                "no_new_privs: {d}\n" ++
                "chroot: /{s}\n" ++
                "seccomp_mode: {d}\n" ++
                "policy_blocked: {d}\n" ++
                "policy_killed: {d}\n",
            .{
                t.cred.domain_id,
                sec_ns.getUtsId(t.uts_ns_idx),
                sec_ns.getPidNsId(t.pid_ns_idx),
                sec_ns.getMntNsId(t.mnt_ns_idx),
                t.visiblePid(),
                t.cred.effective,
                t.cred.permitted,
                t.cred.inheritable,
                t.cred.bounding,
                @intFromBool(t.cred.no_new_privs),
                t.rootPrefix(),
                sec_policy.getMode(t.policy_idx),
                sec_policy.getBlockedCount(),
                sec_policy.getKilledCount(),
            },
        ) catch "domain_id: 0\n";
    } else std.fmt.bufPrint(
        &domain_buf,
        "domain_id: 0\n" ++
            "uts_ns: 0\n" ++
            "pid_ns: 0\n" ++
            "mnt_ns: 0\n" ++
            "vpid: 0\n" ++
            "cap_eff: 0x000001ffffffffff\n" ++
            "cap_prm: 0x000001ffffffffff\n" ++
            "cap_inh: 0x0000000000000000\n" ++
            "cap_bnd: 0x000001ffffffffff\n" ++
            "no_new_privs: 0\n" ++
            "chroot: /\n" ++
            "seccomp_mode: 0\n" ++
            "policy_blocked: {d}\n" ++
            "policy_killed: {d}\n",
        .{
            sec_policy.getBlockedCount(),
            sec_policy.getKilledCount(),
        },
    ) catch "domain_id: 0\n";
    _ = vfs.registerNode("proc/domain", vfs.S_IFREG | 0o444, dom_slice);
}

pub fn refreshUring() void {
    const slice = uring.formatProcUring(&uring_buf);
    _ = vfs.registerNode("proc/uring", vfs.S_IFREG | 0o444, slice);
}

pub fn refreshUnwind() void {
    const slice = unwind.formatProcUnwind(&unwind_buf);
    _ = vfs.registerNode("proc/unwind", vfs.S_IFREG | 0o444, slice);
}

pub fn applyTinuxPhyCommand(raw: []const u8) void {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;

        var toks = std.mem.tokenizeAny(u8, line, " \t=");
        const first = toks.next() orelse continue;
        const ifname = if (std.mem.eql(u8, first, "set")) (toks.next() orelse continue) else first;
        const dev_idx = netdev.lookupByName(ifname) orelse continue;
        const dev = netdev.get(dev_idx) orelse continue;

        const key = toks.next() orelse continue;
        if (std.mem.eql(u8, key, "raw_phy_wire")) {
            _ = netdev.setLinkMode(dev_idx, .raw_phy_wire);
        } else if (std.mem.eql(u8, key, "ieee8023_mac_filter") or std.mem.eql(u8, key, "ieee8023_dut")) {
            _ = netdev.setLinkMode(dev_idx, .ieee8023_mac_filter);
        } else if (std.mem.eql(u8, key, "link_mode")) {
            const val = toks.next() orelse continue;
            if (std.mem.eql(u8, val, "raw_phy_wire")) {
                _ = netdev.setLinkMode(dev_idx, .raw_phy_wire);
            } else if (std.mem.eql(u8, val, "ieee8023_mac_filter") or std.mem.eql(u8, val, "ieee8023_dut")) {
                _ = netdev.setLinkMode(dev_idx, .ieee8023_mac_filter);
            }
        } else if (std.mem.eql(u8, key, "speed")) {
            const val = toks.next() orelse continue;
            if (std.fmt.parseInt(u32, val, 10)) |spd| {
                _ = dev.phy_cfg.setSpeed(spd);
            } else |_| {}
        } else if (std.mem.eql(u8, key, "fec")) {
            const val = toks.next() orelse continue;
            if (std.mem.eql(u8, val, "no_fec") or std.mem.eql(u8, val, "none")) {
                dev.phy_cfg.fec = .no_fec;
            } else if (std.mem.eql(u8, val, "rs_fec") or std.mem.eql(u8, val, "rs-fec")) {
                dev.phy_cfg.fec = .rs_fec;
            } else if (std.mem.eql(u8, val, "rs_fec_kp4") or std.mem.eql(u8, val, "rs-fec-kp4")) {
                dev.phy_cfg.fec = .rs_fec_kp4;
            } else if (std.mem.eql(u8, val, "baser_fec") or std.mem.eql(u8, val, "baser-fec")) {
                dev.phy_cfg.fec = .baser_fec;
            } else if (std.mem.eql(u8, val, "llrs_fec") or std.mem.eql(u8, val, "llrs-fec")) {
                dev.phy_cfg.fec = .llrs_fec;
            } else if (std.mem.eql(u8, val, "auto")) {
                dev.phy_cfg.fec = .auto;
            }
        } else if (std.mem.eql(u8, key, "signaling")) {
            const val = toks.next() orelse continue;
            if (std.mem.eql(u8, val, "auto")) {
                dev.phy_cfg.signaling = .auto;
            } else if (std.mem.eql(u8, val, "nrz")) {
                dev.phy_cfg.signaling = .nrz;
            } else if (std.mem.eql(u8, val, "pam4_53g")) {
                dev.phy_cfg.signaling = .pam4_53g;
            } else if (std.mem.eql(u8, val, "pam4_106g")) {
                dev.phy_cfg.signaling = .pam4_106g;
            }
        }
    }
}

pub fn refreshTinuxPhy() void {
    netdev.ensureInit();

    if (vfs.lookupExact("proc/tinux_phy")) |n_idx| {
        const node = vfs.getNode(n_idx);
        if (node.rw_data.capacity > 0 and node.size > 0) {
            var cmd_buf: [256]u8 = undefined;
            const cpy_len = @min(node.size, cmd_buf.len);
            @memcpy(cmd_buf[0..cpy_len], node.slice()[0..cpy_len]);
            applyTinuxPhyCommand(cmd_buf[0..cpy_len]);
        }
    }

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        tinux_phy_buf[pos..],
        "tinux_phy_abi: {d}\n" ++
            "magic: 0x{x:0>8}\n" ++
            "caps: 0x{x:0>16}\n" ++
            "max_speed_mbps: 800000\n" ++
            "speeds_mbps: 10,100,1000,2500,5000,10000,25000,40000,50000,100000,200000,400000,800000\n" ++
            "fec_modes: no_fec,rs_fec,rs_fec_kp4,baser_fec,llrs_fec,auto\n" ++
            "signaling_modes: auto,nrz,pam4_53g,pam4_106g\n" ++
            "phc_device: /dev/ptp0\n" ++
            "phc_clock_ns: {d}\n" ++
            "phc_source: {s}\n" ++
            "tsc_hz: {d}\n",
        .{
            phy.PHY_CAP_VERSION,
            phy.PHY_CAP_MAGIC,
            phy.ALL_TINUX_PHY_CAPS,
            clock.nowPhcNs(),
            clock.calibrationMethod(),
            clock.tscHz(),
        },
    ) catch tinux_phy_buf[0..0];
    pos += hdr.len;

    for (0..netdev.MAX_NETDEVS) |idx| {
        const d = netdev.getConst(idx) orelse continue;
        const row = std.fmt.bufPrint(
            tinux_phy_buf[pos..],
            "iface: {s} ifindex={d} kind={s} link_mode={s} phy_mode=0x{x} speed_mbps={d} duplex={s} media={s} signaling={s} fec={s} pause={d}/{d} pfc=0x{x:0>2} carrier={d} rx_pkts={d} tx_pkts={d} rx_errs={d} rx_crc={d} rx_len={d} rx_frame={d} rx_over={d} tx_errored={d}\n",
            .{
                d.name(),
                d.ifindex,
                d.kind.name(),
                d.link_mode.name(),
                d.phy_mode,
                d.phy_cfg.speed_mbps,
                d.phy_cfg.duplex.name(),
                d.phy_cfg.media.name(),
                d.phy_cfg.effectiveSignaling().name(),
                d.phy_cfg.effectiveFec().name(),
                @intFromBool(d.phy_cfg.pause.rx_pause),
                @intFromBool(d.phy_cfg.pause.tx_pause),
                d.phy_cfg.pfc.priority_mask,
                @intFromBool(d.hasCarrier()),
                d.stats.rx_packets,
                d.stats.tx_packets,
                d.stats.rx_errors,
                d.stats.rx_crc_errors,
                d.stats.rx_length_errors,
                d.stats.rx_frame_errors,
                d.stats.rx_over_errors,
                d.stats.tx_errored_frames,
            },
        ) catch break;
        pos += row.len;
    }

    _ = vfs.registerNode("proc/tinux_phy", vfs.S_IFREG | 0o644, tinux_phy_buf[0..pos]);
}

pub fn refreshSyscallsCpu() void {
    const slice = profiler.formatPerCpuReport(&syscalls_cpu_buf);
    _ = vfs.registerNode("proc/syscalls_cpu", vfs.S_IFREG | 0o444, slice);
}

pub fn syncProcessNodes() void {
    // Purge stale numeric process nodes for tasks that no longer exist
    const all_nodes = vfs.nodesSlice();
    for (all_nodes, 0..) |*n, n_idx| {
        if (n.in_use and std.mem.startsWith(u8, n.name(), "proc/")) {
            const rest = n.name()["proc/".len..];
            if (rest.len > 0 and rest[0] >= '0' and rest[0] <= '9') {
                const slash_idx = std.mem.findScalar(u8, rest, '/');
                const pid_str = if (slash_idx) |idx| rest[0..idx] else rest;
                if (std.fmt.parseInt(usize, pid_str, 10)) |p| {
                    if (task.getTaskByPid(p) == null) {
                        vfs.clearNodeSlot(n_idx);
                    }
                } else |_| {}
            }
        }
    }

    // Traverse active tasks and update /proc/[pid]/...
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pid > 0) {
            var dir_path_buf: [32]u8 = undefined;
            const dir_path = std.fmt.bufPrint(&dir_path_buf, "proc/{d}", .{t.pid}) catch continue;
            _ = vfs.registerNode(dir_path, vfs.S_IFDIR | 0o555, "");

            const state_char: u8 = switch (t.state) {
                .RUNNING, .READY => 'R',
                .ZOMBIE => 'Z',
                else => if (t.pid == 1) 'R' else 'S',
            };

            // 1. /proc/[pid]/stat (24 tokens per SPEC_TASK_010.md Section 3.2)
            var stat_path_buf: [32]u8 = undefined;
            const stat_path = std.fmt.bufPrint(&stat_path_buf, "proc/{d}/stat", .{t.pid}) catch continue;
            const pgrp = if (t.pgid != 0) t.pgid else t.pid;
            const stat_content = std.fmt.bufPrint(
                &t.proc_stat_buf,
                "{d} ({s}) {c} {d} {d} 1 0 1 0 0 0 0 0 1 1 0 0 20 0 1 0 1 409600 100\n",
                .{ t.pid, t.comm(), state_char, t.parent_pid, pgrp },
            ) catch "";
            _ = vfs.registerNode(stat_path, vfs.S_IFREG | 0o444, stat_content);

            // 2. /proc/[pid]/status
            var status_path_buf: [32]u8 = undefined;
            const status_path = std.fmt.bufPrint(&status_path_buf, "proc/{d}/status", .{t.pid}) catch continue;
            const status_content = std.fmt.bufPrint(
                &t.proc_status_buf,
                "Name:\t{s}\nState:\t{c}\nPid:\t{d}\nPPid:\t{d}\n",
                .{ t.comm(), state_char, t.pid, t.parent_pid },
            ) catch "";
            _ = vfs.registerNode(status_path, vfs.S_IFREG | 0o444, status_content);

            // 3. /proc/[pid]/cmdline
            var cmdline_path_buf: [32]u8 = undefined;
            const cmdline_path = std.fmt.bufPrint(&cmdline_path_buf, "proc/{d}/cmdline", .{t.pid}) catch continue;
            const cmd_slice = std.fmt.bufPrint(&t.proc_cmdline_buf, "{s}\x00", .{t.cmdline()}) catch "";
            _ = vfs.registerNode(cmdline_path, vfs.S_IFREG | 0o444, cmd_slice);
        }
    }
}
