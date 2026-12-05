const std = @import("std");
const builtin = @import("builtin");
const pmm = @import("pmm.zig");
const linux = @import("../uapi/linux.zig");
const spinlock = @import("../sync/spinlock.zig");
const hal = @import("../arch/hal.zig");
const cpu_sec = hal.sec;

pub const PAGE_SIZE: usize = pmm.PAGE_SIZE;
pub const HUGE_PAGE_SIZE: usize = 2 * 1024 * 1024;
pub const HHDM_BASE: usize = 0xFFFF_8880_0000_0000; // PML4 index 273
pub const KERNEL_HEAP_EXT_BASE: usize = 0xFFFF_8900_0000_0000;
pub const KERNEL_HEAP_EXT_PML4_IDX: usize = pml4Index(KERNEL_HEAP_EXT_BASE); // 274
pub const KERNEL_MMIO_BASE: usize = 0xFFFF_8A00_0000_0000;
pub const KERNEL_MMIO_PML4_IDX: usize = pml4Index(KERNEL_MMIO_BASE); // 276
pub const KERNEL_MMIO_MAX_BYTES: usize = 256 * 1024 * 1024;
pub const KERNEL_STACK_BASE: usize = 0xFFFF_8B00_0000_0000;
pub const KERNEL_STACK_PML4_IDX: usize = pml4Index(KERNEL_STACK_BASE); // 278
pub const SIGTRAMP_VADDR: usize = 0x0000_7FFF_FFFF_E000;

pub const PTE_PRESENT: u64 = 1 << 0;
pub const PTE_WRITABLE: u64 = 1 << 1;
pub const PTE_USER: u64 = 1 << 2;
pub const PTE_WRITE_THROUGH: u64 = 1 << 3;
pub const PTE_CACHE_DISABLE: u64 = 1 << 4;
pub const PTE_ACCESSED: u64 = 1 << 5;
pub const PTE_DIRTY: u64 = 1 << 6;
pub const PTE_HUGE: u64 = 1 << 7;
pub const PTE_GLOBAL: u64 = 1 << 8;
pub const PTE_COW: u64 = 1 << 9;
pub const PTE_PROT_NONE: u64 = 1 << 10;
pub const PTE_NO_EXECUTE: u64 = 1 << 63;
pub const PTE_ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;
pub const PDE_HUGE_ADDR_MASK: u64 = 0x000F_FFFF_FFE0_0000;
pub const PTE_FLAGS_MASK: u64 = 0xFFF | PTE_NO_EXECUTE;

const SIGTRAMP_CODE: [16]u8 = .{
    0x48, 0xC7, 0xC0, 0x0F, 0x00, 0x00, 0x00, // movq $15, %rax (SYS_rt_sigreturn)
    0x0F, 0x05, // syscall
    0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90,
};

const section_symbols = if (builtin.os.tag == .freestanding) struct {
    extern const __text_start: u8;
    extern const __text_end: u8;
    extern const __rodata_start: u8;
    extern const __rodata_end: u8;
} else struct {};

pub const PageTable = extern struct {
    entries: [512]u64 align(4096) = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(PageTable) == 4096);
    }
};

var kernel_pml4_phys: usize = 0;
var hhdm_active: bool = false;
var sigtramp_phys: usize = 0;
var mmio_lock: spinlock.IrqSpinLock = .init(.mmio);
var mmio_next_vaddr: usize = KERNEL_MMIO_BASE;

pub inline fn nxFlag() u64 {
    if (comptime builtin.os.tag != .freestanding) return PTE_NO_EXECUTE;
    return if (cpu_sec.isNxeEnabled()) PTE_NO_EXECUTE else 0;
}

pub fn protToUserPteFlags(prot: u32, is_cow: bool) u64 {
    const nx = nxFlag();
    const cow_bit: u64 = if (is_cow) PTE_COW else 0;
    if (prot == linux.PROT_NONE) {
        return PTE_USER | PTE_PROT_NONE | cow_bit | nx;
    }
    var flags: u64 = PTE_PRESENT | PTE_USER | cow_bit;
    if ((prot & @as(u32, @truncate(linux.PROT_WRITE))) != 0 and !is_cow) {
        flags |= PTE_WRITABLE;
    }
    if ((prot & @as(u32, @truncate(linux.PROT_EXEC))) == 0) {
        flags |= nx;
    }
    return flags;
}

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

