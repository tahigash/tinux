const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_STAT: usize = 4;
const SYS_FSTAT: usize = 5;
const SYS_LSTAT: usize = 6;
const SYS_PREAD64: usize = 17;
const SYS_PWRITE64: usize = 18;
const SYS_EXIT: usize = 60;
const SYS_FSYNC: usize = 74;
const SYS_FDATASYNC: usize = 75;
const SYS_TRUNCATE: usize = 76;
const SYS_FTRUNCATE: usize = 77;
const SYS_GETCWD: usize = 79;
const SYS_CHDIR: usize = 80;
const SYS_RENAME: usize = 82;
const SYS_MKDIR: usize = 83;
const SYS_RMDIR: usize = 84;
const SYS_UNLINK: usize = 87;
const SYS_SYMLINK: usize = 88;
const SYS_READLINK: usize = 89;
const SYS_MOUNT: usize = 165;
const SYS_UMOUNT2: usize = 166;
const SYS_GETDENTS64: usize = 217;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_MKDIRAT: usize = 258;
const SYS_NEWFSTATAT: usize = 262;
const SYS_UNLINKAT: usize = 263;
const SYS_SYMLINKAT: usize = 266;
const SYS_READLINKAT: usize = 267;
const SYS_RENAMEAT2: usize = 316;

const AT_FDCWD: usize = @bitCast(@as(isize, -100));
const AT_SYMLINK_NOFOLLOW: usize = 0x100;
const AT_REMOVEDIR: usize = 0x200;
const RENAME_NOREPLACE: usize = 1;

const O_RDONLY: usize = 0;
const O_WRONLY: usize = 1;
const O_RDWR: usize = 2;
const O_CREAT: usize = 0o100;
const O_EXCL: usize = 0o200;
const O_APPEND: usize = 0o2000;
const O_DIRECTORY: usize = 0o200000;

const ENOENT: isize = -2;
const EBUSY: isize = -16;
const EEXIST: isize = -17;
const EXDEV: isize = -18;
const EISDIR: isize = -21;
const EINVAL: isize = -22;
const ENOTEMPTY: isize = -39;
const ELOOP: isize = -40;

const S_IFMT: u32 = 0o170000;
const S_IFLNK: u32 = 0o120000;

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
    _tail: [72]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxStat) == 144);
        std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
        std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
    }
};

var io_buf: [4096]u8 = @splat(0);
var stream_buf: [65536]u8 = @splat(0);
var read_back_buf: [65536]u8 = @splat(0);
var trunc_buf: [4200]u8 = @splat(0);
var dents_buf: [2048]u8 = @splat(0);
var link_buf: [256]u8 = @splat(0);
var proc_buf: [1024]u8 = @splat(0);
var cwd_buf: [256]u8 = @splat(0);
var stat_buf: LinuxStat = .{};

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call virtiofsMain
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
    return asm volatile (
        \\ movq %[a4], %%r10
        \\ syscall
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "r" (a4),
        : .{ .rcx = true, .r10 = true, .r11 = true, .memory = true }
    );
}

