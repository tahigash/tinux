// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Layer 2 RFC 9293 / RFC 6298 / RFC 5681 TCP/IPv4 state machine & kernel adapter.

const std = @import("std");
const builtin = @import("builtin");
const spinlock = @import("../sync/spinlock.zig");
const task = @import("../proc/task.zig");
const heap = @import("../mm/heap.zig");

pub const IPPROTO_TCP: u8 = 6;
pub const DEFAULT_MSS: u16 = 1460;
pub const MAX_TCP_CONNS: usize = 64;
pub const TCP_TX_BUF_SIZE: usize = 16384;
pub const TCP_RX_BUF_SIZE: usize = 16384;
pub const ACCEPT_QUEUE_LEN: usize = 32;
pub const MAX_PENDING_RSTS: usize = 4;

fn allocBuf(len: usize) ?[]u8 {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(u8, len) catch null;
    } else {
        return std.heap.page_allocator.alloc(u8, len) catch null;
    }
}

fn freeBuf(buf: []u8) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(buf);
    } else {
        std.heap.page_allocator.free(buf);
    }
}

pub const INITIAL_RTO_TICKS: u64 = 20; // 200ms at 100Hz
pub const MIN_RTO_TICKS: u64 = 10; // 100ms
pub const MAX_RTO_TICKS: u64 = 500; // 5000ms
pub const TIME_WAIT_TICKS: u64 = 20; // 200ms
pub const MAX_RETRANSMITS: u8 = 8;

pub const TCP_FLAG_FIN: u8 = 0x01;
pub const TCP_FLAG_SYN: u8 = 0x02;
pub const TCP_FLAG_RST: u8 = 0x04;
pub const TCP_FLAG_PSH: u8 = 0x08;
pub const TCP_FLAG_ACK: u8 = 0x10;
pub const TCP_FLAG_URG: u8 = 0x20;

pub const OPT_END: u8 = 0;
pub const OPT_NOP: u8 = 1;
pub const OPT_MSS: u8 = 2;

pub const TcpHdr = extern struct {
    src_port: u16 align(1) = 0,
    dst_port: u16 align(1) = 0,
    seq_num: u32 align(1) = 0,
    ack_num: u32 align(1) = 0,
    data_offset_reserved: u8 align(1) = 0x50, // top 4 bits = header len in 32-bit words
    flags: u8 align(1) = 0,
    window: u16 align(1) = 0,
    checksum: u16 align(1) = 0,
    urgent_ptr: u16 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(TcpHdr) == 20);
        std.debug.assert(@offsetOf(TcpHdr, "seq_num") == 4);
        std.debug.assert(@offsetOf(TcpHdr, "ack_num") == 8);
        std.debug.assert(@offsetOf(TcpHdr, "flags") == 13);
        std.debug.assert(@offsetOf(TcpHdr, "window") == 14);
        std.debug.assert(@offsetOf(TcpHdr, "checksum") == 16);
    }
};

pub const TcpState = enum(u8) {
    CLOSED = 7,
    ESTABLISHED = 1,
    SYN_SENT = 2,
    SYN_RECEIVED = 3,
    FIN_WAIT_1 = 4,
    FIN_WAIT_2 = 5,
    TIME_WAIT = 6,
    CLOSE_WAIT = 8,
    LAST_ACK = 9,
    LISTEN = 10,
    CLOSING = 11,

    pub fn procHexCode(self: TcpState) []const u8 {
        return switch (self) {
            .ESTABLISHED => "01",
            .SYN_SENT => "02",
            .SYN_RECEIVED => "03",
            .FIN_WAIT_1 => "04",
            .FIN_WAIT_2 => "05",
            .TIME_WAIT => "06",
            .CLOSED => "07",
            .CLOSE_WAIT => "08",
            .LAST_ACK => "09",
            .LISTEN => "0A",
            .CLOSING => "0B",
        };
    }
};

pub const TcpOutSegment = struct {
    src_ip: [4]u8 = .{ 0, 0, 0, 0 },
    dst_ip: [4]u8 = .{ 0, 0, 0, 0 },
    data: [1500]u8 = undefined,
    len: usize = 0,
    is_data: bool = false,
    is_retransmit: bool = false,
    conn_idx: ?usize = null,
};

pub const TcpStats = struct {
    active_conns: u32 = 0,
    syns_sent: u64 = 0,
    syn_acks_sent: u64 = 0,
    established_count: u64 = 0,
    segments_tx: u64 = 0,
    segments_rx: u64 = 0,
    bytes_tx: u64 = 0,
    bytes_rx: u64 = 0,
    retransmits: u64 = 0,
    fast_retransmits: u64 = 0,
    rto_timeouts: u64 = 0,
    bad_checksums: u64 = 0,
    rsts_tx: u64 = 0,
    rsts_rx: u64 = 0,
    fins_tx: u64 = 0,
    fins_rx: u64 = 0,
    dup_acks_rx: u64 = 0,
    last_cwnd: u32 = 0,
    last_ssthresh: u32 = 0,
    last_rto_ticks: u64 = INITIAL_RTO_TICKS,
};

pub const RecvResult = union(enum) {
    bytes: usize,
    eof: void,
    would_block: void,
    reset: void,
};

pub const RxEvent = struct {
    handled: bool = false,
    conn_idx: ?usize = null,
    wake_sock_idx: ?usize = null,
    wake_accept_sock_idx: ?usize = null,
    established: bool = false,
    data_available: bool = false,
    closed_or_reset: bool = false,
};

const PendingRst = struct {
    valid: bool = false,
    src_ip: [4]u8 = .{ 0, 0, 0, 0 },
    dst_ip: [4]u8 = .{ 0, 0, 0, 0 },
    src_port: u16 = 0,
    dst_port: u16 = 0,
    seq_num: u32 = 0,
    ack_num: u32 = 0,
    flags: u8 = 0,
};

pub fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

pub fn seqLe(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) <= 0;
}

pub fn seqGt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) > 0;
}

pub fn seqGe(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) >= 0;
}

pub fn seqDiff(a: u32, b: u32) i32 {
    return @as(i32, @bitCast(a -% b));
}

pub fn tcpChecksum(src_ip: [4]u8, dst_ip: [4]u8, tcp_segment: []const u8) u16 {
    var sum: u32 = 0;
    sum += (@as(u16, src_ip[0]) << 8) | src_ip[1];
    sum += (@as(u16, src_ip[2]) << 8) | src_ip[3];
    sum += (@as(u16, dst_ip[0]) << 8) | dst_ip[1];
    sum += (@as(u16, dst_ip[2]) << 8) | dst_ip[3];
    sum += @as(u32, IPPROTO_TCP);
    sum += @as(u32, @intCast(tcp_segment.len));

    var i: usize = 0;
    while (i + 1 < tcp_segment.len) : (i += 2) {
        sum += (@as(u16, tcp_segment[i]) << 8) | @as(u16, tcp_segment[i + 1]);
    }
    if (i < tcp_segment.len) {
        sum += (@as(u16, tcp_segment[i]) << 8);
    }
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return std.mem.nativeToBig(u16, @truncate(~sum));
}

pub fn parseMssOption(opts: []const u8) ?u16 {
    var i: usize = 0;
    while (i < opts.len) {
        const kind = opts[i];
        if (kind == OPT_END) break;
        if (kind == OPT_NOP) {
            i += 1;
            continue;
        }
        if (i + 1 >= opts.len) break;
        const opt_len: usize = opts[i + 1];
        if (opt_len < 2 or i + opt_len > opts.len) break;
        if (kind == OPT_MSS and opt_len == 4) {
            const mss = std.mem.readInt(u16, opts[i + 2 ..][0..2], .big);
            return @max(mss, 64);
        }
        i += opt_len;
    }
    return null;
}

