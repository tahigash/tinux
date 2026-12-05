# Tinux Virtual File System (VFS) Specification

> **Purpose:**
> Documents the architecture, in-memory structures, polymorphic `VfsOps` / `FileOps` VTables, explicit-buffer streaming abstractions, dynamic capacity management (VFS nodes, file buffers, kernel heap extension, tasks, and address spaces), path resolution algorithm, and filesystem providers of the Tinux Virtual File System.

---

## 1. Overview, Layering, and Design Principles

The Tinux Virtual File System (VFS) provides a unified POSIX-compatible filesystem interface for all storage, character/block devices, pseudo-filesystems, pipes, sockets, and event descriptors.

All filesystem and streaming I/O code is an original, from-scratch clean-sheet implementation written in Zig `0.17.1`, derived exclusively from normative public specifications (POSIX.1-2024, Linux x86_64 System Call ABI and `man-pages` contracts, Intel 64 SDM, and the Zig `0.17.1` Language Reference) without copying source code or header definitions from Linux, GNU, BusyBox, or any external repository.

Following the Phase 2 Framekernel layering contract ([PHASE2_ARCHITECTURE.md](PHASE2_ARCHITECTURE.md)):

* **Layer 1 (Audited Hardware & Memory TCB):** `src/mm/uaccess.zig`, `src/mm/pmm.zig`, `src/mm/vmm.zig`, `src/drivers/*`.
* **Layer 2 (Safe Host-Testable Core Subsystems):**
  * `src/io/stream.zig`: Explicit caller-buffered `ByteReader` / `ByteWriter` streaming interfaces.
  * `src/fs/ops.zig`: Polymorphic `FileOps`, `VfsOps`, `IoStatus`, `WaitReason`, and `MountTable`.
  * `src/fs/vfs.zig`: Dynamic unmanaged `VfsTable`, node storage, path resolution, `getdents64`, symlink/rename/truncate helpers, and FD slot allocation.
  * `src/fs/blk_cache.zig` & `src/fs/ext2.zig` (`TASK-029`): Hardware-agnostic pin-safe LRU `BlockCache` over `BlockDevice` and persistent read/write `ext2` filesystem (`EXT2_VFS_OPS` / `EXT2_FILE_OPS`).
* **Layer 3 (Linux ABI Personality):** `src/personality/linux/sys_fs.zig`, translating Linux x86_64 syscalls (`open`, `openat`, `read`, `write`, `pread64`, `pwrite64`, `close`, `lseek`, `stat`, `lstat`, `fstat`, `newfstatat`, `getdents64`, `ioctl`, `unlink`, `unlinkat`, `symlink`, `symlinkat`, `readlink`, `readlinkat`, `rename`, `renameat`, `renameat2`, `truncate`, `ftruncate`, `fsync`, `fdatasync`, `sync`, `dup*`, `fcntl`, `mount`, `umount2`) into Layer 2 `FileOps` / `VfsOps` calls across the `uaccess` TCB boundary.

Default userland programs, utilities, and verification suites (including the in-tree Zig userland) interact with the VFS exclusively via standard Linux System V AMD64 system calls without requiring external GPL-licensed BusyBox or coreutils binaries.

---

## 2. Dynamic In-Memory Data Structures (`src/fs/vfs.zig`)

Starting in `TASK-024`, the VFS removes Phase 1 compile-time global ceilings on active nodes and small file buffers, migrating to unmanaged dynamic collections backed by an injected `std.mem.Allocator` (`heap.allocator()` in kernel builds; `std.testing.allocator` in host unit tests).

### Core Limits and Scaling Policy

* **Active VFS Nodes:** Dynamic `VfsTable` (`std.ArrayListUnmanaged(VfsNode)`) replacing fixed `MAX_VFS_NODES = 128`; scales seamlessly beyond `256+` active files and directories bounded only by available kernel heap / RAM.
* **Maximum Regular File Size (`MAX_FILE_SIZE`):** `16 * 1024 * 1024` (16 MiB safety cap per file, replacing Phase 1 `65536` bytes = 64 KiB). Writable regular files use geometric capacity doubling (`4 KiB -> 8 KiB -> 16 KiB -> ...`) backed by `std.ArrayListUnmanaged(u8)` inside `VfsNode` so multi-MiB writes in `4 KiB` chunks achieve amortized `O(N)` copying instead of `O(N^2)` reallocation storms.
* **Immediate Buffer Reclamation:** `unlinkNode`, `truncateNode`, and `unmountChildNodes` immediately release dynamic file byte buffers back to the allocator so large temporary files do not exhaust memory across workloads.
* **Per-Task Open Descriptors (`MAX_OPEN_FILES`):** `64` open descriptors per `Task`. `FdEntry` references VFS nodes by stable integer `node_idx: usize` alongside `ops: ?*const ops.FileOps` -- never storing raw `*VfsNode` pointers that could dangle when `VfsTable.nodes` grows.
* **Maximum Normalized Path Length (`MAX_PATH_LEN`):** `128` bytes.
* **Phase 1 Adversarial Note:** Phase 1 `src/user/adversarial_task9_test.zig` Challenge 2 explicitly tested the legacy `65536`-byte `-ENOSPC` boundary. `TASK-024` intentionally supersedes that `64 KiB` ceiling per [ROADMAP_PHASE2.md](../ROADMAP_PHASE2.md), while standard Phase 1 `run_regression.sh --stage TASK-020` (`TASK-009` `/etc/rc.sh`) remains 100% unaffected.

