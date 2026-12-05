// Linux personality BSD socket and networking syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const timer = @import("../../drivers/timer.zig");
const uaccess = @import("../../mm/uaccess.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const vfs = @import("../../fs/vfs.zig");
const procfs = @import("../../fs/procfs.zig");
const socket = @import("../../net/socket.zig");
const netstack = @import("../../net/netstack.zig");
const tcp = @import("../../net/tcp.zig");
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

    if (domain != socket.AF_UNIX and domain != socket.AF_INET) {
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

    const s_idx = socket.alloc(domain, base_type, is_nonblock) orelse return errno_mod.toReturn(.ENOBUFS);
    socket.sockets[s_idx].proto = proto;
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
                cur_task.fd_table[new_fd] = .{
                    .kind = .SOCKET,
                    .node_idx = conn_idx,
                    .sock_idx = conn_idx,
                    .cloexec = is_cloexec,
                    .flags = if (child_nonblock) vfs.O_NONBLOCK else 0,
                    .ops = &sys_fs.SOCKET_OPS,
                };
                socket.sockets[conn_idx].nonblock = child_nonblock;
                writePeerSockAddr(conn_idx, addr_ptr, addr_len_ptr);
                return .{ .ret = @intCast(new_fd) };
            }
            _ = socket.close(conn_idx);
            return .{ .ret = errno_mod.toReturn(.EMFILE) };
        }
        if (listener_nonblock) {
            return .{ .ret = errno_mod.toReturn(.EAGAIN) };
        }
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

