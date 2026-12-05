// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet persistent read/write Ext2 filesystem driver with block cache,
// indirect/double-indirect blocks, fast/slow symlinks, rename & deferred open-unlink.

const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;
const linux = @import("../uapi/linux.zig");
const heap = @import("../mm/heap.zig");
const spinlock = @import("../sync/spinlock.zig");
const blk_cache = @import("blk_cache.zig");
const ops = @import("ops.zig");
const vfs = @import("vfs.zig");
const virtio_blk = @import("../drivers/virtio_blk.zig");

pub const EXT2_SUPER_MAGIC: u16 = 0xEF53;
pub const EXT2_VALID_FS: u16 = 1;
pub const EXT2_ERROR_FS: u16 = 2;

pub const EXT2_ROOT_INO: u32 = 2;
pub const EXT2_GOOD_OLD_FIRST_INO: u32 = 11;

pub const EXT2_NDIR_BLOCKS: usize = 12;
pub const EXT2_IND_BLOCK: usize = 12;
pub const EXT2_DIND_BLOCK: usize = 13;

pub const EXT2_FEATURE_INCOMPAT_FILETYPE: u32 = 0x0002;
pub const EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER: u32 = 0x0001;
pub const EXT2_FEATURE_RO_COMPAT_LARGE_FILE: u32 = 0x0002;

pub const EXT2_FT_UNKNOWN: u8 = 0;
pub const EXT2_FT_REG_FILE: u8 = 1;
pub const EXT2_FT_DIR: u8 = 2;
pub const EXT2_FT_CHRDEV: u8 = 3;
pub const EXT2_FT_BLKDEV: u8 = 4;
pub const EXT2_FT_FIFO: u8 = 5;
pub const EXT2_FT_SOCK: u8 = 6;
pub const EXT2_FT_SYMLINK: u8 = 7;

pub const MAX_SYMLINK_DEPTH: usize = 8;
pub const MAX_PATH_BUF: usize = 512;
pub const DEFAULT_CACHE_SLOTS: usize = blk_cache.DEFAULT_CACHE_SLOTS;

pub const Ext2Superblock = extern struct {
    s_inodes_count: u32,
    s_blocks_count: u32,
    s_r_blocks_count: u32,
    s_free_blocks_count: u32,
    s_free_inodes_count: u32,
    s_first_data_block: u32,
    s_log_block_size: u32,
    s_log_frag_size: u32,
    s_blocks_per_group: u32,
    s_frags_per_group: u32,
    s_inodes_per_group: u32,
    s_mtime: u32,
    s_wtime: u32,
    s_mnt_count: u16,
    s_max_mnt_count: u16,
    s_magic: u16,
    s_state: u16,
    s_errors: u16,
    s_minor_rev_level: u16,
    s_lastcheck: u32,
    s_checkinterval: u32,
    s_creator_os: u32,
    s_rev_level: u32,
    s_def_resuid: u16,
    s_def_resgid: u16,
    s_first_ino: u32,
    s_inode_size: u16,
    s_block_group_nr: u16,
    s_feature_compat: u32,
    s_feature_incompat: u32,
    s_feature_ro_compat: u32,
    s_uuid: [16]u8,
    s_volume_name: [16]u8,
    s_last_mounted: [64]u8,
    s_algo_bitmap: u32,
    s_prealloc_blocks: u8,
    s_prealloc_dir_blocks: u8,
    _pad1: u16,
    _reserved_tail: [816]u8,

    comptime {
        std.debug.assert(@sizeOf(Ext2Superblock) == 1024);
        std.debug.assert(@offsetOf(Ext2Superblock, "s_magic") == 56);
        std.debug.assert(@offsetOf(Ext2Superblock, "s_rev_level") == 76);
        std.debug.assert(@offsetOf(Ext2Superblock, "s_inode_size") == 88);
        std.debug.assert(@offsetOf(Ext2Superblock, "s_feature_incompat") == 96);
    }
};

pub const Ext2GroupDesc = extern struct {
    bg_block_bitmap: u32,
    bg_inode_bitmap: u32,
    bg_inode_table: u32,
    bg_free_blocks_count: u16,
    bg_free_inodes_count: u16,
    bg_used_dirs_count: u16,
    bg_pad: u16,
    bg_reserved: [3]u32,

    comptime {
        std.debug.assert(@sizeOf(Ext2GroupDesc) == 32);
        std.debug.assert(@offsetOf(Ext2GroupDesc, "bg_free_blocks_count") == 12);
    }
};

pub const Ext2Inode = extern struct {
    i_mode: u16 = 0,
    i_uid: u16 = 0,
    i_size: u32 = 0,
    i_atime: u32 = 0,
    i_ctime: u32 = 0,
    i_mtime: u32 = 0,
    i_dtime: u32 = 0,
    i_gid: u16 = 0,
    i_links_count: u16 = 0,
    i_blocks: u32 = 0,
    i_flags: u32 = 0,
    i_osd1: u32 = 0,
    i_block: [15]u32 = @splat(0),
    i_generation: u32 = 0,
    i_file_acl: u32 = 0,
    i_size_high: u32 = 0,
    i_faddr: u32 = 0,
    i_osd2: [12]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Ext2Inode) == 128);
        std.debug.assert(@offsetOf(Ext2Inode, "i_links_count") == 26);
        std.debug.assert(@offsetOf(Ext2Inode, "i_blocks") == 28);
        std.debug.assert(@offsetOf(Ext2Inode, "i_block") == 40);
    }
};

pub const Ext2DirEntryHeader = extern struct {
    inode: u32 = 0,
    rec_len: u16 = 0,
    name_len: u8 = 0,
    file_type: u8 = 0,

    comptime {
        std.debug.assert(@sizeOf(Ext2DirEntryHeader) == 8);
        std.debug.assert(@offsetOf(Ext2DirEntryHeader, "rec_len") == 4);
        std.debug.assert(@offsetOf(Ext2DirEntryHeader, "name_len") == 6);
    }
};

pub const OpenInodeRef = struct {
    ino: u32,
    count: usize,
};

pub const Ext2Telemetry = struct {
    mounted: bool = false,
    mountpoint_len: usize = 0,
    mountpoint_buf: [64]u8 = @splat(0),
    block_size: usize = 0,
    blocks_count: u32 = 0,
    free_blocks: u32 = 0,
    inodes_count: u32 = 0,
    free_inodes: u32 = 0,
    inode_size: usize = 0,
    open_files: usize = 0,
    cache_stats: blk_cache.CacheStats = .{},

    pub fn mountpoint(self: *const Ext2Telemetry) []const u8 {
        return self.mountpoint_buf[0..self.mountpoint_len];
    }
};

inline fn modeType(mode: u32) u32 {
    return mode & vfs.S_IFMT;
}

inline fn isDirMode(mode: u32) bool {
    return modeType(mode) == vfs.S_IFDIR;
}

inline fn isSymlinkMode(mode: u32) bool {
    return modeType(mode) == vfs.S_IFLNK;
}

fn modeToDirFileType(mode: u32) u8 {
    return switch (mode & vfs.S_IFMT) {
        vfs.S_IFREG => EXT2_FT_REG_FILE,
        vfs.S_IFDIR => EXT2_FT_DIR,
        vfs.S_IFCHR => EXT2_FT_CHRDEV,
        vfs.S_IFBLK => EXT2_FT_BLKDEV,
        vfs.S_IFIFO => EXT2_FT_FIFO,
        vfs.S_IFSOCK => EXT2_FT_SOCK,
        vfs.S_IFLNK => EXT2_FT_SYMLINK,
        else => EXT2_FT_UNKNOWN,
    };
}

fn dirFileTypeToDtype(ft: u8, fallback_mode: u32) u8 {
    return switch (ft) {
        EXT2_FT_REG_FILE => vfs.DT_REG,
        EXT2_FT_DIR => vfs.DT_DIR,
        EXT2_FT_CHRDEV => vfs.DT_CHR,
        EXT2_FT_BLKDEV => vfs.DT_BLK,
        EXT2_FT_FIFO => vfs.DT_FIFO,
        EXT2_FT_SOCK => vfs.DT_SOCK,
        EXT2_FT_SYMLINK => vfs.DT_LNK,
        else => vfs.modeToDtype(fallback_mode),
    };
}

fn readDirHdr(block: []const u8, off: usize) Ext2DirEntryHeader {
    var hdr: Ext2DirEntryHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr), block[off .. off + 8]);
    return hdr;
}

fn writeDirHdr(block: []u8, off: usize, hdr: Ext2DirEntryHeader) void {
    @memcpy(block[off .. off + 8], std.mem.asBytes(&hdr));
}

fn readU32Le(block: []const u8, idx: usize) u32 {
    return std.mem.readInt(u32, block[idx * 4 ..][0..4], .little);
}

fn writeU32Le(block: []u8, idx: usize, val: u32) void {
    std.mem.writeInt(u32, block[idx * 4 ..][0..4], val, .little);
}

