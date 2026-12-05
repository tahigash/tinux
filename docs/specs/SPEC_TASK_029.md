# Specification: TASK-029 -- Original Persistent Read/Write Ext2 Filesystem & Block Buffer Cache

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md`, synchronize `docs/architecture/VFS_SPECIFICATION.md` and `docs/architecture/SYSCALL_ABI.md`, and draft `SPEC_TASK_029.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit on-disk `ext2` struct layouts (`Ext2Superblock` 1024B, `Ext2GroupDesc` 32B, `Ext2Inode` 128B, `Ext2DirEntryHeader` 8B), `s_first_data_block` / `s_inode_size` / 512B `i_blocks` invariants, LRU pin safety, and `TicketSpinLock(.inode)` lock ordering against `.device (55)` and `.kheap (65)`.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, `tools/ext2_image.py`, Tier 2 2-boot QEMU reboot-persistence tests, and full cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, and on-disk `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, e2fsprogs, GNU, BusyBox, QEMU, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated) | Required (Modern Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| Bit cast | `@bitCast(DestType, val)` | `@as(DestType, @bitCast(val))` |
| Alignment cast | `@alignCast(4096, ptr)` | `@as(*align(N) T, @alignCast(ptr))` |
| Enum to integer | `@enumToInt(e)` | `@intFromEnum(e)` |
| Integer to enum | `@intToEnum(MyEnum, i)` | `@as(MyEnum, @enumFromInt(i))` |
| C / Disk struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` |
| Memory search | `std.mem.indexOf*` | `std.mem.find*` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-029`
* **Title:** Original Persistent Read/Write `ext2` Filesystem & Block Buffer Cache
* **Subsystem:** `fs/blk_cache` / `fs/ext2` / `fs/vfs` / `fs/procfs` / `personality/linux`
* **Target Files to Create/Modify:**
  * `src/uapi/errno.zig` (Modify: add `ELOOP = 40` to `Errno`, `ErrnoCode`, and `toReturn`)
  * `src/uapi/linux.zig` (Modify: add `SYS_PWRITE64 = 18`, `SYS_FDATASYNC = 75`, `SYS_TRUNCATE = 76`, `SYS_FTRUNCATE = 77`, `SYS_RENAME = 82`, `SYS_SYMLINK = 88`, `SYS_RENAMEAT = 264`, `SYS_SYMLINKAT = 266`, `SYS_RENAMEAT2 = 316`, and `RENAME_NOREPLACE = 1`)
  * `src/syscall/strace.zig` (Modify: add all 9 new `SYS_*` entries to `syscallName`)
  * `src/fs/blk_cache.zig` (New: `BlockDevice`, `CacheEntry`, `CacheStats`, `BlockCache` with pin-safe LRU & dirty writeback)
  * `src/fs/ext2.zig` (New: on-disk structs, `Ext2Fs` core, kernel mount wrapper, `EXT2_VFS_OPS`, `EXT2_FILE_OPS`)
  * `src/fs/vfs.zig` (Modify: add `FdKind.EXT2_FILE`, `truncateNodeTo`, `renameNode`, `createSymlinkNode`)
  * `src/fs/procfs.zig` (Modify: map `ext2` to `/dev/vda` in `/proc/mounts` and publish `/proc/ext2` live telemetry)
  * `src/personality/linux/sys_fs.zig` (Modify: dispatch `mount`/`umount2` for `"ext2"`, open/read/write/pread64/pwrite64/lseek/stat/lstat/newfstatat/getdents64/mkdir/mkdirat/rmdir/unlink/unlinkat/symlink/symlinkat/readlink/readlinkat/rename/renameat/renameat2/truncate/ftruncate/fsync/fdatasync/sync/chdir/access/dirfd across active `ext2` mounts)
  * `src/personality/linux/mod.zig` (Modify: route `SYS_PWRITE64`, `SYS_FDATASYNC`, `SYS_TRUNCATE`, `SYS_FTRUNCATE`, `SYS_RENAME`, `SYS_SYMLINK`, `SYS_RENAMEAT`, `SYS_SYMLINKAT`, `SYS_RENAMEAT2` to `sys_fs.dispatch`)
  * `src/main.zig` (Modify: add and activate `TaskId.TASK_029`)
  * `src/host_tests.zig` (Modify: host tests for `BlockCache`, `Ext2Fs` on 1 KiB & 4 KiB blocks, `RamBlockDevice`, and 122-syscall `strace` parity)
  * `tools/ext2_image.py` (New: clean-sheet Python 3 Rev 1 `ext2` image formatter & fsck-grade structural verifier)
  * `src/user/ext2_test.zig` (New: Ring 3 test binary with `phase1` mutation workload & `phase2` post-reboot verification workload)
  * `scripts/verify_qemu.sh` (Modify: wire `29)` with Modern VirtIO 1.0 PCI + 2-boot QEMU reboot persistence + `tools/ext2_image.py verify` + optional `e2fsck -fn`)
* **Read-Only Reference Files:**
  * `src/drivers/virtio_blk.zig`
  * `src/fs/ops.zig`
  * `src/fs/tarfs.zig`
  * `src/sync/spinlock.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Updated: added Section 6 Generic Block Buffer Cache `src/fs/blk_cache.zig` + `TicketSpinLock(.inode = 40)` lock-order proof, Section 7 Original Read/Write `ext2` Filesystem Driver `src/fs/ext2.zig`, and Section 9 host/QEMU/Python verification architecture)
  * `docs/architecture/VFS_SPECIFICATION.md` (Updated: added `FdKind.EXT2_FILE`, `EXT2_FILE_OPS`, `EXT2_VFS_OPS` in `MountTable`, `lstat`/`AT_SYMLINK_NOFOLLOW` symlink resolution rules, and `/proc/ext2`)
  * `docs/architecture/SYSCALL_ABI.md` (Updated: expanded `sys_fs.zig` to `47` / `122` total syscalls including `pwrite64`, `fdatasync`, `truncate`, `ftruncate`, `rename`, `symlink`, `renameat`, `symlinkat`, `renameat2`, `Errno.ELOOP = 40`, and `ext2` mount semantics)
