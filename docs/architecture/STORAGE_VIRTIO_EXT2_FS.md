# Tinux Stage C Architecture: Modern VirtIO 1.0, Ext2 & VirtIO-FS

> **Document Status:** ACTIVE DESIGN SPECIFICATION (`TASK-028` .. `TASK-030`)
> **Stage Scope:** Unified DMA Allocator, PCIe/MSI-X Capabilities, Modern VirtIO 1.0 Transport, IRQ-Driven Multi-Sector Block I/O (`TASK-028`), Original Read/Write `ext2` & Block Cache (`TASK-029`), and FUSE-over-Virtqueue `virtio-fs` (`TASK-030`).
> **Originality:** Written completely from scratch in Zig `0.17.1` from public specifications only. Zero code, headers, or comments are copied from external repositories.

---

## 1. Overview, Layering & Originality Provenance

Phase 1 established polled VirtIO-Block (`TASK-015`, Device ID `0x1001`) and polled VirtIO-Net (`TASK-017`, Device ID `0x1000`) over legacy PCI I/O BAR0 using static lower-half `.bss` buffers and `tarfs` snapshots. Stage C upgrades the storage and device foundation to modern VirtIO 1.0 MMIO-capability transport, MSI-X interrupt delivery, cache-coherent DMA allocation, persistent `ext2`, and host-shared `virtio-fs`.

### 1.1 Framekernel Boundary Mapping

| Kernel Layer | Modules | Responsibilities | Testability |
| :--- | :--- | :--- | :--- |
| **Layer 1: Audited Hardware TCB** | `src/mm/pmm.zig`, `src/mm/vmm.zig`, `src/mm/dma.zig`, `src/drivers/pci.zig`, `src/drivers/virtio_pci.zig`, `src/drivers/virtqueue.zig`, `src/drivers/virtio_blk.zig`, `src/drivers/virtio_fs.zig` | Contiguous frame alloc/free, upper-half uncached MMIO mapping, PCI config & MSI-X programming, MMIO register barriers, DMA ring descriptor submission, Vector `51` (`virtio_blk`) & Vector `53` (`virtio_fs`) IRQ completion | Privileged x86_64 execution (`TASK-028` / `TASK-030` QEMU suites) + pure helpers exported to Layer 2 |
| **Layer 2: Pure Host-Testable Core** | Pure helpers inside `pmm`, `dma`, `pci`, `virtqueue`, plus `src/fs/blk_cache.zig` (`TASK-029`), `src/fs/ext2.zig` (`TASK-029`), `src/fs/fuse.zig` (`TASK-030`), and `src/fs/virtiofs.zig` (`TASK-030`) | `pmm.findContiguousFreeRun`, `dma.DmaSlotPool`, `pci.decodeBarSize`, `pci.encodeMsiAddress`/`Data`, `virtqueue.computeSplitRingLayout`, `virtqueue.VirtqueueState`, `BlockCache` LRU/dirty-writeback, `Ext2Fs` superblock/group/inode/indirect/dir/symlink/rename over `BlockDevice`, FUSE 7.31 codec & `VirtioFsClient` over `FuseTransport` | Native host unit tests (`zig build test --summary all` via `RamBlockDevice`, `MockFuseServer` + `std.testing.allocator`) |
| **Layer 3: Linux ABI Personality** | `src/uapi/{linux,errno}.zig`, `src/personality/linux/{sys_fs,mod}.zig`, `src/fs/procfs.zig` | `/dev/vda` block I/O, simultaneous `ext2` & `virtiofs` mount/unmount (`mount`, `umount2`), file/dir/symlink/rename/truncate/pwrite64/fsync/fdatasync syscalls, `/proc/virtio`, `/proc/mounts`, `/proc/ext2`, `/proc/virtiofs` telemetry | Ring 3 challengers & Linux syscall parity |

### 1.2 Normative Public Specifications

1. **OASIS Virtual I/O Device (VirtIO) Specification v1.2** (Sections 2.1, 2.7, 3.1, 4.1, 5.2, 5.3, 5.11).
2. **PCI Local Bus Specification Rev 3.0 & MSI-X Engineering Change Notice (ECN)** (Configuration Header, 64-bit BAR Sizing, Capability List Walking, MSI-X Table & PBA).
3. **Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A** (Chapter 10: Local APIC, IOAPIC, MSI Message Address/Data Format, Page-Level Cache Disable `PCD`/`PWT`).
4. **POSIX.1-2024 (IEEE Std 1003.1)** (`pread`, `pwrite`, `lseek`, `fsync`, `mount` I/O contracts).
5. **Second Extended Filesystem (`ext2`) Disk Format Specification** (`TASK-029`).
6. **FUSE 7.31 Kernel-User Wire Protocol Specification** (`TASK-030`).

---

## 2. Contiguous Physical Memory, MMIO Aperture & Unified DMA (`pmm`, `vmm`, `dma`)

### 2.1 Contiguous Multi-Page PMM Allocation (`src/mm/pmm.zig`)

VirtIO split rings larger than 1 page (or multi-page DMA staging buffers up to `64 KiB` = `16` pages) require physically contiguous RAM frames:

* Pure host-testable scanner:
  ```zig
  pub fn findContiguousFreeRun(
      bitmap: []const u8,
      total_pages: usize,
      num_pages: usize,
      start_page: usize,
  ) ?usize
  ```
  * Rejects `num_pages == 0` or runs exceeding `total_pages`.
  * Scans forward from `start_page` across `0..total_pages` for `num_pages` consecutive `0` bits in `bitmap` and returns the starting physical page index.
* PMM API under `pmm_lock` (`LockRank.pmm = 70`):
  * `pmm.allocContiguousPages(num_pages: usize) ?usize`: marks all `[first_page .. first_page + num_pages)` bitmap bits `= 1`, sets `refcounts[*] = 1`, decrements `free_pages_count` by `num_pages`, returns `first_page * PAGE_SIZE`.
  * `pmm.allocZeroedContiguousPages(num_pages: usize) ?usize`: allocates contiguous frames and zeroes `[0 .. num_pages * PAGE_SIZE)` through `vmm.physToKernelVirt`.
  * `pmm.freeContiguousPages(phys_addr: usize, num_pages: usize) void`: releases each frame via `decRef` rules cleanly.

### 2.2 Dedicated Upper-Half PCI MMIO Aperture (`src/mm/vmm.zig`)

