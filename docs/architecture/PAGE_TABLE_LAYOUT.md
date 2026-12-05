# Tinux Virtual Memory and Page Table Layout

> **Purpose:**
> Documents the 4-level paging architecture, dynamic physical memory manager (PMM) with Xen PVH memmap discovery and frame reference counting, Higher-Half Direct Map (HHDM), VMA interval management, Copy-on-Write (CoW) fork lifecycle, lazy demand paging, and canonical address space isolation for the Tinux x86_64 kernel.

---

## 1. Overview of 4-Level Paging Architecture

Tinux implements standard x86_64 4-level paging with 48-bit linear addresses and 4096-byte (4 KiB) leaf pages, plus 2 MiB (`PTE_HUGE`) direct-map pages in kernel space. Addresses are sign-extended from bit 47 across bits 48..63 to maintain canonical form per the Intel 64 SDM Vol. 3A.

### Virtual Address Translation Breakdown

```text
 63       48 47   39 38   30 29   21 20   12 11        0
+-----------+-------+-------+-------+-------+-----------+
| Sign Ext. | PML4  | PDPT  |  PD   |  PT   | Offset    |
| (16 bits) |(9 bits|(9 bits|(9 bits|(9 bits| (12 bits) |
+-----------+-------+-------+-------+-------+-----------+
```

* **PML4 Index (bits 39..47):** Selects one of 512 Page Map Level 4 entries (`0..255` lower half, `256..511` upper half).
* **PDPT Index (bits 30..38):** Selects one of 512 Page Directory Pointer Table entries.
* **PD Index (bits 21..29):** Selects one of 512 Page Directory entries. When `PTE_HUGE` (bit 7) is set, translation stops at the PD level and maps a 2 MiB physical frame (`bits 21..51` + `bits 0..20` offset).
* **PT Index (bits 12..20):** Selects one of 512 Page Table entries for 4 KiB pages.
* **Page Offset (bits 0..11):** Byte offset within the 4 KiB physical page frame.

---

## 2. Page Table Entry (PTE) Flags and Software Bits

Each page table entry occupies 64 bits (8 bytes). The bit constants defined in `src/mm/vmm.zig` as of `TASK-023` are:

```zig
pub const PTE_PRESENT: u64 = 1 << 0;
pub const PTE_WRITABLE: u64 = 1 << 1;
pub const PTE_USER: u64 = 1 << 2;
pub const PTE_WRITE_THROUGH: u64 = 1 << 3;
pub const PTE_CACHE_DISABLE: u64 = 1 << 4;
pub const PTE_ACCESSED: u64 = 1 << 5;
pub const PTE_DIRTY: u64 = 1 << 6;
pub const PTE_HUGE: u64 = 1 << 7;
pub const PTE_GLOBAL: u64 = 1 << 8;
pub const PTE_COW: u64 = 1 << 9;       // OS-available: Copy-on-Write shared page
pub const PTE_PROT_NONE: u64 = 1 << 10; // OS-available: resident frame temporarily PROT_NONE
pub const PTE_NO_EXECUTE: u64 = 1 << 63;
pub const PTE_ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;
pub const PDE_HUGE_ADDR_MASK: u64 = 0x000F_FFFF_FFE0_0000;
```

| Bit | Name | Description | Usage in Tinux |
| :---: | :---: | :--- | :--- |
| 0 | `P` | Present | 1 if translation is hardware-resident; 0 for unmapped, demand, or `PROT_NONE` |
| 1 | `R/W` | Read / Write | 1 for read-write hardware access; 0 for read-only or CoW-protected page |
| 2 | `U/S` | User / Supervisor | 1 marks a user-owned table or leaf PTE; 0 restricts to supervisor (Ring 0) |
| 3 | `PWT` | Page-Level Write-Through | 1 enables write-through caching; 0 write-back |
| 4 | `PCD` | Page-Level Cache Disable | 1 disables caching; required for LAPIC/IOAPIC/PCI MMIO |
| 5 | `A` | Accessed | Set by processor when page is read or written |
| 6 | `D` | Dirty | Set by processor when page is written |
| 7 | `PS` | Page Size | 1 in PD indicates 2 MiB huge leaf page (`HHDM`); 0 points to 4 KiB PT |
| 8 | `G` | Global | 1 prevents TLB invalidation on CR3 reload |
| 9 | `COW` | OS Copy-on-Write | 1 indicates read-only PTE backs a writable VMA shared via CoW `fork` |
| 10 | `PROT_NONE` | OS `PROT_NONE` Marker | 1 with `P=0` and `U/S=1` preserves frame PA and `COW` bit while faulting user access |
| 11 | - | Available for OS | Reserved for future software metadata |
| 12..51 | - | Physical Address Frame | 4 KiB frame PA (or 2 MiB frame PA when `PS=1` in PD) |
| 52..62 | - | Available for OS | Unused |
| 63 | `NX` | No-Execute | Active as of `TASK-034`: `IA32_EFER.NXE` enabled; set on all non-executable user and kernel RW/R-- pages |

