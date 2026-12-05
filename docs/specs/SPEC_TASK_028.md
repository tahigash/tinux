# Specification: TASK-028 -- Modern VirtIO 1.0 PCI Transport, IRQ Virtqueues & Unified DMA Allocator

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Author `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md`, synchronize `INTERRUPT_MAP.md`, `PAGE_TABLE_LAYOUT.md`, `SMP_SCHEDULER.md`, and draft `SPEC_TASK_028.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit PCI 3.0 BAR/capability probing, VirtIO 1.2 struct layouts (`VirtioPciCommonCfg` 56B, `VirtqDesc` 16B, `VirtqUsedElem` 8B, `VirtioBlkReqHeader` 16B), MSI-X LAPIC address/data encoding, and SMP lock-ordering / zero-lost-wakeup invariants.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, Tier 2 pure Modern VirtIO 1.0 QEMU tests, and full cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware/MMIO/DMA/UAPI `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, QEMU, or any external repository.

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
| C ABI struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-028`
* **Title:** Modern VirtIO 1.0 PCI Transport, IRQ Virtqueues & Unified DMA Allocator
* **Subsystem:** `mm/dma` / `mm/vmm` / `mm/pmm` / `drivers/pci` / `drivers/virtio` / `arch/x86_64/idt` / `fs/procfs`
* **Target Files to Create/Modify:**
  * `src/sync/spinlock.zig` (Modify: add `LockRank.device = 55`, `LockRank.mmio = 62`)
  * `src/mm/pmm.zig` (Modify: `findContiguousFreeRun`, `allocContiguousPages`, `allocZeroedContiguousPages`, `freeContiguousPages`)
  * `src/mm/vmm.zig` (Modify: `KERNEL_MMIO_BASE`, shared `PML4[276]` PDPT, `mapMmioRange` with `PTE_CACHE_DISABLE | PTE_WRITE_THROUGH`)
  * `src/mm/dma.zig` (New: `DmaRegion`, `DmaStats`, `allocCoherent`, `freeCoherent`, `DmaSlotPool`, DMA barriers)
  * `src/arch/x86_64/apic.zig` (Modify: `routeIoapicLevelLowIrq` / vector `51` helpers)
  * `src/arch/x86_64/isr.S` (Modify: expand `ISR_NOERR` and `isr_stub_table` up to Vector `55`)
  * `src/arch/x86_64/idt.zig` (Modify: dispatch Vector `51` -> `virtio_blk.onIrq()`, `52..55` EOI-safe handlers)
  * `src/drivers/pci.zig` (Modify: 8/16/32-bit config ops, `readBar` / `decodeBarSize` for 64-bit BARs, capability walk, MSI-X table init/programming & encoders)
  * `src/drivers/virtio_pci.zig` (New: VirtIO 1.2 capability discovery, `VirtioPciCommonCfg`, reset/features/MSIX/queue config, modern & transitional IDs)
  * `src/drivers/virtqueue.zig` (New: `computeSplitRingLayout`, `VirtqDesc`, `VirtqUsedElem`, `DescSegment`, `VirtqueueState` free-list, scatter-gather & used-ring reclaim)
  * `src/drivers/virtio_blk.zig` (Modify: Modern VirtIO 1.0 + MSI-X/IOAPIC IRQ + legacy fallback, `MAX_INFLIGHT = 16`, `readSectors`/`writeSectors`/`flush` up to `64 KiB`, `rwSector`/`readBytes`/`writeBytes`)
  * `src/fs/procfs.zig` (Modify: publish `/proc/virtio` live driver & DMA telemetry)
  * `src/personality/linux/sys_fs.zig` (Modify: call `virtio_blk.flush()` in `handleFsync`/`SYS_SYNC` for `.BLKDEV` and keep `BLKDEV_OPS` multi-sector ready)
  * `src/main.zig` (Modify: advance `TaskId.TASK_028` and keep SMP/IOAPIC/LAPIC enabled cleanly)
  * `src/host_tests.zig` (Modify: host unit tests for contiguous PMM, `DmaSlotPool`, PCI 64-bit BAR & MSI encoders, `VirtqueueState` scatter-gather, `VirtioPciCommonCfg` ABI)
  * `src/user/virtio_blk_test.zig` (New: Ring 3 challenger testing `/proc/virtio`, `/dev/vda` multi-sector I/O up to 64 KiB, concurrent SMP threads, `fsync` & Sector 0 persistence)
  * `scripts/verify_qemu.sh` (Modify: wire `28)` with pure modern `-device virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off` & host Sector 0 marker verify)
* **Read-Only Reference Files:**
  * `src/drivers/timer.zig`
  * `src/arch/x86_64/percpu.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/STORAGE_VIRTIO_EXT2_FS.md` (Created: Stage C architecture covering `pmm`/`vmm` MMIO & contiguous DMA, PCIe BAR/MSI-X discovery, Modern VirtIO 1.0 PCI transport, split virtqueues, IRQ-driven `virtio-blk`, `/proc/virtio`, and `ext2`/`virtio-fs` forward hooks)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: allocated Vector `51` for `virtio-blk` MSI-X/IOAPIC, `52..55` for Stage C/D MSI-X, and EOI rules)
  * `docs/architecture/PAGE_TABLE_LAYOUT.md` (Updated: documented `KERNEL_MMIO_BASE` at `0xFFFF_8A00_0000_0000` / PML4 index `276` shared across CR3s and `pmm.allocContiguousPages`)
  * `docs/architecture/SMP_SCHEDULER.md` (Updated: added `LockRank.device (55)` and `LockRank.mmio (62)`)
* **Normative Public Specifications:**
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Sections 2.1, 2.7, 3.1, 4.1, 5.2)
  * PCI Local Bus Specification Rev 3.0 & MSI-X Engineering Change Notice (BAR sizing, capability walk, MSI-X table/PBA)
  * Intel 64 and IA-32 Architectures SDM Vol. 3A (MSI message encoding, LAPIC EOI, IOAPIC redirection, `PCD`/`PWT` uncached paging)
  * POSIX.1-2024 (`pread`, `pwrite`, `lseek`, `fsync` block I/O contracts)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, QEMU, or any external repository.

---

## 3. Hardware, MMIO & ABI Contract (Audited)

### 3.1 VirtIO 1.2 & PCI Constants

| Constant | Value | Meaning / Source |
| :--- | :---: | :--- |
| `VIRTIO_VENDOR_ID` | `0x1AF4` | VirtIO PCI vendor ID |
| `VIRTIO_PCI_BLK_TRANSITIONAL` | `0x1001` | Transitional Block device |
| `VIRTIO_PCI_BLK_MODERN` | `0x1042` | Modern Block device (`disable-legacy=on`) |
| `VIRTIO_PCI_NET_TRANSITIONAL` | `0x1000` | Transitional Net device |
| `VIRTIO_PCI_NET_MODERN` | `0x1041` | Modern Net device |
| `VIRTIO_PCI_FS_MODERN` | `0x105A` | Modern VirtIO-FS device (reserved `TASK-030`) |
| `PCI_CAP_ID_VENDOR` / `MSIX` | `0x09` / `0x11` | Vendor-specific VirtIO cap / MSI-X capability |
| `VIRTIO_PCI_CAP_{COMMON,NOTIFY,ISR,DEVICE}_CFG` | `1, 2, 3, 4` | VirtIO 1.2 Sec 4.1.4 capability `cfg_type` |
| `VIRTIO_STATUS_ACKNOWLEDGE` / `DRIVER` / `DRIVER_OK` / `FEATURES_OK` / `FAILED` | `1, 2, 4, 8, 128` | VirtIO 1.2 Sec 2.1 device status bits |
| `VIRTIO_F_VERSION_1` | `bit 32` (`word 1 bit 0`) | Mandatory VirtIO 1.0 modern feature bit |
| `VIRTIO_BLK_F_FLUSH` | `bit 9` (`word 0 bit 9`) | Flush command support (`VIRTIO_BLK_T_FLUSH = 4`) |
| `VIRTIO_MSI_NO_VECTOR` | `0xFFFF` | Unmapped MSI-X vector sentinel |
| `VIRTIO_BLK_IRQ_VECTOR` | `51` | Dedicated IDT vector for `virtio-blk` MSI-X / fallback |

### 3.2 `/dev/vda` & `/proc/virtio` Runtime Contract

* `open("/dev/vda", ...)` continues returning `FdKind.BLKDEV` (`BLKDEV_OPS`).
* `read`, `write`, `pread64`, `lseek`, `fstat`, and `fsync` on `/dev/vda`:
  * Invalid FD -> `-EBADF (9)`.
  * Null or non-user pointer -> `-EFAULT (14)`.
  * Negative `lseek` or beyond device capacity -> `-EINVAL (22)`.
  * Transfers up to `64 KiB` (`128` sectors) dispatch multi-sector DMA chains directly via `virtio_blk.readSectors` / `writeSectors` (read-modify-write only for partial unaligned sector edges).
  * `fsync(fd)` issues `VIRTIO_BLK_T_FLUSH` when `VIRTIO_BLK_F_FLUSH` was negotiated.
* `/proc/virtio` exposes plain ASCII `key: value` lines for `device`, `transport`, `irq_mode`, `queue_size`, `capacity_sectors`, `irq_count`, `requests_completed`, `sectors_read`, `sectors_written`, `dma_allocs`, `dma_frees`, `dma_active_regions`, and `dma_active_pages`.

---

## 4. Exact Data Structures & Signatures

### 4.1 `src/sync/spinlock.zig`, `src/mm/pmm.zig`, `src/mm/vmm.zig`, `src/mm/dma.zig`

```zig
// src/sync/spinlock.zig
pub const LockRank = enum(u8) {
    unordered = 0,
    task_table = 10,
    mm = 20,
    vfs = 30,
    inode = 40,
    ipc_or_sock = 50,
    device = 55,
    runqueue = 60,
    mmio = 62,
    kheap = 65,
    pmm = 70,
    console = 80,
};