### Standard File Types and Modes

The high 4 bits (`S_IFMT = 0o170000`) of `st_mode` determine the node type:

* `S_IFDIR` (`0o040000`): Directory.
* `S_IFCHR` (`0o020000`): Character device (e.g. `/dev/tty`, `/dev/console`, `/dev/null`, `/dev/zero`).
* `S_IFBLK` (`0o060000`): Block device (e.g. `/dev/vda`).
* `S_IFREG` (`0o100000`): Regular file.
* `S_IFIFO` (`0o010000`): Named or anonymous FIFO pipe.
* `S_IFLNK` (`0o120000`): Symbolic link.
* `S_IFSOCK` (`0o140000`): Unix domain socket endpoint.

### Linux Stat Structure (`LinuxStat`)

Layout in `src/uapi/linux.zig` (re-exported by `src/fs/vfs.zig`) matches the Linux x86_64 ABI in modern Zig `0.17.1` syntax:

```zig
pub const LinuxStat = extern struct {
    st_dev: u64 = 1,
    st_ino: u64 = 1,
    st_nlink: u64 = 1,
    st_mode: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    __pad0: u32 = 0,
    st_rdev: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i64 = 4096,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [3]i64 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxStat) == 144);
        std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
        std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
    }
};
```

---

## 3. `std.Io`-Style Explicit-Buffer Streaming (`src/io/stream.zig`)

Inspired conceptually by Zig `0.17.1`'s `std.Io.Reader` / `std.Io.Writer` design, `src/io/stream.zig` decouples buffering policy from I/O transport via non-generic, caller-buffered stream views runnable both inside the freestanding kernel and in host unit tests (`zig build test`).

### `ByteReader` and `ByteWriter` Contracts

* **`ByteReader`:**
  * Caller provides scratch backing slice `buf: []u8`, read cursors (`seek: usize`, `end: usize`), opaque state `ctx: *anyopaque`, and fill callback `readFn: *const fn (ctx: *anyopaque, dst: []u8) Errno!usize`.
  * Methods: `buffered() []const u8`, `fill() StreamError!usize`, `readSlice(dst: []u8) StreamError!usize`, `takeByte() (StreamError || error{EndOfStream})!u8`, `readAll(dst: []u8) StreamError!usize`, `discard(count: usize) StreamError!usize`.
  * Handles short underlying reads cleanly by looping on `readFn` only when needed by `readAll` / `takeByte`, while preserving buffered remainder bytes across calls.
* **`ByteWriter`:**
  * Caller provides staging buffer `buf: []u8`, write cursor `end: usize`, opaque state `ctx: *anyopaque`, and sink callback `writeFn: *const fn (ctx: *anyopaque, src: []const u8) Errno!usize`.
  * Methods: `unusedCapacitySlice() []u8`, `flush() StreamError!void`, `writeAll(bytes: []const u8) StreamError!void`, `writeByte(b: u8) StreamError!void`.
  * Automatically flushes full staging buffers via `writeFn`, loops across partial sink writes (failing cleanly with `error.ShortWrite` if `writeFn` returns `0` for non-empty input), and bypasses extra copies when writing large chunks directly on empty buffers.

### Syscall Integration Boundary

Inside `src/personality/linux/sys_fs.zig`, syscall handlers allocate bounded stack staging slices (`kbuf: [4096]u8`) paired with `uaccess.copyFromUser` / `uaccess.copyToUser` and drive `ByteReader` / `ByteWriter` adapters bound to the descriptor's `FileOps` implementation. Kernel code never dereferences user pointers directly inside stream callbacks.

---

