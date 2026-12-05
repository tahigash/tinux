// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet FUSE 7.31 kernel-user wire protocol definitions, codecs, and FuseTransport vtable.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux = @import("../uapi/linux.zig");
const vfs = @import("vfs.zig");

pub const FUSE_KERNEL_VERSION: u32 = 7;
pub const FUSE_KERNEL_MINOR_VERSION: u32 = 31;
pub const FUSE_ROOT_ID: u64 = 1;

pub const FATTR_MODE: u32 = 1 << 0;
pub const FATTR_UID: u32 = 1 << 1;
pub const FATTR_GID: u32 = 1 << 2;
pub const FATTR_SIZE: u32 = 1 << 3;
pub const FATTR_ATIME: u32 = 1 << 4;
pub const FATTR_MTIME: u32 = 1 << 5;
pub const FATTR_FH: u32 = 1 << 6;

pub const FUSE_RENAME_NOREPLACE: u32 = 1 << 0;

pub const Opcode = enum(u32) {
    lookup = 1,
    forget = 2,
    getattr = 3,
    setattr = 4,
    readlink = 5,
    symlink = 6,
    mknod = 8,
    mkdir = 9,
    unlink = 10,
    rmdir = 11,
    rename = 12,
    link = 13,
    open = 14,
    read = 15,
    write = 16,
    statfs = 17,
    release = 18,
    fsync = 20,
    flush = 25,
    init = 26,
    opendir = 27,
    readdir = 28,
    releasedir = 29,
    fsyncdir = 30,
    create = 35,
    destroy = 38,
    rename2 = 45,
};

pub const FuseInHeader = extern struct {
    len: u32 = 0,
    opcode: u32 = 0,
    unique: u64 = 0,
    nodeid: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    pid: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseInHeader) == 40);
        std.debug.assert(@offsetOf(FuseInHeader, "opcode") == 4);
        std.debug.assert(@offsetOf(FuseInHeader, "unique") == 8);
        std.debug.assert(@offsetOf(FuseInHeader, "nodeid") == 16);
        std.debug.assert(@offsetOf(FuseInHeader, "pid") == 32);
    }
};

pub const FuseOutHeader = extern struct {
    len: u32 = 0,
    error_code: i32 = 0,
    unique: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseOutHeader) == 16);
        std.debug.assert(@offsetOf(FuseOutHeader, "error_code") == 4);
        std.debug.assert(@offsetOf(FuseOutHeader, "unique") == 8);
    }
};

pub const FuseInitIn = extern struct {
    major: u32 = FUSE_KERNEL_VERSION,
    minor: u32 = FUSE_KERNEL_MINOR_VERSION,
    max_readahead: u32 = 0,
    flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseInitIn) == 16);
    }
};

pub const FuseInitOut = extern struct {
    major: u32 = 0,
    minor: u32 = 0,
    max_readahead: u32 = 0,
    flags: u32 = 0,
    max_background: u16 = 0,
    congestion_threshold: u16 = 0,
    max_write: u32 = 0,
    time_gran: u32 = 0,
    max_pages: u16 = 0,
    map_alignment: u16 = 0,
    flags2: u32 = 0,
    unused: [7]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(FuseInitOut) == 64);
        std.debug.assert(@offsetOf(FuseInitOut, "max_write") == 20);
    }
};

pub const FuseAttr = extern struct {
    ino: u64 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
    mode: u32 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    rdev: u32 = 0,
    blksize: u32 = 0,
    flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseAttr) == 88);
        std.debug.assert(@offsetOf(FuseAttr, "size") == 8);
        std.debug.assert(@offsetOf(FuseAttr, "mode") == 60);
        std.debug.assert(@offsetOf(FuseAttr, "nlink") == 64);
        std.debug.assert(@offsetOf(FuseAttr, "blksize") == 80);
    }
};

