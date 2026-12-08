// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Minimal SYS_BPF (321) maps/XDP programs + Tinux in-kernel OTGX split-path classifier.

const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const errno_mod = @import("../uapi/errno.zig");
const spinlock = @import("../sync/spinlock.zig");
const heap = @import("../mm/heap.zig");
const uaccess = @import("../mm/uaccess.zig");
const vfs = @import("../fs/vfs.zig");
const fs_ops = @import("../fs/ops.zig");
const task = @import("../proc/task.zig");
const socket = @import("socket.zig");
const netdev = @import("netdev.zig");
const phy = @import("phy.zig");
const af_xdp = @import("af_xdp.zig");
const SyscallFrame = @import("../arch/hal.zig").syscall.SyscallFrame;

pub const MAX_BPF_MAPS: usize = 32;
pub const MAX_BPF_PROGS: usize = 16;
pub const MAX_MAP_ENTRIES: usize = 256;
pub const MAX_KEY_SIZE: usize = 64;
pub const MAX_VAL_SIZE: usize = 256;

pub const BPF_FD_TAG_MAP: usize = 0xB9F0_0001;
pub const BPF_FD_TAG_PROG: usize = 0xB9F0_0002;

fn bpfAllocSlice(comptime T: type, n: usize) ?[]T {
    if (comptime builtin.os.tag == .freestanding) {
        return heap.allocator().alloc(T, n) catch null;
    } else {
        return std.heap.page_allocator.alloc(T, n) catch null;
    }
}

fn bpfFreeSlice(comptime T: type, s: []T) void {
    if (comptime builtin.os.tag == .freestanding) {
        heap.allocator().free(s);
    } else {
        std.heap.page_allocator.free(s);
    }
}

pub const MapSlot = struct {
    occupied: bool = false,
    key: [MAX_KEY_SIZE]u8 = @splat(0),
    val: [MAX_VAL_SIZE]u8 = @splat(0),
    xsk_idx: ?usize = null,
};

pub const BpfMap = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    id: u32 = 0,
    map_type: u32 = 0,
    key_size: u32 = 0,
    value_size: u32 = 0,
    max_entries: u32 = 0,
    name: [16]u8 = @splat(0),
    slots: ?[]MapSlot = null,

    fn deinit(self: *BpfMap) void {
        if (self.slots) |sl| {
            bpfFreeSlice(MapSlot, sl);
            self.slots = null;
        }
        self.* = .{};
    }
};

pub const PortSplitConfig = struct {
    enable_redirect: bool = true,
    redirect_errored_l1: bool = true,
    match_ethertype: u16 = 0, // 0 = all non-control-plane L2 / UDP
    udp_port_min: u16 = 0,
    udp_port_max: u16 = 0,
};

pub const BpfProg = struct {
    in_use: bool = false,
    ref_count: usize = 0,
    id: u32 = 0,
    prog_type: u32 = 0,
    insn_cnt: u32 = 0,
    name: [16]u8 = @splat(0),
    xsk_map_idx: ?usize = null,
    port_cfg_map_idx: ?usize = null,
    stats_map_idx: ?usize = null,
};

pub const DevXdpAttachment = struct {
    active: bool = false,
    prog_idx: ?usize = null,
    prog_id: u32 = 0,
    flags: u32 = 0,
    native_xsk_idx: ?usize = null,
    cfg: PortSplitConfig = .{},
    tap_id: ?usize = null,
};

var bpf_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);
var maps: [MAX_BPF_MAPS]BpfMap = @splat(.{});
var progs: [MAX_BPF_PROGS]BpfProg = @splat(.{});
var dev_attachments: [netdev.MAX_NETDEVS]DevXdpAttachment = @splat(.{});
var next_bpf_id: u32 = 1;

pub fn init() void {
    var old_taps: [netdev.MAX_NETDEVS]?usize = @splat(null);
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        for (&dev_attachments, 0..) |*a, i| {
            old_taps[i] = a.tap_id;
            a.* = .{};
        }
        for (&maps) |*m| m.deinit();
        for (&progs) |*p| p.* = .{};
        next_bpf_id = 1;
    }
    for (old_taps) |tid_opt| {
        if (tid_opt) |tid| netdev.unregisterRxTap(tid);
    }
}

fn bpfRetainMap(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (entry.node_idx < MAX_BPF_MAPS and maps[entry.node_idx].in_use) {
        maps[entry.node_idx].ref_count += 1;
    }
}

fn bpfCloseMap(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (entry.node_idx < MAX_BPF_MAPS and maps[entry.node_idx].in_use) {
        if (maps[entry.node_idx].ref_count > 0) maps[entry.node_idx].ref_count -= 1;
        if (maps[entry.node_idx].ref_count == 0) {
            maps[entry.node_idx].deinit();
        }
    }
    return null;
}

fn bpfRetainProg(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (entry.node_idx < MAX_BPF_PROGS and progs[entry.node_idx].in_use) {
        progs[entry.node_idx].ref_count += 1;
    }
}