## 4. Polymorphic `FileOps`, `VfsOps`, `IoStatus`, and `MountTable` (`src/fs/ops.zig`)

`TASK-024` introduces explicit runtime polymorphism via Zig VTable structs (`FileOps` and `VfsOps`), eliminating `FdKind` switch duplication in syscall handlers while preserving clean module layering.

### 4.1 Acyclic Layer 2 Dependency Rule (`WaitReason` & `IoStatus`)

`src/fs/ops.zig` intentionally does **not** import `src/proc/task.zig`, preventing circular dependencies (`task.zig -> vfs.zig -> ops.zig -> task.zig`). Instead, non-blocking / blocking status is reported via an orthogonal enum:

```zig
pub const WaitReason = enum(u8) {
    none = 0,
    pipe_read,
    pipe_write,
    tty,
    sock_read,
    sock_accept,
    epoll,
};

pub const IoStatus = union(enum) {
    bytes: usize,
    eof: void,
    would_block: WaitReason,
    broken_pipe: void,
    err: Errno,
};
```

Layer 3 (`src/personality/linux/sys_fs.zig`) inspects `.would_block` and transitions `cur_task.state` appropriately (`.WAITING_PIPE_READ`, `.WAITING_PIPE_WRITE`, `.WAITING_TTY`, `.WAITING_SOCK_READ`, etc.) or returns `-EAGAIN` when `O_NONBLOCK` is set.

### 4.2 `FileOps` VTable & Concrete Providers

Every `FdEntry` retains its existing metadata (`kind`, `node_idx`, `sock_idx`, `offset`, `flags`, `cloexec`) for compatibility with `epoll.zig`, `sys_ipc.zig`, and `sys_net.zig`, and carries `ops: ?*const FileOps = null`:

* **`FileOps` VTable methods:**
  * `read(entry: *FdEntry, dst: []u8, allow_block: bool) IoStatus`
  * `write(entry: *FdEntry, src: []const u8, allow_block: bool) IoStatus`
  * `pread(entry: *const FdEntry, dst: []u8, offset: usize) IoStatus`
  * `lseek(entry: *FdEntry, offset: i64, whence: u32) Errno!usize`
  * `stat(entry: *const FdEntry, out: *LinuxStat) Errno!void`
  * `getdents(entry: *FdEntry, out: []u8) Errno!usize`
  * `ioctl(entry: *FdEntry, req: usize, arg: usize) Errno!usize`
  * `retain(entry: *const FdEntry) void`
  * `close(entry: *FdEntry) ?usize` (returns optional `wake_peer_sock_idx` when closing a connected socket)

* **Concrete Registered `FileOps` Providers:**
  1. `REG_FILE_OPS`: Ramfs/tmpfs/initramfs/procfs/tarfs regular files and directories (`lseek`, `pread`, `read`, `write` with `O_APPEND` and dynamic file growth, `fstat`, `getdents64`).
  2. `DEV_NULL_OPS` (`/dev/null`): Reads immediately return `.eof` (`0` bytes); writes discard all input and return `.bytes = src.len`; `pread`/`lseek` behave like null sink/source without storing RAM bytes.
  3. `DEV_ZERO_OPS` (`/dev/zero`, registered at boot in `vfs.init()`): Reads fill `dst` with `0x00` and return `.bytes = dst.len`; writes discard input and return `.bytes = src.len`.
  4. `CONSOLE_OPS` (`/dev/tty`, `/dev/console`, FDs `0`/`1`/`2`): TTY input reads via `tty.read` (with `.would_block = .tty` when empty), UART COM1 writes via `serial.writeString`, `tty.handleIoctl`, and `-ESPIPE` on `lseek`.
  5. `PIPE_READ_OPS` / `PIPE_WRITE_OPS`: Unidirectional pipe endpoints routing to `pipe.zig` with `.would_block` and `.broken_pipe` + `retain`/`close` refcounting.
  6. `SOCKET_OPS`: BSD/UNIX/INET socket I/O routing to `socket.zig` / `netstack.zig` with `.would_block = .sock_read` and peer wakeup on `close`.
  7. `BLKDEV_OPS` (`/dev/vda`): Sector/byte access and seeking over `virtio_blk` capacity.
  8. `EPOLL_OPS`: Reference lifecycle (`retain`/`close`) and `-EBADF` for direct read/write.
  9. `EXT2_FILE_OPS` (`FdKind.EXT2_FILE`, `TASK-029`): Stores the active `ext2` inode number in `FdEntry.node_idx` and dispatches file/directory I/O directly through `Ext2Fs` + `BlockCache` + `virtio_blk` (zero full-filesystem copy into ramfs). `retain` / `close` manage the open-inode refcount table so unlinked open files remain readable/writable until the final FD closes.