pub const TcpConn = struct {
    in_use: bool = false,
    state: TcpState = .CLOSED,
    owner_sock_idx: ?usize = null,
    parent_listen_idx: ?usize = null,

    local_ip: [4]u8 = .{ 0, 0, 0, 0 },
    local_port: u16 = 0,
    remote_ip: [4]u8 = .{ 0, 0, 0, 0 },
    remote_port: u16 = 0,

    iss: u32 = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    high_seq_sent: u32 = 0,
    snd_wnd: u32 = 65535,
    snd_mss: u16 = DEFAULT_MSS,

    irs: u32 = 0,
    rcv_nxt: u32 = 0,

    tx_buf: ?[]u8 = null,
    tx_head: usize = 0,
    tx_len: usize = 0,
    tx_sent_len: usize = 0,

    rx_buf: ?[]u8 = null,
    rx_head: usize = 0,
    rx_len: usize = 0,

    cwnd: u32 = 2 * DEFAULT_MSS,
    ssthresh: u32 = 65535,
    cwnd_accum: u32 = 0,
    dup_ack_count: u8 = 0,
    in_fast_recovery: bool = false,
    recover_seq: u32 = 0,

    srtt_ticks: u64 = 0,
    rttvar_ticks: u64 = 0,
    rto_ticks: u64 = INITIAL_RTO_TICKS,
    rtt_active: bool = false,
    rtt_end_seq: u32 = 0,
    rtt_start_tick: u64 = 0,

    retrans_active: bool = false,
    retrans_deadline: u64 = 0,
    retrans_count: u8 = 0,
    retrans_pending: bool = false,

    time_wait_deadline: u64 = 0,

    need_syn: bool = false,
    need_syn_ack: bool = false,
    need_ack: bool = false,
    need_fin: bool = false,
    need_zwp: bool = false,
    zwp_deadline: u64 = 0,

    fin_sent: bool = false,
    fin_acked: bool = false,
    fin_seq: u32 = 0,
    peer_fin_received: bool = false,
    reset_by_peer: bool = false,
    timed_out: bool = false,

    drop_next_tx_data: u32 = 0,

    accept_queue: [ACCEPT_QUEUE_LEN]usize = @splat(0),
    accept_head: usize = 0,
    accept_tail: usize = 0,
    accept_count: usize = 0,

    fn ensureTxBuf(self: *TcpConn) ?[]u8 {
        if (self.tx_buf) |tb| return tb;
        self.tx_buf = allocBuf(TCP_TX_BUF_SIZE);
        return self.tx_buf;
    }

    fn ensureRxBuf(self: *TcpConn) ?[]u8 {
        if (self.rx_buf) |rb| return rb;
        self.rx_buf = allocBuf(TCP_RX_BUF_SIZE);
        return self.rx_buf;
    }

    fn releaseBuffers(self: *TcpConn) void {
        if (self.tx_buf) |tb| {
            freeBuf(tb);
            self.tx_buf = null;
        }
        if (self.rx_buf) |rb| {
            freeBuf(rb);
            self.rx_buf = null;
        }
    }

    pub fn rxAvailable(self: *const TcpConn) u16 {
        const free = TCP_RX_BUF_SIZE - self.rx_len;
        return @intCast(@min(free, 65535));
    }

    fn writeRx(self: *TcpConn, data: []const u8) usize {
        const rb = self.ensureRxBuf() orelse return 0;
        const avail = TCP_RX_BUF_SIZE - self.rx_len;
        const n = @min(data.len, avail);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const idx = (self.rx_head + self.rx_len + i) % TCP_RX_BUF_SIZE;
            rb[idx] = data[i];
        }
        self.rx_len += n;
        return n;
    }

    fn copyTxSlice(self: *const TcpConn, offset: usize, dst: []u8) void {
        const tb = self.tx_buf orelse return;
        var i: usize = 0;
        while (i < dst.len) : (i += 1) {
            const idx = (self.tx_head + offset + i) % TCP_TX_BUF_SIZE;
            dst[i] = tb[idx];
        }
    }
};

