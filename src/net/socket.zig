const std = @import("std");
const task = @import("../proc/task.zig");
const tcp = @import("tcp.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const linux_uapi = @import("../uapi/linux.zig");

pub const AF_UNIX: u16 = 1;
pub const AF_LOCAL: u16 = 1;
pub const AF_INET: u16 = 2;

pub const SOCK_STREAM: u32 = 1;
pub const SOCK_DGRAM: u32 = 2;
pub const SOCK_RAW: u32 = 3;

pub const SOCK_NONBLOCK: u32 = 0o4000; // 0x800
pub const SOCK_CLOEXEC: u32 = 0o2000000; // 0x80000

pub const SOL_SOCKET: u32 = 1;
pub const IPPROTO_TCP: u32 = 6;
pub const SO_REUSEADDR: u32 = 2;
pub const SO_TYPE: u32 = 3;
pub const SO_ERROR: u32 = 4;
pub const SO_SNDBUF: u32 = 7;
pub const SO_RCVBUF: u32 = 8;
pub const SO_KEEPALIVE: u32 = 9;
pub const SO_ACCEPTCONN: u32 = 30;
pub const TCP_NODELAY: u32 = 1;

pub const SHUT_RD: usize = 0;
pub const SHUT_WR: usize = 1;
pub const SHUT_RDWR: usize = 2;

pub const MAX_SOCKETS: usize = 32;
pub const SOCK_BUF_SIZE: usize = 4096;
pub const ACCEPT_QUEUE_LEN: usize = 8;
pub const MAX_ACCEPT_BACKLOG: usize = ACCEPT_QUEUE_LEN;

pub const SockAddrIn = linux_uapi.SockAddrIn;
pub const SockAddrUn = linux_uapi.SockAddrUn;

pub const SockReadResult = union(enum) {
    bytes: usize,
    eof: void,
    would_block: void,
};

pub const SocketState = enum(u8) {
    CLOSED = 0,
    UNBOUND = 1,
    BOUND = 2,
    LISTENING = 3,
    CONNECTED = 4,
    CONNECTING = 5,
};

pub const Socket = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    domain: u16 = AF_INET,
    sock_type: u32 = SOCK_STREAM,
    proto: u32 = 0,
    nonblock: bool = false,
    state: SocketState = .CLOSED,
    bound_port: u16 = 0, // Host byte order
    bound_path: [64]u8 = @splat(0),
    bound_path_len: usize = 0,
    peer_idx: ?usize = null,
    peer_closed: bool = false,
    accept_queue: [ACCEPT_QUEUE_LEN]usize = @splat(0),
    accept_head: usize = 0,
    accept_tail: usize = 0,
    accept_count: usize = 0,
    rx_buf: [SOCK_BUF_SIZE]u8 = @splat(0),
    rx_read_pos: usize = 0,
    rx_write_pos: usize = 0,
    rx_count: usize = 0,
    peer_ip: [4]u8 = .{ 0, 0, 0, 0 },
    peer_port: u16 = 0,
    last_rx_ip: [4]u8 = .{ 127, 0, 0, 1 },
    last_rx_port: u16 = 0,
    dgram_ready: bool = false,
    dgram_len: usize = 0,
    tcp_conn_idx: ?usize = null,
    bind_ip: [4]u8 = .{ 0, 0, 0, 0 },
    so_reuseaddr: bool = false,
    so_keepalive: bool = false,
    tcp_nodelay: bool = false,
    so_error: i32 = 0,
    shut_rd: bool = false,
    shut_wr: bool = false,
};

pub var sockets: [MAX_SOCKETS]Socket = @splat(.{});
var next_ephemeral_port: u16 = 49152;

pub fn ensureBoundPort(idx: usize) u16 {
    var s = &sockets[idx];
    if (s.bound_port == 0) {
        s.bound_port = next_ephemeral_port;
        next_ephemeral_port +%= 1;
        if (next_ephemeral_port < 49152) next_ephemeral_port = 49152;
        if (s.state == .UNBOUND) s.state = .BOUND;
    }
    return s.bound_port;
}