Modern VirtIO 1.0 devices place `COMMON_CFG`, `NOTIFY_CFG`, `ISR_CFG`, and `DEVICE_CFG` in PCI Memory BARs above `0xC000_0000` (often `0xFE00_0000` or 64-bit BARs above 4 GiB), outside low identity-mapped RAM:

* Virtual aperture base: **`KERNEL_MMIO_BASE = 0xFFFF_8A00_0000_0000`** (PML4 index **`276`**), `KERNEL_MMIO_MAX_BYTES = 256 MiB` (`0x1000_0000`).
* In `vmm.init()`, pre-allocate a supervisor-only PDPT at `kpml4.entries[276]` (`PTE_PRESENT | PTE_WRITABLE`, NO `PTE_USER`), mirroring `KERNEL_HEAP_EXT_PML4_IDX (274)`. Because `createFreshUserPml4()` copies `pml4.entries[256..511]`, every process CR3 automatically sees all PCI MMIO BAR mappings without per-process page-table sync!
* Allocation & mapping entrypoint guarded by `mmio_lock` (`LockRank.mmio = 62`):
  ```zig
  pub fn mapMmioRange(phys_addr: u64, size_bytes: usize) ?usize
  ```
  * Computes `page_off = phys_addr & 0xFFF`, `phys_aligned = phys_addr & ~@as(u64, 0xFFF)`, and `span = alignForward(usize, page_off + size_bytes, PAGE_SIZE)`.
  * Reserves `[cursor .. cursor + span)` inside `[KERNEL_MMIO_BASE .. KERNEL_MMIO_BASE + KERNEL_MMIO_MAX_BYTES)`.
  * Maps each 4 KiB page using **`PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | PTE_WRITE_THROUGH`** (supervisor-only, strictly uncached UC/WT).
  * Returns `virt_base + @as(usize, @intCast(page_off))`. On partial allocation failure, unmaps rolled-back pages cleanly.

### 2.3 Unified DMA Allocator & Barriers (`src/mm/dma.zig`)

`src/mm/dma.zig` centralizes physically contiguous DMA allocations so VirtIO drivers never invent ad-hoc `.bss` buffers:

```zig
pub const DmaRegion = struct {
    phys: u64 = 0,
    virt: usize = 0,
    bytes: usize = 0,
    num_pages: usize = 0,
};

pub const DmaStats = struct {
    total_allocs: u64 = 0,
    total_frees: u64 = 0,
    active_regions: u64 = 0,
    active_pages: u64 = 0,
    peak_pages: u64 = 0,
};
```

* **`allocCoherent(bytes: usize) ?DmaRegion`:** rounds up `num_pages = alignForward(@max(bytes, 1), PAGE_SIZE) / PAGE_SIZE`, calls `pmm.allocZeroedContiguousPages(num_pages)`, computes `virt = vmm.physToKernelVirt(phys)` (`HHDM` when active), updates `DmaStats` under `dma_lock` (`LockRank.device` or atomic stats without violating `.pmm`), and returns zeroed coherent DMA memory.
* **`freeCoherent(region: DmaRegion) void`:** returns pages via `pmm.freeContiguousPages(@intCast(region.phys), region.num_pages)` and decrements `active_regions` / `active_pages`.
* **`DmaSlotPool(comptime N: usize, comptime SlotType: type)`:** pure host-testable fixed-capacity index allocator managing cache-line-aligned (`align(64)`) small DMA objects (request headers and 1-byte device status words) inside a backing buffer or `DmaRegion`, tracking free bitmap and double-free prevention.
* **Memory Ordering Barriers:**
  * On x86_64 freestanding: `readBarrier()` -> `asm volatile ("lfence" ::: .{ .memory = true })`, `writeBarrier()` -> `sfence`, `fullBarrier()` -> `mfence`.
  * On host tests: `@fence(.seq_cst)`.

---

## 3. PCI Capability Discovery, 64-Bit BAR Sizing & MSI-X (`src/drivers/pci.zig`)

### 3.1 Width-Aware PCI Config Access & BAR Decoding

Extend `src/drivers/pci.zig` beyond 32-bit `readConfig32`/`writeConfig32`:

* `readConfig8`, `readConfig16`, `writeConfig16` using aligned 32-bit `0x0CF8`/`0x0CFC` cycles.
* `PciBarKind`: `.none`, `.io`, `.mmio32`, `.mmio64`.
* `PciBar`: `{ index: u8, kind: PciBarKind, base: u64, size: u64 }`.
* Pure host-testable **`decodeBarSize(mask_lo: u32, mask_hi: u32, is_io: bool, is_64bit: bool) u64`**:
  * Masks flags (`~0x3` for I/O, `~0xF` for MMIO), zeroes upper masked bits to preserve exact region length via two's complement `~size_mask +% 1`.
* `readBar(bus, slot, func, bar_idx)`: preserves PCI Command register, clears Memory/I/O decode temporarily during BAR size probing (PCI Local Bus Spec 3.0 Sec 6.2.5.1), writes `0xFFFF_FFFF` (and second BAR slot if `.mmio64`), reads size mask, restores original BAR values, and restores Command decode bits cleanly.

### 3.2 Capability List Traversal & MSI-X Programming

Per PCI 3.0 Sec 6.7 and MSI-X ECN:

* Check PCI Status register (`0x06`) bit 4 (`0x0010`); if set, read `CapPtr` (`0x34`) `& 0xFC`.
* Walk linked capability list up to `MAX_CAP_HOPS = 48` hops (loop guard against corrupt hardware lists) visiting `PCI_CAP_ID_MSI (0x05)`, `PCI_CAP_ID_VENDOR (0x09)`, and `PCI_CAP_ID_MSIX (0x11)`.
* Pure Intel SDM Vol. 3A Sec 10.11 encoders:
  ```zig
  pub fn encodeMsiAddress(dest_apic_id: u8) u32 {
      return 0xFEE0_0000 | (@as(u32, dest_apic_id) << 12);
  }
  pub fn encodeMsiData(vector: u8) u32 {
      return @as(u32, vector);
  }
  ```
* `initMsix(dev, mmio_mapper)`: maps the MSI-X table BAR slice (BIR `0..5`, `table_offset`, `table_size * 16`), masks all entries initially, sets `MSI-X Enable (bit 15)` in `msg_ctrl` while clearing `Function Mask (bit 14)`, and sets PCI Command bit 10 (`Interrupt Disable = 1`) so legacy INTx lines stay quiet when MSI-X is active.
* `programMsixEntry(msix, entry_idx, dest_apic_id, vector)`: writes `msg_addr_lo`, `msg_addr_hi = 0`, `msg_data`, clears `vector_ctrl` bit 0 (unmask), and issues a full memory barrier.