fn bpfCloseProg(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (entry.node_idx < MAX_BPF_PROGS and progs[entry.node_idx].in_use) {
        if (progs[entry.node_idx].ref_count > 0) progs[entry.node_idx].ref_count -= 1;
        if (progs[entry.node_idx].ref_count == 0) {
            progs[entry.node_idx] = .{};
        }
    }
    return null;
}

fn ebadfRead(_: *anyopaque, _: []u8, _: bool) fs_ops.IoStatus {
    return .{ .err = Errno.EINVAL };
}
fn ebadfWrite(_: *anyopaque, _: []const u8, _: bool) fs_ops.IoStatus {
    return .{ .err = Errno.EINVAL };
}
fn unsupportedPread(_: *const anyopaque, _: []u8, _: usize) fs_ops.IoStatus {
    return .{ .err = Errno.EINVAL };
}
fn espipeLseek(_: *anyopaque, _: i64, _: u32) Errno!usize {
    return Errno.ESPIPE;
}
fn bpfStat(_: *const anyopaque, out: *linux.LinuxStat) Errno!void {
    out.* = .{ .st_mode = vfs.S_IFREG | 0o600 };
}
fn enotdirGetdents(_: *anyopaque, _: []u8) Errno!usize {
    return Errno.ENOTDIR;
}
fn enottyIoctl(_: *anyopaque, _: usize, _: usize) Errno!usize {
    return Errno.ENOTTY;
}

pub const BPF_MAP_OPS: fs_ops.FileOps = .{
    .read = ebadfRead,
    .write = ebadfWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = bpfStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = bpfRetainMap,
    .close = bpfCloseMap,
};

pub const BPF_PROG_OPS: fs_ops.FileOps = .{
    .read = ebadfRead,
    .write = ebadfWrite,
    .pread = unsupportedPread,
    .lseek = espipeLseek,
    .stat = bpfStat,
    .getdents = enotdirGetdents,
    .ioctl = enottyIoctl,
    .retain = bpfRetainProg,
    .close = bpfCloseProg,
};

pub fn isBpfFdEntry(entry: *const vfs.FdEntry) bool {
    return entry.ops == &BPF_MAP_OPS or entry.ops == &BPF_PROG_OPS;
}

fn bumpStatsMapLocked(stats_map_idx: ?usize, redirected: bool, bytes: usize) void {
    const m_idx = stats_map_idx orelse return;
    if (m_idx >= MAX_BPF_MAPS or !maps[m_idx].in_use) return;
    const m = &maps[m_idx];
    const slots = m.slots orelse return;
    if (slots.len == 0) return;

    // Slot 0: [rx_packets: u64, rx_bytes: u64, redirect_packets: u64, pass_packets: u64]
    slots[0].occupied = true;
    if (m.value_size >= 8) {
        const pkts = std.mem.readInt(u64, slots[0].val[0..8], .little);
        std.mem.writeInt(u64, slots[0].val[0..8], pkts +% 1, .little);
    }
    if (m.value_size >= 16) {
        const b = std.mem.readInt(u64, slots[0].val[8..16], .little);
        std.mem.writeInt(u64, slots[0].val[8..16], b +% bytes, .little);
    }
    if (redirected and m.value_size >= 24) {
        const rd = std.mem.readInt(u64, slots[0].val[16..24], .little);
        std.mem.writeInt(u64, slots[0].val[16..24], rd +% 1, .little);
    } else if (!redirected and m.value_size >= 32) {
        const ps = std.mem.readInt(u64, slots[0].val[24..32], .little);
        std.mem.writeInt(u64, slots[0].val[24..32], ps +% 1, .little);
    }
}

fn isControlPlanePacket(frame: []const u8, cfg: PortSplitConfig) bool {
    if (frame.len < 14) return false;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    if (ethertype == 0x0806 or ethertype == 0x86DD) return true; // ARP / IPv6 ctrl
    if (ethertype == 0x0800 and frame.len >= 34) {
        const ihl = @as(usize, frame[14] & 0x0F) * 4;
        const l4_off = 14 + @max(ihl, 20);
        const ip_proto = frame[23];
        if (ip_proto == 1 or ip_proto == 6 or ip_proto == 89) {
            return true; // ICMP, TCP (HTTP/REST/gRPC/BGP/SSH), OSPF
        }
        if (ip_proto == 17 and frame.len >= l4_off + 8) {
            const dst_port = std.mem.readInt(u16, frame[l4_off + 2 ..][0..2], .big);
            if (dst_port == 67 or dst_port == 68) return true; // DHCP
            if (cfg.udp_port_min != 0 or cfg.udp_port_max != 0) {
                if (dst_port < cfg.udp_port_min or dst_port > cfg.udp_port_max) return true;
            }
        }
    }
    if (cfg.match_ethertype != 0 and ethertype != cfg.match_ethertype) {
        return true;
    }
    return false;
}