// src/mm/pmm.zig
pub fn findContiguousFreeRun(bitmap: []const u8, total_pages: usize, num_pages: usize, start_page: usize) ?usize;
pub fn allocContiguousPages(num_pages: usize) ?usize;
pub fn allocZeroedContiguousPages(num_pages: usize) ?usize;
pub fn freeContiguousPages(phys_addr: usize, num_pages: usize) void;

// src/mm/vmm.zig
pub const KERNEL_MMIO_BASE: usize = 0xFFFF_8A00_0000_0000;
pub const KERNEL_MMIO_PML4_IDX: usize = pml4Index(KERNEL_MMIO_BASE); // 276
pub const KERNEL_MMIO_MAX_BYTES: usize = 256 * 1024 * 1024;
pub fn mapMmioRange(phys_addr: u64, size_bytes: usize) ?usize;

// src/mm/dma.zig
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

pub fn allocCoherent(bytes: usize) ?DmaRegion;
pub fn freeCoherent(region: DmaRegion) void;
pub fn getStats() DmaStats;
pub fn readBarrier() void;
pub fn writeBarrier() void;
pub fn fullBarrier() void;
pub fn DmaSlotPool(comptime N: usize) type;
```

### 4.2 `src/drivers/pci.zig`, `src/drivers/virtio_pci.zig`, `src/drivers/virtqueue.zig`, `src/drivers/virtio_blk.zig`

```zig
// src/drivers/pci.zig
pub const PciBarKind = enum { none, io, mmio32, mmio64 };
pub const PciBar = struct { index: u8 = 0, kind: PciBarKind = .none, base: u64 = 0, size: u64 = 0 };
pub const MsixInfo = struct {
    cap_off: u8 = 0,
    table_size: u16 = 0,
    table_bir: u8 = 0,
    pba_bir: u8 = 0,
    table_offset: u32 = 0,
    pba_offset: u32 = 0,
    table_virt: usize = 0,
    enabled: bool = false,
};
pub fn decodeBarSize(mask_lo: u32, mask_hi: u32, is_io: bool, is_64bit: bool) u64;
pub fn encodeMsiAddress(dest_apic_id: u8) u32;
pub fn encodeMsiData(vector: u8) u32;
pub fn findMatchingDeviceAndEnableDma(target_vendor: u16, target_devices: []const u16) ?PciDeviceInfo;
pub fn initMsix(dev: PciDeviceInfo) ?MsixInfo;
pub fn programMsixEntry(msix: *const MsixInfo, entry_idx: u16, dest_apic_id: u8, vector: u8) bool;