### 3.3 Milestone-Safe IRQ Policy

| Boot Mode | `apic.isIoapicActive()` | VirtIO-Block Interrupt Strategy | Regression Guarantee |
| :--- | :---: | :--- | :--- |
| **`TASK-025` .. `TASK-028+`** | `true` | Prefer **MSI-X** targeting BSP LAPIC ID `0` on dedicated IDT **Vector `51`** (disable PCI Command INTx bit 10). If device lacks MSI-X capability, fall back to IOAPIC level-triggered/active-low `dev.irq_line` -> Vector `51` (`apic.encodeIoapicRedir(51, bsp, false, true, true)`). | True interrupt-driven completion; zero polling CPU burn |
| **`TASK-015` .. `TASK-024`** | `false` | Keep MSI-X disabled; use synchronous bounded `used_idx` polling when IOAPIC is inactive (`TASK-015..024`). | Zero change to legacy PIC-only boot stages |

---

## 4. Modern VirtIO 1.0 PCI Transport & Split Virtqueues (`virtio_pci.zig`, `virtqueue.zig`)

### 4.1 Device Discovery & Capability Layout (`src/drivers/virtio_pci.zig`)

Per OASIS VirtIO 1.2 Section 4.1:

* Supports both **Transitional** PCI IDs (`0x1000` Net, `0x1001` Block, subsystem/modern caps optional) and **Pure Modern** PCI IDs (`0x1041` Net, `0x1042` Block, `0x105A` VirtIO-FS).
* Scans all `PCI_CAP_ID_VENDOR (0x09)` capabilities where `cap_len >= 16`, extracting:
  * `VIRTIO_PCI_CAP_COMMON_CFG (1)` -> maps `VirtioPciCommonCfg` MMIO struct
  * `VIRTIO_PCI_CAP_NOTIFY_CFG (2)` -> maps doorbell MMIO window + records `notify_off_multiplier: u32` (`cap_off + 16`)
  * `VIRTIO_PCI_CAP_ISR_CFG (3)` -> maps 1-byte ISR status MMIO window
  * `VIRTIO_PCI_CAP_DEVICE_CFG (4)` -> maps device-specific config window (capacity/features)
* Transport mode selection:
  * If `COMMON_CFG` and `NOTIFY_CFG` capabilities are found -> **Modern VirtIO 1.0 MMIO Mode**.
  * Otherwise, if BAR0 is I/O -> **Legacy PCI I/O Fallback** (preserves compatibility with legacy-only configs).

### 4.2 Exact 56-Byte `VirtioPciCommonCfg` Layout (VirtIO 1.2 Sec 4.1.4.3)

All 64-bit queue ring addresses use explicit 32-bit `_lo`/`_hi` fields to guarantee 32-bit MMIO bus writes (per VirtIO 1.2 Sec 4.1.3.1):

```zig
pub const VirtioPciCommonCfg = extern struct {
    device_feature_select: u32,
    device_feature: u32,
    driver_feature_select: u32,
    driver_feature: u32,
    config_msix_vector: u16,
    num_queues: u16,
    device_status: u8,
    config_generation: u8,
    queue_select: u16,
    queue_size: u16,
    queue_msix_vector: u16,
    queue_enable: u16,
    queue_notify_off: u16,
    queue_desc_lo: u32,
    queue_desc_hi: u32,
    queue_driver_lo: u32,
    queue_driver_hi: u32,
    queue_device_lo: u32,
    queue_device_hi: u32,

    comptime {
        std.debug.assert(@sizeOf(VirtioPciCommonCfg) == 56);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "device_status") == 20);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_select") == 22);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_enable") == 28);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_desc_lo") == 32);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_device_hi") == 52);
    }
};
```

### 4.3 Mandatory Modern Initialization Sequence (VirtIO 1.2 Sec 3.1.1)

1. Reset device: write `0` to `device_status`, then poll until reading `device_status == 0` (bounded timeout).
2. Write `VIRTIO_STATUS_ACKNOWLEDGE (1)`.
3. Write `VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER (3)`.
4. Negotiate 64-bit features:
   * Select `device_feature_select = 0`, read low 32 device features, intersect supported driver features, write `driver_feature_select = 0` & low features.
   * Select `device_feature_select = 1`, read high 32 features, verify **`VIRTIO_F_VERSION_1` (bit 0 of word 1 = overall bit 32)** is offered and accept it cleanly.
5. Set `VIRTIO_STATUS_FEATURES_OK (8)` in `device_status`, re-read `device_status`, and abort (`FAILED`) if hardware cleared `FEATURES_OK`.
6. Read `config_generation` around device-config reads (retrying until generation matches before & after reading 64-bit `capacity`).
7. Configure MSI-X if enabled: write `config_msix_vector = 0` (or `NO_VECTOR = 0xFFFF` if unused) and read back `!= 0xFFFF`.
8. Setup Queue `q_idx`: write `queue_select`, read `queue_size` (clamp to `<= 256`, verify power-of-2), allocate `DmaRegion`, program `queue_desc_{lo,hi}`, `queue_driver_{lo,hi}`, `queue_device_{lo,hi}`, write `queue_msix_vector = 0` (when MSI-X active) and verify `!= 0xFFFF`, read `queue_notify_off`, issue `fullBarrier()`, write `queue_enable = 1`.
9. Set `VIRTIO_STATUS_DRIVER_OK (4)`.
10. Notify queue doorbell at `notify_base + queue_notify_off * notify_off_multiplier` using 16-bit write of `q_idx`.

### 4.4 Split Virtqueue Manager (`src/drivers/virtqueue.zig`)

`virtqueue.zig` provides a device-independent Split Virtqueue (VirtIO 1.2 Sec 2.7) usable by `virtio-blk` (`TASK-028`), `virtio-fs` (`TASK-030`), and `virtio-net` (`TASK-031`):

* Pure ring layout calculator `computeSplitRingLayout(queue_size: u16, device_ring_align: usize) SplitRingLayout`:
  * Computes byte offsets and total bytes for Descriptor Table (`16 * q`), Available Ring (`6 + 2 * q`), and Used Ring (aligned to `device_ring_align`: `4` for VirtIO 1.0 modern, `4096` for legacy compatibility).