pub const TcpStack = struct {
    magic: u32 = 0,
    conns: [MAX_TCP_CONNS]TcpConn = @splat(.{}),
    pending_rsts: [MAX_PENDING_RSTS]PendingRst = @splat(.{}),
    isn_counter: u32 = 0x1020_3040,
    stats: TcpStats = .{},

    const INIT_MAGIC: u32 = 0x5443_5053;

    pub fn init(self: *TcpStack, isn_seed: u32) void {
        const was_init = (self.magic == INIT_MAGIC);
        for (&self.conns) |*c| {
            if (was_init) {
                c.releaseBuffers();
            }
            c.* = .{};
        }
        for (&self.pending_rsts) |*r| {
            r.* = .{};
        }
        self.isn_counter = if (isn_seed != 0) isn_seed else 0x1020_3040;
        self.stats = .{};
        self.magic = INIT_MAGIC;
    }

    fn allocConn(self: *TcpStack) ?usize {
        for (&self.conns, 0..) |*c, idx| {
            if (!c.in_use) {
                self.resetSlot(c);
                return idx;
            }
        }
        // Reclaim any completed TIME_WAIT slot first when pool is saturated
        for (&self.conns, 0..) |*c, idx| {
            if (c.in_use and c.state == .TIME_WAIT and c.owner_sock_idx == null) {
                self.resetSlot(c);
                return idx;
            }
        }
        return null;
    }

    fn resetSlot(_: *TcpStack, c: *TcpConn) void {
        c.releaseBuffers();
        c.in_use = true;
        c.state = .CLOSED;
        c.owner_sock_idx = null;
        c.parent_listen_idx = null;
        c.local_ip = .{ 0, 0, 0, 0 };
        c.local_port = 0;
        c.remote_ip = .{ 0, 0, 0, 0 };
        c.remote_port = 0;
        c.iss = 0;
        c.snd_una = 0;
        c.snd_nxt = 0;
        c.high_seq_sent = 0;
        c.snd_wnd = 65535;
        c.snd_mss = DEFAULT_MSS;
        c.irs = 0;
        c.rcv_nxt = 0;
        c.tx_head = 0;
        c.tx_len = 0;
        c.tx_sent_len = 0;
        c.rx_head = 0;
        c.rx_len = 0;
        c.cwnd = 2 * DEFAULT_MSS;
        c.ssthresh = 65535;
        c.cwnd_accum = 0;
        c.dup_ack_count = 0;
        c.in_fast_recovery = false;
        c.recover_seq = 0;
        c.srtt_ticks = 0;
        c.rttvar_ticks = 0;
        c.rto_ticks = INITIAL_RTO_TICKS;
        c.rtt_active = false;
        c.rtt_end_seq = 0;
        c.rtt_start_tick = 0;
        c.retrans_active = false;
        c.retrans_deadline = 0;
        c.retrans_count = 0;
        c.retrans_pending = false;
        c.time_wait_deadline = 0;
        c.need_syn = false;
        c.need_syn_ack = false;
        c.need_ack = false;
        c.need_fin = false;
        c.need_zwp = false;
        c.zwp_deadline = 0;
        c.fin_sent = false;
        c.fin_acked = false;
        c.fin_seq = 0;
        c.peer_fin_received = false;
        c.reset_by_peer = false;
        c.timed_out = false;
        c.drop_next_tx_data = 0;
        c.accept_head = 0;
        c.accept_tail = 0;
        c.accept_count = 0;
    }

    fn nextIsn(self: *TcpStack, now_ticks: u64) u32 {
        self.isn_counter +%= 64000 +% @as(u32, @truncate(now_ticks *% 31337));
        return self.isn_counter;
    }

    pub fn connect(
        self: *TcpStack,
        local_ip: [4]u8,
        local_port: u16,
        remote_ip: [4]u8,
        remote_port: u16,
        now_ticks: u64,
    ) ?usize {
        const idx = self.allocConn() orelse return null;
        var c = &self.conns[idx];
        const iss = self.nextIsn(now_ticks);

        c.local_ip = local_ip;
        c.local_port = local_port;
        c.remote_ip = remote_ip;
        c.remote_port = remote_port;
        c.iss = iss;
        c.snd_una = iss;
        c.snd_nxt = iss;
        c.high_seq_sent = iss;
        c.state = .SYN_SENT;
        c.need_syn = true;
        c.rto_ticks = INITIAL_RTO_TICKS;
        return idx;
    }

    pub fn listen(self: *TcpStack, local_ip: [4]u8, local_port: u16) ?usize {
        const idx = self.allocConn() orelse return null;
        var c = &self.conns[idx];
        c.local_ip = local_ip;
        c.local_port = local_port;
        c.state = .LISTEN;
        return idx;
    }

    pub fn popAccepted(self: *TcpStack, listen_idx: usize) ?usize {
        if (listen_idx >= MAX_TCP_CONNS or !self.conns[listen_idx].in_use) return null;
        var lc = &self.conns[listen_idx];
        if (lc.accept_count == 0) return null;
        const child_idx = lc.accept_queue[lc.accept_head];
        lc.accept_head = (lc.accept_head + 1) % ACCEPT_QUEUE_LEN;
        lc.accept_count -= 1;
        return child_idx;
    }

    pub fn send(self: *TcpStack, conn_idx: usize, data: []const u8, _: u64) usize {
        if (conn_idx >= MAX_TCP_CONNS or !self.conns[conn_idx].in_use) return 0;
        var c = &self.conns[conn_idx];
        if (c.state != .ESTABLISHED and c.state != .CLOSE_WAIT) return 0;
        if (c.need_fin or c.fin_sent) return 0;

        const tb = c.ensureTxBuf() orelse return 0;
        const avail = TCP_TX_BUF_SIZE - c.tx_len;
        const n = @min(data.len, avail);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const idx = (c.tx_head + c.tx_len + i) % TCP_TX_BUF_SIZE;
            tb[idx] = data[i];
        }
        c.tx_len += n;
        return n;
    }

    pub fn recv(self: *TcpStack, conn_idx: usize, dst: []u8) RecvResult {
        if (conn_idx >= MAX_TCP_CONNS or !self.conns[conn_idx].in_use) {
            return .{ .eof = {} };
        }
        var c = &self.conns[conn_idx];
        if (c.rx_len > 0) {
            const rb = c.rx_buf orelse return .{ .would_block = {} };
            const prev_avail = TCP_RX_BUF_SIZE - c.rx_len;
            const n = @min(dst.len, c.rx_len);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const idx = (c.rx_head + i) % TCP_RX_BUF_SIZE;
                dst[i] = rb[idx];
            }
            c.rx_head = (c.rx_head + n) % TCP_RX_BUF_SIZE;
            c.rx_len -= n;
            const new_avail = TCP_RX_BUF_SIZE - c.rx_len;
            if (prev_avail < 4096 and new_avail >= 4096 and
                (c.state == .ESTABLISHED or c.state == .FIN_WAIT_1 or c.state == .FIN_WAIT_2))
            {
                c.need_ack = true;
            }
            return .{ .bytes = n };
        }
        if (c.reset_by_peer or c.timed_out) {
            return .{ .reset = {} };
        }
        if (c.peer_fin_received or c.state == .CLOSED or c.state == .TIME_WAIT) {
            return .{ .eof = {} };
        }
        return .{ .would_block = {} };
    }

    pub fn close(self: *TcpStack, conn_idx: usize, _: u64) void {
        if (conn_idx >= MAX_TCP_CONNS or !self.conns[conn_idx].in_use) return;
        var c = &self.conns[conn_idx];
        switch (c.state) {
            .CLOSED => {
                c.releaseBuffers();
                c.in_use = false;
            },
            .LISTEN, .SYN_SENT => {
                c.state = .CLOSED;
                c.releaseBuffers();
                c.in_use = false;
            },
            .SYN_RECEIVED, .ESTABLISHED => {
                c.state = .FIN_WAIT_1;
                c.need_fin = true;
            },
            .CLOSE_WAIT => {
                c.state = .LAST_ACK;
                c.need_fin = true;
            },
            .FIN_WAIT_1, .FIN_WAIT_2, .CLOSING, .LAST_ACK, .TIME_WAIT => {},
        }
    }

    pub fn abort(self: *TcpStack, conn_idx: usize) void {
        if (conn_idx >= MAX_TCP_CONNS or !self.conns[conn_idx].in_use) return;
        self.conns[conn_idx].state = .CLOSED;
        self.conns[conn_idx].in_use = false;
    }

    pub fn setDropNextTxData(self: *TcpStack, conn_idx: usize, count: u32) void {
        if (conn_idx >= MAX_TCP_CONNS or !self.conns[conn_idx].in_use) return;
        self.conns[conn_idx].drop_next_tx_data = count;
    }

    fn queueRst(
        self: *TcpStack,
        src_ip: [4]u8,
        dst_ip: [4]u8,
        src_port: u16,
        dst_port: u16,
        seq_num: u32,
        ack_num: u32,
        flags: u8,
    ) void {
        for (&self.pending_rsts) |*r| {
            if (!r.valid) {
                r.* = .{
                    .valid = true,
                    .src_ip = src_ip,
                    .dst_ip = dst_ip,
                    .src_port = src_port,
                    .dst_port = dst_port,
                    .seq_num = seq_num,
                    .ack_num = ack_num,
                    .flags = flags,
                };
                return;
            }
        }
    }

    fn findMatchingConn(
        self: *TcpStack,
        src_ip: [4]u8,
        src_port: u16,
        dst_ip: [4]u8,
        dst_port: u16,
    ) ?usize {
        for (&self.conns, 0..) |*c, idx| {
            if (!c.in_use or c.state == .LISTEN or c.state == .CLOSED) continue;
            if (c.local_port == dst_port and
                c.remote_port == src_port and
                std.mem.eql(u8, &c.remote_ip, &src_ip) and
                (std.mem.eql(u8, &c.local_ip, &dst_ip) or std.mem.eql(u8, &c.local_ip, &[_]u8{ 0, 0, 0, 0 })))
            {
                return idx;
            }
        }
        for (&self.conns, 0..) |*c, idx| {
            if (!c.in_use or c.state != .LISTEN) continue;
            if (c.local_port == dst_port and
                (std.mem.eql(u8, &c.local_ip, &dst_ip) or std.mem.eql(u8, &c.local_ip, &[_]u8{ 0, 0, 0, 0 })))
            {
                return idx;
            }
        }
        return null;
    }

    fn updateRttRfc6298(c: *TcpConn, rtt_sample_ticks: u64) void {
        const sample = @max(rtt_sample_ticks, 1);
        if (c.srtt_ticks == 0) {
            c.srtt_ticks = sample;
            c.rttvar_ticks = @max(sample / 2, 1);
        } else {
            const diff = if (c.srtt_ticks > sample) c.srtt_ticks - sample else sample - c.srtt_ticks;
            c.rttvar_ticks = (3 * c.rttvar_ticks + diff) / 4;
            c.srtt_ticks = (7 * c.srtt_ticks + sample) / 8;
        }
        const k_var = @max(4 * c.rttvar_ticks, 1);
        const raw_rto = c.srtt_ticks + k_var;
        c.rto_ticks = @min(@max(raw_rto, MIN_RTO_TICKS), MAX_RTO_TICKS);
    }

    pub fn onSegment(
        self: *TcpStack,
        src_ip: [4]u8,
        dst_ip: [4]u8,
        raw_tcp: []const u8,
        now_ticks: u64,
    ) RxEvent {
        if (raw_tcp.len < @sizeOf(TcpHdr)) return .{};
        const hdr = @as(*align(1) const TcpHdr, @ptrCast(&raw_tcp[0])).*;
        const doff_bytes: usize = @as(usize, (hdr.data_offset_reserved >> 4)) * 4;
        if (doff_bytes < @sizeOf(TcpHdr) or doff_bytes > raw_tcp.len) return .{};

        if (tcpChecksum(src_ip, dst_ip, raw_tcp) != 0) {
            self.stats.bad_checksums += 1;
            return .{};
        }

        self.stats.segments_rx += 1;

        const src_port = std.mem.bigToNative(u16, hdr.src_port);
        const dst_port = std.mem.bigToNative(u16, hdr.dst_port);
        const seq_num = std.mem.bigToNative(u32, hdr.seq_num);
        const ack_num = std.mem.bigToNative(u32, hdr.ack_num);
        const hdr_wnd: u32 = std.mem.bigToNative(u16, hdr.window);
        const flags = hdr.flags;
        const opts = raw_tcp[@sizeOf(TcpHdr)..doff_bytes];
        const payload = raw_tcp[doff_bytes..];

        const has_syn = (flags & TCP_FLAG_SYN) != 0;
        const has_ack = (flags & TCP_FLAG_ACK) != 0;
        const has_fin = (flags & TCP_FLAG_FIN) != 0;
        const has_rst = (flags & TCP_FLAG_RST) != 0;

        const match_idx = self.findMatchingConn(src_ip, src_port, dst_ip, dst_port) orelse {
            if (!has_rst) {
                const seg_len: u32 = @intCast(payload.len + @intFromBool(has_syn) + @intFromBool(has_fin));
                if (has_ack) {
                    self.queueRst(dst_ip, src_ip, dst_port, src_port, ack_num, 0, TCP_FLAG_RST);
                } else {
                    self.queueRst(dst_ip, src_ip, dst_port, src_port, 0, seq_num +% seg_len, TCP_FLAG_RST | TCP_FLAG_ACK);
                }
            }
            return .{ .handled = true };
        };

        var c = &self.conns[match_idx];
        var ev = RxEvent{
            .handled = true,
            .conn_idx = match_idx,
            .wake_sock_idx = c.owner_sock_idx,
        };

        // 1. Passive LISTEN handling (spawns child TCB in SYN_RECEIVED)
        if (c.state == .LISTEN) {
            if (has_rst) return ev;
            if (has_ack) {
                self.queueRst(dst_ip, src_ip, dst_port, src_port, ack_num, 0, TCP_FLAG_RST);
                return ev;
            }
            if (!has_syn or c.accept_count >= ACCEPT_QUEUE_LEN) return ev;

            const child_idx = self.allocConn() orelse return ev;
            var child = &self.conns[child_idx];
            const iss = self.nextIsn(now_ticks);
            const peer_mss = parseMssOption(opts) orelse 536;

            child.local_ip = dst_ip;
            child.local_port = dst_port;
            child.remote_ip = src_ip;
            child.remote_port = src_port;
            child.iss = iss;
            child.snd_una = iss;
            child.snd_nxt = iss;
            child.high_seq_sent = iss;
            child.irs = seq_num;
            child.rcv_nxt = seq_num +% 1;
            child.snd_wnd = hdr_wnd;
            child.snd_mss = @min(DEFAULT_MSS, peer_mss);
            child.cwnd = 2 * @as(u32, child.snd_mss);
            child.parent_listen_idx = match_idx;
            child.state = .SYN_RECEIVED;
            child.need_syn_ack = true;
            return ev;
        }

        // 2. SYN_SENT active open handling
        if (c.state == .SYN_SENT) {
            if (has_ack) {
                if (seqLe(ack_num, c.iss) or seqGt(ack_num, c.snd_nxt)) {
                    if (!has_rst) {
                        self.queueRst(c.local_ip, c.remote_ip, c.local_port, c.remote_port, ack_num, 0, TCP_FLAG_RST);
                    }
                    return ev;
                }
            }
            if (has_rst) {
                if (has_ack) {
                    self.stats.rsts_rx += 1;
                    c.reset_by_peer = true;
                    c.retrans_active = false;
                    c.retrans_pending = false;
                    c.state = .CLOSED;
                    ev.closed_or_reset = true;
                }
                return ev;
            }
            if (has_syn) {
                const peer_mss = parseMssOption(opts) orelse 536;
                c.snd_mss = @min(DEFAULT_MSS, peer_mss);
                c.cwnd = 2 * @as(u32, c.snd_mss);
                c.irs = seq_num;
                c.rcv_nxt = seq_num +% 1;
                c.snd_wnd = hdr_wnd;

                if (has_ack and ack_num == c.snd_nxt) {
                    c.snd_una = ack_num;
                    c.retrans_active = false;
                    c.retrans_pending = false;
                    c.retrans_count = 0;
                    if (c.rtt_active) {
                        updateRttRfc6298(c, now_ticks -% c.rtt_start_tick);
                        c.rtt_active = false;
                    }
                    c.state = .ESTABLISHED;
                    c.need_ack = true;
                    self.stats.established_count += 1;
                    ev.established = true;
                } else {
                    c.state = .SYN_RECEIVED;
                    c.need_syn_ack = true;
                }
            }
            return ev;
        }

        // 3. RST handling for synchronized states
        if (has_rst) {
            self.stats.rsts_rx += 1;
            c.reset_by_peer = true;
            c.retrans_active = false;
            c.retrans_pending = false;
            c.state = .CLOSED;
            ev.closed_or_reset = true;
            return ev;
        }

        if (has_syn and c.state != .SYN_RECEIVED) {
            c.need_ack = true;
            return ev;
        }

        // 4. ACK processing (including SYN_RECEIVED completion, sliding window & Reno)
        if (has_ack) {
            if (c.state == .SYN_RECEIVED and ack_num == c.snd_nxt) {
                c.snd_una = ack_num;
                c.snd_wnd = hdr_wnd;
                c.retrans_active = false;
                c.retrans_pending = false;
                c.retrans_count = 0;
                c.state = .ESTABLISHED;
                self.stats.established_count += 1;
                ev.established = true;
                if (c.parent_listen_idx) |p_idx| {
                    if (p_idx < MAX_TCP_CONNS and self.conns[p_idx].in_use and self.conns[p_idx].state == .LISTEN) {
                        var lc = &self.conns[p_idx];
                        if (lc.accept_count < ACCEPT_QUEUE_LEN) {
                            lc.accept_queue[lc.accept_tail] = match_idx;
                            lc.accept_tail = (lc.accept_tail + 1) % ACCEPT_QUEUE_LEN;
                            lc.accept_count += 1;
                            ev.wake_accept_sock_idx = lc.owner_sock_idx;
                        }
                    }
                    c.parent_listen_idx = null;
                }
            } else if (ack_num == c.snd_una) {
                const has_unacked = (c.tx_sent_len > 0) or (c.fin_sent and !c.fin_acked);
                if (has_unacked and payload.len == 0 and !has_fin) {
                    c.dup_ack_count +%= 1;
                    self.stats.dup_acks_rx += 1;
                    if (!c.in_fast_recovery and c.dup_ack_count == 3) {
                        const flight: u32 = @intCast(c.tx_sent_len);
                        const half_flight = flight / 2;
                        c.ssthresh = @max(half_flight, 2 * @as(u32, c.snd_mss));
                        c.cwnd = c.ssthresh + 3 * @as(u32, c.snd_mss);
                        c.in_fast_recovery = true;
                        c.recover_seq = c.snd_nxt;
                        c.retrans_pending = true;
                        self.stats.fast_retransmits += 1;
                    } else if (c.dup_ack_count > 3) {
                        c.cwnd = @min(c.cwnd + @as(u32, c.snd_mss), 65535);
                    }
                }
                c.snd_wnd = hdr_wnd;
            } else if (seqGt(ack_num, c.snd_una) and seqLe(ack_num, c.snd_nxt)) {
                const total_acked: u32 = @intCast(seqDiff(ack_num, c.snd_una));
                const data_acked: usize = @min(@as(usize, total_acked), c.tx_sent_len);
                if (data_acked > 0) {
                    c.tx_head = (c.tx_head + data_acked) % TCP_TX_BUF_SIZE;
                    c.tx_len -= data_acked;
                    c.tx_sent_len -= data_acked;
                }
                if (c.fin_sent and !c.fin_acked and seqGe(ack_num, c.fin_seq +% 1)) {
                    c.fin_acked = true;
                }
                c.snd_una = ack_num;
                c.snd_wnd = hdr_wnd;

                var partial_ack = false;
                if (c.in_fast_recovery) {
                    if (seqLt(ack_num, c.recover_seq) and c.tx_sent_len > 0) {
                        partial_ack = true;
                        c.retrans_pending = true;
                        self.stats.fast_retransmits += 1;
                    } else {
                        c.in_fast_recovery = false;
                        c.cwnd = c.ssthresh;
                    }
                } else if (c.dup_ack_count >= 3) {
                    c.cwnd = c.ssthresh;
                }
                if (!partial_ack) {
                    c.dup_ack_count = 0;
                }
                c.retrans_count = 0;

                if (c.rtt_active and seqGe(ack_num, c.rtt_end_seq)) {
                    updateRttRfc6298(c, now_ticks -% c.rtt_start_tick);
                    c.rtt_active = false;
                }

                if (data_acked > 0 and !partial_ack) {
                    const da_u32: u32 = @intCast(data_acked);
                    const mss_u32: u32 = c.snd_mss;
                    if (c.cwnd < c.ssthresh) {
                        c.cwnd = @min(c.cwnd + @min(da_u32, mss_u32), 65535);
                    } else {
                        c.cwnd_accum += mss_u32 * da_u32;
                        if (c.cwnd_accum >= c.cwnd and c.cwnd > 0) {
                            c.cwnd_accum -= c.cwnd;
                            c.cwnd = @min(c.cwnd + mss_u32, 65535);
                        }
                    }
                }

                const still_unacked = (c.tx_sent_len > 0) or (c.fin_sent and !c.fin_acked);
                if (still_unacked) {
                    c.retrans_active = true;
                    c.retrans_deadline = now_ticks + c.rto_ticks;
                } else {
                    c.retrans_active = false;
                    c.retrans_pending = false;
                    c.in_fast_recovery = false;
                }

                if (c.state == .FIN_WAIT_1 and c.fin_acked) {
                    c.state = .FIN_WAIT_2;
                } else if (c.state == .CLOSING and c.fin_acked) {
                    c.state = .TIME_WAIT;
                    c.time_wait_deadline = now_ticks + TIME_WAIT_TICKS;
                } else if (c.state == .LAST_ACK and c.fin_acked) {
                    c.state = .CLOSED;
                    if (c.owner_sock_idx == null) {
                        c.releaseBuffers();
                        c.in_use = false;
                    }
                    ev.closed_or_reset = true;
                    return ev;
                }
            }
        }

        // 5. Payload processing
        var contiguous_end_seq: u32 = c.rcv_nxt;
        if (payload.len > 0 and (c.state == .ESTABLISHED or c.state == .FIN_WAIT_1 or c.state == .FIN_WAIT_2)) {
            if (seqLt(seq_num, c.rcv_nxt)) {
                const overlap_signed = seqDiff(c.rcv_nxt, seq_num);
                if (overlap_signed > 0) {
                    const overlap: usize = @intCast(overlap_signed);
                    if (overlap < payload.len) {
                        const fresh = payload[overlap..];
                        const written = c.writeRx(fresh);
                        c.rcv_nxt +%= @intCast(written);
                        self.stats.bytes_rx += written;
                        if (written > 0) ev.data_available = true;
                    }
                }
                contiguous_end_seq = c.rcv_nxt;
                c.need_ack = true;
            } else if (seq_num == c.rcv_nxt) {
                const written = c.writeRx(payload);
                c.rcv_nxt +%= @intCast(written);
                contiguous_end_seq = c.rcv_nxt;
                self.stats.bytes_rx += written;
                if (written > 0) ev.data_available = true;
                c.need_ack = true;
            } else {
                // Out-of-order segment: request missing sequence via dup-ACK
                c.need_ack = true;
                return ev;
            }
        }

        // 6. FIN processing
        if (has_fin) {
            const fin_seq = seq_num +% @as(u32, @intCast(payload.len));
            if (fin_seq == contiguous_end_seq and fin_seq == c.rcv_nxt) {
                self.stats.fins_rx += 1;
                c.rcv_nxt +%= 1;
                c.peer_fin_received = true;
                c.need_ack = true;
                ev.closed_or_reset = true;

                switch (c.state) {
                    .SYN_RECEIVED, .ESTABLISHED => c.state = .CLOSE_WAIT,
                    .FIN_WAIT_1 => {
                        if (c.fin_acked) {
                            c.state = .TIME_WAIT;
                            c.time_wait_deadline = now_ticks + TIME_WAIT_TICKS;
                        } else {
                            c.state = .CLOSING;
                        }
                    },
                    .FIN_WAIT_2 => {
                        c.state = .TIME_WAIT;
                        c.time_wait_deadline = now_ticks + TIME_WAIT_TICKS;
                    },
                    .TIME_WAIT => {
                        c.time_wait_deadline = now_ticks + TIME_WAIT_TICKS;
                    },
                    else => {},
                }
            } else {
                c.need_ack = true;
            }
        }

        return ev;
    }

    pub fn onTimerTick(self: *TcpStack, now_ticks: u64) bool {
        var any_work = false;
        for (&self.conns) |*c| {
            if (!c.in_use) continue;
            if (c.state == .TIME_WAIT and now_ticks >= c.time_wait_deadline) {
                c.state = .CLOSED;
                if (c.owner_sock_idx == null) {
                    c.releaseBuffers();
                    c.in_use = false;
                }
                continue;
            }
            if (c.retrans_active and now_ticks >= c.retrans_deadline) {
                c.retrans_count +%= 1;
                self.stats.rto_timeouts += 1;
                if (c.retrans_count > MAX_RETRANSMITS) {
                    c.retrans_active = false;
                    c.retrans_pending = false;
                    c.timed_out = true;
                    c.state = .CLOSED;
                    any_work = true;
                    continue;
                }
                const flight: u32 = @intCast(c.tx_sent_len);
                c.ssthresh = @max(flight / 2, 2 * @as(u32, c.snd_mss));
                c.cwnd = @as(u32, c.snd_mss);
                c.dup_ack_count = 0;
                c.in_fast_recovery = false;
                c.rtt_active = false;
                c.rto_ticks = @min(c.rto_ticks * 2, MAX_RTO_TICKS);
                if (c.state == .SYN_SENT or c.state == .SYN_RECEIVED or (c.fin_sent and !c.fin_acked and c.tx_len == 0)) {
                    c.retrans_pending = true;
                } else {
                    c.retrans_pending = false;
                    c.tx_sent_len = 0;
                    c.snd_nxt = c.snd_una;
                    if (c.fin_sent and !c.fin_acked) {
                        c.fin_sent = false;
                        c.need_fin = true;
                    }
                }
                c.retrans_deadline = now_ticks + c.rto_ticks;
                any_work = true;
            }
            if ((c.state == .ESTABLISHED or c.state == .CLOSE_WAIT or c.state == .FIN_WAIT_1 or c.state == .LAST_ACK) and
                c.snd_wnd == 0 and c.tx_len > c.tx_sent_len and !c.retrans_active)
            {
                if (now_ticks >= c.zwp_deadline) {
                    c.need_zwp = true;
                    c.zwp_deadline = now_ticks + MIN_RTO_TICKS;
                    any_work = true;
                }
            }
            if (c.need_ack) {
                any_work = true;
            }
        }
        return any_work;
    }

    fn emitSegment(
        self: *TcpStack,
        out: *TcpOutSegment,
        src_ip: [4]u8,
        dst_ip: [4]u8,
        src_port: u16,
        dst_port: u16,
        seq_num: u32,
        ack_num: u32,
        flags: u8,
        window: u16,
        with_mss: bool,
        payload_conn: ?*const TcpConn,
        payload_offset: usize,
        payload_len: usize,
        is_retransmit: bool,
        conn_idx: ?usize,
    ) void {
        const opt_len: usize = if (with_mss) 4 else 0;
        const hdr_len = @sizeOf(TcpHdr) + opt_len;
        const total_len = hdr_len + payload_len;

        out.src_ip = src_ip;
        out.dst_ip = dst_ip;
        out.len = total_len;
        out.is_data = (payload_len > 0);
        out.is_retransmit = is_retransmit;
        out.conn_idx = conn_idx;

        const hdr = @as(*align(1) TcpHdr, @ptrCast(&out.data[0]));
        hdr.* = .{
            .src_port = std.mem.nativeToBig(u16, src_port),
            .dst_port = std.mem.nativeToBig(u16, dst_port),
            .seq_num = std.mem.nativeToBig(u32, seq_num),
            .ack_num = std.mem.nativeToBig(u32, ack_num),
            .data_offset_reserved = @as(u8, @intCast(hdr_len / 4)) << 4,
            .flags = flags,
            .window = std.mem.nativeToBig(u16, window),
            .checksum = 0,
            .urgent_ptr = 0,
        };

        if (with_mss) {
            out.data[@sizeOf(TcpHdr) + 0] = OPT_MSS;
            out.data[@sizeOf(TcpHdr) + 1] = 4;
            std.mem.writeInt(u16, out.data[@sizeOf(TcpHdr) + 2 ..][0..2], DEFAULT_MSS, .big);
        }

        if (payload_len > 0) {
            payload_conn.?.copyTxSlice(payload_offset, out.data[hdr_len .. hdr_len + payload_len]);
        }

        hdr.checksum = tcpChecksum(src_ip, dst_ip, out.data[0..total_len]);

        self.stats.segments_tx += 1;
        self.stats.bytes_tx += payload_len;
        if (is_retransmit) self.stats.retransmits += 1;
        if ((flags & TCP_FLAG_RST) != 0) self.stats.rsts_tx += 1;
        if ((flags & TCP_FLAG_FIN) != 0 and !is_retransmit) self.stats.fins_tx += 1;
    }

    pub fn pollTransmit(self: *TcpStack, now_ticks: u64, out: *TcpOutSegment) bool {
        for (&self.pending_rsts) |*r| {
            if (r.valid) {
                r.valid = false;
                self.emitSegment(out, r.src_ip, r.dst_ip, r.src_port, r.dst_port, r.seq_num, r.ack_num, r.flags, 0, false, null, 0, 0, false, null);
                return true;
            }
        }

        for (&self.conns, 0..) |*c, idx| {
            if (!c.in_use) continue;

            if (c.need_syn) {
                c.need_syn = false;
                c.snd_nxt = c.iss +% 1;
                c.retrans_active = true;
                c.retrans_deadline = now_ticks + c.rto_ticks;
                c.rtt_active = true;
                c.rtt_end_seq = c.snd_nxt;
                c.rtt_start_tick = now_ticks;
                self.stats.syns_sent += 1;
                self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.iss, 0, TCP_FLAG_SYN, c.rxAvailable(), true, null, 0, 0, false, idx);
                return true;
            }

            if (c.need_syn_ack) {
                c.need_syn_ack = false;
                c.snd_nxt = c.iss +% 1;
                c.retrans_active = true;
                c.retrans_deadline = now_ticks + c.rto_ticks;
                self.stats.syn_acks_sent += 1;
                self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.iss, c.rcv_nxt, TCP_FLAG_SYN | TCP_FLAG_ACK, c.rxAvailable(), true, null, 0, 0, false, idx);
                return true;
            }

            if (c.retrans_pending) {
                c.retrans_pending = false;
                c.retrans_active = true;
                c.retrans_deadline = now_ticks + c.rto_ticks;
                c.rtt_active = false;

                if (c.state == .SYN_SENT) {
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.iss, 0, TCP_FLAG_SYN, c.rxAvailable(), true, null, 0, 0, true, idx);
                    return true;
                } else if (c.state == .SYN_RECEIVED) {
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.iss, c.rcv_nxt, TCP_FLAG_SYN | TCP_FLAG_ACK, c.rxAvailable(), true, null, 0, 0, true, idx);
                    return true;
                } else if (c.tx_sent_len > 0) {
                    const chunk = @min(c.tx_sent_len, @as(usize, c.snd_mss));
                    c.need_ack = false;
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.snd_una, c.rcv_nxt, TCP_FLAG_ACK | TCP_FLAG_PSH, c.rxAvailable(), false, c, 0, chunk, true, idx);
                    return true;
                } else if (c.fin_sent and !c.fin_acked) {
                    c.need_ack = false;
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.fin_seq, c.rcv_nxt, TCP_FLAG_FIN | TCP_FLAG_ACK, c.rxAvailable(), false, null, 0, 0, true, idx);
                    return true;
                }
            }

            if ((c.state == .ESTABLISHED or c.state == .CLOSE_WAIT or c.state == .FIN_WAIT_1 or c.state == .LAST_ACK) and c.tx_len > c.tx_sent_len) {
                const eff_wnd: usize = @min(c.snd_wnd, c.cwnd);
                while (c.tx_len > c.tx_sent_len and c.tx_sent_len < eff_wnd) {
                    const unsent = c.tx_len - c.tx_sent_len;
                    const win_left = eff_wnd - c.tx_sent_len;
                    const chunk = @min(unsent, @min(win_left, @as(usize, c.snd_mss)));
                    if (chunk == 0) break;

                    const seg_seq = c.snd_nxt;
                    const off = c.tx_sent_len;
                    const is_retx = seqLt(seg_seq, c.high_seq_sent);
                    c.tx_sent_len += chunk;
                    c.snd_nxt +%= @intCast(chunk);
                    if (seqGt(c.snd_nxt, c.high_seq_sent)) {
                        c.high_seq_sent = c.snd_nxt;
                    }
                    if (!c.retrans_active) {
                        c.retrans_active = true;
                        c.retrans_deadline = now_ticks + c.rto_ticks;
                    }

                    if (c.drop_next_tx_data > 0) {
                        c.drop_next_tx_data -= 1;
                        continue;
                    }

                    if (!is_retx and !c.rtt_active) {
                        c.rtt_active = true;
                        c.rtt_end_seq = c.snd_nxt;
                        c.rtt_start_tick = now_ticks;
                    }
                    c.need_ack = false;
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, seg_seq, c.rcv_nxt, TCP_FLAG_ACK | TCP_FLAG_PSH, c.rxAvailable(), false, c, off, chunk, is_retx, idx);
                    return true;
                }
            }

            if (c.need_fin and c.tx_len == c.tx_sent_len and !c.fin_sent) {
                c.need_fin = false;
                c.fin_sent = true;
                c.fin_seq = c.snd_nxt;
                c.snd_nxt +%= 1;
                c.retrans_active = true;
                c.retrans_deadline = now_ticks + c.rto_ticks;
                c.need_ack = false;
                self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.fin_seq, c.rcv_nxt, TCP_FLAG_FIN | TCP_FLAG_ACK, c.rxAvailable(), false, null, 0, 0, false, idx);
                return true;
            }

            if (c.need_zwp) {
                c.need_zwp = false;
                if (c.tx_len > c.tx_sent_len) {
                    const seg_seq = c.snd_nxt;
                    const off = c.tx_sent_len;
                    c.tx_sent_len += 1;
                    c.snd_nxt +%= 1;
                    self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, seg_seq, c.rcv_nxt, TCP_FLAG_ACK, c.rxAvailable(), false, c, off, 1, false, idx);
                    return true;
                }
            }

            if (c.need_ack) {
                c.need_ack = false;
                self.emitSegment(out, c.local_ip, c.remote_ip, c.local_port, c.remote_port, c.snd_nxt, c.rcv_nxt, TCP_FLAG_ACK, c.rxAvailable(), false, null, 0, 0, false, idx);
                return true;
            }
        }
        return false;
    }

    pub fn getStats(self: *const TcpStack) TcpStats {
        var st = self.stats;
        var active: u32 = 0;
        for (&self.conns) |*c| {
            if (c.in_use and c.state != .CLOSED) {
                active += 1;
                st.last_cwnd = c.cwnd;
                st.last_ssthresh = c.ssthresh;
                st.last_rto_ticks = c.rto_ticks;
            }
        }
        st.active_conns = active;
        return st;
    }
};

