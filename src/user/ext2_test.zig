const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_OPEN: usize = 2;
const SYS_CLOSE: usize = 3;
const SYS_STAT: usize = 4;
const SYS_FSTAT: usize = 5;
const SYS_LSTAT: usize = 6;
const SYS_LSEEK: usize = 8;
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
const SYS_SYNC: usize = 162;
const SYS_MOUNT: usize = 165;
const SYS_UMOUNT2: usize = 166;
const SYS_GETDENTS64: usize = 217;
const SYS_EXIT_GROUP: usize = 231;
const SYS_OPENAT: usize = 257;
const SYS_MKDIRAT: usize = 258;
const SYS_NEWFSTATAT: usize = 262;
const SYS_UNLINKAT: usize = 263;
const SYS_RENAMEAT: usize = 264;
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

const SEEK_SET: usize = 0;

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
const S_IFREG: u32 = 0o100000;
const S_IFDIR: u32 = 0o040000;

const SLOW_LINK_TARGET: [:0]const u8 = "./sub_b/././././././././././././././././././././././././moved.txt";

comptime {
    std.debug.assert(SLOW_LINK_TARGET.len == 65);
}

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
        std.debug.assert(@offsetOf(LinuxStat, "st_nlink") == 16);
        std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
        std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
        std.debug.assert(@offsetOf(LinuxStat, "st_blksize") == 56);
        std.debug.assert(@offsetOf(LinuxStat, "st_blocks") == 64);
    }
};

// Large scratch buffers live in .bss so Ring 3 stack stays small.
var page_buf: [4096]u8 = @splat(0);
var io_buf: [4096]u8 = @splat(0);
var trunc_buf: [4100]u8 = @splat(0);
var dents_buf: [2048]u8 = @splat(0);
var link_buf: [256]u8 = @splat(0);
var proc_buf: [1024]u8 = @splat(0);
var cwd_buf: [256]u8 = @splat(0);
var stat_buf: LinuxStat = .{};
var tag_buf: [32]u8 = @splat(0);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %rsp, %rdi
        \\ andq $-16, %rsp
        \\ call ext2Main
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
    writeStdout("[TINUX_EXT2] FAIL: ");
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
    if (rc != 0 and rc != EEXIST) {
        failExit(10, path);
    }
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

fn formatEvictTag(blk_idx: usize) []const u8 {
    // "EVICT_BLK_XXXX!" (15 bytes)
    const prefix = "EVICT_BLK_";
    @memcpy(tag_buf[0..10], prefix);
    tag_buf[10] = '0' + @as(u8, @intCast((blk_idx / 1000) % 10));
    tag_buf[11] = '0' + @as(u8, @intCast((blk_idx / 100) % 10));
    tag_buf[12] = '0' + @as(u8, @intCast((blk_idx / 10) % 10));
    tag_buf[13] = '0' + @as(u8, @intCast(blk_idx % 10));
    tag_buf[14] = '!';
    return tag_buf[0..15];
}

fn fillEvictBlock(blk_idx: usize) void {
    const tag = formatEvictTag(blk_idx);
    @memset(page_buf[0..page_buf.len], 0xA5);
    @memcpy(page_buf[0..tag.len], tag);
    @memcpy(page_buf[page_buf.len - tag.len .. page_buf.len], tag);
}

fn verifyEvictFile() void {
    const fd = openPath("/mnt/ext2/work/cache_evict.bin", O_RDONLY, 0);
    check(sys2(SYS_FSTAT, fd, @intFromPtr(&stat_buf)) == 0, 70, "fstat cache_evict.bin");
    check(stat_buf.st_size == 70 * 4096, 71, "cache_evict.bin size mismatch");

    var blk_idx: usize = 0;
    while (blk_idx < 70) : (blk_idx += 1) {
        const off = blk_idx * 4096;
        const nr = sys4(SYS_PREAD64, fd, @intFromPtr(&io_buf), 4096, off);
        check(nr == 4096, 72, "pread cache_evict.bin");
        const tag = formatEvictTag(blk_idx);
        check(std.mem.eql(u8, io_buf[0..tag.len], tag), 73, "cache_evict head tag mismatch");
        check(
            std.mem.eql(u8, io_buf[4096 - tag.len .. 4096], tag),
            74,
            "cache_evict tail tag mismatch",
        );
    }
    _ = sys1(SYS_CLOSE, fd);
}