* Descriptor allocator + ring state (`VirtqueueState`):
  * Free descriptor list `free_head`, `num_free`, `shadow_next[256]`, `last_used_idx`.
  * `submitChain(segments: []const DescSegment) !u16`: allocates `segments.len` descriptors atomically, links `.NEXT` and `.WRITE` flags, writes head index to `avail.ring[avail_idx % q]`, executes `writeBarrier()`, increments `avail.idx`, executes `fullBarrier()`, returns descriptor head ID.
  * `popUsed() ?VirtqUsedElem`: executes `readBarrier()` after checking `last_used_idx != used.idx`, pops element, advances `last_used_idx +% 1`.
  * `freeChain(head_id: u16) void`: walks chain up to `queue_size` steps returning all descriptors to the free stack.

---

## 5. IRQ-Driven Multi-Sector VirtIO-Block Driver, SMP Locking & `/proc/virtio`

### 5.1 Lock Ordering Invariant (`src/sync/spinlock.zig`)

Extend `LockRank` cleanly without changing any existing relative order:

* `.device = 55` (strictly between `.ipc_or_sock = 50` and `.runqueue = 60`): guards `blk_lock` in `src/drivers/virtio_blk.zig` (and future `virtio-fs` / `virtio-net` queues).
* `.mmio = 62` (strictly between `.runqueue = 60` and `.kheap = 65`): guards `mmio_lock` in `src/mm/vmm.zig`.
* **Deadlock-Freedom Rule:** `blk_lock` MUST NEVER be held while waiting (`sti; hlt; cli` or `pause` spin) and MUST NEVER invoke `vfs`/`kheap`/`pmm` allocators inside IRQ context.

### 5.2 Multi-Request Inflight Queue & Zero-Lost-Wakeup Completion

* Support up to `MAX_INFLIGHT = 16` concurrent block requests indexed by request slot `0..15`, each owning:
  * Cache-line-aligned DMA header (`VirtioBlkReqHeader`, `16` bytes) + DMA status byte (`1` byte) allocated via `DmaRegion` / `DmaSlotPool`.
  * `done: std.atomic.Value(bool)`, `status: u8`, `in_use: bool`, and `head_desc_id: u16` mapped back in `desc_to_slot[256]`.
* Scatter-gather data transfers:
  * Supports multi-sector transfers `readSectors(start_sector, dst)` / `writeSectors(start_sector, src)` up to `MAX_RW_CHUNK = 64 KiB` (`128` sectors) using coherent DMA bounce buffer (`DmaRegion` `16` pages = `64 KiB`) + multi-sector descriptor chains, plus `flush()` (`VIRTIO_BLK_T_FLUSH`, feature bit `9`).
  * Preserves exact Phase 1 signatures `rwSector`, `readBytes`, `writeBytes` (`BLKDEV_OPS` in `sys_fs.zig` gets multi-sector throughput automatically).
* **Vector `51` Handler (`virtio_blk.onIrq()` via `idt.zig`):**
  1. Acquires `blk_lock` (or `IrqSpinLock(.device)`).
  2. Drains all newly completed `VirtqUsedElem` entries from Used Ring via `vq.popUsed()`, retrieves `slot_idx = desc_to_slot[elem.id]`, calls `vq.freeChain(@truncate(elem.id))`, stores `slots[slot_idx].status`, updates `requests_completed`, and executes `slots[slot_idx].done.store(true, .release)`.
  3. Increments `irq_count += 1` (if MSI-X or ISR bit asserted).
  4. Releases `blk_lock`.
  5. Calls `apic.sendEoi()` (mandatory EOI on Local APIC for Vector `51`).
* **Interrupt-Safe Wait Loop (Zero Lost Wakeup):**
  * After doorbell notify: release `blk_lock`.
  * If MSI-X / IRQ mode is active:
    * On CPU `0` (MSI-X destination CPU, when `cpu.lock_rank_top == 0` and interrupts were enabled at entry): execute loop checking `if (slot.done.load(.acquire)) break;` with `IF == 0`, followed atomically by `sti; hlt; cli` (x86 `sti` interrupt shadow guarantees Vector `51` cannot fire between the `done` load and `hlt`, while the 100 Hz LAPIC timer tick guarantees periodic wakeup if timeout bounds apply).
    * On peer CPUs (`cpu_id != 0`): loop `if (slot.done.load(.acquire)) break; sti; pause; cli;` so APs stay responsive to TLB shootdowns (`Vector 50`) while observing completion in microseconds after BSP handles Vector `51`.
  * In legacy polling mode (`!apic.isIoapicActive()`, `TASK-015..024`): poll `vq.popUsed()` directly with `io.cpuRelax()` without relying on Vector `51`.

### 5.3 `/proc/virtio` Telemetry Node (`src/fs/procfs.zig`)

Expose live driver & DMA allocator diagnostics in `/proc/virtio` (`S_IFREG | 0o444`, refreshed in `procfs.refreshDynamicNodes()`):

```text
device: virtio-blk (/dev/vda)
transport: virtio-1.0-modern | virtio-legacy-io
irq_mode: msix-vec51 | ioapic-intx-vec51 | polling
queue_size: 256
capacity_sectors: 8192
irq_count: 142
requests_completed: 142
sectors_read: 512
sectors_written: 128
dma_allocs: 4
dma_frees: 0
dma_active_regions: 4
dma_active_pages: 21
```

---

## 6. Generic Block Buffer Cache (`src/fs/blk_cache.zig`)

Starting in `TASK-029`, persistent filesystems sit above a generic hardware-agnostic block buffer cache backed by the injected allocator (`heap.allocator()` in kernel builds; `std.testing.allocator` in host unit tests).

### 6.1 Abstract `BlockDevice` Interface

Decoupling the cache from `virtio_blk` lets Layer 2 (`BlockCache` and `Ext2Fs`) execute identically in QEMU and in native host unit tests (`RamBlockDevice`):

```zig
pub const BlockDevice = struct {
    ctx: *anyopaque,
    readBlocks: *const fn (ctx: *anyopaque, sector_start: u64, dst: []u8) bool,
    writeBlocks: *const fn (ctx: *anyopaque, sector_start: u64, src: []const u8) bool,
    flush: *const fn (ctx: *anyopaque) bool,
    capacityBytes: *const fn (ctx: *anyopaque) u64,
};
```