### 4.3 `VfsOps` VTable and `MountTable`

`VfsOps` defines filesystem-level operations (`name`, `lookup`, `create`, `unlink`, `stat`, `truncate`, `readdir`, `sync`, `unmount`) bound to mount points in a `MountTable`:

* **`MountEntry`:** Holds normalized mount prefix (`mountpoint`, e.g. `""` for root `/`, `"proc"`, `"dev"`, `"mnt"`), filesystem type string (`"rootfs"`, `"procfs"`, `"devtmpfs"`, `"tarfs"`, `"ext2"`, and future `"virtiofs"`), `ops: *const VfsOps`, and `ctx: ?*anyopaque`.
* **Longest-Prefix Resolution (`MountTable.resolveMount(norm_path)`):**
  * Matches the deepest active mount prefix matching either `norm_path` itself or `norm_path` delimited by `'/'`, returning the matched `*const MountEntry` and the mount-relative subpath.
  * Pure host-testable implementation validating prefix boundaries (`"mnt"` matches `"mnt/a"` cleanly without spuriously matching `"mnt2/a"`).
* **Standard Mounts Registered at Boot / Runtime:**
  * `/` (`"rootfs"`), `/proc` (`"procfs"`), `/dev` (`"devfs"`), and dynamically `/mnt` (`"tarfs"` or `"ext2"` on `sys_mount` / removed on `sys_umount2`), feeding `/proc/mounts` directly from `MountTable` (e.g. `/dev/vda /mnt ext2 rw 0 0`).
  * Establishes the exact VTable extension boundary used in Stage C (`TASK-029` `ext2` and `TASK-030` `virtio-fs`).

---

## 5. Path Resolution Algorithm (`walk_path` / `resolveTaskPath`)

Path resolution translates a caller path string into a normalized VFS path and owning mount target (`VfsTable` or mounted `ext2`):

1. **Root vs Relative Resolution:**
   * If the path begins with `/`, resolution starts at the root node (index `0`, `""`).
   * If the path does not begin with `/`, resolution starts at the calling task's current working directory (or directory specified by `dirfd` in `*at` syscalls, supporting both rootfs `VFS_FILE` and `EXT2_FILE` directory descriptors).
2. **Segment Parsing (`resolveTaskPath`):**
   * The path is normalized and split into non-empty segments separated by `/`.
   * Segment `.` references the current directory (no-op).
   * Segment `..` pops the parent segment (clamped at root).
3. **Mount Dispatch & Lookup (`MountTable` + `VfsTable` / `Ext2Fs`):**
   * `MountTable.resolveMount(norm_path)` identifies the owning filesystem mount by longest prefix.
   * For `rootfs`/`ramfs`/`tarfs`, `lookup(raw_path)` resolves node matches in `VfsTable`, plus musl dynamic linker reciprocal aliases (`ld-musl-x86_64.so.1` <-> `libc.musl-x86_64.so.1`).
   * For mounted `ext2`, `sys_fs.zig` dispatches mount-relative paths directly into `ext2.zig` without cloning files into `VfsTable`.
4. **Symlink Traversal & `lstat` Contract:**
   * Normal lookups (`open`, `stat`, `chdir`, `access`, `truncate`) follow symbolic links up to `8` hops (`-ELOOP` on cycles).
   * `lstat`, `newfstatat(..., AT_SYMLINK_NOFOLLOW)`, `readlink`, `readlinkat`, `unlink`, and `rename` operate on the final symlink component itself without dereferencing it (returning `S_IFLNK | 0o777` and link target byte length in `st_size`).
5. **Creation & Exclusion Semantics:**
   * For creation calls (`O_CREAT`), creation checks parent existence (`-ENOENT`) and directory type (`-ENOTDIR`), and fails with `-EEXIST` when `O_CREAT | O_EXCL` targets an existing node.

---

## 6. Subsystems and Mount Points

### 1. Root Ramfs (`/`)
An in-memory hierarchical directory structure initialized at boot (`""`, `/bin`, `/etc`, `/dev`, `/proc`, `/tmp`, `/mnt`, `/lib`, `/usr`, `/usr/lib`) stored in the dynamic `VfsTable` (`std.ArrayListUnmanaged(VfsNode)`).

### 2. CPIO Initramfs Unpacker (`src/fs/cpio.zig`)
During kernel boot, `cpio.unpackInitramfs` parses SVR4 newc header records (`070701` / `070702`), creates parent directories and file nodes dynamically in `VfsTable`, and installs static/dynamic userland executables into `/bin/` and `/lib/`.