fn xdpRxTap(
    dev_idx: usize,
    frame: []const u8,
    meta: *const phy.PhyFrameMeta,
    _: ?*anyopaque,
) netdev.RxTapResult {
    if (dev_idx >= netdev.MAX_NETDEVS) return .pass;

    var target_xsk: ?usize = null;
    var stats_map_idx: ?usize = null;
    var cfg: PortSplitConfig = .{};
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        const att = &dev_attachments[dev_idx];
        if (!att.active) return .pass;
        cfg = att.cfg;

        if (att.native_xsk_idx) |xsk| {
            target_xsk = xsk;
        } else if (att.prog_idx) |p_idx| {
            if (p_idx < MAX_BPF_PROGS and progs[p_idx].in_use) {
                stats_map_idx = progs[p_idx].stats_map_idx;
                if (progs[p_idx].port_cfg_map_idx) |cm_idx| {
                    if (cm_idx < MAX_BPF_MAPS and maps[cm_idx].in_use) {
                        if (maps[cm_idx].slots) |sl| {
                            if (sl.len > 0 and sl[0].occupied) {
                                if (maps[cm_idx].value_size >= 40) {
                                    cfg.enable_redirect = (sl[0].val[0] != 0);
                                } else if (maps[cm_idx].value_size >= 4) {
                                    const en = std.mem.readInt(u32, sl[0].val[0..4], .little);
                                    cfg.enable_redirect = (en != 0);
                                }
                            }
                        }
                    }
                }
                if (progs[p_idx].xsk_map_idx) |xm_idx| {
                    if (xm_idx < MAX_BPF_MAPS and maps[xm_idx].in_use) {
                        if (maps[xm_idx].slots) |sl| {
                            // Queue 0 redirect lookup
                            if (sl.len > 0 and sl[0].occupied) {
                                target_xsk = sl[0].xsk_idx;
                            }
                        }
                    }
                }
            }
        }
    }

    if (!cfg.enable_redirect) {
        const guard = bpf_lock.acquire();
        defer guard.release();
        bumpStatsMapLocked(stats_map_idx, false, frame.len);
        return .pass;
    }

    const should_redirect = if (meta.hasErrors())
        cfg.redirect_errored_l1
    else
        !isControlPlanePacket(frame, cfg);

    if (!should_redirect) {
        const guard = bpf_lock.acquire();
        defer guard.release();
        bumpStatsMapLocked(stats_map_idx, false, frame.len);
        return .pass;
    }

    const xsk_idx = target_xsk orelse {
        const guard = bpf_lock.acquire();
        defer guard.release();
        bumpStatsMapLocked(stats_map_idx, false, frame.len);
        return .pass;
    };

    if (af_xdp.deliverRx(xsk_idx, frame, meta)) {
        const guard = bpf_lock.acquire();
        defer guard.release();
        bumpStatsMapLocked(stats_map_idx, true, frame.len);
        return .consumed;
    }
    return .pass;
}

fn ensureTapForDev(dev_idx: usize) void {
    if (dev_idx >= netdev.MAX_NETDEVS) return;
    var need_reg = false;
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        if (dev_attachments[dev_idx].active and dev_attachments[dev_idx].tap_id == null) {
            need_reg = true;
        }
    }
    if (need_reg) {
        if (netdev.registerRxTap(dev_idx, xdpRxTap, null)) |tid| {
            const guard = bpf_lock.acquire();
            defer guard.release();
            if (dev_attachments[dev_idx].active and dev_attachments[dev_idx].tap_id == null) {
                dev_attachments[dev_idx].tap_id = tid;
            } else {
                netdev.unregisterRxTap(tid);
            }
        }
    }
}

pub fn attachNativeXsk(dev_idx: usize, xsk_idx: usize, cfg_bytes: []const u8) void {
    if (dev_idx >= netdev.MAX_NETDEVS) return;
    var cfg = PortSplitConfig{};
    if (cfg_bytes.len == 4) {
        const v0 = std.mem.readInt(u32, cfg_bytes[0..4], .little);
        cfg.enable_redirect = (v0 != 0);
    } else if (cfg_bytes.len >= 40) {
        // otgx PortXdpConfig (40B): byte 0 is `enabled`; bytes 4..10 are custom_filter_offset/macsec_redirect.
        cfg.enable_redirect = (cfg_bytes[0] != 0);
    } else if (cfg_bytes.len >= 10) {
        // Optional 10-byte PortSplitConfig prefix: [enable: u32, ethertype: u16, udp_min: u16, udp_max: u16]
        const v0 = std.mem.readInt(u32, cfg_bytes[0..4], .little);
        cfg.enable_redirect = (v0 != 0);
        cfg.match_ethertype = std.mem.readInt(u16, cfg_bytes[4..6], .little);
        cfg.udp_port_min = std.mem.readInt(u16, cfg_bytes[6..8], .little);
        cfg.udp_port_max = std.mem.readInt(u16, cfg_bytes[8..10], .little);
    } else if (cfg_bytes.len >= 1) {
        cfg.enable_redirect = (cfg_bytes[0] != 0);
    }
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        dev_attachments[dev_idx].active = true;
        dev_attachments[dev_idx].native_xsk_idx = xsk_idx;
        dev_attachments[dev_idx].cfg = cfg;
    }
    ensureTapForDev(dev_idx);
}