In kernel mode, the `ext2` mount adapter binds `BlockDevice` directly to `virtio_blk.readSectors`, `virtio_blk.writeSectors`, `virtio_blk.flush`, and `virtio_blk.getCapacityBytes` (converting filesystem block indices to 512-byte LBA sectors via `block_num * (block_size / 512)`).

### 6.2 `CacheEntry`, `CacheStats` & Pin-Safe LRU Policy

```zig
pub const CacheEntry = struct {
    valid: bool = false,
    dirty: bool = false,
    pin_count: u32 = 0,
    block_num: u64 = 0,
    last_used_seq: u64 = 0,
    data: [4096]u8 = @splat(0),
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    writebacks: u64 = 0,
    dirty_count: usize = 0,
    capacity: usize = 0,
};
```

* **Lifecycle & API (`BlockCache`):**
  * `init(allocator, dev, block_size, max_slots) !BlockCache` (`block_size` in `{1024, 2048, 4096}`, default kernel `max_slots = 64` -> `~256 KiB` dynamically allocated on mount, freed cleanly on `deinit()`).
  * `acquire(block_num) !*CacheEntry`: returns existing slot on hit (increments `hits` and `pin_count`), or selects a free or unpinned (`pin_count == 0`) LRU victim slot (writing back if `dirty`, incrementing `evictions`/`writebacks`), reads `[0..block_size]` from `BlockDevice`, pins it (`pin_count = 1`), and updates `last_used_seq`. Returns `Errno.EBUSY` if every slot is currently pinned, or `Errno.EIO` if device I/O fails.
  * `acquireZeroed(block_num) !*CacheEntry`: prepares a newly allocated filesystem block in cache filled with `0x00` without issuing an unnecessary disk read, marks it `valid = true`, `pin_count = 1`.
  * `markDirty(entry)` / `release(entry)`: marks modified buffer dirty and decrements `pin_count`.
  * `flushAll() !void`: sorts or iterates dirty entries in ascending `block_num` order (sequential disk seek locality), writes each dirty block through `BlockDevice.writeBlocks`, clears `.dirty`, and calls `BlockDevice.flush()` once at the end.
  * `invalidateAll() void`: discards cached slots on clean unmount after `flushAll()`.
  * `getStats() CacheStats`: returns live hit/miss/eviction/writeback/dirty counters for `/proc/ext2`.

### 6.3 SMP Lock Ordering Proof (`LockRank.inode`)

`src/fs/ext2.zig` protects filesystem metadata and its active `BlockCache` under a single non-IRQ lock:

* **`ext2_lock: spinlock.TicketSpinLock = .init(.inode)` (`LockRank.inode = 40`).**
* Strict ascending lock hierarchy across all storage call paths:
  * `ext2_lock (.inode = 40)` -> `virtio_blk.blk_lock (.device = 55)` -> `heap_lock (.kheap = 65)` / `pmm_lock (.pmm = 70)` -> `serial_lock (.console = 80)`.
* **Interrupt-Safety Proof:**
  * `ext2_lock` is a `TicketSpinLock` (`IF` stays `1` on waiting CPUs) and is **never** acquired in interrupt context (`idt.zig`, timer, LAPIC, Vector `51`).
  * Therefore, when one core holds `ext2_lock` inside a synchronous `virtio_blk` transfer (`waitForSlot` -> `sti; hlt; cli` at `lock_rank_top == 1` only containing `.inode (40) < .device (55)`), Vector `51` (`virtio_blk.onIrq()`, acquiring `blk_lock (.device = 55)`) and Vector `50` (TLB shootdowns) run cleanly with zero deadlock and zero lost wakeups.

---

## 7. Original Read/Write `ext2` Filesystem Driver (`src/fs/ext2.zig`)

Derived strictly from the public Second Extended Filesystem (`ext2`) Disk Format Specification and POSIX.1-2024 without external code reuse.

### 7.1 On-Disk `extern struct` Layouts (Little-Endian)

1. **`Ext2Superblock` (`1024` bytes at byte offset `1024`):**
   * Key verified offsets: `s_inodes_count@0`, `s_blocks_count@4`, `s_r_blocks_count@8`, `s_free_blocks_count@12`, `s_free_inodes_count@16`, `s_first_data_block@20` (`1` for `1024`-byte blocks, `0` for `2048`/`4096`), `s_log_block_size@24` (`0..2`), `s_blocks_per_group@32`, `s_inodes_per_group@40`, `s_mtime@44`, `s_wtime@48`, `s_mnt_count@52`, `s_max_mnt_count@54`, `s_magic@56` (`0xEF53`), `s_state@58` (`1 = EXT2_VALID_FS`, `2 = EXT2_ERROR_FS`), `s_rev_level@76`, `s_first_ino@84` (`11` in Rev >= 1), `s_inode_size@88` (`128` or `256`), `s_feature_compat@92`, `s_feature_incompat@96` (`EXT2_FEATURE_INCOMPAT_FILETYPE = 0x0002`), `s_feature_ro_compat@100` (`SPARSE_SUPER = 0x0001`, `LARGE_FILE = 0x0002`).
   * Unsupported incompatible feature bits (`s_feature_incompat & ~SUPPORTED_INCOMPAT != 0`) are rejected cleanly at mount (`Errno.EINVAL`).
   * Comptime ABI checks: `@sizeOf(Ext2Superblock) == 1024`, `@offsetOf(..., "s_magic") == 56`, `@offsetOf(..., "s_rev_level") == 76`, `@offsetOf(..., "s_inode_size") == 88`, `@offsetOf(..., "s_feature_incompat") == 96`.
2. **`Ext2GroupDesc` (`32` bytes per group, starting at block `s_first_data_block + 1`):**
   * `bg_block_bitmap@0`, `bg_inode_bitmap@4`, `bg_inode_table@8`, `bg_free_blocks_count@12`, `bg_free_inodes_count@14`, `bg_used_dirs_count@16`, padding/reserved to `32` bytes (`@sizeOf(Ext2GroupDesc) == 32`).
3. **`Ext2Inode` (`128` bytes base struct; indexed on disk with stride `sb.s_inode_size >= 128`):**
   * `i_mode@0 (u16)`, `i_uid@2 (u16)`, `i_size@4 (u32)`, `i_atime@8`, `i_ctime@12`, `i_mtime@16`, `i_dtime@20`, `i_gid@24 (u16)`, `i_links_count@26 (u16)`, `i_blocks@28 (u32)` (strictly counted in 512-byte sectors!), `i_flags@32`, `i_block@40 ([15]u32)`, `i_generation@100`, `i_size_high@108 (u32)` (`@sizeOf(Ext2Inode) == 128`).