pub const Ext2Fs = struct {
    allocator: std.mem.Allocator,
    cache: blk_cache.BlockCache,
    sb: Ext2Superblock,
    groups: []Ext2GroupDesc,
    block_size: usize,
    inode_size: usize,
    first_ino: u32,
    sectors_per_block: u32,
    open_inodes: std.ArrayListUnmanaged(OpenInodeRef) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        dev: blk_cache.BlockDevice,
        cache_slots: usize,
    ) Errno!Ext2Fs {
        const cap = dev.capacityBytes(dev.ctx);
        if (cap < 4096) return Errno.EINVAL;

        var raw_sb: [1024]u8 = undefined;
        if (!dev.readBlocks(dev.ctx, 2, &raw_sb)) return Errno.EIO;

        var sb: Ext2Superblock = undefined;
        @memcpy(std.mem.asBytes(&sb), &raw_sb);

        if (sb.s_magic != EXT2_SUPER_MAGIC) return Errno.EINVAL;
        if (sb.s_log_block_size > 2) return Errno.EINVAL;
        const block_size: usize = @as(usize, 1024) << @intCast(sb.s_log_block_size);
        if (sb.s_blocks_per_group == 0 or sb.s_inodes_per_group == 0) return Errno.EINVAL;
        if (sb.s_blocks_count <= sb.s_first_data_block) return Errno.EINVAL;
        if (@as(u64, sb.s_blocks_count) * @as(u64, block_size) > cap) return Errno.EINVAL;
        if ((sb.s_feature_incompat & ~EXT2_FEATURE_INCOMPAT_FILETYPE) != 0) return Errno.EINVAL;

        const inode_size: usize = if (sb.s_rev_level == 0) 128 else sb.s_inode_size;
        if (inode_size < 128 or inode_size > block_size or !std.math.isPowerOfTwo(inode_size)) {
            return Errno.EINVAL;
        }
        const first_ino: u32 = if (sb.s_rev_level == 0) EXT2_GOOD_OLD_FIRST_INO else @max(sb.s_first_ino, 2);

        const data_blocks = sb.s_blocks_count - sb.s_first_data_block;
        const groups_count: usize = @intCast((data_blocks + sb.s_blocks_per_group - 1) / sb.s_blocks_per_group);
        const inode_groups: usize = @intCast((sb.s_inodes_count + sb.s_inodes_per_group - 1) / sb.s_inodes_per_group);
        if (groups_count == 0 or groups_count != inode_groups) return Errno.EINVAL;

        var cache = try blk_cache.BlockCache.init(allocator, dev, block_size, cache_slots);
        errdefer cache.deinit();

        const groups = allocator.alloc(Ext2GroupDesc, groups_count) catch return Errno.ENOMEM;
        errdefer allocator.free(groups);

        const bgdt_start: u64 = @as(u64, sb.s_first_data_block) + 1;
        const gd_total_bytes = groups_count * @sizeOf(Ext2GroupDesc);
        var copied: usize = 0;
        var blk_off: u64 = 0;
        while (copied < gd_total_bytes) : (blk_off += 1) {
            const c_entry = try cache.acquire(bgdt_start + blk_off);
            defer cache.release(c_entry);
            const chunk = @min(gd_total_bytes - copied, block_size);
            const dst_bytes = std.mem.sliceAsBytes(groups);
            @memcpy(dst_bytes[copied .. copied + chunk], c_entry.data[0..chunk]);
            copied += chunk;
        }

        sb.s_mnt_count +%= 1;

        return .{
            .allocator = allocator,
            .cache = cache,
            .sb = sb,
            .groups = groups,
            .block_size = block_size,
            .inode_size = inode_size,
            .first_ino = first_ino,
            .sectors_per_block = @intCast(block_size / 512),
            .open_inodes = .empty,
        };
    }

    pub fn deinit(self: *Ext2Fs) void {
        self.open_inodes.deinit(self.allocator);
        if (self.groups.len > 0) {
            self.allocator.free(self.groups);
            self.groups = &[_]Ext2GroupDesc{};
        }
        self.cache.deinit();
    }

    fn inodeDiskLocation(self: *const Ext2Fs, ino: u32) Errno!struct { block: u64, byte_off: usize } {
        if (ino == 0 or ino > self.sb.s_inodes_count) return Errno.ENOENT;
        const idx0 = ino - 1;
        const group: usize = @intCast(idx0 / self.sb.s_inodes_per_group);
        const local_idx: usize = @intCast(idx0 % self.sb.s_inodes_per_group);
        if (group >= self.groups.len) return Errno.EINVAL;
        const byte_in_table = local_idx * self.inode_size;
        const tbl_start: u64 = self.groups[group].bg_inode_table;
        return .{
            .block = tbl_start + @as(u64, @intCast(byte_in_table / self.block_size)),
            .byte_off = byte_in_table % self.block_size,
        };
    }

    pub fn readInode(self: *Ext2Fs, ino: u32) Errno!Ext2Inode {
        const loc = try self.inodeDiskLocation(ino);
        const blk = try self.cache.acquire(loc.block);
        defer self.cache.release(blk);

        var inode: Ext2Inode = undefined;
        @memcpy(std.mem.asBytes(&inode), blk.data[loc.byte_off .. loc.byte_off + @sizeOf(Ext2Inode)]);
        return inode;
    }

    pub fn writeInode(self: *Ext2Fs, ino: u32, inode: *const Ext2Inode) Errno!void {
        const loc = try self.inodeDiskLocation(ino);
        const blk = try self.cache.acquire(loc.block);
        defer self.cache.release(blk);

        @memcpy(blk.data[loc.byte_off .. loc.byte_off + @sizeOf(Ext2Inode)], std.mem.asBytes(inode));
        if (self.inode_size > @sizeOf(Ext2Inode)) {
            @memset(blk.data[loc.byte_off + @sizeOf(Ext2Inode) .. loc.byte_off + self.inode_size], 0);
        }
        self.cache.markDirty(blk);
    }

    fn allocBlock(self: *Ext2Fs, pref_group: usize) Errno!u32 {
        if (self.sb.s_free_blocks_count == 0) return Errno.ENOSPC;

        var g_offset: usize = 0;
        while (g_offset < self.groups.len) : (g_offset += 1) {
            const g = (pref_group + g_offset) % self.groups.len;
            if (self.groups[g].bg_free_blocks_count == 0) continue;

            const group_first = @as(u64, self.sb.s_first_data_block) +
                @as(u64, g) * @as(u64, self.sb.s_blocks_per_group);
            if (group_first >= self.sb.s_blocks_count) continue;
            const valid_bits: usize = @intCast(@min(
                @as(u64, self.sb.s_blocks_per_group),
                @as(u64, self.sb.s_blocks_count) - group_first,
            ));

            const bm_blk = try self.cache.acquire(self.groups[g].bg_block_bitmap);
            defer self.cache.release(bm_blk);

            var bit_idx: usize = 0;
            while (bit_idx < valid_bits) : (bit_idx += 1) {
                const byte_i = bit_idx / 8;
                const bit: u3 = @intCast(bit_idx % 8);
                const mask = @as(u8, 1) << bit;
                if ((bm_blk.data[byte_i] & mask) == 0) {
                    bm_blk.data[byte_i] |= mask;
                    self.cache.markDirty(bm_blk);
                    self.groups[g].bg_free_blocks_count -= 1;
                    self.sb.s_free_blocks_count -= 1;
                    return @intCast(group_first + bit_idx);
                }
            }
        }
        return Errno.ENOSPC;
    }

    fn freeBlock(self: *Ext2Fs, block_num: u32) Errno!void {
        if (block_num < self.sb.s_first_data_block or block_num >= self.sb.s_blocks_count) {
            return Errno.EINVAL;
        }
        const rel = block_num - self.sb.s_first_data_block;
        const g: usize = @intCast(rel / self.sb.s_blocks_per_group);
        const bit_idx: usize = @intCast(rel % self.sb.s_blocks_per_group);
        if (g >= self.groups.len) return Errno.EINVAL;

        const bm_blk = try self.cache.acquire(self.groups[g].bg_block_bitmap);
        defer self.cache.release(bm_blk);

        const byte_i = bit_idx / 8;
        const bit: u3 = @intCast(bit_idx % 8);
        const mask = @as(u8, 1) << bit;
        if ((bm_blk.data[byte_i] & mask) != 0) {
            bm_blk.data[byte_i] &= ~mask;
            self.cache.markDirty(bm_blk);
            self.groups[g].bg_free_blocks_count += 1;
            self.sb.s_free_blocks_count += 1;
        }
    }

    fn allocInode(self: *Ext2Fs, pref_group: usize, is_dir: bool) Errno!u32 {
        if (self.sb.s_free_inodes_count == 0) return Errno.ENOSPC;

        var g_offset: usize = 0;
        while (g_offset < self.groups.len) : (g_offset += 1) {
            const g = (pref_group + g_offset) % self.groups.len;
            if (self.groups[g].bg_free_inodes_count == 0) continue;

            const bm_blk = try self.cache.acquire(self.groups[g].bg_inode_bitmap);
            defer self.cache.release(bm_blk);

            const per_grp: usize = @intCast(self.sb.s_inodes_per_group);
            var bit_idx: usize = 0;
            while (bit_idx < per_grp) : (bit_idx += 1) {
                const candidate_ino: u32 = @intCast(1 + g * per_grp + bit_idx);
                if (candidate_ino > self.sb.s_inodes_count) break;
                if (candidate_ino < self.first_ino) continue;

                const byte_i = bit_idx / 8;
                const bit: u3 = @intCast(bit_idx % 8);
                const mask = @as(u8, 1) << bit;
                if ((bm_blk.data[byte_i] & mask) == 0) {
                    bm_blk.data[byte_i] |= mask;
                    self.cache.markDirty(bm_blk);
                    self.groups[g].bg_free_inodes_count -= 1;
                    self.sb.s_free_inodes_count -= 1;
                    if (is_dir) {
                        self.groups[g].bg_used_dirs_count += 1;
                    }
                    return candidate_ino;
                }
            }
        }
        return Errno.ENOSPC;
    }

    fn freeInode(self: *Ext2Fs, ino: u32, was_dir: bool) Errno!void {
        if (ino < self.first_ino or ino > self.sb.s_inodes_count) return Errno.EINVAL;
        const idx0 = ino - 1;
        const g: usize = @intCast(idx0 / self.sb.s_inodes_per_group);
        const bit_idx: usize = @intCast(idx0 % self.sb.s_inodes_per_group);
        if (g >= self.groups.len) return Errno.EINVAL;

        var dead: Ext2Inode = .{};
        dead.i_dtime = 1;
        try self.writeInode(ino, &dead);

        const bm_blk = try self.cache.acquire(self.groups[g].bg_inode_bitmap);
        defer self.cache.release(bm_blk);

        const byte_i = bit_idx / 8;
        const bit: u3 = @intCast(bit_idx % 8);
        const mask = @as(u8, 1) << bit;
        if ((bm_blk.data[byte_i] & mask) != 0) {
            bm_blk.data[byte_i] &= ~mask;
            self.cache.markDirty(bm_blk);
            self.groups[g].bg_free_inodes_count += 1;
            self.sb.s_free_inodes_count += 1;
            if (was_dir and self.groups[g].bg_used_dirs_count > 0) {
                self.groups[g].bg_used_dirs_count -= 1;
            }
        }
    }

    fn inodeGroup(self: *const Ext2Fs, ino: u32) usize {
        if (ino == 0) return 0;
        return @intCast((ino - 1) / self.sb.s_inodes_per_group);
    }

    fn ptrsPerBlock(self: *const Ext2Fs) usize {
        return self.block_size / 4;
    }

    fn getBlock(self: *Ext2Fs, inode: *const Ext2Inode, lbn: u64) Errno!u32 {
        const ptrs = self.ptrsPerBlock();
        if (lbn < EXT2_NDIR_BLOCKS) {
            return inode.i_block[@intCast(lbn)];
        }
        const rem1 = lbn - EXT2_NDIR_BLOCKS;
        if (rem1 < ptrs) {
            const ind = inode.i_block[EXT2_IND_BLOCK];
            if (ind == 0) return 0;
            const blk = try self.cache.acquire(ind);
            defer self.cache.release(blk);
            return readU32Le(&blk.data, @intCast(rem1));
        }
        const rem2 = rem1 - ptrs;
        if (rem2 < ptrs * ptrs) {
            const dind = inode.i_block[EXT2_DIND_BLOCK];
            if (dind == 0) return 0;
            const l1_idx: usize = @intCast(rem2 / ptrs);
            const l2_idx: usize = @intCast(rem2 % ptrs);
            const l1_blk_num = blk_num: {
                const d_blk = try self.cache.acquire(dind);
                defer self.cache.release(d_blk);
                break :blk_num readU32Le(&d_blk.data, l1_idx);
            };
            if (l1_blk_num == 0) return 0;
            const l1_blk = try self.cache.acquire(l1_blk_num);
            defer self.cache.release(l1_blk);
            return readU32Le(&l1_blk.data, l2_idx);
        }
        return Errno.ENOSPC;
    }

    fn getOrAllocBlock(self: *Ext2Fs, inode: *Ext2Inode, lbn: u64, pref_group: usize) Errno!u32 {
        const ptrs = self.ptrsPerBlock();
        if (lbn < EXT2_NDIR_BLOCKS) {
            const i: usize = @intCast(lbn);
            if (inode.i_block[i] == 0) {
                const nb = try self.allocBlock(pref_group);
                const zblk = self.cache.acquireZeroed(nb) catch |err| {
                    self.freeBlock(nb) catch {};
                    return err;
                };
                self.cache.release(zblk);
                inode.i_block[i] = nb;
                inode.i_blocks += self.sectors_per_block;
            }
            return inode.i_block[i];
        }

        const rem1 = lbn - EXT2_NDIR_BLOCKS;
        if (rem1 < ptrs) {
            if (inode.i_block[EXT2_IND_BLOCK] == 0) {
                const ib = try self.allocBlock(pref_group);
                const zblk = self.cache.acquireZeroed(ib) catch |err| {
                    self.freeBlock(ib) catch {};
                    return err;
                };
                self.cache.release(zblk);
                inode.i_block[EXT2_IND_BLOCK] = ib;
                inode.i_blocks += self.sectors_per_block;
            }
            const idx: usize = @intCast(rem1);
            var existing: u32 = 0;
            {
                const ind_blk = try self.cache.acquire(inode.i_block[EXT2_IND_BLOCK]);
                defer self.cache.release(ind_blk);
                existing = readU32Le(&ind_blk.data, idx);
            }
            if (existing != 0) return existing;

            const db = try self.allocBlock(pref_group);
            const zdata = self.cache.acquireZeroed(db) catch |err| {
                self.freeBlock(db) catch {};
                return err;
            };
            self.cache.release(zdata);

            const ind_blk = try self.cache.acquire(inode.i_block[EXT2_IND_BLOCK]);
            defer self.cache.release(ind_blk);
            writeU32Le(&ind_blk.data, idx, db);
            self.cache.markDirty(ind_blk);
            inode.i_blocks += self.sectors_per_block;
            return db;
        }

        const rem2 = rem1 - ptrs;
        if (rem2 < ptrs * ptrs) {
            if (inode.i_block[EXT2_DIND_BLOCK] == 0) {
                const dib = try self.allocBlock(pref_group);
                const zblk = self.cache.acquireZeroed(dib) catch |err| {
                    self.freeBlock(dib) catch {};
                    return err;
                };
                self.cache.release(zblk);
                inode.i_block[EXT2_DIND_BLOCK] = dib;
                inode.i_blocks += self.sectors_per_block;
            }
            const l1_idx: usize = @intCast(rem2 / ptrs);
            const l2_idx: usize = @intCast(rem2 % ptrs);

            var l1_num: u32 = 0;
            {
                const dind_blk = try self.cache.acquire(inode.i_block[EXT2_DIND_BLOCK]);
                defer self.cache.release(dind_blk);
                l1_num = readU32Le(&dind_blk.data, l1_idx);
            }
            if (l1_num == 0) {
                const new_l1 = try self.allocBlock(pref_group);
                const zl1 = self.cache.acquireZeroed(new_l1) catch |err| {
                    self.freeBlock(new_l1) catch {};
                    return err;
                };
                self.cache.release(zl1);

                const dind_blk = try self.cache.acquire(inode.i_block[EXT2_DIND_BLOCK]);
                defer self.cache.release(dind_blk);
                writeU32Le(&dind_blk.data, l1_idx, new_l1);
                self.cache.markDirty(dind_blk);
                inode.i_blocks += self.sectors_per_block;
                l1_num = new_l1;
            }

            var db: u32 = 0;
            {
                const l1_blk = try self.cache.acquire(l1_num);
                defer self.cache.release(l1_blk);
                db = readU32Le(&l1_blk.data, l2_idx);
            }
            if (db != 0) return db;

            const new_db = try self.allocBlock(pref_group);
            const zdata = self.cache.acquireZeroed(new_db) catch |err| {
                self.freeBlock(new_db) catch {};
                return err;
            };
            self.cache.release(zdata);

            const l1_blk = try self.cache.acquire(l1_num);
            defer self.cache.release(l1_blk);
            writeU32Le(&l1_blk.data, l2_idx, new_db);
            self.cache.markDirty(l1_blk);
            inode.i_blocks += self.sectors_per_block;
            return new_db;
        }
        return Errno.ENOSPC;
    }

    fn freeSingleIndirectRange(self: *Ext2Fs, ind_blk_num: *u32, start_idx: usize, inode: *Ext2Inode) Errno!void {
        if (ind_blk_num.* == 0) return;
        const ptrs = self.ptrsPerBlock();
        var i: usize = start_idx;
        while (i < ptrs) : (i += 1) {
            const db = blk: {
                const b = try self.cache.acquire(ind_blk_num.*);
                defer self.cache.release(b);
                const val = readU32Le(&b.data, i);
                if (val != 0) {
                    writeU32Le(&b.data, i, 0);
                    self.cache.markDirty(b);
                }
                break :blk val;
            };
            if (db != 0) {
                try self.freeBlock(db);
                inode.i_blocks -|= self.sectors_per_block;
            }
        }

        const all_zero = blk: {
            const b = try self.cache.acquire(ind_blk_num.*);
            defer self.cache.release(b);
            var k: usize = 0;
            while (k < ptrs) : (k += 1) {
                if (readU32Le(&b.data, k) != 0) break :blk false;
            }
            break :blk true;
        };
        if (all_zero) {
            const old = ind_blk_num.*;
            ind_blk_num.* = 0;
            try self.freeBlock(old);
            inode.i_blocks -|= self.sectors_per_block;
        }
    }

    pub fn truncateInode(self: *Ext2Fs, ino: u32, new_size: usize) Errno!void {
        if (new_size > std.math.maxInt(u32)) return Errno.EINVAL;
        var inode = try self.readInode(ino);
        if (isDirMode(inode.i_mode)) return Errno.EISDIR;
        const old_size: usize = inode.i_size;
        if (new_size == old_size) return;

        if (new_size > old_size) {
            inode.i_size = @intCast(new_size);
            try self.writeInode(ino, &inode);
            return;
        }

        const keep_blocks: u64 = (@as(u64, new_size) + self.block_size - 1) / self.block_size;
        const tail_off = new_size % self.block_size;
        if (tail_off != 0 and keep_blocks > 0) {
            const last_phys = try self.getBlock(&inode, keep_blocks - 1);
            if (last_phys != 0) {
                const b = try self.cache.acquire(last_phys);
                defer self.cache.release(b);
                @memset(b.data[tail_off..self.block_size], 0);
                self.cache.markDirty(b);
            }
        }

        const ptrs = self.ptrsPerBlock();
        var i: usize = @intCast(@min(keep_blocks, EXT2_NDIR_BLOCKS));
        while (i < EXT2_NDIR_BLOCKS) : (i += 1) {
            if (inode.i_block[i] != 0) {
                const db = inode.i_block[i];
                inode.i_block[i] = 0;
                try self.freeBlock(db);
                inode.i_blocks -|= self.sectors_per_block;
            }
        }

        if (inode.i_block[EXT2_IND_BLOCK] != 0) {
            const start_ind: usize = if (keep_blocks <= EXT2_NDIR_BLOCKS) 0 else @intCast(@min(keep_blocks - EXT2_NDIR_BLOCKS, ptrs));
            try self.freeSingleIndirectRange(&inode.i_block[EXT2_IND_BLOCK], start_ind, &inode);
        }

        if (inode.i_block[EXT2_DIND_BLOCK] != 0) {
            const dind_start_lbn = EXT2_NDIR_BLOCKS + ptrs;
            const rem2: usize = if (keep_blocks <= dind_start_lbn) 0 else @intCast(@min(keep_blocks - dind_start_lbn, ptrs * ptrs));
            const first_l1 = rem2 / ptrs;
            const first_l2 = rem2 % ptrs;
            var l1_i: usize = first_l1;
            while (l1_i < ptrs) : (l1_i += 1) {
                var l1_blk_num = blk: {
                    const db = try self.cache.acquire(inode.i_block[EXT2_DIND_BLOCK]);
                    defer self.cache.release(db);
                    break :blk readU32Le(&db.data, l1_i);
                };
                if (l1_blk_num != 0) {
                    const start_l2 = if (l1_i == first_l1) first_l2 else 0;
                    const orig_l1 = l1_blk_num;
                    try self.freeSingleIndirectRange(&l1_blk_num, start_l2, &inode);
                    if (l1_blk_num == 0 and orig_l1 != 0) {
                        const db = try self.cache.acquire(inode.i_block[EXT2_DIND_BLOCK]);
                        defer self.cache.release(db);
                        writeU32Le(&db.data, l1_i, 0);
                        self.cache.markDirty(db);
                    }
                }
            }
            const dind_empty = blk: {
                const db = try self.cache.acquire(inode.i_block[EXT2_DIND_BLOCK]);
                defer self.cache.release(db);
                var k: usize = 0;
                while (k < ptrs) : (k += 1) {
                    if (readU32Le(&db.data, k) != 0) break :blk false;
                }
                break :blk true;
            };
            if (dind_empty) {
                const old_d = inode.i_block[EXT2_DIND_BLOCK];
                inode.i_block[EXT2_DIND_BLOCK] = 0;
                try self.freeBlock(old_d);
                inode.i_blocks -|= self.sectors_per_block;
            }
        }

        inode.i_size = @intCast(new_size);
        try self.writeInode(ino, &inode);
    }

    pub fn readInodeData(self: *Ext2Fs, ino: u32, offset: usize, dst: []u8) Errno!usize {
        const inode = try self.readInode(ino);
        if (isDirMode(inode.i_mode)) return Errno.EISDIR;
        const fsize: usize = inode.i_size;
        if (offset >= fsize or dst.len == 0) return 0;

        const to_read = @min(dst.len, fsize - offset);
        var done: usize = 0;
        while (done < to_read) {
            const cur = offset + done;
            const lbn: u64 = cur / self.block_size;
            const blk_off = cur % self.block_size;
            const chunk = @min(to_read - done, self.block_size - blk_off);

            const phys = try self.getBlock(&inode, lbn);
            if (phys == 0) {
                @memset(dst[done .. done + chunk], 0);
            } else {
                const b = try self.cache.acquire(phys);
                defer self.cache.release(b);
                @memcpy(dst[done .. done + chunk], b.data[blk_off .. blk_off + chunk]);
            }
            done += chunk;
        }
        return done;
    }

    pub fn writeInodeData(self: *Ext2Fs, ino: u32, offset: usize, src: []const u8) Errno!usize {
        var inode = try self.readInode(ino);
        if (isDirMode(inode.i_mode)) return Errno.EISDIR;
        if (src.len == 0) return 0;

        const end_pos = std.math.add(usize, offset, src.len) catch return Errno.ENOSPC;
        if (end_pos > std.math.maxInt(u32)) return Errno.ENOSPC;

        const pref_g = self.inodeGroup(ino);
        var done: usize = 0;
        while (done < src.len) {
            const cur = offset + done;
            const lbn: u64 = cur / self.block_size;
            const blk_off = cur % self.block_size;
            const chunk = @min(src.len - done, self.block_size - blk_off);

            const phys = try self.getOrAllocBlock(&inode, lbn, pref_g);
            const b = try self.cache.acquire(phys);
            defer self.cache.release(b);
            @memcpy(b.data[blk_off .. blk_off + chunk], src[done .. done + chunk]);
            self.cache.markDirty(b);
            done += chunk;
        }

        if (end_pos > inode.i_size) {
            inode.i_size = @intCast(end_pos);
        }
        try self.writeInode(ino, &inode);
        return done;
    }

    pub fn lookupInDir(self: *Ext2Fs, dir_ino: u32, target_name: []const u8) Errno!?u32 {
        const dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        const num_blocks = (@as(u64, dir_inode.i_size) + self.block_size - 1) / self.block_size;
        var lbn: u64 = 0;
        while (lbn < num_blocks) : (lbn += 1) {
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) continue;
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            var off: usize = 0;
            while (off + 8 <= self.block_size) {
                const hdr = readDirHdr(&blk.data, off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (8 + @as(usize, hdr.name_len) > hdr.rec_len) return Errno.EIO;
                if (hdr.inode != 0 and hdr.name_len > 0) {
                    const nm = blk.data[off + 8 .. off + 8 + hdr.name_len];
                    if (std.mem.eql(u8, nm, target_name)) {
                        return hdr.inode;
                    }
                }
                off += hdr.rec_len;
            }
        }
        return null;
    }

    fn setDirEntryInodeType(self: *Ext2Fs, dir_ino: u32, target_name: []const u8, new_ino: u32, new_ft: u8) Errno!void {
        const dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        const num_blocks = (@as(u64, dir_inode.i_size) + self.block_size - 1) / self.block_size;
        var lbn: u64 = 0;
        while (lbn < num_blocks) : (lbn += 1) {
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) continue;
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            var off: usize = 0;
            while (off + 8 <= self.block_size) {
                var hdr = readDirHdr(&blk.data, off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (hdr.inode != 0 and hdr.name_len > 0) {
                    const nm = blk.data[off + 8 .. off + 8 + hdr.name_len];
                    if (std.mem.eql(u8, nm, target_name)) {
                        hdr.inode = new_ino;
                        hdr.file_type = new_ft;
                        writeDirHdr(&blk.data, off, hdr);
                        self.cache.markDirty(blk);
                        return;
                    }
                }
                off += hdr.rec_len;
            }
        }
        return Errno.ENOENT;
    }

    fn addDirEntry(self: *Ext2Fs, dir_ino: u32, name: []const u8, child_ino: u32, file_type: u8) Errno!void {
        if (name.len == 0 or name.len > 255) return Errno.EINVAL;
        const need_len = std.mem.alignForward(usize, 8 + name.len, 4);

        var dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        const num_blocks = (@as(u64, dir_inode.i_size) + self.block_size - 1) / self.block_size;
        var lbn: u64 = 0;
        while (lbn < num_blocks) : (lbn += 1) {
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) continue;
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            var off: usize = 0;
            while (off + 8 <= self.block_size) {
                var hdr = readDirHdr(&blk.data, off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (hdr.inode == 0) {
                    if (hdr.rec_len >= need_len) {
                        const new_hdr = Ext2DirEntryHeader{
                            .inode = child_ino,
                            .rec_len = hdr.rec_len,
                            .name_len = @intCast(name.len),
                            .file_type = file_type,
                        };
                        writeDirHdr(&blk.data, off, new_hdr);
                        @memcpy(blk.data[off + 8 .. off + 8 + name.len], name);
                        self.cache.markDirty(blk);
                        return;
                    }
                } else {
                    const actual_len = std.mem.alignForward(usize, 8 + hdr.name_len, 4);
                    if (hdr.rec_len >= actual_len + need_len) {
                        const rem_len: u16 = @intCast(hdr.rec_len - actual_len);
                        hdr.rec_len = @intCast(actual_len);
                        writeDirHdr(&blk.data, off, hdr);

                        const next_off = off + actual_len;
                        const new_hdr = Ext2DirEntryHeader{
                            .inode = child_ino,
                            .rec_len = rem_len,
                            .name_len = @intCast(name.len),
                            .file_type = file_type,
                        };
                        writeDirHdr(&blk.data, next_off, new_hdr);
                        @memcpy(blk.data[next_off + 8 .. next_off + 8 + name.len], name);
                        self.cache.markDirty(blk);
                        return;
                    }
                }
                off += hdr.rec_len;
            }
        }

        const new_lbn = num_blocks;
        const nb = try self.getOrAllocBlock(&dir_inode, new_lbn, self.inodeGroup(dir_ino));
        {
            const blk = try self.cache.acquireZeroed(nb);
            defer self.cache.release(blk);
            const hdr = Ext2DirEntryHeader{
                .inode = child_ino,
                .rec_len = @intCast(self.block_size),
                .name_len = @intCast(name.len),
                .file_type = file_type,
            };
            writeDirHdr(&blk.data, 0, hdr);
            @memcpy(blk.data[8 .. 8 + name.len], name);
            self.cache.markDirty(blk);
        }
        dir_inode.i_size = @intCast((new_lbn + 1) * self.block_size);
        try self.writeInode(dir_ino, &dir_inode);
    }

    fn removeDirEntry(self: *Ext2Fs, dir_ino: u32, name: []const u8) Errno!u32 {
        const dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        const num_blocks = (@as(u64, dir_inode.i_size) + self.block_size - 1) / self.block_size;
        var lbn: u64 = 0;
        while (lbn < num_blocks) : (lbn += 1) {
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) continue;
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            var off: usize = 0;
            var prev_off: ?usize = null;
            while (off + 8 <= self.block_size) {
                var hdr = readDirHdr(&blk.data, off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (hdr.inode != 0 and hdr.name_len > 0) {
                    const nm = blk.data[off + 8 .. off + 8 + hdr.name_len];
                    if (std.mem.eql(u8, nm, name)) {
                        const removed_ino = hdr.inode;
                        if (prev_off) |poff| {
                            var prev_hdr = readDirHdr(&blk.data, poff);
                            prev_hdr.rec_len += hdr.rec_len;
                            writeDirHdr(&blk.data, poff, prev_hdr);
                            @memset(blk.data[off .. off + hdr.rec_len], 0);
                        } else {
                            hdr.inode = 0;
                            hdr.name_len = 0;
                            hdr.file_type = 0;
                            writeDirHdr(&blk.data, off, hdr);
                        }
                        self.cache.markDirty(blk);
                        return removed_ino;
                    }
                }
                prev_off = off;
                off += hdr.rec_len;
            }
        }
        return Errno.ENOENT;
    }

    fn isDirEmpty(self: *Ext2Fs, dir_ino: u32) Errno!bool {
        const dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        const num_blocks = (@as(u64, dir_inode.i_size) + self.block_size - 1) / self.block_size;
        var lbn: u64 = 0;
        while (lbn < num_blocks) : (lbn += 1) {
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) continue;
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            var off: usize = 0;
            while (off + 8 <= self.block_size) {
                const hdr = readDirHdr(&blk.data, off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (hdr.inode != 0 and hdr.name_len > 0) {
                    const nm = blk.data[off + 8 .. off + 8 + hdr.name_len];
                    if (!std.mem.eql(u8, nm, ".") and !std.mem.eql(u8, nm, "..")) {
                        return false;
                    }
                }
                off += hdr.rec_len;
            }
        }
        return true;
    }

    fn readlinkInodeInternal(self: *Ext2Fs, inode: *const Ext2Inode, out: []u8) Errno!usize {
        if (!isSymlinkMode(inode.i_mode)) return Errno.EINVAL;
        const sz: usize = inode.i_size;
        const copy_len = @min(sz, out.len);
        if (sz <= 60 and inode.i_blocks == 0) {
            const raw = std.mem.asBytes(&inode.i_block);
            @memcpy(out[0..copy_len], raw[0..copy_len]);
            return copy_len;
        }
        var done: usize = 0;
        while (done < copy_len) {
            const lbn: u64 = done / self.block_size;
            const boff = done % self.block_size;
            const chunk = @min(copy_len - done, self.block_size - boff);
            const phys = try self.getBlock(inode, lbn);
            if (phys == 0) {
                @memset(out[done .. done + chunk], 0);
            } else {
                const blk = try self.cache.acquire(phys);
                defer self.cache.release(blk);
                @memcpy(out[done .. done + chunk], blk.data[boff .. boff + chunk]);
            }
            done += chunk;
        }
        return done;
    }

    pub fn readlinkInode(self: *Ext2Fs, ino: u32, dst: []u8) Errno!usize {
        const inode = try self.readInode(ino);
        return self.readlinkInodeInternal(&inode, dst);
    }

    pub fn resolvePathFrom(self: *Ext2Fs, start_ino: u32, raw_path: []const u8, follow_final: bool) Errno!u32 {
        var path_buf: [MAX_PATH_BUF]u8 = undefined;
        var next_buf: [MAX_PATH_BUF]u8 = undefined;
        var link_buf: [MAX_PATH_BUF]u8 = undefined;

        if (raw_path.len > path_buf.len) return Errno.ENAMETOOLONG;
        @memcpy(path_buf[0..raw_path.len], raw_path);
        var path_len: usize = raw_path.len;

        var cur_ino: u32 = if (raw_path.len > 0 and raw_path[0] == '/') EXT2_ROOT_INO else start_ino;
        var sym_depth: usize = 0;
        var pos: usize = 0;

        while (true) {
            while (pos < path_len and path_buf[pos] == '/') : (pos += 1) {}
            if (pos >= path_len) return cur_ino;

            const seg_start = pos;
            while (pos < path_len and path_buf[pos] != '/') : (pos += 1) {}
            const seg = path_buf[seg_start..pos];

            var look_rest = pos;
            while (look_rest < path_len and path_buf[look_rest] == '/') : (look_rest += 1) {}
            const has_more = look_rest < path_len;

            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) {
                if (cur_ino != EXT2_ROOT_INO) {
                    cur_ino = (try self.lookupInDir(cur_ino, "..")) orelse EXT2_ROOT_INO;
                }
                continue;
            }

            const child_ino = (try self.lookupInDir(cur_ino, seg)) orelse return Errno.ENOENT;
            const child_inode = try self.readInode(child_ino);
            if (isSymlinkMode(child_inode.i_mode) and (has_more or follow_final)) {
                if (sym_depth >= MAX_SYMLINK_DEPTH) return Errno.ELOOP;
                sym_depth += 1;

                const tlen = try self.readlinkInodeInternal(&child_inode, &link_buf);
                if (tlen == 0) return Errno.ENOENT;

                const rem_slice = path_buf[look_rest..path_len];
                var npos: usize = 0;
                if (tlen > next_buf.len) return Errno.ENAMETOOLONG;
                @memcpy(next_buf[0..tlen], link_buf[0..tlen]);
                npos = tlen;
                if (rem_slice.len > 0) {
                    if (npos > 0 and next_buf[npos - 1] != '/') {
                        if (npos + 1 > next_buf.len) return Errno.ENAMETOOLONG;
                        next_buf[npos] = '/';
                        npos += 1;
                    }
                    if (npos + rem_slice.len > next_buf.len) return Errno.ENAMETOOLONG;
                    @memcpy(next_buf[npos .. npos + rem_slice.len], rem_slice);
                    npos += rem_slice.len;
                }

                @memcpy(path_buf[0..npos], next_buf[0..npos]);
                path_len = npos;
                pos = 0;
                if (link_buf[0] == '/') {
                    cur_ino = EXT2_ROOT_INO;
                }
                continue;
            }

            if (has_more and !isDirMode(child_inode.i_mode)) {
                return Errno.ENOTDIR;
            }
            cur_ino = child_ino;
        }
    }

    pub const ParentTarget = struct {
        parent_ino: u32,
        leaf_len: usize,
        leaf_buf: [256]u8 = @splat(0),

        pub fn leaf(self: *const ParentTarget) []const u8 {
            return self.leaf_buf[0..self.leaf_len];
        }
    };

    pub fn resolveParentFrom(self: *Ext2Fs, start_ino: u32, raw_path: []const u8) Errno!ParentTarget {
        var trimmed = raw_path;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/")) return Errno.EBUSY;

        const base_start = if (trimmed[0] == '/') EXT2_ROOT_INO else start_ino;
        var parent_ino: u32 = base_start;
        var leaf_slice: []const u8 = trimmed;
        if (std.mem.findScalarLast(u8, trimmed, '/')) |slash| {
            const parent_part = if (slash == 0) "/" else trimmed[0..slash];
            leaf_slice = trimmed[slash + 1 ..];
            parent_ino = try self.resolvePathFrom(base_start, parent_part, true);
        }

        const p_inode = try self.readInode(parent_ino);
        if (!isDirMode(p_inode.i_mode)) return Errno.ENOTDIR;
        if (leaf_slice.len == 0 or leaf_slice.len > 255) return Errno.EINVAL;
        if (std.mem.eql(u8, leaf_slice, ".") or std.mem.eql(u8, leaf_slice, "..")) return Errno.EINVAL;

        var res = ParentTarget{
            .parent_ino = parent_ino,
            .leaf_len = leaf_slice.len,
        };
        @memcpy(res.leaf_buf[0..leaf_slice.len], leaf_slice);
        return res;
    }

    pub fn createFileFrom(self: *Ext2Fs, start_ino: u32, rel_path: []const u8, mode: u32) Errno!u32 {
        const pt = try self.resolveParentFrom(start_ino, rel_path);
        if (try self.lookupInDir(pt.parent_ino, pt.leaf()) != null) {
            return Errno.EEXIST;
        }
        const ino = try self.allocInode(self.inodeGroup(pt.parent_ino), false);
        errdefer self.freeInode(ino, false) catch {};

        var new_inode = Ext2Inode{
            .i_mode = @truncate(vfs.S_IFREG | (mode & 0o777)),
            .i_links_count = 1,
            .i_dtime = 0,
        };
        try self.writeInode(ino, &new_inode);
        try self.addDirEntry(pt.parent_ino, pt.leaf(), ino, EXT2_FT_REG_FILE);
        return ino;
    }

    pub fn mkdirFrom(self: *Ext2Fs, start_ino: u32, rel_path: []const u8, mode: u32) Errno!u32 {
        const pt = try self.resolveParentFrom(start_ino, rel_path);
        if (try self.lookupInDir(pt.parent_ino, pt.leaf()) != null) {
            return Errno.EEXIST;
        }

        const g = self.inodeGroup(pt.parent_ino);
        const ino = try self.allocInode(g, true);
        errdefer self.freeInode(ino, true) catch {};

        const dir_blk = try self.allocBlock(g);
        errdefer self.freeBlock(dir_blk) catch {};

        {
            const blk = try self.cache.acquireZeroed(dir_blk);
            defer self.cache.release(blk);

            const dot = Ext2DirEntryHeader{
                .inode = ino,
                .rec_len = 12,
                .name_len = 1,
                .file_type = EXT2_FT_DIR,
            };
            writeDirHdr(&blk.data, 0, dot);
            blk.data[8] = '.';

            const dotdot = Ext2DirEntryHeader{
                .inode = pt.parent_ino,
                .rec_len = @intCast(self.block_size - 12),
                .name_len = 2,
                .file_type = EXT2_FT_DIR,
            };
            writeDirHdr(&blk.data, 12, dotdot);
            blk.data[20] = '.';
            blk.data[21] = '.';
            self.cache.markDirty(blk);
        }

        var dir_inode = Ext2Inode{
            .i_mode = @truncate(vfs.S_IFDIR | (mode & 0o777)),
            .i_size = @intCast(self.block_size),
            .i_links_count = 2,
            .i_blocks = self.sectors_per_block,
            .i_dtime = 0,
        };
        dir_inode.i_block[0] = dir_blk;
        try self.writeInode(ino, &dir_inode);

        try self.addDirEntry(pt.parent_ino, pt.leaf(), ino, EXT2_FT_DIR);

        var parent_inode = try self.readInode(pt.parent_ino);
        parent_inode.i_links_count += 1;
        try self.writeInode(pt.parent_ino, &parent_inode);
        return ino;
    }

    pub fn openInode(self: *Ext2Fs, ino: u32) void {
        for (self.open_inodes.items) |*item| {
            if (item.ino == ino) {
                item.count += 1;
                return;
            }
        }
        self.open_inodes.append(self.allocator, .{ .ino = ino, .count = 1 }) catch {};
    }

    pub fn closeInode(self: *Ext2Fs, ino: u32) void {
        var idx: usize = 0;
        var should_reclaim = false;
        while (idx < self.open_inodes.items.len) : (idx += 1) {
            if (self.open_inodes.items[idx].ino == ino) {
                if (self.open_inodes.items[idx].count > 1) {
                    self.open_inodes.items[idx].count -= 1;
                } else {
                    _ = self.open_inodes.swapRemove(idx);
                    should_reclaim = true;
                }
                break;
            }
        }
        if (should_reclaim) {
            const inode = self.readInode(ino) catch return;
            if (inode.i_links_count == 0 and !isDirMode(inode.i_mode)) {
                self.reclaimUnlinkedInode(ino, false) catch {};
            }
        }
    }

    fn isInodeOpen(self: *const Ext2Fs, ino: u32) bool {
        for (self.open_inodes.items) |item| {
            if (item.ino == ino and item.count > 0) return true;
        }
        return false;
    }

    pub fn openTotal(self: *const Ext2Fs) usize {
        var total: usize = 0;
        for (self.open_inodes.items) |item| {
            total += item.count;
        }
        return total;
    }

    fn reclaimUnlinkedInode(self: *Ext2Fs, ino: u32, is_dir: bool) Errno!void {
        var inode = try self.readInode(ino);
        if (is_dir) {
            const num_blocks = (@as(u64, inode.i_size) + self.block_size - 1) / self.block_size;
            var lbn: u64 = 0;
            while (lbn < num_blocks) : (lbn += 1) {
                const db = try self.getBlock(&inode, lbn);
                if (db != 0) try self.freeBlock(db);
            }
            if (inode.i_block[EXT2_IND_BLOCK] != 0) {
                try self.freeBlock(inode.i_block[EXT2_IND_BLOCK]);
            }
            if (inode.i_block[EXT2_DIND_BLOCK] != 0) {
                const d_num = inode.i_block[EXT2_DIND_BLOCK];
                const ptrs = self.ptrsPerBlock();
                var k: usize = 0;
                while (k < ptrs) : (k += 1) {
                    const l1_b = blk: {
                        const db = try self.cache.acquire(d_num);
                        defer self.cache.release(db);
                        break :blk readU32Le(&db.data, k);
                    };
                    if (l1_b != 0) try self.freeBlock(l1_b);
                }
                try self.freeBlock(d_num);
            }
        } else if (inode.i_blocks > 0) {
            if (inode.i_size > 0) {
                try self.truncateInode(ino, 0);
            } else {
                inode.i_mode = @truncate(vfs.S_IFREG);
                try self.writeInode(ino, &inode);
                try self.freeSingleIndirectRange(&inode.i_block[EXT2_IND_BLOCK], 0, &inode);
            }
        }
        try self.freeInode(ino, is_dir);
    }

    pub fn unlinkFrom(self: *Ext2Fs, start_ino: u32, rel_path: []const u8) Errno!void {
        const pt = try self.resolveParentFrom(start_ino, rel_path);
        const child_ino = (try self.lookupInDir(pt.parent_ino, pt.leaf())) orelse return Errno.ENOENT;
        var child_inode = try self.readInode(child_ino);
        if (isDirMode(child_inode.i_mode)) return Errno.EISDIR;

        _ = try self.removeDirEntry(pt.parent_ino, pt.leaf());
        if (child_inode.i_links_count > 0) {
            child_inode.i_links_count -= 1;
        }
        try self.writeInode(child_ino, &child_inode);

        if (child_inode.i_links_count == 0 and !self.isInodeOpen(child_ino)) {
            try self.reclaimUnlinkedInode(child_ino, false);
        }
    }

    pub fn rmdirFrom(self: *Ext2Fs, start_ino: u32, rel_path: []const u8) Errno!void {
        const pt = try self.resolveParentFrom(start_ino, rel_path);
        const child_ino = (try self.lookupInDir(pt.parent_ino, pt.leaf())) orelse return Errno.ENOENT;
        if (child_ino == EXT2_ROOT_INO) return Errno.EBUSY;

        var child_inode = try self.readInode(child_ino);
        if (!isDirMode(child_inode.i_mode)) return Errno.ENOTDIR;
        if (!try self.isDirEmpty(child_ino)) return Errno.ENOTEMPTY;

        _ = try self.removeDirEntry(pt.parent_ino, pt.leaf());
        child_inode.i_links_count = 0;
        try self.writeInode(child_ino, &child_inode);

        var parent_inode = try self.readInode(pt.parent_ino);
        if (parent_inode.i_links_count > 0) {
            parent_inode.i_links_count -= 1;
        }
        try self.writeInode(pt.parent_ino, &parent_inode);

        try self.reclaimUnlinkedInode(child_ino, true);
    }

    pub fn symlinkFrom(self: *Ext2Fs, start_ino: u32, target: []const u8, link_rel: []const u8) Errno!u32 {
        if (target.len == 0 or target.len > std.math.maxInt(u32)) return Errno.EINVAL;
        const pt = try self.resolveParentFrom(start_ino, link_rel);
        if (try self.lookupInDir(pt.parent_ino, pt.leaf()) != null) {
            return Errno.EEXIST;
        }

        const g = self.inodeGroup(pt.parent_ino);
        const ino = try self.allocInode(g, false);
        errdefer self.freeInode(ino, false) catch {};

        var sym_inode = Ext2Inode{
            .i_mode = @truncate(vfs.S_IFLNK | 0o777),
            .i_size = @intCast(target.len),
            .i_links_count = 1,
            .i_blocks = 0,
            .i_dtime = 0,
        };
        if (target.len <= 60) {
            const raw = std.mem.asBytes(&sym_inode.i_block);
            @memcpy(raw[0..target.len], target);
            try self.writeInode(ino, &sym_inode);
        } else {
            try self.writeInode(ino, &sym_inode);
            _ = try self.writeInodeData(ino, 0, target);
        }

        try self.addDirEntry(pt.parent_ino, pt.leaf(), ino, EXT2_FT_SYMLINK);
        return ino;
    }

    fn isAncestorOf(self: *Ext2Fs, ancestor_ino: u32, node_ino: u32) Errno!bool {
        var cur = node_ino;
        var steps: usize = 0;
        while (steps < 256) : (steps += 1) {
            if (cur == ancestor_ino) return true;
            if (cur == EXT2_ROOT_INO or cur == 0) return false;
            cur = (try self.lookupInDir(cur, "..")) orelse return false;
        }
        return false;
    }

    pub fn renameFrom(
        self: *Ext2Fs,
        old_start: u32,
        old_rel: []const u8,
        new_start: u32,
        new_rel: []const u8,
        flags: u32,
    ) Errno!void {
        if ((flags & ~linux.RENAME_NOREPLACE) != 0) return Errno.EINVAL;

        const old_pt = try self.resolveParentFrom(old_start, old_rel);
        const new_pt = try self.resolveParentFrom(new_start, new_rel);

        const old_ino = (try self.lookupInDir(old_pt.parent_ino, old_pt.leaf())) orelse return Errno.ENOENT;
        const new_ino_opt = try self.lookupInDir(new_pt.parent_ino, new_pt.leaf());
        if (new_ino_opt) |new_ino| {
            if ((flags & linux.RENAME_NOREPLACE) != 0) return Errno.EEXIST;
            if (new_ino == old_ino) return;
        }

        const old_inode = try self.readInode(old_ino);
        const old_is_dir = isDirMode(old_inode.i_mode);
        if (old_is_dir) {
            if (old_ino == EXT2_ROOT_INO) return Errno.EBUSY;
            if (try self.isAncestorOf(old_ino, new_pt.parent_ino)) return Errno.EINVAL;
        }

        var old_dst_is_dir = false;
        if (new_ino_opt) |new_ino| {
            const new_inode = try self.readInode(new_ino);
            old_dst_is_dir = isDirMode(new_inode.i_mode);
            if (old_is_dir and !old_dst_is_dir) return Errno.ENOTDIR;
            if (!old_is_dir and old_dst_is_dir) return Errno.EISDIR;
            if (old_dst_is_dir and !(try self.isDirEmpty(new_ino))) return Errno.ENOTEMPTY;
        }

        const ft = modeToDirFileType(old_inode.i_mode);
        if (new_ino_opt != null) {
            try self.setDirEntryInodeType(new_pt.parent_ino, new_pt.leaf(), old_ino, ft);
        } else {
            try self.addDirEntry(new_pt.parent_ino, new_pt.leaf(), old_ino, ft);
        }

        _ = try self.removeDirEntry(old_pt.parent_ino, old_pt.leaf());

        if (old_is_dir and old_pt.parent_ino != new_pt.parent_ino) {
            try self.setDirEntryInodeType(old_ino, "..", new_pt.parent_ino, EXT2_FT_DIR);
            var old_p = try self.readInode(old_pt.parent_ino);
            if (old_p.i_links_count > 0) old_p.i_links_count -= 1;
            try self.writeInode(old_pt.parent_ino, &old_p);

            var new_p = try self.readInode(new_pt.parent_ino);
            new_p.i_links_count += 1;
            try self.writeInode(new_pt.parent_ino, &new_p);
        }

        if (new_ino_opt) |victim_ino| {
            var victim_inode = try self.readInode(victim_ino);
            if (old_dst_is_dir) {
                victim_inode.i_links_count = 0;
                try self.writeInode(victim_ino, &victim_inode);
                var new_p = try self.readInode(new_pt.parent_ino);
                if (new_p.i_links_count > 0) new_p.i_links_count -= 1;
                try self.writeInode(new_pt.parent_ino, &new_p);
                try self.reclaimUnlinkedInode(victim_ino, true);
            } else {
                if (victim_inode.i_links_count > 0) victim_inode.i_links_count -= 1;
                try self.writeInode(victim_ino, &victim_inode);
                if (victim_inode.i_links_count == 0 and !self.isInodeOpen(victim_ino)) {
                    try self.reclaimUnlinkedInode(victim_ino, false);
                }
            }
        }
    }

    pub fn statInode(self: *Ext2Fs, ino: u32, out: *linux.LinuxStat) Errno!void {
        const inode = try self.readInode(ino);
        out.* = .{
            .st_dev = 2,
            .st_ino = ino,
            .st_nlink = inode.i_links_count,
            .st_mode = inode.i_mode,
            .st_uid = inode.i_uid,
            .st_gid = inode.i_gid,
            .__pad0 = 0,
            .st_rdev = 0,
            .st_size = inode.i_size,
            .st_blksize = @intCast(self.block_size),
            .st_blocks = inode.i_blocks,
            .st_atime = inode.i_atime,
            .st_atime_nsec = 0,
            .st_mtime = inode.i_mtime,
            .st_mtime_nsec = 0,
            .st_ctime = inode.i_ctime,
            .st_ctime_nsec = 0,
            .__unused = @splat(0),
        };
    }

    pub fn readDir64(self: *Ext2Fs, dir_ino: u32, cursor_inout: *usize, out: []u8) Errno!usize {
        const dir_inode = try self.readInode(dir_ino);
        if (!isDirMode(dir_inode.i_mode)) return Errno.ENOTDIR;

        var cur = cursor_inout.*;
        const total_size: usize = dir_inode.i_size;
        var written: usize = 0;

        while (cur < total_size) {
            const lbn: u64 = cur / self.block_size;
            const phys = try self.getBlock(&dir_inode, lbn);
            if (phys == 0) {
                cur = (lbn + 1) * self.block_size;
                continue;
            }
            const blk = try self.cache.acquire(phys);
            defer self.cache.release(blk);

            while (cur < total_size) {
                const cur_blk_off = cur % self.block_size;
                if (cur_blk_off + 8 > self.block_size) {
                    cur = (lbn + 1) * self.block_size;
                    break;
                }
                const hdr = readDirHdr(&blk.data, cur_blk_off);
                if (hdr.rec_len < 8 or (hdr.rec_len & 3) != 0 or cur_blk_off + hdr.rec_len > self.block_size) {
                    return Errno.EIO;
                }
                if (8 + @as(usize, hdr.name_len) > hdr.rec_len) return Errno.EIO;

                if (hdr.inode != 0 and hdr.name_len > 0) {
                    const nm = blk.data[cur_blk_off + 8 .. cur_blk_off + 8 + hdr.name_len];
                    const reclen = std.mem.alignForward(usize, 19 + nm.len + 1, 8);
                    if (written + reclen > out.len) {
                        if (written == 0) return Errno.EINVAL;
                        cursor_inout.* = cur;
                        return written;
                    }
                    const next_pos = cur + hdr.rec_len;
                    const d_type = dirFileTypeToDtype(hdr.file_type, 0);
                    const rec_ptr = out.ptr + written;
                    std.mem.writeInt(u64, rec_ptr[0..8], hdr.inode, .little);
                    std.mem.writeInt(i64, rec_ptr[8..16], @as(i64, @intCast(next_pos)), .little);
                    std.mem.writeInt(u16, rec_ptr[16..18], @intCast(reclen), .little);
                    rec_ptr[18] = d_type;
                    @memcpy(rec_ptr[19 .. 19 + nm.len], nm);
                    @memset(rec_ptr[19 + nm.len .. reclen], 0);
                    written += reclen;
                }
                cur += hdr.rec_len;
                if ((cur % self.block_size) == 0) break;
            }
        }

        cursor_inout.* = cur;
        return written;
    }

    pub fn sync(self: *Ext2Fs) Errno!void {
        self.sb.s_state = EXT2_VALID_FS;

        const sb_block: u64 = self.sb.s_first_data_block;
        const sb_off: usize = if (self.block_size == 1024) 0 else 1024;
        {
            const b = try self.cache.acquire(sb_block);
            defer self.cache.release(b);
            @memcpy(b.data[sb_off .. sb_off + 1024], std.mem.asBytes(&self.sb));
            self.cache.markDirty(b);
        }

        const bgdt_start: u64 = @as(u64, self.sb.s_first_data_block) + 1;
        const gd_bytes = std.mem.sliceAsBytes(self.groups);
        var copied: usize = 0;
        var blk_off: u64 = 0;
        while (copied < gd_bytes.len) : (blk_off += 1) {
            const b = try self.cache.acquire(bgdt_start + blk_off);
            defer self.cache.release(b);
            const chunk = @min(gd_bytes.len - copied, self.block_size);
            @memcpy(b.data[0..chunk], gd_bytes[copied .. copied + chunk]);
            self.cache.markDirty(b);
            copied += chunk;
        }

        try self.cache.flushAll();
    }
};

