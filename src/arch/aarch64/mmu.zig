// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet ARMv8-A 4-level translation table manager & frame allocator for QEMU virt.

const std = @import("std");
const builtin = @import("builtin");

pub const PAGE_SIZE: usize = 4096;
pub const HHDM_BASE: usize = 0xFFFF_8880_0000_0000;

pub const PTE_VALID: u64 = 1 << 0;
pub const PTE_TABLE_OR_PAGE: u64 = 1 << 1;
pub const PTE_BLOCK: u64 = 0 << 1; // For Level 1 (1 GiB) and Level 2 (2 MiB) block descriptors
pub const PTE_ATTR_NORMAL: u64 = 0 << 2; // MAIR Attr0 (Normal WBWA)
pub const PTE_ATTR_DEVICE: u64 = 1 << 2; // MAIR Attr1 (Device-nGnRnE)
pub const PTE_AP_USER: u64 = 1 << 6;
pub const PTE_AP_RO: u64 = 1 << 7;
pub const PTE_SH_INNER: u64 = 3 << 8;
pub const PTE_AF: u64 = 1 << 10;
pub const PTE_PXN: u64 = 1 << 53;
pub const PTE_UXN: u64 = 1 << 54;
pub const PTE_ADDR_MASK: u64 = 0x0000_FFFF_FFFF_F000;

pub const MMIO_START: usize = 0x0800_0000;
pub const MMIO_END: usize = 0x0C00_0000;
pub const BLOCK_2M: usize = 2 * 1024 * 1024;

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

const linker_syms = if (is_a64_freestanding) struct {
    extern const __kernel_end: u8;
} else struct {};

pub const PageTable = extern struct {
    entries: [512]u64 align(4096) = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(PageTable) == 4096);
    }
};

var ram_base_phys: usize = 0x4000_0000;
var ram_size_bytes: usize = 256 * 1024 * 1024;
var next_free_phys: usize = 0x4100_0000;
var free_limit_phys: usize = 0x5000_0000;
var kernel_l0_phys: usize = 0;
var hhdm_l0_phys: usize = 0;
var mmu_active: bool = false;
var total_alloc_pages: usize = 0;

pub inline fn physToVirt(phys: usize) usize {
    return if (mmu_active) HHDM_BASE + phys else phys;
}

inline fn tableFromPhys(phys: usize) *PageTable {
    return @as(*PageTable, @ptrFromInt(physToVirt(phys)));
}

pub inline fn pteIndex(vaddr: usize, level: u2) usize {
    const shift: u6 = switch (level) {
        0 => 39,
        1 => 30,
        2 => 21,
        3 => 12,
    };
    return (vaddr >> shift) & 0x1FF;
}

pub fn allocZeroedPage() ?usize {
    if (next_free_phys + PAGE_SIZE > free_limit_phys) return null;
    const pa = next_free_phys;
    next_free_phys += PAGE_SIZE;
    total_alloc_pages += 1;
    const dst = @as([*]u8, @ptrFromInt(physToVirt(pa)))[0..PAGE_SIZE];
    @memset(dst, 0);
    return pa;
}

pub fn getFreePagesApprox() usize {
    if (free_limit_phys <= next_free_phys) return 0;
    return (free_limit_phys - next_free_phys) / PAGE_SIZE;
}

pub fn getRamBase() usize {
    return ram_base_phys;
}

pub fn getRamSize() usize {
    return ram_size_bytes;
}

pub fn getKernelL0Phys() usize {
    return kernel_l0_phys;
}

fn getOrCreateNext(table: *PageTable, idx: usize) ?*PageTable {
    const ent = table.entries[idx];
    if ((ent & PTE_VALID) == 0) {
        const next_pa = allocZeroedPage() orelse return null;
        table.entries[idx] = (@as(u64, next_pa) & PTE_ADDR_MASK) | PTE_VALID | PTE_TABLE_OR_PAGE;
        return tableFromPhys(next_pa);
    }
    return tableFromPhys(@intCast(ent & PTE_ADDR_MASK));
}

