# Tinux Implementation Specification: TASK-023

> **Document Status:** APPROVED FOR BUILDER EXECUTION
> * **Architect (Structure & Harness):** AI System Architect
> * **Auditor (Low-Level & ABI Contract):** AI Code Auditor
> * **Target Builder:** Autonomous AI Builder Agent
> * **Prerequisite:** `TASK-022` Passed (`uaccess` TCB boundary, modular `src/personality/linux/`, `zig build test`, and full 20-milestone Phase 1 regression PASS on Zig `0.17.1`)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification. Preserve 100% Phase 1 runtime behavior across `TASK-001`..`TASK-020` and `TASK-022`.
2. **Strict Zig `0.17.1` Freestanding Idioms:**
   Follow Section 1 ("Zig Idiom Cheat Sheet") exclusively. Zero deprecated `0.13.0` built-ins.
3. **Compile-Time ABI Verification:**
   PVH boot structures (`HvmStartInfo`, `HvmMemmapEntry`), `PageTable`, `TrapFrame`, and `SyscallFrame` MUST retain `comptime` `@sizeOf` and `@offsetOf` assertions.
4. **3-Strike Escalation Protocol (Halt on 3rd Failure):**
   * If compilation, `zig build test`, or `./scripts/verify_qemu.sh` fails **3 consecutive times**, halt speculative fixes.
   * Run `./scripts/triage_crash.py --out ESCALATION_REPORT.md` and complete the Section 7 escalation report template.
5. **Design-Doc-First & Original Implementation Gate:**
   * Verify `docs/architecture/PAGE_TABLE_LAYOUT.md` and `docs/architecture/INTERRUPT_MAP.md` are reviewed before editing source files.
   * Implement strictly from scratch using only the normative public specifications in Section 2.1. Zero code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated / Unsafe) | Required (Zig `0.17.1` Pattern) |
| :--- | :--- | :--- |
| Physical RAM access after `vmm.init()` | Raw `@as(*T, @ptrFromInt(phys))` | `@as(*T, @ptrFromInt(vmm.physToKernelVirt(phys)))` |
| Page protection bits (Phase 2 Stage A) | Setting `PTE_NO_EXECUTE` (`1 << 63`) without `EFER.NXE` | Omit `PTE_NO_EXECUTE` in hardware PTE until `TASK-034`; track exec intent in `Vma.prot` |
| Huge page traversal | Assuming every present PDE points to a 4 KiB PT | Check `(pde & PTE_HUGE) != 0` in `vmm.translate` and `vmm.getPteFlags` |
| CoW permission enforcement | Overwriting `PTE_COW` in `sys_mprotect` | Preserve `PTE_COW` and keep `PTE_WRITABLE == 0` until write-break |
| Inline asm clobbers | `::: "memory"` | `::: .{ .memory = true }` (confined to Layer 1 `src/arch/`, `src/mm/vmm.zig`, `timer.zig`) |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints | `@setCold(true)` | `@branchHint(.cold)` / `@branchHint(.likely)` |
| Array initialization | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-023`
* **Title:** `Dynamic PMM, Higher-Half Direct Map (HHDM), VMA Table, CoW Fork, and #PF to SIGSEGV`
* **Subsystem:** `arch/x86_64`, `mm/pmm`, `mm/vmm`, `mm/vma`, `mm/fault`, `mm/uaccess`, `proc`, `personality/linux`
* **Roadmap Reference:** `docs/ROADMAP_PHASE2.md` (Stage A)
* **Target Files to Create:**
  * `src/mm/vma.zig` (`AddressSpace` refcounted pool, `Vma`, sorted non-overlapping `VmaTable`, interval insert/overwrite/split/remove/mprotect/clone algorithms)
  * `src/mm/fault.zig` (`#PF` error bits, `handlePageFault`, `resolveKernelUserAccess`, CoW break, anonymous demand paging, downward stack growth)
  * `src/user/cow_vma_test.zig` (Ring 3 `TASK-023` verifier for CoW sharing/isolation, PMM frame reclaim on child exit, lazy anonymous `mmap`, `munmap`, `mprotect`, custom `SIGSEGV` recovery, and `SIG_DFL` child `SIGSEGV` termination)
