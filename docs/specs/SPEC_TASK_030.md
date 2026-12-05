# Specification: TASK-030 -- Unikraft-Inspired VirtIO-FS Driver (FUSE-over-Virtqueue Host Directory Sharing)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Sections 8..10), synchronize `docs/architecture/VFS_SPECIFICATION.md` and `docs/architecture/INTERRUPT_MAP.md`, and draft `SPEC_TASK_030.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit FUSE 7.31 `extern struct` layouts (`FuseInHeader` 40B, `FuseOutHeader` 16B, `FuseAttr` 88B, `FuseEntryOut` 128B, `FuseAttrOut` 104B, `FuseDirent` 24B, `VirtioFsConfig` 40B), lock hierarchy (`LockRank.inode = 40` -> `LockRank.device = 55`), and dual-mode Modern VirtIO 1.0 PCI MSI-X Vector `53` IRQ safety.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` and Python 3 stdlib from scratch and pass Tier 0, Tier 1 host unit tests, Tier 2 QEMU host-directory sharing tests (`TASK-030`), and full cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, and FUSE wire `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, FUSE/libfuse, Unikraft, virtiofsd, QEMU, or any external repository.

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
| C / Wire struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` |
| Memory search | `std.mem.indexOf*` | `std.mem.find*` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-030`
* **Title:** Unikraft-Inspired VirtIO-FS Driver (FUSE-over-Virtqueue Host Directory Sharing)
* **Subsystem:** `drivers/virtio_fs` / `fs/fuse` / `fs/virtiofs` / `fs/vfs` / `fs/procfs` / `personality/linux`
* **Target Files to Create/Modify:**
  * `src/drivers/virtio_pci.zig` (Modify: add `VIRTIO_PCI_CONSOLE_MODERN = 0x1043` alongside `VIRTIO_PCI_FS_MODERN = 0x105A`)
  * `src/drivers/virtio_fs.zig` (New: dual-mode Modern VirtIO 1.0 PCI driver for native `0x105A` and cross-platform `0x1043` FUSE bridge on MSI-X Vector `53`)
  * `src/arch/x86_64/idt.zig` (Modify: route `apic.VIRTIO_FS_VECTOR` (Vector `53`) to `virtio_fs.onIrq()`)
  * `src/fs/fuse.zig` (New: clean-sheet FUSE 7.31 wire protocol `extern struct` codec, errno translation, and `FuseTransport` vtable)
  * `src/fs/virtiofs.zig` (New: Layer 2 `VirtioFsClient` + kernel mount adapter, `VIRTIOFS_FILE_OPS`, `VIRTIOFS_VFS_OPS`, `TicketSpinLock(.inode)`)
  * `src/fs/vfs.zig` (Modify: add `FdKind.VIRTIOFS_FILE = 14`)
  * `src/fs/epoll.zig` (Modify: include `.VIRTIOFS_FILE` in `queryFdMask`)
  * `src/fs/procfs.zig` (Modify: render `virtiofs` tag in `/proc/mounts` and publish `/proc/virtiofs` telemetry)
  * `src/personality/linux/sys_fs.zig` (Modify: dispatch `mount`/`umount2` for `"virtiofs"`, simultaneous `ext2` + `virtiofs` mounts, cross-mount `-EXDEV`, and POSIX file/dir/symlink/rename/truncate/sync syscalls across `virtiofs`)
  * `src/main.zig` (Modify: initialize `virtio_fs` on boot and add `TaskId.TASK_030`)
  * `src/host_tests.zig` (Modify: add FUSE ABI assertions and full `VirtioFsClient` unit tests via `MockFuseServer`)
  * `tools/tinux_virtiofsd.py` (New: clean-sheet Python 3 stdlib FUSE 7.31 host directory daemon for QEMU testing)
  * `src/user/virtiofs_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger testing host sharing + simultaneous `ext2`)
  * `scripts/verify_qemu.sh` (Modify: build `/bin/virtiofs_test`, run `tinux_virtiofsd.py` for `TASK-030`, verify guest/host mutations directly on host folder)
* **Read-Only Reference Files:**
  * `src/drivers/virtio_blk.zig`
  * `src/fs/ext2.zig`
  * `src/fs/ops.zig`
  * `src/sync/spinlock.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Updated: Section 1.1 Framekernel boundaries, Section 8 FUSE 7.31 Wire Protocol Codec `src/fs/fuse.zig`, Section 9 Dual-Mode Modern VirtIO 1.0 `virtio-fs` Driver `src/drivers/virtio_fs.zig` & `VirtioFsClient` `src/fs/virtiofs.zig`, and Section 10 Tier 1/Tier 2 verification strategy)
  * `docs/architecture/VFS_SPECIFICATION.md` (Updated: added `FdKind.VIRTIOFS_FILE = 14`, `VIRTIOFS_FILE_OPS`, `VIRTIOFS_VFS_OPS`, simultaneous `ext2` + `virtiofs` mount routing, and `/proc/virtiofs`)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: bound Vector `53` MSI-X/IOAPIC entry actively to `virtio_fs.onIrq()`)