> [!IMPORTANT]
> Setting bit 63 (`PTE_NO_EXECUTE`) while `IA32_EFER.NXE == 0` causes hardware reserved-bit Page Faults (`PF_RSVD`). As of `TASK-034`, `boot.S`, `ap_trampoline.S`, and `cpu_sec.enableHardwareProtectionsForCpu()` activate `IA32_EFER.NXE`, `CR0.WP`, `CR4.SMEP`, and `CR4.SMAP` uniformly across BSP and all APs.

---

## 3. Dynamic Physical Memory Manager (PMM) & Frame Reference Counts

### 3.1 Xen PVH Memmap Discovery

Tinux boots via Xen PVH Direct Boot (`XEN_ELFNOTE_PHYS32_ENTRY = 0x12`). Per the Xen PVH Direct Boot Specification v1, the hypervisor/QEMU enters `_start32` with physical address of `struct hvm_start_info` in `%ebx`.

1. `src/arch/x86_64/boot.S` saves `%ebx` into `export var pvh_start_info_phys: u32` at the very start of `_start32` before mutating registers for page-table setup.
2. `src/mm/pmm.zig` validates the PVH header:
   * `magic == 0x336ec578` (`XEN_HVM_START_MAGIC_VALUE`) and `version >= 1`
   * `memmap_entries > 0` and `memmap_paddr != 0`
3. Each 24-byte `HvmMemmapEntry` (`addr: u64`, `size: u64`, `entry_type: u32`, `reserved: u32`) describes a physical range; `entry_type == 1` designates usable RAM.
4. Managed physical RAM is computed up to `MAX_MANAGED_RAM_BYTES = 4 GiB` (`1,048,576` pages). If the PVH start info or memmap is absent (for example in host unit tests or legacy boots), `pmm.init()` deterministically falls back to `DEFAULT_FALLBACK_RAM_BYTES = 128 MiB`.

### 3.2 Dynamic Metadata Placement & Reservation

Instead of a compile-time fixed 128 MiB array in `.bss`, `pmm.init()` places two contiguous arrays immediately after `kernel_end_phys = alignForward(@intFromPtr(&__kernel_end), PAGE_SIZE)` inside usable RAM:

```text
+--------------------+------------------------+------------------------+-----------------------+
| Kernel Image       | PMM Allocation Bitmap  | PMM Frame Refcounts    | Allocatable Free RAM  |
| 0x0 .. __kernel_end| 1 bit / 4 KiB page     | u16 / 4 KiB page       | [meta_end .. ram_top) |
+--------------------+------------------------+------------------------+-----------------------+
```

* `bitmap`: `total_pages / 8` bytes (`0` = free, `1` = allocated/reserved).
* `refcounts`: `total_pages * @sizeOf(u16)` bytes aligned to 64 bytes (`0` = free, `1..65535` = active references).
* On 128 MiB RAM (`32,768` pages): `4 KiB` bitmap + `64 KiB` refcounts = `68 KiB` (`17` pages), leaving well over `30,000` free pages so `TASK-002` assertions remain valid.
* Reservation order in `pmm.init()`:
  1. Mark `[0 .. total_pages)` reserved in `bitmap` (`0xFF`) with `refcounts[*] = 1`.
  2. Free only 4 KiB-aligned page frames covered completely by PVH `entry_type == 1` RAM entries (`bitmap = 0`, `refcounts = 0`).
  3. Re-reserve `[0 .. meta_end_phys)` (IVT/BDA, VGA/BIOS legacy low 1 MiB, kernel `.text`/`.rodata`/`.data`/`.bss`, PVH metadata if located here, PMM `bitmap` + `refcounts`) as well as non-RAM holes (EBDA, ACPI tables, PCI/LAPIC/IOAPIC MMIO gap around `3..4 GiB`).

### 3.3 Frame Reference Counting Rules