inline fn tableFromPhys(phys: usize) *PageTable {
    return @as(*PageTable, @ptrFromInt(physToKernelVirt(phys)));
}

pub inline fn pml4Index(vaddr: usize) usize {
    return (vaddr >> 39) & 0x1FF;
}

pub inline fn pdptIndex(vaddr: usize) usize {
    return (vaddr >> 30) & 0x1FF;
}

pub inline fn pdIndex(vaddr: usize) usize {
    return (vaddr >> 21) & 0x1FF;
}

pub inline fn ptIndex(vaddr: usize) usize {
    return (vaddr >> 12) & 0x1FF;
}

pub inline fn invlpg(vaddr: usize) void {
    hal.mmu.invlpg(vaddr);
}

pub inline fn loadCr3(pml4_phys: usize) void {
    hal.mmu.writePageTableRoot(pml4_phys);
}

pub inline fn readCr3() usize {
    return hal.mmu.readPageTableRoot();
}

pub fn getKernelPml4Phys() usize {
    return kernel_pml4_phys;
}

fn getOrCreateNextTable(table: *PageTable, idx: usize, is_user: bool) ?*PageTable {
    var entry = table.entries[idx];
    if ((entry & PTE_PRESENT) == 0) {
        const new_page_phys = pmm.allocZeroedPage() orelse return null;
        var dir_flags: u64 = PTE_PRESENT | PTE_WRITABLE;
        if (is_user) dir_flags |= PTE_USER;
        entry = @as(u64, new_page_phys) | dir_flags;
        table.entries[idx] = entry;
    } else if (is_user and (entry & PTE_USER) == 0) {
        // Directory entry was shared from kernel; copy into a private page table
        // so user mappings never mutate shared kernel directory pages.
        const old_phys: usize = @intCast(entry & PTE_ADDR_MASK);
        const new_page_phys = pmm.allocZeroedPage() orelse return null;
        const src_bytes = @as([*]const u8, @ptrFromInt(physToKernelVirt(old_phys)))[0..PAGE_SIZE];
        const dst_bytes = @as([*]u8, @ptrFromInt(physToKernelVirt(new_page_phys)))[0..PAGE_SIZE];
        @memcpy(dst_bytes, src_bytes);
        entry = @as(u64, new_page_phys) | (entry & 0xFFF) | PTE_USER | PTE_WRITABLE;
        table.entries[idx] = entry;
    }
    const next_phys: usize = @intCast(entry & PTE_ADDR_MASK);
    return tableFromPhys(next_phys);
}

pub fn mapHuge2MiB(pml4_phys: usize, vaddr: usize, paddr: usize, flags: u64) bool {
    std.debug.assert(vaddr % HUGE_PAGE_SIZE == 0);
    std.debug.assert(paddr % HUGE_PAGE_SIZE == 0);
    const is_user = (flags & PTE_USER) != 0;
    const pml4 = tableFromPhys(pml4_phys);
    const pdpt = getOrCreateNextTable(pml4, pml4Index(vaddr), is_user) orelse return false;
    const pd = getOrCreateNextTable(pdpt, pdptIndex(vaddr), is_user) orelse return false;

    pd.entries[pdIndex(vaddr)] = (@as(u64, paddr) & PDE_HUGE_ADDR_MASK) | flags | PTE_HUGE | PTE_PRESENT;
    invlpg(vaddr);
    return true;
}

pub fn mapPage(pml4_phys: usize, vaddr: usize, paddr: usize, flags: u64) bool {
    std.debug.assert(vaddr % PAGE_SIZE == 0);
    std.debug.assert(paddr % PAGE_SIZE == 0);
    const is_user = (flags & PTE_USER) != 0;
    const pml4 = tableFromPhys(pml4_phys);
    const pdpt = getOrCreateNextTable(pml4, pml4Index(vaddr), is_user) orelse return false;
    const pd = getOrCreateNextTable(pdpt, pdptIndex(vaddr), is_user) orelse return false;
    const pt = getOrCreateNextTable(pd, pdIndex(vaddr), is_user) orelse return false;

    pt.entries[ptIndex(vaddr)] = (@as(u64, paddr) & PTE_ADDR_MASK) | flags | PTE_PRESENT;
    invlpg(vaddr);
    return true;
}