fn mapBlock2M(l0_phys: usize, vaddr: usize, paddr: usize, desc_flags: u64) bool {
    const l0 = tableFromPhys(l0_phys);
    const l1 = getOrCreateNext(l0, pteIndex(vaddr, 0)) orelse return false;
    const l2 = getOrCreateNext(l1, pteIndex(vaddr, 1)) orelse return false;
    const l2_idx = pteIndex(vaddr, 2);
    l2.entries[l2_idx] = (@as(u64, paddr) & PTE_ADDR_MASK) | PTE_VALID | PTE_BLOCK | PTE_AF | desc_flags;
    return true;
}

pub fn mapUserPage(l0_phys: usize, vaddr: usize, paddr: usize, writable: bool, executable: bool) bool {
    const l0 = tableFromPhys(l0_phys);
    const l1 = getOrCreateNext(l0, pteIndex(vaddr, 0)) orelse return false;
    const l2 = getOrCreateNext(l1, pteIndex(vaddr, 1)) orelse return false;
    const l3 = getOrCreateNext(l2, pteIndex(vaddr, 2)) orelse return false;
    const l3_idx = pteIndex(vaddr, 3);

    var flags: u64 = PTE_VALID | PTE_TABLE_OR_PAGE | PTE_ATTR_NORMAL | PTE_SH_INNER | PTE_AF | PTE_AP_USER | PTE_PXN;
    if (!writable) flags |= PTE_AP_RO;
    if (!executable) flags |= PTE_UXN;
    l3.entries[l3_idx] = (@as(u64, paddr) & PTE_ADDR_MASK) | flags;
    return true;
}

pub fn updateUserPageProt(l0_phys: usize, vaddr: usize, readable: bool, writable: bool, executable: bool) bool {
    const l0 = tableFromPhys(l0_phys);
    const l0e = l0.entries[pteIndex(vaddr, 0)];
    if ((l0e & PTE_VALID) == 0) return false;
    const l1 = tableFromPhys(@intCast(l0e & PTE_ADDR_MASK));
    const l1e = l1.entries[pteIndex(vaddr, 1)];
    if ((l1e & PTE_VALID) == 0) return false;
    const l2 = tableFromPhys(@intCast(l1e & PTE_ADDR_MASK));
    const l2e = l2.entries[pteIndex(vaddr, 2)];
    if ((l2e & PTE_VALID) == 0 or (l2e & PTE_TABLE_OR_PAGE) == 0) return false;
    const l3 = tableFromPhys(@intCast(l2e & PTE_ADDR_MASK));
    const l3_ptr = &l3.entries[pteIndex(vaddr, 3)];
    const old = l3_ptr.*;
    if ((old & PTE_VALID) == 0 and (old & PTE_AP_USER) == 0) return false;

    const paddr: usize = @intCast(old & PTE_ADDR_MASK);
    if (!readable and !writable and !executable) {
        l3_ptr.* = @as(u64, paddr) | PTE_AP_USER; // Keep PA with VALID=0 for mprotect PROT_NONE
        return true;
    }
    var flags: u64 = PTE_VALID | PTE_TABLE_OR_PAGE | PTE_ATTR_NORMAL | PTE_SH_INNER | PTE_AF | PTE_AP_USER | PTE_PXN;
    if (!writable) flags |= PTE_AP_RO;
    if (!executable) flags |= PTE_UXN;
    l3_ptr.* = (@as(u64, paddr) & PTE_ADDR_MASK) | flags;
    return true;
}

pub fn unmapUserPage(l0_phys: usize, vaddr: usize) void {
    const l0 = tableFromPhys(l0_phys);
    const l0e = l0.entries[pteIndex(vaddr, 0)];
    if ((l0e & PTE_VALID) == 0) return;
    const l1 = tableFromPhys(@intCast(l0e & PTE_ADDR_MASK));
    const l1e = l1.entries[pteIndex(vaddr, 1)];
    if ((l1e & PTE_VALID) == 0) return;
    const l2 = tableFromPhys(@intCast(l1e & PTE_ADDR_MASK));
    const l2e = l2.entries[pteIndex(vaddr, 2)];
    if ((l2e & PTE_VALID) == 0 or (l2e & PTE_TABLE_OR_PAGE) == 0) return;
    const l3 = tableFromPhys(@intCast(l2e & PTE_ADDR_MASK));
    l3.entries[pteIndex(vaddr, 3)] = 0;
}