// =============================================================================
// Kernel Mount Adapter, TicketSpinLock(.inode), VfsOps & FileOps
// =============================================================================

var ext2_lock: spinlock.TicketSpinLock = .init(.inode);
var active_fs: ?Ext2Fs = null;
var mounted_flag: std.atomic.Value(bool) = .init(false);
var mount_prefix_buf: [64]u8 = [_]u8{ 'm', 'n', 't' } ++ @as([61]u8, @splat(0));
var mount_prefix_len: usize = 3;

fn virtioReadBlocks(_: *anyopaque, sector_start: u64, dst: []u8) bool {
    return virtio_blk.readSectors(sector_start, dst);
}

fn virtioWriteBlocks(_: *anyopaque, sector_start: u64, src: []const u8) bool {
    return virtio_blk.writeSectors(sector_start, src);
}

fn virtioFlush(_: *anyopaque) bool {
    return virtio_blk.flush();
}

fn virtioCapacity(_: *anyopaque) u64 {
    return @intCast(virtio_blk.getCapacityBytes());
}

var kernel_blk_dummy: u8 = 0;
const KERNEL_BLK_DEV: blk_cache.BlockDevice = .{
    .ctx = @ptrCast(&kernel_blk_dummy),
    .readBlocks = virtioReadBlocks,
    .writeBlocks = virtioWriteBlocks,
    .flush = virtioFlush,
    .capacityBytes = virtioCapacity,
};