fn verifyPersistedTree(code_base: u8) void {
    // Host seed artifacts
    verifyFileExact("/mnt/ext2/seed.txt", "TINUX_EXT2_HOST_SEED_V1\n", code_base);
    verifyFileExact("/mnt/ext2/seed_dir/nested.txt", "TINUX_EXT2_NESTED_SEED_V1\n", code_base + 1);
    verifyFileExact("/mnt/ext2/seed_link", "TINUX_EXT2_HOST_SEED_V1\n", code_base + 2);
    check(sys2(SYS_LSTAT, @intFromPtr("/mnt/ext2/seed_link"), @intFromPtr(&stat_buf)) == 0, code_base + 3, "lstat seed_link");
    check((stat_buf.st_mode & S_IFMT) == S_IFLNK, code_base + 3, "seed_link not S_IFLNK");
    const slen = sys4(SYS_READLINKAT, AT_FDCWD, @intFromPtr("/mnt/ext2/seed_link"), @intFromPtr(&link_buf), link_buf.len);
    check(slen == 8 and std.mem.eql(u8, link_buf[0..8], "seed.txt"), code_base + 4, "readlink seed_link");

    // Deleted/renamed paths must be absent
    check(sys2(SYS_STAT, @intFromPtr("/mnt/ext2/work/draft.txt"), @intFromPtr(&stat_buf)) == ENOENT, code_base + 5, "draft.txt still exists");
    check(sys2(SYS_STAT, @intFromPtr("/mnt/ext2/work/ghost.tmp"), @intFromPtr(&stat_buf)) == ENOENT, code_base + 6, "ghost.tmp still exists");
    check(sys2(SYS_STAT, @intFromPtr("/mnt/ext2/work/rm_test"), @intFromPtr(&stat_buf)) == ENOENT, code_base + 7, "rm_test still exists");
    check(sys2(SYS_STAT, @intFromPtr("/mnt/ext2/work/sub_a/moved.txt"), @intFromPtr(&stat_buf)) == ENOENT, code_base + 8, "sub_a/moved.txt still exists");

    // Core RW / pwrite / append / rename files
    verifyFileExact("/mnt/ext2/work/msg.txt", "TINUX_EXT2V1_TAIL\n_PERSIST\n", code_base + 9);
    verifyFileExact("/mnt/ext2/work/sub_b/moved.txt", "CROSS_DIR_RENAME_OK\n", code_base + 10);
    verifyFileExact("/mnt/ext2/work/sub_b/child_renamed/inside.txt", "SUBDIR_MOVE_OK\n", code_base + 11);

    // Truncated + zero-extended file (64 'T' + 4036 '\0')
    {
        const fd = openPath("/mnt/ext2/work/trunc.bin", O_RDONLY, 0);
        check(sys2(SYS_FSTAT, fd, @intFromPtr(&stat_buf)) == 0, code_base + 12, "fstat trunc.bin");
        check(stat_buf.st_size == 4100, code_base + 12, "trunc.bin size != 4100");
        var total: usize = 0;
        while (total < 4100) {
            const n = sys3(SYS_READ, fd, @intFromPtr(&trunc_buf) + total, 4100 - total);
            check(n > 0, code_base + 13, "read trunc.bin");
            total += @intCast(n);
        }
        for (trunc_buf[0..64]) |b| {
            check(b == 'T', code_base + 14, "trunc.bin head != T");
        }
        for (trunc_buf[64..4100]) |b| {
            check(b == 0, code_base + 15, "trunc.bin extended tail not zero");
        }
        _ = sys1(SYS_CLOSE, fd);
    }

    // Fast symlink, slow symlink (>60B), loop symlink
    verifyFileExact("/mnt/ext2/work/fast_lnk", "TINUX_EXT2V1_TAIL\n_PERSIST\n", code_base + 16);
    verifyFileExact("/mnt/ext2/work/slow_lnk", "CROSS_DIR_RENAME_OK\n", code_base + 17);
    check(
        sys4(SYS_NEWFSTATAT, AT_FDCWD, @intFromPtr("/mnt/ext2/work/slow_lnk"), @intFromPtr(&stat_buf), AT_SYMLINK_NOFOLLOW) == 0,
        code_base + 18,
        "newfstatat slow_lnk",
    );
    check((stat_buf.st_mode & S_IFMT) == S_IFLNK, code_base + 18, "slow_lnk not S_IFLNK");
    const rlen = sys3(SYS_READLINK, @intFromPtr("/mnt/ext2/work/slow_lnk"), @intFromPtr(&link_buf), link_buf.len);
    check(rlen == SLOW_LINK_TARGET.len, code_base + 19, "readlink slow_lnk len");
    check(std.mem.eql(u8, link_buf[0..@intCast(rlen)], SLOW_LINK_TARGET), code_base + 19, "readlink slow_lnk target");

    check(sys3(SYS_OPEN, @intFromPtr("/mnt/ext2/work/loop_a"), O_RDONLY, 0) == ELOOP, code_base + 20, "loop_a expected ELOOP");

    // Double-indirect sparse file
    {
        const fd = openPath("/mnt/ext2/work/big_dind.bin", O_RDONLY, 0);
        check(sys2(SYS_FSTAT, fd, @intFromPtr(&stat_buf)) == 0, code_base + 21, "fstat big_dind.bin");
        check(stat_buf.st_size == 1036 * 4096 + 16, code_base + 21, "big_dind.bin size");

        check(sys4(SYS_PREAD64, fd, @intFromPtr(&io_buf), 16, 0) == 16, code_base + 22, "pread blk0");
        check(std.mem.eql(u8, io_buf[0..16], "HEAD_DIRECT_BLK0"), code_base + 22, "big_dind blk0 data");

        check(sys4(SYS_PREAD64, fd, @intFromPtr(&io_buf), 64, 4096) == 64, code_base + 23, "pread sparse hole");
        for (io_buf[0..64]) |b| {
            check(b == 0, code_base + 23, "big_dind hole not zero");
        }

        check(sys4(SYS_PREAD64, fd, @intFromPtr(&io_buf), 10, 12 * 4096) == 10, code_base + 24, "pread ind blk12");
        check(std.mem.eql(u8, io_buf[0..10], "IND_BLK_12"), code_base + 24, "big_dind ind data");

        check(sys4(SYS_PREAD64, fd, @intFromPtr(&io_buf), 16, 1036 * 4096) == 16, code_base + 25, "pread dind blk1036");
        check(std.mem.eql(u8, io_buf[0..16], "DIND_BLK_1036_OK"), code_base + 25, "big_dind dind data");
        _ = sys1(SYS_CLOSE, fd);
    }

    verifyEvictFile();
}