### 3. Device Filesystem (`/dev`)
Character and block device nodes registered in `vfs.init()` and wired to dedicated `FileOps`:
* `/dev/null` (`DEV_NULL_OPS`): Writes discard all data and return input count; reads return `0` bytes (EOF).
* `/dev/zero` (`DEV_ZERO_OPS`): Registered in `vfs.init()`; reads return zero bytes (`0x00`) matching requested count; writes succeed and discard input.
* `/dev/tty` (`CONSOLE_OPS`): Controlling terminal over 16550A UART COM1 + TTY line discipline.
* `/dev/console` (`CONSOLE_OPS`): Kernel serial logging console.
* `/dev/vda` (`BLKDEV_OPS`): VirtIO block storage device (`sys_pread64`, `read`, `write`, `lseek`).

### 4. Process Pseudo-Filesystem (`/proc`, `src/fs/procfs.zig`)
Exposes kernel state and process metrics dynamically with **zero fixed `[task.MAX_TASKS]` arrays**:
* System nodes: `/proc/version`, `/proc/meminfo` (dynamic PVH RAM size), `/proc/cpuinfo`, `/proc/stat`, `/proc/uptime`, `/proc/syscalls`, `/proc/mounts` (rendered from active `MountTable` entries, mapping both `tarfs` and `ext2` to `/dev/vda` and `virtiofs` to its mount tag), `/proc/net/{tcp,udp,unix,arp,dev}`, `/proc/tinux/strace`, `/proc/partitions`, `/proc/virtio` (`TASK-028`), `/proc/ext2` (`TASK-029` superblock + `BlockCache` telemetry), and `/proc/virtiofs` (`TASK-030` FUSE transport & RPC telemetry).
* Per-task nodes (`/proc/[pid]/stat`, `/proc/[pid]/status`, `/proc/[pid]/cmdline`, `/proc/[pid]/exe`): Formatted into scratch buffers owned by each heap-allocated `Task` struct rather than fixed global `[MAX_TASKS][...]` arrays, automatically reclaimed when the task is reaped.
* `syncProcessNodes()` iterates `vfs.nodesSlice()` and `task.slotsSlice()` dynamically.

### 5. TarFS Archive Filesystem (`/mnt`, `src/fs/tarfs.zig`)
POSIX USTAR driver that mounts `/mnt` via `virtio_blk` (`/dev/vda`), reads 512-byte USTAR headers (`ustar` magic at offset `257`), registers/syncs nodes across `0..vfs.nodeCount()`, and registers/unregisters its `MountEntry` cleanly with `vfs.mountTable()`.

### 6. PipeFS (`src/fs/pipe.zig`)
Provides unidirectional anonymous byte pipes (`4096`-byte ring buffers) bound to `PIPE_READ_OPS` / `PIPE_WRITE_OPS`, blocking cleanly via `.would_block` or delivering `SIGPIPE` / `-EPIPE` on closed readers.

### 7. Epoll Multiplexing (`src/fs/epoll.zig`)
Event multiplexing (`epoll_create1`, `epoll_ctl`, `epoll_wait`, `epoll_pwait`) monitoring pipes, sockets, and terminals across task wait queues using `FdEntry.kind` / `node_idx` / `sock_idx`.

### 8. Ext2 Persistent Filesystem (`/mnt/ext2`, `src/fs/ext2.zig` & `src/fs/blk_cache.zig`)
Original read/write Linux `ext2` driver mounted via `mount("/dev/vda", "/mnt/ext2", "ext2", ...)`. Executes all file, directory, symlink, `rename`/`renameat2`, `truncate`/`ftruncate`, `pwrite64`, `getdents64`, `fsync`/`fdatasync`, and `umount2` operations through the LRU `BlockCache` over `virtio_blk`, registering `EXT2_VFS_OPS` in `MountTable` and exposing `FdKind.EXT2_FILE` (`EXT2_FILE_OPS`) without mirroring disk files into ramfs.

### 9. VirtIO-FS Shared Host Filesystem (`/mnt/host`, `src/fs/fuse.zig` & `src/fs/virtiofs.zig`)
Original FUSE 7.31 client mounted via `mount("<tag>", "/mnt/host", "virtiofs", ...)` over `virtio_fs` MSI-X Vector `53`. Supports simultaneous coexistence with `ext2` (`MountTable` resolves longest matching mount prefix cleanly), exposes `FdKind.VIRTIOFS_FILE = 14` (`VIRTIOFS_FILE_OPS`, `VIRTIOFS_VFS_OPS`), enforces cross-mount `-EXDEV` on `rename`/`renameat`/`renameat2`, rejects `umount2` with `-EBUSY` while handles remain open, and publishes live state to `/proc/mounts` and `/proc/virtiofs`.