pub fn isMounted() bool {
    return mounted_flag.load(.acquire);
}

fn activeFsLocked() ?*Ext2Fs {
    return if (active_fs) |*fs| fs else null;
}

pub fn mountPrefix() []const u8 {
    return mount_prefix_buf[0..mount_prefix_len];
}

pub fn stripMountPrefix(norm_path: []const u8) ?[]const u8 {
    if (!isMounted()) return null;
    const pfx = mountPrefix();
    if (std.mem.eql(u8, norm_path, pfx)) return "";
    if (norm_path.len > pfx.len and norm_path[pfx.len] == '/' and std.mem.startsWith(u8, norm_path, pfx)) {
        return norm_path[pfx.len + 1 ..];
    }
    return null;
}

pub fn mountFromDisk(target_canonical: []const u8) Errno!void {
    if (!virtio_blk.isReady()) return Errno.ENODEV;
    const norm_target = vfs.normalizePath(target_canonical);
    if (norm_target.len == 0 or norm_target.len > mount_prefix_buf.len) return Errno.EINVAL;

    var mounted = false;
    {
        ext2_lock.acquire();
        defer ext2_lock.release();
        if (active_fs != null) return Errno.EBUSY;

        @memcpy(mount_prefix_buf[0..norm_target.len], norm_target);
        mount_prefix_len = norm_target.len;
        active_fs = try Ext2Fs.init(heap.allocator(), KERNEL_BLK_DEV, DEFAULT_CACHE_SLOTS);
        mounted_flag.store(true, .release);
        mounted = true;
    }

    if (mounted) {
        vfs.mountTable().mount(vfs.activeAllocator(), norm_target, "ext2", &EXT2_VFS_OPS, null) catch {};
    }
}