| Operation | Precondition | Mutation |
| :--- | :--- | :--- |
| `allocPage()` | Free bit in `bitmap` exists | Sets `bitmap` bit `= 1`, sets `refcounts[idx] = 1`, decrements `free_pages_count` |
| `incRef(phys)` | Page is allocated (`refcounts[idx] >= 1` and `< maxInt(u16)`) | Increments `refcounts[idx] += 1`; bitmap unchanged |
| `decRef(phys)` / `freePage(phys)` | Page is allocated (`refcounts[idx] >= 1`) | Decrements `refcounts[idx] -= 1`; ONLY when `refcounts[idx]` hits `0`, clears `bitmap` bit `= 0` and increments `free_pages_count` |
| `freeContiguousPages(phys, n)` | Allocated run `[phys .. phys + n*PAGE_SIZE)` | Decrements refcount for each page frame and frees cleared runs back to `bitmap` |
| `getRefCount(phys)` | `phys < managed_ram_bytes` | Returns `refcounts[idx]` |

---

## 4. Canonical Virtual Memory Map & Higher-Half Direct Map (HHDM)

### 4.1 Complete 64-Bit Canonical Layout

```text
0x0000_0000_0000_0000  +----------------------------------------------+
                       | Page 0 NULL Guard (Unmapped, 4 KiB)          |
0x0000_0000_0000_1000  +----------------------------------------------+
                       | Lower-Half Compatibility & User Space        |
                       | (PML4 entries 0..255, per-process isolated)  |
                       |   ELF segments, brk, mmap, stack (see Sec 5) |
0x0000_7FFF_FFFF_FFFF  +----------------------------------------------+
                       | Non-Canonical Address Hole                   |
0xFFFF_8000_0000_0000  +----------------------------------------------+
                       | Kernel Upper Half (PML4 entries 256..511)    |
0xFFFF_8880_0000_0000  +----------------------------------------------+
                       | Higher-Half Direct Map (HHDM, PML4 idx 273)  |
                       | 2 MiB huge pages: VA = HHDM_BASE + PA        |
                       | + uncached 4 KiB LAPIC / IOAPIC MMIO aliases |
0xFFFF_8900_0000_0000  +----------------------------------------------+
                       | Expandable Dynamic Kernel Heap (PML4 idx 274)|
                       | Shared PDPT across all CR3s; 4 KiB pages     |
                       | grown on demand up to 64 MiB (TASK-024)      |
0xFFFF_8900_0400_0000  +----------------------------------------------+
                       | Unallocated Gap                              |
0xFFFF_8A00_0000_0000  +----------------------------------------------+
                       | PCI MMIO Aperture (`KERNEL_MMIO_BASE`,       |
                       | PML4 idx 276, shared PDPT across all CR3s;   |
                       | 256 MiB uncached `PCD|PWT` BARs, TASK-028)   |
0xFFFF_8A00_1000_0000  +----------------------------------------------+
                       | Unallocated Gap                              |
0xFFFF_8B00_0000_0000  +----------------------------------------------+
                       | Guarded Kernel Stack Arena (`KERNEL_STACK_   |
                       | BASE`, PML4 idx 278, shared PDPT; 128 KiB    |
                       | stride: 4 KiB guard + 64 KiB RW- + top guard)|
0xFFFF_8B00_0400_0000  +----------------------------------------------+
                       | Reserved for Future Kernel Dynamic Space     |
0xFFFF_FFFF_FFFF_FFFF  +----------------------------------------------+
```

### 4.2 Compact Lower-Half Window & Compatibility Retention

Tinux's linker script (`linker.ld`) links kernel `.boot` and `.text` around physical `0x0010_0000` (1 MiB) and statically places `.bss` DMA buffers (e.g., VirtIO descriptors, kernel stacks, heap starting at `0x1000_0000`) within the first 1 GiB. To preserve full backward compatibility with `TASK-001`..`TASK-022`, `vmm.init()` creates BOTH:

1. **Higher-Half Direct Map (`HHDM_BASE = 0xFFFF_8880_0000_0000`, PML4 index `273`):**
   * Supervisor-only (`PTE_PRESENT | PTE_WRITABLE | PTE_HUGE`, NO `PTE_USER`).
   * Maps physical range `[0 .. max(1 GiB, pmm.getManagedRamBytes()))` in 2 MiB pages (`mapHuge2MiB`), consuming only 2-5 page-table frames for 1-4 GiB.
   * Maps IOAPIC (`0xFEC0_0000`) and LAPIC (`0xFEE0_0000`) as 4 KiB uncached (`PTE_CACHE_DISABLE`) pages at `HHDM_BASE + 0xFEC0_0000` and `HHDM_BASE + 0xFEE0_0000`.
