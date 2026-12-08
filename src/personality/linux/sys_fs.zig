// Linux personality filesystem, descriptor, pipe-fd, ioctl, and stat syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const pmm = @import("../../mm/pmm.zig");
const dma = @import("../../mm/dma.zig");
const serial = @import("../../drivers/serial.zig");
const tty = @import("../../drivers/tty.zig");
const pty = @import("../../drivers/pty.zig");
const chacha20 = @import("../../crypto/chacha20.zig");
const timer = @import("../../drivers/timer.zig");
const virtio_blk = @import("../../drivers/virtio_blk.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const vfs = @import("../../fs/vfs.zig");
const ops = @import("../../fs/ops.zig");
const stream = @import("../../io/stream.zig");
const pipe_mod = @import("../../fs/pipe.zig");
const eventfd = @import("../../fs/eventfd.zig");
const timerfd = @import("../../fs/timerfd.zig");
const signalfd = @import("../../fs/signalfd.zig");
const uring = @import("../../io/uring.zig");
const procfs = @import("../../fs/procfs.zig");
const sysfs = @import("../../fs/sysfs.zig");
const tarfs = @import("../../fs/tarfs.zig");
const ext2 = @import("../../fs/ext2.zig");
const virtiofs = @import("../../fs/virtiofs.zig");
const epoll = @import("../../fs/epoll.zig");
const socket = @import("../../net/socket.zig");
const netstack = @import("../../net/netstack.zig");
const tcp = @import("../../net/tcp.zig");
const netdev = @import("../../net/netdev.zig");
const phy = @import("../../net/phy.zig");
const ethtool = @import("../../net/ethtool.zig");
const netlink = @import("../../net/netlink.zig");
const task = @import("../../proc/task.zig");
const signal = @import("../../proc/signal.zig");
const sec_domain = @import("../../security/domain.zig");
const sec_ns = @import("../../security/ns.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

var next_tmpfs_id: std.atomic.Value(usize) = .init(1);

// --- Kernel Driver & IPC FileOps Providers ---

fn consoleRead(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    _ = fd_ctx;
    return switch (tty.read(dst)) {
        .bytes => |n| .{ .bytes = n },
        .eof => .eof,
        .would_block => .{ .would_block = .tty },
    };
}

fn consoleWrite(_: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    serial.writeString(src);
    return .{ .bytes = src.len };
}

fn unsupportedPread(_: *const anyopaque, _: []u8, _: usize) ops.IoStatus {
    return .{ .err = errno_mod.Errno.EBADF };
}

fn espipeLseek(_: *anyopaque, _: i64, _: u32) errno_mod.Errno!usize {
    return errno_mod.Errno.ESPIPE;
}

fn consoleStat(_: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    out.* = .{
        .st_mode = vfs.S_IFCHR | 0o666,
        .st_rdev = 5,
    };
}

fn enotdirGetdents(_: *anyopaque, _: []u8) errno_mod.Errno!usize {
    return errno_mod.Errno.ENOTDIR;
}

fn enottyIoctl(_: *anyopaque, _: usize, _: usize) errno_mod.Errno!usize {
    return errno_mod.Errno.ENOTTY;
}

fn consoleIoctl(_: *anyopaque, req: usize, arg: usize) errno_mod.Errno!usize {
    const res = try tty.handleIoctl(req, arg);
    return @intCast(res);
}

fn noopRetain(_: *const anyopaque) void {}
fn noopClose(_: *anyopaque) ?usize {
    return null;
}

fn consolePoll(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if (entry.kind == .CONSOLE_IN) {
        return (if (tty.hasReadableData()) linux.EPOLLIN else 0) | linux.EPOLLOUT;
    }
    return linux.EPOLLOUT;
}

pub const CONSOLE_OPS: ops.FileOps = .{
    .read = consoleRead,
    .write = consoleWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = consoleStat,
    .getdents = enotdirGetdents,
    .ioctl = consoleIoctl,
    .retain = noopRetain,
    .close = noopClose,
    .poll = consolePoll,
};

fn pipeReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const r = pipe_mod.read(entry.node_idx, dst);
    return switch (r.status) {
        .bytes => .{ .bytes = r.n },
        .eof => .eof,
        .would_block => .{ .would_block = .pipe_read },
    };
}

fn ebadfWrite(_: *anyopaque, _: []const u8, _: bool) ops.IoStatus {
    return .{ .err = errno_mod.Errno.EBADF };
}

fn ebadfRead(_: *anyopaque, _: []u8, _: bool) ops.IoStatus {
    return .{ .err = errno_mod.Errno.EBADF };
}

fn pipeWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const r = pipe_mod.write(entry.node_idx, src);
    return switch (r.status) {
        .bytes => .{ .bytes = r.n },
        .broken_pipe => .broken_pipe,
        .would_block => .{ .would_block = .pipe_write },
    };
}

fn pipeStat(_: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    out.* = .{
        .st_mode = vfs.S_IFIFO | 0o600,
    };
}

fn pipeRetainReader(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pipe_mod.retainReader(entry.node_idx);
}

fn pipeCloseReader(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pipe_mod.closeReader(entry.node_idx);
    return null;
}

fn pipeRetainWriter(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pipe_mod.retainWriter(entry.node_idx);
}

fn pipeCloseWriter(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pipe_mod.closeWriter(entry.node_idx);
    return null;
}

fn pipePollReader(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pipe_mod.pollReadMask(entry.node_idx);
}

fn pipePollWriter(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pipe_mod.pollWriteMask(entry.node_idx);
}

pub const PIPE_READ_OPS: ops.FileOps = .{
    .read = pipeReadFn,
    .write = ebadfWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = pipeStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = pipeRetainReader,
    .close = pipeCloseReader,
    .poll = pipePollReader,
};

pub const PIPE_WRITE_OPS: ops.FileOps = .{
    .read = ebadfRead,
    .write = pipeWriteFn,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = pipeStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = pipeRetainWriter,
    .close = pipeCloseWriter,
    .poll = pipePollWriter,
};

fn socketReadFn(fd_ctx: *anyopaque, dst: []u8, allow_block: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    if (socket.sockets[s_idx].state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
        if (socket.sockets[s_idx].state == .CONNECTING) return .{ .would_block = .sock_read };
    }
    if (socket.sockets[s_idx].shut_rd) return .eof;
    if (socket.sockets[s_idx].domain == socket.AF_NETLINK) {
        if (socket.sockets[s_idx].netlink_idx) |nl_idx| {
            const n = netlink.recv(nl_idx, dst, false) orelse {
                epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                return .{ .would_block = .sock_read };
            };
            return .{ .bytes = n };
        }
        return .{ .err = errno_mod.Errno.EBADF };
    }
    if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx| {
        return switch (tcp.kernelRecv(conn_idx, dst)) {
            .bytes => |n| blk: {
                const st = tcp.kernelConnStatus(conn_idx);
                if (st.rx_len == 0 and !st.peer_fin and st.state != .CLOSED) {
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                }
                break :blk .{ .bytes = n };
            },
            .eof => .eof,
            .reset => .{ .err = errno_mod.Errno.ECONNRESET },
            .would_block => blk: {
                epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                break :blk .{ .would_block = .sock_read };
            },
        };
    }
    if (allow_block and socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
        if (virtio_net.isPollingMode()) virtio_net.pollRx();
    }
    return switch (socket.read(s_idx, dst)) {
        .bytes => |n| blk: {
            if (socket.sockets[s_idx].rx_count == 0 and
                socket.sockets[s_idx].accept_count == 0 and
                !socket.sockets[s_idx].dgram_ready and
                !socket.sockets[s_idx].peer_closed)
            {
                epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
            }
            break :blk .{ .bytes = n };
        },
        .eof => .eof,
        .would_block => blk: {
            epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
            break :blk .{ .would_block = .sock_read };
        },
    };
}

fn socketWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    if (socket.sockets[s_idx].state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
        if (socket.sockets[s_idx].state == .CONNECTING) return .{ .err = errno_mod.Errno.EAGAIN };
    }
    if (socket.sockets[s_idx].shut_wr) return .{ .err = errno_mod.Errno.EPIPE };
    if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
        const local_port = socket.ensureBoundPort(s_idx);
        if (socket.sockets[s_idx].state != .CONNECTED or socket.sockets[s_idx].peer_port == 0) {
            return .{ .err = errno_mod.Errno.EDESTADDRREQ };
        }
        const dst_ip = socket.sockets[s_idx].peer_ip;
        const dst_port = socket.sockets[s_idx].peer_port;
        if (dst_ip[0] == 127 or std.mem.eql(u8, &dst_ip, &netstack.getLocalIp())) {
            _ = socket.deliverUdpDatagram(dst_ip, local_port, dst_port, src);
        } else {
            _ = netstack.sendUdpPacket(local_port, dst_ip, dst_port, src);
        }
        return .{ .bytes = src.len };
    }
    if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx| {
        if (src.len == 0) return .{ .bytes = 0 };
        var sent: usize = 0;
        var wait_iters: usize = 0;
        while (sent < src.len) {
            const w = tcp.kernelSend(conn_idx, src[sent..], timer.getTicks());
            sent += w;
            if (sent >= src.len) break;
            const st = tcp.kernelConnStatus(conn_idx);
            if (st.reset or st.timed_out) {
                return if (sent > 0) .{ .bytes = sent } else .{ .err = errno_mod.Errno.ECONNRESET };
            }
            if (st.state != .ESTABLISHED and st.state != .CLOSE_WAIT) {
                return if (sent > 0) .{ .bytes = sent } else .{ .err = errno_mod.Errno.EPIPE };
            }
            if (socket.sockets[s_idx].nonblock or (entry.flags & vfs.O_NONBLOCK) != 0) {
                if (sent == 0) {
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLOUT);
                    return .{ .err = errno_mod.Errno.EAGAIN };
                }
                return .{ .bytes = sent };
            }
            if (wait_iters >= 400) {
                return if (sent > 0) .{ .bytes = sent } else .{ .err = errno_mod.Errno.ETIMEDOUT };
            }
            wait_iters += 1;
            _ = virtio_net.waitForRxActivity(virtio_net.rxSeq(), 5);
        }
        return .{ .bytes = sent };
    }
    const w = socket.write(s_idx, src) catch |err| return .{ .err = err };
    if (socket.sockets[s_idx].peer_idx) |p_idx| {
        task.wakeSocketReadWaiters(p_idx);
    }
    return .{ .bytes = w };
}

fn socketStat(_: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    out.* = .{
        .st_mode = vfs.S_IFSOCK | 0o666,
    };
}

fn socketRetain(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    socket.retain(s_idx);
}

fn socketClose(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    return socket.close(s_idx);
}

fn socketPollFn(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    return socket.pollMask(s_idx);
}

fn trimIfName(raw: []const u8) []const u8 {
    var n: usize = 0;
    while (n < raw.len and raw[n] != 0) : (n += 1) {}
    return raw[0..n];
}