* **Target Files to Modify:**
  * `build.zig` (Disable kernel-mode `mmx`/`sse`/`sse2`/`avx`/`avx2`/`x87`, add `soft_float`, and set `.red_zone = false` so `#PF`/IRQ handlers never clobber Ring 3 XMM/SSE state across `iretq`)
  * `src/arch/x86_64/boot.S` (Preserve initial `%ebx` Xen PVH `hvm_start_info` physical pointer in `pvh_start_info_phys`)
  * `src/arch/x86_64/syscall_entry.S` (Export `resumeSyscallFrame(frame: *SyscallFrame)`)
  * `src/arch/x86_64/syscall.zig` (Declare `pub extern fn resumeSyscallFrame(frame: *SyscallFrame) callconv(.c) noreturn;`)
  * `src/arch/x86_64/idt.zig` (Route Vector 14 `#PF` through `fault.handlePageFault`, `signal.deliverTrapSignal`, and `task.terminateCurrentTaskBySignal` + `syscall_arch.resumeSyscallFrame`)
  * `src/mm/pmm.zig` (Xen PVH memmap parser, dynamic `bitmap` + `refcounts: [*]u16` up to `4 GiB`, `incRef`, `decRef`, `getRefCount`, `getManagedRamBytes`, `physToKernelVirt` zeroing)
  * `src/mm/vmm.zig` (`HHDM_BASE`, `PTE_COW`, `PTE_PROT_NONE`, `PDE_HUGE_ADDR_MASK`, `physToHhdm`/`hhdmToPhys`/`isHhdmActive`/`physToKernelVirt`, 2 MiB `HHDM` mapping in `init`, `PTE_HUGE`-aware `translate`/`getPteFlags`, `unmapUserPage`, `updatePageProt`, upper-half copy in `createFreshUserPml4`, `cloneUserPml4Cow`, `destroyUserPml4`)
  * `src/mm/uaccess.zig` (Access physical frames through `vmm.physToKernelVirt` and resolve CoW / lazy demand pages via `fault.resolveKernelUserAccess`)
  * `src/proc/elf.zig` (Access physical frames via `vmm.physToKernelVirt`; define `USER_STACK_LIMIT = 0x0078_0000`; register `PT_LOAD` and initial `user_stack` VMAs into `AddressSpace`)
  * `src/proc/signal.zig` (Add `deliverTrapSignal(frame: *TrapFrame, sig: usize) bool` for synchronous `#PF` -> `SIGSEGV` handler setup)
  * `src/proc/task.zig` (Track `as_idx: ?usize` on `Task`; manage `AddressSpace` lifecycle in `initPid1`, `forkCurrentTask`, `cloneCurrentTask`, `terminateCurrentTaskBySignal`, thread exit, and zombie cleanup)
  * `src/personality/linux/sys_mm.zig` (VMA-backed lazy anonymous `sys_mmap`, `MAP_FIXED` unmap+overwrite, file-backed `sys_mmap`, real `sys_munmap`, real `sys_mprotect`, VMA-backed `sys_brk` grow/shrink)
  * `src/personality/linux/sys_proc.zig` (`handleExecve` safe new `AddressSpace` activation + old release, `handleWait4` signal-exit `wstatus` + reaped `AddressSpace` release, `handleExit`/`handleExitGroup` `AddressSpace` release)
  * `src/host_tests.zig` (Host unit tests for PVH memmap parsing, dynamic PMM layout math, `HHDM` math, `VmaTable` interval operations, and CoW/`PROT_NONE` bit preservation)
  * `src/main.zig` (Add `.TASK_023` to `TaskId`, `comptime` `refAllDecls` for `vma` and `fault`, wire `vma.init()` and `AddressSpace` initialization for PID 1)
  * `scripts/verify_qemu.sh` (Build `src/user/cow_vma_test.zig` into `/bin/cow_vma_test` for `TASK_NUM >= 23`, add optional `TINUX_QEMU_MEM`, and add interactive `23)` test runner)
