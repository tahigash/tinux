// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Linux AArch64 (asm-generic/unistd.h) SVC #0 ABI, RamFS, and runtime state (TASK-040).

const std = @import("std");
const builtin = @import("builtin");
const mmu = @import("mmu.zig");
const pl011 = @import("pl011.zig");
const timer = @import("timer.zig");
const elf_loader = @import("elf_loader.zig");
const virtio_mmio = @import("virtio_mmio.zig");
const hal = @import("../hal.zig");

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

const asm_exit = if (is_a64_freestanding) struct {
    extern fn aarch64SemihostingExit(code: u64) callconv(.c) noreturn;
} else struct {};

// Canonical Linux AArch64 syscall numbers (asm-generic/unistd.h)
pub const SYS_GETCWD: u64 = 17;
pub const SYS_FCNTL: u64 = 25;
pub const SYS_IOCTL: u64 = 29;
pub const SYS_MKDIRAT: u64 = 34;
pub const SYS_UNLINKAT: u64 = 35;
pub const SYS_OPENAT: u64 = 56;
pub const SYS_CLOSE: u64 = 57;
pub const SYS_GETDENTS64: u64 = 61;
pub const SYS_LSEEK: u64 = 62;
pub const SYS_READ: u64 = 63;
pub const SYS_WRITE: u64 = 64;
pub const SYS_READV: u64 = 65;
pub const SYS_WRITEV: u64 = 66;
pub const SYS_PREAD64: u64 = 67;
pub const SYS_PWRITE64: u64 = 68;
pub const SYS_NEWFSTATAT: u64 = 79;
pub const SYS_FSTAT: u64 = 80;
pub const SYS_EXIT: u64 = 93;
pub const SYS_EXIT_GROUP: u64 = 94;
pub const SYS_SET_TID_ADDRESS: u64 = 96;
pub const SYS_FUTEX: u64 = 98;
pub const SYS_NANOSLEEP: u64 = 101;
pub const SYS_CLOCK_GETTIME: u64 = 113;
pub const SYS_SCHED_YIELD: u64 = 124;
pub const SYS_RT_SIGACTION: u64 = 134;
pub const SYS_RT_SIGPROCMASK: u64 = 135;
pub const SYS_UNAME: u64 = 160;
pub const SYS_GETPID: u64 = 172;
pub const SYS_GETPPID: u64 = 173;
pub const SYS_GETUID: u64 = 174;
pub const SYS_GETEUID: u64 = 175;
pub const SYS_GETGID: u64 = 176;
pub const SYS_GETEGID: u64 = 177;
pub const SYS_GETTID: u64 = 178;
pub const SYS_SYSINFO: u64 = 179;
pub const SYS_BRK: u64 = 214;
pub const SYS_MUNMAP: u64 = 215;
pub const SYS_MMAP: u64 = 222;
pub const SYS_MPROTECT: u64 = 226;
pub const SYS_MADVISE: u64 = 233;
pub const SYS_PRLIMIT64: u64 = 261;
pub const SYS_GETRANDOM: u64 = 278;
pub const SYS_STATX: u64 = 291;

pub const AT_FDCWD: isize = -100;

pub const LinuxStatAArch64 = extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_mode: u32 = 0,
    st_nlink: u32 = 1,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    st_rdev: u64 = 0,
    __pad1: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i32 = 4096,
    __pad2: i32 = 0,
    st_blocks: i64 = 0,
    st_atime_sec: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime_sec: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime_sec: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [2]u32 = .{ 0, 0 },

    comptime {
        std.debug.assert(@sizeOf(LinuxStatAArch64) == 128);
        std.debug.assert(@offsetOf(LinuxStatAArch64, "st_mode") == 16);
        std.debug.assert(@offsetOf(LinuxStatAArch64, "st_size") == 48);
    }
};

pub const LinuxUtsname = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxUtsname) == 390);
    }
};

pub const LinuxTimespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxTimespec) == 16);
    }
};

pub const LinuxIovec = extern struct {
    iov_base: u64 = 0,
    iov_len: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxIovec) == 16);
    }
};