pub fn isDgramReady(port: u16) bool {
    for (&sockets) |*s| {
        if (s.in_use and s.bound_port == port and s.dgram_ready) return true;
    }
    return false;
}

pub fn deliverUdpDatagram(
    src_ip: [4]u8,
    src_port_host: u16,
    dst_port_host: u16,
    payload: []const u8,
) bool {
    for (&sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == AF_INET and s.sock_type == SOCK_DGRAM and s.bound_port == dst_port_host) {
            const to_copy = @min(payload.len, SOCK_BUF_SIZE);
            @memcpy(s.rx_buf[0..to_copy], payload[0..to_copy]);
            s.rx_read_pos = 0;
            s.rx_write_pos = to_copy;
            s.rx_count = to_copy;
            s.dgram_len = to_copy;
            s.dgram_ready = true;
            s.last_rx_ip = src_ip;
            s.last_rx_port = src_port_host;
            task.wakeSocketReadWaiters(idx);
            task.wakeEpollWaiters();
            return true;
        }
    }
    return false;
}


pub fn init() void {
    for (&sockets) |*s| s.* = .{};
    next_ephemeral_port = 49152;
}

pub fn alloc(domain: u16, sock_type: u32, nonblock: bool) ?usize {
    for (&sockets, 0..) |*s, idx| {
        if (!s.in_use) {
            s.* = .{
                .in_use = true,
                .ref_count = 1,
                .domain = domain,
                .sock_type = sock_type,
                .nonblock = nonblock,
                .state = .UNBOUND,
            };
            return idx;
        }
    }
    return null;
}

pub fn retain(idx: usize) void {
    if (idx < MAX_SOCKETS and sockets[idx].in_use) {
        sockets[idx].ref_count += 1;
    }
}

pub fn close(idx: usize) ?usize {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return null;
    if (sockets[idx].ref_count > 0) sockets[idx].ref_count -= 1;
    if (sockets[idx].ref_count == 0) {
        var wake_peer: ?usize = null;
        if (sockets[idx].tcp_conn_idx) |conn_idx| {
            @import("tcp.zig").kernelClose(conn_idx, @import("../drivers/timer.zig").getTicks());
        }
        if (sockets[idx].peer_idx) |p_idx| {
            if (p_idx < MAX_SOCKETS and sockets[p_idx].in_use) {
                sockets[p_idx].peer_closed = true;
                sockets[p_idx].peer_idx = null;
                wake_peer = p_idx;
            }
        }
        if (sockets[idx].state == .LISTENING) {
            task.wakeSocketAcceptWaiters(idx);
        }
        while (sockets[idx].accept_count > 0) {
            const queued_idx = sockets[idx].accept_queue[sockets[idx].accept_head];
            sockets[idx].accept_head = (sockets[idx].accept_head + 1) % ACCEPT_QUEUE_LEN;
            sockets[idx].accept_count -= 1;
            if (queued_idx < MAX_SOCKETS and sockets[queued_idx].in_use) {
                if (close(queued_idx)) |client_p_idx| {
                    task.wakeSocketReadWaiters(client_p_idx);
                }
            }
        }
        sockets[idx] = .{};
        return wake_peer;
    }
    return null;
}

pub fn bindInet(idx: usize, port_host: u16) Errno!void {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return Errno.EBADF;
    if (sockets[idx].state != .UNBOUND) return Errno.EINVAL;
    var assigned_port = port_host;
    if (assigned_port == 0) {
        assigned_port = next_ephemeral_port;
        next_ephemeral_port +%= 1;
        if (next_ephemeral_port < 49152) next_ephemeral_port = 49152;
    }
    const allow_reuse = sockets[idx].so_reuseaddr;
    for (&sockets, 0..) |*s, i| {
        if (i != idx and s.in_use and s.domain == AF_INET and s.bound_port == assigned_port and s.state != .CLOSED) {
            if (s.state == .LISTENING or s.state == .BOUND or !allow_reuse) {
                return Errno.EADDRINUSE;
            }
        }
    }
    if (tcp.kernelHasActivePortConflict(assigned_port, allow_reuse)) {
        return Errno.EADDRINUSE;
    }
    sockets[idx].bound_port = assigned_port;
    sockets[idx].state = .BOUND;
}