noinline fn sendSliceToSocket(
    cur_task: *task.Task,
    fd: usize,
    buf_ptr: usize,
    len: usize,
    dest_addr_ptr: usize,
    dest_addr_len: usize,
) isize {
    if (fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[fd].kind == .UNUSED) {
        return errno_mod.toReturn(.EBADF);
    }
    if (cur_task.fd_table[fd].kind != .SOCKET) {
        return errno_mod.toReturn(.ENOTSOCK);
    }
    if (len == 0) return 0;
    if (!uaccess.validateUserRead(buf_ptr, len)) {
        return errno_mod.toReturn(.EFAULT);
    }

    const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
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
            if (socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
                return if (sent > 0) @intCast(sent) else errno_mod.toReturn(.EAGAIN);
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
    return sendSliceToSocket(task.currentTask(), frame.rdi, frame.rsi, frame.rdx, frame.r8, frame.r9);
}

noinline fn recvSliceFromSocket(
    cur_task: *task.Task,
    fd: usize,
    buf_ptr: usize,
    len: usize,
    src_addr_ptr: usize,
    addrlen_ptr: usize,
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
    if (socket.sockets[s_idx].state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
        if (socket.sockets[s_idx].state == .CONNECTING) return .{ .ret = errno_mod.toReturn(.EAGAIN) };
    }
    if (socket.sockets[s_idx].shut_rd) {
        return .{ .ret = 0 };
    }
    var kbuf: [4096]u8 = undefined;
    const chunk = @min(len, kbuf.len);

    const sock_ready_mask = linux.EPOLLIN | linux.EPOLLHUP | linux.EPOLLERR | linux.EPOLLRDHUP;
    while (true) {
        if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM and socket.sockets[s_idx].proto != 1) {
            if (virtio_net.isPollingMode()) virtio_net.pollRx();
            var s = &socket.sockets[s_idx];
            if (s.dgram_ready) {
                const n = @min(chunk, s.dgram_len);
                uaccess.copyToUser(buf_ptr, s.rx_buf[0..n]) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                s.dgram_ready = false;
                s.rx_count = 0;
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
            if (s.nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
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
                        if (socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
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
                if (socket.sockets[s_idx].nonblock or (cur_task.fd_table[fd].flags & vfs.O_NONBLOCK) != 0) {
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
    return recvSliceFromSocket(task.currentTask(), frame.rdi, frame.rsi, frame.rdx, frame.r8, frame.r9);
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
    if (msg.msg_iovlen == 0) return 0;
    const iov_bytes = std.math.mul(usize, msg.msg_iovlen, @sizeOf(linux.LinuxIovec)) catch return errno_mod.toReturn(.EINVAL);
    if (!uaccess.validateUserRead(msg.msg_iov, iov_bytes)) {
        return errno_mod.toReturn(.EFAULT);
    }

    var total: usize = 0;
    var i: usize = 0;
    while (i < msg.msg_iovlen) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + i * @sizeOf(linux.LinuxIovec)) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        if (iov.iov_len == 0) continue;
        const r = sendSliceToSocket(cur_task, fd, iov.iov_base, iov.iov_len, msg.msg_name, msg.msg_namelen);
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
        uaccess.writeStruct(linux.LinuxMsghdr, msg_ptr, &msg) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
        return .{ .ret = 0 };
    }
    const iov_bytes = std.math.mul(usize, msg.msg_iovlen, @sizeOf(linux.LinuxIovec)) catch return .{ .ret = errno_mod.toReturn(.EINVAL) };
    if (!uaccess.validateUserRead(msg.msg_iov, iov_bytes)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const addrlen_user_ptr: usize = if (msg.msg_name != 0) msg_ptr + @offsetOf(linux.LinuxMsghdr, "msg_namelen") else 0;
    var total: usize = 0;
    var i: usize = 0;
    while (i < msg.msg_iovlen) : (i += 1) {
        const iov = uaccess.readStruct(linux.LinuxIovec, msg.msg_iov + i * @sizeOf(linux.LinuxIovec)) catch {
            return .{ .ret = errno_mod.toReturn(.EFAULT) };
        };
        if (iov.iov_len == 0) continue;
        const a_ptr = if (total == 0) msg.msg_name else 0;
        const al_ptr = if (total == 0) addrlen_user_ptr else 0;
        const out = recvSliceFromSocket(cur_task, fd, iov.iov_base, iov.iov_len, a_ptr, al_ptr);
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
                // Only read 1 chunk on DGRAM sockets; stream sockets can drain further if non-blocking
                const s_idx = if (cur_task.fd_table[fd].sock_idx != 0) cur_task.fd_table[fd].sock_idx else cur_task.fd_table[fd].node_idx;
                if (socket.sockets[s_idx].sock_type == socket.SOCK_DGRAM) break;
            },
        }
    }
    const zero_flags: i32 = 0;
    uaccess.writeStruct(i32, msg_ptr + @offsetOf(linux.LinuxMsghdr, "msg_flags"), &zero_flags) catch {};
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
        if (optlen_or_ptr < 4 or optval == 0) return errno_mod.toReturn(.EINVAL);
        const val = uaccess.readStruct(i32, optval) catch return errno_mod.toReturn(.EFAULT);
        if (level == socket.SOL_SOCKET) {
            switch (optname) {
                socket.SO_REUSEADDR => {
                    s.so_reuseaddr = (val != 0);
                    return 0;
                },
                socket.SO_KEEPALIVE => {
                    s.so_keepalive = (val != 0);
                    return 0;
                },
                socket.SO_SNDBUF, socket.SO_RCVBUF => return 0,
                else => return errno_mod.toReturn(.ENOPROTOOPT),
            }
        } else if (level == socket.IPPROTO_TCP) {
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
        }
        return errno_mod.toReturn(.ENOPROTOOPT);
    }

    // SYS_GETSOCKOPT
    if (optval == 0 or optlen_or_ptr == 0) return errno_mod.toReturn(.EFAULT);
    const caller_len = uaccess.readStruct(u32, optlen_or_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (caller_len < 4) return errno_mod.toReturn(.EINVAL);
    if (s.state == .CONNECTING) {
        _ = socket.pollMask(s_idx);
    }

    var out_val: i32 = 0;
    if (level == socket.SOL_SOCKET) {
        out_val = switch (optname) {
            socket.SO_REUSEADDR => @intFromBool(s.so_reuseaddr),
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