pub fn getLeafPtePtr(pml4_phys: usize, vaddr: usize) ?*u64 {
    const pml4 = tableFromPhys(pml4_phys);
    const pml4e = pml4.entries[pml4Index(vaddr)];
    if ((pml4e & PTE_PRESENT) == 0) return null;
    const pdpt = tableFromPhys(@intCast(pml4e & PTE_ADDR_MASK));
    const pdpte = pdpt.entries[pdptIndex(vaddr)];
    if ((pdpte & PTE_PRESENT) == 0) return null;
    const pd = tableFromPhys(@intCast(pdpte & PTE_ADDR_MASK));
    const pde = pd.entries[pdIndex(vaddr)];
    if ((pde & PTE_PRESENT) == 0 or (pde & PTE_HUGE) != 0) return null;
    const pt = tableFromPhys(@intCast(pde & PTE_ADDR_MASK));
    return &pt.entries[ptIndex(vaddr)];
}

pub fn unmapPage(pml4_phys: usize, vaddr: usize) ?usize {
    std.debug.assert(vaddr % PAGE_SIZE == 0);
    const pt_entry = getLeafPtePtr(pml4_phys, vaddr) orelse return null;
    if ((pt_entry.* & PTE_PRESENT) == 0) return null;
    const old_phys: usize = @intCast(pt_entry.* & PTE_ADDR_MASK);
    pt_entry.* = 0;
    invlpg(vaddr);
    return old_phys;
}

pub fn unmapKernelPage(pml4_phys: usize, vaddr: usize) ?usize {
    std.debug.assert(vaddr % PAGE_SIZE == 0);
    const pt_entry = getLeafPtePtr(pml4_phys, vaddr) orelse return null;
    if ((pt_entry.* & PTE_USER) != 0) return null;
    if ((pt_entry.* & PTE_PRESENT) == 0) return null;
    const old_phys: usize = @intCast(pt_entry.* & PTE_ADDR_MASK);
    pt_entry.* = 0;
    invlpg(vaddr);
    return old_phys;
}

pub fn unmapUserPage(pml4_phys: usize, vaddr: usize) ?usize {
    std.debug.assert(vaddr % PAGE_SIZE == 0);
    const pt_entry = getLeafPtePtr(pml4_phys, vaddr) orelse return null;
    if ((pt_entry.* & PTE_USER) == 0) return null;
    if ((pt_entry.* & (PTE_PRESENT | PTE_PROT_NONE)) == 0) return null;
    const old_phys: usize = @intCast(pt_entry.* & PTE_ADDR_MASK);
    pt_entry.* = 0;
    invlpg(vaddr);
    return old_phys;
}

pub fn updatePageProt(pml4_phys: usize, vaddr: usize, flags: u64) bool {
    std.debug.assert(vaddr % PAGE_SIZE == 0);
    const pt_entry = getLeafPtePtr(pml4_phys, vaddr) orelse return false;
    if ((pt_entry.* & PTE_USER) == 0) return false;
    if ((pt_entry.* & (PTE_PRESENT | PTE_PROT_NONE)) == 0) return false;
    pt_entry.* = (pt_entry.* & PTE_ADDR_MASK) | flags;
    invlpg(vaddr);
    return true;
}