2. **Supervisor-Only Lower-Half Compatibility Map:**
   * Identity-maps `[0x1000 .. min(managed_ram_bytes, 128 MiB))` plus legacy MMIO `0xFEC0_0000` / `0xFEE0_0000` with `PTE_PRESENT | PTE_WRITABLE` (supervisor-only, Page 0 left unmapped).
   * Preserves `TASK-003` (`vmm.translate(kpml4, 0x0010_0000) == 0x0010_0000`) and physical-equals-virtual kernel image/DMA buffers.

### 4.3 `HHDM` Physical Access Helpers & `PTE_HUGE` Translation

All physical-frame reads/writes in `vmm.zig`, `pmm.zig`, `uaccess.zig`, `elf.zig`, and `fault.zig` convert physical addresses through `vmm.physToKernelVirt(phys)`:

```zig
pub const HHDM_BASE: usize = 0xFFFF_8880_0000_0000;

pub inline fn isHhdmActive() bool {
    return hhdm_active;
}

pub inline fn physToHhdm(phys: usize) usize {
    return HHDM_BASE + phys;
}

pub inline fn hhdmToPhys(virt: usize) usize {
    return virt - HHDM_BASE;
}

pub inline fn physToKernelVirt(phys: usize) usize {
    return if (hhdm_active) HHDM_BASE + phys else phys;
}
```

* Before `vmm.init()` switches `CR3`, `hhdm_active == false` so `boot.S`'s 1 GiB identity map is used safely.
* Immediately after switching `CR3` in `vmm.init()`, `hhdm_active` becomes `true`, routing all subsequent page-table mutations, frame copies, PMM zeroing, and `uaccess` physical accesses through `HHDM_BASE + phys`.
* **Mandatory Huge-Page Translation Rule:** Both `vmm.translate()` and `vmm.getPteFlags()` MUST test `(pde & PTE_HUGE) != 0` at the PD level. If `PTE_HUGE` is set, `translate()` returns `(pde & PDE_HUGE_ADDR_MASK) + (vaddr & 0x1F_FFFF)` and `getPteFlags()` returns `pde & 0xFFF`, never dereferencing a 2 MiB frame address as a 4 KiB PT.

### 4.4 Shared PCI BAR MMIO Aperture (`KERNEL_MMIO_BASE`, `TASK-028`)

* **`vmm.init()`** pre-allocates the supervisor-only PDPT at `kpml4.entries[KERNEL_MMIO_PML4_IDX]` (`276`, corresponding to `KERNEL_MMIO_BASE = 0xFFFF_8A00_0000_0000`) with `PTE_PRESENT | PTE_WRITABLE` so `createFreshUserPml4()` propagates the same PDPT pointer into every Ring 3 `AddressSpace`.
* **`vmm.mapMmioRange(phys_addr, size_bytes)`** acquires `mmio_lock` (`LockRank.mmio = 62`), allocates 4 KiB-aligned virtual aperture space inside `[KERNEL_MMIO_BASE .. KERNEL_MMIO_BASE + 256 MiB)`, and maps physical PCI BAR windows with `PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | PTE_WRITE_THROUGH` (no `PTE_USER`).
* **`pmm.allocContiguousPages(num_pages)` / `pmm.allocZeroedContiguousPages(num_pages)`** allocate contiguous multi-page physical runs (used by `src/mm/dma.zig` for VirtIO split rings and scatter-gather staging buffers) via pure `findContiguousFreeRun()`.

### 4.5 Kernel Section `W^X` Permissions & Signal Trampoline Page (`TASK-034`)

* **`linker.ld` Section Boundaries:** Exports 4 KiB-aligned symbols `__text_start..__text_end`, `__rodata_start..__rodata_end` (covering `.rodata`, `.eh_frame_hdr`, `.eh_frame`, `.tinux_extable`), and `__data_start..__kernel_end`.
* **Supervisor `W^X` Mapping:** `vmm.init()` maps `.text` and AP trampoline `0x8000` as `R-X` (`PTE_PRESENT`), `.rodata`..`__rodata_end` as `R--` (`PTE_PRESENT | PTE_NO_EXECUTE`), and `.data`/`.bss`/HHDM/heap/MMIO/kernel stacks as `RW-` (`PTE_PRESENT | PTE_WRITABLE | PTE_NO_EXECUTE`).
* **User Signal Trampoline (`SIGTRAMP_VADDR = 0x0000_7FFF_FFFF_E000`):** Mapped `R-X` (`PTE_PRESENT | PTE_USER`) into every `createFreshUserPml4()` for `rt_sigreturn` without `SA_RESTORER` while keeping the user stack strictly non-executable (`NX`).