### 10. Pseudoterminals (`/dev/ptmx`, `/dev/pts/[n]`, `src/drivers/pty.zig`, `TASK-037`)
POSIX pseudoterminal pairs (`MAX_PTYS = 16`, 4 KiB bidirectional ring buffers) under `pty_lock` (`LockRank.ipc_or_sock = 50`):
* **Allocation & Lock Gate:** Opening `/dev/ptmx` allocates an inactive pair with `locked = true` and registers `/dev/pts/[n]` (`S_IFCHR | 0o620`), returning `FdKind.PTY_MASTER`. `ioctl(TIOCGPTN)` exposes `[n]`, while `ioctl(TIOCSPTLCK)` clears the lock before user space opens `/dev/pts/[n]` (`FdKind.PTY_SLAVE`, returning `-EIO` if still locked).
* **Line Discipline & Job Control:** Master writes pass through `ICRNL`, `ISIG` (Ctrl-C -> deferred `SIGINT` via `PtyAction` outside `pty_lock`), `ICANON` (Ctrl-D EOF, `0x08`/`0x7F` backspace erase), and `ECHO` back to the master-read queue; slave writes expand `OPOST | ONLCR` (`\n` -> `\r\n`). `TIOCGWINSZ`/`TIOCSWINSZ` updates dimensions and emits `SIGWINCH` on change; `TIOCSCTTY` binds `task.ctty_pty_idx` so `/dev/tty` routes to the task's controlling PTY slave.
* **Lock-Free Poll & Hangup:** Mirror atomics updated under `pty_lock` allow `pollMasterMask`/`pollSlaveMask` to report `EPOLLIN`/`EPOLLOUT`/`EPOLLHUP` without acquiring `pty_lock` inside `epoll`. Peer closure triggers `EPOLLHUP` / `-EIO` (`masterRead`/`slaveWrite`) or EOF (`slaveRead`) and releases `/dev/pts/[n]` on final close.

### 11. ChaCha20 CSPRNG (`/dev/urandom`, `/dev/random`, `getrandom(318)`, `src/crypto/chacha20.zig`, `TASK-037`)
RFC 8439 Section 2.3 20-round ChaCha20 keystream CSPRNG (`rng_lock` at `LockRank.device = 55`) with fast-key-erasure rekeying (overwriting 256-bit key + 96-bit nonce at every extraction and every 64 KiB). Boot initialization (`chacha20.init`) probes `CPUID` (`RDSEED` `7.0:EBX[18]`, `RDRAND` `1:ECX[30]`) safely and mixes `RDTSC`, PIT ticks, and kernel symbol entropy. Writes to `/dev/urandom` / `/dev/random` stir additional user entropy via `mixBytes`.

### 12. Minimal SysFS (`/sys`, `src/fs/sysfs.zig`, `TASK-037`)
Exposes standard Linux introspection nodes under `/sys` (`MountTable` `"sysfs"` + `"dev/pts"` `"devpts"`): `/sys/kernel/{ostype,osrelease,version,hostname}`, `/sys/devices/system/cpu/{online,possible,present}` and `cpu[N]/online`, `/sys/class/net/{lo,eth0}/{operstate,mtu,address}`, `/sys/class/block/vda/size`, `/sys/class/tty/ptmx/dev`, and `/sys/class/misc/urandom/dev`, refreshed dynamically on `/sys` open/stat.

---

## 7. Dynamic Kernel Heap Extension, Task Table, and `AddressSpace` Pool

Removing fixed capacity ceilings across VFS and processes requires ~5--8 MiB of simultaneous dynamic kernel allocations (for example, `> 32` concurrent tasks each holding a `64 KiB` kernel stack = `> 2 MiB`, `> 256` VFS nodes, and `> 1.5 MiB` files with geometric growth headroom), far exceeding Phase 1's `256 KiB` static heap (`KERNEL_HEAP_INITIAL_PAGES = 64`).

### 7.1 Expandable Upper-Half Kernel Heap (`src/mm/vmm.zig`, `src/mm/heap.zig`)

See [PAGE_TABLE_LAYOUT.md](PAGE_TABLE_LAYOUT.md) Section 4.1 & 6.1 for virtual map placement:

* **Legacy Arena Preserved (`0x1000_0000`, `256 KiB`):** `heap.init()` retains the initial `64`-page lower-half compatibility arena at `KERNEL_HEAP_START` verbatim so Phase 1 `TASK-003` coalescing assertions (`slice2_addr == slice1_addr`) remain 100% intact.
* **Upper-Half Expansion Arena (`KERNEL_HEAP_EXT_BASE = 0xFFFF_8900_0000_0000`, `PML4[274]`):**
  * During `vmm.init()`, the kernel pre-allocates one supervisor-only `PDPT` for `PML4[274]` before any user PML4 is created. Because `createFreshUserPml4()` copies `PML4[256..511]` verbatim, every process `CR3` automatically sees new pages later mapped under `PML4[274]` with zero cross-PML4 synchronization.
  * When `kmallocAligned()` / `allocFn()` exhausts existing free blocks, `growHeap(min_bytes)` maps zeroed `4 KiB` physical pages from `pmm.allocZeroedPage()` (at least `HEAP_GROW_MIN_PAGES = 16` pages = `64 KiB` per growth step, up to `KERNEL_HEAP_EXT_MAX_BYTES = 64 MiB`).
  * **Address-Ordered Insertion & Coalescing:** Newly grown heap segments are linked in ascending virtual address order with `BlockHeader` so adjacent growths inside `[KERNEL_HEAP_EXT_BASE, KERNEL_HEAP_EXT_BASE + 64 MiB)` coalesce into a single large free block (capable of satisfying multi-MiB contiguous file buffers), while non-contiguous arenas (`0x1000_0000` vs `0xFFFF_8900_0000_0000`) never mis-coalesce across address boundaries.
  * **Partial OOM Rollback:** If `pmm.allocZeroedPage()` returns `null` mid-growth, `growHeap` unmaps and frees every newly mapped page in that batch via `vmm.unmapKernelPage()` + `pmm.decRef()` and cleanly returns `false` / `error.OutOfMemory` without leaking physical frames.
  * **`isValidHeapPtr` & `resizeFn`:** `kfree` accepts pointers inside both `[KERNEL_HEAP_START, KERNEL_HEAP_START + 256 KiB)` and `[KERNEL_HEAP_EXT_BASE, heap_ext_top)`; `resizeFn` supports in-place shrinking and in-place forward growth into an immediately adjacent free block before falling back to allocator reallocation.

### 7.2 Dynamic `Task` Table & Deferred Stack Reclamation (`src/proc/task.zig`)

`TASK-024` eliminates `pub var tasks: [16]Task` and the static `1 MiB` `.bss` `task_kernel_stacks: [16][65536]u8` array:

* **Pointer-Stable Slot Table:** `var task_slots: std.ArrayListUnmanaged(?*Task) = .empty`. Each active task is individually heap-allocated (`*Task`), guaranteeing that holding `const cur = task.currentTask()` or `const parent = task.currentTask()` NEVER dangles if `task_slots` reallocates while spawning a new child (`fork` / `clone`).
* **Dynamic 64 KiB Kernel Stacks:** Each `Task` allocates its own `kernel_stack_base: ?[*]align(16) u8` (`KERNEL_STACK_SIZE = 65536` bytes) via `allocator.alignedAlloc(u8, .fromByteUnits(16), KERNEL_STACK_SIZE)`, setting `kernel_stack_top = @intFromPtr(base) + KERNEL_STACK_SIZE`.
* **Deferred Dead-Thread Stack Reclamation (`TaskState.DEAD_THREAD`):**
  * When a `CLONE_VM` thread exits (`sys_exit` or uncaught signal), the CPU is STILL executing on that thread's `64 KiB` kernel stack until the next context switch (`syscallEntry` / `resumeSyscallFrame`) reloads `%rsp` onto another task's stack.
  * Freeing a thread's `kernel_stack_base` or `*Task` while still running on it would cause a use-after-free stack corruption. Instead, exiting threads transition to `state = .DEAD_THREAD` (releasing their `AddressSpace` reference safely after `loadCr3(next_pml4)` or deferring cleanup until off-stack) and are reclaimed inside `task.reapDeadThreads()` strictly for slots where `idx != current_task_idx` (invoked from `allocTaskSlot()`, `scheduleNextOrWait()`, and `wait4`).
  * Normal non-thread processes transition to `.ZOMBIE` and have their `Task` + `kernel_stack_base` freed when reaped by `wait4` (`freeTaskSlot(idx)`), after switching away from any shared page tables.