pub fn translate(pml4_phys: usize, vaddr: usize) ?usize {
    const pml4 = tableFromPhys(pml4_phys);
    const pml4e = pml4.entries[pml4Index(vaddr)];
    if ((pml4e & PTE_PRESENT) == 0) return null;
    const pdpt = tableFromPhys(@intCast(pml4e & PTE_ADDR_MASK));
    const pdpte = pdpt.entries[pdptIndex(vaddr)];
    if ((pdpte & PTE_PRESENT) == 0) return null;
    const pd = tableFromPhys(@intCast(pdpte & PTE_ADDR_MASK));
    const pde = pd.entries[pdIndex(vaddr)];
    if ((pde & PTE_PRESENT) == 0) return null;
    if ((pde & PTE_HUGE) != 0) {
        const huge_base: usize = @intCast(pde & PDE_HUGE_ADDR_MASK);
        return huge_base + (vaddr & 0x1F_FFFF);
    }
    const pt = tableFromPhys(@intCast(pde & PTE_ADDR_MASK));
    const pte = pt.entries[ptIndex(vaddr)];
    if ((pte & PTE_PRESENT) == 0) return null;
    const page_base: usize = @intCast(pte & PTE_ADDR_MASK);
    return page_base + (vaddr & 0xFFF);
}

pub fn getPteFlags(pml4_phys: usize, vaddr: usize) ?u64 {
    const pml4 = tableFromPhys(pml4_phys);
    const pml4e = pml4.entries[pml4Index(vaddr)];
    if ((pml4e & PTE_PRESENT) == 0) return null;
    const pdpt = tableFromPhys(@intCast(pml4e & PTE_ADDR_MASK));
    const pdpte = pdpt.entries[pdptIndex(vaddr)];
    if ((pdpte & PTE_PRESENT) == 0) return null;
    const pd = tableFromPhys(@intCast(pdpte & PTE_ADDR_MASK));
    const pde = pd.entries[pdIndex(vaddr)];
    if ((pde & PTE_PRESENT) == 0) return null;
    if ((pde & PTE_HUGE) != 0) {
        return pde & PTE_FLAGS_MASK;
    }
    const pt = tableFromPhys(@intCast(pde & PTE_ADDR_MASK));
    const pte = pt.entries[ptIndex(vaddr)];
    if ((pte & (PTE_PRESENT | PTE_PROT_NONE)) == 0) return null;
    return pte & PTE_FLAGS_MASK;
}