---

## 5. User Space Memory Regions, `AddressSpace`, and `VmaTable`

### 5.1 Lower-Half User Layout

```text
0x0000_0000  +----------------------------------------------------------------+
             | NULL Pointer Guard Region (Unmapped)                           |
0x0040_0000  +----------------------------------------------------------------+
             | User ELF Text / Rodata / Data / BSS (MAIN_PIE_LOAD_BIAS)       |
             +----------------------------------------------------------------+
             | Process Heap (sys_brk, grows upward from aligned max_vaddr)    |
0x0078_0000  +----------------------------------------------------------------+
             | User Stack Guard Floor (USER_STACK_LIMIT, 512 KiB max growth)  |
             |   User Stack Demand Growth Area (grows downward toward limit)  |
0x0080_0000  +----------------------------------------------------------------+
             | Initial User Stack (USER_STACK_BOTTOM..TOP, 32 KiB mapped)     |
0x0080_8000  +----------------------------------------------------------------+
             | Unmapped Gap / Kernel Compatibility Window (Supervisor-only)   |
0x1800_0000  +----------------------------------------------------------------+
             | Dynamic Linker Interpreter Bias (INTERP_LOAD_BIAS)             |
0x2000_0000  +----------------------------------------------------------------+
             | User Dynamic Mappings (DEFAULT_MMAP_BASE, sys_mmap upward)     |
             | Supports full canonical range below USER_ADDR_MAX              |
0x0000_7FFF_FFFF_E000  +------------------------------------------------------+
                       | Signal Return Trampoline (`SIGTRAMP_VADDR`, R-X)    |
0x0000_7FFF_FFFF_F000  +------------------------------------------------------+
                       | Top Non-Canonical Boundary                          |
0x0000_7FFF_FFFF_FFFF  +------------------------------------------------------+
```

### 5.2 `AddressSpace` and `VmaTable` Model (`src/mm/vma.zig`)

Each process owns a reference-counted `AddressSpace` allocated from a fixed pool (`MAX_ADDRESS_SPACES = task.MAX_TASKS`, 16 in Phase 2 Stage A before `TASK-024` dynamic collections):

* **`AddressSpace` fields:**
  * `in_use: bool`, `ref_count: u32` (`1` on process creation; incremented for `CLONE_VM` threads; freed ONLY when `ref_count` drops `1 -> 0`)
  * `pml4_phys: usize`
  * `brk_start: usize`, `brk_current: usize`, `next_mmap_vaddr: usize`
  * `vmas: VmaTable` (`MAX_VMAS = 64` sorted, non-overlapping half-open `[start, end)` intervals; ~3 KiB per address space)
* **`Vma` fields:**
  * `start: usize`, `end: usize` (page-aligned, `start < end`, strictly inside `[USER_ADDR_MIN, USER_ADDR_MAX)`)
  * `prot: u32` (`PROT_NONE`, `PROT_READ`, `PROT_WRITE`, `PROT_EXEC`)
  * `flags: VmaFlags` (`shared`, `private`, `anonymous`, `grows_down`, `user_mapped`)
  * `kind: VmaKind` (`elf_segment`, `heap_brk`, `anon_mmap`, `file_mmap`, `user_stack`)
  * `file_node_idx: usize`, `file_offset: usize`, `file_len: usize` (retained for `file_mmap` provenance and split tracking)

### 5.3 Interval Operations & Invariants

All `VmaTable` operations are pure algorithms runnable on the host (`zig build test`):