pub fn unmountDisk() Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();

    const fs = activeFsLocked() orelse return Errno.EINVAL;
    if (fs.openTotal() > 0) return Errno.EBUSY;
    try fs.sync();
    fs.deinit();
    active_fs = null;
    mounted_flag.store(false, .release);
    vfs.mountTable().unmount(mountPrefix()) catch {};
}

pub fn syncIfMounted() Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    if (activeFsLocked()) |fs| {
        try fs.sync();
    }
}

pub fn formatFullPath(rel_path: []const u8, out: *[vfs.MAX_PATH_LEN]u8) Errno![]const u8 {
    const pfx = mountPrefix();
    if (rel_path.len == 0) {
        @memcpy(out[0..pfx.len], pfx);
        return out[0..pfx.len];
    }
    if (pfx.len + 1 + rel_path.len > out.len) return Errno.ENAMETOOLONG;
    @memcpy(out[0..pfx.len], pfx);
    out[pfx.len] = '/';
    @memcpy(out[pfx.len + 1 .. pfx.len + 1 + rel_path.len], rel_path);
    return out[0 .. pfx.len + 1 + rel_path.len];
}

pub const OpenResult = struct {
    ino: u32,
    mode: u32,
};

pub fn openFromDir(start_ino_opt: ?u32, rel_path: []const u8, flags: u32, mode: u32) Errno!OpenResult {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const start_ino = start_ino_opt orelse EXT2_ROOT_INO;

    const creat = (flags & vfs.O_CREAT) != 0;
    const excl = (flags & vfs.O_EXCL) != 0;
    const trunc = (flags & vfs.O_TRUNC) != 0;
    const is_dir_req = (flags & vfs.O_DIRECTORY) != 0;

    const ino = fs.resolvePathFrom(start_ino, rel_path, true) catch |err| {
        if (err == Errno.ENOENT and creat and !is_dir_req) {
            const new_ino = try fs.createFileFrom(start_ino, rel_path, mode);
            const new_inode = try fs.readInode(new_ino);
            fs.openInode(new_ino);
            return .{ .ino = new_ino, .mode = new_inode.i_mode };
        }
        return err;
    };
    if (creat and excl) return Errno.EEXIST;

    const inode = try fs.readInode(ino);
    if (is_dir_req and !isDirMode(inode.i_mode)) return Errno.ENOTDIR;
    if (isDirMode(inode.i_mode) and ((flags & 0x03) == vfs.O_WRONLY or (flags & 0x03) == vfs.O_RDWR)) {
        return Errno.EISDIR;
    }
    if (trunc and !isDirMode(inode.i_mode)) {
        try fs.truncateInode(ino, 0);
    }
    fs.openInode(ino);
    return .{ .ino = ino, .mode = inode.i_mode };
}