pub fn bindUnix(idx: usize, path: []const u8) Errno!void {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return Errno.EBADF;
    if (sockets[idx].state != .UNBOUND) return Errno.EINVAL;
    if (path.len > 64) return Errno.EINVAL;
    for (&sockets, 0..) |*s, i| {
        if (i != idx and s.in_use and s.domain == AF_UNIX and s.bound_path_len == path.len and std.mem.eql(u8, s.bound_path[0..s.bound_path_len], path) and s.state != .CLOSED) {
            return Errno.EADDRINUSE;
        }
    }
    @memset(&sockets[idx].bound_path, 0);
    @memcpy(sockets[idx].bound_path[0..path.len], path);
    sockets[idx].bound_path_len = path.len;
    sockets[idx].state = .BOUND;
}

pub fn listen(idx: usize) Errno!void {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return Errno.EBADF;
    if (sockets[idx].state == .CONNECTED) return Errno.EINVAL;
    sockets[idx].state = .LISTENING;
}

pub fn connectInet(client_idx: usize, target_port_host: u16) Errno!usize {
    if (client_idx >= MAX_SOCKETS or !sockets[client_idx].in_use) return Errno.EBADF;
    if (sockets[client_idx].state == .CONNECTED) return Errno.EISCONN;

    var listen_idx: ?usize = null;
    for (&sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == AF_INET and s.state == .LISTENING and s.bound_port == target_port_host) {
            listen_idx = idx;
            break;
        }
    }

    const l_idx = listen_idx orelse return Errno.ECONNREFUSED;
    var listener = &sockets[l_idx];

    if (listener.accept_count >= ACCEPT_QUEUE_LEN) {
        return Errno.ECONNREFUSED;
    }

    const srv_conn_idx = alloc(AF_INET, SOCK_STREAM, false) orelse return Errno.ENOBUFS;

    // Pair client and server
    sockets[client_idx].peer_idx = srv_conn_idx;
    sockets[client_idx].state = .CONNECTED;
    if (sockets[client_idx].bound_port == 0) {
        sockets[client_idx].bound_port = next_ephemeral_port;
        next_ephemeral_port +%= 1;
    }

    sockets[srv_conn_idx].peer_idx = client_idx;
    sockets[srv_conn_idx].state = .CONNECTED;
    sockets[srv_conn_idx].bound_port = target_port_host;

    listener.accept_queue[listener.accept_tail] = srv_conn_idx;
    listener.accept_tail = (listener.accept_tail + 1) % ACCEPT_QUEUE_LEN;
    listener.accept_count += 1;

    return l_idx;
}

pub fn connectUnix(client_idx: usize, target_path: []const u8) Errno!usize {
    if (client_idx >= MAX_SOCKETS or !sockets[client_idx].in_use) return Errno.EBADF;
    if (sockets[client_idx].state == .CONNECTED) return Errno.EISCONN;

    var listen_idx: ?usize = null;
    for (&sockets, 0..) |*s, idx| {
        if (s.in_use and s.domain == AF_UNIX and s.state == .LISTENING and s.bound_path_len == target_path.len and std.mem.eql(u8, s.bound_path[0..s.bound_path_len], target_path)) {
            listen_idx = idx;
            break;
        }
    }

    const l_idx = listen_idx orelse return Errno.ECONNREFUSED;
    var listener = &sockets[l_idx];

    if (listener.accept_count >= ACCEPT_QUEUE_LEN) {
        return Errno.ECONNREFUSED;
    }

    const srv_conn_idx = alloc(AF_UNIX, SOCK_STREAM, false) orelse return Errno.ENOBUFS;

    // Pair client and server
    sockets[client_idx].peer_idx = srv_conn_idx;
    sockets[client_idx].state = .CONNECTED;

    sockets[srv_conn_idx].peer_idx = client_idx;
    sockets[srv_conn_idx].state = .CONNECTED;
    sockets[srv_conn_idx].bound_path = listener.bound_path;
    sockets[srv_conn_idx].bound_path_len = listener.bound_path_len;

    listener.accept_queue[listener.accept_tail] = srv_conn_idx;
    listener.accept_tail = (listener.accept_tail + 1) % ACCEPT_QUEUE_LEN;
    listener.accept_count += 1;

    return l_idx;
}

