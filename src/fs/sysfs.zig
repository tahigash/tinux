// Minimal Linux /sys pseudo-filesystem exposing kernel, CPU, network, block, and device nodes.
const std = @import("std");
const vfs = @import("vfs.zig");
const task = @import("../proc/task.zig");
const hal = @import("../arch/hal.zig");
const virtio_blk = @import("../drivers/virtio_blk.zig");
const virtio_net = @import("../drivers/virtio_net.zig");
const sec_ns = @import("../security/ns.zig");

var hostname_buf: [68]u8 = undefined;
var cpu_online_buf: [32]u8 = undefined;
var eth_mac_buf: [32]u8 = undefined;
var vda_size_buf: [32]u8 = undefined;

pub fn initAndRegister() void {
    _ = vfs.registerNode("sys/kernel/ostype", vfs.S_IFREG | 0o444, "Linux\n");
    _ = vfs.registerNode("sys/kernel/osrelease", vfs.S_IFREG | 0o444, "6.6.0-tinux\n");
    _ = vfs.registerNode("sys/kernel/version", vfs.S_IFREG | 0o444, "#1 SMP PREEMPT Tinux 2026\n");

    _ = vfs.registerNode("sys/class/net/lo/operstate", vfs.S_IFREG | 0o444, "up\n");
    _ = vfs.registerNode("sys/class/net/lo/mtu", vfs.S_IFREG | 0o444, "65536\n");
    _ = vfs.registerNode("sys/class/net/lo/address", vfs.S_IFREG | 0o444, "00:00:00:00:00:00\n");

    _ = vfs.registerNode("sys/class/net/eth0/operstate", vfs.S_IFREG | 0o444, if (virtio_net.isReady()) "up\n" else "down\n");
    _ = vfs.registerNode("sys/class/net/eth0/mtu", vfs.S_IFREG | 0o444, "1500\n");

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

    const m = virtio_net.mac_addr;
    const mac_slice = std.fmt.bufPrint(
        &eth_mac_buf,
        "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n",
        .{ m[0], m[1], m[2], m[3], m[4], m[5] },
    ) catch "52:54:00:12:34:56\n";
    _ = vfs.registerNode("sys/class/net/eth0/address", vfs.S_IFREG | 0o444, mac_slice);
    _ = vfs.registerNode("sys/class/net/eth0/operstate", vfs.S_IFREG | 0o444, if (virtio_net.isReady()) "up\n" else "down\n");

    const sectors = virtio_blk.getCapacityBytes() / 512;
    const sec_slice = std.fmt.bufPrint(&vda_size_buf, "{d}\n", .{sectors}) catch "0\n";
    _ = vfs.registerNode("sys/class/block/vda/size", vfs.S_IFREG | 0o444, sec_slice);
}