const CpioHeader = extern struct {
    c_magic: [6]u8,
    c_ino: [8]u8,
    c_mode: [8]u8,
    c_uid: [8]u8,
    c_gid: [8]u8,
    c_nlink: [8]u8,
    c_mtime: [8]u8,
    c_filesize: [8]u8,
    c_devmajor: [8]u8,
    c_devminor: [8]u8,
    c_rdevmajor: [8]u8,
    c_rdevminor: [8]u8,
    c_namesize: [8]u8,
    c_check: [8]u8,
};

const NodeKind = enum {
    cpio_ro,
    tmp_rw,
    dev_null,
    dev_zero,
    dev_vda,
    proc_hal,
};

const VNode = struct {
    in_use: bool = false,
    kind: NodeKind = .cpio_ro,
    mode: u32 = 0,
    path_len: usize = 0,
    path_buf: [128]u8 = @splat(0),
    ro_slice: []const u8 = &.{},
    rw_page_phys: usize = 0,
    rw_len: usize = 0,

    fn name(self: *const VNode) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

const OpenFd = struct {
    in_use: bool = false,
    is_tty: bool = false,
    node_idx: usize = 0,
    offset: usize = 0,
};

const MAX_NODES: usize = 64;
const MAX_FDS: usize = 64;

var vnodes: [MAX_NODES]VNode = @splat(.{});
var fds: [MAX_FDS]OpenFd = @splat(.{});
var proc_hal_buf: [256]u8 = @splat(0);
var proc_hal_len: usize = 0;

var active_l0_phys: usize = 0;
var user_brk_start: usize = 0x0040_0000;
var user_brk_current: usize = 0x0040_0000;
var next_mmap_vaddr: usize = 0x2000_0000;
var rng_state: u64 = 0x9E37_79B9_7F4A_7C15;

pub fn setProcessContext(l0_phys: usize, brk_base: usize) void {
    active_l0_phys = l0_phys;
    user_brk_start = brk_base;
    user_brk_current = brk_base;
    next_mmap_vaddr = 0x2000_0000;

    fds = @splat(.{});
    fds[0] = .{ .in_use = true, .is_tty = true };
    fds[1] = .{ .in_use = true, .is_tty = true };
    fds[2] = .{ .in_use = true, .is_tty = true };
}

fn trimPath(raw: []const u8) []const u8 {
    var s = raw;
    while (s.len > 0 and (s[0] == '/' or s[0] == '.')) {
        if (s[0] == '.') {
            if (s.len == 1) return "";
            if (s[1] == '/') {
                s = s[2..];
                continue;
            }
            break;
        }
        s = s[1..];
    }
    return s;
}

fn findNode(path: []const u8) ?usize {
    const clean = trimPath(path);
    if (clean.len == 0) return null;
    for (0..MAX_NODES) |i| {
        if (vnodes[i].in_use and std.mem.eql(u8, vnodes[i].name(), clean)) {
            return i;
        }
    }
    return null;
}

fn allocNode(path: []const u8, kind: NodeKind, mode: u32) ?usize {
    const clean = trimPath(path);
    if (clean.len == 0 or clean.len >= 128) return null;
    if (findNode(clean)) |existing| {
        vnodes[existing].kind = kind;
        vnodes[existing].mode = mode;
        return existing;
    }
    for (0..MAX_NODES) |i| {
        if (!vnodes[i].in_use) {
            vnodes[i] = .{
                .in_use = true,
                .kind = kind,
                .mode = mode,
                .path_len = clean.len,
            };
            @memcpy(vnodes[i].path_buf[0..clean.len], clean);
            return i;
        }
    }
    return null;
}

pub fn initFsAndUnpack(cpio_bytes: []const u8) usize {
    vnodes = @splat(.{});
    _ = allocNode("dev/null", .dev_null, 0o020666);
    _ = allocNode("dev/zero", .dev_zero, 0o020666);
    _ = allocNode("dev/vda", .dev_vda, 0o060660);

    const hal_txt = hal.formatProcHal(&proc_hal_buf);
    proc_hal_len = hal_txt.len;
    if (allocNode("proc/hal", .proc_hal, 0o100444)) |idx| {
        vnodes[idx].ro_slice = proc_hal_buf[0..proc_hal_len];
    }

    var count: usize = 0;
    var offset: usize = 0;
    while (offset + @sizeOf(CpioHeader) <= cpio_bytes.len) {
        const hdr = @as(*align(1) const CpioHeader, @ptrCast(cpio_bytes.ptr + offset));
        if (!std.mem.eql(u8, &hdr.c_magic, "070701") and !std.mem.eql(u8, &hdr.c_magic, "070702")) break;
        const mode: u32 = @truncate(std.fmt.parseInt(usize, &hdr.c_mode, 16) catch 0);
        const fsize = std.fmt.parseInt(usize, &hdr.c_filesize, 16) catch 0;
        const nsize = std.fmt.parseInt(usize, &hdr.c_namesize, 16) catch 0;
        if (nsize == 0) break;
        const n_start = offset + @sizeOf(CpioHeader);
        if (n_start + nsize > cpio_bytes.len) break;
        const raw_name = std.mem.sliceTo(cpio_bytes[n_start .. n_start + nsize], 0);
        if (std.mem.eql(u8, raw_name, "TRAILER!!!")) break;
        const d_start = std.mem.alignForward(usize, n_start + nsize, 4);
        if (d_start + fsize > cpio_bytes.len) break;
        const payload = cpio_bytes[d_start .. d_start + fsize];
        if (allocNode(raw_name, .cpio_ro, mode)) |idx| {
            vnodes[idx].ro_slice = payload;
            count += 1;
        }
        offset = std.mem.alignForward(usize, d_start + fsize, 4);
    }
    return count;
}

pub fn lookupFile(path: []const u8) ?[]const u8 {
    const idx = findNode(path) orelse return null;
    return vnodes[idx].ro_slice;
}

fn copyFromUser(uaddr: usize, dst: []u8) bool {
    if (dst.len == 0) return true;
    var off: usize = 0;
    while (off < dst.len) {
        const va = uaddr + off;
        if (!elf_loader.isAllowedUserVaddr(va)) return false;
        const page_off = va & (mmu.PAGE_SIZE - 1);
        const chunk = @min(dst.len - off, mmu.PAGE_SIZE - page_off);
        const pa = mmu.translate(active_l0_phys, va) orelse return false;
        const src = @as([*]const u8, @ptrFromInt(mmu.physToVirt(pa)))[0..chunk];
        @memcpy(dst[off .. off + chunk], src);
        off += chunk;
    }
    return true;
}

fn copyToUser(uaddr: usize, src: []const u8) bool {
    if (src.len == 0) return true;
    var off: usize = 0;
    while (off < src.len) {
        const va = uaddr + off;
        if (!elf_loader.isAllowedUserVaddr(va)) return false;
        const page_off = va & (mmu.PAGE_SIZE - 1);
        const chunk = @min(src.len - off, mmu.PAGE_SIZE - page_off);
        const pa = mmu.translate(active_l0_phys, va) orelse return false;
        const dst = @as([*]u8, @ptrFromInt(mmu.physToVirt(pa)))[0..chunk];
        @memcpy(dst, src[off .. off + chunk]);
        off += chunk;
    }
    return true;
}

fn readUserCString(uaddr: usize, out: []u8) ?[]const u8 {
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        var b: [1]u8 = undefined;
        if (!copyFromUser(uaddr + i, &b)) return null;
        if (b[0] == 0) return out[0..i];
        out[i] = b[0];
    }
    return null;
}