fn dumpProcTelemetry(label: []const u8) void {
    const fd = openPath("/proc/ext2", O_RDONLY, 0);
    const n = sys3(SYS_READ, fd, @intFromPtr(&proc_buf), proc_buf.len);
    _ = sys1(SYS_CLOSE, fd);
    check(n > 0, 88, "read /proc/ext2");
    writeStdout(label);
    writeStdout("\n");
    writeStdout(proc_buf[0..@intCast(n)]);
}

fn runPhase1() noreturn {
    writeStdout("[TINUX_EXT2] Starting Phase 1 verification on /dev/vda -> /mnt/ext2...\n");
    ensureDir("/mnt");
    ensureDir("/mnt/ext2");

    check(
        sys5(
            SYS_MOUNT,
            @intFromPtr("/dev/vda"),
            @intFromPtr("/mnt/ext2"),
            @intFromPtr("ext2"),
            0,
            0,
        ) == 0,
        20,
        "mount ext2",
    );
    check(
        sys5(
            SYS_MOUNT,
            @intFromPtr("/dev/vda"),
            @intFromPtr("/mnt/ext2"),
            @intFromPtr("ext2"),
            0,
            0,
        ) == EBUSY,
        21,
        "duplicate mount expected EBUSY",
    );

    const mnt_n = readFullFile("/proc/mounts", proc_buf[0..proc_buf.len]);
    check(mnt_n > 0, 22, "read /proc/mounts");
    check(std.mem.indexOf(u8, proc_buf[0..mnt_n], "/dev/vda /mnt/ext2 ext2") != null, 23, "/proc/mounts missing ext2");

    // Verify pre-provisioned host seed data
    verifyFileExact("/mnt/ext2/seed.txt", "TINUX_EXT2_HOST_SEED_V1\n", 24);
    verifyFileExact("/mnt/ext2/seed_dir/nested.txt", "TINUX_EXT2_NESTED_SEED_V1\n", 25);
    verifyFileExact("/mnt/ext2/seed_link", "TINUX_EXT2_HOST_SEED_V1\n", 26);

    // Build /work hierarchy
    ensureDir("/mnt/ext2/work");
    ensureDir("/mnt/ext2/work/sub_a");
    ensureDir("/mnt/ext2/work/sub_b");
    ensureDir("/mnt/ext2/work/sub_a/child");

    // O_CREAT | O_EXCL + pwrite64 + O_APPEND + RENAME_NOREPLACE + EXDEV + renameat2
    {
        const fd = openPath("/mnt/ext2/work/draft.txt", O_CREAT | O_EXCL | O_RDWR, 0o644);
        writeAll(fd, "TINUX_XXXXXX_TAIL\n", "write draft.txt");
        check(sys4(SYS_PWRITE64, fd, @intFromPtr("EXT2V1"), 6, 6) == 6, 27, "pwrite64 draft.txt");
        _ = sys1(SYS_CLOSE, fd);

        check(
            sys3(SYS_OPEN, @intFromPtr("/mnt/ext2/work/draft.txt"), O_CREAT | O_EXCL | O_RDWR, 0o644) == EEXIST,
            28,
            "O_EXCL expected EEXIST",
        );

        const afd = openPath("/mnt/ext2/work/draft.txt", O_WRONLY | O_APPEND, 0);
        writeAll(afd, "_PERSIST\n", "append draft.txt");
        check(sys1(SYS_FDATASYNC, afd) == 0, 29, "fdatasync draft.txt");
        _ = sys1(SYS_CLOSE, afd);

        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/seed.txt"),
                RENAME_NOREPLACE,
            ) == EEXIST,
            30,
            "RENAME_NOREPLACE expected EEXIST",
        );
        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/tmp_exdev_target"),
                0,
            ) == EXDEV,
            31,
            "cross-fs rename expected EXDEV",
        );
        check(
            sys5(
                SYS_RENAMEAT2,
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/draft.txt"),
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/msg.txt"),
                0,
            ) == 0,
            32,
            "rename draft.txt -> msg.txt",
        );
    }

    // truncate + ftruncate zero-extension
    {
        const fd = openPath("/mnt/ext2/work/trunc.bin", O_CREAT | O_RDWR, 0o644);
        @memset(page_buf[0..page_buf.len], 'T');
        writeAll(fd, page_buf[0..4096], "write trunc chunk 1");
        writeAll(fd, page_buf[0..1904], "write trunc chunk 2");
        _ = sys1(SYS_CLOSE, fd);

        check(sys2(SYS_TRUNCATE, @intFromPtr("/mnt/ext2/work/trunc.bin"), 64) == 0, 33, "truncate down to 64");
        const tfd = openPath("/mnt/ext2/work/trunc.bin", O_RDWR, 0);
        check(sys2(SYS_FSTAT, tfd, @intFromPtr(&stat_buf)) == 0, 34, "fstat after truncate");
        check(stat_buf.st_size == 64, 34, "size != 64 after truncate");
        check(sys2(SYS_FTRUNCATE, tfd, 4100) == 0, 35, "ftruncate extend to 4100");
        check(sys1(SYS_FSYNC, tfd) == 0, 36, "fsync trunc.bin");
        _ = sys1(SYS_CLOSE, tfd);
    }

    // Cross-directory file rename, subdir rename, invalid descendant rename, rmdir/unlink semantics
    {
        const f1 = openPath("/mnt/ext2/work/sub_a/moved.txt", O_CREAT | O_RDWR, 0o644);
        writeAll(f1, "CROSS_DIR_RENAME_OK\n", "write moved.txt");
        _ = sys1(SYS_CLOSE, f1);

        const f2 = openPath("/mnt/ext2/work/sub_a/child/inside.txt", O_CREAT | O_RDWR, 0o644);
        writeAll(f2, "SUBDIR_MOVE_OK\n", "write inside.txt");
        _ = sys1(SYS_CLOSE, f2);

        check(
            sys2(SYS_RENAME, @intFromPtr("/mnt/ext2/work/sub_a/moved.txt"), @intFromPtr("/mnt/ext2/work/sub_b/moved.txt")) == 0,
            37,
            "rename sub_a/moved.txt -> sub_b/moved.txt",
        );
        check(
            sys4(
                SYS_RENAMEAT,
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/sub_a/child"),
                AT_FDCWD,
                @intFromPtr("/mnt/ext2/work/sub_b/child_renamed"),
            ) == 0,
            38,
            "rename dir sub_a/child -> sub_b/child_renamed",
        );
        check(
            sys2(
                SYS_RENAME,
                @intFromPtr("/mnt/ext2/work/sub_b"),
                @intFromPtr("/mnt/ext2/work/sub_b/child_renamed/cycle"),
            ) == EINVAL,
            39,
            "descendant dir rename expected EINVAL",
        );

        check(sys3(SYS_MKDIRAT, AT_FDCWD, @intFromPtr("/mnt/ext2/work/rm_test"), 0o755) == 0, 40, "mkdir rm_test");
        const rf = openPath("/mnt/ext2/work/rm_test/inside", O_CREAT | O_RDWR, 0o644);
        writeAll(rf, "DEL", "write rm_test/inside");
        _ = sys1(SYS_CLOSE, rf);

        check(sys1(SYS_RMDIR, @intFromPtr("/mnt/ext2/work/rm_test")) == ENOTEMPTY, 41, "rmdir non-empty expected ENOTEMPTY");
        check(sys1(SYS_UNLINK, @intFromPtr("/mnt/ext2/work/rm_test")) == EISDIR, 42, "unlink dir expected EISDIR");
        check(sys3(SYS_UNLINKAT, AT_FDCWD, @intFromPtr("/mnt/ext2/work/rm_test/inside"), 0) == 0, 43, "unlink rm_test/inside");
        check(sys3(SYS_UNLINKAT, AT_FDCWD, @intFromPtr("/mnt/ext2/work/rm_test"), AT_REMOVEDIR) == 0, 44, "rmdir rm_test");
    }

    // Fast symlink, slow (>60B) symlink, and ELOOP symlink cycle
    check(sys2(SYS_SYMLINK, @intFromPtr("msg.txt"), @intFromPtr("/mnt/ext2/work/fast_lnk")) == 0, 45, "symlink fast_lnk");
    check(
        sys3(SYS_SYMLINKAT, @intFromPtr(SLOW_LINK_TARGET.ptr), AT_FDCWD, @intFromPtr("/mnt/ext2/work/slow_lnk")) == 0,
        46,
        "symlinkat slow_lnk",
    );
    check(sys2(SYS_SYMLINK, @intFromPtr("loop_b"), @intFromPtr("/mnt/ext2/work/loop_a")) == 0, 47, "symlink loop_a");
    check(sys2(SYS_SYMLINK, @intFromPtr("loop_a"), @intFromPtr("/mnt/ext2/work/loop_b")) == 0, 48, "symlink loop_b");

    // Double-indirect sparse file
    {
        const dfd = openPath("/mnt/ext2/work/big_dind.bin", O_CREAT | O_RDWR, 0o644);
        check(sys4(SYS_PWRITE64, dfd, @intFromPtr("HEAD_DIRECT_BLK0"), 16, 0) == 16, 49, "pwrite big_dind direct");
        check(sys4(SYS_PWRITE64, dfd, @intFromPtr("IND_BLK_12"), 10, 12 * 4096) == 10, 50, "pwrite big_dind ind");
        check(sys4(SYS_PWRITE64, dfd, @intFromPtr("DIND_BLK_1036_OK"), 16, 1036 * 4096) == 16, 51, "pwrite big_dind dind");
        check(sys1(SYS_FSYNC, dfd) == 0, 52, "fsync big_dind.bin");
        _ = sys1(SYS_CLOSE, dfd);
    }

    // Block cache eviction writeback test (70 blocks > 64 cache slots)
    {
        const efd = openPath("/mnt/ext2/work/cache_evict.bin", O_CREAT | O_RDWR, 0o644);
        var blk_idx: usize = 0;
        while (blk_idx < 70) : (blk_idx += 1) {
            fillEvictBlock(blk_idx);
            writeAll(efd, page_buf[0..4096], "write cache_evict block");
        }
        _ = sys1(SYS_CLOSE, efd);
    }

    // Open-unlinked file deferral + EBUSY unmount rejection
    {
        const gfd = openPath("/mnt/ext2/work/ghost.tmp", O_CREAT | O_RDWR, 0o644);
        writeAll(gfd, "OPEN_UNLINKED_ALIVE", "write ghost.tmp");
        check(sys1(SYS_UNLINK, @intFromPtr("/mnt/ext2/work/ghost.tmp")) == 0, 53, "unlink ghost.tmp");
        check(sys3(SYS_OPEN, @intFromPtr("/mnt/ext2/work/ghost.tmp"), O_RDONLY, 0) == ENOENT, 54, "ghost.tmp reopen expected ENOENT");
        check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/ext2"), 0) == EBUSY, 55, "umount while ghost fd open expected EBUSY");
        check(sys3(SYS_LSEEK, gfd, 0, SEEK_SET) == 0, 56, "lseek ghost_fd");
        const nr = sys3(SYS_READ, gfd, @intFromPtr(&io_buf), 32);
        check(nr == 19 and std.mem.eql(u8, io_buf[0..19], "OPEN_UNLINKED_ALIVE"), 57, "read open-unlinked fd");
        _ = sys1(SYS_CLOSE, gfd);
    }

    // getdents64 + chdir + getcwd on ext2
    {
        const dir_fd = openPath("/mnt/ext2/work", O_RDONLY | O_DIRECTORY, 0);
        const dbytes = sys3(SYS_GETDENTS64, dir_fd, @intFromPtr(&dents_buf), dents_buf.len);
        check(dbytes > 0, 58, "getdents64 /mnt/ext2/work");
        _ = sys1(SYS_CLOSE, dir_fd);

        check(sys1(SYS_CHDIR, @intFromPtr("/mnt/ext2/work")) == 0, 59, "chdir /mnt/ext2/work");
        const c_rc = sys2(SYS_GETCWD, @intFromPtr(&cwd_buf), cwd_buf.len);
        check(c_rc > 0, 60, "getcwd");
        const cwd_slice = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&cwd_buf)), 0);
        check(std.mem.eql(u8, cwd_slice, "/mnt/ext2/work"), 61, "getcwd mismatch");

        const rfd = sys4(SYS_OPENAT, AT_FDCWD, @intFromPtr("msg.txt"), O_RDONLY, 0);
        check(rfd >= 0, 62, "relative open msg.txt in ext2 cwd");
        _ = sys1(SYS_CLOSE, @intCast(rfd));
        check(sys1(SYS_CHDIR, @intFromPtr("/")) == 0, 63, "chdir /");
    }

    // Self-verify Phase 1 state before sync & unmount
    verifyPersistedTree(80);
    dumpProcTelemetry("[TINUX_EXT2] Phase 1 /proc/ext2 telemetry:");

    check(sys0(SYS_SYNC) == 0, 64, "sync before umount");
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/ext2"), 0) == 0, 65, "umount2 phase1");

    writeStdout("[TINUX_EXT2_PHASE1] Ext2 mount, cache eviction, dind, symlinks, rename & sync verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

fn runPhase2() noreturn {
    writeStdout("[TINUX_EXT2] Starting Phase 2 cold-reboot persistence verification...\n");
    ensureDir("/mnt");
    ensureDir("/mnt/ext2");

    check(
        sys5(
            SYS_MOUNT,
            @intFromPtr("/dev/vda"),
            @intFromPtr("/mnt/ext2"),
            @intFromPtr("ext2"),
            0,
            0,
        ) == 0,
        120,
        "mount ext2 phase2",
    );

    verifyPersistedTree(125);

    // Post-reboot write -> umount -> remount -> read check
    {
        const pfd = openPath("/mnt/ext2/work/phase2_boot.txt", O_CREAT | O_RDWR, 0o644);
        writeAll(pfd, "COLD_REBOOT_WRITE_OK\n", "write phase2_boot.txt");
        check(sys1(SYS_FSYNC, pfd) == 0, 150, "fsync phase2_boot.txt");
        _ = sys1(SYS_CLOSE, pfd);
    }

    dumpProcTelemetry("[TINUX_EXT2] Phase 2 /proc/ext2 telemetry:");
    check(sys0(SYS_SYNC) == 0, 151, "sync phase2");
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/ext2"), 0) == 0, 152, "umount phase2");

    check(
        sys5(
            SYS_MOUNT,
            @intFromPtr("/dev/vda"),
            @intFromPtr("/mnt/ext2"),
            @intFromPtr("ext2"),
            0,
            0,
        ) == 0,
        153,
        "remount ext2 phase2",
    );
    verifyFileExact("/mnt/ext2/work/phase2_boot.txt", "COLD_REBOOT_WRITE_OK\n", 154);
    check(sys2(SYS_UMOUNT2, @intFromPtr("/mnt/ext2"), 0) == 0, 155, "final umount phase2");

    writeStdout("[TINUX_EXT2] Persistent read/write Ext2 filesystem, block cache & cold-reboot durability verified!\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    _ = sys1(SYS_EXIT, 0);
    unreachable;
}

export fn ext2Main(initial_rsp: [*]const u64) callconv(.c) noreturn {
    const argc = initial_rsp[0];
    if (argc >= 2) {
        const arg1_ptr: [*:0]const u8 = @ptrFromInt(initial_rsp[2]);
        const arg1 = std.mem.sliceTo(arg1_ptr, 0);
        if (std.mem.eql(u8, arg1, "phase2")) {
            runPhase2();
        }
        if (std.mem.eql(u8, arg1, "phase1")) {
            runPhase1();
        }
        failExit(99, arg1);
    }
    runPhase1();
}

pub fn main() void {}