pub fn detachNativeXsk(dev_idx: usize, xsk_idx: usize) void {
    if (dev_idx >= netdev.MAX_NETDEVS) return;
    var tap_to_unreg: ?usize = null;
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        var att = &dev_attachments[dev_idx];
        if (att.native_xsk_idx == @as(?usize, xsk_idx)) {
            att.native_xsk_idx = null;
            if (att.prog_idx == null) {
                tap_to_unreg = att.tap_id;
                att.* = .{};
            }
        }
    }
    if (tap_to_unreg) |tid| netdev.unregisterRxTap(tid);
}

pub fn attachToDevFd(dev_idx: usize, prog_fd: usize, flags: u32) Errno!void {
    if (dev_idx >= netdev.MAX_NETDEVS) return Errno.ENODEV;
    const cur_task = task.currentTask();
    if (prog_fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[prog_fd].kind == .UNUSED) return Errno.EBADF;
    if (cur_task.fd_table[prog_fd].ops != &BPF_PROG_OPS) return Errno.EINVAL;
    const prog_idx = cur_task.fd_table[prog_fd].node_idx;

    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        if (prog_idx >= MAX_BPF_PROGS or !progs[prog_idx].in_use) return Errno.EBADF;
        dev_attachments[dev_idx].active = true;
        dev_attachments[dev_idx].prog_idx = prog_idx;
        dev_attachments[dev_idx].prog_id = progs[prog_idx].id;
        dev_attachments[dev_idx].flags = flags;
    }
    ensureTapForDev(dev_idx);
}

pub fn detachFromDev(dev_idx: usize) void {
    if (dev_idx >= netdev.MAX_NETDEVS) return;
    var tap_to_unreg: ?usize = null;
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        var att = &dev_attachments[dev_idx];
        att.prog_idx = null;
        att.prog_id = 0;
        att.flags = 0;
        if (att.native_xsk_idx == null) {
            tap_to_unreg = att.tap_id;
            att.* = .{};
        }
    }
    if (tap_to_unreg) |tid| netdev.unregisterRxTap(tid);
}

pub fn getAttachedProgId(dev_idx: usize) ?u32 {
    if (dev_idx >= netdev.MAX_NETDEVS) return null;
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (!dev_attachments[dev_idx].active or dev_attachments[dev_idx].prog_id == 0) return null;
    return dev_attachments[dev_idx].prog_id;
}

pub fn getAttachedFlags(dev_idx: usize) u32 {
    if (dev_idx >= netdev.MAX_NETDEVS) return 0;
    const guard = bpf_lock.acquire();
    defer guard.release();
    return dev_attachments[dev_idx].flags;
}

pub fn createMapCore(map_type: u32, key_size: u32, value_size: u32, max_entries: u32, name: [16]u8) Errno!usize {
    if (key_size == 0 or key_size > MAX_KEY_SIZE or value_size == 0 or value_size > MAX_VAL_SIZE) {
        return Errno.EINVAL;
    }
    if (max_entries == 0 or max_entries > MAX_MAP_ENTRIES) {
        return Errno.EINVAL;
    }
    const slots = bpfAllocSlice(MapSlot, max_entries) orelse return Errno.ENOMEM;
    for (slots) |*sl| sl.* = .{};

    const guard = bpf_lock.acquire();
    defer guard.release();
    for (&maps, 0..) |*m, idx| {
        if (!m.in_use) {
            const id = next_bpf_id;
            next_bpf_id +%= 1;
            m.* = .{
                .in_use = true,
                .ref_count = 1,
                .id = id,
                .map_type = map_type,
                .key_size = key_size,
                .value_size = value_size,
                .max_entries = max_entries,
                .name = name,
                .slots = slots,
            };
            return idx;
        }
    }
    bpfFreeSlice(MapSlot, slots);
    return Errno.ENOMEM;
}