fn socketIoctlFn(fd_ctx: *anyopaque, req: usize, arg: usize) errno_mod.Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
    if (s_idx >= socket.MAX_SOCKETS or !socket.sockets[s_idx].in_use) {
        return errno_mod.Errno.EBADF;
    }

    switch (req) {
        linux.FIONBIO => {
            if (arg == 0) return errno_mod.Errno.EFAULT;
            const nb_val = uaccess.readStruct(i32, arg) catch return errno_mod.Errno.EFAULT;
            const nonblock = (nb_val != 0);
            socket.sockets[s_idx].nonblock = nonblock;
            if (nonblock) {
                entry.flags |= vfs.O_NONBLOCK;
            } else {
                entry.flags &= ~vfs.O_NONBLOCK;
            }
            return 0;
        },
        linux.FIONREAD => {
            if (arg == 0) return errno_mod.Errno.EFAULT;
            const avail: i32 = if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx|
                @intCast(tcp.kernelConnStatus(conn_idx).rx_len)
            else if (socket.sockets[s_idx].dgram_ready)
                @intCast(socket.sockets[s_idx].dgram_len)
            else
                @intCast(socket.sockets[s_idx].rx_count);
            uaccess.writeStruct(i32, arg, &avail) catch return errno_mod.Errno.EFAULT;
            return 0;
        },
        linux.SIOCGIFNAME => {
            if (arg == 0) return errno_mod.Errno.EFAULT;
            var ifr = uaccess.readStruct(linux.IfReq, arg) catch return errno_mod.Errno.EFAULT;
            if (ifr.ifr_ifru.ifindex <= 0) return errno_mod.Errno.ENODEV;
            netdev.ensureInit();
            const d_idx = netdev.lookupByIfindex(@intCast(ifr.ifr_ifru.ifindex)) orelse return errno_mod.Errno.ENODEV;
            const dev = netdev.getConst(d_idx) orelse return errno_mod.Errno.ENODEV;
            @memset(&ifr.ifr_name, 0);
            const nlen = @min(dev.name_len, 15);
            @memcpy(ifr.ifr_name[0..nlen], dev.name_buf[0..nlen]);
            uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
            return 0;
        },
        linux.SIOCGIFINDEX,
        linux.SIOCGIFFLAGS,
        linux.SIOCSIFFLAGS,
        linux.SIOCGIFADDR,
        linux.SIOCSIFADDR,
        linux.SIOCGIFMTU,
        linux.SIOCSIFMTU,
        linux.SIOCGIFHWADDR,
        linux.SIOCETHTOOL,
        linux.SIOCSHWTSTAMP,
        linux.SIOCGHWTSTAMP,
        => {
            if (arg == 0) return errno_mod.Errno.EFAULT;
            var ifr = uaccess.readStruct(linux.IfReq, arg) catch return errno_mod.Errno.EFAULT;
            netdev.ensureInit();
            const name = trimIfName(&ifr.ifr_name);
            const d_idx = netdev.lookupByName(name) orelse return errno_mod.Errno.ENODEV;
            const dev = netdev.get(d_idx) orelse return errno_mod.Errno.ENODEV;

            switch (req) {
                linux.SIOCGIFINDEX => {
                    ifr.ifr_ifru.ifindex = @intCast(dev.ifindex);
                    uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCGIFFLAGS => {
                    ifr.ifr_ifru.flags = @bitCast(@as(u16, @truncate(dev.flags)));
                    uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCSIFFLAGS => {
                    const req_flags: u32 = @as(u16, @bitCast(ifr.ifr_ifru.flags));
                    var new_flags = (dev.flags & ~@as(u32, 0xFFFF)) | req_flags;
                    if ((new_flags & netdev.IFF_UP) != 0 and dev.phy_cfg.link_up) {
                        new_flags |= netdev.IFF_RUNNING;
                    } else if ((new_flags & netdev.IFF_UP) == 0) {
                        new_flags &= ~netdev.IFF_RUNNING;
                    }
                    _ = netdev.setFlags(d_idx, new_flags);
                },
                linux.SIOCGIFMTU => {
                    ifr.ifr_ifru.mtu = @intCast(dev.mtu);
                    uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCSIFMTU => {
                    if (ifr.ifr_ifru.mtu < 68) return errno_mod.Errno.EINVAL;
                    if (!netdev.setMtu(d_idx, @intCast(ifr.ifr_ifru.mtu))) {
                        return errno_mod.Errno.EINVAL;
                    }
                },
                linux.SIOCGIFHWADDR => {
                    ifr.ifr_ifru.addr = .{
                        .sa_family = dev.arp_type,
                        .sa_data = @splat(0),
                    };
                    @memcpy(ifr.ifr_ifru.addr.sa_data[0..6], &dev.mac);
                    uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCGIFADDR => {
                    const ip = if (dev.kind == .loopback)
                        [4]u8{ 127, 0, 0, 1 }
                    else if (!std.mem.eql(u8, &dev.ip, &[_]u8{ 0, 0, 0, 0 }))
                        dev.ip
                    else if (dev.kind == .virtio_net and dev.nic_slot == @as(?usize, 0))
                        netstack.getLocalIp()
                    else
                        [4]u8{ 0, 0, 0, 0 };
                    const sin = linux.SockAddrIn{
                        .sin_family = socket.AF_INET,
                        .sin_port = 0,
                        .sin_addr = std.mem.readInt(u32, &ip, .little),
                    };
                    @memcpy(ifr.ifr_ifru.raw[0..@sizeOf(linux.SockAddrIn)], std.mem.asBytes(&sin));
                    uaccess.writeStruct(linux.IfReq, arg, &ifr) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCSIFADDR => {
                    const sin = @as(*align(1) const linux.SockAddrIn, @ptrCast(&ifr.ifr_ifru.raw[0])).*;
                    if (sin.sin_family != socket.AF_INET) return errno_mod.Errno.EAFNOSUPPORT;
                    std.mem.writeInt(u32, &dev.ip, sin.sin_addr, .little);
                },
                linux.SIOCETHTOOL => {
                    try ethtool.handleIoctl(d_idx, ifr.ifr_ifru.data);
                },
                linux.SIOCSHWTSTAMP => {
                    if (ifr.ifr_ifru.data == 0) return errno_mod.Errno.EFAULT;
                    const cfg = uaccess.readStruct(phy.HwtstampConfig, ifr.ifr_ifru.data) catch return errno_mod.Errno.EFAULT;
                    dev.phy_cfg.hwtstamp_cfg = cfg;
                    uaccess.writeStruct(phy.HwtstampConfig, ifr.ifr_ifru.data, &dev.phy_cfg.hwtstamp_cfg) catch return errno_mod.Errno.EFAULT;
                },
                linux.SIOCGHWTSTAMP => {
                    if (ifr.ifr_ifru.data == 0) return errno_mod.Errno.EFAULT;
                    uaccess.writeStruct(phy.HwtstampConfig, ifr.ifr_ifru.data, &dev.phy_cfg.hwtstamp_cfg) catch return errno_mod.Errno.EFAULT;
                },
                else => unreachable,
            }
            return 0;
        },
        else => return errno_mod.Errno.ENOTTY,
    }
}

pub const SOCKET_OPS: ops.FileOps = .{
    .read = socketReadFn,
    .write = socketWriteFn,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = socketStat,
    .getdents = enotdirGetdents,
    .ioctl = socketIoctlFn,
    .retain = socketRetain,
    .close = socketClose,
    .poll = socketPollFn,
};

fn blkdevReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const n = virtio_blk.readBytes(entry.offset, dst);
    if (n == 0) return .eof;
    entry.offset += n;
    return .{ .bytes = n };
}

fn blkdevWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const n = virtio_blk.writeBytes(entry.offset, src);
    entry.offset += n;
    return .{ .bytes = n };
}

fn blkdevPreadFn(_: *const anyopaque, dst: []u8, offset: usize) ops.IoStatus {
    const n = virtio_blk.readBytes(offset, dst);
    if (n == 0) return .eof;
    return .{ .bytes = n };
}

fn blkdevLseekFn(fd_ctx: *anyopaque, offset: i64, whence: u32) errno_mod.Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const dev_size: i64 = @intCast(virtio_blk.getCapacityBytes());
    const curr_off: i64 = @intCast(entry.offset);
    const new_off: i64 = switch (whence) {
        linux.SEEK_SET => offset,
        linux.SEEK_CUR => curr_off + offset,
        linux.SEEK_END => dev_size + offset,
        else => return errno_mod.Errno.EINVAL,
    };
    if (new_off < 0 or new_off > dev_size) return errno_mod.Errno.EINVAL;
    entry.offset = @intCast(new_off);
    return @intCast(new_off);
}

fn blkdevStatFn(fd_ctx: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const cap = virtio_blk.getCapacityBytes();
    out.* = .{
        .st_dev = 1,
        .st_ino = entry.node_idx + 1,
        .st_nlink = 1,
        .st_mode = vfs.S_IFBLK | 0o660,
        .st_uid = 0,
        .st_gid = 0,
        .st_rdev = (254 << 8) | 0,
        .st_size = @intCast(cap),
        .st_blksize = 512,
        .st_blocks = @intCast(cap / 512),
        .st_atime = 0,
        .st_mtime = 0,
        .st_ctime = 0,
    };
}

pub const BLKDEV_OPS: ops.FileOps = .{
    .read = blkdevReadFn,
    .write = blkdevWriteFn,
    .pread = blkdevPreadFn,
    .lseek = blkdevLseekFn,
    .stat = blkdevStatFn,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = noopRetain,
    .close = noopClose,
};

fn ebadfLseek(_: *anyopaque, _: i64, _: u32) errno_mod.Errno!usize {
    return errno_mod.Errno.EBADF;
}

fn ebadfStat(_: *const anyopaque, _: *linux.LinuxStat) errno_mod.Errno!void {
    return errno_mod.Errno.EBADF;
}

fn epollRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    epoll.retain(entry.node_idx);
}

fn epollCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    epoll.close(entry.node_idx);
    return null;
}

fn epollPollZero(_: *const anyopaque, _: u64, _: u64) u32 {
    return 0;
}

pub const EPOLL_OPS: ops.FileOps = .{
    .read = ebadfRead,
    .write = ebadfWrite,
    .pread = unsupportedPread,
    .lseek = ebadfLseek,
    .stat = ebadfStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = epollRetainFn,
    .close = epollCloseFn,
    .poll = epollPollZero,
};

fn uringRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    uring.retain(entry.node_idx);
}

fn uringCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    uring.close(entry.node_idx);
    return null;
}

fn uringPollFn(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return uring.pollMask(entry.node_idx);
}

pub const URING_OPS: ops.FileOps = .{
    .read = ebadfRead,
    .write = einvalWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = anonEventStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = uringRetainFn,
    .close = uringCloseFn,
    .poll = uringPollFn,
};

fn ptyMasterReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.masterRead(entry.node_idx, dst);
}

fn ptyMasterWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.masterWrite(entry.node_idx, src);
}

fn ptyMasterIoctlFn(fd_ctx: *anyopaque, req: usize, arg: usize) errno_mod.Errno!usize {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.handleIoctl(entry.node_idx, true, req, arg);
}

fn ptyMasterRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pty.retainMaster(entry.node_idx);
}

fn ptyMasterCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pty.closeMaster(entry.node_idx);
    return null;
}

fn ptyMasterPollFn(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.pollMasterMask(entry.node_idx);
}

pub const PTY_MASTER_OPS: ops.FileOps = .{
    .read = ptyMasterReadFn,
    .write = ptyMasterWriteFn,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = consoleStat,
    .getdents = enotdirGetdents,
    .ioctl = ptyMasterIoctlFn,
    .retain = ptyMasterRetainFn,
    .close = ptyMasterCloseFn,
    .poll = ptyMasterPollFn,
};

fn ptySlaveReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.slaveRead(entry.node_idx, dst);
}

fn ptySlaveWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.slaveWrite(entry.node_idx, src);
}

fn ptySlaveIoctlFn(fd_ctx: *anyopaque, req: usize, arg: usize) errno_mod.Errno!usize {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.handleIoctl(entry.node_idx, false, req, arg);
}

fn ptySlaveRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pty.retainSlave(entry.node_idx);
}

fn ptySlaveCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    pty.closeSlave(entry.node_idx);
    return null;
}

fn ptySlavePollFn(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return pty.pollSlaveMask(entry.node_idx);
}

pub const PTY_SLAVE_OPS: ops.FileOps = .{
    .read = ptySlaveReadFn,
    .write = ptySlaveWriteFn,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = consoleStat,
    .getdents = enotdirGetdents,
    .ioctl = ptySlaveIoctlFn,
    .retain = ptySlaveRetainFn,
    .close = ptySlaveCloseFn,
    .poll = ptySlavePollFn,
};

fn devUrandomRead(_: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    chacha20.fillBytes(dst);
    return .{ .bytes = dst.len };
}

fn devUrandomWrite(_: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    chacha20.mixBytes(src);
    return .{ .bytes = src.len };
}

fn devUrandomPread(_: *const anyopaque, dst: []u8, _: usize) ops.IoStatus {
    chacha20.fillBytes(dst);
    return .{ .bytes = dst.len };
}

fn devUrandomLseek(_: *anyopaque, _: i64, whence: u32) errno_mod.Errno!usize {
    if (whence > 2) return errno_mod.Errno.EINVAL;
    return 0;
}

fn devUrandomStat(_: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    out.* = .{
        .st_mode = vfs.S_IFCHR | 0o666,
        .st_rdev = (1 << 8) | 9,
    };
}

pub const DEV_URANDOM_OPS: ops.FileOps = .{
    .read = devUrandomRead,
    .write = devUrandomWrite,
    .pread = devUrandomPread,
    .lseek = devUrandomLseek,
    .stat = devUrandomStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = noopRetain,
    .close = noopClose,
};

fn anonEventStat(_: *const anyopaque, out: *linux.LinuxStat) errno_mod.Errno!void {
    out.* = .{
        .st_mode = vfs.S_IFCHR | 0o600,
    };
}

fn einvalWrite(_: *anyopaque, _: []const u8, _: bool) ops.IoStatus {
    return .{ .err = errno_mod.Errno.EINVAL };
}

fn eventfdReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return eventfd.read(entry.node_idx, dst);
}

fn eventfdWriteFn(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return eventfd.write(entry.node_idx, src);
}

fn eventfdRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    eventfd.retain(entry.node_idx);
}

fn eventfdCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    eventfd.close(entry.node_idx);
    return null;
}

fn eventfdPollFn(fd_ctx: *const anyopaque, _: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return eventfd.pollMask(entry.node_idx);
}

pub const EVENTFD_OPS: ops.FileOps = .{
    .read = eventfdReadFn,
    .write = eventfdWriteFn,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = anonEventStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = eventfdRetainFn,
    .close = eventfdCloseFn,
    .poll = eventfdPollFn,
};

fn timerfdReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return timerfd.read(entry.node_idx, timer.getTicks(), dst);
}

fn timerfdRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    timerfd.retain(entry.node_idx);
}

fn timerfdCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    timerfd.close(entry.node_idx);
    return null;
}

fn timerfdPollFn(fd_ctx: *const anyopaque, _: u64, now_ticks: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return timerfd.pollMask(entry.node_idx, now_ticks);
}

pub const TIMERFD_OPS: ops.FileOps = .{
    .read = timerfdReadFn,
    .write = einvalWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = anonEventStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = timerfdRetainFn,
    .close = timerfdCloseFn,
    .poll = timerfdPollFn,
};

fn signalfdReadFn(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const cur = task.currentTask();
    return signalfd.readInto(entry.node_idx, &cur.pending_signals, &cur.sig_sender_pid, dst);
}

fn signalfdRetainFn(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    signalfd.retain(entry.node_idx);
}

fn signalfdCloseFn(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    signalfd.close(entry.node_idx);
    return null;
}

fn signalfdPollFn(fd_ctx: *const anyopaque, pending_signals: u64, _: u64) u32 {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    return signalfd.pollMask(entry.node_idx, pending_signals);
}

pub const SIGNALFD_OPS: ops.FileOps = .{
    .read = signalfdReadFn,
    .write = einvalWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = anonEventStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = signalfdRetainFn,
    .close = signalfdCloseFn,
    .poll = signalfdPollFn,
};

pub const INVALID_OPS: ops.FileOps = .{
    .read = ebadfRead,
    .write = ebadfWrite,
    .pread = unsupportedPread,
    .lseek = ebadfLseek,
    .stat = ebadfStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = noopRetain,
    .close = noopClose,
};

pub fn resolveOps(entry: *const vfs.FdEntry) *const ops.FileOps {
    if (entry.ops) |fops| return fops;
    return switch (entry.kind) {
        .CONSOLE_IN, .CONSOLE_OUT, .CONSOLE_ERR => &CONSOLE_OPS,
        .VFS_FILE => &vfs.REG_FILE_OPS,
        .PIPE_READ => &PIPE_READ_OPS,
        .PIPE_WRITE => &PIPE_WRITE_OPS,
        .SOCKET => &SOCKET_OPS,
        .BLKDEV => &BLKDEV_OPS,
        .EXT2_FILE => &ext2.EXT2_FILE_OPS,
        .VIRTIOFS_FILE => &virtiofs.VIRTIOFS_FILE_OPS,
        .EPOLL => &EPOLL_OPS,
        .EVENTFD => &EVENTFD_OPS,
        .TIMERFD => &TIMERFD_OPS,
        .SIGNALFD => &SIGNALFD_OPS,
        .IO_URING => &URING_OPS,
        .PTY_MASTER => &PTY_MASTER_OPS,
        .PTY_SLAVE => &PTY_SLAVE_OPS,
        .UNUSED => &INVALID_OPS,
    };
}