* **Normative Public Specifications:**
  * The Second Extended Filesystem (`ext2`) Disk Format Specification (Rev 0 & Rev 1 superblock, block group descriptors, block/inode bitmaps, inode tables, direct/indirect/double-indirect block trees, linked directory entries & `FILETYPE`, fast & slow symlinks)
  * POSIX.1-2024 (IEEE Std 1003.1) (`open`, `read`, `write`, `pread`, `pwrite`, `truncate`, `ftruncate`, `fsync`, `fdatasync`, `mkdir`, `rmdir`, `unlink`, `symlink`, `readlink`, `rename`, `lstat`, `stat`, `getdents`, `mount` filesystem semantics)
  * Linux x86_64 System Call ABI (`pwrite64=18`, `fdatasync=75`, `truncate=76`, `ftruncate=77`, `rename=82`, `symlink=88`, `renameat=264`, `symlinkat=266`, `renameat2=316`, `RENAME_NOREPLACE=1`, `ELOOP=40`)
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Section 5.2 VirtIO-Block read/write/flush contracts via `TASK-028`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, e2fsprogs, GNU, BusyBox, QEMU, or any external repository.

---

## 3. On-Disk Ext2 Constants, Syscall ABI & Errno Contract (Audited)

### 3.1 Ext2 Format Constants