pub fn statPath(start_ino_opt: ?u32, rel_path: []const u8, nofollow: bool, out: *linux.LinuxStat) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const ino = try fs.resolvePathFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, !nofollow);
    try fs.statInode(ino, out);
}

pub fn statInodeKernel(ino: u32, out: *linux.LinuxStat) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    try fs.statInode(ino, out);
}

pub fn isDirInode(ino: u32) bool {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return false;
    const inode = fs.readInode(ino) catch return false;
    return isDirMode(inode.i_mode);
}

pub fn resolveDirInode(start_ino_opt: ?u32, rel_path: []const u8) Errno!u32 {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const ino = try fs.resolvePathFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, true);
    const inode = try fs.readInode(ino);
    if (!isDirMode(inode.i_mode)) return Errno.ENOTDIR;
    return ino;
}

pub fn mkdirFromDir(start_ino_opt: ?u32, rel_path: []const u8, mode: u32) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    _ = try fs.mkdirFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, mode);
}

pub fn unlinkFromDir(start_ino_opt: ?u32, rel_path: []const u8, remove_dir: bool) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const start = start_ino_opt orelse EXT2_ROOT_INO;
    if (remove_dir) {
        try fs.rmdirFrom(start, rel_path);
    } else {
        try fs.unlinkFrom(start, rel_path);
    }
}