pub fn retainFd(entry: vfs.FdEntry) void {
    resolveOps(&entry).retain(&entry);
}

pub fn closeFdEntry(entry: *vfs.FdEntry) void {
    var saved = entry.*;
    const fops = resolveOps(&saved);
    entry.* = .{ .node_idx = 1 };
    if (fops.close(&saved)) |peer_idx| {
        task.wakeSocketReadWaiters(peer_idx);
    }
    @atomicStore(usize, &entry.node_idx, 0, .release);
}

pub fn resolveAtBaseDir(dirfd: isize, path_str: []const u8) errno_mod.Errno![]const u8 {
    const cur_task = task.currentTask();
    if (path_str.len > 0 and path_str[0] == '/') {
        return "";
    }
    if (dirfd == vfs.AT_FDCWD) {
        return cur_task.cwd();
    }
    if (dirfd >= 0 and dirfd < vfs.MAX_OPEN_FILES) {
        const ufd: usize = @intCast(dirfd);
        if (cur_task.fd_table[ufd].kind == .UNUSED) return errno_mod.Errno.EBADF;
        if (cur_task.fd_table[ufd].kind != .VFS_FILE) return errno_mod.Errno.ENOTDIR;
        const dnode = vfs.getNode(cur_task.fd_table[ufd].node_idx);
        if (!dnode.isDir()) return errno_mod.Errno.ENOTDIR;
        return dnode.name();
    }
    return errno_mod.Errno.EBADF;
}

const Ext2PathTarget = struct {
    start_ino: ?u32,
    rel_buf: [256]u8 = @splat(0),
    rel_len: usize = 0,

    pub fn rel(self: *const Ext2PathTarget) []const u8 {
        return self.rel_buf[0..self.rel_len];
    }
};

const VirtioFsPathTarget = struct {
    start_nodeid: ?u64,
    rel_buf: [256]u8 = @splat(0),
    rel_len: usize = 0,

    pub fn rel(self: *const VirtioFsPathTarget) []const u8 {
        return self.rel_buf[0..self.rel_len];
    }
};

const RootfsPathTarget = struct {
    abs_buf: [vfs.MAX_PATH_LEN]u8 = @splat(0),
    abs_len: usize = 0,
    read_only: bool = false,

    pub fn absNorm(self: *const RootfsPathTarget) []const u8 {
        return self.abs_buf[0..self.abs_len];
    }
};

const PathTarget = union(enum) {
    ext2: Ext2PathTarget,
    virtiofs: VirtioFsPathTarget,
    rootfs: RootfsPathTarget,
};

fn makeExt2Target(start_ino: ?u32, rel_slice: []const u8) errno_mod.Errno!PathTarget {
    if (rel_slice.len > 256) return errno_mod.Errno.ENAMETOOLONG;
    var et = Ext2PathTarget{
        .start_ino = start_ino,
        .rel_len = rel_slice.len,
    };
    if (rel_slice.len > 0) {
        @memcpy(et.rel_buf[0..rel_slice.len], rel_slice);
    }
    return .{ .ext2 = et };
}

fn makeVirtioFsTarget(start_nodeid: ?u64, rel_slice: []const u8) errno_mod.Errno!PathTarget {
    if (rel_slice.len > 256) return errno_mod.Errno.ENAMETOOLONG;
    var vt = VirtioFsPathTarget{
        .start_nodeid = start_nodeid,
        .rel_len = rel_slice.len,
    };
    if (rel_slice.len > 0) {
        @memcpy(vt.rel_buf[0..rel_slice.len], rel_slice);
    }
    return .{ .virtiofs = vt };
}

fn makeRootfsTargetRo(abs_slice: []const u8, read_only: bool) PathTarget {
    var rt = RootfsPathTarget{
        .abs_len = abs_slice.len,
        .read_only = read_only,
    };
    if (abs_slice.len > 0) {
        @memcpy(rt.abs_buf[0..abs_slice.len], abs_slice);
    }
    return .{ .rootfs = rt };
}

fn makeRootfsTarget(abs_slice: []const u8) PathTarget {
    return makeRootfsTargetRo(abs_slice, false);
}

fn resolveMountedOrRootfsDirect(vfs_norm: []const u8) errno_mod.Errno!PathTarget {
    const cur_task = task.currentTask();
    var priv_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    if (sec_ns.resolvePrivateMount(cur_task.mnt_ns_idx, vfs_norm, &priv_buf)) |pm| {
        const ex_rel = ext2.stripMountPrefix(pm.path);
        const vf_rel = virtiofs.stripMountPrefix(pm.path);
        if (ex_rel != null and vf_rel != null) {
            if (virtiofs.mountPrefix().len >= ext2.mountPrefix().len) {
                return makeVirtioFsTarget(null, vf_rel.?);
            }
            return makeExt2Target(null, ex_rel.?);
        }
        if (vf_rel) |r| return makeVirtioFsTarget(null, r);
        if (ex_rel) |r| return makeExt2Target(null, r);
        return makeRootfsTargetRo(pm.path, pm.read_only);
    }

    const ex_rel = ext2.stripMountPrefix(vfs_norm);
    const vf_rel = virtiofs.stripMountPrefix(vfs_norm);
    if (ex_rel != null and vf_rel != null) {
        if (virtiofs.mountPrefix().len >= ext2.mountPrefix().len) {
            return makeVirtioFsTarget(null, vf_rel.?);
        }
        return makeExt2Target(null, ex_rel.?);
    }
    if (vf_rel) |r| return makeVirtioFsTarget(null, r);
    if (ex_rel) |r| return makeExt2Target(null, r);
    return makeRootfsTargetRo(vfs_norm, false);
}

fn resolveMountedOrRootfs(abs_norm: []const u8) errno_mod.Errno!PathTarget {
    const cur_task = task.currentTask();
    var chroot_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const effective = sec_ns.applyChrootPrefix(cur_task.rootPrefix(), abs_norm, &chroot_buf);
    return resolveMountedOrRootfsDirect(effective);
}

fn resolveUserTarget(dirfd: isize, path_str: []const u8) errno_mod.Errno!PathTarget {
    const cur_task = task.currentTask();
    if (path_str.len > 0 and path_str[0] == '/') {
        var norm_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        const resolved = vfs.resolveTaskPath("", path_str, &norm_buf);
        return resolveMountedOrRootfs(resolved);
    }

    if (dirfd == vfs.AT_FDCWD) {
        var norm_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        const resolved = vfs.resolveTaskPath(cur_task.cwd(), path_str, &norm_buf);
        return resolveMountedOrRootfs(resolved);
    }

    if (dirfd >= 0 and dirfd < vfs.MAX_OPEN_FILES) {
        const ufd: usize = @intCast(dirfd);
        const entry = &cur_task.fd_table[ufd];
        if (entry.kind == .UNUSED) return errno_mod.Errno.EBADF;
        if (entry.kind == .EXT2_FILE) {
            if (!ext2.isMounted()) return errno_mod.Errno.ENODEV;
            const d_ino: u32 = @intCast(entry.node_idx);
            if (!ext2.isDirInode(d_ino)) return errno_mod.Errno.ENOTDIR;
            return makeExt2Target(d_ino, path_str);
        }
        if (entry.kind == .VIRTIOFS_FILE) {
            if (!virtiofs.isMounted()) return errno_mod.Errno.ENODEV;
            if (!virtiofs.isDirHandle(entry.node_idx)) return errno_mod.Errno.ENOTDIR;
            const nid = virtiofs.handleNodeId(entry.node_idx) orelse return errno_mod.Errno.EBADF;
            return makeVirtioFsTarget(nid, path_str);
        }
        if (entry.kind != .VFS_FILE) return errno_mod.Errno.ENOTDIR;
        const dnode = vfs.getNode(entry.node_idx);
        if (!dnode.isDir()) return errno_mod.Errno.ENOTDIR;
        const rp = cur_task.rootPrefix();
        if (rp.len > 0) {
            const base = dnode.name();
            const inside_chroot = std.mem.eql(u8, base, rp) or
                (base.len > rp.len and std.mem.startsWith(u8, base, rp) and base[rp.len] == '/');
            if (inside_chroot) {
                const virt_base = if (base.len == rp.len) "" else base[rp.len + 1 ..];
                var norm_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
                const resolved = vfs.resolveTaskPath(virt_base, path_str, &norm_buf);
                return resolveMountedOrRootfs(resolved);
            }
        }
        var norm_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        const resolved = vfs.resolveTaskPath(dnode.name(), path_str, &norm_buf);
        return resolveMountedOrRootfsDirect(resolved);
    }

    return errno_mod.Errno.EBADF;
}

fn resolveRootfsNode(abs_norm: []const u8, follow_final: bool) errno_mod.Errno!usize {
    return vfs.lookupFollowSymlinks(abs_norm, follow_final);
}

const FdStreamCtx = struct {
    entry: *vfs.FdEntry,
    fops: *const ops.FileOps,
    allow_block: bool,
    blocked_reason: ?ops.WaitReason = null,
    broken_pipe: bool = false,
    bytes_written: usize = 0,
};

fn fdStreamReadFn(ctx_ptr: *anyopaque, dst: []u8) errno_mod.Errno!usize {
    const ctx = @as(*FdStreamCtx, @ptrCast(@alignCast(ctx_ptr)));
    return switch (ctx.fops.read(ctx.entry, dst, ctx.allow_block)) {
        .bytes => |n| n,
        .eof => 0,
        .would_block => |reason| blk: {
            ctx.blocked_reason = reason;
            break :blk 0;
        },
        .broken_pipe => errno_mod.Errno.EPIPE,
        .err => |e| e,
    };
}

fn fdStreamWriteFn(ctx_ptr: *anyopaque, src: []const u8) errno_mod.Errno!usize {
    const ctx = @as(*FdStreamCtx, @ptrCast(@alignCast(ctx_ptr)));
    return switch (ctx.fops.write(ctx.entry, src, ctx.allow_block)) {
        .bytes => |n| blk: {
            ctx.bytes_written += n;
            break :blk n;
        },
        .eof => 0,
        .would_block => |reason| blk: {
            ctx.blocked_reason = reason;
            break :blk 0;
        },
        .broken_pipe => blk: {
            ctx.broken_pipe = true;
            break :blk errno_mod.Errno.EPIPE;
        },
        .err => |e| e,
    };
}

const BlockPrepResult = union(enum) {
    block: void,
    retry: void,
    ret: isize,
};