fn allocFd(node_idx: usize) ?usize {
    for (3..MAX_FDS) |fd| {
        if (!fds[fd].in_use) {
            fds[fd] = .{ .in_use = true, .node_idx = node_idx, .offset = 0 };
            return fd;
        }
    }
    return null;
}

fn writeConsoleFromUser(uaddr: usize, len: usize) isize {
    var tmp: [256]u8 = undefined;
    var done: usize = 0;
    while (done < len) {
        const chunk = @min(len - done, tmp.len);
        if (!copyFromUser(uaddr + done, tmp[0..chunk])) {
            return if (done > 0) @intCast(done) else -14;
        }
        pl011.writeString(tmp[0..chunk]);
        done += chunk;
    }
    return @intCast(done);
}

fn readFromNode(node_idx: usize, off: usize, uaddr: usize, len: usize) isize {
    const vn = &vnodes[node_idx];
    switch (vn.kind) {
        .dev_null => return 0,
        .dev_zero => {
            var zbuf: [256]u8 = @splat(0);
            var done: usize = 0;
            while (done < len) {
                const c = @min(len - done, zbuf.len);
                if (!copyToUser(uaddr + done, zbuf[0..c])) return -14;
                done += c;
            }
            return @intCast(done);
        },
        .cpio_ro, .proc_hal => {
            if (off >= vn.ro_slice.len) return 0;
            const n = @min(len, vn.ro_slice.len - off);
            if (!copyToUser(uaddr, vn.ro_slice[off .. off + n])) return -14;
            return @intCast(n);
        },
        .tmp_rw => {
            if (vn.rw_page_phys == 0 or off >= vn.rw_len) return 0;
            const n = @min(len, vn.rw_len - off);
            const src = @as([*]const u8, @ptrFromInt(mmu.physToVirt(vn.rw_page_phys)))[off .. off + n];
            if (!copyToUser(uaddr, src)) return -14;
            return @intCast(n);
        },
        .dev_vda => {
            const n = @min(len, 512);
            const sec = off / 512;
            const in_sec = off % 512;
            var sbuf: [512]u8 = undefined;
            if (!virtio_mmio.readSector(sec, &sbuf)) return -5;
            const avail = @min(n, 512 - in_sec);
            if (!copyToUser(uaddr, sbuf[in_sec .. in_sec + avail])) return -14;
            return @intCast(avail);
        },
    }
}