// -----------------------------------------------------------------------------
// Layer 3 Kernel Singleton Adapter (synchronized with tcp_lock, LockRank = 50)
// -----------------------------------------------------------------------------

var tcp_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var kernel_stack: TcpStack = .{};

pub fn kernelInit(isn_seed: u32) void {
    const guard = tcp_lock.acquire();
    defer guard.release();
    kernel_stack.init(isn_seed);
}

pub fn kernelFlushTx(now_ticks: u64, allow_arp_wait: bool) void {
    const netstack = @import("netstack.zig");
    var sent: usize = 0;
    while (sent < 32) : (sent += 1) {
        var seg: TcpOutSegment = undefined;
        {
            const guard = tcp_lock.acquire();
            defer guard.release();
            if (!kernel_stack.pollTransmit(now_ticks, &seg)) break;
        }
        _ = netstack.sendTcpSegment(&seg, allow_arp_wait);
    }
}

pub const AcceptedTcpInfo = struct {
    conn_idx: usize,
    remote_ip: [4]u8,
    remote_port: u16,
};

pub fn kernelListen(owner_sock_idx: usize, local_ip: [4]u8, local_port: u16) ?usize {
    const guard = tcp_lock.acquire();
    defer guard.release();
    const idx = kernel_stack.listen(local_ip, local_port) orelse return null;
    kernel_stack.conns[idx].owner_sock_idx = owner_sock_idx;
    return idx;
}