pub const FuseEntryOut = extern struct {
    nodeid: u64 = 0,
    generation: u64 = 0,
    entry_valid: u64 = 0,
    attr_valid: u64 = 0,
    entry_valid_nsec: u32 = 0,
    attr_valid_nsec: u32 = 0,
    attr: FuseAttr = .{},

    comptime {
        std.debug.assert(@sizeOf(FuseEntryOut) == 128);
        std.debug.assert(@offsetOf(FuseEntryOut, "attr") == 40);
    }
};

pub const FuseAttrOut = extern struct {
    attr_valid: u64 = 0,
    attr_valid_nsec: u32 = 0,
    dummy: u32 = 0,
    attr: FuseAttr = .{},

    comptime {
        std.debug.assert(@sizeOf(FuseAttrOut) == 104);
        std.debug.assert(@offsetOf(FuseAttrOut, "attr") == 16);
    }
};

pub const FuseOpenIn = extern struct {
    flags: u32 = 0,
    open_flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseOpenIn) == 8);
    }
};

pub const FuseOpenOut = extern struct {
    fh: u64 = 0,
    open_flags: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseOpenOut) == 16);
    }
};

pub const FuseCreateIn = extern struct {
    flags: u32 = 0,
    mode: u32 = 0,
    umask: u32 = 0,
    open_flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseCreateIn) == 16);
    }
};

pub const FuseMkdirIn = extern struct {
    mode: u32 = 0,
    umask: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseMkdirIn) == 8);
    }
};

pub const FuseReadIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    read_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseReadIn) == 40);
    }
};

pub const FuseWriteIn = extern struct {
    fh: u64 = 0,
    offset: u64 = 0,
    size: u32 = 0,
    write_flags: u32 = 0,
    lock_owner: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseWriteIn) == 40);
    }
};

pub const FuseWriteOut = extern struct {
    size: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseWriteOut) == 8);
    }
};

pub const FuseSetattrIn = extern struct {
    valid: u32 = 0,
    padding: u32 = 0,
    fh: u64 = 0,
    size: u64 = 0,
    lock_owner: u64 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    atimensec: u32 = 0,
    mtimensec: u32 = 0,
    ctimensec: u32 = 0,
    mode: u32 = 0,
    unused4: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    unused5: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseSetattrIn) == 88);
        std.debug.assert(@offsetOf(FuseSetattrIn, "size") == 16);
        std.debug.assert(@offsetOf(FuseSetattrIn, "mode") == 68);
    }
};

pub const FuseFlushIn = extern struct {
    fh: u64 = 0,
    unused: u32 = 0,
    padding: u32 = 0,
    lock_owner: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseFlushIn) == 24);
    }
};

pub const FuseReleaseIn = extern struct {
    fh: u64 = 0,
    flags: u32 = 0,
    release_flags: u32 = 0,
    lock_owner: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseReleaseIn) == 24);
    }
};

pub const FuseFsyncIn = extern struct {
    fh: u64 = 0,
    fsync_flags: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseFsyncIn) == 16);
    }
};

pub const FuseRenameIn = extern struct {
    newdir: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseRenameIn) == 8);
    }
};

pub const FuseRename2In = extern struct {
    newdir: u64 = 0,
    flags: u32 = 0,
    padding: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseRename2In) == 16);
    }
};

pub const FuseForgetIn = extern struct {
    nlookup: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseForgetIn) == 8);
    }
};

pub const FuseDirent = extern struct {
    ino: u64 = 0,
    off: u64 = 0,
    namelen: u32 = 0,
    dtype: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FuseDirent) == 24);
        std.debug.assert(@offsetOf(FuseDirent, "namelen") == 16);
        std.debug.assert(@offsetOf(FuseDirent, "dtype") == 20);
    }
};

pub const FuseKstatfs = extern struct {
    blocks: u64 = 0,
    bfree: u64 = 0,
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    bsize: u32 = 0,
    namelen: u32 = 0,
    frsize: u32 = 0,
    padding: u32 = 0,
    spare: [6]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(FuseKstatfs) == 80);
    }
};

pub const FuseTransport = struct {
    ctx: *anyopaque,
    transact: *const fn (ctx: *anyopaque, req: []const u8, resp_buf: []u8) Errno!usize,
    getTag: *const fn (ctx: *const anyopaque) []const u8,
    maxPayload: *const fn (ctx: *const anyopaque) usize,
};