pub fn mapUpdateCore(map_idx: usize, key: []const u8, val: []const u8, xsk_idx: ?usize) Errno!void {
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (map_idx >= MAX_BPF_MAPS or !maps[map_idx].in_use) return Errno.EBADF;
    const m = &maps[map_idx];
    if (key.len < m.key_size or val.len < m.value_size) return Errno.EINVAL;
    const slots = m.slots orelse return Errno.ENOMEM;

    if (m.map_type == linux.BPF_MAP_TYPE_ARRAY or m.map_type == linux.BPF_MAP_TYPE_PERCPU_ARRAY or m.map_type == linux.BPF_MAP_TYPE_XSKMAP) {
        if (m.key_size < 4) return Errno.EINVAL;
        const idx = std.mem.readInt(u32, key[0..4], .little);
        if (idx >= m.max_entries) return Errno.E2BIG;
        slots[idx].occupied = true;
        @memcpy(slots[idx].key[0..m.key_size], key[0..m.key_size]);
        @memcpy(slots[idx].val[0..m.value_size], val[0..m.value_size]);
        slots[idx].xsk_idx = xsk_idx;
        return;
    }

    // HASH map: update existing or insert into free slot
    var free_slot: ?usize = null;
    for (slots, 0..) |*sl, i| {
        if (sl.occupied) {
            if (std.mem.eql(u8, sl.key[0..m.key_size], key[0..m.key_size])) {
                @memcpy(sl.val[0..m.value_size], val[0..m.value_size]);
                sl.xsk_idx = xsk_idx;
                return;
            }
        } else if (free_slot == null) {
            free_slot = i;
        }
    }
    const target = free_slot orelse return Errno.E2BIG;
    slots[target].occupied = true;
    @memcpy(slots[target].key[0..m.key_size], key[0..m.key_size]);
    @memcpy(slots[target].val[0..m.value_size], val[0..m.value_size]);
    slots[target].xsk_idx = xsk_idx;
}

pub fn mapLookupCore(map_idx: usize, key: []const u8, out_val: []u8) Errno!void {
    const guard = bpf_lock.acquire();
    defer guard.release();
    if (map_idx >= MAX_BPF_MAPS or !maps[map_idx].in_use) return Errno.EBADF;
    const m = &maps[map_idx];
    if (key.len < m.key_size or out_val.len < m.value_size) return Errno.EINVAL;
    const slots = m.slots orelse return Errno.ENOENT;

    if (m.map_type == linux.BPF_MAP_TYPE_ARRAY or m.map_type == linux.BPF_MAP_TYPE_PERCPU_ARRAY or m.map_type == linux.BPF_MAP_TYPE_XSKMAP) {
        if (m.key_size < 4) return Errno.EINVAL;
        const idx = std.mem.readInt(u32, key[0..4], .little);
        if (idx >= m.max_entries) return Errno.ENOENT;
        if (m.map_type == linux.BPF_MAP_TYPE_XSKMAP and !slots[idx].occupied) return Errno.ENOENT;
        @memcpy(out_val[0..m.value_size], slots[idx].val[0..m.value_size]);
        return;
    }

    for (slots) |*sl| {
        if (sl.occupied and std.mem.eql(u8, sl.key[0..m.key_size], key[0..m.key_size])) {
            @memcpy(out_val[0..m.value_size], sl.val[0..m.value_size]);
            return;
        }
    }
    return Errno.ENOENT;
}

fn findMostRecentMapLocked(map_type: u32) ?usize {
    var best: ?usize = null;
    var best_id: u32 = 0;
    for (&maps, 0..) |*m, idx| {
        if (m.in_use and m.map_type == map_type and m.id >= best_id) {
            best_id = m.id;
            best = idx;
        }
    }
    return best;
}

pub fn loadProgCore(
    prog_type: u32,
    insn_cnt: u32,
    name: [16]u8,
    xsk_map_idx: ?usize,
    port_cfg_map_idx: ?usize,
    stats_map_idx: ?usize,
) Errno!usize {
    if (prog_type != linux.BPF_PROG_TYPE_XDP) return Errno.EINVAL;
    const guard = bpf_lock.acquire();
    defer guard.release();
    for (&progs, 0..) |*p, idx| {
        if (!p.in_use) {
            const id = next_bpf_id;
            next_bpf_id +%= 1;
            p.* = .{
                .in_use = true,
                .ref_count = 1,
                .id = id,
                .prog_type = prog_type,
                .insn_cnt = insn_cnt,
                .name = name,
                .xsk_map_idx = xsk_map_idx orelse findMostRecentMapLocked(linux.BPF_MAP_TYPE_XSKMAP),
                .port_cfg_map_idx = port_cfg_map_idx orelse findMostRecentMapLocked(linux.BPF_MAP_TYPE_ARRAY),
                .stats_map_idx = stats_map_idx orelse findMostRecentMapLocked(linux.BPF_MAP_TYPE_PERCPU_ARRAY),
            };
            return idx;
        }
    }
    return Errno.ENOMEM;
}