4. **`Ext2DirEntryHeader` (`8` bytes fixed prefix + variable name up to `255` bytes, padded to `4`-byte boundary):**
   * `inode: u32`, `rec_len: u16`, `name_len: u8`, `file_type: u8` (`0=unknown`, `1=reg`, `2=dir`, `3=chr`, `4=blk`, `5=fifo`, `6=sock`, `7=symlink`; `@sizeOf(Ext2DirEntryHeader) == 8`).

### 7.2 Allocation, Block Mapping & File Operations

* **Bitmaps & Counters:**
  * Block allocation converts global `block_num` <-> `(group_idx, local_bit)` using `raw = block_num - sb.s_first_data_block`. Freeing rejects reserved metadata or out-of-range blocks cleanly and updates `bg_free_blocks_count` and `s_free_blocks_count`.
  * Inode allocation converts `ino >= 1` via `idx0 = ino - 1`, `group = idx0 / s_inodes_per_group`, `bit = idx0 % s_inodes_per_group`, locates block & byte offset inside `bg_inode_table` honoring `sb.s_inode_size` (typically `128` or `256` bytes), and updates `bg_free_inodes_count` and `s_free_inodes_count`.
* **Direct + Indirect + Double-Indirect Addressing:**
  * Let `ptrs = block_size / 4` (`256` for 1 KiB blocks, `1024` for 4 KiB blocks).
  * Logical file block `lbn`:
    * `lbn < 12`: `inode.i_block[lbn]`.
    * `12 <= lbn < 12 + ptrs`: single-indirect block `inode.i_block[12]`.
    * `12 + ptrs <= lbn < 12 + ptrs + ptrs * ptrs`: double-indirect block `inode.i_block[13]` (`l1 = rem / ptrs`, `l2 = rem % ptrs`).
  * Sparse reads (`phys_block == 0`) return `0x00` bytes cleanly without allocating blocks.
  * Write path allocates missing data blocks and zero-initialized indirect blocks on demand (`acquireZeroed`), incrementing `inode.i_blocks += @as(u32, block_size / 512)` for every allocated block (both data and indirect blocks).
* **Truncation (`truncate` / `ftruncate` / `O_TRUNC`):**
  * Shrinks `i_size` to `new_size`, frees all direct/single-indirect/double-indirect blocks beyond `divCeil(new_size, block_size)`, frees any indirect blocks whose entries become all zero, zeroes trailing bytes past `new_size` in the new last partial block (when `new_size % block_size != 0`), and adjusts `i_blocks` accurately. Extending `truncate` increases `i_size` while keeping new hole blocks sparse.

### 7.3 Directories, Symlinks, `rename` & Open-Unlinked Safety

* **Path Lookup (`lookupPath` from `EXT2_ROOT_INO = 2`):**
  * Walks path components, expanding `S_IFLNK` components up to `MAX_SYMLINK_DEPTH = 8` (returning `Errno.ELOOP` on cycles). Supports `follow_last_symlink: bool` so `lstat` / `newfstatat(..., AT_SYMLINK_NOFOLLOW)` / `readlink` inspect the symlink inode itself while `stat` / `open` follow it.
* **Directory Mutation (`addDirEntry` / `removeDirEntry`):**
  * `addDirEntry`: scans directory blocks for an unused slot (`inode == 0` with `rec_len >= need_len`, where `need_len = align4(8 + name.len)`) or an active entry with sufficient tail slack (`rec_len - align4(8 + cur.name_len) >= need_len`), splitting `rec_len`; otherwise appends a new zeroed block containing one spanning record (`rec_len = block_size`).
  * `removeDirEntry`: merges `rec_len` into the preceding entry in the same block, or sets `inode = 0` when removing the first entry of a block, keeping `rec_len` covering the full block end.
  * `mkdir`: allocates directory inode & initial block containing `"."` (`ino`, `rec_len=12`, `FILETYPE_DIR`) and `".."` (`parent_ino`, `rec_len=block_size - 12`, `FILETYPE_DIR`), sets `i_links_count = 2`, increments parent `i_links_count += 1` and `bg_used_dirs_count += 1`.
  * `rmdir`: rejects `.` / `..` / non-empty directories (`Errno.ENOTEMPTY`), removes parent dir entry, decrements parent `i_links_count -= 1` and `bg_used_dirs_count -= 1`, frees inode & data blocks.
* **Symlinks (`symlink`, `readlink`, Fast vs Slow):**
  * Targets `target.len <= 60` bytes are stored inline inside the 60 bytes of `Ext2Inode.i_block` with `i_blocks = 0` and `i_size = target.len` (standard ext2 fast symlink). Targets `> 60` bytes allocate data block(s) with `i_blocks > 0`.
  * Relative symlink targets resolve relative to the symlink's parent directory; absolute targets resolve from mount root or global VFS root seamlessly.
* **Rename (`rename`, `renameat`, `renameat2` with `RENAME_NOREPLACE`):**
  * Handles same-inode source & destination as no-op (`return`).
  * Rejects invalid flag bits (`flags & ~RENAME_NOREPLACE != 0` -> `EINVAL`), `RENAME_NOREPLACE` against existing target (`EEXIST`), directory-over-non-directory (`ENOTDIR`), non-directory-over-directory (`EISDIR`), non-empty destination dir (`ENOTEMPTY`), and moving a directory under its own descendant (`EINVAL`).
  * When moving a directory across different parent directories, updates the child directory's `".."` entry inode to `new_parent_ino` and adjusts `old_parent.i_links_count -= 1` / `new_parent.i_links_count += 1`.
  * Cross-mount renames (`rootfs` <-> `ext2`) return `Errno.EXDEV`.
* **Deferred Reclamation for Open-Unlinked Inodes:**
  * Tracks open `EXT2_FILE` descriptor counts by `ino` inside a compact open-inode refcount list protected by `ext2_lock`.
  * `unlink` removes the directory entry, decrements `i_links_count`, and frees blocks + inode only if `i_links_count == 0` AND `openCount(ino) == 0`; if still open, deletion completes cleanly when the final `FdEntry` closes.