pub fn kernelHasPendingAccept(listen_conn_idx: usize) bool {
    const guard = tcp_lock.acquire();
    defer guard.release();
    if (listen_conn_idx >= MAX_TCP_CONNS or !kernel_stack.conns[listen_conn_idx].in_use) return false;
    return kernel_stack.conns[listen_conn_idx].accept_count > 0;
}

pub fn kernelPopAccepted(listen_conn_idx: usize, new_owner_sock_idx: usize) ?AcceptedTcpInfo {
    const guard = tcp_lock.acquire();
    defer guard.release();
    const child_idx = kernel_stack.popAccepted(listen_conn_idx) orelse return null;
    kernel_stack.conns[child_idx].owner_sock_idx = new_owner_sock_idx;
    return .{
        .conn_idx = child_idx,
        .remote_ip = kernel_stack.conns[child_idx].remote_ip,
        .remote_port = kernel_stack.conns[child_idx].remote_port,
    };
}

pub fn kernelHasActivePortConflict(port: u16, reuseaddr: bool) bool {
    const guard = tcp_lock.acquire();
    defer guard.release();
    for (&kernel_stack.conns) |*c| {
        if (!c.in_use or c.state == .CLOSED) continue;
        if (c.local_port != port) continue;
        if (c.state == .LISTEN) return true;
        if (!reuseaddr) return true;
    }
    return false;
}