| Constant | Value | Meaning |
| :--- | :---: | :--- |
| `EXT2_SUPER_MAGIC` | `0xEF53` | Little-endian superblock magic at byte offset `1024 + 56` |
| `EXT2_VALID_FS` / `EXT2_ERROR_FS` | `1` / `2` | Cleanly unmounted vs mounted/dirty state |
| `EXT2_ROOT_INO` | `2` | Root directory inode number |
| `EXT2_GOOD_OLD_FIRST_INO` | `11` | First non-reserved inode in Rev 0 |
| `EXT2_NDIR_BLOCKS` / `EXT2_IND_BLOCK` / `EXT2_DIND_BLOCK` | `12` / `12` / `13` | Direct count, single-indirect index, double-indirect index |
| `EXT2_FEATURE_INCOMPAT_FILETYPE` | `0x0002` | Directory entries include POSIX file type code `1..7` |
| `EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER` | `0x0001` | Sparse backup superblocks |
| `EXT2_FEATURE_RO_COMPAT_LARGE_FILE` | `0x0002` | Regular file `i_size_high` support |
| `EXT2_FT_{UNKNOWN,REG_FILE,DIR,CHRDEV,BLKDEV,FIFO,SOCK,SYMLINK}` | `0..7` | Directory entry `file_type` codes |
| `MAX_SYMLINK_DEPTH` | `8` | Symlink expansion ceiling (`-ELOOP` when exceeded) |

### 3.2 New System Calls (`src/uapi/linux.zig`, `src/personality/linux/mod.zig`)

| Syscall | Number | Arg 0 (`rdi`) | Arg 1 (`rsi`) | Arg 2 (`rdx`) | Arg 3 (`r10`) | Arg 4 (`r8`) | Return (`rax`) |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| `sys_pwrite64` | `18` | `fd: i32` | `buf: [*]const u8` | `count: usize` | `pos: usize` | `-` | bytes written or `-errno` |
| `sys_fdatasync` | `75` | `fd: i32` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_truncate` | `76` | `path: [*:0]const u8` | `length: i64` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_ftruncate` | `77` | `fd: i32` | `length: i64` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_rename` | `82` | `oldpath: [*:0]const u8` | `newpath: [*:0]const u8` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_symlink` | `88` | `target: [*:0]const u8` | `linkpath: [*:0]const u8` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_renameat` | `264` | `olddirfd: i32` | `oldpath: [*:0]const u8` | `newdirfd: i32` | `newpath: [*:0]const u8` | `-` | `0` or `-errno` |
| `sys_symlinkat` | `266` | `target: [*:0]const u8` | `newdirfd: i32` | `linkpath: [*:0]const u8` | `-` | `-` | `0` or `-errno` |
| `sys_renameat2` | `316` | `olddirfd: i32` | `oldpath: [*:0]const u8` | `newdirfd: i32` | `newpath: [*:0]const u8` | `flags: u32` | `0` or `-errno` |

### 3.3 Mandatory Error Semantics

* **`-EBADF` (9):** Invalid FD or writing to `O_RDONLY` FD (`pwrite64`/`ftruncate`).
* **`-EIO` (5):** Underlying block device read/write/flush error.
* **`-EBUSY` (16):** Mounting over an already-mounted filesystem or calling `umount2` with open `EXT2_FILE` descriptors.
* **`-EEXIST` (17):** `O_CREAT | O_EXCL`, `mkdir`, `symlink`, or `renameat2(..., RENAME_NOREPLACE)` targeting an existing entry.
* **`-EXDEV` (18):** Cross-mount `rename`/`renameat`/`renameat2` (`rootfs` <-> `ext2`).
* **`-ENOTDIR` (20):** Non-directory path prefix, `rmdir`/`rename` dir-over-file mismatch.
* **`-EISDIR` (21):** Attempting to open a directory writable (`O_WRONLY`/`O_RDWR`) or write/truncate a directory.
* **`-EINVAL` (22):** Negative `truncate` length, invalid superblock magic/feature flags, invalid `renameat2` flags, moving a directory into its own subtree, or mounting a non-ext2 image.
* **`-ENOSPC` (28):** Free blocks or free inodes exhausted.
* **`-ENOTEMPTY` (39):** `rmdir` or overwriting `rename` targeting a non-empty directory.
* **`-ELOOP` (40):** Symlink recursion depth `> MAX_SYMLINK_DEPTH (8)`.

---

## 4. Exact Data Structures & Signatures

### 4.1 `src/fs/blk_cache.zig`

```zig
pub const MAX_CACHE_BLOCK_SIZE: usize = 4096;