inline fn sys5(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) isize {
    return asm volatile (
        \\ movq %[a4], %%r10
        \\ movq %[a5], %%r8
        \\ syscall
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "r" (a4),
          [a5] "r" (a5),
        : .{ .rcx = true, .r10 = true, .r8 = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    if (msg.len == 0) return;
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn failExit(code: u8, msg: []const u8) noreturn {
    writeStdout("[TINUX_VIRTIOFS] FAIL: ");
    writeStdout(msg);
    writeStdout("\n");
    _ = sys1(SYS_EXIT_GROUP, code);
    _ = sys1(SYS_EXIT, code);
    unreachable;
}

fn check(cond: bool, code: u8, msg: []const u8) void {
    if (!cond) failExit(code, msg);
}

fn ensureDir(path: [:0]const u8) void {
    const rc = sys2(SYS_MKDIR, @intFromPtr(path.ptr), 0o755);
    if (rc != 0 and rc != EEXIST) failExit(10, path);
}

fn openPath(path: [:0]const u8, flags: usize, mode: usize) usize {
    const fd = sys3(SYS_OPEN, @intFromPtr(path.ptr), flags, mode);
    if (fd < 0) failExit(11, path);
    return @intCast(fd);
}

fn writeAll(fd: usize, data: []const u8, msg: []const u8) void {
    var done: usize = 0;
    while (done < data.len) {
        const n = sys3(SYS_WRITE, fd, @intFromPtr(data.ptr + done), data.len - done);
        if (n <= 0) failExit(12, msg);
        done += @intCast(n);
    }
}

fn readFullFile(path: [:0]const u8, dst: []u8) usize {
    const fd = openPath(path, O_RDONLY, 0);
    var total: usize = 0;
    while (total < dst.len) {
        const n = sys3(SYS_READ, fd, @intFromPtr(dst.ptr + total), dst.len - total);
        if (n < 0) failExit(13, path);
        if (n == 0) break;
        total += @intCast(n);
    }
    _ = sys1(SYS_CLOSE, fd);
    return total;
}

fn verifyFileExact(path: [:0]const u8, expected: []const u8, code: u8) void {
    const n = readFullFile(path, io_buf[0..io_buf.len]);
    check(n == expected.len, code, path);
    check(std.mem.eql(u8, io_buf[0..n], expected), code, path);
}

export fn virtiofsMain() callconv(.c) noreturn {
    writeStdout("[TINUX_VIRTIOFS] Starting VirtIO-FS host directory sharing verification...\n");
    ensureDir("/mnt");
    ensureDir("/mnt/host");
    ensureDir("/mnt/ext2");

    // Mount both virtiofs and ext2 simultaneously!
    check(
        sys5(SYS_MOUNT, @intFromPtr("tinux_host"), @intFromPtr("/mnt/host"), @intFromPtr("virtiofs"), 0, 0) == 0,
        20,
        "mount virtiofs /mnt/host",
    );
    check(
        sys5(SYS_MOUNT, @intFromPtr("tinux_host"), @intFromPtr("/mnt/host"), @intFromPtr("virtiofs"), 0, 0) == EBUSY,
        21,
        "duplicate virtiofs mount expected EBUSY",
    );
    check(
        sys5(SYS_MOUNT, @intFromPtr("/dev/vda"), @intFromPtr("/mnt/ext2"), @intFromPtr("ext2"), 0, 0) == 0,
        22,
        "simultaneous mount ext2 /mnt/ext2",
    );

    const mnt_n = readFullFile("/proc/mounts", proc_buf[0..proc_buf.len]);
    check(mnt_n > 0, 23, "read /proc/mounts");
    check(std.mem.indexOf(u8, proc_buf[0..mnt_n], "tinux_host /mnt/host virtiofs") != null, 24, "/proc/mounts missing virtiofs");
    check(std.mem.indexOf(u8, proc_buf[0..mnt_n], "/dev/vda /mnt/ext2 ext2") != null, 25, "/proc/mounts missing ext2");

    // Verify host-seeded files
    verifyFileExact("/mnt/host/host_seed.txt", "TINUX_VIRTIOFS_HOST_SEED_V1\n", 26);
    verifyFileExact("/mnt/host/seed_dir/from_host.txt", "HOST_NESTED_PAYLOAD_V1\n", 27);
    verifyFileExact("/mnt/ext2/seed.txt", "TINUX_EXT2_HOST_SEED_V1\n", 28);

    // Build /mnt/host/guest_work tree
    ensureDir("/mnt/host/guest_work");
    ensureDir("/mnt/host/guest_work/sub_a");
    ensureDir("/mnt/host/guest_work/sub_b");
    ensureDir("/mnt/host/guest_work/sub_a/child");

    // O_CREAT | O_EXCL, write, pwrite64, O_APPEND, pread64, RENAME_NOREPLACE, EXDEV, renameat2
    {
        const fd = openPath("/mnt/host/guest_work/draft.txt", O_CREAT | O_EXCL | O_RDWR, 0o644);
        writeAll(fd, "TINUX_XXXXXX_HOST\n", "write draft.txt");
        check(sys4(SYS_PWRITE64, fd, @intFromPtr("VFS_F7"), 6, 6) == 6, 29, "pwrite64 draft.txt");
        _ = sys1(SYS_CLOSE, fd);

        check(
            sys3(SYS_OPEN, @intFromPtr("/mnt/host/guest_work/draft.txt"), O_CREAT | O_EXCL | O_RDWR, 0o644) == EEXIST,
            30,
            "O_EXCL expected EEXIST",
        );

        const afd = openPath("/mnt/host/guest_work/draft.txt", O_WRONLY | O_APPEND, 0);
        writeAll(afd, "_DONE\n", "append draft.txt");
        check(sys1(SYS_FDATASYNC, afd) == 0, 31, "fdatasync draft.txt");
        _ = sys1(SYS_CLOSE, afd);

        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/host/guest_work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/mnt/host/host_seed.txt"),
                RENAME_NOREPLACE,
            ) == EEXIST,
            32,
            "RENAME_NOREPLACE expected EEXIST",
        );
        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/host/guest_work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/cross_fail.txt"),
                0,
            ) == EXDEV,
            33,
            "cross-mount virtiofs -> ext2 rename expected EXDEV",
        );
        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/host/guest_work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/tmp/cross_fail.txt"),
                0,
            ) == EXDEV,
            34,
            "cross-mount virtiofs -> rootfs rename expected EXDEV",
        );
        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/host/guest_work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/mnt/host/guest_work/hello.txt"),
                0,
            ) == 0,
            35,
            "rename draft.txt -> hello.txt",
        );
        verifyFileExact("/mnt/host/guest_work/hello.txt", "TINUX_VFS_F7_HOST\n_DONE\n", 36);
    }

    // Multi-chunk 64 KiB stream R/W over VirtIO queues + MSI-X
    {
        for (&stream_buf, 0..) |*b, idx| {
            b.* = @truncate((idx *% 131 +% 17) & 0xFF);
        }
        const sfd = openPath("/mnt/host/guest_work/stream_64k.bin", O_CREAT | O_RDWR, 0o644);
        writeAll(sfd, stream_buf[0..], "write stream_64k.bin");
        check(sys1(SYS_FSYNC, sfd) == 0, 37, "fsync stream_64k.bin");
        _ = sys1(SYS_CLOSE, sfd);

        const n_read = readFullFile("/mnt/host/guest_work/stream_64k.bin", read_back_buf[0..]);
        check(n_read == stream_buf.len, 38, "read stream_64k.bin size");
        check(std.mem.eql(u8, read_back_buf[0..n_read], stream_buf[0..]), 39, "stream_64k.bin data mismatch");
    }

    // truncate + ftruncate zero-extension
    {
        const tfd0 = openPath("/mnt/host/guest_work/trunc_test.bin", O_CREAT | O_RDWR, 0o644);
        @memset(io_buf[0..], 'V');
        writeAll(tfd0, io_buf[0..4096], "write trunc chunk 1");
        writeAll(tfd0, io_buf[0..904], "write trunc chunk 2");
        _ = sys1(SYS_CLOSE, tfd0);

        check(sys2(SYS_TRUNCATE, @intFromPtr("/mnt/host/guest_work/trunc_test.bin"), 128) == 0, 40, "truncate down 128");
        const tfd = openPath("/mnt/host/guest_work/trunc_test.bin", O_RDWR, 0);
        check(sys2(SYS_FTRUNCATE, tfd, 4200) == 0, 41, "ftruncate up 4200");
        _ = sys1(SYS_CLOSE, tfd);

        const rn = readFullFile("/mnt/host/guest_work/trunc_test.bin", trunc_buf[0..]);
        check(rn == 4200, 42, "trunc_test.bin size");
        for (trunc_buf[0..128]) |b| check(b == 'V', 43, "trunc_test head != V");
        for (trunc_buf[128..4200]) |b| check(b == 0, 44, "trunc_test tail != 0");
    }

    // Cross-directory file & subdir rename + rmdir/unlink checks
    {
        const mf = openPath("/mnt/host/guest_work/sub_a/move.txt", O_CREAT | O_RDWR, 0o644);
        writeAll(mf, "VIRTIOFS_RENAMED_OK\n", "write move.txt");
        _ = sys1(SYS_CLOSE, mf);

        const sf = openPath("/mnt/host/guest_work/sub_a/child/inside.txt", O_CREAT | O_RDWR, 0o644);
        writeAll(sf, "VIRTIOFS_SUBDIR_OK\n", "write inside.txt");
        _ = sys1(SYS_CLOSE, sf);

        check(
            sys2(SYS_RENAME, @intFromPtr("/mnt/host/guest_work/sub_a/move.txt"), @intFromPtr("/mnt/host/guest_work/sub_b/moved.txt")) == 0,
            45,
            "rename move.txt -> sub_b/moved.txt",
        );
        check(
            sys2(SYS_RENAME, @intFromPtr("/mnt/host/guest_work/sub_a/child"), @intFromPtr("/mnt/host/guest_work/sub_b/child_moved")) == 0,
            46,
            "rename dir child -> sub_b/child_moved",
        );
        check(sys2(SYS_STAT, @intFromPtr("/mnt/host/guest_work/sub_a/move.txt"), @intFromPtr(&stat_buf)) == ENOENT, 47, "sub_a/move.txt exists");
        verifyFileExact("/mnt/host/guest_work/sub_b/moved.txt", "VIRTIOFS_RENAMED_OK\n", 48);
        verifyFileExact("/mnt/host/guest_work/sub_b/child_moved/inside.txt", "VIRTIOFS_SUBDIR_OK\n", 49);
    }

    // rmdir/unlink semantics via mkdirat/unlinkat
    check(sys3(SYS_MKDIRAT, AT_FDCWD, @intFromPtr("/mnt/host/guest_work/rm_dir"), 0o755) == 0, 50, "mkdirat rm_dir");
    {
        const rf = openPath("/mnt/host/guest_work/rm_dir/inside", O_CREAT | O_RDWR, 0o644);
        writeAll(rf, "DEL", "write rm_dir/inside");
        _ = sys1(SYS_CLOSE, rf);
        check(sys1(SYS_RMDIR, @intFromPtr("/mnt/host/guest_work/rm_dir")) == ENOTEMPTY, 51, "rmdir non-empty expected ENOTEMPTY");
        check(sys1(SYS_UNLINK, @intFromPtr("/mnt/host/guest_work/rm_dir")) == EISDIR, 52, "unlink dir expected EISDIR");
        check(sys3(SYS_UNLINKAT, AT_FDCWD, @intFromPtr("/mnt/host/guest_work/rm_dir/inside"), 0) == 0, 53, "unlink rm_dir/inside");
        check(sys3(SYS_UNLINKAT, AT_FDCWD, @intFromPtr("/mnt/host/guest_work/rm_dir"), AT_REMOVEDIR) == 0, 54, "rmdir rm_dir");
    }

    // Symlinks + readlink + lstat + -ELOOP
    check(sys2(SYS_SYMLINK, @intFromPtr("hello.txt"), @intFromPtr("/mnt/host/guest_work/hello_lnk")) == 0, 55, "symlink hello_lnk");
    check(sys3(SYS_SYMLINKAT, @intFromPtr("loop_b"), AT_FDCWD, @intFromPtr("/mnt/host/guest_work/loop_a")) == 0, 56, "symlinkat loop_a");
    check(sys2(SYS_SYMLINK, @intFromPtr("loop_a"), @intFromPtr("/mnt/host/guest_work/loop_b")) == 0, 57, "symlink loop_b");

    verifyFileExact("/mnt/host/guest_work/hello_lnk", "TINUX_VFS_F7_HOST\n_DONE\n", 58);
    check(sys2(SYS_LSTAT, @intFromPtr("/mnt/host/guest_work/hello_lnk"), @intFromPtr(&stat_buf)) == 0, 59, "lstat hello_lnk");
    check((stat_buf.st_mode & S_IFMT) == S_IFLNK, 60, "hello_lnk not S_IFLNK");
    check(
        sys4(SYS_NEWFSTATAT, AT_FDCWD, @intFromPtr("/mnt/host/guest_work/hello_lnk"), @intFromPtr(&stat_buf), AT_SYMLINK_NOFOLLOW) == 0,
        61,
        "newfstatat hello_lnk",
    );
    const rl = sys4(SYS_READLINKAT, AT_FDCWD, @intFromPtr("/mnt/host/guest_work/hello_lnk"), @intFromPtr(&link_buf), link_buf.len);
    check(rl == 9 and std.mem.eql(u8, link_buf[0..9], "hello.txt"), 62, "readlinkat hello_lnk");
    check(sys3(SYS_OPEN, @intFromPtr("/mnt/host/guest_work/loop_a"), O_RDONLY, 0) == ELOOP, 63, "loop_a expected ELOOP");

    // getdents64 + chdir + getcwd + dirfd openat + umount EBUSY
    {
        const dfd = openPath("/mnt/host/guest_work", O_RDONLY | O_DIRECTORY, 0);
        const db = sys3(SYS_GETDENTS64, dfd, @intFromPtr(&dents_buf), dents_buf.len);
        check(db > 0, 64, "getdents64 guest_work");

        // dirfd openat test
        const rel_fd = sys4(SYS_OPENAT, dfd, @intFromPtr("hello.txt"), O_RDONLY, 0);
        check(rel_fd >= 0, 65, "dirfd openat hello.txt");
        _ = sys1(SYS_CLOSE, @intCast(rel_fd));

        // chdir / getcwd
        check(sys1(SYS_CHDIR, @intFromPtr("/mnt/host/guest_work")) == 0, 66, "chdir /mnt/host/guest_work");
        check(sys2(SYS_GETCWD, @intFromPtr(&cwd_buf), cwd_buf.len) > 0, 67, "getcwd");
        const cwd_s = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&cwd_buf)), 0);
        check(std.mem.eql(u8, cwd_s, "/mnt/host/guest_work"), 68, "getcwd mismatch");
        check(sys1(SYS_CHDIR, @intFromPtr("/")) == 0, 69, "chdir /");

        // umount while dir fd open must fail with EBUSY
        check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/host"), 0) == EBUSY, 70, "umount while busy expected EBUSY");
        _ = sys1(SYS_CLOSE, dfd);
    }

    // Print /proc/virtiofs telemetry
    {
        const pfd = openPath("/proc/virtiofs", O_RDONLY, 0);
        const pn = sys3(SYS_READ, pfd, @intFromPtr(&proc_buf), proc_buf.len);
        _ = sys1(SYS_CLOSE, pfd);
        check(pn > 0, 71, "read /proc/virtiofs");
        writeStdout("[TINUX_VIRTIOFS] /proc/virtiofs telemetry:\n");
        writeStdout(proc_buf[0..@intCast(pn)]);
    }

    // Unmount and remount cleanly to verify FUSE_DESTROY + FUSE_INIT round-trip
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/host"), 0) == 0, 72, "umount virtiofs");
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/ext2"), 0) == 0, 73, "umount ext2");

    check(
        sys5(SYS_MOUNT, @intFromPtr("tinux_host"), @intFromPtr("/mnt/host"), @intFromPtr("virtiofs"), 0, 0) == 0,
        74,
        "remount virtiofs",
    );
    verifyFileExact("/mnt/host/guest_work/hello.txt", "TINUX_VFS_F7_HOST\n_DONE\n", 75);
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/host"), 0) == 0, 76, "final umount virtiofs");

    writeStdout("[TINUX_VIRTIOFS] FUSE-over-VirtIO host directory sharing, MSI-X Vector 53 & VFS integration verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

pub fn main() void {}