pub inline fn direntAlign8(name_len: usize) usize {
    return (@sizeOf(FuseDirent) + name_len + 7) & ~@as(usize, 7);
}

pub fn writeInHeader(
    buf: []u8,
    total_len: usize,
    opcode: Opcode,
    unique: u64,
    nodeid: u64,
) void {
    const hdr = FuseInHeader{
        .len = @intCast(total_len),
        .opcode = @intFromEnum(opcode),
        .unique = unique,
        .nodeid = nodeid,
        .uid = 0,
        .gid = 0,
        .pid = 1,
        .padding = 0,
    };
    @memcpy(buf[0..@sizeOf(FuseInHeader)], std.mem.asBytes(&hdr));
}

pub fn parseOutHeader(resp: []const u8) Errno!FuseOutHeader {
    if (resp.len < @sizeOf(FuseOutHeader)) return Errno.EIO;
    var hdr: FuseOutHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr), resp[0..@sizeOf(FuseOutHeader)]);
    if (hdr.len < @sizeOf(FuseOutHeader) or hdr.len > resp.len) return Errno.EIO;
    return hdr;
}

pub fn fuseErrorToErrno(err_code: i32) Errno {
    const code: u32 = if (err_code < 0) @intCast(-err_code) else @intCast(err_code);
    return switch (code) {
        1 => Errno.EPERM,
        2 => Errno.ENOENT,
        3 => Errno.ESRCH,
        4 => Errno.EINTR,
        5 => Errno.EIO,
        6 => Errno.ENXIO,
        7 => Errno.E2BIG,
        8 => Errno.ENOEXEC,
        9 => Errno.EBADF,
        10 => Errno.ECHILD,
        11 => Errno.EAGAIN,
        12 => Errno.ENOMEM,
        13 => Errno.EACCES,
        14 => Errno.EFAULT,
        16 => Errno.EBUSY,
        17 => Errno.EEXIST,
        18 => Errno.EXDEV,
        19 => Errno.ENODEV,
        20 => Errno.ENOTDIR,
        21 => Errno.EISDIR,
        22 => Errno.EINVAL,
        23 => Errno.ENFILE,
        24 => Errno.EMFILE,
        25 => Errno.ENOTTY,
        28 => Errno.ENOSPC,
        29 => Errno.ESPIPE,
        30 => Errno.EROFS,
        32 => Errno.EPIPE,
        34 => Errno.ERANGE,
        36 => Errno.ENAMETOOLONG,
        38 => Errno.ENOSYS,
        39 => Errno.ENOTEMPTY,
        40 => Errno.ELOOP,
        95 => Errno.EOPNOTSUPP,
        else => Errno.EIO,
    };
}

pub fn attrToLinuxStat(attr: *const FuseAttr, out: *linux.LinuxStat) void {
    const blksize: i64 = if (attr.blksize != 0) @intCast(attr.blksize) else 4096;
    out.* = .{
        .st_dev = 3,
        .st_ino = attr.ino,
        .st_nlink = @max(@as(u64, attr.nlink), 1),
        .st_mode = attr.mode,
        .st_uid = attr.uid,
        .st_gid = attr.gid,
        .st_rdev = attr.rdev,
        .st_size = @intCast(attr.size),
        .st_blksize = blksize,
        .st_blocks = @intCast(attr.blocks),
        .st_atime = @intCast(attr.atime),
        .st_atime_nsec = @intCast(attr.atimensec),
        .st_mtime = @intCast(attr.mtime),
        .st_mtime_nsec = @intCast(attr.mtimensec),
        .st_ctime = @intCast(attr.ctime),
        .st_ctime_nsec = @intCast(attr.ctimensec),
    };
}

pub fn isDirMode(mode: u32) bool {
    return (mode & vfs.S_IFMT) == vfs.S_IFDIR;
}

pub fn isSymlinkMode(mode: u32) bool {
    return (mode & vfs.S_IFMT) == vfs.S_IFLNK;
}