pub fn kernelConnect(
    owner_sock_idx: usize,
    local_ip: [4]u8,
    local_port: u16,
    remote_ip: [4]u8,
    remote_port: u16,
    now_ticks: u64,
) ?usize {
    var idx_opt: ?usize = null;
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        idx_opt = kernel_stack.connect(local_ip, local_port, remote_ip, remote_port, now_ticks);
        if (idx_opt) |idx| {
            kernel_stack.conns[idx].owner_sock_idx = owner_sock_idx;
        }
    }
    if (idx_opt != null) {
        kernelFlushTx(now_ticks, true);
    }
    return idx_opt;
}

pub fn kernelSend(conn_idx: usize, data: []const u8, now_ticks: u64) usize {
    var written: usize = 0;
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        written = kernel_stack.send(conn_idx, data, now_ticks);
    }
    if (written > 0) {
        kernelFlushTx(now_ticks, true);
    }
    return written;
}

pub fn kernelRecv(conn_idx: usize, dst: []u8) RecvResult {
    var res: RecvResult = undefined;
    var need_flush = false;
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        res = kernel_stack.recv(conn_idx, dst);
        if (conn_idx < MAX_TCP_CONNS and kernel_stack.conns[conn_idx].in_use and kernel_stack.conns[conn_idx].need_ack) {
            need_flush = true;
        }
    }
    if (need_flush) {
        kernelFlushTx(@import("../drivers/timer.zig").getTicks(), false);
    }
    return res;
}