fn writeToNode(node_idx: usize, off: usize, uaddr: usize, len: usize) isize {
    const vn = &vnodes[node_idx];
    switch (vn.kind) {
        .dev_null, .dev_zero => return @intCast(len),
        .cpio_ro, .proc_hal => return -30, // EROFS
        .tmp_rw => {
            if (vn.rw_page_phys == 0) {
                vn.rw_page_phys = mmu.allocZeroedPage() orelse return -12;
            }
            if (off >= mmu.PAGE_SIZE) return -28; // ENOSPC
            const n = @min(len, mmu.PAGE_SIZE - off);
            const dst = @as([*]u8, @ptrFromInt(mmu.physToVirt(vn.rw_page_phys)))[off .. off + n];
            if (!copyFromUser(uaddr, dst)) return -14;
            if (off + n > vn.rw_len) vn.rw_len = off + n;
            return @intCast(n);
        },
        .dev_vda => {
            const sec = off / 512;
            var sbuf: [512]u8 = @splat(0);
            const in_sec = off % 512;
            const n = @min(len, 512 - in_sec);
            if (in_sec != 0 or n < 512) {
                _ = virtio_mmio.readSector(sec, &sbuf);
            }
            if (!copyFromUser(uaddr, sbuf[in_sec .. in_sec + n])) return -14;
            if (!virtio_mmio.writeSector(sec, &sbuf)) return -5;
            return @intCast(n);
        },
    }
}

fn copyStrZ(dst: *[65]u8, src: []const u8) void {
    const n = @min(src.len, 64);
    @memset(dst, 0);
    @memcpy(dst[0..n], src[0..n]);
}