pub fn symlinkFromDir(start_ino_opt: ?u32, target: []const u8, link_rel: []const u8) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    _ = try fs.symlinkFrom(start_ino_opt orelse EXT2_ROOT_INO, target, link_rel);
}

pub fn readlinkFromDir(start_ino_opt: ?u32, rel_path: []const u8, out: []u8) Errno!usize {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const ino = try fs.resolvePathFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, false);
    return fs.readlinkInode(ino, out);
}

pub fn renameBetween(
    old_start_opt: ?u32,
    old_rel: []const u8,
    new_start_opt: ?u32,
    new_rel: []const u8,
    flags: u32,
) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    return fs.renameFrom(
        old_start_opt orelse EXT2_ROOT_INO,
        old_rel,
        new_start_opt orelse EXT2_ROOT_INO,
        new_rel,
        flags,
    );
}

pub fn truncatePath(start_ino_opt: ?u32, rel_path: []const u8, length: usize) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const ino = try fs.resolvePathFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, true);
    try fs.truncateInode(ino, length);
}

pub fn ftruncateInode(ino: u32, length: usize) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    try fs.truncateInode(ino, length);
}

pub fn pwriteInode(ino: u32, src: []const u8, pos: usize) Errno!usize {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    return fs.writeInodeData(ino, pos, src);
}