1. **`insert(vma)`:** Inserts `[start, end)` in sorted order if no existing VMA overlaps; returns `error.Overlap` or `error.TableFull`. Adjacent `anon_mmap` / `heap_brk` / `user_stack` extensions may be updated without fragmentation.
2. **`insertOverwrite(vma)` (`MAP_FIXED` semantics):** Trims left overlaps, trims right overlaps, deletes strictly contained VMAs, splits straddling VMAs (`old_start < new_start < new_end < old_end`), adjusting `file_offset` and `file_len` on preserved sub-intervals before inserting `vma`.
3. **`find(addr)`:** Binary search (`O(log N)`) returning `*Vma` where `vma.start <= addr < vma.end`, or `null`.
4. **`findFreeRegion(hint_start, len, limit_max)`:** Scans existing sorted gaps starting at `max(hint_start, DEFAULT_MMAP_BASE)` (wrapping once from `DEFAULT_MMAP_BASE` if needed) to locate a page-aligned gap `>= len`, advancing `next_mmap_vaddr`.
5. **`removeRange(start, end)` (`sys_munmap` / shrinking `sys_brk`):** Removes `[start, end)` across all intersecting VMAs (full delete, head trim, tail trim, or split into left + right sub-VMAs with updated `file_offset` / `file_len`). Returns `-ENOMEM` if allocation of a split slot exceeds `MAX_VMAS`.
6. **`updateProtRange(start, end, new_prot)` (`sys_mprotect`):**
   * First verifies `[start, end)` is **completely covered** by contiguous VMAs with no unmapped holes (POSIX/Linux requirement; otherwise returns `error.UnmappedGap` -> `-ENOMEM` with zero partial modification).
   * Atomically splits boundary VMAs if `[start, end)` partially overlaps them and sets `prot = new_prot` across `[start, end)`.
7. **ELF Boundary Page Union (`src/proc/elf.zig`):** If two consecutive `PT_LOAD` segments share a 4 KiB page boundary, the shared page's VMA retains the permission union (`old_prot | new_prot`) so text/rodata/data boundaries remain accessible.

### 5.4 User Stack Auto-Growth Bounds

* `elf.zig` initially maps `[USER_STACK_BOTTOM, USER_STACK_TOP)` (`0x0080_0000 .. 0x0080_8000`, 32 KiB) and registers a `user_stack` VMA with `grows_down = true` and `prot = PROT_READ | PROT_WRITE`.
* Accesses below `USER_STACK_BOTTOM` down to `USER_STACK_LIMIT = 0x0078_0000` (512 KiB total stack ceiling) extend `stack_vma.start` downward one page at a time only if:
  1. `page_vaddr >= cur_as.brk_current + PAGE_SIZE` (preserves at least 1 guard page above heap `brk`), and
  2. `[page_vaddr, stack_vma.start)` overlaps NO existing VMA (`elf_segment`, `anon_mmap`, etc.).

---

## 6. Process Address Space Isolation, CoW `fork`, and Reclamation

### 6.1 Kernel-User Directory Separation

Each user process owns an independent 4-level page-table root created via `vmm.createFreshUserPml4()`:

* **Upper Half (PML4 entries `256..511`):** Copied verbatim from `kernel_pml4_phys` (including `HHDM` at PML4 index `273` and the Expandable Dynamic Kernel Heap at PML4 index `274`). This guarantees `HHDM`, dynamic kernel heap arenas, kernel code, IDT/ISR stacks, and `SYSCALL` entry work cleanly across every `CR3`.
* **Pre-Allocated Shared Kernel Heap PDPT (`PML4[274]`):** `vmm.init()` pre-allocates a supervisor-only `PDPT` page for `PML4[274]` (`KERNEL_HEAP_EXT_BASE = 0xFFFF_8900_0000_0000`) before any user PML4 is created. Every `createFreshUserPml4()` copies that `PDPT` pointer verbatim, so later `heap.growHeap()` mappings into `[0xFFFF_8900_0000_0000, 0xFFFF_8900_0400_0000)` are immediately visible across all existing and future `CR3`s without cross-PML4 synchronization, while `destroyUserPml4()` walks only `0..255` and never frees upper-half tables.
* **Lower Half Compatibility (PML4 index `0`, PDPT `0`, PD entries `0..511`, PDPT `3`):** Shares supervisor-only kernel identity/heap/MMIO entries (`PTE_USER == 0`) so kernel subsystems remain addressable during interrupts and syscalls.
* **User Private Mappings (PML4 entries `0..255`):** Any user-accessible mapping sets `PTE_USER = 1` on its PML4/PDPT/PD/PT directory chain and leaf PTE.

During a task switch, `CR3` is updated with modern Zig `0.17.1` syntax:

```zig
pub inline fn loadCr3(pml4_phys: usize) void {
    asm volatile ("mov %[phys], %%cr3"
        :
        : [phys] "r" (pml4_phys),
        : .{ .memory = true }
    );
}
```

### 6.2 Copy-on-Write (CoW) `fork` Protocol (`vmm.cloneUserPml4Cow`)

`sys_fork` (and `sys_clone` without `CLONE_VM`) duplicates only page-table metadata and shares physical user frames via CoW:

1. Allocate child `AddressSpace` and clone parent `VmaTable` (`child_as.vmas.cloneFrom(&parent_as.vmas)`).
2. `cloneUserPml4Cow(parent_pml4)` creates a fresh child PML4 (`createFreshUserPml4`) and walks lower-half PML4 entries `0..255`.
3. It descends **only** through directory entries (`PML4E`, `PDPTE`, `PDE`) where `(entry & PTE_PRESENT) != 0`, `(entry & PTE_USER) != 0`, and `(entry & PTE_HUGE) == 0` -- supervisor-only kernel tables are never cloned or mutated.
4. For each leaf PTE in a user PT:
   * If `(pte & PTE_USER) == 0`: supervisor entry shared from kernel; copy verbatim without touching `pmm` refcounts.
   * If `(pte & PTE_USER) != 0` and `(pte & (PTE_PRESENT | PTE_PROT_NONE)) != 0`:
     * Extract `frame_phys = @intCast(pte & PTE_ADDR_MASK)`.
     * If `(pte & (PTE_WRITABLE | PTE_COW)) != 0`: clear `PTE_WRITABLE` and set `PTE_COW` on **both** parent PTE and child PTE, then execute `invlpg(leaf_vaddr)` for the parent so no stale writable TLB entry survives.
     * For read-only shared or `PTE_PROT_NONE` user leaves: copy `pte` directly into child PT.
     * In **all** user leaf cases (writable->CoW, already-CoW, read-only, or `PROT_NONE`), call `pmm.incRef(frame_phys)`.
5. Result: zero physical user data pages are copied during `fork`.

### 6.3 CoW Write Break Protocol

When a user write hits a leaf with `(pte & PTE_COW) != 0` AND the owning `Vma` at `vaddr` permits writes (`(vma.prot & PROT_WRITE) != 0`):

```text
CoW Write Fault at vaddr (old_phys = pte & PTE_ADDR_MASK)
  |
  +-- pmm.getRefCount(old_phys) == 1 (Sole remaining owner)
  |     -> Set PTE_WRITABLE, clear PTE_COW in-place
  |     -> vmm.invlpg(page_vaddr)
  |     -> Zero physical frames allocated or copied
  |
  +-- pmm.getRefCount(old_phys) > 1 (Shared with parent/siblings)
        -> new_phys = pmm.allocZeroedPage()
        -> @memcpy(HHDM[new_phys], HHDM[old_phys]) (4096 bytes)
        -> Replace PTE with new_phys | (old_flags & ~PTE_COW) | PTE_WRITABLE | PTE_PRESENT
        -> pmm.decRef(old_phys)
        -> vmm.invlpg(page_vaddr)
```

### 6.4 Address Space Reclamation (`vmm.destroyUserPml4`)

When `AddressSpace.ref_count` transitions `1 -> 0` (thread/process exit or zombie reap in `wait4` / `execve`):

1. **Invariant:** Never call `destroyUserPml4(pml4)` while active `CR3 == pml4`; switch `CR3` to the new `pml4` (on `execve`) or next task's `pml4` (on exit/reap) first.
2. Walk lower-half PML4 entries `0..255`:
   * Descend only where `(entry & PTE_PRESENT) != 0`, `(entry & PTE_USER) != 0`, and `(entry & PTE_HUGE) == 0`.
   * On each user leaf PTE (`(pte & PTE_USER) != 0` and `(pte & (PTE_PRESENT | PTE_PROT_NONE)) != 0`), clear the PTE and call `pmm.decRef(pte & PTE_ADDR_MASK)`.
   * Never free supervisor-only kernel tables or kernel leaves (`PTE_USER == 0`).
   * Free each private user PT, PD, PDPT table frame (and finally `pml4_phys` itself) via `pmm.decRef`.

---

## 7. Lazy Demand Paging, `mprotect`/`munmap`, `uaccess`, and Host Testing

### 7.1 Lazy Anonymous `sys_mmap` vs File-Backed `sys_mmap`

* **Anonymous `sys_mmap` (`MAP_ANONYMOUS`):** Validates arguments (`len > 0`, `prot`, `flags`), acquires virtual range (`MAP_FIXED` via `insertOverwrite`, otherwise `findFreeRegion`), records a VMA in `AddressSpace.vmas`, and returns `base_vaddr` with **zero physical pages allocated upfront**. Physical frames are faulted in lazily on first touch (zeroed 4 KiB frame via `#PF` or `uaccess`). On `MAP_FIXED` overwrite of an existing region, any previously mapped PTEs in `[base, top)` are first unmapped (`unmapUserPage` + `pmm.decRef` + `invlpg`) so old contents vanish and pages are never leaked.
* **File-Backed `sys_mmap`:** Reads VFS inode data across `[0, copy_len)` into newly mapped pages on `mmap` (preserving `close(fd)` after `mmap` semantics in VFS/tmpfs), enforces `PROT_WRITE` on initial PTE flags, and records a `file_mmap` VMA so `munmap`, `mprotect`, and CoW `fork` operate uniformly.