pub fn popAccept(listen_idx: usize) ?usize {
    if (listen_idx >= MAX_SOCKETS or !sockets[listen_idx].in_use) return null;
    var listener = &sockets[listen_idx];
    if (listener.accept_count == 0) return null;

    const accepted_idx = listener.accept_queue[listener.accept_head];
    listener.accept_head = (listener.accept_head + 1) % ACCEPT_QUEUE_LEN;
    listener.accept_count -= 1;
    return accepted_idx;
}

pub fn write(idx: usize, src: []const u8) Errno!usize {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return Errno.EBADF;
    const s = &sockets[idx];
    if (s.shut_wr or s.peer_closed) return Errno.EPIPE;
    if (s.state != .CONNECTED or s.peer_idx == null) return Errno.ENOTCONN;

    const peer_idx = s.peer_idx.?;
    if (peer_idx >= MAX_SOCKETS or !sockets[peer_idx].in_use) return Errno.EPIPE;

    var peer = &sockets[peer_idx];
    const avail = SOCK_BUF_SIZE - peer.rx_count;
    if (avail == 0) {
        return Errno.EAGAIN;
    }

    const to_write = @min(src.len, avail);
    for (0..to_write) |i| {
        peer.rx_buf[peer.rx_write_pos] = src[i];
        peer.rx_write_pos = (peer.rx_write_pos + 1) % SOCK_BUF_SIZE;
    }
    peer.rx_count += to_write;

    return to_write;
}

pub fn read(idx: usize, dst: []u8) SockReadResult {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) {
        return .{ .eof = {} };
    }
    var sock = &sockets[idx];
    if (sock.sock_type == SOCK_DGRAM and sock.proto != 1) {
        if (sock.dgram_ready) {
            const to_read = @min(dst.len, sock.dgram_len);
            @memcpy(dst[0..to_read], sock.rx_buf[0..to_read]);
            sock.dgram_ready = false;
            sock.rx_count = 0;
            return .{ .bytes = to_read };
        }
        return .{ .would_block = {} };
    }
    if (sock.shut_rd and sock.rx_count == 0) {
        return .{ .eof = {} };
    }
    if (sock.rx_count > 0) {
        const to_read = @min(dst.len, sock.rx_count);
        for (0..to_read) |i| {
            dst[i] = sock.rx_buf[sock.rx_read_pos];
            sock.rx_read_pos = (sock.rx_read_pos + 1) % SOCK_BUF_SIZE;
        }
        sock.rx_count -= to_read;
        return .{ .bytes = to_read };
    }

    if (sock.peer_closed or sock.peer_idx == null) {
        return .{ .eof = {} };
    }

    return .{ .would_block = {} };
}