pub fn translate(l0_phys: usize, vaddr: usize) ?usize {
    const l0 = tableFromPhys(l0_phys);
    const l0e = l0.entries[pteIndex(vaddr, 0)];
    if ((l0e & PTE_VALID) == 0) return null;
    const l1 = tableFromPhys(@intCast(l0e & PTE_ADDR_MASK));
    const l1e = l1.entries[pteIndex(vaddr, 1)];
    if ((l1e & PTE_VALID) == 0) return null;
    if ((l1e & PTE_TABLE_OR_PAGE) == 0) {
        return (@as(usize, @intCast(l1e & 0x0000_FFFF_C000_0000))) | (vaddr & 0x3FFF_FFFF);
    }
    const l2 = tableFromPhys(@intCast(l1e & PTE_ADDR_MASK));
    const l2e = l2.entries[pteIndex(vaddr, 2)];
    if ((l2e & PTE_VALID) == 0) return null;
    if ((l2e & PTE_TABLE_OR_PAGE) == 0) {
        return (@as(usize, @intCast(l2e & 0x0000_FFFF_FFE0_0000))) | (vaddr & 0x1F_FFFF);
    }
    const l3 = tableFromPhys(@intCast(l2e & PTE_ADDR_MASK));
    const l3e = l3.entries[pteIndex(vaddr, 3)];
    if ((l3e & PTE_VALID) == 0) return null;
    return (@as(usize, @intCast(l3e & PTE_ADDR_MASK))) | (vaddr & 0xFFF);
}

fn mapSupervisorRegionsInto(l0_phys: usize) bool {
    // 1. Device-nGnRnE MMIO 0x0800_0000 .. 0x0C00_0000 (GICv2, PL011, VirtIO-MMIO)
    var pa: usize = MMIO_START;
    while (pa < MMIO_END) : (pa += BLOCK_2M) {
        if (!mapBlock2M(l0_phys, pa, pa, PTE_ATTR_DEVICE | PTE_PXN | PTE_UXN)) return false;
    }

    // 2. Identity-mapped kernel DRAM [ram_base .. @min(ram_end, 0x8000_0000)) supervisor-only
    const map_end = @min(ram_base_phys + ram_size_bytes, 0x8000_0000);
    pa = ram_base_phys;
    while (pa < map_end) : (pa += BLOCK_2M) {
        if (!mapBlock2M(l0_phys, pa, pa, PTE_ATTR_NORMAL | PTE_SH_INNER | PTE_UXN)) return false;
    }
    return true;
}

pub fn createUserL0() ?usize {
    const l0_pa = allocZeroedPage() orelse return null;
    if (!mapSupervisorRegionsInto(l0_pa)) return null;
    return l0_pa;
}

pub fn flushTlbAll() void {
    if (comptime !is_a64_freestanding) return;
    asm volatile ("dsb ish\n tlbi vmalle1is\n dsb ish\n isb" ::: .{ .memory = true });
}

pub fn flushTlbPage(vaddr: usize) void {
    if (comptime !is_a64_freestanding) return;
    const page = (vaddr >> 12) & 0x000F_FFFF_FFFF_FFFF;
    asm volatile ("dsb ishst\n tlbi vaae1is, %[p]\n dsb ish\n isb"
        :
        : [p] "r" (page),
        : .{ .memory = true }
    );
}

pub fn switchUserL0(l0_phys: usize) void {
    if (comptime !is_a64_freestanding) return;
    asm volatile ("dsb ish\n msr ttbr0_el1, %[p]\n isb\n tlbi vmalle1is\n dsb ish\n isb"
        :
        : [p] "r" (l0_phys),
        : .{ .memory = true }
    );
}