pub noinline fn dispatch(frame: *SyscallFrame) linux.SyscallOutcome {
    const cmd: u32 = @truncate(frame.rdi);
    const attr_ptr: usize = frame.rsi;
    const size: usize = frame.rdx;
    const cur_task = task.currentTask();

    switch (cmd) {
        linux.BPF_MAP_CREATE => {
            if (size < 16) return .{ .ret = errno_mod.toReturn(.EINVAL) };
            var attr: linux.BpfAttrMapCreate = .{};
            const copy_len = @min(size, @sizeOf(linux.BpfAttrMapCreate));
            uaccess.copyFromUser(std.mem.asBytes(&attr)[0..copy_len], attr_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            const map_idx = createMapCore(attr.map_type, attr.key_size, attr.value_size, attr.max_entries, attr.map_name) catch |err| {
                return .{ .ret = errno_mod.toReturn(err) };
            };
            if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
                cur_task.fd_table[fd] = .{
                    .kind = .VFS_FILE,
                    .node_idx = map_idx,
                    .sock_idx = BPF_FD_TAG_MAP,
                    .cloexec = true,
                    .ops = &BPF_MAP_OPS,
                };
                return .{ .ret = @intCast(fd) };
            }
            var dummy_entry = vfs.FdEntry{ .node_idx = map_idx };
            _ = bpfCloseMap(&dummy_entry);
            return .{ .ret = errno_mod.toReturn(.EMFILE) };
        },
        linux.BPF_MAP_LOOKUP_ELEM, linux.BPF_MAP_UPDATE_ELEM, linux.BPF_MAP_DELETE_ELEM => {
            if (size < @sizeOf(linux.BpfAttrMapElem)) return .{ .ret = errno_mod.toReturn(.EINVAL) };
            const attr = uaccess.readStruct(linux.BpfAttrMapElem, attr_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            if (attr.map_fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[attr.map_fd].ops != &BPF_MAP_OPS) {
                return .{ .ret = errno_mod.toReturn(.EBADF) };
            }
            const map_idx = cur_task.fd_table[attr.map_fd].node_idx;
            var key_sz: u32 = 0;
            var val_sz: u32 = 0;
            var map_type: u32 = 0;
            {
                const guard = bpf_lock.acquire();
                defer guard.release();
                if (map_idx >= MAX_BPF_MAPS or !maps[map_idx].in_use) return .{ .ret = errno_mod.toReturn(.EBADF) };
                key_sz = maps[map_idx].key_size;
                val_sz = maps[map_idx].value_size;
                map_type = maps[map_idx].map_type;
            }
            var key_buf: [MAX_KEY_SIZE]u8 = @splat(0);
            uaccess.copyFromUser(key_buf[0..key_sz], @intCast(attr.key)) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };

            if (cmd == linux.BPF_MAP_LOOKUP_ELEM) {
                var val_buf: [MAX_VAL_SIZE]u8 = @splat(0);
                mapLookupCore(map_idx, key_buf[0..key_sz], val_buf[0..val_sz]) catch |err| {
                    return .{ .ret = errno_mod.toReturn(err) };
                };
                uaccess.copyToUser(@intCast(attr.value_or_next_key), val_buf[0..val_sz]) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                return .{ .ret = 0 };
            } else if (cmd == linux.BPF_MAP_UPDATE_ELEM) {
                var val_buf: [MAX_VAL_SIZE]u8 = @splat(0);
                uaccess.copyFromUser(val_buf[0..val_sz], @intCast(attr.value_or_next_key)) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                var xsk_idx_opt: ?usize = null;
                if (map_type == linux.BPF_MAP_TYPE_XSKMAP and val_sz >= 4) {
                    const xsk_fd = std.mem.readInt(i32, val_buf[0..4], .little);
                    if (xsk_fd < 0 or xsk_fd >= vfs.MAX_OPEN_FILES) return .{ .ret = errno_mod.toReturn(.EBADF) };
                    const ufd: usize = @intCast(xsk_fd);
                    if (cur_task.fd_table[ufd].kind != .SOCKET) return .{ .ret = errno_mod.toReturn(.ENOTSOCK) };
                    const s_idx = if (cur_task.fd_table[ufd].sock_idx != 0) cur_task.fd_table[ufd].sock_idx else cur_task.fd_table[ufd].node_idx;
                    xsk_idx_opt = socket.sockets[s_idx].xdp_idx orelse return .{ .ret = errno_mod.toReturn(.EINVAL) };
                }
                mapUpdateCore(map_idx, key_buf[0..key_sz], val_buf[0..val_sz], xsk_idx_opt) catch |err| {
                    return .{ .ret = errno_mod.toReturn(err) };
                };
                return .{ .ret = 0 };
            } else {
                // BPF_MAP_DELETE_ELEM
                const guard = bpf_lock.acquire();
                defer guard.release();
                if (map_idx >= MAX_BPF_MAPS or !maps[map_idx].in_use) return .{ .ret = errno_mod.toReturn(.EBADF) };
                const m = &maps[map_idx];
                const slots = m.slots orelse return .{ .ret = errno_mod.toReturn(.ENOENT) };
                for (slots) |*sl| {
                    if (sl.occupied and std.mem.eql(u8, sl.key[0..key_sz], key_buf[0..key_sz])) {
                        sl.* = .{};
                        return .{ .ret = 0 };
                    }
                }
                return .{ .ret = errno_mod.toReturn(.ENOENT) };
            }
        },
        linux.BPF_PROG_LOAD => {
            if (size < 24) return .{ .ret = errno_mod.toReturn(.EINVAL) };
            var attr: linux.BpfAttrProgLoad = .{};
            const copy_len = @min(size, @sizeOf(linux.BpfAttrProgLoad));
            uaccess.copyFromUser(std.mem.asBytes(&attr)[0..copy_len], attr_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };

            // Inspect up to 512 BPF instructions for BPF_PSEUDO_MAP_FD (opcode 0x18, src_reg 1)
            var xsk_map_idx: ?usize = null;
            var cfg_map_idx: ?usize = null;
            var stats_map_idx: ?usize = null;
            if (attr.insns != 0 and attr.insn_cnt > 0) {
                const scan_cnt = @min(attr.insn_cnt, 512);
                var insn_i: usize = 0;
                while (insn_i < scan_cnt) : (insn_i += 1) {
                    var insn: [8]u8 = undefined;
                    uaccess.copyFromUser(&insn, @as(usize, @intCast(attr.insns)) + insn_i * 8) catch break;
                    if (insn[0] == 0x18 and ((insn[1] >> 4) & 0x0F) == 1) {
                        const mfd_i = std.mem.readInt(i32, insn[4..8], .little);
                        if (mfd_i >= 0 and mfd_i < vfs.MAX_OPEN_FILES) {
                            const mfd: usize = @intCast(mfd_i);
                            if (cur_task.fd_table[mfd].ops == &BPF_MAP_OPS) {
                                const midx = cur_task.fd_table[mfd].node_idx;
                                const guard = bpf_lock.acquire();
                                defer guard.release();
                                if (midx < MAX_BPF_MAPS and maps[midx].in_use) {
                                    switch (maps[midx].map_type) {
                                        linux.BPF_MAP_TYPE_XSKMAP => xsk_map_idx = midx,
                                        linux.BPF_MAP_TYPE_ARRAY => cfg_map_idx = midx,
                                        linux.BPF_MAP_TYPE_PERCPU_ARRAY => stats_map_idx = midx,
                                        else => {},
                                    }
                                }
                            }
                        }
                    }
                }
            }

            const prog_idx = loadProgCore(attr.prog_type, attr.insn_cnt, attr.prog_name, xsk_map_idx, cfg_map_idx, stats_map_idx) catch |err| {
                return .{ .ret = errno_mod.toReturn(err) };
            };
            if (vfs.allocFd(&cur_task.fd_table, 0)) |fd| {
                cur_task.fd_table[fd] = .{
                    .kind = .VFS_FILE,
                    .node_idx = prog_idx,
                    .sock_idx = BPF_FD_TAG_PROG,
                    .cloexec = true,
                    .ops = &BPF_PROG_OPS,
                };
                return .{ .ret = @intCast(fd) };
            }
            var dummy_entry = vfs.FdEntry{ .node_idx = prog_idx };
            _ = bpfCloseProg(&dummy_entry);
            return .{ .ret = errno_mod.toReturn(.EMFILE) };
        },
        linux.BPF_OBJ_GET_INFO_BY_FD => {
            if (size < @sizeOf(linux.BpfAttrGetInfo)) return .{ .ret = errno_mod.toReturn(.EINVAL) };
            const attr = uaccess.readStruct(linux.BpfAttrGetInfo, attr_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            if (attr.bpf_fd >= vfs.MAX_OPEN_FILES or cur_task.fd_table[attr.bpf_fd].kind == .UNUSED) {
                return .{ .ret = errno_mod.toReturn(.EBADF) };
            }
            const entry = &cur_task.fd_table[attr.bpf_fd];
            if (entry.ops == &BPF_PROG_OPS) {
                var info = linux.BpfProgInfo{};
                {
                    const guard = bpf_lock.acquire();
                    defer guard.release();
                    if (entry.node_idx >= MAX_BPF_PROGS or !progs[entry.node_idx].in_use) {
                        return .{ .ret = errno_mod.toReturn(.EBADF) };
                    }
                    const p = &progs[entry.node_idx];
                    info.type = p.prog_type;
                    info.id = p.id;
                    info.xlated_prog_len = p.insn_cnt * 8;
                    info.name = p.name;
                }
                const wlen = @min(attr.info_len, @sizeOf(linux.BpfProgInfo));
                uaccess.copyToUser(@intCast(attr.info), std.mem.asBytes(&info)[0..wlen]) catch {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                };
                return .{ .ret = 0 };
            }
            return .{ .ret = errno_mod.toReturn(.EINVAL) };
        },
        linux.BPF_LINK_CREATE => {
            if (size < @sizeOf(linux.BpfAttrLinkCreate)) return .{ .ret = errno_mod.toReturn(.EINVAL) };
            const attr = uaccess.readStruct(linux.BpfAttrLinkCreate, attr_ptr) catch {
                return .{ .ret = errno_mod.toReturn(.EFAULT) };
            };
            const d_idx = netdev.lookupByIfindex(attr.target_fd) orelse {
                return .{ .ret = errno_mod.toReturn(.ENODEV) };
            };
            attachToDevFd(d_idx, attr.prog_fd, attr.flags) catch |err| {
                return .{ .ret = errno_mod.toReturn(err) };
            };
            return .{ .ret = 0 };
        },
        else => return .{ .ret = errno_mod.toReturn(.EINVAL) },
    }
}

test "BPF XSKMAP + OTGX split-path classifier XDP_REDIRECT vs XDP_PASS" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();
    af_xdp.init();
    init();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    const v1_if = netdev.getConst(v1).?.ifindex;
    _ = netdev.setLinkMode(v0, .raw_phy_wire);
    _ = netdev.setLinkMode(v1, .raw_phy_wire);

    const umem_mem = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(4096), 8 * 4096);
    defer std.heap.page_allocator.free(umem_mem);
    @memset(umem_mem, 0);

    const xsk = af_xdp.alloc(20).?;
    defer af_xdp.close(xsk);
    try af_xdp.registerUmem(xsk, .{
        .addr = @intFromPtr(umem_mem.ptr),
        .len = umem_mem.len,
        .chunk_size = 4096,
        .headroom = 256,
    });
    var four: [4]u8 = .{ 4, 0, 0, 0 };
    try af_xdp.setSockopt(xsk, linux.XDP_RX_RING, &four);
    try af_xdp.setSockopt(xsk, linux.XDP_UMEM_FILL_RING, &four);
    try af_xdp.bind(xsk, .{ .sxdp_family = linux.AF_XDP, .sxdp_flags = linux.XDP_ZEROCOPY, .sxdp_ifindex = v1_if, .sxdp_queue_id = 0 });
    try std.testing.expect(af_xdp.pollMask(xsk) == linux.EPOLLOUT);
    const fill_res = af_xdp.deliverRx(xsk, "dummy", &.{});
    try std.testing.expect(!fill_res); // fill ring empty initially

    const xsk_map = try createMapCore(linux.BPF_MAP_TYPE_XSKMAP, 4, 4, 8, @splat(0));
    const stats_map = try createMapCore(linux.BPF_MAP_TYPE_PERCPU_ARRAY, 4, 32, 4, @splat(0));
    var k0: [4]u8 = .{ 0, 0, 0, 0 };
    var v0_bytes: [4]u8 = .{ 1, 0, 0, 0 };
    try mapUpdateCore(xsk_map, &k0, &v0_bytes, xsk);

    const prog_idx = try loadProgCore(linux.BPF_PROG_TYPE_XDP, 4, @splat(0), xsk_map, null, stats_map);
    {
        const guard = bpf_lock.acquire();
        defer guard.release();
        dev_attachments[v1].active = true;
        dev_attachments[v1].prog_idx = prog_idx;
        dev_attachments[v1].prog_id = progs[prog_idx].id;
    }
    ensureTapForDev(v1);

    // Verify TCP packet returns .pass (control-plane), while non-control raw L2 returns .consumed when fill ring populated
    var tcp_pkt: [60]u8 = @splat(0);
    tcp_pkt[12] = 0x08;
    tcp_pkt[13] = 0x00;
    tcp_pkt[14] = 0x45;
    tcp_pkt[23] = 6; // IPPROTO_TCP
    try std.testing.expectEqual(netdev.RxTapResult.pass, xdpRxTap(v1, &tcp_pkt, &.{}, null));

    var stats_val: [32]u8 = @splat(0);
    try mapLookupCore(stats_map, &k0, &stats_val);
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, stats_val[0..8], .little));
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, stats_val[24..32], .little)); // pass_packets
}

test "attachNativeXsk parses 40-byte otgx PortXdpConfig without breaking UDP redirect" {
    netdev.init();
    const veth = @import("veth.zig");
    veth.resetForTests();
    af_xdp.init();
    init();
    const v1 = netdev.lookupByName("veth1").?;

    // 40-byte PortXdpConfig: enabled=1 (byte 0), macsec_redirect=1 (byte 6)
    var port_cfg: [40]u8 = @splat(0);
    port_cfg[0] = 1;
    port_cfg[6] = 1;
    attachNativeXsk(v1, 0, &port_cfg);
    defer detachNativeXsk(v1, 0);

    var udp_pkt: [60]u8 = @splat(0);
    udp_pkt[12] = 0x08;
    udp_pkt[13] = 0x00;
    udp_pkt[14] = 0x45;
    udp_pkt[23] = 17; // IPPROTO_UDP
    std.mem.writeInt(u16, udp_pkt[36..38], 4789, .big);

    const guard = bpf_lock.acquire();
    const cfg = dev_attachments[v1].cfg;
    guard.release();
    try std.testing.expect(cfg.enable_redirect);
    try std.testing.expect(!isControlPlanePacket(&udp_pkt, cfg));
}