pub fn pollMask(idx: usize) u32 {
    if (idx >= MAX_SOCKETS or !sockets[idx].in_use) return linux_uapi.EPOLLERR;
    const s = &sockets[idx];

    if (s.state == .CONNECTING) {
        if (s.tcp_conn_idx) |conn_idx| {
            const st = tcp.kernelConnStatus(conn_idx);
            if (st.state == .ESTABLISHED) {
                s.state = .CONNECTED;
                s.so_error = 0;
                return linux_uapi.EPOLLOUT;
            }
            if (st.reset) {
                s.state = .CLOSED;
                s.so_error = 111; // ECONNREFUSED
                return linux_uapi.EPOLLERR | linux_uapi.EPOLLHUP;
            }
            if (st.timed_out) {
                s.state = .CLOSED;
                s.so_error = 110; // ETIMEDOUT
                return linux_uapi.EPOLLERR | linux_uapi.EPOLLHUP;
            }
        }
        return 0;
    }

    if (s.state == .LISTENING) {
        if (s.accept_count > 0) return linux_uapi.EPOLLIN;
        if (s.tcp_conn_idx) |lconn_idx| {
            if (tcp.kernelHasPendingAccept(lconn_idx)) return linux_uapi.EPOLLIN;
        }
        return 0;
    }

    if (s.tcp_conn_idx) |conn_idx| {
        const st = tcp.kernelConnStatus(conn_idx);
        var ready: u32 = 0;
        if (st.rx_len > 0 or st.peer_fin or st.state == .CLOSED or s.shut_rd) ready |= linux_uapi.EPOLLIN;
        if (st.peer_fin or st.state == .CLOSED) ready |= linux_uapi.EPOLLRDHUP | linux_uapi.EPOLLHUP;
        if (st.reset or st.timed_out) {
            if (s.so_error == 0) {
                s.so_error = if (st.reset) 104 else 110;
            }
            ready |= linux_uapi.EPOLLERR | linux_uapi.EPOLLHUP | linux_uapi.EPOLLIN;
        }
        if (st.tx_avail > 0 and (st.state == .ESTABLISHED or st.state == .CLOSE_WAIT) and !s.shut_wr) {
            ready |= linux_uapi.EPOLLOUT;
        }
        return ready;
    }

    if (s.sock_type == SOCK_DGRAM and s.proto != 1) {
        var ready: u32 = 0;
        if (s.dgram_ready or s.shut_rd) ready |= linux_uapi.EPOLLIN;
        if (!s.shut_wr) ready |= linux_uapi.EPOLLOUT;
        return ready;
    }

    var ready: u32 = 0;
    if (s.rx_count > 0 or s.accept_count > 0 or s.shut_rd) ready |= linux_uapi.EPOLLIN;
    if (s.peer_closed) ready |= linux_uapi.EPOLLHUP | linux_uapi.EPOLLIN | linux_uapi.EPOLLRDHUP;
    if (s.state == .CONNECTED and !s.shut_wr) {
        if (s.peer_idx) |p_idx| {
            if (p_idx < MAX_SOCKETS and sockets[p_idx].in_use and sockets[p_idx].rx_count < SOCK_BUF_SIZE) {
                ready |= linux_uapi.EPOLLOUT;
            }
        } else {
            ready |= linux_uapi.EPOLLOUT;
        }
    }
    return ready;
}

pub fn socketpair(domain: u16, sock_type: u32, nonblock: bool) Errno![2]usize {
    if (domain != AF_UNIX) return Errno.EAFNOSUPPORT;
    const s0 = alloc(AF_UNIX, sock_type, nonblock) orelse return Errno.ENOBUFS;
    const s1 = alloc(AF_UNIX, sock_type, nonblock) orelse {
        _ = close(s0);
        return Errno.ENOBUFS;
    };

    sockets[s0].state = .CONNECTED;
    sockets[s0].peer_idx = s1;

    sockets[s1].state = .CONNECTED;
    sockets[s1].peer_idx = s0;

    return [2]usize{ s0, s1 };
}

// Backward-compatibility wrappers
pub fn bind(idx: usize, port_host: u16) Errno!void {
    return bindInet(idx, port_host);
}

pub fn connectLoopback(client_idx: usize, target_port_host: u16) Errno!void {
    _ = try connectInet(client_idx, target_port_host);
}

pub fn popAcceptQueue(listen_idx: usize) ?usize {
    return popAccept(listen_idx);
}

pub fn writeStream(sender_idx: usize, src: []const u8) Errno!usize {
    return write(sender_idx, src);
}

pub fn readStream(receiver_idx: usize, dst: []u8) struct { status: enum { bytes, eof, would_block }, n: usize } {
    const res = read(receiver_idx, dst);
    return switch (res) {
        .bytes => |n| .{ .status = .bytes, .n = n },
        .eof => .{ .status = .eof, .n = 0 },
        .would_block => .{ .status = .would_block, .n = 0 },
    };
}
