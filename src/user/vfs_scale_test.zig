// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-024 verifier: >32 tasks, >256 VFS nodes, >1.5 MiB files, /dev/null & /dev/zero FileOps.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_FSTAT: usize = 5;
const SYS_LSEEK: usize = 8;
const SYS_PREAD64: usize = 17;
const SYS_FORK: usize = 57;
const SYS_WAIT4: usize = 61;
const SYS_MKDIR: usize = 83;
const SYS_RMDIR: usize = 84;
const SYS_UNLINK: usize = 87;
const SYS_GETDENTS64: usize = 217;
const SYS_EXIT_GROUP: usize = 231;
const SYS_PIPE2: usize = 293;

const O_RDONLY: usize = 0;
const O_RDWR: usize = 2;
const O_CREAT: usize = 0o100;
const O_TRUNC: usize = 0o1000;
const O_DIRECTORY: usize = 0o200000;

const SEEK_SET: usize = 0;
const SEEK_CUR: usize = 1;
const SEEK_END: usize = 2;

const S_IFMT: u32 = 0o170000;
const S_IFCHR: u32 = 0o020000;

const LinuxStat = extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_nlink: u64 = 0,
    st_mode: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    __pad0: u32 = 0,
    st_rdev: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i64 = 0,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [3]i64 = @splat(0),
};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call vfsScaleTestMain
    );
}