pub fn kernelClose(conn_idx: usize, now_ticks: u64) void {
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        if (conn_idx < MAX_TCP_CONNS and kernel_stack.conns[conn_idx].in_use) {
            kernel_stack.conns[conn_idx].owner_sock_idx = null;
        }
        kernel_stack.close(conn_idx, now_ticks);
    }
    kernelFlushTx(now_ticks, false);
}

pub fn kernelShutdownWrite(conn_idx: usize, now_ticks: u64) void {
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        kernel_stack.close(conn_idx, now_ticks);
    }
    kernelFlushTx(now_ticks, true);
}

pub fn kernelSetDropNextTxData(conn_idx: usize, count: u32) void {
    const guard = tcp_lock.acquire();
    defer guard.release();
    kernel_stack.setDropNextTxData(conn_idx, count);
}

pub fn kernelConnStatus(conn_idx: usize) struct {
    in_use: bool,
    state: TcpState,
    rx_len: usize,
    tx_avail: usize,
    peer_fin: bool,
    reset: bool,
    timed_out: bool,
} {
    const guard = tcp_lock.acquire();
    defer guard.release();
    if (conn_idx >= MAX_TCP_CONNS or !kernel_stack.conns[conn_idx].in_use) {
        return .{
            .in_use = false,
            .state = .CLOSED,
            .rx_len = 0,
            .tx_avail = 0,
            .peer_fin = true,
            .reset = false,
            .timed_out = false,
        };
    }
    const c = &kernel_stack.conns[conn_idx];
    return .{
        .in_use = c.in_use,
        .state = c.state,
        .rx_len = c.rx_len,
        .tx_avail = TCP_TX_BUF_SIZE - c.tx_len,
        .peer_fin = c.peer_fin_received,
        .reset = c.reset_by_peer,
        .timed_out = c.timed_out,
    };
}