pub fn dispatch(frame: *hal.aarch64.syscall.SyscallFrame) void {
    const num = frame.x[8];
    const a0 = frame.x[0];
    const a1 = frame.x[1];
    const a2 = frame.x[2];
    const a3 = frame.x[3];

    const ret: isize = switch (num) {
        SYS_EXIT, SYS_EXIT_GROUP => blk: {
            const exit_code = a0;
            if (exit_code == 0) {
                pl011.print("[TINUX_TEST] PASS: TASK-040\n", .{});
            } else {
                pl011.print("[TINUX_TEST] FAIL: TASK-040 (exit={d})\n", .{exit_code});
            }
            if (comptime is_a64_freestanding) {
                asm_exit.aarch64SemihostingExit(exit_code);
            }
            break :blk 0;
        },
        SYS_WRITE => blk: {
            const fd: usize = @intCast(a0);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            if (fds[fd].is_tty) break :blk writeConsoleFromUser(@intCast(a1), @intCast(a2));
            const n = writeToNode(fds[fd].node_idx, fds[fd].offset, @intCast(a1), @intCast(a2));
            if (n > 0) fds[fd].offset += @intCast(n);
            break :blk n;
        },
        SYS_WRITEV => blk: {
            const fd: usize = @intCast(a0);
            const iov_ptr: usize = @intCast(a1);
            const iovcnt: usize = @min(@as(usize, @intCast(a2)), 32);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            var total: isize = 0;
            for (0..iovcnt) |idx| {
                var iov: LinuxIovec = undefined;
                if (!copyFromUser(iov_ptr + idx * @sizeOf(LinuxIovec), std.mem.asBytes(&iov))) break :blk -14;
                if (iov.iov_len == 0) continue;
                const w: isize = if (fds[fd].is_tty)
                    writeConsoleFromUser(@intCast(iov.iov_base), @intCast(iov.iov_len))
                else blk2: {
                    const nw = writeToNode(fds[fd].node_idx, fds[fd].offset, @intCast(iov.iov_base), @intCast(iov.iov_len));
                    if (nw > 0) fds[fd].offset += @intCast(nw);
                    break :blk2 nw;
                };
                if (w < 0) break :blk if (total > 0) total else w;
                total += w;
            }
            break :blk total;
        },
        SYS_READ => blk: {
            const fd: usize = @intCast(a0);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            if (fds[fd].is_tty) break :blk 0;
            const n = readFromNode(fds[fd].node_idx, fds[fd].offset, @intCast(a1), @intCast(a2));
            if (n > 0) fds[fd].offset += @intCast(n);
            break :blk n;
        },
        SYS_OPENAT => blk: {
            const dirfd: isize = @bitCast(a0);
            _ = dirfd;
            var pbuf: [128]u8 = undefined;
            const path = readUserCString(@intCast(a1), &pbuf) orelse break :blk -14;
            const flags: u32 = @truncate(a2);
            const O_CREAT: u32 = 0o100;
            const O_TRUNC: u32 = 0o1000;
            const clean = trimPath(path);
            var nidx_opt = findNode(clean);
            if (nidx_opt == null and (flags & O_CREAT) != 0 and std.mem.startsWith(u8, clean, "tmp/")) {
                nidx_opt = allocNode(clean, .tmp_rw, 0o100644);
            }
            const nidx = nidx_opt orelse break :blk -2;
            if ((flags & O_TRUNC) != 0 and vnodes[nidx].kind == .tmp_rw) {
                vnodes[nidx].rw_len = 0;
            }
            const fd = allocFd(nidx) orelse break :blk -24;
            break :blk @intCast(fd);
        },
        SYS_CLOSE => blk: {
            const fd: usize = @intCast(a0);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            if (fd >= 3) fds[fd].in_use = false;
            break :blk 0;
        },
        SYS_LSEEK => blk: {
            const fd: usize = @intCast(a0);
            const off_arg: i64 = @bitCast(a1);
            const whence = a2;
            if (fd >= MAX_FDS or !fds[fd].in_use or fds[fd].is_tty) break :blk -29;
            const vn = &vnodes[fds[fd].node_idx];
            const end_sz: i64 = switch (vn.kind) {
                .cpio_ro, .proc_hal => @intCast(vn.ro_slice.len),
                .tmp_rw => @intCast(vn.rw_len),
                .dev_vda => @intCast(virtio_mmio.getCapacitySectors() * 512),
                else => 0,
            };
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(fds[fd].offset),
                2 => end_sz,
                else => break :blk -22,
            };
            const next = base + off_arg;
            if (next < 0) break :blk -22;
            fds[fd].offset = @intCast(next);
            break :blk @intCast(next);
        },
        SYS_FSTAT => blk: {
            const fd: usize = @intCast(a0);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            var st: LinuxStatAArch64 = .{};
            if (fds[fd].is_tty) {
                st.st_mode = 0o020620;
            } else {
                const vn = &vnodes[fds[fd].node_idx];
                st.st_ino = fds[fd].node_idx + 1;
                st.st_mode = vn.mode;
                st.st_size = switch (vn.kind) {
                    .cpio_ro, .proc_hal => @intCast(vn.ro_slice.len),
                    .tmp_rw => @intCast(vn.rw_len),
                    .dev_vda => @intCast(virtio_mmio.getCapacitySectors() * 512),
                    else => 0,
                };
            }
            if (!copyToUser(@intCast(a1), std.mem.asBytes(&st))) break :blk -14;
            break :blk 0;
        },
        SYS_NEWFSTATAT => blk: {
            var pbuf: [128]u8 = undefined;
            const path = readUserCString(@intCast(a1), &pbuf) orelse break :blk -14;
            const nidx = findNode(path) orelse break :blk -2;
            const vn = &vnodes[nidx];
            var st: LinuxStatAArch64 = .{
                .st_ino = nidx + 1,
                .st_mode = vn.mode,
                .st_size = switch (vn.kind) {
                    .cpio_ro, .proc_hal => @intCast(vn.ro_slice.len),
                    .tmp_rw => @intCast(vn.rw_len),
                    .dev_vda => @intCast(virtio_mmio.getCapacitySectors() * 512),
                    else => 0,
                },
            };
            if (!copyToUser(@intCast(a2), std.mem.asBytes(&st))) break :blk -14;
            break :blk 0;
        },
        SYS_IOCTL => blk: {
            const fd: usize = @intCast(a0);
            if (fd >= MAX_FDS or !fds[fd].in_use) break :blk -9;
            if (!fds[fd].is_tty) break :blk -25;
            if (a1 == 0x5413) { // TIOCGWINSZ
                const ws = [_]u16{ 24, 80, 0, 0 };
                if (!copyToUser(@intCast(a2), std.mem.asBytes(&ws))) break :blk -14;
                break :blk 0;
            }
            if (a1 == 0x5401) break :blk 0; // TCGETS
            break :blk 0;
        },
        SYS_SET_TID_ADDRESS => 1,
        SYS_GETPID, SYS_GETTID => 1,
        SYS_GETPPID => 0,
        SYS_GETUID, SYS_GETEUID, SYS_GETGID, SYS_GETEGID => 0,
        SYS_UNAME => blk: {
            var u: LinuxUtsname = .{};
            copyStrZ(&u.sysname, "Linux");
            copyStrZ(&u.nodename, "tinux");
            copyStrZ(&u.release, "6.6.0-tinux");
            copyStrZ(&u.version, "#1 SMP PREEMPT Tinux 2026");
            copyStrZ(&u.machine, "aarch64");
            copyStrZ(&u.domainname, "(none)");
            if (!copyToUser(@intCast(a0), std.mem.asBytes(&u))) break :blk -14;
            break :blk 0;
        },
        SYS_BRK => blk: {
            const req: usize = @intCast(a0);
            if (req == 0) break :blk @intCast(user_brk_current);
            if (req < user_brk_start or req >= mmu.MMIO_START) break :blk @intCast(user_brk_current);
            const old_end = std.mem.alignForward(usize, user_brk_current, mmu.PAGE_SIZE);
            const new_end = std.mem.alignForward(usize, req, mmu.PAGE_SIZE);
            var va = old_end;
            while (va < new_end) : (va += mmu.PAGE_SIZE) {
                const pa = mmu.allocZeroedPage() orelse break :blk @intCast(user_brk_current);
                if (!mmu.mapUserPage(active_l0_phys, va, pa, true, false)) break :blk @intCast(user_brk_current);
            }
            user_brk_current = req;
            mmu.flushTlbAll();
            break :blk @intCast(user_brk_current);
        },
        SYS_MMAP => blk: {
            const addr_hint: usize = @intCast(a0);
            const raw_len: usize = @intCast(a1);
            const prot: u32 = @truncate(a2);
            if (raw_len == 0) break :blk -22;
            const len = std.mem.alignForward(usize, raw_len, mmu.PAGE_SIZE);
            const base: usize = if (addr_hint >= 0x2000_0000 and (addr_hint & 0xFFF) == 0)
                addr_hint
            else blk2: {
                const b = next_mmap_vaddr;
                next_mmap_vaddr += len;
                break :blk2 b;
            };
            if (!elf_loader.isAllowedUserVaddr(base) or !elf_loader.isAllowedUserVaddr(base + len - 1)) break :blk -12;
            const writable = (prot & 2) != 0;
            const executable = (prot & 4) != 0;
            var va = base;
            while (va < base + len) : (va += mmu.PAGE_SIZE) {
                const pa = mmu.allocZeroedPage() orelse break :blk -12;
                if (!mmu.mapUserPage(active_l0_phys, va, pa, writable, executable)) break :blk -12;
            }
            mmu.flushTlbAll();
            break :blk @intCast(base);
        },
        SYS_MPROTECT => blk: {
            const base: usize = @intCast(a0);
            const len = std.mem.alignForward(usize, @intCast(a1), mmu.PAGE_SIZE);
            const prot: u32 = @truncate(a2);
            if ((base & 0xFFF) != 0) break :blk -22;
            const readable = (prot & 1) != 0;
            const writable = (prot & 2) != 0;
            const executable = (prot & 4) != 0;
            var va = base;
            while (va < base + len) : (va += mmu.PAGE_SIZE) {
                if (!mmu.updateUserPageProt(active_l0_phys, va, readable, writable, executable)) break :blk -12;
            }
            mmu.flushTlbAll();
            break :blk 0;
        },
        SYS_MUNMAP => blk: {
            const base: usize = @intCast(a0);
            const len = std.mem.alignForward(usize, @intCast(a1), mmu.PAGE_SIZE);
            if ((base & 0xFFF) != 0) break :blk -22;
            var va = base;
            while (va < base + len) : (va += mmu.PAGE_SIZE) {
                mmu.unmapUserPage(active_l0_phys, va);
            }
            mmu.flushTlbAll();
            break :blk 0;
        },
        SYS_MADVISE => 0,
        SYS_CLOCK_GETTIME => blk: {
            const ns = timer.monotonicNs();
            var ts: LinuxTimespec = .{
                .tv_sec = @intCast(ns / 1_000_000_000),
                .tv_nsec = @intCast(ns % 1_000_000_000),
            };
            if (!copyToUser(@intCast(a1), std.mem.asBytes(&ts))) break :blk -14;
            break :blk 0;
        },
        SYS_NANOSLEEP => blk: {
            var ts: LinuxTimespec = undefined;
            if (!copyFromUser(@intCast(a0), std.mem.asBytes(&ts))) break :blk -14;
            if (ts.tv_sec < 0 or ts.tv_nsec < 0) break :blk -22;
            const total_ns: u64 = @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
            const wait_ticks = @max(total_ns / 10_000_000, 1);
            const start = timer.getTicks();
            while (timer.getTicks() -% start < wait_ticks) {
                if (comptime is_a64_freestanding) {
                    asm volatile ("msr daifclr, #2\n wfi\n msr daifset, #2" ::: .{ .memory = true });
                } else break;
            }
            break :blk 0;
        },
        SYS_GETRANDOM => blk: {
            const buflen: usize = @intCast(a1);
            var out: [64]u8 = undefined;
            var done: usize = 0;
            while (done < buflen) {
                const c = @min(buflen - done, out.len);
                for (0..c) |i| {
                    rng_state ^= timer.readCounter();
                    rng_state ^= rng_state << 13;
                    rng_state ^= rng_state >> 7;
                    rng_state ^= rng_state << 17;
                    out[i] = @truncate(rng_state ^ (rng_state >> 32));
                }
                if (!copyToUser(@as(usize, @intCast(a0)) + done, out[0..c])) break :blk -14;
                done += c;
            }
            break :blk @intCast(buflen);
        },
        SYS_RT_SIGACTION, SYS_RT_SIGPROCMASK, SYS_SCHED_YIELD => 0,
        SYS_PRLIMIT64 => blk: {
            if (a3 != 0) {
                const rlim = [_]u64{ 8 * 1024 * 1024, 64 * 1024 * 1024 };
                if (!copyToUser(@intCast(a3), std.mem.asBytes(&rlim))) break :blk -14;
            }
            break :blk 0;
        },
        SYS_FCNTL => 0,
        SYS_GETCWD => blk: {
            if (!copyToUser(@intCast(a0), "/\x00")) break :blk -14;
            break :blk 2;
        },
        else => -38, // ENOSYS
    };

    frame.x[0] = @bitCast(ret);
}