pub fn init(ram_base: usize, ram_size: usize) bool {
    ram_base_phys = ram_base;
    ram_size_bytes = ram_size;
    if (comptime !is_a64_freestanding) return true;

    const kern_end_aligned = std.mem.alignForward(usize, @intFromPtr(&linker_syms.__kernel_end), PAGE_SIZE);
    next_free_phys = @max(kern_end_aligned, ram_base + 0x0020_0000);
    free_limit_phys = ram_base + @min(ram_size, 512 * 1024 * 1024);

    kernel_l0_phys = allocZeroedPage() orelse return false;
    hhdm_l0_phys = allocZeroedPage() orelse return false;

    if (!mapSupervisorRegionsInto(kernel_l0_phys)) return false;

    // Linear HHDM in TTBR1_EL1 covering [0 .. @min(ram_base + ram_size, 2 GiB))
    const hhdm_span = @min(ram_base + ram_size, 0x8000_0000);
    var p: usize = 0;
    while (p < hhdm_span) : (p += BLOCK_2M) {
        const flags: u64 = if (p < 0x4000_0000)
            (PTE_ATTR_DEVICE | PTE_PXN | PTE_UXN)
        else
            (PTE_ATTR_NORMAL | PTE_SH_INNER | PTE_PXN | PTE_UXN);
        if (!mapBlock2M(hhdm_l0_phys, HHDM_BASE + p, p, flags)) return false;
    }

    // Read CPU PA range from ID_AA64MMFR0_EL1[3:0]
    const mmfr0 = asm volatile ("mrs %[ret], id_aa64mmfr0_el1"
        : [ret] "=r" (-> u64),
    );
    const parange: u64 = mmfr0 & 0xF;
    const ips: u64 = @min(parange, 5);

    // Attr0 = 0xFF (Normal WBWA), Attr1 = 0x00 (Device-nGnRnE)
    const mair: u64 = 0x0000_0000_0000_00FF;
    const tcr: u64 =
        @as(u64, 16) | // T0SZ = 16 (48-bit)
        (@as(u64, 1) << 8) | // IRGN0 = WBWA
        (@as(u64, 1) << 10) | // ORGN0 = WBWA
        (@as(u64, 3) << 12) | // SH0 = Inner Shareable
        (@as(u64, 0) << 14) | // TG0 = 4 KiB
        (@as(u64, 16) << 16) | // T1SZ = 16 (48-bit)
        (@as(u64, 1) << 24) | // IRGN1 = WBWA
        (@as(u64, 1) << 26) | // ORGN1 = WBWA
        (@as(u64, 3) << 28) | // SH1 = Inner Shareable
        (@as(u64, 2) << 30) | // TG1 = 4 KiB (0b10)
        (ips << 32);

    asm volatile (
        \\ msr mair_el1, %[mair]
        \\ msr tcr_el1, %[tcr]
        \\ msr ttbr0_el1, %[ttbr0]
        \\ msr ttbr1_el1, %[ttbr1]
        \\ dsb ish
        \\ isb
        \\ tlbi vmalle1
        \\ dsb ish
        \\ isb
        :
        : [mair] "r" (mair),
          [tcr] "r" (tcr),
          [ttbr0] "r" (kernel_l0_phys),
          [ttbr1] "r" (hhdm_l0_phys),
        : .{ .memory = true }
    );

    var sctlr = asm volatile ("mrs %[ret], sctlr_el1"
        : [ret] "=r" (-> u64),
    );
    sctlr |= (@as(u64, 1) << 0) | (@as(u64, 1) << 2) | (@as(u64, 1) << 12); // M | C | I
    sctlr &= ~(@as(u64, 1) << 19); // Clear WXN so user RWX/mprotect transitions stay software-controlled
    asm volatile ("msr sctlr_el1, %[val]\n isb"
        :
        : [val] "r" (sctlr),
        : .{ .memory = true }
    );

    mmu_active = true;
    return true;
}