pub fn accessPath(start_ino_opt: ?u32, rel_path: []const u8) Errno!void {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    _ = try fs.resolvePathFrom(start_ino_opt orelse EXT2_ROOT_INO, rel_path, true);
}

pub fn getTelemetry() Ext2Telemetry {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return .{};
    var tel = Ext2Telemetry{
        .mounted = true,
        .mountpoint_len = mount_prefix_len,
        .block_size = fs.block_size,
        .blocks_count = fs.sb.s_blocks_count,
        .free_blocks = fs.sb.s_free_blocks_count,
        .inodes_count = fs.sb.s_inodes_count,
        .free_inodes = fs.sb.s_free_inodes_count,
        .inode_size = fs.inode_size,
        .open_files = fs.openTotal(),
        .cache_stats = fs.cache.getStats(),
    };
    @memcpy(tel.mountpoint_buf[0..mount_prefix_len], mount_prefix_buf[0..mount_prefix_len]);
    return tel;
}

// --- FileOps & VfsOps Bindings ---

fn ext2FileRead(fd_ctx: *anyopaque, dst: []u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return .{ .err = Errno.EIO };
    const n = fs.readInodeData(@intCast(entry.node_idx), entry.offset, dst) catch |err| return .{ .err = err };
    if (n == 0) return .eof;
    entry.offset += n;
    return .{ .bytes = n };
}

fn ext2FileWrite(fd_ctx: *anyopaque, src: []const u8, _: bool) ops.IoStatus {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    if ((entry.flags & 0x03) == vfs.O_RDONLY) return .{ .err = Errno.EBADF };
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return .{ .err = Errno.EIO };
    const ino: u32 = @intCast(entry.node_idx);
    const write_off = if ((entry.flags & vfs.O_APPEND) != 0) blk: {
        const inode = fs.readInode(ino) catch |err| return .{ .err = err };
        break :blk @as(usize, inode.i_size);
    } else entry.offset;

    const n = fs.writeInodeData(ino, write_off, src) catch |err| return .{ .err = err };
    entry.offset = write_off + n;
    return .{ .bytes = n };
}

fn ext2FilePread(fd_ctx: *const anyopaque, dst: []u8, offset: usize) ops.IoStatus {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return .{ .err = Errno.EIO };
    const n = fs.readInodeData(@intCast(entry.node_idx), offset, dst) catch |err| return .{ .err = err };
    if (n == 0) return .eof;
    return .{ .bytes = n };
}

fn ext2FileLseek(fd_ctx: *anyopaque, offset: i64, whence: u32) Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.EIO;
    const inode = try fs.readInode(@intCast(entry.node_idx));
    const file_size: i64 = @intCast(inode.i_size);
    const curr: i64 = @intCast(entry.offset);
    const next_off: i64 = switch (whence) {
        linux.SEEK_SET => offset,
        linux.SEEK_CUR => curr + offset,
        linux.SEEK_END => file_size + offset,
        else => return Errno.EINVAL,
    };
    if (next_off < 0) return Errno.EINVAL;
    entry.offset = @intCast(next_off);
    return @intCast(next_off);
}

fn ext2FileStat(fd_ctx: *const anyopaque, out: *linux.LinuxStat) Errno!void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.EIO;
    try fs.statInode(@intCast(entry.node_idx), out);
}

fn ext2FileGetdents(fd_ctx: *anyopaque, out: []u8) Errno!usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.EIO;
    return fs.readDir64(@intCast(entry.node_idx), &entry.offset, out);
}

fn ext2FileIoctl(_: *anyopaque, _: usize, _: usize) Errno!usize {
    return Errno.ENOTTY;
}

fn ext2FileRetain(fd_ctx: *const anyopaque) void {
    const entry = @as(*const vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    if (activeFsLocked()) |fs| {
        fs.openInode(@intCast(entry.node_idx));
    }
}

fn ext2FileClose(fd_ctx: *anyopaque) ?usize {
    const entry = @as(*vfs.FdEntry, @ptrCast(@alignCast(fd_ctx)));
    ext2_lock.acquire();
    defer ext2_lock.release();
    if (activeFsLocked()) |fs| {
        fs.closeInode(@intCast(entry.node_idx));
    }
    return null;
}

pub const EXT2_FILE_OPS: ops.FileOps = .{
    .read = ext2FileRead,
    .write = ext2FileWrite,
    .pread = ext2FilePread,
    .lseek = ext2FileLseek,
    .stat = ext2FileStat,
    .getdents = ext2FileGetdents,
    .ioctl = ext2FileIoctl,
    .retain = ext2FileRetain,
    .close = ext2FileClose,
};

fn ext2VfsLookup(_: ?*anyopaque, rel_path: []const u8) ?usize {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return null;
    const ino = fs.resolvePathFrom(EXT2_ROOT_INO, rel_path, true) catch return null;
    return @intCast(ino);
}

fn ext2VfsCreate(_: ?*anyopaque, rel_path: []const u8, mode: u32) Errno!usize {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    const ino = if (isDirMode(mode))
        try fs.mkdirFrom(EXT2_ROOT_INO, rel_path, mode)
    else
        try fs.createFileFrom(EXT2_ROOT_INO, rel_path, mode);
    return @intCast(ino);
}

fn ext2VfsUnlink(_: ?*anyopaque, rel_path: []const u8, remove_dir: bool) Errno!void {
    return unlinkFromDir(null, rel_path, remove_dir);
}

fn ext2VfsStat(_: ?*anyopaque, node_idx: usize, out: *linux.LinuxStat) Errno!void {
    return statInodeKernel(@intCast(node_idx), out);
}

fn ext2VfsTruncate(_: ?*anyopaque, node_idx: usize) Errno!void {
    return ftruncateInode(@intCast(node_idx), 0);
}

fn ext2VfsReaddir(_: ?*anyopaque, node_idx: usize, cursor: *usize, out: []u8) Errno!usize {
    ext2_lock.acquire();
    defer ext2_lock.release();
    const fs = activeFsLocked() orelse return Errno.ENODEV;
    return fs.readDir64(@intCast(node_idx), cursor, out);
}

fn ext2VfsSync(_: ?*anyopaque) Errno!void {
    return syncIfMounted();
}

fn ext2VfsUnmount(_: ?*anyopaque) Errno!void {
    return unmountDisk();
}

pub const EXT2_VFS_OPS: ops.VfsOps = .{
    .name = "ext2",
    .lookup = ext2VfsLookup,
    .create = ext2VfsCreate,
    .unlink = ext2VfsUnlink,
    .stat = ext2VfsStat,
    .truncate = ext2VfsTruncate,
    .readdir = ext2VfsReaddir,
    .sync = ext2VfsSync,
    .unmount = ext2VfsUnmount,
};