pub const BlockDevice = struct {
    ctx: *anyopaque,
    readBlocks: *const fn (ctx: *anyopaque, sector_start: u64, dst: []u8) bool,
    writeBlocks: *const fn (ctx: *anyopaque, sector_start: u64, src: []const u8) bool,
    flush: *const fn (ctx: *anyopaque) bool,
    capacityBytes: *const fn (ctx: *anyopaque) u64,
};

pub const CacheEntry = struct {
    valid: bool = false,
    dirty: bool = false,
    pin_count: u32 = 0,
    block_num: u64 = 0,
    last_used_seq: u64 = 0,
    data: [MAX_CACHE_BLOCK_SIZE]u8 = @splat(0),
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    writebacks: u64 = 0,
    dirty_count: usize = 0,
    capacity: usize = 0,
};

pub const BlockCache = struct {
    allocator: std.mem.Allocator,
    dev: BlockDevice,
    block_size: usize,
    sectors_per_block: u64,
    entries: []CacheEntry,
    seq_counter: u64 = 0,
    stats: CacheStats = .{},

    pub fn init(allocator: std.mem.Allocator, dev: BlockDevice, block_size: usize, max_slots: usize) Errno!BlockCache;
    pub fn deinit(self: *BlockCache) void;
    pub fn acquire(self: *BlockCache, block_num: u64) Errno!*CacheEntry;
    pub fn acquireZeroed(self: *BlockCache, block_num: u64) Errno!*CacheEntry;
    pub fn markDirty(self: *BlockCache, entry: *CacheEntry) void;
    pub fn release(self: *BlockCache, entry: *CacheEntry) void;
    pub fn flushAll(self: *BlockCache) Errno!void;
    pub fn invalidateAll(self: *BlockCache) void;
    pub fn getStats(self: *const BlockCache) CacheStats;
};
```

### 4.2 `src/fs/ext2.zig` On-Disk Structs & Core API

```zig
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
    i_mode: u16,
    i_uid: u16,
    i_size: u32,
    i_atime: u32,
    i_ctime: u32,
    i_mtime: u32,
    i_dtime: u32,
    i_gid: u16,
    i_links_count: u16,
    i_blocks: u32,
    i_flags: u32,
    i_osd1: u32,
    i_block: [15]u32,
    i_generation: u32,
    i_file_acl: u32,
    i_size_high: u32,
    i_faddr: u32,
    i_osd2: [12]u8,

    comptime {
        std.debug.assert(@sizeOf(Ext2Inode) == 128);
        std.debug.assert(@offsetOf(Ext2Inode, "i_links_count") == 26);
        std.debug.assert(@offsetOf(Ext2Inode, "i_blocks") == 28);
        std.debug.assert(@offsetOf(Ext2Inode, "i_block") == 40);
    }
};

pub const Ext2DirEntryHeader = extern struct {
    inode: u32,
    rec_len: u16,
    name_len: u8,
    file_type: u8,

    comptime {
        std.debug.assert(@sizeOf(Ext2DirEntryHeader) == 8);
        std.debug.assert(@offsetOf(Ext2DirEntryHeader, "rec_len") == 4);
        std.debug.assert(@offsetOf(Ext2DirEntryHeader, "name_len") == 6);
    }
};