fn prepareBlockForWaitReason(cur_task: *task.Task, entry: *const vfs.FdEntry, reason: ops.WaitReason, allow_block: bool) BlockPrepResult {
    switch (reason) {
        .tty => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            cur_task.state = .WAITING_TTY;
            return .block;
        },
        .pipe_read => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            cur_task.state = .WAITING_PIPE_READ;
            cur_task.wait_pipe_idx = entry.node_idx;
            return .block;
        },
        .pipe_write => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            cur_task.state = .WAITING_PIPE_WRITE;
            cur_task.wait_pipe_idx = entry.node_idx;
            return .block;
        },
        .sock_read => {
            const s_idx = if (entry.sock_idx != 0) entry.sock_idx else entry.node_idx;
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0 or socket.sockets[s_idx].nonblock) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_sock_idx = s_idx;
            task.storeState(cur_task, .WAITING_SOCK_READ);
            if ((socket.pollMask(s_idx) & (linux.EPOLLIN | linux.EPOLLHUP | linux.EPOLLERR | linux.EPOLLRDHUP)) != 0 or
                signal.hasDeliverableSignal(cur_task))
            {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        .eventfd_read => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_efd_idx = entry.node_idx;
            task.storeState(cur_task, .WAITING_EVENTFD_READ);
            if ((eventfd.pollMask(entry.node_idx) & linux.EPOLLIN) != 0 or signal.hasDeliverableSignal(cur_task)) {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        .eventfd_write => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_efd_idx = entry.node_idx;
            task.storeState(cur_task, .WAITING_EVENTFD_WRITE);
            if ((eventfd.pollMask(entry.node_idx) & linux.EPOLLOUT) != 0 or signal.hasDeliverableSignal(cur_task)) {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        .timerfd => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_tfd_idx = entry.node_idx;
            task.storeState(cur_task, .WAITING_TIMERFD);
            if ((timerfd.pollMask(entry.node_idx, timer.getTicks()) & linux.EPOLLIN) != 0 or signal.hasDeliverableSignal(cur_task)) {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        .signalfd => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_sfd_idx = entry.node_idx;
            task.storeState(cur_task, .WAITING_SIGNALFD);
            const pending = @atomicLoad(u64, &cur_task.pending_signals, .seq_cst);
            if ((signalfd.pollMask(entry.node_idx, pending) & linux.EPOLLIN) != 0 or signal.hasDeliverableSignal(cur_task)) {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        .pty_master_read, .pty_slave_read => {
            if (!allow_block or (entry.flags & vfs.O_NONBLOCK) != 0) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (signal.hasDeliverableSignal(cur_task)) {
                return .{ .ret = errno_mod.toReturn(.EINTR) };
            }
            cur_task.wait_pty_idx = entry.node_idx;
            task.storeState(cur_task, .WAITING_PTY);
            const mask = if (reason == .pty_master_read)
                pty.pollMasterMask(entry.node_idx)
            else
                pty.pollSlaveMask(entry.node_idx);
            if ((mask & (linux.EPOLLIN | linux.EPOLLHUP | linux.EPOLLERR)) != 0 or signal.hasDeliverableSignal(cur_task)) {
                task.storeState(cur_task, .RUNNING);
                if (signal.hasDeliverableSignal(cur_task)) return .{ .ret = errno_mod.toReturn(.EINTR) };
                return .retry;
            }
            return .block;
        },
        else => return .{ .ret = errno_mod.toReturn(.EAGAIN) },
    }
}

fn blockForWaitReason(cur_task: *task.Task, entry: *const vfs.FdEntry, reason: ops.WaitReason, allow_block: bool) linux.SyscallOutcome {
    return switch (prepareBlockForWaitReason(cur_task, entry, reason, allow_block)) {
        .block => .block,
        .retry => blk: {
            task.storeState(cur_task, .READY);
            break :blk .block;
        },
        .ret => |r| .{ .ret = r },
    };
}

fn blkdevBufferedRead(entry: *vfs.FdEntry, fops: *const ops.FileOps, buf_ptr: usize, count: usize, pos_override: ?usize) linux.SyscallOutcome {
    const cap_chunk = @min(count, 65536);
    const stage = dma.allocCoherent(cap_chunk) orelse return .{ .ret = errno_mod.toReturn(.ENOMEM) };
    defer dma.freeCoherent(stage);
    const kbuf = stage.slice();

    var total: usize = 0;
    while (total < count) {
        const chunk = @min(count - total, cap_chunk);
        const st = if (pos_override) |p| blk: {
            const cur_off = std.math.add(usize, p, total) catch break :blk ops.IoStatus{ .eof = {} };
            break :blk fops.pread(entry, kbuf[0..chunk], cur_off);
        } else fops.read(entry, kbuf[0..chunk], true);

        switch (st) {
            .bytes => |n| {
                if (n == 0) break;
                uaccess.copyToUser(buf_ptr + total, kbuf[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                total += n;
                if (n < chunk) break;
            },
            .eof => break,
            .err => |e| return .{ .ret = errno_mod.toReturn(e) },
            .would_block => return .{ .ret = errno_mod.toReturn(.EAGAIN) },
            .broken_pipe => return .{ .ret = errno_mod.toReturn(.EPIPE) },
        }
    }
    return .{ .ret = @intCast(total) };
}

fn blkdevBufferedWrite(entry: *vfs.FdEntry, fops: *const ops.FileOps, buf_ptr: usize, count: usize) linux.SyscallOutcome {
    const cap_chunk = @min(count, 65536);
    const stage = dma.allocCoherent(cap_chunk) orelse return .{ .ret = errno_mod.toReturn(.ENOMEM) };
    defer dma.freeCoherent(stage);
    const kbuf = stage.slice();

    var total: usize = 0;
    while (total < count) {
        const chunk = @min(count - total, cap_chunk);
        uaccess.copyFromUser(kbuf[0..chunk], buf_ptr + total) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        switch (fops.write(entry, kbuf[0..chunk], true)) {
            .bytes => |n| {
                if (n == 0) break;
                total += n;
                if (n < chunk) break;
            },
            .eof => break,
            .err => |e| return .{ .ret = errno_mod.toReturn(e) },
            .would_block => return .{ .ret = errno_mod.toReturn(.EAGAIN) },
            .broken_pipe => return .{ .ret = errno_mod.toReturn(.EPIPE) },
        }
    }
    return .{ .ret = @intCast(total) };
}

pub noinline fn readFdToUser(fd: usize, buf_ptr: usize, count: usize, allow_block: bool) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    const entry = &cur_task.fd_table[fd];
    const is_event_kind = (entry.kind == .EVENTFD or entry.kind == .TIMERFD or entry.kind == .SIGNALFD);
    if (count == 0 and !is_event_kind) return .{ .ret = 0 };
    if (count > 0 and !uaccess.validateUserWrite(buf_ptr, count)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const fops = resolveOps(entry);
    if (entry.kind == .BLKDEV and count > 4096) {
        return blkdevBufferedRead(entry, fops, buf_ptr, count, null);
    }
    var kchunk: [4096]u8 = undefined;

    if (is_event_kind) {
        const chunk = @min(count, kchunk.len);
        while (true) {
            switch (fops.read(entry, kchunk[0..chunk], allow_block)) {
                .bytes => |n| {
                    if (n > 0) {
                        uaccess.copyToUser(buf_ptr, kchunk[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                    }
                    return .{ .ret = @intCast(n) };
                },
                .eof => return .{ .ret = 0 },
                .would_block => |reason| switch (prepareBlockForWaitReason(cur_task, entry, reason, allow_block)) {
                    .retry => continue,
                    .block => return .block,
                    .ret => |r| return .{ .ret = r },
                },
                .err => |e| return .{ .ret = errno_mod.toReturn(e) },
                .broken_pipe => return .{ .ret = errno_mod.toReturn(.EPIPE) },
            }
        }
    }

    const single_shot = (entry.kind == .CONSOLE_IN or entry.kind == .PIPE_READ or entry.kind == .SOCKET or
        entry.kind == .PTY_MASTER or entry.kind == .PTY_SLAVE);

    var empty_stage: [0]u8 = .{};
    var io_ctx = FdStreamCtx{
        .entry = entry,
        .fops = fops,
        .allow_block = allow_block,
    };
    var reader = stream.ByteReader.init(&empty_stage, &io_ctx, fdStreamReadFn);

    var total: usize = 0;
    while (total < count) {
        const chunk = @min(count - total, kchunk.len);
        const n = reader.readSlice(kchunk[0..chunk]) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ShortWrite => return .{ .ret = errno_mod.toReturn(.EIO) },
            else => |e| return .{ .ret = errno_mod.toReturn(e) },
        };
        if (n == 0) {
            if (total == 0) {
                if (io_ctx.blocked_reason) |reason| {
                    io_ctx.blocked_reason = null;
                    switch (prepareBlockForWaitReason(cur_task, entry, reason, allow_block)) {
                        .retry => continue,
                        .block => return .block,
                        .ret => |r| return .{ .ret = r },
                    }
                }
            }
            break;
        }
        uaccess.copyToUser(buf_ptr + total, kchunk[0..n]) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        total += n;
        if (single_shot or n < chunk) break;
    }
    return .{ .ret = @intCast(total) };
}

pub noinline fn writeUserToFd(fd: usize, buf_ptr: usize, count: usize, allow_block: bool) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    const entry = &cur_task.fd_table[fd];
    const is_event_kind = (entry.kind == .EVENTFD or entry.kind == .TIMERFD or entry.kind == .SIGNALFD);
    if (count == 0 and !is_event_kind) return .{ .ret = 0 };
    if (count > 0 and !uaccess.validateUserRead(buf_ptr, count)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const fops = resolveOps(entry);
    if (entry.kind == .BLKDEV and count > 4096) {
        return blkdevBufferedWrite(entry, fops, buf_ptr, count);
    }
    var kbuf: [4096]u8 = undefined;

    if (entry.kind == .PIPE_WRITE or entry.kind == .SOCKET or is_event_kind or
        entry.kind == .PTY_MASTER or entry.kind == .PTY_SLAVE)
    {
        const chunk = @min(count, kbuf.len);
        if (chunk > 0) {
            uaccess.copyFromUser(kbuf[0..chunk], buf_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
        }
        while (true) {
            switch (fops.write(entry, kbuf[0..chunk], allow_block)) {
                .bytes => |n| return .{ .ret = @intCast(n) },
                .eof => return .{ .ret = 0 },
                .broken_pipe => return .{ .ret = errno_mod.toReturn(.EPIPE) },
                .would_block => |reason| switch (prepareBlockForWaitReason(cur_task, entry, reason, allow_block)) {
                    .retry => continue,
                    .block => return .block,
                    .ret => |r| return .{ .ret = r },
                },
                .err => |e| return .{ .ret = errno_mod.toReturn(e) },
            }
        }
    }

    var stage_buf: [4096]u8 = undefined;
    var io_ctx = FdStreamCtx{
        .entry = entry,
        .fops = fops,
        .allow_block = allow_block,
    };
    var writer = stream.ByteWriter.init(&stage_buf, &io_ctx, fdStreamWriteFn);

    var off: usize = 0;
    while (off < count) {
        const chunk = @min(count - off, kbuf.len);
        uaccess.copyFromUser(kbuf[0..chunk], buf_ptr + off) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        writer.writeAll(kbuf[0..chunk]) catch |err| switch (err) {
            error.ShortWrite, error.EndOfStream => {
                if (io_ctx.blocked_reason) |reason| {
                    if (io_ctx.bytes_written > 0) return .{ .ret = @intCast(io_ctx.bytes_written) };
                    return blockForWaitReason(cur_task, entry, reason, allow_block);
                }
                return .{ .ret = errno_mod.toReturn(.EIO) };
            },
            else => |e| return .{ .ret = errno_mod.toReturn(e) },
        };
        off += chunk;
    }
    writer.flush() catch |err| switch (err) {
        error.ShortWrite, error.EndOfStream => {
            if (io_ctx.blocked_reason) |reason| {
                if (io_ctx.bytes_written > 0) return .{ .ret = @intCast(io_ctx.bytes_written) };
                return blockForWaitReason(cur_task, entry, reason, allow_block);
            }
            return .{ .ret = errno_mod.toReturn(.EIO) };
        },
        else => |e| return .{ .ret = errno_mod.toReturn(e) },
    };
    return .{ .ret = @intCast(io_ctx.bytes_written) };
}

pub noinline fn handlePread64(fd: usize, buf_ptr: usize, count: usize, pos: usize) isize {
    if (count == 0) return 0;
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (!uaccess.validateUserWrite(buf_ptr, count)) {
        return errno_mod.toReturn(.EFAULT);
    }
    const entry = &cur_task.fd_table[fd];
    const fops = resolveOps(entry);
    if (entry.kind == .BLKDEV and count > 4096) {
        return blkdevBufferedRead(entry, fops, buf_ptr, count, pos).ret;
    }

    var kbuf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < count) {
        const chunk = @min(count - total, kbuf.len);
        const cur_off = std.math.add(usize, pos, total) catch break;
        switch (fops.pread(entry, kbuf[0..chunk], cur_off)) {
            .bytes => |n| {
                if (n == 0) break;
                uaccess.copyToUser(buf_ptr + total, kbuf[0..n]) catch return errno_mod.toReturn(.EFAULT);
                total += n;
                if (n < chunk) break;
            },
            .eof => break,
            .err => |e| return errno_mod.toReturn(e),
            .would_block => return errno_mod.toReturn(.EAGAIN),
            .broken_pipe => return errno_mod.toReturn(.EPIPE),
        }
    }
    return @intCast(total);
}

fn readvImpl(fd: usize, iov_ptr: usize, iov_cnt: usize, allow_block: bool) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (iov_cnt > 1024) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const iov_bytes = std.math.mul(usize, iov_cnt, @sizeOf(linux.LinuxIovec)) catch return .{ .ret = errno_mod.toReturn(.EINVAL) };
    if (iov_bytes > 0 and !uaccess.validateUserRead(iov_ptr, iov_bytes)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }
    var total: usize = 0;
    var i: usize = 0;
    while (i < iov_cnt) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, iov_ptr + i * @sizeOf(linux.LinuxIovec)) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        if (iov.iov_len == 0) continue;
        if (!uaccess.validateUserWrite(iov.iov_base, iov.iov_len)) {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
        const out = readFdToUser(fd, iov.iov_base, iov.iov_len, allow_block and (total == 0));
        switch (out) {
            .block => {
                if (total == 0) return .block;
                break;
            },
            .switch_frame => |sf| return .{ .switch_frame = sf },
            .ret => |r| {
                if (r < 0) {
                    if (total > 0 and (r == errno_mod.toReturn(.EAGAIN) or r == errno_mod.toReturn(.EINTR))) break;
                    return .{ .ret = r };
                }
                total += @intCast(r);
                if (r < iov.iov_len) break;
            },
        }
    }
    return .{ .ret = @intCast(total) };
}

fn writevImpl(fd: usize, iov_ptr: usize, iov_cnt: usize, allow_block: bool) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (iov_cnt > 1024) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const iov_bytes = std.math.mul(usize, iov_cnt, @sizeOf(linux.LinuxIovec)) catch return .{ .ret = errno_mod.toReturn(.EINVAL) };
    if (iov_bytes > 0 and !uaccess.validateUserRead(iov_ptr, iov_bytes)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }
    var total: usize = 0;
    var i: usize = 0;
    while (i < iov_cnt) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, iov_ptr + i * @sizeOf(linux.LinuxIovec)) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        if (iov.iov_len == 0) continue;
        if (!uaccess.validateUserRead(iov.iov_base, iov.iov_len)) {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        }
        const out = writeUserToFd(fd, iov.iov_base, iov.iov_len, allow_block and (total == 0));
        switch (out) {
            .block => {
                if (total == 0) return .block;
                break;
            },
            .switch_frame => |sf| return .{ .switch_frame = sf },
            .ret => |w| {
                if (w < 0) {
                    if (total > 0 and (w == errno_mod.toReturn(.EAGAIN) or w == errno_mod.toReturn(.EINTR))) break;
                    return .{ .ret = w };
                }
                total += @intCast(w);
                if (w < iov.iov_len) break;
            },
        }
    }
    return .{ .ret = @intCast(total) };
}

pub noinline fn handleReadv(fd: usize, iov_ptr: usize, iov_cnt: usize) isize {
    return readvImpl(fd, iov_ptr, iov_cnt, false).ret;
}

pub noinline fn handleWritev(fd: usize, iov_ptr: usize, iov_cnt: usize) isize {
    return writevImpl(fd, iov_ptr, iov_cnt, false).ret;
}

pub noinline fn handlePwrite64(fd: usize, buf_ptr: usize, count: usize, pos: usize) isize {
    if (@as(isize, @bitCast(pos)) < 0) return errno_mod.toReturn(.EINVAL);
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    if ((entry.flags & 0x03) == vfs.O_RDONLY) {
        return errno_mod.toReturn(.EBADF);
    }
    if (count == 0) return 0;
    if (!uaccess.validateUserRead(buf_ptr, count)) {
        return errno_mod.toReturn(.EFAULT);
    }

    var kbuf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < count) {
        const chunk = @min(count - total, kbuf.len);
        const cur_off = std.math.add(usize, pos, total) catch return errno_mod.toReturn(.EINVAL);
        uaccess.copyFromUser(kbuf[0..chunk], buf_ptr + total) catch return errno_mod.toReturn(.EFAULT);

        const written: usize = switch (entry.kind) {
            .EXT2_FILE => ext2.pwriteInode(@intCast(entry.node_idx), kbuf[0..chunk], cur_off) catch |err| {
                return errno_mod.toReturn(err);
            },
            .VIRTIOFS_FILE => virtiofs.pwriteHandle(entry.node_idx, kbuf[0..chunk], cur_off) catch |err| {
                return errno_mod.toReturn(err);
            },
            .VFS_FILE => vfs.writeNode(entry.node_idx, cur_off, kbuf[0..chunk]) catch |err| {
                return errno_mod.toReturn(err);
            },
            .BLKDEV => blk: {
                const w = virtio_blk.writeBytes(cur_off, kbuf[0..chunk]);
                if (w == 0) return if (total > 0) @intCast(total) else errno_mod.toReturn(.EIO);
                break :blk w;
            },
            else => return errno_mod.toReturn(.ESPIPE),
        };
        total += written;
        if (written < chunk) break;
    }
    return @intCast(total);
}