* **Normative Public Specifications:**
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Sections 2.7 Split Virtqueues, 4.1 VirtIO Over PCI Bus, 5.3 Console Device, 5.11 File System Device)
  * Linux FUSE Kernel-User ABI Protocol Specification v7.31 (`FUSE_INIT`, `FUSE_LOOKUP`, `FUSE_GETATTR`, `FUSE_SETATTR`, `FUSE_CREATE`, `FUSE_OPEN`, `FUSE_READ`, `FUSE_WRITE`, `FUSE_FLUSH`, `FUSE_RELEASE`, `FUSE_FSYNC`, `FUSE_MKDIR`, `FUSE_UNLINK`, `FUSE_RMDIR`, `FUSE_RENAME2`, `FUSE_SYMLINK`, `FUSE_READLINK`, `FUSE_OPENDIR`, `FUSE_READDIR`, `FUSE_RELEASEDIR`, `FUSE_DESTROY`)
  * POSIX.1-2024 (IEEE Std 1003.1) file, directory, symlink, atomic rename, truncation, and error semantics (`-EXDEV`, `-ELOOP`, `-EBUSY`, `-ENOTEMPTY`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and Python 3 stdlib based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, libfuse, Unikraft, virtiofsd, QEMU, or any external repository.

---

## 3. FUSE 7.31 ABI & VirtIO-FS Driver Contracts

1. **Vector & Lock Hierarchy:**
   * `apic.VIRTIO_FS_VECTOR = 53` triggers `virtio_fs.onIrq()`, acquiring `drv_lock: IrqSpinLock(.device)` (`LockRank = 55`) and issuing `apic.sendEoi()`.
   * `src/fs/virtiofs.zig` protects FUSE client buffers and handle state under `virtiofs_lock: TicketSpinLock(.inode)` (`LockRank = 40`). `waitForCompletion` sleeps via `sti; hlt; cli` when `lock_rank_top < LockRank.device`, strictly preserving lock rank monotonicity.
2. **Simultaneous Mount Coexistence (`MountTable`):**
   * `virtiofs` mounts at `/mnt/host` without disturbing an active `/mnt/ext2` mount; longest-prefix routing in `sys_fs.resolveUserTarget` directs each operation to the matching backend cleanly and returns `-EXDEV` on cross-filesystem `rename`/`renameat`/`renameat2`.
3. **Cross-Platform Host Daemon (`tools/tinux_virtiofsd.py`):**
   * Enforces path confinement inside `--root`, maps host errors explicitly to Linux x86_64 errno values, uses a single persistent chardev socket connection per QEMU run, and runs automatically during `./scripts/verify_qemu.sh TASK-030`.

---

## 4. Verification Harness & Pass Criteria

### 4.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-030
./scripts/verify_qemu.sh TASK-030 30
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-030 30
```

### 4.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `10/10`.
* `zig build test --summary all`: zero failures, zero allocator leaks (`MockFuseServer` FUSE RPC tests pass).
* `verify_qemu.sh TASK-030 30`:
  * Serial output includes `[TINUX_VFS_DRV]`, `/proc/virtiofs` telemetry, `[TINUX_VIRTIOFS] FUSE-over-VirtIO host directory sharing, MSI-X Vector 53 & VFS integration verified!`, and `[TINUX_TEST] PASS: TASK-030`.
  * Host verification confirms created/modified/truncated/renamed files directly on the shared host directory.