// src/drivers/virtio_pci.zig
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
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_enable") == 28);
        std.debug.assert(@offsetOf(VirtioPciCommonCfg, "queue_desc_lo") == 32);
    }
};

// src/drivers/virtqueue.zig
pub const VirtqDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
    comptime { std.debug.assert(@sizeOf(VirtqDesc) == 16); }
};
pub const VirtqUsedElem = extern struct {
    id: u32,
    len: u32,
    comptime { std.debug.assert(@sizeOf(VirtqUsedElem) == 8); }
};
pub fn computeSplitRingLayout(queue_size: u16, used_align: usize) SplitRingLayout;
pub const VirtqueueState = struct { ... };

// src/drivers/virtio_blk.zig
pub fn onIrq() void;
pub fn readSectors(start_sector: u64, dst: []u8) bool;
pub fn writeSectors(start_sector: u64, src: []const u8) bool;
pub fn flush() bool;
pub fn rwSector(sector: u64, buf: *[SECTOR_SIZE]u8, is_write: bool) bool;
pub fn readBytes(offset: usize, dst: []u8) usize;
pub fn writeBytes(offset: usize, src: []const u8) usize;
pub fn getTelemetry() BlkTelemetry;
```

---

## 5. Step-by-Step Implementation Logic & Invariants

1. **Step 1: Contiguous PMM, Shared MMIO Aperture & DMA (`spinlock.zig`, `pmm.zig`, `vmm.zig`, `dma.zig`)**
   - Add `LockRank.device (55)` and `LockRank.mmio (62)` in `src/sync/spinlock.zig`.
   - Implement `pmm.findContiguousFreeRun`, `allocContiguousPages`, `allocZeroedContiguousPages`, and `freeContiguousPages` under `pmm_lock`.
   - Add `KERNEL_MMIO_BASE` (`PML4[276]`) shared PDPT pre-allocation in `vmm.init()` and `vmm.mapMmioRange(phys_addr, size_bytes)` under `mmio_lock`.
   - Create `src/mm/dma.zig` with `DmaRegion`, `DmaStats`, `allocCoherent`/`freeCoherent`, `DmaSlotPool`, and memory barriers.

2. **Step 2: PCI Capabilities, MSI-X & IDT Vector `51..55` (`pci.zig`, `apic.zig`, `isr.S`, `idt.zig`)**
   - Extend `isr.S` and `idt.zig` up to Vector `55` (routing Vector `51` -> `virtio_blk.onIrq()`, vectors `52..55` -> `apic.sendEoi()`).
   - Add `apic.routeIoapicLevelLowIrq(gsi, vector, dest_apic_id, masked)` for non-MSIX IOAPIC fallback.
   - Implement 8/16/32-bit PCI config ops, `readBar`/`decodeBarSize`, capability traversal (`MAX_CAP_HOPS = 48`), and `initMsix`/`programMsixEntry` in `src/drivers/pci.zig`.

3. **Step 3: Modern VirtIO 1.0 Transport, Split Virtqueues & Block Driver (`virtio_pci.zig`, `virtqueue.zig`, `virtio_blk.zig`, `procfs.zig`, `sys_fs.zig`, `main.zig`)**
   - Create `src/drivers/virtio_pci.zig` supporting both Modern IDs (`0x1042`) and Transitional IDs (`0x1001`) via VirtIO caps `1..4` + legacy I/O fallback when modern caps are absent.
   - Create `src/drivers/virtqueue.zig` with free descriptor chain stack, scatter-gather submission, and Used Ring draining.
   - Upgrade `src/drivers/virtio_blk.zig` to use `virtio_pci` + `virtqueue` + `dma` (`MAX_INFLIGHT = 16`, up to `64 KiB` scatter-gather chunks, `VIRTIO_BLK_T_FLUSH`), MSI-X Vector `51` (when `apic.isIoapicActive()`), IOAPIC fallback if MSI-X absent, and polling fallback when `!apic.isIoapicActive()` (`TASK-015..024`).
   - Add `/proc/virtio` in `src/fs/procfs.zig`, wire `virtio_blk.flush()` in `src/personality/linux/sys_fs.zig`, and advance `TaskId.TASK_028` in `src/main.zig`.

4. **Step 4: Host Tests & QEMU Pure-Modern Suite (`host_tests.zig`, `virtio_blk_test.zig`, `verify_qemu.sh`)**
   - Add host unit tests to `src/host_tests.zig` covering contiguous PMM runs, `DmaSlotPool`, 64-bit BAR size decoding, MSI address/data encoding, `VirtioPciCommonCfg` ABI, and `VirtqueueState` 3-segment chains.
   - Create `src/user/virtio_blk_test.zig` verifying `/proc/virtio` modern mode + MSI-X IRQ growth, `/dev/vda` multi-sector I/O up to `64 KiB`, SMP multi-thread concurrent disk I/O, `fsync`, and Sector 0 host persistence marker `[TINUX_VIRTIO10_PERSIST_OK]`.
   - Wire `28)` in `scripts/verify_qemu.sh` with `-device virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off`.

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **Split 32-Bit MMIO Writes (`queue_{desc,driver,device}_{lo,hi}`):** Always write low dword then high dword (`u32`) to `VirtioPciCommonCfg`; never emit a single 64-bit MMIO store.
2. **Reset & `FEATURES_OK` Handshake:** Poll `device_status == 0` after reset, verify `VIRTIO_F_VERSION_1` (bit `32`), set `FEATURES_OK` (`8`), and confirm hardware keeps bit `3` set before configuring queues or setting `DRIVER_OK`.
3. **`config_generation` Atomic Capacity Read:** Loop reading `config_generation` before and after reading 64-bit `capacity` (`lo`/`hi`) from `DEVICE_CFG` until both generations match.
4. **Zero-Lost-Wakeup Without Holding `blk_lock`:** Never hold `blk_lock` across `sti; hlt; cli` or `pause`. On CPU `0` keep interrupts masked (`cli`) until testing `slot.done.load(.acquire)`, then `sti; hlt; cli` atomically; APs spin `sti; pause; cli` so Vector `50` TLB shootdowns remain live.
5. **Phase 1 Regression Safety (`!apic.isIoapicActive()`):** When `TASK-015..024` run without IOAPIC active, do NOT enable MSI-X; use polled completion so legacy 8259A boot paths remain untouched.
6. **MSI-X INTx Suppression:** Always set PCI Command bit `10` (`Interrupt Disable = 1`) after enabling MSI-X so devices never double-fire INTx and MSI-X.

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

# Tier 2: Pure Modern VirtIO 1.0 QEMU tests & cumulative regressions
zig build -Dtask=TASK-028
./scripts/verify_qemu.sh TASK-028 25
./scripts/verify_qemu.sh TASK-028 25
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-028 25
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

* `zig build test --summary all`: all host unit tests pass cleanly with zero leaks.
* `zig build -Dtask=TASK-028`: compiles with zero errors and zero warnings.
* QEMU (`-smp 2`, `disable-legacy=on,disable-modern=off`) serial log prints:
  ```text
  [TINUX_TEST] START: TASK-028
  [VIRTIO_BLK_TEST] PASS: Pure Modern VirtIO 1.0 transport & MSI-X Vector 51 IRQs verified
  [VIRTIO_BLK_TEST] PASS: Multi-sector (up to 64 KiB) read/write/pread/pwrite verified
  [VIRTIO_BLK_TEST] PASS: Concurrent SMP multi-thread /dev/vda stress & DMA stats verified
  [VIRTIO_BLK_TEST] PASS: fsync & Sector 0 host persistence marker written
  [TINUX_VIRTIO_MODERN] Modern VirtIO 1.0 PCI transport, MSI-X IRQs & Unified DMA verified!
  [TINUX_TEST] PASS: TASK-028
  ```
* Host verification confirms `[TINUX_VIRTIO10_PERSIST_OK]` in Sector 0 of `/tmp/tinux_disk_TASK-028.img`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-028

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / PCI BAR Mapping / MSI-X Delivery / Multi-Sector I/O / SMP Contention]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / register dump]
```

## 3. Current Code Diff
```diff
[Relevant source code changes or git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on MMIO uncached PTEs, MSI-X vector routing, split-ring barrier, or lock rank ordering]
```