pub const Ext2Fs = struct {
    allocator: std.mem.Allocator,
    cache: BlockCache,
    sb: Ext2Superblock,
    groups: []Ext2GroupDesc,
    block_size: usize,
    inode_size: usize,
    first_ino: u32,
    // plus open-inode refcount tracking and core operations:
    // init, deinit, mount/unmount, resolvePath, lookup, create, mkdir,
    // unlink, rmdir, symlink, readlink, rename, truncate, readInodeData,
    // writeInodeData, statInode, readDir64, openInode, closeInode, sync
};
```

---

## 5. Step-by-Step Implementation Logic & Pitfalls

1. **Step 1: UAPI, Errno & Routing (`errno.zig`, `linux.zig`, `strace.zig`, `vfs.zig`, `mod.zig`)**
   - Add `Errno.ELOOP = 40`, the 9 new `SYS_*` constants (`18, 75, 76, 77, 82, 88, 264, 266, 316`), `RENAME_NOREPLACE = 1`, `strace.syscallName` mappings, `FdKind.EXT2_FILE`, and `VfsTable` helpers (`truncateNodeTo`, `renameNode`, `createSymlinkNode`).
2. **Step 2: Block Buffer Cache (`src/fs/blk_cache.zig`)**
   - Implement `BlockDevice`, `CacheEntry`, `CacheStats`, `BlockCache` with pin-safe LRU victim selection, dirty writeback, zeroed new-block acquisition, sorted `flushAll`, and host leak-free `deinit()`.
3. **Step 3: Core Read/Write `ext2` Driver (`src/fs/ext2.zig`)**
   - Implement `Ext2Fs` cleanly over `BlockDevice` + `BlockCache`:
     - Superblock (`offset 1024`) + group descriptor table parsing and validation (`s_magic == 0xEF53`, block size `1024|2048|4096`, compatible features).
     - Global/local block & inode bitmap allocation/freeing with strict counter parity (`s_free_{blocks,inodes}_count`, `bg_free_{blocks,inodes}_count`, `bg_used_dirs_count`).
     - Sparse-safe direct + single-indirect + double-indirect data read/write/truncate.
     - Path traversal (`MAX_SYMLINK_DEPTH = 8` -> `ELOOP`), `addDirEntry`/`removeDirEntry`, `mkdir`/`rmdir`/`unlink`, fast (`<= 60 B`) & slow (`> 60 B`) symlinks, `rename`/`renameat`/`renameat2`, `getdents64`, open-unlinked inode deferral, `sync`.
     - Global kernel mount state protected by `ext2_lock: spinlock.TicketSpinLock = .init(.inode)` (`LockRank.inode = 40`) plus `EXT2_VFS_OPS`, `EXT2_FILE_OPS`, and telemetry snapshot for `/proc/ext2`.
4. **Step 4: VFS, ProcFS & Linux Personality Integration (`procfs.zig`, `sys_fs.zig`, `main.zig`)**
   - Update `procfs.zig` (`mounts` + `/proc/ext2`) and `sys_fs.zig` so mounted `ext2` at `/mnt` supports all file/dir/symlink/rename/truncate/sync syscalls without ramfs mirroring, while keeping `tarfs`, `rootfs`, `procfs`, and `devfs` intact.
   - Preserve exact Phase 1 `tarfs` behavior when `fstype == "tarfs"` (`TASK-016` untouched).
   - Advance `TaskId.TASK_029` in `src/main.zig`.
5. **Step 5: Host Tests, Clean-Sheet Python Image Tool & QEMU Verification (`host_tests.zig`, `tools/ext2_image.py`, `ext2_test.zig`, `verify_qemu.sh`)**
   - Add `BlockCache` & `Ext2Fs` tests (`1024` & `4096` blocks) to `src/host_tests.zig`.
   - Write `tools/ext2_image.py` (`create` + `verify` commands using pure Python 3 stdlib).
   - Write `src/user/ext2_test.zig` (`phase1` & `phase2` reboot check) and wire `TASK-029` in `scripts/verify_qemu.sh`.

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **`s_first_data_block` Offset Arithmetic:** For `1024`-byte blocks, `s_first_data_block == 1` (Block Group `0` starts at block `1`, Group Descriptors at block `2`, superblock sits in block `1` at byte offset `1024`). For `4096`-byte blocks, `s_first_data_block == 0` (Group `0` starts at block `0`, Group Descriptors at block `1`, superblock sits inside block `0` at offset `1024`). Never hardcode `s_first_data_block` or block numbers!
2. **`i_blocks` 512-Byte Sector Units:** Per `ext2` specification, `Ext2Inode.i_blocks` always counts **512-byte sectors** (e.g., `+2` for a `1024`-byte block, `+8` for a `4096`-byte block) including **both data blocks and indirect/double-indirect blocks**, whereas fast inline symlinks (`<= 60` bytes) have `i_blocks == 0`.
3. **Inode Table Stride (`s_inode_size`):** Rev 1 images commonly use `s_inode_size = 128` or `256`. Always index inode byte offset within the inode table using `sb.s_inode_size`, while reading/writing the `128`-byte `Ext2Inode` prefix and zeroing extra bytes `[128..s_inode_size)` on newly allocated inodes.
4. **Directory Record Alignment & Coalescing:** Every directory entry `rec_len` is 4-byte aligned, cannot span a block boundary, and the final entry of each directory block MUST extend cleanly to the exact `block_size` end.
5. **Lock Ordering & Non-IRQ Acquisition:** Hold `ext2_lock` (`LockRank.inode = 40`) with `TicketSpinLock`; NEVER hold an `IrqSpinLock` while calling `virtio_blk` or `heap.allocator()`. Release `ext2_lock` via `defer` before returning.
6. **Zero Data Leakage in Truncated Tail:** When `ftruncate` shrinks a file to a non-block-aligned size and later extends it past the old boundary (or reads back), trailing bytes in the last partial block MUST be zeroed during shrink.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & spec readiness
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host unit tests
zig build test --summary all

# Tier 2: Kernel build & 2-boot QEMU ext2 persistence verification
zig build -Dtask=TASK-029
./scripts/verify_qemu.sh TASK-029 30
./scripts/verify_qemu.sh TASK-029 30
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-029 30

# Cumulative regressions (strictly sequential)
./scripts/verify_qemu.sh TASK-028 25
./scripts/verify_qemu.sh TASK-027 25
./scripts/verify_qemu.sh TASK-026 25
./scripts/verify_qemu.sh TASK-025 20
./scripts/verify_qemu.sh TASK-024 20
./scripts/verify_qemu.sh TASK-023 15
./scripts/verify_qemu.sh TASK-022 15
./scripts/verify_qemu.sh TASK-016 15
./scripts/verify_qemu.sh TASK-015 15
./scripts/run_regression.sh --stage TASK-020 --timeout 25
./scripts/preflight_check.sh
```