pub fn init() void {
    cpu_sec.enableHardwareProtectionsForCpu();
    const nx = nxFlag();
    hhdm_active = false;
    kernel_pml4_phys = pmm.allocZeroedPage() orelse @panic("VMM: failed to alloc kernel PML4");

    // 1. Build Higher-Half Direct Map (HHDM) using 2 MiB pages (supervisor-only RW- NX)
    const min_hhdm: usize = 1024 * 1024 * 1024;
    const hhdm_end = std.mem.alignForward(usize, @max(min_hhdm, pmm.getManagedRamBytes()), HUGE_PAGE_SIZE);
    var h_phys: usize = 0;
    while (h_phys < hhdm_end) : (h_phys += HUGE_PAGE_SIZE) {
        // Leave 2 MiB window covering IOAPIC (0xFEC0_0000) / LAPIC (0xFEE0_0000) for 4 KiB uncached aliases
        if (h_phys == 0xFEC0_0000 or h_phys == 0xFEE0_0000) continue;
        if (!mapHuge2MiB(kernel_pml4_phys, HHDM_BASE + h_phys, h_phys, PTE_PRESENT | PTE_WRITABLE | nx)) {
            @panic("VMM: failed to build HHDM 2 MiB mapping");
        }
    }
    _ = mapPage(kernel_pml4_phys, HHDM_BASE + 0xFEC0_0000, 0xFEC0_0000, PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | nx);
    _ = mapPage(kernel_pml4_phys, HHDM_BASE + 0xFEE0_0000, 0xFEE0_0000, PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | nx);

    // 2. Preserve supervisor-only lower-half identity map with W^X section permissions
    const text_start = if (comptime builtin.os.tag == .freestanding) @intFromPtr(&section_symbols.__text_start) else 0x0010_1000;
    const text_end = if (comptime builtin.os.tag == .freestanding) @intFromPtr(&section_symbols.__text_end) else 0x0010_1000;
    const rodata_start = if (comptime builtin.os.tag == .freestanding) @intFromPtr(&section_symbols.__rodata_start) else 0x0010_1000;
    const rodata_end = if (comptime builtin.os.tag == .freestanding) @intFromPtr(&section_symbols.__rodata_end) else 0x0010_1000;

    const low_id_limit = @min(pmm.getManagedRamBytes(), pmm.DEFAULT_FALLBACK_RAM_BYTES);
    var addr: usize = PAGE_SIZE;
    while (addr < low_id_limit) : (addr += PAGE_SIZE) {
        const id_flags: u64 = if (addr == 0x8000 or (addr >= text_start and addr < text_end))
            PTE_PRESENT
        else if ((addr >= rodata_start and addr < rodata_end) or (addr >= 0x10_0000 and addr < text_start))
            PTE_PRESENT | nx
        else
            PTE_PRESENT | PTE_WRITABLE | nx;

        if (!mapPage(kernel_pml4_phys, addr, addr, id_flags)) {
            @panic("VMM: failed to identity map low kernel RAM");
        }
    }

    // Map Local APIC & IOAPIC MMIO with PTE_CACHE_DISABLE | NX
    _ = mapPage(kernel_pml4_phys, 0xFEC0_0000, 0xFEC0_0000, PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | nx);
    _ = mapPage(kernel_pml4_phys, 0xFEE0_0000, 0xFEE0_0000, PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | nx);

    // Pre-allocate supervisor-only PDPTs for expandable upper-half kernel heap (PML4[274]),
    // PCI MMIO aperture (PML4[276]), and guarded kernel stacks (PML4[278]).
    const kpml4 = tableFromPhys(kernel_pml4_phys);
    if ((kpml4.entries[KERNEL_HEAP_EXT_PML4_IDX] & PTE_PRESENT) == 0) {
        const ext_pdpt_phys = pmm.allocZeroedPage() orelse @panic("VMM: failed to alloc heap ext PDPT");
        kpml4.entries[KERNEL_HEAP_EXT_PML4_IDX] = @as(u64, ext_pdpt_phys) | PTE_PRESENT | PTE_WRITABLE;
    }
    if ((kpml4.entries[KERNEL_MMIO_PML4_IDX] & PTE_PRESENT) == 0) {
        const mmio_pdpt_phys = pmm.allocZeroedPage() orelse @panic("VMM: failed to alloc mmio PDPT");
        kpml4.entries[KERNEL_MMIO_PML4_IDX] = @as(u64, mmio_pdpt_phys) | PTE_PRESENT | PTE_WRITABLE;
    }
    if ((kpml4.entries[KERNEL_STACK_PML4_IDX] & PTE_PRESENT) == 0) {
        const kstack_pdpt_phys = pmm.allocZeroedPage() orelse @panic("VMM: failed to alloc kstack PDPT");
        kpml4.entries[KERNEL_STACK_PML4_IDX] = @as(u64, kstack_pdpt_phys) | PTE_PRESENT | PTE_WRITABLE;
    }
    mmio_next_vaddr = KERNEL_MMIO_BASE;

    // Allocate shared read-only executable signal return trampoline page
    sigtramp_phys = pmm.allocZeroedPage() orelse @panic("VMM: failed to alloc sigtramp page");
    const tramp_dst = @as([*]u8, @ptrFromInt(sigtramp_phys))[0..SIGTRAMP_CODE.len];
    @memcpy(tramp_dst, &SIGTRAMP_CODE);

    loadCr3(kernel_pml4_phys);
    hhdm_active = true;
}

/// Maps a physical PCI MMIO BAR window into shared upper-half uncached virtual space.
pub fn mapMmioRange(phys_addr: u64, size_bytes: usize) ?usize {
    if (size_bytes == 0 or kernel_pml4_phys == 0) return null;
    const guard = mmio_lock.acquire();
    defer guard.release();

    const page_off: usize = @intCast(phys_addr & (PAGE_SIZE - 1));
    const phys_aligned: usize = @intCast(phys_addr & ~@as(u64, PAGE_SIZE - 1));
    const total = std.math.add(usize, page_off, size_bytes) catch return null;
    const span = std.mem.alignForward(usize, total, PAGE_SIZE);
    const new_top = std.math.add(usize, mmio_next_vaddr, span) catch return null;
    if (new_top > KERNEL_MMIO_BASE + KERNEL_MMIO_MAX_BYTES) return null;

    const base_vaddr = mmio_next_vaddr;
    const num_pages = span / PAGE_SIZE;
    const mmio_flags = PTE_PRESENT | PTE_WRITABLE | PTE_CACHE_DISABLE | PTE_WRITE_THROUGH | nxFlag();

    var mapped: usize = 0;
    while (mapped < num_pages) : (mapped += 1) {
        const va = base_vaddr + mapped * PAGE_SIZE;
        const pa = phys_aligned + mapped * PAGE_SIZE;
        if (!mapPage(kernel_pml4_phys, va, pa, mmio_flags)) {
            var rb: usize = 0;
            while (rb < mapped) : (rb += 1) {
                if (unmapKernelPage(kernel_pml4_phys, base_vaddr + rb * PAGE_SIZE)) |old_pa| {
                    _ = old_pa;
                }
            }
            return null;
        }
    }

    mmio_next_vaddr = new_top;
    return base_vaddr + page_off;
}