noinline fn handleTruncate(path_ptr: usize, length_raw: usize) isize {
    const length: i64 = @bitCast(length_raw);
    if (length < 0) return errno_mod.toReturn(.EINVAL);
    var raw_path: [256]u8 = undefined;
    const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
    if (path_str.len == 0) return errno_mod.toReturn(.ENOENT);

    const tgt = resolveUserTarget(vfs.AT_FDCWD, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            ext2.truncatePath(et.start_ino, et.rel(), @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .virtiofs => |vt| {
            virtiofs.truncatePath(vt.start_nodeid, vt.rel(), @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .rootfs => |rt| {
            if (rt.read_only) return errno_mod.toReturn(.EROFS);
            const idx = resolveRootfsNode(rt.absNorm(), true) catch |err| return errno_mod.toReturn(err);
            vfs.truncateNodeTo(idx, @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
    }
}

noinline fn handleFtruncate(fd: usize, length_raw: usize) isize {
    const length: i64 = @bitCast(length_raw);
    if (length < 0) return errno_mod.toReturn(.EINVAL);
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    if ((entry.flags & 0x03) == vfs.O_RDONLY) {
        return errno_mod.toReturn(.EINVAL);
    }
    switch (entry.kind) {
        .EXT2_FILE => {
            ext2.ftruncateInode(@intCast(entry.node_idx), @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .VIRTIOFS_FILE => {
            virtiofs.ftruncateHandle(entry.node_idx, @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .VFS_FILE => {
            vfs.truncateNodeTo(entry.node_idx, @intCast(length)) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        else => return errno_mod.toReturn(.EINVAL),
    }
}

noinline fn handleSymlinkat(target_ptr: usize, newdirfd: isize, linkpath_ptr: usize) isize {
    var target_buf: [256]u8 = undefined;
    const target_str = uaccess.copyCString(target_ptr, &target_buf) catch |err| return errno_mod.toReturn(err);
    if (target_str.len == 0) return errno_mod.toReturn(.ENOENT);

    var link_buf: [256]u8 = undefined;
    const link_str = uaccess.copyCString(linkpath_ptr, &link_buf) catch |err| return errno_mod.toReturn(err);
    if (link_str.len == 0) return errno_mod.toReturn(.ENOENT);

    const tgt = resolveUserTarget(newdirfd, link_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            ext2.symlinkFromDir(et.start_ino, target_str, et.rel()) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .virtiofs => |vt| {
            virtiofs.symlinkFromDir(vt.start_nodeid, target_str, vt.rel()) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .rootfs => |rt| {
            if (rt.read_only) return errno_mod.toReturn(.EROFS);
            _ = vfs.createSymlinkNode(rt.absNorm(), target_str) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
    }
}

noinline fn handleRenameat2(
    olddirfd: isize,
    oldpath_ptr: usize,
    newdirfd: isize,
    newpath_ptr: usize,
    flags: u32,
) isize {
    if ((flags & ~linux.RENAME_NOREPLACE) != 0) return errno_mod.toReturn(.EINVAL);

    var old_buf: [256]u8 = undefined;
    const old_str = uaccess.copyCString(oldpath_ptr, &old_buf) catch |err| return errno_mod.toReturn(err);
    if (old_str.len == 0) return errno_mod.toReturn(.ENOENT);

    var new_buf: [256]u8 = undefined;
    const new_str = uaccess.copyCString(newpath_ptr, &new_buf) catch |err| return errno_mod.toReturn(err);
    if (new_str.len == 0) return errno_mod.toReturn(.ENOENT);

    const old_tgt = resolveUserTarget(olddirfd, old_str) catch |err| return errno_mod.toReturn(err);
    const new_tgt = resolveUserTarget(newdirfd, new_str) catch |err| return errno_mod.toReturn(err);

    switch (old_tgt) {
        .ext2 => |o| switch (new_tgt) {
            .ext2 => |n| {
                ext2.renameBetween(o.start_ino, o.rel(), n.start_ino, n.rel(), flags) catch |err| {
                    return errno_mod.toReturn(err);
                };
                return 0;
            },
            .virtiofs, .rootfs => return errno_mod.toReturn(.EXDEV),
        },
        .virtiofs => |o| switch (new_tgt) {
            .virtiofs => |n| {
                virtiofs.renameBetween(o.start_nodeid, o.rel(), n.start_nodeid, n.rel(), flags) catch |err| {
                    return errno_mod.toReturn(err);
                };
                return 0;
            },
            .ext2, .rootfs => return errno_mod.toReturn(.EXDEV),
        },
        .rootfs => |o| switch (new_tgt) {
            .rootfs => |n| {
                if (o.read_only or n.read_only) return errno_mod.toReturn(.EROFS);
                vfs.renameNode(o.absNorm(), n.absNorm(), (flags & linux.RENAME_NOREPLACE) != 0) catch |err| {
                    return errno_mod.toReturn(err);
                };
                return 0;
            },
            .ext2, .virtiofs => return errno_mod.toReturn(.EXDEV),
        },
    }
}

noinline fn handleOpenat(dirfd: isize, path_str: []const u8, flags: u32, mode: u32) isize {
    const cur_task = task.currentTask();
    if (path_str.len == 0) return errno_mod.toReturn(.ENOENT);

    const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            const res = ext2.openFromDir(et.start_ino, et.rel(), flags, mode) catch |err| {
                return errno_mod.toReturn(err);
            };
            const fd = vfs.allocFd(&cur_task.fd_table, 0) orelse {
                var tmp_entry = vfs.FdEntry{ .kind = .EXT2_FILE, .node_idx = res.ino, .ops = &ext2.EXT2_FILE_OPS };
                _ = ext2.EXT2_FILE_OPS.close(&tmp_entry);
                return errno_mod.toReturn(.EMFILE);
            };
            cur_task.fd_table[fd] = .{
                .kind = .EXT2_FILE,
                .node_idx = res.ino,
                .offset = 0,
                .flags = flags,
                .cloexec = (flags & vfs.O_CLOEXEC) != 0,
                .ops = &ext2.EXT2_FILE_OPS,
            };
            return @intCast(fd);
        },
        .virtiofs => |vt| {
            const res = virtiofs.openFromDir(vt.start_nodeid, vt.rel(), flags, mode) catch |err| {
                return errno_mod.toReturn(err);
            };
            const fd = vfs.allocFd(&cur_task.fd_table, 0) orelse {
                var tmp_entry = vfs.FdEntry{
                    .kind = .VIRTIOFS_FILE,
                    .node_idx = res.handle_idx,
                    .ops = &virtiofs.VIRTIOFS_FILE_OPS,
                };
                _ = virtiofs.VIRTIOFS_FILE_OPS.close(&tmp_entry);
                return errno_mod.toReturn(.EMFILE);
            };
            cur_task.fd_table[fd] = .{
                .kind = .VIRTIOFS_FILE,
                .node_idx = res.handle_idx,
                .offset = 0,
                .flags = flags,
                .cloexec = (flags & vfs.O_CLOEXEC) != 0,
                .ops = &virtiofs.VIRTIOFS_FILE_OPS,
            };
            return @intCast(fd);
        },
        .rootfs => |rt| {
            const resolved = rt.absNorm();
            if (std.mem.eql(u8, resolved, "proc/domain")) {
                procfs.refreshDomain();
            } else if (std.mem.eql(u8, resolved, "proc/uring")) {
                procfs.refreshUring();
            } else if (std.mem.eql(u8, resolved, "proc/unwind")) {
                procfs.refreshUnwind();
            } else if (std.mem.eql(u8, resolved, "proc/syscalls_cpu")) {
                procfs.refreshSyscallsCpu();
            } else if (std.mem.startsWith(u8, resolved, "proc")) {
                procfs.refreshDynamicNodes();
            } else if (std.mem.startsWith(u8, resolved, "sys")) {
                sysfs.refreshDynamic();
            }

            const creat = (flags & vfs.O_CREAT) != 0;
            const excl = (flags & vfs.O_EXCL) != 0;
            const trunc = (flags & vfs.O_TRUNC) != 0;
            const is_dir = (flags & vfs.O_DIRECTORY) != 0;
            if (rt.read_only and ((flags & 0x03) != 0 or creat or trunc)) {
                return errno_mod.toReturn(.EROFS);
            }

            var node_idx: ?usize = resolveRootfsNode(resolved, !(creat and excl)) catch |err| blk: {
                if (err == errno_mod.Errno.ENOENT) break :blk null;
                return errno_mod.toReturn(err);
            };

            if (node_idx == null) {
                if (creat) {
                    node_idx = vfs.createNode(resolved, vfs.S_IFREG | (mode & 0o777)) catch |err| {
                        return errno_mod.toReturn(err);
                    };
                } else {
                    return errno_mod.toReturn(.ENOENT);
                }
            } else {
                const target_node = vfs.getNode(node_idx.?);
                if (creat and excl) {
                    return errno_mod.toReturn(.EEXIST);
                }
                if (is_dir and !target_node.isDir()) {
                    return errno_mod.toReturn(.ENOTDIR);
                }
                if (target_node.isDir() and ((flags & 0x03) == vfs.O_WRONLY or (flags & 0x03) == vfs.O_RDWR)) {
                    return errno_mod.toReturn(.EISDIR);
                }
                if (trunc and !target_node.isDir()) {
                    vfs.truncateNode(node_idx.?);
                }
            }

            if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
                const cloexec = (flags & vfs.O_CLOEXEC) != 0;
                const target_node = vfs.getNode(node_idx.?);
                var kind: vfs.FdKind = .VFS_FILE;
                var fd_node_idx: usize = node_idx.?;
                var ops_ptr: *const ops.FileOps = &vfs.REG_FILE_OPS;
                if (target_node.isCharDev()) {
                    const n_path = target_node.name();
                    if (std.mem.eql(u8, n_path, "dev/ptmx")) {
                        const pty_idx = pty.allocMaster() catch |err| return errno_mod.toReturn(err);
                        var pts_buf: [32]u8 = undefined;
                        const pts_path = std.fmt.bufPrint(&pts_buf, "dev/pts/{d}", .{pty_idx}) catch {
                            pty.closeMaster(pty_idx);
                            return errno_mod.toReturn(.ENAMETOOLONG);
                        };
                        _ = vfs.registerNode(pts_path, vfs.S_IFCHR | 0o620, "");
                        kind = .PTY_MASTER;
                        fd_node_idx = pty_idx;
                        ops_ptr = &PTY_MASTER_OPS;
                    } else if (std.mem.startsWith(u8, n_path, "dev/pts/")) {
                        const pty_idx = std.fmt.parseInt(usize, n_path["dev/pts/".len..], 10) catch {
                            return errno_mod.toReturn(.ENOENT);
                        };
                        pty.openSlave(pty_idx) catch |err| return errno_mod.toReturn(err);
                        kind = .PTY_SLAVE;
                        fd_node_idx = pty_idx;
                        ops_ptr = &PTY_SLAVE_OPS;
                    } else if (std.mem.eql(u8, n_path, "dev/tty") and cur_task.ctty_pty_idx != null) {
                        const pty_idx = cur_task.ctty_pty_idx.?;
                        pty.retainSlave(pty_idx);
                        kind = .PTY_SLAVE;
                        fd_node_idx = pty_idx;
                        ops_ptr = &PTY_SLAVE_OPS;
                    } else if (std.mem.endsWith(u8, n_path, "tty") or std.mem.endsWith(u8, n_path, "console")) {
                        const acc_mode = flags & 0x03;
                        kind = if (acc_mode == vfs.O_WRONLY) .CONSOLE_OUT else .CONSOLE_IN;
                        ops_ptr = &CONSOLE_OPS;
                    } else if (std.mem.eql(u8, n_path, "dev/null")) {
                        ops_ptr = &vfs.DEV_NULL_OPS;
                    } else if (std.mem.eql(u8, n_path, "dev/zero")) {
                        ops_ptr = &vfs.DEV_ZERO_OPS;
                    } else if (std.mem.eql(u8, n_path, "dev/urandom") or std.mem.eql(u8, n_path, "dev/random")) {
                        ops_ptr = &DEV_URANDOM_OPS;
                    }
                } else if ((target_node.mode & vfs.S_IFMT) == vfs.S_IFBLK) {
                    kind = .BLKDEV;
                    ops_ptr = &BLKDEV_OPS;
                }
                cur_task.fd_table[fd] = .{
                    .kind = kind,
                    .node_idx = fd_node_idx,
                    .offset = 0,
                    .flags = flags,
                    .cloexec = cloexec,
                    .ops = ops_ptr,
                };
                return @intCast(fd);
            }
            return errno_mod.toReturn(.EMFILE);
        },
    }
}

noinline fn handleFstat(fd: usize, stat_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (!uaccess.validateUserWrite(stat_ptr, @sizeOf(linux.LinuxStat))) {
        return errno_mod.toReturn(.EFAULT);
    }
    const entry = &cur_task.fd_table[fd];
    var st = linux.LinuxStat{};
    resolveOps(entry).stat(entry, &st) catch |err| return errno_mod.toReturn(err);
    uaccess.writeStruct(linux.LinuxStat, stat_ptr, &st) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

fn statTarget(dirfd: isize, path_str: []const u8, flags: u32, st_out: *linux.LinuxStat) errno_mod.Errno!void {
    const cur_task = task.currentTask();
    if (path_str.len == 0) {
        if ((flags & linux.AT_EMPTY_PATH) != 0) {
            if (dirfd == vfs.AT_FDCWD) {
                const cwd_tgt = try resolveUserTarget(vfs.AT_FDCWD, ".");
                switch (cwd_tgt) {
                    .ext2 => |et| {
                        try ext2.statPath(et.start_ino, et.rel(), false, st_out);
                        return;
                    },
                    .virtiofs => |vt| {
                        try virtiofs.statPath(vt.start_nodeid, vt.rel(), false, st_out);
                        return;
                    },
                    .rootfs => |rt| {
                        const n_idx = try resolveRootfsNode(rt.absNorm(), true);
                        vfs.fillStat(n_idx, st_out);
                        return;
                    },
                }
            } else if (dirfd >= 0 and dirfd < vfs.MAX_OPEN_FILES) {
                const ufd: usize = @intCast(dirfd);
                const entry = &cur_task.fd_table[ufd];
                if (entry.kind == .UNUSED) return errno_mod.Errno.EBADF;
                try resolveOps(entry).stat(entry, st_out);
                return;
            } else {
                return errno_mod.Errno.EBADF;
            }
        }
        return errno_mod.Errno.ENOENT;
    }

    const nofollow = (flags & linux.AT_SYMLINK_NOFOLLOW) != 0;
    const tgt = try resolveUserTarget(dirfd, path_str);
    switch (tgt) {
        .ext2 => |et| {
            try ext2.statPath(et.start_ino, et.rel(), nofollow, st_out);
        },
        .virtiofs => |vt| {
            try virtiofs.statPath(vt.start_nodeid, vt.rel(), nofollow, st_out);
        },
        .rootfs => |rt| {
            const resolved = rt.absNorm();
            if (std.mem.eql(u8, resolved, "proc/domain")) {
                procfs.refreshDomain();
            } else if (std.mem.eql(u8, resolved, "proc/uring")) {
                procfs.refreshUring();
            } else if (std.mem.eql(u8, resolved, "proc/unwind")) {
                procfs.refreshUnwind();
            } else if (std.mem.eql(u8, resolved, "proc/syscalls_cpu")) {
                procfs.refreshSyscallsCpu();
            } else if (std.mem.startsWith(u8, resolved, "proc")) {
                procfs.refreshDynamicNodes();
            } else if (std.mem.startsWith(u8, resolved, "sys")) {
                sysfs.refreshDynamic();
            }
            const n_idx = try resolveRootfsNode(resolved, !nofollow);
            vfs.fillStat(n_idx, st_out);
        },
    }
}

noinline fn handleStatPath(dirfd: isize, path_str: []const u8, stat_ptr: usize, flags: u32) isize {
    if (!uaccess.validateUserWrite(stat_ptr, @sizeOf(linux.LinuxStat))) {
        return errno_mod.toReturn(.EFAULT);
    }
    var st = linux.LinuxStat{};
    statTarget(dirfd, path_str, flags, &st) catch |err| return errno_mod.toReturn(err);
    uaccess.writeStruct(linux.LinuxStat, stat_ptr, &st) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleStatx(dirfd: isize, path_ptr: usize, flags: u32, _: u32, statx_ptr: usize) isize {
    if (!uaccess.validateUserWrite(statx_ptr, @sizeOf(linux.LinuxStatx))) {
        return errno_mod.toReturn(.EFAULT);
    }
    var raw_path: [256]u8 = undefined;
    const path_str: []const u8 = if (path_ptr == 0)
        ""
    else
        uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);

    var st = linux.LinuxStat{};
    statTarget(dirfd, path_str, flags, &st) catch |err| return errno_mod.toReturn(err);

    const raw_rdev: u32 = @truncate(st.st_rdev);
    const raw_dev: u32 = @truncate(st.st_dev);
    const sx = linux.LinuxStatx{
        .stx_mask = linux.STATX_BASIC_STATS,
        .stx_blksize = @truncate(@as(u64, @intCast(st.st_blksize))),
        .stx_nlink = @truncate(st.st_nlink),
        .stx_uid = st.st_uid,
        .stx_gid = st.st_gid,
        .stx_mode = @truncate(st.st_mode),
        .stx_ino = st.st_ino,
        .stx_size = @intCast(st.st_size),
        .stx_blocks = @intCast(st.st_blocks),
        .stx_atime = .{ .tv_sec = st.st_atime, .tv_nsec = @truncate(@as(u64, @intCast(st.st_atime_nsec))) },
        .stx_btime = .{ .tv_sec = st.st_ctime, .tv_nsec = @truncate(@as(u64, @intCast(st.st_ctime_nsec))) },
        .stx_ctime = .{ .tv_sec = st.st_ctime, .tv_nsec = @truncate(@as(u64, @intCast(st.st_ctime_nsec))) },
        .stx_mtime = .{ .tv_sec = st.st_mtime, .tv_nsec = @truncate(@as(u64, @intCast(st.st_mtime_nsec))) },
        .stx_rdev_major = (raw_rdev >> 8) & 0xfff,
        .stx_rdev_minor = raw_rdev & 0xff,
        .stx_dev_major = (raw_dev >> 8) & 0xfff,
        .stx_dev_minor = raw_dev & 0xff,
    };
    uaccess.writeStruct(linux.LinuxStatx, statx_ptr, &sx) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleFchdir(fd: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    switch (entry.kind) {
        .VFS_FILE => {
            const node = vfs.getNode(entry.node_idx);
            if (!node.isDir()) return errno_mod.toReturn(.ENOTDIR);
            const final_norm = node.name();
            const rp = cur_task.rootPrefix();
            const virt_norm: []const u8 = if (rp.len > 0) blk: {
                if (std.mem.eql(u8, final_norm, rp)) break :blk "";
                if (final_norm.len > rp.len and std.mem.startsWith(u8, final_norm, rp) and final_norm[rp.len] == '/') {
                    break :blk final_norm[rp.len + 1 ..];
                }
                break :blk final_norm;
            } else final_norm;
            cur_task.cwd_buf[0] = '/';
            if (virt_norm.len == 0) {
                cur_task.cwd_len = 1;
            } else {
                const n = @min(virt_norm.len, cur_task.cwd_buf.len - 2);
                @memcpy(cur_task.cwd_buf[1 .. 1 + n], virt_norm[0..n]);
                cur_task.cwd_len = 1 + n;
            }
            return 0;
        },
        .EXT2_FILE => {
            if (!ext2.isDirInode(@intCast(entry.node_idx))) return errno_mod.toReturn(.ENOTDIR);
            return 0;
        },
        .VIRTIOFS_FILE => {
            if (!virtiofs.isDirHandle(entry.node_idx)) return errno_mod.toReturn(.ENOTDIR);
            return 0;
        },
        else => return errno_mod.toReturn(.ENOTDIR),
    }
}

noinline fn handleChmod(num: u64, frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    if (num == linux.SYS_FCHMOD) {
        const fd = frame.rdi;
        const mode: u32 = @truncate(frame.rsi);
        if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
            return errno_mod.toReturn(.EBADF);
        }
        const entry = &cur_task.fd_table[fd];
        if (entry.kind == .VFS_FILE) {
            vfs.chmodNode(entry.node_idx, mode);
        }
        return 0;
    }

    const dirfd: isize = if (num == linux.SYS_FCHMODAT) @bitCast(frame.rdi) else vfs.AT_FDCWD;
    const path_ptr = if (num == linux.SYS_FCHMODAT) frame.rsi else frame.rdi;
    const mode: u32 = @truncate(if (num == linux.SYS_FCHMODAT) frame.rdx else frame.rsi);
    const flags: u32 = if (num == linux.SYS_FCHMODAT) @truncate(frame.r10) else 0;
    const follow = (flags & linux.AT_SYMLINK_NOFOLLOW) == 0;

    var raw_path: [256]u8 = undefined;
    const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
    const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            var st_tmp = linux.LinuxStat{};
            ext2.statPath(et.start_ino, et.rel(), !follow, &st_tmp) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .virtiofs => |vt| {
            var st_tmp = linux.LinuxStat{};
            virtiofs.statPath(vt.start_nodeid, vt.rel(), !follow, &st_tmp) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .rootfs => |rt| {
            if (rt.read_only) return errno_mod.toReturn(.EROFS);
            const n_idx = resolveRootfsNode(rt.absNorm(), follow) catch |err| return errno_mod.toReturn(err);
            vfs.chmodNode(n_idx, mode);
            return 0;
        },
    }
}

noinline fn handleChown(num: u64, frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    if (num == linux.SYS_FCHOWN) {
        const fd = frame.rdi;
        if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
            return errno_mod.toReturn(.EBADF);
        }
        return 0;
    }

    const dirfd: isize = if (num == linux.SYS_FCHOWNAT) @bitCast(frame.rdi) else vfs.AT_FDCWD;
    const path_ptr = if (num == linux.SYS_FCHOWNAT) frame.rsi else frame.rdi;
    const nofollow = (num == linux.SYS_LCHOWN) or
        (num == linux.SYS_FCHOWNAT and (frame.r8 & linux.AT_SYMLINK_NOFOLLOW) != 0);

    var raw_path: [256]u8 = undefined;
    const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
    const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            var st_tmp = linux.LinuxStat{};
            ext2.statPath(et.start_ino, et.rel(), nofollow, &st_tmp) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .virtiofs => |vt| {
            var st_tmp = linux.LinuxStat{};
            virtiofs.statPath(vt.start_nodeid, vt.rel(), nofollow, &st_tmp) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .rootfs => |rt| {
            if (rt.read_only) return errno_mod.toReturn(.EROFS);
            _ = resolveRootfsNode(rt.absNorm(), !nofollow) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
    }
}

noinline fn handleStatfs(num: u64, frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const buf_ptr = frame.rsi;
    if (!uaccess.validateUserWrite(buf_ptr, @sizeOf(linux.LinuxStatfs))) {
        return errno_mod.toReturn(.EFAULT);
    }

    var is_ext2 = false;
    if (num == linux.SYS_FSTATFS) {
        const fd = frame.rdi;
        if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
            return errno_mod.toReturn(.EBADF);
        }
        is_ext2 = (cur_task.fd_table[fd].kind == .EXT2_FILE);
    } else {
        var raw_path: [256]u8 = undefined;
        const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
        const tgt = resolveUserTarget(vfs.AT_FDCWD, path_str) catch |err| return errno_mod.toReturn(err);
        switch (tgt) {
            .ext2 => |et| {
                var st_tmp = linux.LinuxStat{};
                ext2.statPath(et.start_ino, et.rel(), false, &st_tmp) catch |err| return errno_mod.toReturn(err);
                is_ext2 = true;
            },
            .virtiofs => |vt| {
                var st_tmp = linux.LinuxStat{};
                virtiofs.statPath(vt.start_nodeid, vt.rel(), false, &st_tmp) catch |err| return errno_mod.toReturn(err);
            },
            .rootfs => |rt| {
                _ = resolveRootfsNode(rt.absNorm(), true) catch |err| return errno_mod.toReturn(err);
            },
        }
    }

    const tot = pmm.getTotalPageCount();
    const free_p = pmm.getFreePageCount();
    const used_nodes = vfs.nodeCount();
    const stfs = linux.LinuxStatfs{
        .f_type = if (is_ext2) linux.EXT2_SUPER_MAGIC else linux.TMPFS_MAGIC,
        .f_bsize = 4096,
        .f_blocks = tot,
        .f_bfree = free_p,
        .f_bavail = free_p,
        .f_files = 65536,
        .f_ffree = if (used_nodes < 65536) (65536 - used_nodes) else 0,
        .f_namelen = 255,
        .f_frsize = 4096,
    };
    uaccess.writeStruct(linux.LinuxStatfs, buf_ptr, &stfs) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleLseek(fd: usize, offset: i64, whence: u32) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    const new_off = resolveOps(entry).lseek(entry, offset, whence) catch |err| {
        return errno_mod.toReturn(err);
    };
    return @intCast(new_off);
}

noinline fn handleMount(source_ptr: usize, target_ptr: usize, fstype_ptr: usize, mountflags: usize) isize {
    const cur_task = task.currentTask();
    if (!sec_domain.hasCap(cur_task.cred, sec_domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EPERM);
    }

    var source_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const source_str: []const u8 = if (source_ptr == 0)
        ""
    else
        uaccess.copyCString(source_ptr, &source_buf) catch |err| return errno_mod.toReturn(err);

    var target_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_str = uaccess.copyCString(target_ptr, &target_buf) catch |err| return errno_mod.toReturn(err);
    if (target_str.len == 0) return errno_mod.toReturn(.ENOENT);

    var fstype_buf: [64]u8 = undefined;
    const fstype_str: []const u8 = if (fstype_ptr == 0)
        ""
    else
        uaccess.copyCString(fstype_ptr, &fstype_buf) catch |err| return errno_mod.toReturn(err);

    const is_bind = (mountflags & linux.MS_BIND) != 0;
    const is_tmpfs = std.mem.eql(u8, fstype_str, "tmpfs");
    const is_tarfs = std.mem.eql(u8, fstype_str, "tarfs");
    const is_ext2 = std.mem.eql(u8, fstype_str, "ext2");
    const is_virtiofs = std.mem.eql(u8, fstype_str, "virtiofs");

    var raw_target_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_virt = vfs.resolveTaskPath(cur_task.cwd(), target_str, &raw_target_buf);
    var chroot_target_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_canonical = sec_ns.applyChrootPrefix(cur_task.rootPrefix(), target_virt, &chroot_target_buf);
    if (target_canonical.len == 0) return errno_mod.toReturn(.EINVAL);

    const target_idx = vfs.lookupExact(target_canonical) orelse return errno_mod.toReturn(.ENOENT);
    const node = vfs.getNode(target_idx);
    if (!node.isDir()) {
        return errno_mod.toReturn(.ENOTDIR);
    }

    if (is_bind or is_tmpfs) {
        const ro = (mountflags & linux.MS_RDONLY) != 0;
        var backing_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        var backing_str: []const u8 = "";
        if (is_bind) {
            if (source_str.len == 0) return errno_mod.toReturn(.ENOENT);
            var raw_src_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
            const src_virt = vfs.resolveTaskPath(cur_task.cwd(), source_str, &raw_src_buf);
            backing_str = sec_ns.applyChrootPrefix(cur_task.rootPrefix(), src_virt, &backing_buf);
            const src_idx = vfs.lookupExact(backing_str) orelse return errno_mod.toReturn(.ENOENT);
            if (!vfs.getNode(src_idx).isDir()) return errno_mod.toReturn(.ENOTDIR);
        } else {
            if (vfs.lookupExact("tmp") == null) {
                _ = vfs.createNode("tmp", vfs.S_IFDIR | 0o777) catch |err| return errno_mod.toReturn(err);
            }
            const tid = next_tmpfs_id.fetchAdd(1, .monotonic);
            backing_str = std.fmt.bufPrint(&backing_buf, "tmp/.mntns_{d}_{d}", .{
                sec_ns.getMntNsId(cur_task.mnt_ns_idx),
                tid,
            }) catch return errno_mod.toReturn(.ENAMETOOLONG);
            _ = vfs.createNode(backing_str, vfs.S_IFDIR | 0o777) catch |err| return errno_mod.toReturn(err);
        }
        sec_ns.addPrivateMount(cur_task.mnt_ns_idx, target_canonical, backing_str, ro) catch |err| {
            return errno_mod.toReturn(err);
        };
        return 0;
    }

    if (!is_tarfs and !is_ext2 and !is_virtiofs) {
        return errno_mod.toReturn(.ENODEV);
    }

    if (is_virtiofs) {
        if (virtiofs.isMounted()) return errno_mod.toReturn(.EBUSY);
        if ((tarfs.isMounted() and std.mem.eql(u8, target_canonical, tarfs.mountPrefix())) or
            (ext2.isMounted() and std.mem.eql(u8, target_canonical, ext2.mountPrefix())))
        {
            return errno_mod.toReturn(.EBUSY);
        }
        virtiofs.mountHost(source_str, target_canonical) catch |err| return errno_mod.toReturn(err);
        procfs.refreshDynamicNodes();
    } else {
        if (tarfs.isMounted() or ext2.isMounted()) {
            return errno_mod.toReturn(.EBUSY);
        }
        if (virtiofs.isMounted() and std.mem.eql(u8, target_canonical, virtiofs.mountPrefix())) {
            return errno_mod.toReturn(.EBUSY);
        }
        if (is_tarfs) {
            _ = tarfs.mountFromDisk(target_canonical) catch |err| return errno_mod.toReturn(err);
        } else {
            ext2.mountFromDisk(target_canonical) catch |err| return errno_mod.toReturn(err);
            procfs.refreshDynamicNodes();
        }
    }
    procfs.refreshMounts();
    return 0;
}

noinline fn handleUmount2(target_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (!sec_domain.hasCap(cur_task.cred, sec_domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EPERM);
    }
    var target_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_str = uaccess.copyCString(target_ptr, &target_buf) catch |err| return errno_mod.toReturn(err);
    var raw_target_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_virt = vfs.resolveTaskPath(cur_task.cwd(), target_str, &raw_target_buf);
    var chroot_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const target_canonical = sec_ns.applyChrootPrefix(cur_task.rootPrefix(), target_virt, &chroot_buf);

    if (sec_ns.removePrivateMount(cur_task.mnt_ns_idx, target_canonical)) {
        return 0;
    }

    if (tarfs.isMounted() and std.mem.eql(u8, target_canonical, tarfs.mountPrefix())) {
        tarfs.syncToDisk() catch |err| return errno_mod.toReturn(err);
        vfs.mountTable().unmount(tarfs.mountPrefix()) catch {};
        vfs.unmountChildNodes(tarfs.mountPrefix());
        tarfs.setMounted(false);
        procfs.refreshMounts();
        return 0;
    }

    if (ext2.isMounted() and std.mem.eql(u8, target_canonical, ext2.mountPrefix())) {
        ext2.unmountDisk() catch |err| return errno_mod.toReturn(err);
        procfs.refreshMounts();
        procfs.refreshDynamicNodes();
        return 0;
    }

    if (virtiofs.isMounted() and std.mem.eql(u8, target_canonical, virtiofs.mountPrefix())) {
        virtiofs.unmountHost() catch |err| return errno_mod.toReturn(err);
        procfs.refreshMounts();
        procfs.refreshDynamicNodes();
        return 0;
    }

    return errno_mod.toReturn(.EINVAL);
}

noinline fn handleChroot(path_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (!sec_domain.hasCap(cur_task.cred, sec_domain.CAP_SYS_CHROOT)) {
        return errno_mod.toReturn(.EPERM);
    }
    var raw_path: [256]u8 = undefined;
    const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
    if (path_str.len == 0) return errno_mod.toReturn(.ENOENT);
    const tgt = resolveUserTarget(vfs.AT_FDCWD, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .rootfs => |rt| {
            const n_idx = resolveRootfsNode(rt.absNorm(), true) catch |err| return errno_mod.toReturn(err);
            const node = vfs.getNode(n_idx);
            if (!node.isDir()) return errno_mod.toReturn(.ENOTDIR);
            cur_task.setRootPrefix(rt.absNorm());
            cur_task.cwd_buf[0] = '/';
            cur_task.cwd_len = 1;
            return 0;
        },
        .ext2, .virtiofs => return errno_mod.toReturn(.EPERM),
    }
}

noinline fn handleUnlinkat(dirfd: isize, path_str: []const u8, flags: usize) isize {
    if (path_str.len == 0) return errno_mod.toReturn(.ENOENT);
    const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
    const remove_dir = (flags & vfs.AT_REMOVEDIR) != 0;
    switch (tgt) {
        .ext2 => |et| {
            ext2.unlinkFromDir(et.start_ino, et.rel(), remove_dir) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .virtiofs => |vt| {
            virtiofs.unlinkFromDir(vt.start_nodeid, vt.rel(), remove_dir) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
        .rootfs => |rt| {
            if (rt.read_only) return errno_mod.toReturn(.EROFS);
            vfs.unlinkNode(rt.absNorm(), remove_dir) catch |err| return errno_mod.toReturn(err);
            return 0;
        },
    }
}

noinline fn handleReadlinkat(dirfd: isize, path_ptr: usize, buf_ptr: usize, bufsiz: usize) isize {
    var path_buf: [256]u8 = undefined;
    const path_str = uaccess.copyCString(path_ptr, &path_buf) catch |err| {
        return errno_mod.toReturn(err);
    };
    if (bufsiz > 0 and !uaccess.validateUserWrite(buf_ptr, bufsiz)) {
        return errno_mod.toReturn(.EFAULT);
    }
    const cur_task = task.currentTask();
    if (std.mem.eql(u8, path_str, "/proc/self/exe")) {
        const exe = cur_task.exePath();
        const copy_len = @min(exe.len, bufsiz);
        if (copy_len > 0) {
            uaccess.copyToUser(buf_ptr, exe[0..copy_len]) catch return errno_mod.toReturn(.EFAULT);
        }
        return @intCast(copy_len);
    }

    const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
    switch (tgt) {
        .ext2 => |et| {
            var tmp: [256]u8 = undefined;
            const n = ext2.readlinkFromDir(et.start_ino, et.rel(), &tmp) catch |err| return errno_mod.toReturn(err);
            const copy_len = @min(n, bufsiz);
            if (copy_len > 0) {
                uaccess.copyToUser(buf_ptr, tmp[0..copy_len]) catch return errno_mod.toReturn(.EFAULT);
            }
            return @intCast(copy_len);
        },
        .virtiofs => |vt| {
            var tmp: [256]u8 = undefined;
            const n = virtiofs.readlinkFromDir(vt.start_nodeid, vt.rel(), &tmp) catch |err| return errno_mod.toReturn(err);
            const copy_len = @min(n, bufsiz);
            if (copy_len > 0) {
                uaccess.copyToUser(buf_ptr, tmp[0..copy_len]) catch return errno_mod.toReturn(.EFAULT);
            }
            return @intCast(copy_len);
        },
        .rootfs => |rt| {
            if (vfs.lookup(rt.absNorm())) |n_idx| {
                const node = vfs.getNode(n_idx);
                if ((node.mode & vfs.S_IFMT) == vfs.S_IFLNK) {
                    const target = node.slice();
                    const copy_len = @min(target.len, bufsiz);
                    if (copy_len > 0) {
                        uaccess.copyToUser(buf_ptr, target[0..copy_len]) catch return errno_mod.toReturn(.EFAULT);
                    }
                    return @intCast(copy_len);
                }
                return errno_mod.toReturn(.EINVAL);
            }
            return errno_mod.toReturn(.ENOENT);
        },
    }
}

noinline fn handleGetdents64(fd: usize, dirp_ptr: usize, count: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    if (entry.kind != .VFS_FILE and entry.kind != .EXT2_FILE and entry.kind != .VIRTIOFS_FILE) {
        return errno_mod.toReturn(.EBADF);
    }
    if (!uaccess.validateUserWrite(dirp_ptr, count)) {
        return errno_mod.toReturn(.EFAULT);
    }
    if (entry.kind == .VFS_FILE) {
        const node = vfs.getNode(entry.node_idx);
        if (!node.isDir()) {
            return errno_mod.toReturn(.ENOTDIR);
        }
        procfs.syncProcessNodes();
    } else if (entry.kind == .EXT2_FILE) {
        if (!ext2.isDirInode(@intCast(entry.node_idx))) {
            return errno_mod.toReturn(.ENOTDIR);
        }
    } else {
        if (!virtiofs.isDirHandle(entry.node_idx)) {
            return errno_mod.toReturn(.ENOTDIR);
        }
    }
    var kbuf: [4096]u8 = undefined;
    const n = @min(count, kbuf.len);
    const written = resolveOps(entry).getdents(entry, kbuf[0..n]) catch |err| {
        return errno_mod.toReturn(err);
    };
    if (written > 0) {
        uaccess.copyToUser(dirp_ptr, kbuf[0..written]) catch return errno_mod.toReturn(.EFAULT);
    }
    return @intCast(written);
}

noinline fn handleGetcwd(buf_ptr: usize, size: usize) isize {
    if (size == 0) return errno_mod.toReturn(.EINVAL);
    if (!uaccess.validateUserWrite(buf_ptr, size)) return errno_mod.toReturn(.EFAULT);
    const cur_task = task.currentTask();
    const c = cur_task.cwd();
    const path_str = if (c.len == 0) "/" else c;
    if (size < path_str.len + 1) return errno_mod.toReturn(.ERANGE);

    var kbuf: [vfs.MAX_PATH_LEN + 1]u8 = undefined;
    if (path_str.len >= kbuf.len) return errno_mod.toReturn(.ENAMETOOLONG);
    @memcpy(kbuf[0..path_str.len], path_str);
    kbuf[path_str.len] = 0;
    uaccess.copyToUser(buf_ptr, kbuf[0 .. path_str.len + 1]) catch return errno_mod.toReturn(.EFAULT);
    return @intCast(path_str.len + 1);
}

noinline fn handleFcntl(fd: usize, cmd: usize, arg: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    switch (cmd) {
        0, 1030 => { // F_DUPFD, F_DUPFD_CLOEXEC
            if (arg >= vfs.MAX_OPEN_FILES) return errno_mod.toReturn(.EINVAL);
            if (vfs.allocFd(&cur_task.fd_table, arg)) |nfd| {
                cur_task.fd_table[nfd] = cur_task.fd_table[fd];
                cur_task.fd_table[nfd].cloexec = (cmd == 1030);
                retainFd(cur_task.fd_table[nfd]);
                return @intCast(nfd);
            }
            return errno_mod.toReturn(.EMFILE);
        },
        1 => return if (cur_task.fd_table[fd].cloexec) 1 else 0, // F_GETFD
        2 => { // F_SETFD
            cur_task.fd_table[fd].cloexec = (arg & 1) != 0;
            return 0;
        },
        3 => return @intCast(cur_task.fd_table[fd].flags), // F_GETFL
        4 => { // F_SETFL
            cur_task.fd_table[fd].flags = @truncate(arg);
            if (cur_task.fd_table[fd].kind == .SOCKET) {
                const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
                if (s_idx < socket.MAX_SOCKETS and socket.sockets[s_idx].in_use) {
                    socket.sockets[s_idx].nonblock = (arg & vfs.O_NONBLOCK) != 0;
                }
            }
            return 0;
        },
        else => return 0,
    }
}

noinline fn handleDup(oldfd: usize) isize {
    const cur_task = task.currentTask();
    if (oldfd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[oldfd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (vfs.allocFd(&cur_task.fd_table, 0)) |nfd| {
        cur_task.fd_table[nfd] = cur_task.fd_table[oldfd];
        cur_task.fd_table[nfd].cloexec = false;
        retainFd(cur_task.fd_table[nfd]);
        return @intCast(nfd);
    }
    return errno_mod.toReturn(.EMFILE);
}

noinline fn handleDup2Or3(num: u64, oldfd: usize, newfd: usize, flags: usize) isize {
    const cur_task = task.currentTask();
    if (num == linux.SYS_DUP3) {
        if (oldfd == newfd) return errno_mod.toReturn(.EINVAL);
        if (flags != 0 and flags != 0x80000) return errno_mod.toReturn(.EINVAL);
    }
    if (oldfd >= vfs.MAX_OPEN_FILES or newfd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[oldfd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (oldfd == newfd) return @intCast(newfd);
    if (cur_task.fd_table[newfd].kind != .UNUSED) {
        closeFdEntry(&cur_task.fd_table[newfd]);
    }
    cur_task.fd_table[newfd] = cur_task.fd_table[oldfd];
    cur_task.fd_table[newfd].cloexec = (num == linux.SYS_DUP3 and (flags & 0x80000) != 0);
    retainFd(cur_task.fd_table[newfd]);
    return @intCast(newfd);
}

noinline fn handleOpenOrAt(num: u64, frame: *SyscallFrame) isize {
    if (num == linux.SYS_OPEN) {
        var raw_path: [256]u8 = undefined;
        const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
        return handleOpenat(vfs.AT_FDCWD, path_str, @truncate(frame.rsi), @truncate(frame.rdx));
    } else if (num == linux.SYS_OPENAT) {
        const dirfd: isize = @bitCast(frame.rdi);
        var raw_path: [256]u8 = undefined;
        const path_str = uaccess.copyCString(frame.rsi, &raw_path) catch |err| return errno_mod.toReturn(err);
        return handleOpenat(dirfd, path_str, @truncate(frame.rdx), @truncate(frame.r10));
    } else {
        var raw_path: [256]u8 = undefined;
        const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
        return handleOpenat(vfs.AT_FDCWD, path_str, vfs.O_CREAT | vfs.O_WRONLY | vfs.O_TRUNC, @truncate(frame.rsi));
    }
}

noinline fn handlePathMutation(num: u64, frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    switch (num) {
        linux.SYS_STAT => {
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
            return handleStatPath(vfs.AT_FDCWD, path_str, frame.rsi, 0);
        },
        linux.SYS_LSTAT => {
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
            return handleStatPath(vfs.AT_FDCWD, path_str, frame.rsi, linux.AT_SYMLINK_NOFOLLOW);
        },
        linux.SYS_NEWFSTATAT => {
            const dirfd: isize = @bitCast(frame.rdi);
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(frame.rsi, &raw_path) catch |err| return errno_mod.toReturn(err);
            return handleStatPath(dirfd, path_str, frame.rdx, @truncate(frame.r10));
        },
        linux.SYS_MKDIR, linux.SYS_MKDIRAT => {
            const dirfd: isize = if (num == linux.SYS_MKDIRAT) @bitCast(frame.rdi) else vfs.AT_FDCWD;
            const path_ptr = if (num == linux.SYS_MKDIRAT) frame.rsi else frame.rdi;
            const mode: u32 = @truncate(if (num == linux.SYS_MKDIRAT) frame.rdx else frame.rsi);
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
            const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
            switch (tgt) {
                .ext2 => |et| {
                    ext2.mkdirFromDir(et.start_ino, et.rel(), mode) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .virtiofs => |vt| {
                    virtiofs.mkdirFromDir(vt.start_nodeid, vt.rel(), mode) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .rootfs => |rt| {
                    if (rt.read_only) return errno_mod.toReturn(.EROFS);
                    _ = vfs.createNode(rt.absNorm(), vfs.S_IFDIR | (mode & 0o777)) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
            }
        },
        linux.SYS_RMDIR => {
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
            return handleUnlinkat(vfs.AT_FDCWD, path_str, vfs.AT_REMOVEDIR);
        },
        linux.SYS_UNLINK, linux.SYS_UNLINKAT => {
            const dirfd: isize = if (num == linux.SYS_UNLINKAT) @bitCast(frame.rdi) else vfs.AT_FDCWD;
            const path_ptr = if (num == linux.SYS_UNLINKAT) frame.rsi else frame.rdi;
            const flags: usize = if (num == linux.SYS_UNLINKAT) frame.rdx else 0;
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
            return handleUnlinkat(dirfd, path_str, flags);
        },
        linux.SYS_CHDIR => {
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(frame.rdi, &raw_path) catch |err| return errno_mod.toReturn(err);
            const tgt = resolveUserTarget(vfs.AT_FDCWD, path_str) catch |err| return errno_mod.toReturn(err);
            switch (tgt) {
                .ext2 => |et| {
                    _ = ext2.resolveDirInode(et.start_ino, et.rel()) catch |err| return errno_mod.toReturn(err);
                    var full_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
                    const full_rel = ext2.formatFullPath(et.rel(), &full_buf) catch |err| return errno_mod.toReturn(err);
                    cur_task.cwd_buf[0] = '/';
                    const n = @min(full_rel.len, cur_task.cwd_buf.len - 2);
                    @memcpy(cur_task.cwd_buf[1 .. 1 + n], full_rel[0..n]);
                    cur_task.cwd_len = 1 + n;
                    return 0;
                },
                .virtiofs => |vt| {
                    _ = virtiofs.resolveDirNode(vt.start_nodeid, vt.rel()) catch |err| return errno_mod.toReturn(err);
                    var full_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
                    const full_rel = virtiofs.formatFullPath(vt.rel(), &full_buf) catch |err| return errno_mod.toReturn(err);
                    cur_task.cwd_buf[0] = '/';
                    const n = @min(full_rel.len, cur_task.cwd_buf.len - 2);
                    @memcpy(cur_task.cwd_buf[1 .. 1 + n], full_rel[0..n]);
                    cur_task.cwd_len = 1 + n;
                    return 0;
                },
                .rootfs => |rt| {
                    const n_idx = resolveRootfsNode(rt.absNorm(), true) catch |err| return errno_mod.toReturn(err);
                    const node = vfs.getNode(n_idx);
                    if (!node.isDir()) return errno_mod.toReturn(.ENOTDIR);
                    const final_norm = node.name();
                    const rp = cur_task.rootPrefix();
                    const virt_norm: []const u8 = if (rp.len > 0) blk: {
                        if (std.mem.eql(u8, final_norm, rp)) break :blk "";
                        if (final_norm.len > rp.len and std.mem.startsWith(u8, final_norm, rp) and final_norm[rp.len] == '/') {
                            break :blk final_norm[rp.len + 1 ..];
                        }
                        break :blk final_norm;
                    } else final_norm;
                    cur_task.cwd_buf[0] = '/';
                    if (virt_norm.len == 0) {
                        cur_task.cwd_len = 1;
                    } else {
                        const n = @min(virt_norm.len, cur_task.cwd_buf.len - 2);
                        @memcpy(cur_task.cwd_buf[1 .. 1 + n], virt_norm[0..n]);
                        cur_task.cwd_len = 1 + n;
                    }
                    return 0;
                },
            }
        },
        linux.SYS_ACCESS, linux.SYS_FACCESSAT, linux.SYS_FACCESSAT2 => {
            const dirfd: isize = if (num == linux.SYS_ACCESS) vfs.AT_FDCWD else @bitCast(frame.rdi);
            const path_ptr = if (num == linux.SYS_ACCESS) frame.rdi else frame.rsi;
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
            const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
            switch (tgt) {
                .ext2 => |et| {
                    ext2.accessPath(et.start_ino, et.rel()) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .virtiofs => |vt| {
                    virtiofs.accessPath(vt.start_nodeid, vt.rel()) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .rootfs => |rt| {
                    _ = resolveRootfsNode(rt.absNorm(), true) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
            }
        },
        linux.SYS_UTIMENSAT => {
            const dirfd: isize = @bitCast(frame.rdi);
            const path_ptr = frame.rsi;
            const times_ptr = frame.rdx;
            const flags: u32 = @truncate(frame.r10);
            if (times_ptr != 0 and !uaccess.validateUserRead(times_ptr, 2 * @sizeOf(linux.LinuxTimespec))) {
                return errno_mod.toReturn(.EFAULT);
            }
            if (path_ptr == 0) {
                if ((flags & linux.AT_EMPTY_PATH) != 0) {
                    if (dirfd == vfs.AT_FDCWD or (dirfd >= 0 and dirfd < vfs.MAX_OPEN_FILES and cur_task.fd_table[@intCast(dirfd)].kind != .UNUSED)) {
                        return 0;
                    }
                    return errno_mod.toReturn(.EBADF);
                }
                return errno_mod.toReturn(.EINVAL);
            }
            var raw_path: [256]u8 = undefined;
            const path_str = uaccess.copyCString(path_ptr, &raw_path) catch |err| return errno_mod.toReturn(err);
            const tgt = resolveUserTarget(dirfd, path_str) catch |err| return errno_mod.toReturn(err);
            switch (tgt) {
                .ext2 => |et| {
                    var st_tmp = linux.LinuxStat{};
                    const nofollow = (flags & linux.AT_SYMLINK_NOFOLLOW) != 0;
                    ext2.statPath(et.start_ino, et.rel(), nofollow, &st_tmp) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .virtiofs => |vt| {
                    var st_tmp = linux.LinuxStat{};
                    const nofollow = (flags & linux.AT_SYMLINK_NOFOLLOW) != 0;
                    virtiofs.statPath(vt.start_nodeid, vt.rel(), nofollow, &st_tmp) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
                .rootfs => |rt| {
                    const nofollow = (flags & linux.AT_SYMLINK_NOFOLLOW) != 0;
                    _ = resolveRootfsNode(rt.absNorm(), !nofollow) catch |err| return errno_mod.toReturn(err);
                    return 0;
                },
            }
        },
        else => unreachable,
    }
}

noinline fn handleClose(fd: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    closeFdEntry(&cur_task.fd_table[fd]);
    return 0;
}

noinline fn handleIoctl(fd: usize, req: usize, arg: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    const cmd: usize = @as(u32, @truncate(req));
    const res = resolveOps(entry).ioctl(entry, cmd, arg) catch |err| return errno_mod.toReturn(err);
    return @intCast(res);
}

noinline fn handleFsync(fd: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    const entry = &cur_task.fd_table[fd];
    if (entry.kind == .VIRTIOFS_FILE) {
        virtiofs.fsyncHandle(entry.node_idx) catch |err| return errno_mod.toReturn(err);
        return 0;
    }
    if (ext2.isMounted()) {
        ext2.syncIfMounted() catch |err| return errno_mod.toReturn(err);
    }
    if (tarfs.isMounted()) {
        tarfs.syncToDisk() catch |err| return errno_mod.toReturn(err);
    }
    if (entry.kind == .BLKDEV) {
        if (!virtio_blk.flush()) return errno_mod.toReturn(.EIO);
    }
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_READ => readFdToUser(frame.rdi, frame.rsi, frame.rdx, true),
        linux.SYS_WRITE => writeUserToFd(frame.rdi, frame.rsi, frame.rdx, true),
        linux.SYS_OPEN, linux.SYS_OPENAT, linux.SYS_CREAT => .{ .ret = handleOpenOrAt(num, frame) },
        linux.SYS_CLOSE => .{ .ret = handleClose(frame.rdi) },
        linux.SYS_FSTAT => .{ .ret = handleFstat(frame.rdi, frame.rsi) },
        linux.SYS_LSEEK => .{ .ret = handleLseek(frame.rdi, @bitCast(frame.rsi), @truncate(frame.rdx)) },
        linux.SYS_IOCTL => .{ .ret = handleIoctl(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_PREAD64 => .{ .ret = handlePread64(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_PWRITE64 => .{ .ret = handlePwrite64(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_READV => readvImpl(frame.rdi, frame.rsi, frame.rdx, true),
        linux.SYS_WRITEV => writevImpl(frame.rdi, frame.rsi, frame.rdx, true),
        linux.SYS_DUP => .{ .ret = handleDup(frame.rdi) },
        linux.SYS_DUP2, linux.SYS_DUP3 => .{ .ret = handleDup2Or3(num, frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_FCNTL => .{ .ret = handleFcntl(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_TRUNCATE => .{ .ret = handleTruncate(frame.rdi, frame.rsi) },
        linux.SYS_FTRUNCATE => .{ .ret = handleFtruncate(frame.rdi, frame.rsi) },
        linux.SYS_SYNC => blk: {
            if (ext2.isMounted()) ext2.syncIfMounted() catch |err| break :blk .{ .ret = errno_mod.toReturn(err) };
            if (tarfs.isMounted()) tarfs.syncToDisk() catch {};
            if (virtio_blk.isReady()) _ = virtio_blk.flush();
            break :blk .{ .ret = 0 };
        },
        linux.SYS_FSYNC, linux.SYS_FDATASYNC => .{ .ret = handleFsync(frame.rdi) },
        linux.SYS_CHROOT => .{ .ret = handleChroot(frame.rdi) },
        linux.SYS_MOUNT => .{ .ret = handleMount(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_UMOUNT2 => .{ .ret = handleUmount2(frame.rdi) },
        linux.SYS_GETDENTS64 => .{ .ret = handleGetdents64(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_GETCWD => .{ .ret = handleGetcwd(frame.rdi, frame.rsi) },
        linux.SYS_RENAME => .{ .ret = handleRenameat2(vfs.AT_FDCWD, frame.rdi, vfs.AT_FDCWD, frame.rsi, 0) },
        linux.SYS_RENAMEAT => .{ .ret = handleRenameat2(@bitCast(frame.rdi), frame.rsi, @bitCast(frame.rdx), frame.r10, 0) },
        linux.SYS_RENAMEAT2 => .{ .ret = handleRenameat2(@bitCast(frame.rdi), frame.rsi, @bitCast(frame.rdx), frame.r10, @truncate(frame.r8)) },
        linux.SYS_SYMLINK => .{ .ret = handleSymlinkat(frame.rdi, vfs.AT_FDCWD, frame.rsi) },
        linux.SYS_SYMLINKAT => .{ .ret = handleSymlinkat(frame.rdi, @bitCast(frame.rsi), frame.rdx) },
        linux.SYS_READLINK => .{ .ret = handleReadlinkat(vfs.AT_FDCWD, frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_READLINKAT => .{ .ret = handleReadlinkat(@bitCast(frame.rdi), frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_STAT,
        linux.SYS_LSTAT,
        linux.SYS_NEWFSTATAT,
        linux.SYS_MKDIR,
        linux.SYS_MKDIRAT,
        linux.SYS_RMDIR,
        linux.SYS_UNLINK,
        linux.SYS_UNLINKAT,
        linux.SYS_CHDIR,
        linux.SYS_ACCESS,
        linux.SYS_FACCESSAT,
        linux.SYS_FACCESSAT2,
        linux.SYS_UTIMENSAT,
        => .{ .ret = handlePathMutation(num, frame) },
        linux.SYS_FCHDIR => .{ .ret = handleFchdir(frame.rdi) },
        linux.SYS_CHMOD, linux.SYS_FCHMOD, linux.SYS_FCHMODAT => .{ .ret = handleChmod(num, frame) },
        linux.SYS_CHOWN, linux.SYS_FCHOWN, linux.SYS_LCHOWN, linux.SYS_FCHOWNAT => .{ .ret = handleChown(num, frame) },
        linux.SYS_STATFS, linux.SYS_FSTATFS => .{ .ret = handleStatfs(num, frame) },
        linux.SYS_STATX => .{ .ret = handleStatx(@bitCast(frame.rdi), frame.rsi, @truncate(frame.rdx), @truncate(frame.r10), frame.r8) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