### 6.2 Expected Output (Pass Criteria)

* `zig build test --summary all`: all host unit tests pass cleanly with zero allocator leaks.
* `zig build -Dtask=TASK-029`: compiles cleanly with zero errors and zero warnings.
* QEMU 2-boot `TASK-029` runs print:
  ```text
  [TINUX_TEST] START: TASK-029
  [EXT2_TEST] PASS: Host-seeded ext2 files, directories & getdents64 verified
  [EXT2_TEST] PASS: Multi-block indirect I/O (>100 KiB), pwrite64/pread64 & truncate verified
  [EXT2_TEST] PASS: Fast/slow symlinks, lstat/readlink & -ELOOP verified
  [EXT2_TEST] PASS: Atomic rename/renameat2, RENAME_NOREPLACE, open-unlinked & unlink/rmdir verified
  [TINUX_EXT2_PHASE1] Ext2 RW mutations synced & unmounted cleanly!
  ... (QEMU cold reboot against same ext2 disk image) ...
  [EXT2_TEST] PASS: Cold-reboot ext2 persistence & superblock/cache counters verified
  [TINUX_EXT2] Persistent read/write Ext2 filesystem & block cache verified!
  [TINUX_TEST] PASS: TASK-029
  ```
* Host auditor `python tools/ext2_image.py verify /tmp/tinux_disk_TASK-029.img` passes (plus `e2fsck -fn` when available on host).

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-029

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / Block Cache / Ext2 Mount / Indirect I/O / Directory & Rename / Reboot Persistence]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU / ext2_image.py output]
```

## 3. Current Code Diff
```diff
[Relevant source code changes or git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on s_first_data_block, i_blocks, rec_len, indirect block cleanup, or lock ordering]
```