* **`sync()` & `umount2`:**
  * Sets `s_state = EXT2_VALID_FS`, writes superblock and group descriptors, calls `cache.flushAll()` -> `virtio_blk.flush()`.
  * `umount2` rejects with `Errno.EBUSY` while any `FdEntry` across live tasks references `FdKind.EXT2_FILE`.

### 7.4 Direct VFS Integration & Telemetry (`/proc/ext2`, `/proc/mounts`)

* **Zero Ramfs Bulk Copy:** `open`, `openat`, `creat`, `read`, `write`, `pread64`, `pwrite64`, `lseek`, `fstat`, `stat`, `lstat`, `newfstatat`, `getdents64`, `truncate`, `ftruncate`, `fsync`, `fdatasync`, `mkdir`, `mkdirat`, `rmdir`, `unlink`, `unlinkat`, `symlink`, `symlinkat`, `readlink`, `readlinkat`, `rename`, `renameat`, `renameat2`, `chdir`, `access`/`faccessat*` operate directly on `Ext2Fs` + `BlockCache` via `EXT2_VFS_OPS` and `EXT2_FILE_OPS` (`FdKind.EXT2_FILE` carrying the `ext2` inode number in `FdEntry.node_idx`).
* **Dirfd on `ext2`:** Opening a directory on `/mnt` returns an `EXT2_FILE` descriptor usable as `dirfd` in `openat`, `mkdirat`, `newfstatat`, `unlinkat`, `symlinkat`, `readlinkat`, `renameat`/`renameat2`, and `getdents64`.
* **`/proc/ext2` Telemetry Node:** Publishes `mounted`, `mountpoint`, `block_size`, `blocks_count`, `free_blocks`, `inodes_count`, `free_inodes`, `inode_size`, `cache_hits`, `cache_misses`, `cache_evictions`, `cache_writebacks`, `dirty_blocks`.
* **`/proc/mounts`:** Renders `/dev/vda /mnt ext2 rw 0 0` cleanly when `ext2` is mounted.

---

## 8. FUSE 7.31 Wire Protocol Codec (`src/fs/fuse.zig`)

Derived strictly from the public FUSE 7.31 ABI specification (`FUSE_KERNEL_VERSION = 7`, `FUSE_KERNEL_MINOR_VERSION = 31`) in clean-sheet Zig `0.17.1`:

### 8.1 Core `extern struct` Headers & Payloads

| Struct | Byte Size | Purpose / Verified Layout |
| :--- | :---: | :--- |
| `FuseInHeader` | `40` | `len: u32@0`, `opcode: u32@4`, `unique: u64@8`, `nodeid: u64@16`, `uid: u32@24`, `gid: u32@28`, `pid: u32@32`, `padding: u32@36` |
| `FuseOutHeader` | `16` | `len: u32@0`, `error_code: i32@4` (`0` or `-errno`), `unique: u64@8` |
| `FuseInitIn` / `FuseInitOut` | `16` / `64` | Protocol version handshake, flags, `max_readahead`, `max_write` |
| `FuseAttr` | `88` | `ino`, `size`, `blocks`, `atime..ctime`, `mode@60`, `nlink`, `uid`, `gid`, `rdev`, `blksize`, `flags` |
| `FuseEntryOut` | `128` | `nodeid@0`, `generation`, timeouts (`16B`), `attr: FuseAttr@40` |
| `FuseAttrOut` | `104` | `attr_valid@0 (8B)`, `attr_valid_nsec`, `dummy`, `attr: FuseAttr@16` |
| `FuseOpenIn` / `FuseOpenOut` | `8` / `16` | Open flags and returned opaque `fh: u64` handle + `open_flags` |
| `FuseCreateIn` / `FuseMkdirIn` | `16` / `8` | Flags/mode/umask for atomic file create (`FUSE_CREATE` returns `FuseEntryOut` + `FuseOpenOut`) and `mkdir` |
| `FuseReadIn` / `FuseWriteIn` / `FuseWriteOut` | `40` / `40` / `8` | `fh`, byte `offset`, `size`, flags, and written byte count |
| `FuseSetattrIn` | `88` | `valid` bitmask (`FATTR_MODE = 1`, `FATTR_SIZE = 8`), `fh`, `size@16`, `mode@64` |
| `FuseFlushIn` / `FuseReleaseIn` / `FuseFsyncIn` | `24` / `24` / `16` | Descriptor flush, release (`RELEASE`/`RELEASEDIR`), and durability sync |
| `FuseRenameIn` / `FuseRename2In` | `8` / `16` | `newdir: u64` plus `flags` (`FUSE_RENAME_NOREPLACE = 1`) |
| `FuseForgetIn` | `8` | `nlookup: u64` node reference drop on cleanup |
| `FuseDirent` | `24` | `ino`, `off` (next cookie), `namelen`, `dtype` (`DT_*`) + 8-byte padded filename (`direntAlign8`) |
| `FuseKstatfs` | `80` | Filesystem block/inode stats |

* **Supported Opcodes:** `LOOKUP (1)`, `FORGET (2)`, `GETATTR (3)`, `SETATTR (4)`, `READLINK (5)`, `SYMLINK (6)`, `MKDIR (9)`, `UNLINK (10)`, `RMDIR (11)`, `RENAME (12)`, `OPEN (14)`, `READ (15)`, `WRITE (16)`, `STATFS (17)`, `RELEASE (18)`, `FSYNC (20)`, `FLUSH (25)`, `INIT (26)`, `OPENDIR (27)`, `READDIR (28)`, `RELEASEDIR (29)`, `FSYNCDIR (30)`, `CREATE (35)`, `DESTROY (38)`, `RENAME2 (45)`.
* **`FuseTransport` Interface:** Decouples Layer 2 FUSE client logic from hardware drivers via `{ ctx, transact(ctx, req, resp_buf) Errno!usize, getTag(ctx) []const u8, maxPayload(ctx) usize }`.

---

## 9. Modern VirtIO 1.0 `virtio-fs` Driver & VFS Integration (`TASK-030`)

### 9.1 Dual-Mode Modern VirtIO 1.0 Transport (`src/drivers/virtio_fs.zig`)

Unikraft-inspired microVM host sharing requires FUSE RPC exchange over Modern VirtIO 1.0 PCI queues with MSI-X interrupt completion on **Vector `53`** (`apic.VIRTIO_FS_VECTOR`):