* **Read-Only Reference Files:**
  * `docs/architecture/PAGE_TABLE_LAYOUT.md`
  * `docs/architecture/INTERRUPT_MAP.md`
  * `docs/ROADMAP_PHASE2.md`
  * `linker.ld`
  * `src/uapi/linux.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/PAGE_TABLE_LAYOUT.md` (Updated: specifies Xen PVH dynamic PMM & `u16` frame refcounts, `HHDM_BASE = 0xFFFF_8880_0000_0000` 2 MiB huge-page direct map & `PTE_HUGE` translation rule, `PTE_COW`/`PTE_PROT_NONE`, `AddressSpace` & `VmaTable`, CoW `fork`, lazy demand paging, `sys_munmap`/`sys_mprotect`, and `uaccess` fault hook)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: aligns `TrapFrame` stack layout and defines Vector 14 `#PF` resolution state machine, `TrapFrame` -> `SignalFrame` custom `SIGSEGV` delivery, `resumeSyscallFrame` default termination, and `wait4` status encoding)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A (4-Level Paging, 2 MiB Page Directory Entries, `CR2`, Page-Fault Error Code bits, `INVLPG`, `SYSCALL`/`SYSRET`, `IRET`)
  * Xen Project PVH Direct Boot Protocol Specification v1 (`XEN_ELFNOTE_PHYS32_ENTRY`, `hvm_start_info`, `hvm_memmap_table_entry`)
  * System V AMD64 Application Binary Interface Specification (Initial Stack, 128-Byte Red Zone, 16-Byte Stack Alignment)
  * POSIX.1-2024 (IEEE Std 1003.1) (`mmap`, `munmap`, `mprotect`, `fork`, `wait`, `sigaction`, synchronous `SIGSEGV` semantics)
  * Linux x86_64 System Call ABI & `man-pages` (`brk`, `mmap`, `mprotect`, `munmap`, `fork`, `clone`, `wait4`, `rt_sigreturn`)
  * Zig `0.17.1` Language Reference (`extern struct`, `packed struct`, `callconv(.c)`, `@splat`, `@branchHint`, inline `asm`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external OS repository.

---

## 3. Linux ABI, Memory Layout & Fault Contract (Audited)

### 3.1 System Call Signatures Affected (`x86_64`)

| Syscall | Number | `rdi` | `rsi` | `rdx` | `r10` | `r8` | `r9` | Return (`rax`) |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `sys_mmap` | `9` | `addr: usize` | `len: usize` | `prot: usize` | `flags: usize` | `fd: usize` | `off: usize` | mapped vaddr or `-errno` |
| `sys_mprotect` | `10` | `addr: usize` | `len: usize` | `prot: usize` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_munmap` | `11` | `addr: usize` | `len: usize` | `-` | `-` | `-` | `-` | `0` or `-errno` |
| `sys_brk` | `12` | `new_brk: usize` | `-` | `-` | `-` | `-` | `-` | active break vaddr |
| `sys_clone` | `56` | `flags` | `stack` | `ptid` | `ctid` | `tls` | `-` | child PID / `0` or `-errno` |
| `sys_fork` | `57` | `-` | `-` | `-` | `-` | `-` | `-` | child PID / `0` or `-errno` |
| `sys_wait4` | `61` | `pid: isize` | `wstatus_ptr` | `options` | `rusage` | `-` | `-` | reaped PID / `0` or `-errno` |

### 3.2 Error Return Values & Validation Precedence

1. **`-EINVAL` (22):**
   * `sys_mmap`: `len == 0`, `(flags & (MAP_SHARED | MAP_PRIVATE)) == 0`, both `MAP_SHARED` and `MAP_PRIVATE` set, unaligned non-zero `offset` on file mapping, or `MAP_FIXED` with unaligned `addr` or `addr < USER_ADDR_MIN`.
   * `sys_munmap`: `(addr & 0xFFF) != 0` or `len == 0`.
   * `sys_mprotect`: `(addr & 0xFFF) != 0` or `prot & ~(PROT_READ | PROT_WRITE | PROT_EXEC) != 0`.
2. **`-ENOMEM` (12):**
   * `sys_mmap`: Address arithmetic overflow, range exceeds `USER_ADDR_MAX`, `VmaTable` full (`MAX_VMAS = 64`), no non-overlapping free region, or page-table / frame exhaustion.
   * `sys_mprotect`: `addr + aligned_len` overflows or exceeds `USER_ADDR_MAX`, any sub-page in `[addr, alignForward(addr + len, PAGE_SIZE))` is not covered by a VMA, or splitting VMAs exceeds `MAX_VMAS`.
   * `sys_munmap`: Range exceeds `USER_ADDR_MAX` or splitting an enclosing VMA exceeds `MAX_VMAS`.
   * `sys_fork` / `sys_clone`: `MAX_TASKS` / `MAX_ADDRESS_SPACES` / PMM page exhaustion.
3. **`-EBADF` (9) / `-EFAULT` (14):**
   * `sys_mmap`: Invalid FD when `(flags & MAP_ANONYMOUS) == 0` -> `-EBADF` (note: keep existing `sys_mm` behavior if FD is unused/non-VFS).
   * `sys_wait4` / `uaccess`: `status_ptr` unmapped, kernel address, `PROT_NONE`, or read-only VMA -> `-EFAULT`.

### 3.3 `wait4` Signal-Termination Encoding & `#PF` Contract

* **Normal Exit (`term_sig == 0`):** `wstatus = (exit_status & 0xFF) << 8`.
* **Signal Termination (`term_sig != 0`, e.g., `SIGKILL = 9`, `SIGSEGV = 11`):**
  * `wstatus = ((exit_status & 0xFF) << 8) | (term_sig & 0x7F)` (where `exit_status = 128 + term_sig`, e.g., `SIGSEGV` -> `0x8B0B`, `SIGKILL` -> `0x8909`).
  * Preserves Phase 1 `adversarial_task10_challenger.zig` (`(reaped_status >> 8) & 0xFF == 137`) while encoding `WTERMSIG(wstatus) = wstatus & 0x7F` (`11` for `SIGSEGV`, `9` for `SIGKILL`).
* **Synchronous `SIGSEGV` Rules:**
  * User `#PF` that fails CoW, demand paging, and stack growth invokes `signal.deliverTrapSignal(frame, SIGSEGV)` ONLY if `!cur.in_signal_handler`, `sa_handler > 1`, and `SIGSEGV` is unmasked in `cur.sig_mask`.
  * Otherwise: PID 1 dumps `#PF` diagnostics and calls `io.qemuExit(.failure)`; non-PID-1 child calls `task.terminateCurrentTaskBySignal(SIGSEGV)` and exits ISR via `syscall_arch.resumeSyscallFrame(next_frame)`.

---

## 4. Exact Data Structures & Signatures

### 4.1 `src/mm/pmm.zig` (PVH Memmap & Frame Refcounts)

```zig
pub const PAGE_SIZE: usize = 4096;
pub const DEFAULT_FALLBACK_RAM_BYTES: usize = 128 * 1024 * 1024;
pub const MAX_MANAGED_RAM_BYTES: usize = 4 * 1024 * 1024 * 1024; // 4 GiB
pub const XEN_HVM_START_MAGIC_VALUE: u32 = 0x336e_c578;
pub const PVH_MEMMAP_TYPE_RAM: u32 = 1;

pub const HvmStartInfo = extern struct {
    magic: u32,
    version: u32,
    flags: u32,
    nr_modules: u32,
    modlist_paddr: u64,
    rsdp_paddr: u64,
    cmdline_paddr: u64,
    memmap_paddr: u64,
    memmap_entries: u32,
    reserved: u32,

    comptime {
        std.debug.assert(@sizeOf(HvmStartInfo) == 56);
        std.debug.assert(@offsetOf(HvmStartInfo, "memmap_paddr") == 40);
        std.debug.assert(@offsetOf(HvmStartInfo, "memmap_entries") == 48);
    }
};

pub const HvmMemmapEntry = extern struct {
    addr: u64,
    size: u64,
    entry_type: u32,
    reserved: u32,

    comptime {
        std.debug.assert(@sizeOf(HvmMemmapEntry) == 24);
        std.debug.assert(@offsetOf(HvmMemmapEntry, "entry_type") == 16);
    }
};

pub const PmmLayout = struct {
    managed_ram_bytes: usize,
    total_pages: usize,
    bitmap_phys: usize,
    bitmap_bytes: usize,
    refcount_phys: usize,
    refcount_bytes: usize,
    meta_end_phys: usize,
};

pub fn computeManagedRamBytes(entries: []const HvmMemmapEntry, max_cap_bytes: usize) usize
pub fn computePmmLayout(kernel_end_phys: usize, managed_ram_bytes: usize) PmmLayout
pub fn init() void
pub fn allocPage() ?usize
pub fn allocZeroedPage() ?usize
pub fn freePage(phys_addr: usize) void
pub fn incRef(phys_addr: usize) void
pub fn decRef(phys_addr: usize) void
pub fn getRefCount(phys_addr: usize) u16
pub fn getFreePageCount() usize
pub fn getTotalPageCount() usize
pub fn getManagedRamBytes() usize
```

### 4.2 `src/mm/vmm.zig` (`HHDM`, CoW Flags & Lifecycle)

```zig
pub const HHDM_BASE: usize = 0xFFFF_8880_0000_0000;
pub const PTE_COW: u64 = 1 << 9;
pub const PTE_PROT_NONE: u64 = 1 << 10;
pub const PDE_HUGE_ADDR_MASK: u64 = 0x000F_FFFF_FFE0_0000;

pub inline fn isHhdmActive() bool
pub inline fn physToHhdm(phys: usize) usize
pub inline fn hhdmToPhys(virt: usize) usize
pub inline fn physToKernelVirt(phys: usize) usize

pub fn mapHuge2MiB(pml4_phys: usize, vaddr: usize, paddr: usize, flags: u64) bool
pub fn mapPage(pml4_phys: usize, vaddr: usize, paddr: usize, flags: u64) bool
pub fn unmapPage(pml4_phys: usize, vaddr: usize) ?usize
pub fn unmapUserPage(pml4_phys: usize, vaddr: usize) ?usize
pub fn updatePageProt(pml4_phys: usize, vaddr: usize, flags: u64) bool
pub fn getLeafPtePtr(pml4_phys: usize, vaddr: usize) ?*u64
pub fn translate(pml4_phys: usize, vaddr: usize) ?usize
pub fn getPteFlags(pml4_phys: usize, vaddr: usize) ?u64
pub fn createFreshUserPml4() ?usize
pub fn cloneUserPml4Cow(src_pml4_phys: usize) ?usize
pub fn destroyUserPml4(pml4_phys: usize) void
```

### 4.3 `src/mm/vma.zig` (`AddressSpace` & `VmaTable`)

```zig
pub const MAX_VMAS: usize = 64;
pub const MAX_ADDRESS_SPACES: usize = 16;

pub const VmaFlags = packed struct(u8) {
    shared: bool = false,
    private: bool = true,
    anonymous: bool = true,
    grows_down: bool = false,
    _reserved: u4 = 0,
};

pub const VmaKind = enum(u8) {
    elf_segment,
    heap_brk,
    anon_mmap,
    file_mmap,
    user_stack,
};

pub const Vma = struct {
    start: usize = 0,
    end: usize = 0,
    prot: u32 = 0,
    flags: VmaFlags = .{},
    kind: VmaKind = .anon_mmap,
    file_node_idx: usize = 0,
    file_offset: usize = 0,
    file_len: usize = 0,

    pub fn contains(self: Vma, addr: usize) bool {
        return addr >= self.start and addr < self.end;
    }
};

pub const VmaError = error{
    InvalidRange,
    Overlap,
    TableFull,
    UnmappedGap,
};

pub const VmaTable = struct {
    items: [MAX_VMAS]Vma = @splat(.{}),
    count: usize = 0,

    pub fn clear(self: *VmaTable) void
    pub fn find(self: *VmaTable, addr: usize) ?*Vma
    pub fn findConst(self: *const VmaTable, addr: usize) ?*const Vma
    pub fn findByKind(self: *VmaTable, kind: VmaKind) ?*Vma
    pub fn hasOverlap(self: *const VmaTable, start: usize, end: usize) bool
    pub fn isCovered(self: *const VmaTable, start: usize, end: usize) bool
    pub fn insert(self: *VmaTable, new_vma: Vma) VmaError!void
    pub fn insertOverwrite(self: *VmaTable, new_vma: Vma) VmaError!void
    pub fn removeRange(self: *VmaTable, start: usize, end: usize) VmaError!void
    pub fn updateProtRange(self: *VmaTable, start: usize, end: usize, new_prot: u32) VmaError!void
    pub fn findFreeRegion(self: *const VmaTable, hint_start: usize, len: usize, min_vaddr: usize, max_vaddr: usize) ?usize
    pub fn cloneFrom(self: *VmaTable, src: *const VmaTable) void
};

pub const AddressSpace = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    pml4_phys: usize = 0,
    brk_start: usize = 0,
    brk_current: usize = 0,
    next_mmap_vaddr: usize = 0x2000_0000,
    vmas: VmaTable = .{},
};

pub fn init() void
pub fn createForPml4(pml4_phys: usize, brk_base: usize) ?usize
pub fn createFresh() ?usize
pub fn cloneCow(src_as_idx: usize) ?usize
pub fn retain(as_idx: usize) void
pub fn release(as_idx: usize) void
pub fn get(as_idx: usize) ?*AddressSpace
```

### 4.4 `src/mm/fault.zig`, `src/arch/x86_64/syscall.zig`, `src/proc/signal.zig`, `src/proc/task.zig`

```zig
// src/mm/fault.zig
pub const PF_PRESENT: u64 = 1 << 0;
pub const PF_WRITE: u64 = 1 << 1;
pub const PF_USER: u64 = 1 << 2;
pub const PF_RSVD: u64 = 1 << 3;
pub const PF_INSTR: u64 = 1 << 4;

pub const FaultAction = enum {
    resolved,
    sigsegv,
    kernel_panic,
};

pub fn readCr2() usize
pub fn handlePageFault(as_idx: ?usize, pml4_phys: usize, error_code: u64, is_user_cs: bool, cr2: usize) FaultAction
pub fn resolveKernelUserAccess(as_idx: ?usize, pml4_phys: usize, page_vaddr: usize, is_write: bool) bool
pub fn breakCowPage(pml4_phys: usize, page_vaddr: usize) bool

// src/arch/x86_64/syscall.zig
pub extern fn resumeSyscallFrame(frame: *SyscallFrame) callconv(.c) noreturn;

// src/proc/signal.zig
pub fn deliverTrapSignal(frame: *@import("../arch/x86_64/idt.zig").TrapFrame, sig: usize) bool

// src/proc/task.zig
// Task field addition: as_idx: ?usize = null,
pub fn terminateCurrentTaskBySignal(sig: usize) *SyscallFrame
```

---

## 5. Step-by-Step Implementation Logic, Ordering & Critical Pitfalls

### 5.1 Ordered Implementation Sequence

1. **Step 1: Xen PVH Discovery & Dynamic Refcounted PMM (`boot.S`, `pmm.zig`)**
   * Update `src/arch/x86_64/boot.S` `_start32` to save `%ebx` into `export var pvh_start_info_phys: u32 = 0` before setting up `boot_pd`.
   * Implement `HvmStartInfo`, `HvmMemmapEntry`, pure `computeManagedRamBytes` / `computePmmLayout`, dynamic `bitmap` + `refcounts` placement, PVH RAM hole reservation, `incRef` / `decRef` / `getRefCount`, and `freePage` delegating to `decRef` in `src/mm/pmm.zig`. (In `allocZeroedPage`, use `vmm.physToKernelVirt(addr)` -- keep `pmm.zig` dependency clean by letting `vmm.zig` export pure `physToKernelVirt` or calling a thin helper so there is no cyclic initialization bug before `vmm.init()` completes.)
2. **Step 2: `HHDM` Virtual Memory Manager & CoW Page Tables (`vmm.zig`)**
   * Implement `HHDM_BASE` 2 MiB huge-page mapping (`mapHuge2MiB`) + uncached 4 KiB IOAPIC/LAPIC MMIO aliases + lower-half compatibility map in `vmm.init()`.
   * Set `hhdm_active = true` strictly AFTER `loadCr3(kernel_pml4_phys)` succeeds.
   * Update `translate()` and `getPteFlags()` to handle `PTE_HUGE` (bit 7) cleanly.
   * Route every `PageTable` / byte-slice physical access inside `vmm.zig` through `physToKernelVirt`.
   * Implement `unmapUserPage`, `updatePageProt`, `getLeafPtePtr`, upper-half copy in `createFreshUserPml4()`, `cloneUserPml4Cow()`, and `destroyUserPml4()`.
3. **Step 3: `VmaTable` & `AddressSpace` (`src/mm/vma.zig`)**
   * Implement `VmaTable` pure interval operations (`insert`, `insertOverwrite`, `removeRange`, `updateProtRange`, `find`, `findFreeRegion`, `cloneFrom`) and `AddressSpace` pool (`createForPml4`, `createFresh`, `cloneCow`, `retain`, `release`, `get`).
   * Ensure `release()` NEVER calls `vmm.destroyUserPml4()` if `vmm.readCr3() == space.pml4_phys`.
4. **Step 4: `#PF` Engine & `uaccess` Resolution (`src/mm/fault.zig`, `src/mm/uaccess.zig`)**
   * Implement `handlePageFault`, `breakCowPage`, anonymous demand paging, stack auto-growth, and `resolveKernelUserAccess` in `src/mm/fault.zig`.
   * Update `src/mm/uaccess.zig` to read/write physical frames via `vmm.physToKernelVirt`, add `uaccess_lookup_ctx` / active task lookup to call `fault.resolveKernelUserAccess` when `!present` or `(write and PTE_COW)`, and preserve pure `validateRangeBounds` / `validatePagesWith` for host unit tests.
5. **Step 5: `SIGSEGV` Trap Delivery, `resumeSyscallFrame`, and `#PF` IDT Handler (`signal.zig`, `syscall_entry.S`, `syscall.zig`, `idt.zig`)**
   * Add `resumeSyscallFrame` in `syscall_entry.S` and declare it in `syscall.zig`.
   * Implement `signal.deliverTrapSignal(frame: *TrapFrame, sig: usize) bool` converting `TrapFrame` -> `SignalFrame`, skipping red zone + aligning to 16B, and checking `!in_signal_handler`, `sa_handler > 1`, and unmasked `SIGSEGV`.
   * Update `isrDispatch` in `idt.zig` for `frame.vector == 14`: evaluate `fault.handlePageFault(...)`: `.resolved` -> `return;`, `.sigsegv` -> if `signal.deliverTrapSignal(frame, signal.SIGSEGV)` `return;`, else if PID 1 log trap & `io.qemuExit(.failure)`, else `syscall_arch.resumeSyscallFrame(task.terminateCurrentTaskBySignal(signal.SIGSEGV))`.
6. **Step 6: ELF Loader, `Task` Lifecycle, `sys_proc.zig`, and `sys_mm.zig`**
   * Update `elf.zig` (`physToKernelVirt`, `USER_STACK_LIMIT`, register `PT_LOAD` VMAs with permission union on shared boundary pages + `user_stack` VMA).
   * Wire `Task.as_idx` through `task.zig` (`initPid1`, `forkCurrentTask`, `cloneCurrentTask` handling `CLONE_VM` retain vs CoW clone, `terminateCurrentTaskBySignal`).
   * Update `sys_proc.zig`:
     * `handleExecve`: create new `AddressSpace` + `new_pml4`, load ELF, update `cur_task.as_idx` & `pml4_phys`, execute `vmm.loadCr3(new_pml4)`, THEN release old `AddressSpace`. (Roll back new `AddressSpace` on ELF load failure.)
     * `handleWait4`: encode `(exit_status << 8) | (term_sig & 0x7F)` when `term_sig != 0`, reap `.ZOMBIE`, and call `vma.release` on the reaped zombie's `as_idx`.
     * `handleExit` (thread) & `handleExitGroup`: detach/release sibling thread `as_idx` cleanly only after `CR3` switches away on `exit` or when reaped.
   * Update `sys_mm.zig`: implement VMA-backed lazy `sys_mmap`, `MAP_FIXED` unmap+replace, `sys_munmap`, `sys_mprotect` (preserving `PTE_COW` & encoding `PTE_PROT_NONE`), and VMA-backed `sys_brk` grow/shrink.
7. **Step 7: Update `src/main.zig`, `src/host_tests.zig`, `src/user/cow_vma_test.zig`, and `scripts/verify_qemu.sh`**
   * Add `.TASK_023` to `TaskId`, `comptime` `refAllDecls` checks, and `vma.init()` in `src/main.zig`.
   * Add comprehensive host unit tests in `src/host_tests.zig`.
   * Create `src/user/cow_vma_test.zig` and wire it in `scripts/verify_qemu.sh` (and add optional `TINUX_QEMU_MEM` support).

### 5.2 Critical Implementation Pitfalls (Audit Checklist)

1. **No `PTE_NO_EXECUTE` (Bit 63) Without `IA32_EFER.NXE`:** `boot.S` enables `LME` (`1 << 8`), not `NXE` (`1 << 11`). Setting bit 63 causes `PF_RSVD` faults. Track `PROT_EXEC` in `Vma.prot` until `TASK-034`.
2. **`PTE_HUGE` in `vmm.translate` and `getPteFlags`:** `HHDM` uses 2 MiB pages (`PTE_HUGE = 1 << 7`). Skipping the `PTE_HUGE` check treats a 2 MiB data frame as a page table and crashes or corrupts RAM.
3. **Mixed Supervisor/User Leaves in `cloneUserPml4Cow` & `destroyUserPml4`:** `createFreshUserPml4()` copies supervisor-only kernel identity entries (`PTE_USER == 0`) into PDPT 0 / PD 0. Both `cloneUserPml4Cow()` and `destroyUserPml4()` MUST filter strictly by `PTE_USER != 0` so supervisor tables and kernel RAM are never refcounted or freed.
4. **`invlpg` on Parent During CoW Fork:** Downgrading parent PTEs to read-only + `PTE_COW` without calling `vmm.invlpg(vaddr)` allows the parent to overwrite CoW-shared child memory through stale writable TLB entries.
5. **`uaccess` Lazy Demand & CoW Fault Hook:** Syscalls touching newly `mmap`'d (not yet faulted) or CoW-shared buffers in Ring 0 (`read`, `wait4`, `pipe2`, `clock_gettime`, `stat`) MUST go through `fault.resolveKernelUserAccess`; otherwise syscalls spuriously fail with `-EFAULT` or corrupt parent memory on CoW buffers.
6. **`mprotect` Must Preserve `PTE_COW`:** Calling `mprotect(addr, len, PROT_READ)` followed by `mprotect(addr, len, PROT_READ | PROT_WRITE)` on a `fork`-shared page MUST NOT set `PTE_WRITABLE` while `PTE_COW` is set. Keep `PTE_WRITABLE = 0` and wait for write-break. Similarly `PROT_NONE` sets `PTE_PROT_NONE | PTE_USER` with `PTE_PRESENT = 0` so the frame PA and `PTE_COW` survive round-trip `PROT_NONE` -> `PROT_READ|PROT_WRITE`.
7. **`CR3` Switch Before `destroyUserPml4`:** On `execve` and zombie exit/reap, switch `CR3` away from `old_pml4` BEFORE calling `vmm.destroyUserPml4(old_pml4)`.
8. **Kernel No-SSE / No-Red-Zone Isolation (`build.zig`):** Kernel demand-page zeroing inside `#PF` runs under `isr_common_stub`, which saves GPRs (`rax..r15`) but not XMM registers. Compile the kernel target without SSE/MMX/AVX/x87 (`+soft_float`, `.red_zone = false`) so Ring 3 SSE instructions (`movups` on lazy `mmap` buffers) resume cleanly after `#PF`.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & Design-Doc-First Gate
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host Unit Tests & Multi-Config Builds
zig build test --summary all
zig build -Dtask=TASK-002
zig build -Dtask=TASK-003
zig build -Dtask=TASK-004
zig build -Dtask=TASK-005
zig build -Dtask=TASK-020
zig build -Dtask=TASK-022
zig build -Dtask=TASK-023

# Tier 2: QEMU Functional, CoW/VMA/#PF, Large-RAM Boot, and Full Phase 1 Regression
bash scripts/verify_qemu.sh TASK-023 15
bash scripts/verify_qemu.sh TASK-023 15
TINUX_QEMU_MEM=256M bash scripts/verify_qemu.sh TASK-023 15
bash scripts/verify_qemu.sh TASK-022 15
bash scripts/run_regression.sh --stage TASK-020 --timeout 25
```

### 6.2 Host Unit Tests & Ring 3 `cow_vma_test.zig` Pass Criteria

* `check_license_guardrails.py`, `check_ascii_integrity.py`, and `check_specs.sh` exit `0`.
* `zig build test --summary all` passes 100% of existing + new `TASK-023` unit tests (PVH memmap parsing, dynamic PMM layout calculation, `HHDM` helpers, `VmaTable` interval ops, CoW/`PROT_NONE` state transitions).
* `/bin/cow_vma_test` under `verify_qemu.sh TASK-023 15` prints `[TINUX_TEST] PASS: TASK-023` and `[HARNESS] SUCCESS: TASK-023 verified cleanly!` with zero unintended kernel panics after verifying all 8 Ring 3 test suites:
  1. **CoW `fork` Sharing & Memory Conservation:** Allocate and dirty a large anonymous region (e.g., 128 pages = 512 KiB), inspect `/proc/meminfo` free RAM before/after `fork`, prove `fork` uses only small page-table overhead (not >= 512 KiB full copy), child reads parent pattern, child mutates private copy without corrupting parent, parent reads original untouched pattern.
  2. **Refcounted Reclaim After Exit + `wait4`:** Fork and touch pages repeatedly across 4 iterations, `exit(0)` and `wait4` reap each child, assert `/proc/meminfo` `MemFree` returns to baseline (zero frame leaks).
  3. **CoW + `uaccess` Syscall Write Isolation:** Parent writes `"PARENT_ORIG"` to buffer, `fork`s, child receives `read()` from a pipe directly into that CoW-shared buffer; assert parent buffer stays `"PARENT_ORIG"` while child reads pipe bytes.
  4. **Lazy Anonymous `mmap` & `uaccess` Demand Resolution:** Reserve 2 MiB (512 pages) anonymous `mmap` (`PROT_READ | PROT_WRITE`); confirm initial `MemFree` drop is near 0; pass an untouched page of that `mmap` directly to `clock_gettime`/`read`; touch selected pages and confirm zero-fill + demand commit.
  5. **User Stack Demand Growth:** Probe stack frames > 32 KiB (default mapped stack) and < 512 KiB (`USER_STACK_LIMIT`) cleanly without faulting.
  6. **Real `sys_munmap` + `#PF` -> Child `SIGSEGV`:** Child maps a page, writes to it, calls `munmap`, then intentionally reads unmapped address; parent reaps child via `wait4` and verifies `(status & 0x7F) == 11` (`WTERMSIG == SIGSEGV`).
  7. **Real `sys_mprotect` (`PROT_READ`, `PROT_NONE`, `PROT_READ|PROT_WRITE`, & CoW Preservation):**
     * Mapping downgraded to `PROT_READ` permits read, causes `SIGSEGV` on child write; `PROT_NONE` faults on read and after `mprotect(PROT_READ | PROT_WRITE)` preserves original page data without leaking; CoW child calling `mprotect(PROT_READ)` then `mprotect(PROT_READ | PROT_WRITE)` still cannot corrupt parent's memory.
  8. **Custom Ring 3 `SIGSEGV` Handler Recovery (`sigaction` + `rt_sigreturn`):** Parent (or child) maps a `PROT_READ` page, installs `SIGSEGV` handler via `rt_sigaction`, performs an intentional write to trigger `#PF` -> Ring 3 `SIGSEGV` handler, handler invokes `mprotect(..., PROT_READ | PROT_WRITE)` and sets recovery counter, `rt_sigreturn` resumes at the faulting store instruction, write succeeds cleanly, and execution continues.
* `run_regression.sh --stage TASK-020 --timeout 25` passes `25 Passed, 0 Failed, 0 Skipped`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or `scripts/verify_qemu.sh` fails 3 consecutive times, halt immediately, run `./scripts/triage_crash.py --out ESCALATION_REPORT.md`, and complete:

```markdown
# Escalation Report: TASK-023

## 1. Failure Summary
* **Failed Stage:** [zig build / zig build test / verify_qemu.sh TASK-023 / run_regression.sh]
* **Attempt History:**
  * Attempt 1: [Changes made and observed output]
  * Attempt 2: [Changes made and observed output]
  * Attempt 3: [Changes made and observed output]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / CR2 / ErrorCode / RIP dump]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on HHDM PTE_HUGE lookup, CoW refcount accounting, uaccess demand hook, or SignalFrame TrapFrame conversion]
```