* **Per-Task `/proc` Scratch Buffers:** Compact buffers (`proc_stat_buf`, `proc_status_buf`, `proc_cmdline_buf`) reside on `*Task` and are automatically freed on task reap.
* **Safe Accessor API:** External callers (`sys_proc.zig`, `sys_ipc.zig`, `sys_time.zig`, `mod.zig`, `futex.zig`, `tty.zig`, `procfs.zig`) iterate via `task.slotsSlice()`, `task.taskCount()`, `task.getTaskAt(idx)`, and `task.getSavedFrame(idx)` rather than fixed `[MAX_TASKS]` indexing.

### 7.3 Dynamic `AddressSpace` Pool (`src/mm/vma.zig`)

`TASK-024` removes `MAX_ADDRESS_SPACES = 16` from `src/mm/vma.zig`:

* **Dynamic Pool:** `var spaces: std.ArrayListUnmanaged(?*AddressSpace) = .empty` backed by an injected `std.mem.Allocator` (`initWithAllocator(alloc)` for host tests; `init()` defaults to `heap.allocator()` on freestanding kernels, plus `deinit()` for leak-free test teardown).
* **Pointer Stability & Lifecycle:** Each `*AddressSpace` (~3 KiB with `VmaTable`) is allocated individually on the kernel heap inside `allocSlot()` so `get(idx)` pointers remain valid across pool growth. On `release(as_idx)` when `ref_count` reaches `0`, the user PML4 is destroyed (`vmm.destroyUserPml4` strictly off-CR3), the `*AddressSpace` is destroyed via the pool allocator, and `spaces.items[idx]` is set to `null` for slot reuse.

---

## 8. File Descriptor Lifecycle

Each `Task` maintains a per-process file descriptor table (`fd_table: [MAX_OPEN_FILES]FdEntry`):

1. **Allocation:** `vfs.allocFd` assigns the lowest available non-negative descriptor index (`0, 1, 2, ...`).
2. **Standard Descriptors (`initTaskFdTable`):**
   * FD `0`: `stdin` (`CONSOLE_IN`, `CONSOLE_OPS`, `O_RDONLY`).
   * FD `1`: `stdout` (`CONSOLE_OUT`, `CONSOLE_OPS`, `O_WRONLY`).
   * FD `2`: `stderr` (`CONSOLE_ERR`, `CONSOLE_OPS`, `O_WRONLY`).
3. **Duplication (`dup`, `dup2`, `dup3`, `fcntl(F_DUPFD*)`):** Copies `FdEntry` (including `.ops`), clears or sets `cloexec` per flags, and invokes `entry.ops.?.retain(entry)` (falling back to `retainFd` compatibility hook for legacy entries) to increment pipe/socket/epoll reference counts.
4. **Execution & Exit Cleanup:** Descriptors marked `O_CLOEXEC` / `FD_CLOEXEC` are closed via `FileOps.close` during `execve`, and all remaining FDs are closed cleanly on task exit via `Task.closeAllFds`.

---

## 9. Host Unit Test Strategy (`src/host_tests.zig`)

Because Layer 2 (`src/io/stream.zig`, `src/fs/ops.zig`, `VfsTable`, `MountTable`, and `AddressSpace` pool) accepts an injected `std.mem.Allocator` without direct freestanding hardware dependencies, `zig build test` validates all core algorithms on the host with strict `std.testing.allocator` leak detection:

* **`ByteReader` / `ByteWriter` (`src/io/stream.zig`):** Partial underlying reads (`readFn` returning fewer bytes than requested), `takeByte` `error.EndOfStream`, `readAll`, `discard`, `writeAll` buffering and partial-write flushing, and `ShortWrite` error handling.
* **`MountTable` (`src/fs/ops.zig`):** Longest-prefix resolution (`"/"`, `"proc"`, `"mnt"`, boundary correctness where `"mnt2/x"` resolves to `"/"` rather than `"mnt"`), unmount, duplicate mount `-EBUSY`, and relative subpath extraction.
* **Dynamic `VfsTable` & Multi-MiB File Growth (`src/fs/vfs.zig`):** Creating `> 300` distinct nodes, looking up and listing entries via `readDirEntries64`, writing a `> 1.5 MiB` file in `4 KiB` chunks with content verification, truncating, unlinking, and passing `std.testing.allocator` zero-leak assertions on `deinit()`.
* **Dynamic `AddressSpace` Pool (`src/mm/vma.zig`):** Allocating `> 40` simultaneous `AddressSpace` instances (`> MAX_TASKS = 16`), verifying `retain`/`release` lifecycle, slot reuse, and passing `std.testing.allocator` zero-leak assertions on `deinit()`.