### 7.2 Real `sys_munmap` and `sys_mprotect`

* **`sys_munmap(addr, len)`:** Rejects non-page-aligned `addr` or `len == 0` with `-EINVAL`; verifies bounds `< USER_ADDR_MAX`. Walks 4 KiB pages across `[addr, alignForward(addr + len, PAGE_SIZE))`: calls `vmm.unmapUserPage(pml4, page)` (handles both `PTE_PRESENT` and `PTE_PROT_NONE` user leaves, ignores `PTE_USER == 0`), calls `pmm.decRef(phys)` on each unmapped user frame, and calls `vmas.removeRange(addr, aligned_end)`.
* **`sys_mprotect(addr, len, prot)`:**
  * Rejects non-page-aligned `addr` or invalid `prot` bits with `-EINVAL`. Zero `len` returns `0` after alignment check.
  * Calls `vmas.updateProtRange(addr, aligned_end, prot)` (returns `-ENOMEM` if any sub-range is unmapped or metadata splits overflow).
  * Updates existing leaf PTEs (`PTE_PRESENT` or `PTE_PROT_NONE`):
    * **`prot == PROT_NONE`:** Clear `PTE_PRESENT | PTE_WRITABLE`, set `PTE_PROT_NONE | PTE_USER`, **preserve** physical frame address and `PTE_COW`, call `invlpg`.
    * **Readable (`PROT_READ` without `PROT_WRITE`):** Clear `PTE_PROT_NONE | PTE_WRITABLE`, set `PTE_PRESENT | PTE_USER`, **preserve `PTE_COW` if set**, call `invlpg`.
    * **Writable (`(prot & PROT_WRITE) != 0`):** Clear `PTE_PROT_NONE`, set `PTE_PRESENT | PTE_USER`. **CRITICAL CoW INVARIANT:** If `PTE_COW` is set, keep `PTE_WRITABLE == 0` and keep `PTE_COW == 1` so the next write triggers CoW break cleanly instead of silently mutating a shared parent frame. Otherwise set `PTE_WRITABLE`. Call `invlpg`.

### 7.3 Unified `uaccess` Fault Resolution Contract

Kernel system calls inspect and copy user memory in Ring 0 without triggering CPU `#PF` recovery directly on invalid user buffers. Therefore `src/mm/uaccess.zig` integrates directly with `src/mm/fault.zig`:

* Before rejecting an unmapped or read-only user page in `validateUserRangeIn`, `copyFromUser`, `copyToUserIn`, `copyCString`, or `copyCStringPreview`, `uaccess` calls `fault.resolveKernelUserAccess(pml4_phys, page_vaddr, mode)`:
  * Resolves lazy anonymous demand pages and downward stack growth when the `Vma` covers `page_vaddr` with compatible permissions (e.g., `read(fd, lazy_mmap_buf, n)` or `wait4(pid, lazy_stack_status, ...)`).
  * Breaks `PTE_COW` cleanly before kernel writes into a `fork`-shared user buffer (`copyToUserIn` / `writeStruct`), isolating child/parent writes inside syscalls as well as Ring 3 instructions.
  * Still strictly returns `-EFAULT` for `PTE_PROT_NONE`, unmapped addresses outside VMAs, kernel pointers, and writes into read-only (`!PROT_WRITE`) VMAs (preserving `TASK-022` `uaccess_test.zig` negative checks).

### 7.4 Host Unit Test Strategy (`src/host_tests.zig`)

Architecture-independent logic MUST be validated natively on the host with `zig build test`:
* Xen PVH `HvmStartInfo` / `HvmMemmapEntry` size, offsets, magic check, hole-clamping, and metadata placement calculations.
* `HHDM` virtual/physical conversion arithmetic and 2 MiB `PTE_HUGE` translation offsets.
* `VmaTable` exhaustive interval state machine (`insert`, `insertOverwrite` split/trim, `findFreeRegion`, `removeRange` middle split, `updateProtRange` split + `-ENOMEM` gap rollback, `cloneFrom`).
* `PTE_COW` / `PTE_PROT_NONE` bit preservation across simulated permission transitions.