1. **Mode A -- Native VirtIO-FS PCI (`0x1AF4:0x105A`, VirtIO 1.2 Sec 5.11):**
   * Maps `VirtioFsConfig` (`tag: [36]u8`, `num_request_queues: u32`, `@sizeOf == 40`) from `VIRTIO_PCI_CAP_DEVICE_CFG`.
   * Configures Queue `0` (`hiprio`) and Queue `1` (`requestq`) with MSI-X Vector `53`.
   * Submits `[OUT: FUSE request bytes, IN: FUSE response buffer]` scatter-gather descriptor chains on Queue `1` over coherent DMA (`dma.allocCoherent`).
2. **Mode B -- Cross-Platform VirtIO-Serial FUSE Bridge (`0x1AF4:0x1043`, `max_ports=1`):**
   * Portable Modern VirtIO 1.0 transport usable on hosts whose QEMU build omits `vhost-user-fs-pci` (such as Windows MSYS2/MinGW QEMU).
   * Negotiates `desired_features_lo = 0` (`VIRTIO_F_VERSION_1` only, single-port mode per VirtIO 1.2 Sec 5.3) with MSI-X Vector `53`, Queue `0` (`receiveq` pre-posted with 8 x 4 KiB DMA RX buffers), and Queue `1` (`transmitq`).
   * Exchanges self-framed binary FUSE 7.31 packets (`FuseInHeader.len` / `FuseOutHeader.len` in bytes `0..4` LE) directly with the clean-sheet host FUSE server `tools/tinux_virtiofsd.py` over QEMU's TCP chardev socket.
3. **Interrupt-Safe Completion & Lock Ordering:**
   * Hardware completion acquires `drv_lock: spinlock.IrqSpinLock = .init(.device)` inside Vector `53` (`idt.zig` -> `virtio_fs.onIrq(); apic.sendEoi();`).
   * Waiting callers sleep via `sti; hlt; cli` when `lock_rank_top < LockRank.device` (maintaining strict `virtiofs_lock (.inode = 40)` < `drv_lock (.device = 55)` hierarchy) and enforce bounded timeouts.

### 9.2 FUSE Client & VFS Mount Engine (`src/fs/virtiofs.zig`)

* **`VirtioFsClient`:** Dynamically allocates `32 KiB` TX/RX scratch buffers per mount, executes `FUSE_INIT` handshake (`max_write` clamped to `4096..16384`), maps `FuseInHeader.unique` counters, falls back cleanly from `FUSE_RENAME2` to `FUSE_RENAME` when `-ENOSYS` and `flags == 0`, translates `FuseDirent` streams into `linux_dirent64`, resolves multi-segment paths and symlinks (`MAX_SYMLINK_DEPTH = 8` -> `Errno.ELOOP`) relative to `FUSE_ROOT_ID = 1`, and manages `OpenHandle` refcounts (`dup`/`fork`/`umount2 -EBUSY`).
* **Simultaneous Mount Coexistence:** Mounted independently via `mount("<tag>", "/mnt/host", "virtiofs", 0, 0)` alongside `ext2` (`/mnt/ext2`) or `tarfs`. `FdKind.VIRTIOFS_FILE = 14` binds `VIRTIOFS_FILE_OPS`, `VIRTIOFS_VFS_OPS` registers inside `MountTable`, cross-mount renames return `Errno.EXDEV`, and `/proc/virtiofs` exposes live mode, mountpoint, tag, IRQ vector/count, and FUSE counters.

---

## 10. Host Unit Tests, Host Image/FUSE Tools & QEMU Verification Strategy

1. **Tier 1 (`zig build test --summary all`):**
   * `TASK-028` suite (`pmm.findContiguousFreeRun`, `dma.DmaSlotPool`, `pci.decodeBarSize`/`encodeMsi*`, `virtqueue`, `VirtioPciCommonCfg`).
   * `TASK-029` `BlockCache` + `Ext2Fs` (`1 KiB` & `4 KiB` block sizes, indirect/double-indirect, rename, symlinks, open-unlinked, leak-free teardown).
   * `TASK-030` FUSE codec + `VirtioFsClient` suite (`MockFuseServer` + `std.testing.allocator`): ABI `comptime` layout checks, `FUSE_INIT`/`DESTROY`, `CREATE`/`OPEN`/`READ`/`WRITE` (`> 32 KiB` chunked streaming), `SETATTR` truncate, `MKDIR`/`RMDIR`/`UNLINK`, `RENAME2` (`RENAME_NOREPLACE`), `SYMLINK`/`READLINK`/`-ELOOP`, paginated `READDIR` -> `linux_dirent64`, and zero allocator leaks.
2. **Clean-Sheet Python Tools:**
   * `tools/ext2_image.py`: Rev 1 `ext2` formatter and fsck-grade disk auditor (`TASK-029`).
   * `tools/tinux_virtiofsd.py`: clean-sheet Python 3 FUSE 7.31 host directory daemon serving a contained `--root` host folder over TCP socket to QEMU (`TASK-030`), enforcing Linux x86_64 errnos and containment.
3. **Tier 2 QEMU Verification:**
   * **`TASK-029` (`./scripts/verify_qemu.sh TASK-029 30`):** 2-boot cold-reboot `ext2` durability + host `ext2_image.py verify` (+ `e2fsck -fn` if installed).
   * **`TASK-030` (`./scripts/verify_qemu.sh TASK-030 30`):** launches `tools/tinux_virtiofsd.py` on a seeded host temp directory, attaches `virtio-serial-pci` (`disable-legacy=on,disable-modern=off`) + 8 MiB `ext2` disk, executes `/bin/virtiofs_test` inside QEMU verifying simultaneous `/mnt/host` (`virtiofs`) + `/mnt/ext2` (`ext2`) mounts, host seed reads, `O_CREAT|O_EXCL`, `pwrite64`/`pread64`/`O_APPEND`, `64 KiB` streaming, `truncate`/`ftruncate`, `rename`/`renameat2` (`RENAME_NOREPLACE`, cross-fs `-EXDEV`), `symlink`/`lstat`/`readlinkat`/`-ELOOP`, `mkdir`/`rmdir`/`unlink`, `getdents64`, `chdir`/`getcwd`, `-EBUSY` unmount while open, remount verification, and host-side inspection confirming persisted mutations directly in the host directory.
   * All cumulative regressions (`TASK-029`..`TASK-022`, `TASK-015`, `TASK-016`, `run_regression.sh --stage TASK-020`, `preflight_check.sh`) remain green.