pub const cloneKernelPml4 = createFreshUserPml4;

pub fn createFreshUserPml4() ?usize {
    const src_pml4 = tableFromPhys(kernel_pml4_phys);
    const src_pdpt = tableFromPhys(@intCast(src_pml4.entries[0] & PTE_ADDR_MASK));
    const src_pd = tableFromPhys(@intCast(src_pdpt.entries[0] & PTE_ADDR_MASK));

    const dst_pml4_phys = pmm.allocZeroedPage() orelse return null;
    const dst_pdpt_phys = pmm.allocZeroedPage() orelse {
        pmm.decRef(dst_pml4_phys);
        return null;
    };
    const dst_pd_phys = pmm.allocZeroedPage() orelse {
        pmm.decRef(dst_pdpt_phys);
        pmm.decRef(dst_pml4_phys);
        return null;
    };

    const dst_pml4 = tableFromPhys(dst_pml4_phys);
    const dst_pdpt = tableFromPhys(dst_pdpt_phys);
    const dst_pd = tableFromPhys(dst_pd_phys);

    dst_pml4.entries[0] = @as(u64, dst_pdpt_phys) | PTE_PRESENT | PTE_WRITABLE | PTE_USER;
    dst_pdpt.entries[0] = @as(u64, dst_pd_phys) | PTE_PRESENT | PTE_WRITABLE | PTE_USER;

    // Share all upper-half kernel PML4 entries (HHDM at index 273, etc.)
    for (256..512) |i| {
        dst_pml4.entries[i] = src_pml4.entries[i];
    }

    // Share all supervisor-only kernel mappings in PDPT 0 (identity map 0..63 and kernel heap 128)
    for (0..512) |pdi| {
        const pde = src_pd.entries[pdi];
        if ((pde & PTE_PRESENT) != 0 and (pde & PTE_USER) == 0) {
            dst_pd.entries[pdi] = pde;
        }
    }

    // Share supervisor-only PDPT entries if present
    for (1..512) |pdpti| {
        const pdpte = src_pdpt.entries[pdpti];
        if ((pdpte & PTE_PRESENT) != 0 and (pdpte & PTE_USER) == 0) {
            dst_pdpt.entries[pdpti] = pdpte;
        }
    }

    // Explicitly share 3..4 GiB Kernel MMIO (LAPIC 0xFEE0_0000 / IOAPIC 0xFEC0_0000 at pdptIndex == 3)
    dst_pdpt.entries[3] = src_pdpt.entries[3];

    if (sigtramp_phys != 0) {
        if (!mapPage(dst_pml4_phys, SIGTRAMP_VADDR, sigtramp_phys, PTE_PRESENT | PTE_USER)) {
            destroyUserPml4(dst_pml4_phys);
            return null;
        }
        pmm.incRef(sigtramp_phys);
    }

    return dst_pml4_phys;
}

