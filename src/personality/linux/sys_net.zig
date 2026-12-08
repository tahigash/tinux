// Linux personality BSD socket and networking syscalls.
const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const timer = @import("../../drivers/timer.zig");
const clock = @import("../../drivers/clock.zig");
const uaccess = @import("../../mm/uaccess.zig");
const heap = @import("../../mm/heap.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const vfs = @import("../../fs/vfs.zig");
const epoll = @import("../../fs/epoll.zig");
const procfs = @import("../../fs/procfs.zig");
const socket = @import("../../net/socket.zig");
const netstack = @import("../../net/netstack.zig");
const tcp = @import("../../net/tcp.zig");
const netdev = @import("../../net/netdev.zig");
const phy = @import("../../net/phy.zig");
const netlink = @import("../../net/netlink.zig");
const af_packet = @import("../../net/af_packet.zig");
const af_xdp = @import("../../net/af_xdp.zig");
const task = @import("../../proc/task.zig");
const sec_domain = @import("../../security/domain.zig");
const sys_fs = @import("sys_fs.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

fn readUnixSun(addr_ptr: usize, addr_len: usize) uaccess.AccessError!linux.SockAddrUn {
    if (addr_len < 2 or !uaccess.validateUserRead(addr_ptr, 2)) {
        return error.EFAULT;
    }
    var sun = linux.SockAddrUn{ .sun_family = socket.AF_UNIX };
    const copy_len = @min(addr_len, @sizeOf(linux.SockAddrUn));
    try uaccess.copyFromUser(std.mem.asBytes(&sun)[0..copy_len], addr_ptr);
    return sun;
}

fn unixPathSlice(sun: *const linux.SockAddrUn, addr_len: usize) []const u8 {
    const max_p = @min(addr_len - 2, 108);
    var p_len: usize = 0;
    while (p_len < max_p and sun.sun_path[p_len] != 0) : (p_len += 1) {}
    return sun.sun_path[0..p_len];
}

fn writePeerSockAddr(sock_idx: usize, addr_ptr: usize, addr_len_ptr: usize) void {
    if (addr_ptr == 0 or addr_len_ptr == 0) return;
    const dom = socket.sockets[sock_idx].domain;
    if (dom == socket.AF_INET) {
        var peer_ip_u32: u32 = 0x0100007F;
        var peer_port: u16 = 0;
        if (socket.sockets[sock_idx].tcp_conn_idx != null or socket.sockets[sock_idx].peer_port != 0) {
            peer_ip_u32 = std.mem.readInt(u32, &socket.sockets[sock_idx].peer_ip, .little);
            peer_port = socket.sockets[sock_idx].peer_port;
        } else if (socket.sockets[sock_idx].peer_idx) |p| {
            peer_port = socket.sockets[p].bound_port;
        }
        const sin_out = linux.SockAddrIn{
            .sin_family = socket.AF_INET,
            .sin_port = std.mem.nativeToBig(u16, peer_port),
            .sin_addr = peer_ip_u32,
        };
        const out_len: u32 = @sizeOf(linux.SockAddrIn);
        uaccess.writeStruct(linux.SockAddrIn, addr_ptr, &sin_out) catch return;
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return;
    } else if (dom == socket.AF_UNIX) {
        var sun_out = linux.SockAddrUn{ .sun_family = socket.AF_UNIX };
        if (socket.sockets[sock_idx].peer_idx) |p| {
            const p_len = socket.sockets[p].bound_path_len;
            @memcpy(sun_out.sun_path[0..p_len], socket.sockets[p].bound_path[0..p_len]);
        }
        const out_len: u32 = @sizeOf(linux.SockAddrUn);
        uaccess.writeStruct(linux.SockAddrUn, addr_ptr, &sun_out) catch return;
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return;
    }
}

noinline fn handleSocket(domain: u16, sock_arg: u64, proto_arg: u64) isize {
    const cur_task = task.currentTask();
    const base_type: u32 = @truncate(sock_arg & 0xFF);
    const flags: u32 = @truncate(sock_arg & ~@as(u64, 0xFF));
    const proto: u32 = @truncate(proto_arg);
    const is_nonblock = (flags & socket.SOCK_NONBLOCK) != 0;
    const is_cloexec = (flags & socket.SOCK_CLOEXEC) != 0;

    if (domain != socket.AF_UNIX and domain != socket.AF_INET and
        domain != socket.AF_NETLINK and domain != socket.AF_PACKET and domain != socket.AF_XDP)
    {
        return errno_mod.toReturn(.EAFNOSUPPORT);
    }
    if (base_type != socket.SOCK_STREAM and base_type != socket.SOCK_DGRAM and base_type != socket.SOCK_RAW) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (domain == socket.AF_INET and (base_type == socket.SOCK_RAW or proto == 1)) {
        if (!sec_domain.hasCap(cur_task.cred, sec_domain.CAP_NET_RAW)) {
            return errno_mod.toReturn(.EPERM);
        }
    }
    if (domain == socket.AF_PACKET) {
        if (base_type != socket.SOCK_RAW and base_type != socket.SOCK_DGRAM) {
            return errno_mod.toReturn(.EOPNOTSUPP);
        }
        if (!sec_domain.hasCap(cur_task.cred, sec_domain.CAP_NET_RAW)) {
            return errno_mod.toReturn(.EPERM);
        }
    }
    if (domain == socket.AF_NETLINK and base_type != socket.SOCK_RAW and base_type != socket.SOCK_DGRAM) {
        return errno_mod.toReturn(.EOPNOTSUPP);
    }

    const s_idx = socket.alloc(domain, base_type, is_nonblock) orelse return errno_mod.toReturn(.ENOBUFS);
    socket.sockets[s_idx].proto = proto;

    if (domain == socket.AF_NETLINK) {
        const nl_idx = netlink.alloc(proto) orelse {
            _ = socket.close(s_idx);
            return errno_mod.toReturn(.ENOBUFS);
        };
        socket.sockets[s_idx].netlink_idx = nl_idx;
    } else if (domain == socket.AF_PACKET) {
        const pkt_idx = af_packet.alloc(s_idx, base_type, @truncate(proto)) orelse {
            _ = socket.close(s_idx);
            return errno_mod.toReturn(.ENOBUFS);
        };
        socket.sockets[s_idx].packet_idx = pkt_idx;
    } else if (domain == socket.AF_XDP) {
        const x_idx = af_xdp.alloc(s_idx) orelse {
            _ = socket.close(s_idx);
            return errno_mod.toReturn(.ENOBUFS);
        };
        socket.sockets[s_idx].xdp_idx = x_idx;
    }
    if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
        cur_task.fd_table[fd] = .{
            .kind = .SOCKET,
            .node_idx = s_idx,
            .sock_idx = s_idx,
            .cloexec = is_cloexec,
            .flags = if (is_nonblock) vfs.O_NONBLOCK else 0,
            .ops = &sys_fs.SOCKET_OPS,
        };
        return @intCast(fd);
    }
    _ = socket.close(s_idx);
    return errno_mod.toReturn(.EMFILE);
}

noinline fn handleBind(fd: usize, addr_ptr: usize, addr_len: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    const dom = socket.sockets[s_idx].domain;

    if (dom == socket.AF_INET) {
        if (addr_len < @sizeOf(linux.SockAddrIn)) return errno_mod.toReturn(.EFAULT);
        const sin = uaccess.readStruct(linux.SockAddrIn, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        const host_port = std.mem.bigToNative(u16, sin.sin_port);
        if (host_port > 0 and host_port < 1024 and !sec_domain.hasCap(cur_task.cred, sec_domain.CAP_NET_BIND_SERVICE)) {
            return errno_mod.toReturn(.EACCES);
        }
        std.mem.writeInt(u32, &socket.sockets[s_idx].bind_ip, sin.sin_addr, .little);
        socket.bindInet(s_idx, host_port) catch |err| return errno_mod.toReturn(err);
        if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
            procfs.recordUdpHistory(socket.sockets[s_idx].bound_port);
        }
        return 0;
    } else if (dom == socket.AF_UNIX) {
        const sun = readUnixSun(addr_ptr, addr_len) catch return errno_mod.toReturn(.EFAULT);
        socket.bindUnix(s_idx, unixPathSlice(&sun, addr_len)) catch |err| return errno_mod.toReturn(err);
        return 0;
    } else if (dom == socket.AF_NETLINK) {
        if (addr_len < @sizeOf(linux.SockAddrNl)) return errno_mod.toReturn(.EINVAL);
        const sa = uaccess.readStruct(linux.SockAddrNl, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        if (sa.nl_family != socket.AF_NETLINK) return errno_mod.toReturn(.EINVAL);
        const nl_idx = socket.sockets[s_idx].netlink_idx orelse return errno_mod.toReturn(.EBADF);
        netlink.bind(nl_idx, sa.nl_pid, sa.nl_groups);
        socket.sockets[s_idx].state = .BOUND;
        return 0;
    } else if (dom == socket.AF_PACKET) {
        if (addr_len < @sizeOf(linux.SockAddrLl)) return errno_mod.toReturn(.EINVAL);
        const sll = uaccess.readStruct(linux.SockAddrLl, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        if (sll.sll_family != socket.AF_PACKET) return errno_mod.toReturn(.EINVAL);
        const pkt_idx = socket.sockets[s_idx].packet_idx orelse return errno_mod.toReturn(.EBADF);
        af_packet.bind(pkt_idx, sll) catch |err| return errno_mod.toReturn(err);
        socket.sockets[s_idx].bound_ifindex = if (sll.sll_ifindex > 0) @intCast(sll.sll_ifindex) else 0;
        socket.sockets[s_idx].state = .BOUND;
        return 0;
    } else if (dom == socket.AF_XDP) {
        if (addr_len < @sizeOf(linux.SockaddrXdp)) return errno_mod.toReturn(.EINVAL);
        const sxdp = uaccess.readStruct(linux.SockaddrXdp, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        const x_idx = socket.sockets[s_idx].xdp_idx orelse return errno_mod.toReturn(.EBADF);
        af_xdp.bind(x_idx, sxdp) catch |err| return errno_mod.toReturn(err);
        socket.sockets[s_idx].bound_ifindex = sxdp.sxdp_ifindex;
        socket.sockets[s_idx].state = .BOUND;
        return 0;
    }
    return errno_mod.toReturn(.EINVAL);
}

noinline fn handleListen(fd: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    socket.listen(s_idx) catch |err| return errno_mod.toReturn(err);
    if (socket.sockets[s_idx].domain == socket.AF_INET and
        socket.sockets[s_idx].sock_type == socket.SOCK_STREAM and
        socket.sockets[s_idx].bind_ip[0] != 127 and
        socket.sockets[s_idx].tcp_conn_idx == null)
    {
        const lport = socket.ensureBoundPort(s_idx);
        socket.sockets[s_idx].tcp_conn_idx = tcp.kernelListen(s_idx, socket.sockets[s_idx].bind_ip, lport) orelse {
            return errno_mod.toReturn(.ENOBUFS);
        };
    }
    return 0;
}

fn shouldRetryAfterSocketWait(
    cur_task: *task.Task,
    wait_state: task.TaskState,
    sock_idx: usize,
    ready_mask: u32,
) bool {
    cur_task.wait_sock_idx = sock_idx;
    task.storeState(cur_task, wait_state);
    if ((socket.pollMask(sock_idx) & ready_mask) != 0) {
        task.storeState(cur_task, .RUNNING);
        return true;
    }
    return false;
}

noinline fn handleAccept(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    const fd = frame.rdi;
    const addr_ptr = frame.rsi;
    const addr_len_ptr = frame.rdx;
    const flags: u32 = if (num == linux.SYS_ACCEPT4) @truncate(frame.r10) else 0;

    if ((flags & ~(socket.SOCK_NONBLOCK | socket.SOCK_CLOEXEC)) != 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return .{ .ret = errno_mod.toReturn(.ENOTSOCK) };
    }

    const l_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    if (socket.sockets[l_idx].state != .LISTENING) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    const listener_nonblock = socket.sockets[l_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0;
    const child_nonblock = (flags & socket.SOCK_NONBLOCK) != 0;
    const is_cloexec = (flags & socket.SOCK_CLOEXEC) != 0;

    while (true) {
        var accepted_opt = socket.popAccept(l_idx);
        if (accepted_opt == null) {
            if (socket.sockets[l_idx].tcp_conn_idx) |lconn_idx| {
                if (tcp.kernelHasPendingAccept(lconn_idx)) {
                    const new_sock = socket.alloc(socket.AF_INET, socket.SOCK_STREAM, child_nonblock) orelse {
                        return .{ .ret = errno_mod.toReturn(.ENOBUFS) };
                    };
                    if (tcp.kernelPopAccepted(lconn_idx, new_sock)) |info| {
                        socket.sockets[new_sock].tcp_conn_idx = info.conn_idx;
                        socket.sockets[new_sock].peer_ip = info.remote_ip;
                        socket.sockets[new_sock].peer_port = info.remote_port;
                        socket.sockets[new_sock].bound_port = socket.sockets[l_idx].bound_port;
                        socket.sockets[new_sock].state = .CONNECTED;
                        accepted_opt = new_sock;
                    } else {
                        _ = socket.close(new_sock);
                    }
                }
            }
        }

        if (accepted_opt) |conn_idx| {
            if (vfs.allocFd(&cur_task.fd_table, 0)) |new_fd| {
                socket.sockets[conn_idx].nonblock = child_nonblock;
                cur_task.fd_table[new_fd] = .{
                    .kind = .SOCKET,
                    .node_idx = conn_idx,
                    .sock_idx = conn_idx,
                    .cloexec = is_cloexec,
                    .flags = if (child_nonblock) vfs.O_NONBLOCK else 0,
                    .ops = &sys_fs.SOCKET_OPS,
                };
                writePeerSockAddr(conn_idx, addr_ptr, addr_len_ptr);
                return .{ .ret = @intCast(new_fd) };
            }
            _ = socket.close(conn_idx);
            return .{ .ret = errno_mod.toReturn(.EMFILE) };
        }
        if (listener_nonblock) {
            epoll.clearEdgeForObject(.SOCKET, l_idx, linux.EPOLLIN);
            return .{ .ret = errno_mod.toReturn(.EAGAIN) };
        }
        epoll.clearEdgeForObject(.SOCKET, l_idx, linux.EPOLLIN);
        if (!shouldRetryAfterSocketWait(cur_task, .WAITING_SOCK_ACCEPT, l_idx, linux.EPOLLIN)) {
            return .block;
        }
    }
}

noinline fn handleConnect(fd: usize, addr_ptr: usize, addr_len: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    const dom = socket.sockets[s_idx].domain;

    if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
        if (addr_len < @sizeOf(linux.SockAddrIn)) return errno_mod.toReturn(.EFAULT);
        const sin = uaccess.readStruct(linux.SockAddrIn, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        const target_port = std.mem.bigToNative(u16, sin.sin_port);
        var target_ip: [4]u8 = undefined;
        std.mem.writeInt(u32, &target_ip, sin.sin_addr, .little);
        _ = socket.ensureBoundPort(s_idx);
        socket.sockets[s_idx].peer_ip = target_ip;
        socket.sockets[s_idx].peer_port = target_port;
        socket.sockets[s_idx].state = .CONNECTED;
        return 0;
    }

    if (dom == socket.AF_INET) {
        if (addr_len < @sizeOf(linux.SockAddrIn)) return errno_mod.toReturn(.EFAULT);
        const sin = uaccess.readStruct(linux.SockAddrIn, addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        const target_port = std.mem.bigToNative(u16, sin.sin_port);
        var target_ip: [4]u8 = undefined;
        std.mem.writeInt(u32, &target_ip, sin.sin_addr, .little);

        const is_loopback = (target_ip[0] == 127) or
            std.mem.eql(u8, &target_ip, &[_]u8{ 0, 0, 0, 0 }) or
            std.mem.eql(u8, &target_ip, &netstack.getLocalIp());

        if (is_loopback) {
            const l_idx = socket.connectInet(s_idx, target_port) catch |err| return errno_mod.toReturn(err);
            task.wakeSocketAcceptWaiters(l_idx);
            return 0;
        }

        if (socket.sockets[s_idx].state == .CONNECTING) {
            _ = socket.pollMask(s_idx);
            if (socket.sockets[s_idx].state == .CONNECTED) return 0;
            if (socket.sockets[s_idx].state == .CLOSED) {
                const e = socket.sockets[s_idx].so_error;
                socket.sockets[s_idx].so_error = 0;
                return -@as(isize, if (e != 0) e else 111);
            }
            return errno_mod.toReturn(.EALREADY);
        }

        if (socket.sockets[s_idx].tcp_conn_idx != null or socket.sockets[s_idx].state == .CONNECTED) {
            return errno_mod.toReturn(.EISCONN);
        }
        const local_port = socket.ensureBoundPort(s_idx);
        if (!netstack.ensureArpForDest(target_ip)) {
            return errno_mod.toReturn(.ENETUNREACH);
        }
        const conn_idx = tcp.kernelConnect(
            s_idx,
            netstack.getLocalIp(),
            local_port,
            target_ip,
            target_port,
            timer.getTicks(),
        ) orelse return errno_mod.toReturn(.ENOBUFS);

        socket.sockets[s_idx].tcp_conn_idx = conn_idx;
        socket.sockets[s_idx].peer_ip = target_ip;
        socket.sockets[s_idx].peer_port = target_port;

        const is_nonblock = socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0;
        if (is_nonblock) {
            socket.sockets[s_idx].state = .CONNECTING;
            _ = socket.pollMask(s_idx);
            if (socket.sockets[s_idx].state == .CONNECTED) return 0;
            if (socket.sockets[s_idx].state == .CLOSED) {
                const e = socket.sockets[s_idx].so_error;
                socket.sockets[s_idx].so_error = 0;
                return -@as(isize, if (e != 0) e else 111);
            }
            return errno_mod.toReturn(.EINPROGRESS);
        }

        var wait_iter: usize = 0;
        while (wait_iter < 200) : (wait_iter += 1) {
            const st = tcp.kernelConnStatus(conn_idx);
            if (st.state == .ESTABLISHED) {
                socket.sockets[s_idx].state = .CONNECTED;
                return 0;
            }
            if (st.reset) {
                tcp.kernelClose(conn_idx, timer.getTicks());
                socket.sockets[s_idx].tcp_conn_idx = null;
                return errno_mod.toReturn(.ECONNREFUSED);
            }
            if (st.timed_out or !st.in_use) {
                tcp.kernelClose(conn_idx, timer.getTicks());
                socket.sockets[s_idx].tcp_conn_idx = null;
                return errno_mod.toReturn(.ETIMEDOUT);
            }
            _ = virtio_net.waitForRxActivity(virtio_net.rxSeq(), 5);
        }
        tcp.kernelClose(conn_idx, timer.getTicks());
        socket.sockets[s_idx].tcp_conn_idx = null;
        return errno_mod.toReturn(.ETIMEDOUT);
    } else if (dom == socket.AF_UNIX) {
        const sun = readUnixSun(addr_ptr, addr_len) catch return errno_mod.toReturn(.EFAULT);
        const l_idx = socket.connectUnix(s_idx, unixPathSlice(&sun, addr_len)) catch |err| return errno_mod.toReturn(err);
        task.wakeSocketAcceptWaiters(l_idx);
        return 0;
    }
    return errno_mod.toReturn(.EINVAL);
}

const SendCmsgData = struct {
    txtime_ns: u64 = 0,
    has_txtime: bool = false,
    phy_meta: ?phy.PhyFrameMeta = null,
};

const RxAncillary = struct {
    has_pkt: bool = false,
    phy_meta: phy.PhyFrameMeta = .{},
    sw_ts_ns: u64 = 0,
    hw_ts_ns: u64 = 0,
    ifindex: u32 = 0,
    auxdata_enabled: bool = false,
    pkt_len: usize = 0,
    snap_len: usize = 0,
    src_ip: [4]u8 = .{ 0, 0, 0, 0 },
};

fn parseSendCmsgs(msg_control: usize, msg_controllen: usize) uaccess.AccessError!SendCmsgData {
    var out = SendCmsgData{};
    if (msg_control == 0 or msg_controllen < @sizeOf(linux.Cmsghdr)) return out;
    const ctrl_len = @min(msg_controllen, 1024);
    var cbuf: [1024]u8 = undefined;
    try uaccess.copyFromUser(cbuf[0..ctrl_len], msg_control);

    var pos: usize = 0;
    while (pos + @sizeOf(linux.Cmsghdr) <= ctrl_len) {
        const chdr = @as(*align(1) const linux.Cmsghdr, @ptrCast(&cbuf[pos])).*;
        if (chdr.cmsg_len < @sizeOf(linux.Cmsghdr) or pos + chdr.cmsg_len > ctrl_len) break;
        const payload = cbuf[pos + @sizeOf(linux.Cmsghdr) .. pos + chdr.cmsg_len];
        if (chdr.cmsg_level == socket.SOL_SOCKET and chdr.cmsg_type == linux.SCM_TXTIME and payload.len >= 8) {
            out.txtime_ns = std.mem.readInt(u64, payload[0..8], .little);
            out.has_txtime = true;
        } else if (chdr.cmsg_level == socket.SOL_PACKET and chdr.cmsg_type == linux.SCM_TINUX_PHY_TX and payload.len >= @sizeOf(phy.PhyFrameMeta)) {
            out.phy_meta = @as(*align(1) const phy.PhyFrameMeta, @ptrCast(payload.ptr)).*;
        }
        const step = linux.cmsgAlign(chdr.cmsg_len);
        if (step == 0) break;
        pos += step;
    }
    return out;
}

const CmsgWriter = struct {
    user_base: usize,
    cap: usize,
    pos: usize = 0,
    trunc: bool = false,

    fn append(self: *CmsgWriter, level: i32, cmsg_type: i32, payload: []const u8) void {
        if (self.user_base == 0 or self.cap == 0) return;
        const raw_len = @sizeOf(linux.Cmsghdr) + payload.len;
        if (self.pos + raw_len > self.cap) {
            self.trunc = true;
            return;
        }
        const chdr = linux.Cmsghdr{
            .cmsg_len = raw_len,
            .cmsg_level = level,
            .cmsg_type = cmsg_type,
        };
        uaccess.copyToUser(self.user_base + self.pos, std.mem.asBytes(&chdr)) catch {
            self.trunc = true;
            return;
        };
        if (payload.len > 0) {
            uaccess.copyToUser(self.user_base + self.pos + @sizeOf(linux.Cmsghdr), payload) catch {
                self.trunc = true;
                return;
            };
        }
        const aligned_len = linux.cmsgAlign(raw_len);
        const end_pos = @min(self.pos + aligned_len, self.cap);
        if (end_pos > self.pos + raw_len) {
            var zeros: [16]u8 = @splat(0);
            const pad = @min(end_pos - (self.pos + raw_len), zeros.len);
            uaccess.copyToUser(self.user_base + self.pos + raw_len, zeros[0..pad]) catch {};
        }
        self.pos = end_pos;
    }
};

fn writeTimestampingCmsg(cw: *CmsgWriter, so_ts: u32, sw_ns: u64, hw_ns: u64) void {
    if (so_ts == 0) return;
    var ts: [3]linux.LinuxTimespec = .{ .{}, .{}, .{} };
    const eff_sw = if (sw_ns != 0) sw_ns else clock.nowRealtimeNs();
    if ((so_ts & (linux.SOF_TIMESTAMPING_SOFTWARE | linux.SOF_TIMESTAMPING_RX_SOFTWARE | linux.SOF_TIMESTAMPING_TX_SOFTWARE)) != 0) {
        ts[0] = .{
            .tv_sec = @intCast(eff_sw / clock.NS_PER_SEC),
            .tv_nsec = @intCast(eff_sw % clock.NS_PER_SEC),
        };
    }
    if ((so_ts & (linux.SOF_TIMESTAMPING_RAW_HARDWARE | linux.SOF_TIMESTAMPING_RX_HARDWARE | linux.SOF_TIMESTAMPING_TX_HARDWARE)) != 0) {
        const eff_hw = if (hw_ns != 0) hw_ns else clock.nowPhcNs();
        ts[2] = .{
            .tv_sec = @intCast(eff_hw / clock.NS_PER_SEC),
            .tv_nsec = @intCast(eff_hw % clock.NS_PER_SEC),
        };
    }
    cw.append(socket.SOL_SOCKET, linux.SCM_TIMESTAMPING, std.mem.asBytes(&ts));
}

noinline fn sendSliceToSocket(
    cur_task: *task.Task,
    fd: usize,
    buf_ptr: usize,
    len: usize,
    dest_addr_ptr: usize,
    dest_addr_len: usize,
    cmsg_data: ?SendCmsgData,
) isize {
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }

    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    const dom = socket.sockets[s_idx].domain;

    if (dom == socket.AF_XDP) {
        const x_idx = socket.sockets[s_idx].xdp_idx orelse return errno_mod.toReturn(.EBADF);
        _ = af_xdp.kickTx(x_idx, socket.sockets[s_idx].so_nofcs) catch |err| return errno_mod.toReturn(err);
        return 0;
    }

    if (dom == socket.AF_PACKET) {
        const pkt_idx = socket.sockets[s_idx].packet_idx orelse return errno_mod.toReturn(.EBADF);
        var dest_sll: ?linux.SockAddrLl = null;
        if (dest_addr_ptr != 0 and dest_addr_len >= @sizeOf(linux.SockAddrLl)) {
            dest_sll = uaccess.readStruct(linux.SockAddrLl, dest_addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        }
        var tx_meta: ?phy.PhyFrameMeta = if (cmsg_data) |cm| cm.phy_meta else null;
        if (cmsg_data) |cm| {
            if (cm.has_txtime) {
                var m = tx_meta orelse phy.PhyFrameMeta{};
                m.hw_ts_ns = cm.txtime_ns;
                tx_meta = m;
            }
        }
        if (len == 0) {
            const n = af_packet.send(pkt_idx, &[_]u8{}, dest_sll, tx_meta, socket.sockets[s_idx].so_nofcs) catch |err| {
                return errno_mod.toReturn(err);
            };
            return @intCast(n);
        }
        if (len > phy.MAX_JUMBO_WIRE_BYTES) return errno_mod.toReturn(.EINVAL);
        if (!uaccess.validateUserRead(buf_ptr, len)) return errno_mod.toReturn(.EFAULT);
        var kstack_buf: [2048]u8 = undefined;
        var heap_buf_opt: ?[]u8 = null;
        defer if (heap_buf_opt) |hb| heap.allocator().free(hb);
        const pkt_slice: []u8 = if (len <= kstack_buf.len)
            kstack_buf[0..len]
        else blk: {
            const hb = heap.allocator().alloc(u8, len) catch return errno_mod.toReturn(.ENOMEM);
            heap_buf_opt = hb;
            break :blk hb;
        };
        uaccess.copyFromUser(pkt_slice, buf_ptr) catch return errno_mod.toReturn(.EFAULT);
        const sent_n = af_packet.send(pkt_idx, pkt_slice, dest_sll, tx_meta, socket.sockets[s_idx].so_nofcs) catch |err| {
            return errno_mod.toReturn(err);
        };
        return @intCast(sent_n);
    }

    if (len == 0) return 0;
    if (!uaccess.validateUserRead(buf_ptr, len)) {
        return errno_mod.toReturn(.EFAULT);
    }

    if (dom == socket.AF_NETLINK) {
        const nl_idx = socket.sockets[s_idx].netlink_idx orelse return errno_mod.toReturn(.EBADF);
        if (len > 16384) return errno_mod.toReturn(.EINVAL);
        var nl_stack: [2048]u8 = undefined;
        var nl_heap: ?[]u8 = null;
        defer if (nl_heap) |hb| heap.allocator().free(hb);
        const nl_slice: []u8 = if (len <= nl_stack.len)
            nl_stack[0..len]
        else blk: {
            const hb = heap.allocator().alloc(u8, len) catch return errno_mod.toReturn(.ENOMEM);
            nl_heap = hb;
            break :blk hb;
        };
        uaccess.copyFromUser(nl_slice, buf_ptr) catch return errno_mod.toReturn(.EFAULT);
        const n = netlink.handleRequest(nl_idx, nl_slice) catch |err| return errno_mod.toReturn(err);
        task.wakeSocketReadWaiters(s_idx);
        task.wakeEpollWaiters();
        return @intCast(n);
    }

    if (socket.sockets[s_idx].state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
        if (socket.sockets[s_idx].state == .CONNECTING) return errno_mod.toReturn(.EAGAIN);
    }
    if (socket.sockets[s_idx].shut_wr) {
        return errno_mod.toReturn(.EPIPE);
    }
    var kbuf: [4096]u8 = undefined;
    const chunk = @min(len, kbuf.len);
    uaccess.copyFromUser(kbuf[0..chunk], buf_ptr) catch return errno_mod.toReturn(.EFAULT);
    const src = kbuf[0..chunk];

    if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
        const local_port = socket.ensureBoundPort(s_idx);
        var dst_ip: [4]u8 = undefined;
        var dst_port: u16 = 0;
        if (dest_addr_ptr != 0) {
            if (dest_addr_len < @sizeOf(linux.SockAddrIn)) return errno_mod.toReturn(.EINVAL);
            const sin = uaccess.readStruct(linux.SockAddrIn, dest_addr_ptr) catch return errno_mod.toReturn(.EFAULT);
            dst_port = std.mem.bigToNative(u16, sin.sin_port);
            std.mem.writeInt(u32, &dst_ip, sin.sin_addr, .little);
        } else {
            if (socket.sockets[s_idx].state != .CONNECTED or socket.sockets[s_idx].peer_port == 0) {
                return errno_mod.toReturn(.EDESTADDRREQ);
            }
            dst_ip = socket.sockets[s_idx].peer_ip;
            dst_port = socket.sockets[s_idx].peer_port;
        }
        if (dst_ip[0] == 127 or std.mem.eql(u8, &dst_ip, &netstack.getLocalIp())) {
            _ = socket.deliverUdpDatagram(dst_ip, local_port, dst_port, src);
        } else {
            _ = netstack.sendUdpPacket(local_port, dst_ip, dst_port, src);
        }
        return @intCast(src.len);
    }

    if (socket.sockets[s_idx].domain == socket.AF_INET and (socket.sockets[s_idx].proto == 1 or socket.sockets[s_idx].sock_type == socket.SOCK_RAW)) {
        if (dest_addr_ptr == 0 or dest_addr_len < @sizeOf(linux.SockAddrIn)) {
            return errno_mod.toReturn(.EINVAL);
        }
        if (src.len < 8) return errno_mod.toReturn(.EINVAL);
        const sin = uaccess.readStruct(linux.SockAddrIn, dest_addr_ptr) catch return errno_mod.toReturn(.EFAULT);
        var dest_ip: [4]u8 = undefined;
        std.mem.writeInt(u32, &dest_ip, sin.sin_addr, .little);
        const id_be = std.mem.readInt(u16, src[4..6], .little);
        const seq_be = std.mem.readInt(u16, src[6..8], .little);
        const payload = src[8..];
        if (netstack.sendIcmpEchoRequest(dest_ip, id_be, seq_be, payload)) {
            return @intCast(src.len);
        }
        return errno_mod.toReturn(.EIO);
    }

    if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx| {
        const st = tcp.kernelConnStatus(conn_idx);
        if (st.reset or st.timed_out) return errno_mod.toReturn(.ECONNRESET);
        if (st.state != .ESTABLISHED and st.state != .CLOSE_WAIT) return errno_mod.toReturn(.ENOTCONN);

        var sent: usize = 0;
        var wait_iters: usize = 0;
        while (sent < src.len) {
            const w = tcp.kernelSend(conn_idx, src[sent..], timer.getTicks());
            sent += w;
            if (sent >= src.len) break;
            const cur_st = tcp.kernelConnStatus(conn_idx);
            if (cur_st.reset or cur_st.timed_out) {
                return if (sent > 0) @intCast(sent) else errno_mod.toReturn(.ECONNRESET);
            }
            if (cur_st.state != .ESTABLISHED and cur_st.state != .CLOSE_WAIT) {
                return if (sent > 0) @intCast(sent) else errno_mod.toReturn(.EPIPE);
            }
            if (socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
                if (sent == 0) {
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLOUT);
                    return errno_mod.toReturn(.EAGAIN);
                }
                return @intCast(sent);
            }
            if (wait_iters >= 400) {
                return if (sent > 0) @intCast(sent) else errno_mod.toReturn(.ETIMEDOUT);
            }
            wait_iters += 1;
            _ = virtio_net.waitForRxActivity(virtio_net.rxSeq(), 5);
        }
        return @intCast(sent);
    }

    const w = socket.write(s_idx, src) catch |err| return errno_mod.toReturn(err);
    if (socket.sockets[s_idx].peer_idx) |p_idx| {
        task.wakeSocketReadWaiters(p_idx);
    }
    return @intCast(w);
}

noinline fn handleSendto(frame: *SyscallFrame) isize {
    return sendSliceToSocket(task.currentTask(), frame.rdi, frame.rsi, frame.rdx, frame.r8, frame.r9, null);
}

noinline fn recvSliceFromSocket(
    cur_task: *task.Task,
    fd: usize,
    buf_ptr: usize,
    len: usize,
    src_addr_ptr: usize,
    addrlen_ptr: usize,
    flags: u32,
    anc_out: ?*RxAncillary,
) linux.SyscallOutcome {
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return .{ .ret = errno_mod.toReturn(.ENOTSOCK) };
    }
    if (len == 0) return .{ .ret = 0 };
    if (!uaccess.validateUserWrite(buf_ptr, len)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    const is_nonblock = socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0 or (flags & linux.MSG_DONTWAIT) != 0;
    const is_peek = (flags & linux.MSG_PEEK) != 0;
    const sock_ready_mask = linux.EPOLLIN | linux.EPOLLHUP | linux.EPOLLERR | linux.EPOLLRDHUP;

    if (socket.sockets[s_idx].domain == socket.AF_NETLINK) {
        const nl_idx = socket.sockets[s_idx].netlink_idx orelse return .{ .ret = errno_mod.toReturn(.EBADF) };
        const cap_len = @min(len, 16384);
        var nl_stack: [2048]u8 = undefined;
        var nl_heap: ?[]u8 = null;
        defer if (nl_heap) |hb| heap.allocator().free(hb);
        const dst_slice: []u8 = if (cap_len <= nl_stack.len)
            nl_stack[0..cap_len]
        else blk: {
            const hb = heap.allocator().alloc(u8, cap_len) catch return .{ .ret = errno_mod.toReturn(.ENOMEM) };
            nl_heap = hb;
            break :blk hb;
        };
        while (true) {
            if (netlink.recv(nl_idx, dst_slice, is_peek)) |n| {
                uaccess.copyToUser(buf_ptr, dst_slice[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                if (src_addr_ptr != 0 and addrlen_ptr != 0) {
                    const sa = linux.SockAddrNl{ .nl_family = socket.AF_NETLINK, .nl_pid = 0, .nl_groups = 0 };
                    const out_len: u32 = @sizeOf(linux.SockAddrNl);
                    uaccess.writeStruct(linux.SockAddrNl, src_addr_ptr, &sa) catch {};
                    uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
                }
                if ((netlink.pollMask(nl_idx) & linux.EPOLLIN) == 0) {
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                }
                return .{ .ret = @intCast(n) };
            }
            epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
            if (is_nonblock) return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            if (shouldRetryAfterSocketWait(cur_task, .WAITING_SOCK_READ, s_idx, sock_ready_mask)) continue;
            return .block;
        }
    }

    if (socket.sockets[s_idx].domain == socket.AF_PACKET) {
        const pkt_idx = socket.sockets[s_idx].packet_idx orelse return .{ .ret = errno_mod.toReturn(.EBADF) };
        af_packet.ensureTapBoundIfUnbound(pkt_idx);
        const cap_len = @min(len, phy.MAX_JUMBO_WIRE_BYTES);
        var pkt_stack: [2048]u8 = undefined;
        var pkt_heap: ?[]u8 = null;
        defer if (pkt_heap) |hb| heap.allocator().free(hb);
        const dst_slice: []u8 = if (cap_len <= pkt_stack.len)
            pkt_stack[0..cap_len]
        else blk: {
            const hb = heap.allocator().alloc(u8, cap_len) catch return .{ .ret = errno_mod.toReturn(.ENOMEM) };
            pkt_heap = hb;
            break :blk hb;
        };
        while (true) {
            if (comptime builtin.os.tag == .freestanding) {
                if (virtio_net.isPollingMode()) virtio_net.pollRx();
            }
            if (af_packet.recv(pkt_idx, dst_slice, is_peek)) |popped| {
                const copy_n = @min(cap_len, popped.len);
                uaccess.copyToUser(buf_ptr, dst_slice[0..copy_n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                if (src_addr_ptr != 0 and addrlen_ptr != 0) {
                    const out_len: u32 = @sizeOf(linux.SockAddrLl);
                    uaccess.writeStruct(linux.SockAddrLl, src_addr_ptr, &popped.sll) catch {};
                    uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
                }
                if (anc_out) |anc| {
                    anc.* = .{
                        .has_pkt = true,
                        .phy_meta = popped.meta,
                        .sw_ts_ns = popped.sw_ts_ns,
                        .hw_ts_ns = popped.meta.hw_ts_ns,
                        .ifindex = popped.ifindex,
                        .auxdata_enabled = popped.auxdata_enabled,
                        .pkt_len = popped.len,
                        .snap_len = copy_n,
                    };
                }
                if ((af_packet.pollMask(pkt_idx) & linux.EPOLLIN) == 0) {
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                }
                return .{ .ret = @intCast(copy_n) };
            }
            epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
            if (is_nonblock) return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            if (shouldRetryAfterSocketWait(cur_task, .WAITING_SOCK_READ, s_idx, sock_ready_mask)) continue;
            return .block;
        }
    }

    if (socket.sockets[s_idx].state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
        if (socket.sockets[s_idx].state == .CONNECTING) return .{ .ret = errno_mod.toReturn(.EAGAIN) };
    }
    if (socket.sockets[s_idx].shut_rd) {
        return .{ .ret = 0 };
    }
    var kbuf: [4096]u8 = undefined;
    const chunk = @min(len, kbuf.len);

    while (true) {
        if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
            if (virtio_net.isPollingMode()) virtio_net.pollRx();
            var s = &socket.sockets[s_idx];
            if (s.dgram_ready) {
                const rb = s.rx_buf orelse {
                    s.dgram_ready = false;
                    s.rx_count = 0;
                    continue;
                };
                const n = @min(chunk, s.dgram_len);
                uaccess.copyToUser(buf_ptr, rb[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                if (anc_out) |anc| {
                    anc.* = .{
                        .sw_ts_ns = s.last_rx_sw_ts_ns,
                        .hw_ts_ns = s.last_rx_hw_ts_ns,
                        .ifindex = if (s.bound_ifindex != 0) s.bound_ifindex else 1,
                        .src_ip = s.last_rx_ip,
                    };
                }
                if (!is_peek) {
                    s.dgram_ready = false;
                    s.rx_count = 0;
                    epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                }
                if (src_addr_ptr != 0 and addrlen_ptr != 0) {
                    const sin_out = linux.SockAddrIn{
                        .sin_family = socket.AF_INET,
                        .sin_port = std.mem.nativeToBig(u16, s.last_rx_port),
                        .sin_addr = std.mem.readInt(u32, &s.last_rx_ip, .little),
                    };
                    const out_len: u32 = @sizeOf(linux.SockAddrIn);
                    uaccess.writeStruct(linux.SockAddrIn, src_addr_ptr, &sin_out) catch {};
                    uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
                }
                return .{ .ret = @intCast(n) };
            }
            epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
            if (is_nonblock) {
                return .{ .ret = errno_mod.toReturn(.EAGAIN) };
            }
            if (shouldRetryAfterSocketWait(cur_task, .WAITING_SOCK_READ, s_idx, sock_ready_mask)) {
                continue;
            }
            return .block;
        }

        if (socket.sockets[s_idx].domain == socket.AF_INET and (socket.sockets[s_idx].proto == 1 or socket.sockets[s_idx].sock_type == socket.SOCK_RAW)) {
            var tries: usize = 0;
            while (!netstack.hasIcmpReply() and tries < 20) : (tries += 1) {
                _ = virtio_net.waitForRxActivity(virtio_net.rxSeq(), 5);
            }
            var reply_src_ip: [4]u8 = undefined;
            const n = netstack.getIcmpReply(kbuf[0..chunk], &reply_src_ip) orelse {
                if (socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
                    return .{ .ret = errno_mod.toReturn(.EAGAIN) };
                }
                return .{ .ret = errno_mod.toReturn(.ETIMEDOUT) };
            };
            uaccess.copyToUser(buf_ptr, kbuf[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
            if (src_addr_ptr != 0 and addrlen_ptr != 0) {
                const sin_out = linux.SockAddrIn{
                    .sin_family = socket.AF_INET,
                    .sin_port = 0,
                    .sin_addr = std.mem.readInt(u32, &reply_src_ip, .little),
                };
                const out_len: u32 = @sizeOf(linux.SockAddrIn);
                uaccess.writeStruct(linux.SockAddrIn, src_addr_ptr, &sin_out) catch {};
                uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
            }
            return .{ .ret = @intCast(n) };
        }

        if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx| {
            var tries: usize = 0;
            while (true) : (tries += 1) {
                switch (tcp.kernelRecv(conn_idx, kbuf[0..chunk])) {
                    .bytes => |n| {
                        uaccess.copyToUser(buf_ptr, kbuf[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                        const cur_st = tcp.kernelConnStatus(conn_idx);
                        if (cur_st.rx_len == 0 and !cur_st.peer_fin and cur_st.state != .CLOSED) {
                            epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                        }
                        if (src_addr_ptr != 0 and addrlen_ptr != 0) {
                            const sin_out = linux.SockAddrIn{
                                .sin_family = socket.AF_INET,
                                .sin_port = std.mem.nativeToBig(u16, socket.sockets[s_idx].peer_port),
                                .sin_addr = std.mem.readInt(u32, &socket.sockets[s_idx].peer_ip, .little),
                            };
                            const out_len: u32 = @sizeOf(linux.SockAddrIn);
                            uaccess.writeStruct(linux.SockAddrIn, src_addr_ptr, &sin_out) catch {};
                            uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
                        }
                        return .{ .ret = @intCast(n) };
                    },
                    .eof => return .{ .ret = 0 },
                    .reset => return .{ .ret = errno_mod.toReturn(.ECONNRESET) },
                    .would_block => {
                        epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                        if (is_nonblock) {
                            return .{ .ret = errno_mod.toReturn(.EAGAIN) };
                        }
                        if (tries >= 400) return .{ .ret = errno_mod.toReturn(.ETIMEDOUT) };
                        _ = virtio_net.waitForRxActivity(virtio_net.rxSeq(), 5);
                    },
                }
            }
        }

        const r = socket.read(s_idx, kbuf[0..chunk]);
        switch (r) {
            .bytes => |n| {
                uaccess.copyToUser(buf_ptr, kbuf[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                if (src_addr_ptr != 0 and addrlen_ptr != 0 and socket.sockets[s_idx].domain == socket.AF_INET) {
                    const peer_port = if (socket.sockets[s_idx].peer_idx) |p| socket.sockets[p].bound_port else 0;
                    const sin_out = linux.SockAddrIn{
                        .sin_family = socket.AF_INET,
                        .sin_port = std.mem.nativeToBig(u16, peer_port),
                        .sin_addr = 0x0100007F,
                    };
                    const out_len: u32 = @sizeOf(linux.SockAddrIn);
                    uaccess.writeStruct(linux.SockAddrIn, src_addr_ptr, &sin_out) catch {};
                    uaccess.writeStruct(u32, addrlen_ptr, &out_len) catch {};
                }
                return .{ .ret = @intCast(n) };
            },
            .eof => return .{ .ret = 0 },
            .would_block => {
                epoll.clearEdgeForObject(.SOCKET, s_idx, linux.EPOLLIN);
                if (is_nonblock) {
                    return .{ .ret = errno_mod.toReturn(.EAGAIN) };
                }
                if (shouldRetryAfterSocketWait(cur_task, .WAITING_SOCK_READ, s_idx, sock_ready_mask)) {
                    continue;
                }
                return .block;
            },
        }
    }
}

noinline fn handleRecvfrom(frame: *SyscallFrame) linux.SyscallOutcome {
    return recvSliceFromSocket(task.currentTask(), frame.rdi, frame.rsi, frame.rdx, frame.r8, frame.r9, @truncate(frame.r10), null);
}

noinline fn handleSendmsg(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const fd = frame.rdi;
    const msg_ptr = frame.rsi;
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const msg = uaccess.readStruct(linux.LinuxMsghdr, msg_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (msg.msg_iovlen > 64) return errno_mod.toReturn(.EINVAL);
    const cmsg_data = parseSendCmsgs(msg.msg_control, msg.msg_controllen) catch return errno_mod.toReturn(.EFAULT);

    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    if (msg.msg_iovlen == 0) {
        if (socket.sockets[s_idx].domain == socket.AF_PACKET or socket.sockets[s_idx].domain == socket.AF_XDP) {
            return sendSliceToSocket(cur_task, fd, 0, 0, msg.msg_name, msg.msg_namelen, cmsg_data);
        }
        return 0;
    }
    const iov_bytes = std.math.mul(usize, msg.msg_iovlen, @sizeOf(linux.LinuxIovec)) catch return errno_mod.toReturn(.EINVAL);
    if (!uaccess.validateUserRead(msg.msg_iov, iov_bytes)) {
        return errno_mod.toReturn(.EFAULT);
    }

    // For multi-iovec datagram/packet/netlink sends, coalesce into one frame when iovlen > 1
    if (msg.msg_iovlen > 1 and (socket.sockets[s_idx].domain == socket.AF_PACKET or socket.sockets[s_idx].domain == socket.AF_NETLINK)) {
        var total_len: usize = 0;
        var k: usize = 0;
        while (k < msg.msg_iovlen) : (k += 1) {
            const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + k * @sizeOf(linux.LinuxIovec)) catch return errno_mod.toReturn(.EFAULT);
            total_len = std.math.add(usize, total_len, iov.iov_len) catch return errno_mod.toReturn(.EINVAL);
        }
        if (total_len == 0) {
            return sendSliceToSocket(cur_task, fd, 0, 0, msg.msg_name, msg.msg_namelen, cmsg_data);
        }
        if (total_len > 16384) return errno_mod.toReturn(.EINVAL);
        const coal = heap.allocator().alloc(u8, total_len) catch return errno_mod.toReturn(.ENOMEM);
        defer heap.allocator().free(coal);
        var off: usize = 0;
        k = 0;
        while (k < msg.msg_iovlen) : (k += 1) {
            const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + k * @sizeOf(linux.LinuxIovec)) catch return errno_mod.toReturn(.EFAULT);
            if (iov.iov_len == 0) continue;
            uaccess.copyFromUser(coal[off .. off + iov.iov_len], iov.iov_base) catch return errno_mod.toReturn(.EFAULT);
            off += iov.iov_len;
        }
        if (socket.sockets[s_idx].domain == socket.AF_NETLINK) {
            const nl_idx = socket.sockets[s_idx].netlink_idx orelse return errno_mod.toReturn(.EBADF);
            const n = netlink.handleRequest(nl_idx, coal) catch |err| return errno_mod.toReturn(err);
            task.wakeSocketReadWaiters(s_idx);
            task.wakeEpollWaiters();
            return @intCast(n);
        }
        const pkt_idx = socket.sockets[s_idx].packet_idx orelse return errno_mod.toReturn(.EBADF);
        var dest_sll: ?linux.SockAddrLl = null;
        if (msg.msg_name != 0 and msg.msg_namelen >= @sizeOf(linux.SockAddrLl)) {
            dest_sll = uaccess.readStruct(linux.SockAddrLl, msg.msg_name) catch return errno_mod.toReturn(.EFAULT);
        }
        const n = af_packet.send(pkt_idx, coal, dest_sll, cmsg_data.phy_meta, socket.sockets[s_idx].so_nofcs) catch |err| return errno_mod.toReturn(err);
        return @intCast(n);
    }

    var total: usize = 0;
    var i: usize = 0;
    while (i < msg.msg_iovlen) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + i * @sizeOf(linux.LinuxIovec)) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        if (iov.iov_len == 0) continue;
        const r = sendSliceToSocket(cur_task, fd, iov.iov_base, iov.iov_len, msg.msg_name, msg.msg_namelen, cmsg_data);
        if (r < 0) {
            return if (total > 0) @intCast(total) else r;
        }
        total += @intCast(r);
        if (r < iov.iov_len) break;
    }
    return @intCast(total);
}

noinline fn handleRecvmsg(frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    const fd = frame.rdi;
    const msg_ptr = frame.rsi;
    const msg_call_flags: u32 = @truncate(frame.rdx);
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return .{ .ret = errno_mod.toReturn(.EBADF) };
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return .{ .ret = errno_mod.toReturn(.ENOTSOCK) };
    }
    if (!uaccess.validateUserWrite(msg_ptr, @sizeOf(linux.LinuxMsghdr))) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }
    var msg = uaccess.readStruct(linux.LinuxMsghdr, msg_ptr) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
    if (msg.msg_iovlen > 64) return .{ .ret = errno_mod.toReturn(.EINVAL) };
    if (msg.msg_iovlen == 0) {
        msg.msg_flags = 0;
        msg.msg_controllen = 0;
        uaccess.writeStruct(linux.LinuxMsghdr, msg_ptr, &msg) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        return .{ .ret = 0 };
    }
    const iov_bytes = std.math.mul(usize, msg.msg_iovlen, @sizeOf(linux.LinuxIovec)) catch return .{ .ret = errno_mod.toReturn(.EINVAL) };
    if (!uaccess.validateUserRead(msg.msg_iov, iov_bytes)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    const addrlen_user_ptr: usize = if (msg.msg_name != 0) msg_ptr + @offsetOf(linux.LinuxMsghdr, "msg_namelen") else 0;
    var anc = RxAncillary{};
    var total: usize = 0;
    var i: usize = 0;
    while (i < msg.msg_iovlen) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + i * @sizeOf(linux.LinuxIovec)) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        if (iov.iov_len == 0) continue;
        const a_ptr = if (total == 0) msg.msg_name else 0;
        const al_ptr = if (total == 0) addrlen_user_ptr else 0;
        const out = recvSliceFromSocket(cur_task, fd, iov.iov_base, iov.iov_len, a_ptr, al_ptr, msg_call_flags, if (total == 0) &anc else null);
        switch (out) {
            .block => {
                if (total == 0) return .block;
                break;
            },
            .switch_frame => |sf| return .{ .switch_frame = sf },
            .ret => |r| {
                if (r < 0) {
                    if (total > 0) break;
                    return .{ .ret = r };
                }
                if (r == 0) break;
                total += @intCast(r);
                if (r < iov.iov_len) break;
                if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM or
                    socket.sockets[s_idx].domain == socket.AF_PACKET or
                    socket.sockets[s_idx].domain == socket.AF_NETLINK)
                {
                    break;
                }
            },
        }
    }

    var cw = CmsgWriter{
        .user_base = msg.msg_control,
        .cap = msg.msg_controllen,
    };
    if (msg.msg_control != 0 and msg.msg_controllen > 0) {
        const sock = &socket.sockets[s_idx];
        if (sock.so_timestamping != 0) {
            writeTimestampingCmsg(&cw, sock.so_timestamping, anc.sw_ts_ns, anc.hw_ts_ns);
        }
        if (anc.has_pkt) {
            if (anc.auxdata_enabled) {
                const aux = linux.TpacketAuxdata{
                    .tp_status = linux.TP_STATUS_USER,
                    .tp_len = @intCast(anc.pkt_len),
                    .tp_snaplen = @intCast(anc.snap_len),
                    .tp_mac = 0,
                    .tp_net = if (anc.snap_len >= 14) 14 else 0,
                };
                cw.append(socket.SOL_PACKET, @intCast(linux.PACKET_AUXDATA), std.mem.asBytes(&aux));
            }
            if (anc.phy_meta.magic == phy.PHY_META_MAGIC) {
                cw.append(socket.SOL_PACKET, linux.SCM_TINUX_PHY_META, std.mem.asBytes(&anc.phy_meta));
            }
        } else if (sock.ip_pktinfo and sock.domain == socket.AF_INET) {
            const info = linux.InPktInfo{
                .ipi_ifindex = @intCast(anc.ifindex),
                .ipi_spec_dst = std.mem.readInt(u32, &anc.src_ip, .little),
                .ipi_addr = std.mem.readInt(u32, &anc.src_ip, .little),
            };
            cw.append(socket.SOL_IP, @intCast(linux.IP_PKTINFO), std.mem.asBytes(&info));
        }
    }

    const out_ctrl_len: usize = cw.pos;
    const out_flags: i32 = if (cw.trunc) linux.MSG_CTRUNC else 0;
    uaccess.writeStruct(usize, msg_ptr + @offsetOf(linux.LinuxMsghdr, "msg_controllen"), &out_ctrl_len) catch {};
    uaccess.writeStruct(i32, msg_ptr + @offsetOf(linux.LinuxMsghdr, "msg_flags"), &out_flags) catch {};
    return .{ .ret = @intCast(total) };
}

noinline fn handleShutdown(fd: usize, how: usize) isize {
    const cur_task = task.currentTask();
    if (how > socket.SHUT_RDWR) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    if (how == socket.SHUT_RD or how == socket.SHUT_RDWR) {
        socket.sockets[s_idx].shut_rd = true;
    }
    if (how == socket.SHUT_WR or how == socket.SHUT_RDWR) {
        socket.sockets[s_idx].shut_wr = true;
    }

    if (socket.sockets[s_idx].tcp_conn_idx) |conn_idx| {
        if (how == socket.SHUT_WR or how == socket.SHUT_RDWR) {
            tcp.kernelShutdownWrite(conn_idx, timer.getTicks());
        }
        task.wakeSocketReadWaiters(s_idx);
        task.wakeEpollWaiters();
        return 0;
    }
    if (socket.sockets[s_idx].state != .CONNECTED or socket.sockets[s_idx].peer_idx == null) {
        return errno_mod.toReturn(.ENOTCONN);
    }
    if (how == socket.SHUT_WR or how == socket.SHUT_RDWR) {
        const p_idx = socket.sockets[s_idx].peer_idx.?;
        if (p_idx < socket.MAX_SOCKETS and socket.sockets[p_idx].in_use) {
            socket.sockets[p_idx].peer_closed = true;
            task.wakeSocketReadWaiters(p_idx);
        }
    }
    task.wakeSocketReadWaiters(s_idx);
    task.wakeEpollWaiters();
    return 0;
}

noinline fn handleGetSockOrPeerName(is_peer: bool, fd: usize, addr_ptr: usize, addr_len_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    if (socket.sockets[s_idx].tcp_conn_idx != null and socket.sockets[s_idx].domain == socket.AF_INET) {
        if (is_peer and socket.sockets[s_idx].state != .CONNECTED) {
            return errno_mod.toReturn(.ENOTCONN);
        }
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockAddrIn)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        const ip_bytes = if (is_peer) socket.sockets[s_idx].peer_ip else netstack.getLocalIp();
        const port_host = if (is_peer) socket.sockets[s_idx].peer_port else socket.sockets[s_idx].bound_port;
        const sin = linux.SockAddrIn{
            .sin_family = socket.AF_INET,
            .sin_port = std.mem.nativeToBig(u16, port_host),
            .sin_addr = std.mem.readInt(u32, &ip_bytes, .little),
        };
        const out_len: u32 = @sizeOf(linux.SockAddrIn);
        uaccess.writeStruct(linux.SockAddrIn, addr_ptr, &sin) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    }
    var target_idx = s_idx;
    if (is_peer) {
        if (socket.sockets[s_idx].state != .CONNECTED or socket.sockets[s_idx].peer_idx == null) {
            return errno_mod.toReturn(.ENOTCONN);
        }
        target_idx = socket.sockets[s_idx].peer_idx.?;
    }

    const dom = socket.sockets[s_idx].domain;
    if (dom == socket.AF_INET) {
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockAddrIn)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        const sin = linux.SockAddrIn{
            .sin_family = socket.AF_INET,
            .sin_port = std.mem.nativeToBig(u16, socket.sockets[target_idx].bound_port),
            .sin_addr = 0x0100007F,
        };
        const out_len: u32 = @sizeOf(linux.SockAddrIn);
        uaccess.writeStruct(linux.SockAddrIn, addr_ptr, &sin) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    } else if (dom == socket.AF_UNIX) {
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockAddrUn)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        var sun = linux.SockAddrUn{ .sun_family = socket.AF_UNIX };
        const p_len = socket.sockets[target_idx].bound_path_len;
        @memcpy(sun.sun_path[0..p_len], socket.sockets[target_idx].bound_path[0..p_len]);
        const out_len: u32 = @sizeOf(linux.SockAddrUn);
        uaccess.writeStruct(linux.SockAddrUn, addr_ptr, &sun) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    } else if (dom == socket.AF_NETLINK and !is_peer) {
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockAddrNl)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        const nl_idx = socket.sockets[s_idx].netlink_idx orelse return errno_mod.toReturn(.EBADF);
        const sa = netlink.getAddr(nl_idx);
        const out_len: u32 = @sizeOf(linux.SockAddrNl);
        uaccess.writeStruct(linux.SockAddrNl, addr_ptr, &sa) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    } else if (dom == socket.AF_PACKET and !is_peer) {
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockAddrLl)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        const pkt_idx = socket.sockets[s_idx].packet_idx orelse return errno_mod.toReturn(.EBADF);
        const sll = af_packet.getAddr(pkt_idx);
        const out_len: u32 = @sizeOf(linux.SockAddrLl);
        uaccess.writeStruct(linux.SockAddrLl, addr_ptr, &sll) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    } else if (dom == socket.AF_XDP and !is_peer) {
        if (!uaccess.validateUserWrite(addr_ptr, @sizeOf(linux.SockaddrXdp)) or !uaccess.validateUserWrite(addr_len_ptr, 4)) {
            return errno_mod.toReturn(.EFAULT);
        }
        const x_idx = socket.sockets[s_idx].xdp_idx orelse return errno_mod.toReturn(.EBADF);
        const sxdp = af_xdp.getAddr(x_idx);
        const out_len: u32 = @sizeOf(linux.SockaddrXdp);
        uaccess.writeStruct(linux.SockaddrXdp, addr_ptr, &sxdp) catch return errno_mod.toReturn(.EFAULT);
        uaccess.writeStruct(u32, addr_len_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    }
    return errno_mod.toReturn(.EINVAL);
}

noinline fn handleSocketpair(domain: u16, type_arg: u64, sv_ptr: usize) isize {
    const cur_task = task.currentTask();
    const base_type: u32 = @truncate(type_arg & 0xFF);
    const flags: u32 = @truncate(type_arg & ~@as(u64, 0xFF));
    const is_nonblock = (flags & socket.SOCK_NONBLOCK) != 0;
    const is_cloexec = (flags & socket.SOCK_CLOEXEC) != 0;

    if (domain != socket.AF_UNIX) {
        return errno_mod.toReturn(.EOPNOTSUPP);
    }
    if (!uaccess.validateUserWrite(sv_ptr, 8)) {
        return errno_mod.toReturn(.EFAULT);
    }
    const pair = socket.socketpair(domain, base_type, is_nonblock) catch |err| {
        return errno_mod.toReturn(err);
    };
    const fd0 = vfs.allocFd(&cur_task.fd_table, 0) orelse {
        _ = socket.close(pair[0]);
        _ = socket.close(pair[1]);
        return errno_mod.toReturn(.EMFILE);
    };
    cur_task.fd_table[fd0] = .{
        .kind = .SOCKET,
        .node_idx = pair[0],
        .sock_idx = pair[0],
        .cloexec = is_cloexec,
        .flags = if (is_nonblock) vfs.O_NONBLOCK else 0,
        .ops = &sys_fs.SOCKET_OPS,
    };
    const fd1 = vfs.allocFd(&cur_task.fd_table, fd0 + 1) orelse {
        cur_task.fd_table[fd0] = .{};
        _ = socket.close(pair[0]);
        _ = socket.close(pair[1]);
        return errno_mod.toReturn(.EMFILE);
    };
    cur_task.fd_table[fd1] = .{
        .kind = .SOCKET,
        .node_idx = pair[1],
        .sock_idx = pair[1],
        .cloexec = is_cloexec,
        .flags = if (is_nonblock) vfs.O_NONBLOCK else 0,
        .ops = &sys_fs.SOCKET_OPS,
    };
    const out_sv = [2]i32{ @intCast(fd0), @intCast(fd1) };
    uaccess.writeStruct([2]i32, sv_ptr, &out_sv) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleSockopt(num: u64, frame: *SyscallFrame) isize {
    const fd = frame.rdi;
    const level: u32 = @truncate(frame.rsi);
    const optname: u32 = @truncate(frame.rdx);
    const optval = frame.r10;
    const optlen_or_ptr = frame.r8;

    const cur_task = task.currentTask();
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
    var s = &socket.sockets[s_idx];

    if (num == linux.SYS_SETSOCKOPT) {
        const optlen: usize = optlen_or_ptr;
        if (optlen > 4096) return errno_mod.toReturn(.EINVAL);
        var opt_buf: [256]u8 = @splat(0);
        const copy_len = @min(optlen, opt_buf.len);
        if (copy_len > 0) {
            if (optval == 0) return errno_mod.toReturn(.EFAULT);
            uaccess.copyFromUser(opt_buf[0..copy_len], optval) catch return errno_mod.toReturn(.EFAULT);
        }
        const opt_slice = opt_buf[0..copy_len];

        if (level == socket.SOL_SOCKET) {
            switch (optname) {
                socket.SO_BINDTODEVICE => {
                    var n: usize = 0;
                    while (n < opt_slice.len and opt_slice[n] != 0) : (n += 1) {}
                    if (n == 0) {
                        s.bound_ifindex = 0;
                        return 0;
                    }
                    netdev.ensureInit();
                    const d_idx = netdev.lookupByName(opt_slice[0..n]) orelse return errno_mod.toReturn(.ENODEV);
                    s.bound_ifindex = netdev.getConst(d_idx).?.ifindex;
                    return 0;
                },
                socket.SO_TXTIME => {
                    if (opt_slice.len >= @sizeOf(linux.SockTxtime)) {
                        const tx = @as(*align(1) const linux.SockTxtime, @ptrCast(opt_slice.ptr)).*;
                        s.so_txtime = true;
                        s.txtime_clockid = tx.clockid;
                        s.txtime_flags = tx.flags;
                        return 0;
                    }
                    if (opt_slice.len >= 4) {
                        const v = std.mem.readInt(i32, opt_slice[0..4], .little);
                        s.so_txtime = (v != 0);
                        return 0;
                    }
                    return errno_mod.toReturn(.EINVAL);
                },
                socket.SO_RCVTIMEO, socket.SO_SNDTIMEO => {
                    if (opt_slice.len < @sizeOf(linux.LinuxTimeval)) return errno_mod.toReturn(.EINVAL);
                    const tv = @as(*align(1) const linux.LinuxTimeval, @ptrCast(opt_slice.ptr)).*;
                    if (tv.tv_sec < 0 or tv.tv_usec < 0 or tv.tv_usec >= 1_000_000) return errno_mod.toReturn(.EINVAL);
                    const ns: u64 = @as(u64, @intCast(tv.tv_sec)) * clock.NS_PER_SEC + @as(u64, @intCast(tv.tv_usec)) * 1000;
                    if (optname == socket.SO_RCVTIMEO) s.rcvtimeo_ns = ns else s.sndtimeo_ns = ns;
                    return 0;
                },
                else => {
                    if (opt_slice.len < 4) return errno_mod.toReturn(.EINVAL);
                    const val = std.mem.readInt(i32, opt_slice[0..4], .little);
                    switch (optname) {
                        socket.SO_REUSEADDR => s.so_reuseaddr = (val != 0),
                        socket.SO_REUSEPORT => s.so_reuseport = (val != 0),
                        socket.SO_KEEPALIVE => s.so_keepalive = (val != 0),
                        socket.SO_TIMESTAMPING => s.so_timestamping = @bitCast(val),
                        socket.SO_NOFCS => {
                            s.so_nofcs = (val != 0);
                            if (s.packet_idx) |pkt_idx| {
                                var m: u32 = 0;
                                _ = af_packet.getSockopt(pkt_idx, linux.PACKET_TINUX_PHY_MODE, std.mem.asBytes(&m)) catch {};
                                if (s.so_nofcs) m |= phy.PHY_MODE_TX_RAW_FCS else m &= ~phy.PHY_MODE_TX_RAW_FCS;
                                af_packet.setSockopt(pkt_idx, linux.PACKET_TINUX_PHY_MODE, std.mem.asBytes(&m), s.so_nofcs) catch {};
                            }
                        },
                        socket.SO_SNDBUF, socket.SO_RCVBUF => {},
                        else => return errno_mod.toReturn(.ENOPROTOOPT),
                    }
                    return 0;
                },
            }
        } else if (level == socket.SOL_IP) {
            if (opt_slice.len < 4) return errno_mod.toReturn(.EINVAL);
            const val = std.mem.readInt(i32, opt_slice[0..4], .little);
            switch (optname) {
                socket.IP_TTL => {
                    if (val < 1 or val > 255) return errno_mod.toReturn(.EINVAL);
                    s.ip_ttl = @intCast(val);
                    return 0;
                },
                socket.IP_PKTINFO => {
                    s.ip_pktinfo = (val != 0);
                    return 0;
                },
                else => return errno_mod.toReturn(.ENOPROTOOPT),
            }
        } else if (level == socket.IPPROTO_TCP) {
            if (opt_slice.len < 4) return errno_mod.toReturn(.EINVAL);
            const val = std.mem.readInt(i32, opt_slice[0..4], .little);
            switch (optname) {
                socket.TCP_NODELAY => {
                    s.tcp_nodelay = (val != 0);
                    return 0;
                },
                0x7F01 => {
                    if (s.tcp_conn_idx) |conn_idx| {
                        tcp.kernelSetDropNextTxData(conn_idx, @bitCast(val));
                        return 0;
                    }
                    return errno_mod.toReturn(.EINVAL);
                },
                else => return errno_mod.toReturn(.ENOPROTOOPT),
            }
        } else if (level == socket.SOL_PACKET) {
            const pkt_idx = s.packet_idx orelse return errno_mod.toReturn(.ENOPROTOOPT);
            af_packet.setSockopt(pkt_idx, optname, opt_slice, s.so_nofcs) catch |err| return errno_mod.toReturn(err);
            return 0;
        } else if (level == socket.SOL_XDP) {
            const x_idx = s.xdp_idx orelse return errno_mod.toReturn(.ENOPROTOOPT);
            af_xdp.setSockopt(x_idx, optname, opt_slice) catch |err| return errno_mod.toReturn(err);
            return 0;
        }
        return errno_mod.toReturn(.ENOPROTOOPT);
    }

    // SYS_GETSOCKOPT
    if (optval == 0 or optlen_or_ptr == 0) return errno_mod.toReturn(.EFAULT);
    const caller_len = uaccess.readStruct(u32, optlen_or_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (s.state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
    }

    if (level == socket.SOL_PACKET) {
        var out_buf: [64]u8 = @splat(0);
        const cap_len = @min(@as(usize, caller_len), out_buf.len);
        if (s.packet_idx) |pkt_idx| {
            const written = af_packet.getSockopt(pkt_idx, optname, out_buf[0..cap_len]) catch |err| return errno_mod.toReturn(err);
            uaccess.copyToUser(optval, out_buf[0..written]) catch return errno_mod.toReturn(.EFAULT);
            const wl: u32 = @intCast(written);
            uaccess.writeStruct(u32, optlen_or_ptr, &wl) catch return errno_mod.toReturn(.EFAULT);
            return 0;
        }
        if (optname == linux.PACKET_TINUX_PHY_CAP and s.xdp_idx != null) {
            if (caller_len < @sizeOf(phy.TinuxPhyCap)) return errno_mod.toReturn(.EINVAL);
            const cap = phy.TinuxPhyCap{};
            uaccess.writeStruct(phy.TinuxPhyCap, optval, &cap) catch return errno_mod.toReturn(.EFAULT);
            const wl: u32 = @sizeOf(phy.TinuxPhyCap);
            uaccess.writeStruct(u32, optlen_or_ptr, &wl) catch return errno_mod.toReturn(.EFAULT);
            return 0;
        }
        return errno_mod.toReturn(.ENOPROTOOPT);
    }
    if (level == socket.SOL_XDP) {
        const x_idx = s.xdp_idx orelse return errno_mod.toReturn(.ENOPROTOOPT);
        var out_buf: [160]u8 = @splat(0);
        const cap_len = @min(@as(usize, caller_len), out_buf.len);
        const written = af_xdp.getSockopt(x_idx, optname, out_buf[0..cap_len]) catch |err| return errno_mod.toReturn(err);
        uaccess.copyToUser(optval, out_buf[0..written]) catch return errno_mod.toReturn(.EFAULT);
        const wl: u32 = @intCast(written);
        uaccess.writeStruct(u32, optlen_or_ptr, &wl) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    }

    if (caller_len < 4) return errno_mod.toReturn(.EINVAL);
    if (level == socket.SOL_SOCKET and optname == socket.SO_TXTIME) {
        if (caller_len >= @sizeOf(linux.SockTxtime)) {
            const tx = linux.SockTxtime{ .clockid = s.txtime_clockid, .flags = s.txtime_flags };
            uaccess.writeStruct(linux.SockTxtime, optval, &tx) catch return errno_mod.toReturn(.EFAULT);
            const wl: u32 = @sizeOf(linux.SockTxtime);
            uaccess.writeStruct(u32, optlen_or_ptr, &wl) catch return errno_mod.toReturn(.EFAULT);
            return 0;
        }
    }
    if (level == socket.SOL_SOCKET and (optname == socket.SO_RCVTIMEO or optname == socket.SO_SNDTIMEO)) {
        if (caller_len < @sizeOf(linux.LinuxTimeval)) return errno_mod.toReturn(.EINVAL);
        const ns = if (optname == socket.SO_RCVTIMEO) s.rcvtimeo_ns else s.sndtimeo_ns;
        const tv = linux.LinuxTimeval{
            .tv_sec = @intCast(ns / clock.NS_PER_SEC),
            .tv_usec = @intCast((ns % clock.NS_PER_SEC) / 1000),
        };
        uaccess.writeStruct(linux.LinuxTimeval, optval, &tv) catch return errno_mod.toReturn(.EFAULT);
        const wl: u32 = @sizeOf(linux.LinuxTimeval);
        uaccess.writeStruct(u32, optlen_or_ptr, &wl) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    }

    var out_val: i32 = 0;
    if (level == socket.SOL_SOCKET) {
        out_val = switch (optname) {
            socket.SO_REUSEADDR => @intFromBool(s.so_reuseaddr),
            socket.SO_REUSEPORT => @intFromBool(s.so_reuseport),
            socket.SO_TYPE => @intCast(s.sock_type),
            socket.SO_ERROR => blk: {
                const e = s.so_error;
                s.so_error = 0;
                break :blk e;
            },
            socket.SO_SNDBUF => @intCast(tcp.TCP_TX_BUF_SIZE),
            socket.SO_RCVBUF => @intCast(tcp.TCP_RX_BUF_SIZE),
            socket.SO_KEEPALIVE => @intFromBool(s.so_keepalive),
            socket.SO_ACCEPTCONN => @intFromBool(s.state == .LISTENING),
            socket.SO_TIMESTAMPING => @bitCast(s.so_timestamping),
            socket.SO_NOFCS => @intFromBool(s.so_nofcs),
            socket.SO_TXTIME => @intFromBool(s.so_txtime),
            else => return errno_mod.toReturn(.ENOPROTOOPT),
        };
    } else if (level == socket.SOL_IP) {
        out_val = switch (optname) {
            socket.IP_TTL => @intCast(s.ip_ttl),
            socket.IP_PKTINFO => @intFromBool(s.ip_pktinfo),
            else => return errno_mod.toReturn(.ENOPROTOOPT),
        };
    } else if (level == socket.IPPROTO_TCP) {
        out_val = switch (optname) {
            socket.TCP_NODELAY => @intFromBool(s.tcp_nodelay),
            else => return errno_mod.toReturn(.ENOPROTOOPT),
        };
    } else {
        return errno_mod.toReturn(.ENOPROTOOPT);
    }

    const out_len: u32 = 4;
    uaccess.writeStruct(i32, optval, &out_val) catch return errno_mod.toReturn(.EFAULT);
    uaccess.writeStruct(u32, optlen_or_ptr, &out_len) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_SOCKET => .{ .ret = handleSocket(@truncate(frame.rdi), frame.rsi, frame.rdx) },
        linux.SYS_BIND => .{ .ret = handleBind(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_LISTEN => .{ .ret = handleListen(frame.rdi) },
        linux.SYS_ACCEPT, linux.SYS_ACCEPT4 => handleAccept(num, frame),
        linux.SYS_CONNECT => .{ .ret = handleConnect(frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_SENDTO => .{ .ret = handleSendto(frame) },
        linux.SYS_RECVFROM => handleRecvfrom(frame),
        linux.SYS_SENDMSG => .{ .ret = handleSendmsg(frame) },
        linux.SYS_RECVMSG => handleRecvmsg(frame),
        linux.SYS_SHUTDOWN => .{ .ret = handleShutdown(frame.rdi, frame.rsi) },
        linux.SYS_GETSOCKNAME => .{ .ret = handleGetSockOrPeerName(false, frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_GETPEERNAME => .{ .ret = handleGetSockOrPeerName(true, frame.rdi, frame.rsi, frame.rdx) },
        linux.SYS_SOCKETPAIR => .{ .ret = handleSocketpair(@truncate(frame.rdi), frame.rsi, frame.r10) },
        linux.SYS_SETSOCKOPT, linux.SYS_GETSOCKOPT => .{ .ret = handleSockopt(num, frame) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