inline fn sys0(num: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys2(num: usize, a1: usize, a2: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys4(num: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn puts(s: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(s.ptr), s.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    puts("[VFS_SCALE] FAIL: ");
    puts(msg);
    puts("\n");
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn format3Digits(val: usize, dst: []u8) void {
    dst[0] = @intCast('0' + ((val / 100) % 10));
    dst[1] = @intCast('0' + ((val / 10) % 10));
    dst[2] = @intCast('0' + (val % 10));
}

fn formatUint(val: usize, buf: []u8) []const u8 {
    if (val == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    var v = val;
    while (v > 0) : (v /= 10) {
        tmp[n] = @intCast('0' + (v % 10));
        n += 1;
    }
    for (0..n) |i| {
        buf[i] = tmp[n - 1 - i];
    }
    return buf[0..n];
}

fn testManySimultaneousTasks() void {
    const num_children = 36;
    var ready_fds: [2]i32 = .{ -1, -1 };
    var go_fds: [2]i32 = .{ -1, -1 };
    if (sys2(SYS_PIPE2, @intFromPtr(&ready_fds), 0) != 0) fail(10, "pipe2 ready failed");
    if (sys2(SYS_PIPE2, @intFromPtr(&go_fds), 0) != 0) fail(11, "pipe2 go failed");

    var pids: [num_children]isize = undefined;
    for (0..num_children) |i| {
        const pid = sys0(SYS_FORK);
        if (pid < 0) fail(12, "fork failed beyond legacy 16-task cap");
        if (pid == 0) {
            _ = sys1(SYS_CLOSE, @intCast(ready_fds[0]));
            _ = sys1(SYS_CLOSE, @intCast(go_fds[1]));

            var ack: [1]u8 = .{'R'};
            if (sys3(SYS_WRITE, @intCast(ready_fds[1]), @intFromPtr(&ack), 1) != 1) {
                _ = sys1(SYS_EXIT_GROUP, 90);
            }
            _ = sys1(SYS_CLOSE, @intCast(ready_fds[1]));

            var go_byte: [1]u8 = .{0};
            const r = sys3(SYS_READ, @intCast(go_fds[0]), @intFromPtr(&go_byte), 1);
            _ = sys1(SYS_CLOSE, @intCast(go_fds[0]));
            if (r < 0) _ = sys1(SYS_EXIT_GROUP, 91);
            _ = sys1(SYS_EXIT_GROUP, 0);
            unreachable;
        }
        pids[i] = pid;
    }

    _ = sys1(SYS_CLOSE, @intCast(ready_fds[1]));
    _ = sys1(SYS_CLOSE, @intCast(go_fds[0]));

    // Wait until all 36 children are simultaneously running/blocked before checking /proc
    var ready_seen: usize = 0;
    var b: [1]u8 = undefined;
    while (ready_seen < num_children) {
        const rn = sys3(SYS_READ, @intCast(ready_fds[0]), @intFromPtr(&b), 1);
        if (rn <= 0) fail(13, "short readiness read from 36 children");
        ready_seen += @intCast(rn);
    }
    _ = sys1(SYS_CLOSE, @intCast(ready_fds[0]));

    // Verify dynamic /proc/[high_pid]/stat works for tasks well past slot 16
    var num_buf: [24]u8 = undefined;
    const high_pid_u: usize = @intCast(pids[num_children - 1]);
    const pid_str = formatUint(high_pid_u, &num_buf);
    var stat_path: [64]u8 = undefined;
    const pfx = "/proc/";
    const sfx = "/stat\x00";
    @memcpy(stat_path[0..pfx.len], pfx);
    @memcpy(stat_path[pfx.len .. pfx.len + pid_str.len], pid_str);
    @memcpy(stat_path[pfx.len + pid_str.len .. pfx.len + pid_str.len + sfx.len], sfx);

    const pfd = sys3(SYS_OPEN, @intFromPtr(&stat_path), O_RDONLY, 0);
    if (pfd < 0) fail(14, "open /proc/<high_pid>/stat failed");
    var sbuf: [256]u8 = undefined;
    const sn = sys3(SYS_READ, @intCast(pfd), @intFromPtr(&sbuf), sbuf.len);
    _ = sys1(SYS_CLOSE, @intCast(pfd));
    if (sn <= 0 or !std.mem.startsWith(u8, sbuf[0..@intCast(sn)], pid_str)) {
        fail(15, "/proc/<high_pid>/stat content mismatch");
    }

    // Release all 36 children simultaneously via go_fds EOF and reap all of them
    _ = sys1(SYS_CLOSE, @intCast(go_fds[1]));
    for (pids) |cpid| {
        var wstatus: i32 = -1;
        const wr = sys4(SYS_WAIT4, @intCast(cpid), @intFromPtr(&wstatus), 0, 0);
        if (wr != cpid or wstatus != 0) {
            fail(16, "wait4 on forked high-PID child failed");
        }
    }
    puts("[VFS_SCALE] PASS: >32 simultaneous tasks & AddressSpaces verified\n");
}

fn testManyVfsNodes() void {
    const dir_path = "/tmp/scale_dir\x00";
    if (sys2(SYS_MKDIR, @intFromPtr(dir_path.ptr), 0o755) != 0) {
        fail(20, "mkdir /tmp/scale_dir failed");
    }

    const num_files: usize = 280;
    var path: [64]u8 = undefined;
    const base = "/tmp/scale_dir/f_";

    for (0..num_files) |i| {
        @memcpy(path[0..base.len], base);
        format3Digits(i, path[base.len .. base.len + 3]);
        path[base.len + 3] = 0;

        const fd = sys3(SYS_OPEN, @intFromPtr(&path), O_CREAT | O_RDWR | O_TRUNC, 0o644);
        if (fd < 0) fail(21, "create failed during >256 VFS file test");

        var payload: [16]u8 = undefined;
        for (0..payload.len) |j| {
            payload[j] = @truncate((i *% 3 +% j) ^ 0x5A);
        }
        if (sys3(SYS_WRITE, @intCast(fd), @intFromPtr(&payload), payload.len) != payload.len) {
            fail(22, "write failed during >256 VFS file test");
        }
        _ = sys1(SYS_CLOSE, @intCast(fd));
    }

    // Spot-check file contents past legacy node limit
    const check_ids = [_]usize{ 0, 127, 255, 279 };
    for (check_ids) |cid| {
        @memcpy(path[0..base.len], base);
        format3Digits(cid, path[base.len .. base.len + 3]);
        path[base.len + 3] = 0;
        const fd = sys3(SYS_OPEN, @intFromPtr(&path), O_RDONLY, 0);
        if (fd < 0) fail(23, "spot-check reopen failed");
        var rbuf: [16]u8 = undefined;
        if (sys3(SYS_READ, @intCast(fd), @intFromPtr(&rbuf), rbuf.len) != rbuf.len) {
            fail(24, "spot-check read failed");
        }
        _ = sys1(SYS_CLOSE, @intCast(fd));
        for (0..rbuf.len) |j| {
            const exp: u8 = @truncate((cid *% 3 +% j) ^ 0x5A);
            if (rbuf[j] != exp) fail(25, "spot-check data corruption");
        }
    }

    // Enumerate all 280 files + "." + ".." using SYS_GETDENTS64
    const dfd = sys3(SYS_OPEN, @intFromPtr(dir_path.ptr), O_RDONLY | O_DIRECTORY, 0);
    if (dfd < 0) fail(26, "open directory failed");
    var dbuf: [1024]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const nread = sys3(SYS_GETDENTS64, @intCast(dfd), @intFromPtr(&dbuf), dbuf.len);
        if (nread < 0) fail(27, "getdents64 failed");
        if (nread == 0) break;
        const limit: usize = @intCast(nread);
        var pos: usize = 0;
        while (pos < limit) {
            const reclen = std.mem.readInt(u16, dbuf[pos + 16 .. pos + 18][0..2], .little);
            if (reclen == 0) fail(28, "invalid zero dirent reclen");
            count += 1;
            pos += reclen;
        }
    }
    _ = sys1(SYS_CLOSE, @intCast(dfd));
    if (count != num_files + 2) fail(29, "getdents64 entry count mismatch for 280 files");

    // Clean up all 280 files and directory
    for (0..num_files) |i| {
        @memcpy(path[0..base.len], base);
        format3Digits(i, path[base.len .. base.len + 3]);
        path[base.len + 3] = 0;
        if (sys1(SYS_UNLINK, @intFromPtr(&path)) != 0) fail(30, "unlink cleanup failed");
    }
    if (sys1(SYS_RMDIR, @intFromPtr(dir_path.ptr)) != 0) fail(31, "rmdir cleanup failed");

    puts("[VFS_SCALE] PASS: >256 VFS nodes & getdents64 verified\n");
}

fn fillPatternChunk(blk_idx: usize, dst: *[4096]u8) void {
    for (0..4096) |j| {
        dst[j] = @truncate((blk_idx *% 13) ^ (j *% 5 +% 1));
    }
}

fn testLargeFile() void {
    const big_path = "/tmp/big_file.bin\x00";
    const num_blocks: usize = 384; // 1.5 MiB = 1,572,864 bytes (> 64 KiB cap)
    const total_size: usize = num_blocks * 4096;

    const fd = sys3(SYS_OPEN, @intFromPtr(big_path.ptr), O_CREAT | O_RDWR | O_TRUNC, 0o644);
    if (fd < 0) fail(40, "open /tmp/big_file.bin failed");
    const ufd: usize = @intCast(fd);

    var wbuf: [4096]u8 = undefined;
    for (0..num_blocks) |blk| {
        fillPatternChunk(blk, &wbuf);
        const wn = sys3(SYS_WRITE, ufd, @intFromPtr(&wbuf), wbuf.len);
        if (wn != wbuf.len) fail(41, "write to >1.5 MiB file failed");
    }

    var st = LinuxStat{};
    if (sys2(SYS_FSTAT, ufd, @intFromPtr(&st)) != 0 or st.st_size != total_size) {
        fail(42, "fstat st_size mismatch on 1.5 MiB file");
    }
    if (sys3(SYS_LSEEK, ufd, 0, SEEK_END) != total_size) {
        fail(43, "lseek SEEK_END mismatch on 1.5 MiB file");
    }

    // Random seek to 1 MiB (block 256) and read check
    const target_off: usize = 256 * 4096;
    if (sys3(SYS_LSEEK, ufd, target_off, SEEK_SET) != target_off) {
        fail(44, "lseek 1 MiB offset failed");
    }
    var rbuf: [4096]u8 = undefined;
    if (sys3(SYS_READ, ufd, @intFromPtr(&rbuf), rbuf.len) != rbuf.len) {
        fail(45, "read at 1 MiB offset failed");
    }
    fillPatternChunk(256, &wbuf);
    if (!std.mem.eql(u8, &rbuf, &wbuf)) fail(46, "1 MiB seek read pattern mismatch");

    // pread64 at block 128 must not alter current file offset
    var pbuf: [4096]u8 = undefined;
    if (sys4(SYS_PREAD64, ufd, @intFromPtr(&pbuf), pbuf.len, 128 * 4096) != pbuf.len) {
        fail(47, "pread64 on big file failed");
    }
    fillPatternChunk(128, &wbuf);
    if (!std.mem.eql(u8, &pbuf, &wbuf)) fail(48, "pread64 pattern mismatch");
    if (sys3(SYS_LSEEK, ufd, 0, SEEK_CUR) != target_off + 4096) {
        fail(49, "pread64 mutated fd offset");
    }

    // Full sequential read back from start
    if (sys3(SYS_LSEEK, ufd, 0, SEEK_SET) != 0) fail(50, "lseek 0 failed");
    for (0..num_blocks) |blk| {
        const rn = sys3(SYS_READ, ufd, @intFromPtr(&rbuf), rbuf.len);
        if (rn != rbuf.len) fail(51, "sequential read short count");
        fillPatternChunk(blk, &wbuf);
        if (!std.mem.eql(u8, &rbuf, &wbuf)) fail(52, "sequential 1.5 MiB content mismatch");
    }
    if (sys3(SYS_READ, ufd, @intFromPtr(&rbuf), 64) != 0) fail(53, "expected EOF after 1.5 MiB");
    _ = sys1(SYS_CLOSE, ufd);

    // O_TRUNC must reclaim backing buffer and reset st_size to 0
    const tfd = sys3(SYS_OPEN, @intFromPtr(big_path.ptr), O_RDWR | O_TRUNC, 0);
    if (tfd < 0) fail(54, "reopen with O_TRUNC failed");
    st = .{};
    if (sys2(SYS_FSTAT, @intCast(tfd), @intFromPtr(&st)) != 0 or st.st_size != 0) {
        fail(55, "O_TRUNC did not reset st_size to 0");
    }
    _ = sys1(SYS_CLOSE, @intCast(tfd));
    if (sys1(SYS_UNLINK, @intFromPtr(big_path.ptr)) != 0) fail(56, "unlink big_file.bin failed");

    puts("[VFS_SCALE] PASS: >1.5 MiB dynamic file write/seek/read/truncate verified\n");
}

fn testNullAndZeroDevices() void {
    const nfd = sys3(SYS_OPEN, @intFromPtr("/dev/null\x00"), O_RDWR, 0);
    if (nfd < 0) fail(60, "open /dev/null failed");
    var data: [256]u8 = @splat(0x55);
    if (sys3(SYS_WRITE, @intCast(nfd), @intFromPtr(&data), data.len) != data.len) {
        fail(61, "write to /dev/null failed");
    }
    if (sys3(SYS_READ, @intCast(nfd), @intFromPtr(&data), data.len) != 0) {
        fail(62, "read from /dev/null did not return EOF");
    }
    var st = LinuxStat{};
    if (sys2(SYS_FSTAT, @intCast(nfd), @intFromPtr(&st)) != 0 or (st.st_mode & S_IFMT) != S_IFCHR or st.st_size != 0) {
        fail(63, "/dev/null fstat mismatch");
    }
    _ = sys1(SYS_CLOSE, @intCast(nfd));

    const zfd = sys3(SYS_OPEN, @intFromPtr("/dev/zero\x00"), O_RDWR, 0);
    if (zfd < 0) fail(64, "open /dev/zero failed");
    var zbuf: [128]u8 = @splat(0xAA);
    if (sys3(SYS_READ, @intCast(zfd), @intFromPtr(&zbuf), zbuf.len) != zbuf.len) {
        fail(65, "read from /dev/zero failed");
    }
    for (zbuf) |zb| {
        if (zb != 0) fail(66, "/dev/zero returned non-zero byte");
    }
    if (sys3(SYS_WRITE, @intCast(zfd), @intFromPtr(&data), data.len) != data.len) {
        fail(67, "write to /dev/zero failed");
    }
    _ = sys1(SYS_CLOSE, @intCast(zfd));

    puts("[VFS_SCALE] PASS: /dev/null and /dev/zero FileOps verified\n");
}

export fn vfsScaleTestMain() callconv(.c) noreturn {
    testManySimultaneousTasks();
    testManyVfsNodes();
    testLargeFile();
    testNullAndZeroDevices();
    puts("[TINUX_VFS_SCALE] Polymorphic VfsOps/FileOps, explicit-buffer streaming & dynamic capacity scaling verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