/// Audits supervisor leaf mappings in kernel_pml4_phys for simultaneous Write and Execute.
pub fn auditKernelWx() usize {
    if (kernel_pml4_phys == 0) return 0;
    var violations: usize = 0;
    const pml4 = tableFromPhys(kernel_pml4_phys);
    for (0..512) |pml4i| {
        const pml4e = pml4.entries[pml4i];
        if ((pml4e & PTE_PRESENT) == 0) continue;
        const pdpt = tableFromPhys(@intCast(pml4e & PTE_ADDR_MASK));
        for (0..512) |pdpti| {
            const pdpte = pdpt.entries[pdpti];
            if ((pdpte & PTE_PRESENT) == 0) continue;
            if ((pdpte & PTE_HUGE) != 0) {
                if ((pdpte & PTE_USER) == 0 and (pdpte & PTE_WRITABLE) != 0 and (pdpte & PTE_NO_EXECUTE) == 0) {
                    violations += 1;
                }
                continue;
            }
            const pd = tableFromPhys(@intCast(pdpte & PTE_ADDR_MASK));
            for (0..512) |pdi| {
                const pde = pd.entries[pdi];
                if ((pde & PTE_PRESENT) == 0) continue;
                if ((pde & PTE_HUGE) != 0) {
                    if ((pde & PTE_USER) == 0 and (pde & PTE_WRITABLE) != 0 and (pde & PTE_NO_EXECUTE) == 0) {
                        violations += 1;
                    }
                    continue;
                }
                const pt = tableFromPhys(@intCast(pde & PTE_ADDR_MASK));
                for (0..512) |pti| {
                    const pte = pt.entries[pti];
                    if ((pte & PTE_PRESENT) == 0 or (pte & PTE_USER) != 0) continue;
                    if ((pte & PTE_WRITABLE) != 0 and (pte & PTE_NO_EXECUTE) == 0) {
                        violations += 1;
                    }
                }
            }
        }
    }
    return violations;
}

pub fn cloneUserPml4Cow(src_pml4_phys: usize) ?usize {
    const dst_pml4_phys = createFreshUserPml4() orelse return null;
    const src_pml4 = tableFromPhys(src_pml4_phys);
    const dst_pml4 = tableFromPhys(dst_pml4_phys);

    for (0..256) |pml4i| {
        const src_pml4e = src_pml4.entries[pml4i];
        if ((src_pml4e & PTE_PRESENT) == 0 or (src_pml4e & PTE_USER) == 0) continue;
        const src_pdpt = tableFromPhys(@intCast(src_pml4e & PTE_ADDR_MASK));

        const dst_pdpt: *PageTable = blk: {
            const existing = dst_pml4.entries[pml4i];
            if ((existing & PTE_PRESENT) != 0 and (existing & PTE_USER) != 0) {
                break :blk tableFromPhys(@intCast(existing & PTE_ADDR_MASK));
            }
            const new_pdpt_phys = pmm.allocZeroedPage() orelse {
                destroyUserPml4(dst_pml4_phys);
                return null;
            };
            dst_pml4.entries[pml4i] = @as(u64, new_pdpt_phys) | (src_pml4e & 0xFFF);
            break :blk tableFromPhys(new_pdpt_phys);
        };

        for (0..512) |pdpti| {
            const src_pdpte = src_pdpt.entries[pdpti];
            if ((src_pdpte & PTE_PRESENT) == 0 or (src_pdpte & PTE_USER) == 0 or (src_pdpte & PTE_HUGE) != 0) continue;
            const src_pd = tableFromPhys(@intCast(src_pdpte & PTE_ADDR_MASK));

            const dst_pd: *PageTable = blk: {
                const existing = dst_pdpt.entries[pdpti];
                if ((existing & PTE_PRESENT) != 0 and (existing & PTE_USER) != 0) {
                    break :blk tableFromPhys(@intCast(existing & PTE_ADDR_MASK));
                }
                const new_pd_phys = pmm.allocZeroedPage() orelse {
                    destroyUserPml4(dst_pml4_phys);
                    return null;
                };
                dst_pdpt.entries[pdpti] = @as(u64, new_pd_phys) | (src_pdpte & 0xFFF);
                break :blk tableFromPhys(new_pd_phys);
            };

            for (0..512) |pdi| {
                const src_pde = src_pd.entries[pdi];
                if ((src_pde & PTE_PRESENT) == 0 or (src_pde & PTE_USER) == 0 or (src_pde & PTE_HUGE) != 0) continue;

                const src_pt = tableFromPhys(@intCast(src_pde & PTE_ADDR_MASK));
                const dst_pt: *PageTable = blk: {
                    const existing = dst_pd.entries[pdi];
                    if ((existing & PTE_PRESENT) != 0 and (existing & PTE_USER) != 0) {
                        break :blk tableFromPhys(@intCast(existing & PTE_ADDR_MASK));
                    }
                    const dst_pt_phys = pmm.allocZeroedPage() orelse {
                        destroyUserPml4(dst_pml4_phys);
                        return null;
                    };
                    dst_pd.entries[pdi] = @as(u64, dst_pt_phys) | (src_pde & 0xFFF);
                    break :blk tableFromPhys(dst_pt_phys);
                };

                const base_vaddr = (@as(usize, pml4i) << 39) | (@as(usize, pdpti) << 30) | (@as(usize, pdi) << 21);
                for (0..512) |pti| {
                    const leaf_vaddr = base_vaddr | (@as(usize, pti) << 12);
                    if (leaf_vaddr == SIGTRAMP_VADDR and (dst_pt.entries[pti] & PTE_PRESENT) != 0) continue;
                    const pte = src_pt.entries[pti];
                    if ((pte & (PTE_PRESENT | PTE_PROT_NONE)) == 0) continue;
                    if ((pte & PTE_USER) == 0) {
                        dst_pt.entries[pti] = pte;
                        continue;
                    }

                    const frame_phys: usize = @intCast(pte & PTE_ADDR_MASK);
                    if ((pte & PTE_PRESENT) != 0 and (pte & (PTE_WRITABLE | PTE_COW)) != 0) {
                        const cow_pte = (pte & ~PTE_WRITABLE) | PTE_COW;
                        src_pt.entries[pti] = cow_pte;
                        dst_pt.entries[pti] = cow_pte;
                        invlpg(base_vaddr | (@as(usize, pti) << 12));
                    } else {
                        dst_pt.entries[pti] = pte;
                    }
                    pmm.incRef(frame_phys);
                }
            }
        }
    }
    return dst_pml4_phys;
}