pub fn kernelOnSegment(
    src_ip: [4]u8,
    dst_ip: [4]u8,
    raw_tcp: []const u8,
    now_ticks: u64,
) void {
    var ev: RxEvent = .{};
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        ev = kernel_stack.onSegment(src_ip, dst_ip, raw_tcp, now_ticks);
    }
    if (ev.handled) {
        kernelFlushTx(now_ticks, false);
        if (ev.wake_accept_sock_idx) |lsock_idx| {
            task.wakeSocketAcceptWaiters(lsock_idx);
            task.wakeEpollWaiters();
        }
        if (ev.wake_sock_idx) |sock_idx| {
            if (ev.data_available or ev.closed_or_reset or ev.established) {
                task.wakeSocketReadWaiters(sock_idx);
            }
            task.wakeEpollWaiters();
        }
    }
}

pub fn kernelOnTimerTick(now_ticks: u64) void {
    var need_flush = false;
    {
        const guard = tcp_lock.acquire();
        defer guard.release();
        need_flush = kernel_stack.onTimerTick(now_ticks);
    }
    if (need_flush) {
        kernelFlushTx(now_ticks, false);
    }
}

pub fn kernelGetStats() TcpStats {
    const guard = tcp_lock.acquire();
    defer guard.release();
    return kernel_stack.getStats();
}

pub fn kernelFormatProcTcp(out: []u8, start_sl: usize) []const u8 {
    const guard = tcp_lock.acquire();
    defer guard.release();

    var pos: usize = 0;
    var sl: usize = start_sl;
    for (&kernel_stack.conns, 0..) |*c, idx| {
        if (!c.in_use or c.state == .CLOSED) continue;
        const l_hex = std.mem.readInt(u32, &c.local_ip, .little);
        const r_hex = std.mem.readInt(u32, &c.remote_ip, .little);
        var row_buf: [160]u8 = undefined;
        const row = std.fmt.bufPrint(
            &row_buf,
            "   {d}: {X:0>8}:{X:0>4} {X:0>8}:{X:0>4} {s} {X:0>8}:{X:0>8} 00:00000000 00000000     0        0 {d}\n",
            .{
                sl,
                l_hex,
                c.local_port,
                r_hex,
                c.remote_port,
                c.state.procHexCode(),
                @as(u32, @intCast(c.tx_len)),
                @as(u32, @intCast(c.rx_len)),
                3001 + idx,
            },
        ) catch continue;
        if (pos + row.len <= out.len) {
            @memcpy(out[pos .. pos + row.len], row);
            pos += row.len;
            sl += 1;
        }
    }
    return out[0..pos];
}

test "TcpStack keeps slot reserved across LAST_ACK and TIME_WAIT while socket still owns conn" {
    var stack: TcpStack = .{};
    stack.init(0x1122_3344);

    const idx = stack.allocConn().?;
    var c = &stack.conns[idx];
    c.owner_sock_idx = 7;
    c.local_ip = .{ 10, 0, 3, 20 };
    c.local_port = 8080;
    c.remote_ip = .{ 10, 0, 3, 2 };
    c.remote_port = 41000;
    c.state = .CLOSE_WAIT;
    c.snd_una = 100;
    c.snd_nxt = 100;
    c.high_seq_sent = 100;
    c.rcv_nxt = 500;

    // Simulate shutdown(SHUT_WR) -> LAST_ACK, FIN emitted -> fin_seq=100, snd_nxt=101
    stack.close(idx, 10);
    try std.testing.expectEqual(TcpState.LAST_ACK, c.state);
    var out: TcpOutSegment = undefined;
    try std.testing.expect(stack.pollTransmit(10, &out));
    try std.testing.expect(c.fin_sent);

    // Peer ACKs our FIN (ack_num = 101): state becomes CLOSED, but in_use stays true while owned!
    var ack_pkt: [20]u8 = @splat(0);
    std.mem.writeInt(u16, ack_pkt[0..2], 41000, .big);
    std.mem.writeInt(u16, ack_pkt[2..4], 8080, .big);
    std.mem.writeInt(u32, ack_pkt[4..8], 500, .big);
    std.mem.writeInt(u32, ack_pkt[8..12], 101, .big);
    ack_pkt[12] = 0x50;
    ack_pkt[13] = TCP_FLAG_ACK;
    std.mem.writeInt(u16, ack_pkt[14..16], 32768, .big);
    @as(*align(1) u16, @ptrCast(&ack_pkt[16])).* = tcpChecksum(.{ 10, 0, 3, 2 }, .{ 10, 0, 3, 20 }, &ack_pkt);
    _ = stack.onSegment(.{ 10, 0, 3, 2 }, .{ 10, 0, 3, 20 }, &ack_pkt, 11);

    try std.testing.expectEqual(TcpState.CLOSED, c.state);
    try std.testing.expect(c.in_use);
    // allocConn must NOT reuse `idx` while owner_sock_idx != null
    const idx2 = stack.allocConn().?;
    try std.testing.expect(idx2 != idx);

    // Once socket closes, slot is freed
    c.owner_sock_idx = null;
    stack.close(idx, 12);
    try std.testing.expect(!c.in_use);

    // Also test TIME_WAIT expiry while socket still owns conn
    var c2 = &stack.conns[idx2];
    c2.owner_sock_idx = 8;
    c2.state = .TIME_WAIT;
    c2.time_wait_deadline = 20;
    _ = stack.onTimerTick(20);
    try std.testing.expectEqual(TcpState.CLOSED, c2.state);
    try std.testing.expect(c2.in_use);
    c2.owner_sock_idx = null;
    stack.close(idx2, 21);
    try std.testing.expect(!c2.in_use);
}