pub const cloneUserPml4 = cloneUserPml4Cow;

pub fn destroyUserPml4(pml4_phys: usize) void {
    if (pml4_phys == 0 or pml4_phys == kernel_pml4_phys) return;
    const pml4 = tableFromPhys(pml4_phys);

    for (0..256) |pml4i| {
        const pml4e = pml4.entries[pml4i];
        if ((pml4e & PTE_PRESENT) == 0 or (pml4e & PTE_USER) == 0) continue;
        const pdpt_phys: usize = @intCast(pml4e & PTE_ADDR_MASK);
        const pdpt = tableFromPhys(pdpt_phys);

        for (0..512) |pdpti| {
            const pdpte = pdpt.entries[pdpti];
            if ((pdpte & PTE_PRESENT) == 0 or (pdpte & PTE_USER) == 0 or (pdpte & PTE_HUGE) != 0) continue;
            const pd_phys: usize = @intCast(pdpte & PTE_ADDR_MASK);
            const pd = tableFromPhys(pd_phys);

            for (0..512) |pdi| {
                const pde = pd.entries[pdi];
                if ((pde & PTE_PRESENT) == 0 or (pde & PTE_USER) == 0 or (pde & PTE_HUGE) != 0) continue;
                const pt_phys: usize = @intCast(pde & PTE_ADDR_MASK);
                const pt = tableFromPhys(pt_phys);

                for (0..512) |pti| {
                    const pte = pt.entries[pti];
                    if ((pte & PTE_USER) == 0) continue;
                    if ((pte & (PTE_PRESENT | PTE_PROT_NONE)) == 0) continue;
                    const frame_phys: usize = @intCast(pte & PTE_ADDR_MASK);
                    pt.entries[pti] = 0;
                    pmm.decRef(frame_phys);
                }
                pd.entries[pdi] = 0;
                pmm.decRef(pt_phys);
            }
            pdpt.entries[pdpti] = 0;
            pmm.decRef(pd_phys);
        }
        pml4.entries[pml4i] = 0;
        pmm.decRef(pdpt_phys);
    }

    pmm.decRef(pml4_phys);
}
