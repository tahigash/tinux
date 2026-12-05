const std = @import("std");
const vmm = @import("vmm.zig");
const spinlock = @import("../sync/spinlock.zig");

var pmm_lock: spinlock.IrqSpinLock = .init(.pmm);

pub const PAGE_SIZE: usize = 4096;
pub const DEFAULT_FALLBACK_RAM_BYTES: usize = 128 * 1024 * 1024;
pub const TOTAL_RAM_BYTES: usize = DEFAULT_FALLBACK_RAM_BYTES;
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
    managed_ram_bytes: usize = 0,
    total_pages: usize = 0,
    bitmap_phys: usize = 0,
    bitmap_bytes: usize = 0,
    refcount_phys: usize = 0,
    refcount_bytes: usize = 0,
    meta_end_phys: usize = 0,
};

extern const __kernel_start: u8;
extern const __kernel_end: u8;
extern var pvh_start_info_phys: u32;

var layout: PmmLayout = .{};
var free_pages_count: usize = 0;
var min_free_byte: usize = 0;

/// Pure calculation of highest page-aligned RAM end from PVH memmap entries.
pub fn computeManagedRamBytes(entries: []const HvmMemmapEntry, max_cap_bytes: usize) usize {
    var max_ram_end: usize = 0;
    const cap_u64: u64 = @intCast(max_cap_bytes);
    for (entries) |e| {
        if (e.entry_type != PVH_MEMMAP_TYPE_RAM or e.size == 0) continue;
        const end_u64 = std.math.add(u64, e.addr, e.size) catch cap_u64;
        const capped: usize = @intCast(@min(end_u64, cap_u64));
        const aligned_end = capped & ~@as(usize, PAGE_SIZE - 1);
        if (aligned_end > max_ram_end) {
            max_ram_end = aligned_end;
        }
    }
    return max_ram_end;
}

/// Pure calculation of dynamic bitmap and per-frame refcount placement after __kernel_end.
pub fn computePmmLayout(kernel_end_phys: usize, managed_ram_bytes: usize) PmmLayout {
    const aligned_ram = managed_ram_bytes & ~@as(usize, PAGE_SIZE - 1);
    const total_pages = aligned_ram / PAGE_SIZE;
    const bitmap_phys = std.mem.alignForward(usize, kernel_end_phys, PAGE_SIZE);
    const bitmap_bytes = (total_pages + 7) / 8;
    const refcount_phys = std.mem.alignForward(usize, bitmap_phys + bitmap_bytes, 64);
    const refcount_bytes = total_pages * @sizeOf(u16);
    const meta_end_phys = std.mem.alignForward(usize, refcount_phys + refcount_bytes, PAGE_SIZE);
    return .{
        .managed_ram_bytes = aligned_ram,
        .total_pages = total_pages,
        .bitmap_phys = bitmap_phys,
        .bitmap_bytes = bitmap_bytes,
        .refcount_phys = refcount_phys,
        .refcount_bytes = refcount_bytes,
        .meta_end_phys = meta_end_phys,
    };
}

inline fn bitmapSlice() []u8 {
    return @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(layout.bitmap_phys)))[0..layout.bitmap_bytes];
}

inline fn refcountSlice() []u16 {
    return @as([*]u16, @ptrFromInt(vmm.physToKernelVirt(layout.refcount_phys)))[0..layout.total_pages];
}

fn freeUsableRange(start_phys: usize, end_phys: usize, bm: []u8, rc: []u16) void {
    if (end_phys <= start_phys) return;
    const clamped_start = @max(start_phys, layout.meta_end_phys);
    const clamped_end = @min(end_phys, layout.managed_ram_bytes);
    if (clamped_end <= clamped_start) return;

    const first_page = std.mem.alignForward(usize, clamped_start, PAGE_SIZE) / PAGE_SIZE;
    const last_page = (clamped_end & ~@as(usize, PAGE_SIZE - 1)) / PAGE_SIZE;
    if (last_page <= first_page) return;

    for (first_page..last_page) |p| {
        const byte_idx = p / 8;
        const bit: u3 = @intCast(p % 8);
        const mask = @as(u8, 1) << bit;
        if ((bm[byte_idx] & mask) != 0) {
            bm[byte_idx] &= ~mask;
            rc[p] = 0;
            free_pages_count += 1;
        }
    }
}

pub fn init() void {
    const kernel_end_phys = std.mem.alignForward(usize, @intFromPtr(&__kernel_end), PAGE_SIZE);
    const boot_id_limit: usize = 1024 * 1024 * 1024; // 1 GiB temporary boot identity map

    var local_entries: [64]HvmMemmapEntry = undefined;
    var entry_count: usize = 0;
    var discovered_ram: usize = 0;

    const pvh_phys: usize = @intCast(pvh_start_info_phys);
    if (pvh_phys >= PAGE_SIZE and pvh_phys + @sizeOf(HvmStartInfo) <= boot_id_limit) {
        const info = @as(*align(1) const HvmStartInfo, @ptrFromInt(vmm.physToKernelVirt(pvh_phys))).*;
        if (info.magic == XEN_HVM_START_MAGIC_VALUE and info.version >= 1 and info.memmap_entries > 0 and info.memmap_paddr >= PAGE_SIZE) {
            const cnt: u64 = @min(@as(u64, info.memmap_entries), @as(u64, local_entries.len));
            const map_bytes = std.math.mul(u64, cnt, @sizeOf(HvmMemmapEntry)) catch 0;
            const map_end = std.math.add(u64, info.memmap_paddr, map_bytes) catch (@as(u64, boot_id_limit) + 1);
            if (map_bytes > 0 and map_end <= @as(u64, boot_id_limit)) {
                const raw_ptr = @as([*]align(1) const HvmMemmapEntry, @ptrFromInt(vmm.physToKernelVirt(@intCast(info.memmap_paddr))));
                const cnt_usize: usize = @intCast(cnt);
                for (0..cnt_usize) |i| {
                    local_entries[i] = raw_ptr[i];
                }
                entry_count = cnt_usize;
                discovered_ram = computeManagedRamBytes(local_entries[0..entry_count], MAX_MANAGED_RAM_BYTES);
            }
        }
    }

    const use_pvh = discovered_ram >= kernel_end_phys + (32 * 1024 * 1024);
    const managed_ram = if (use_pvh) discovered_ram else DEFAULT_FALLBACK_RAM_BYTES;
    layout = computePmmLayout(kernel_end_phys, managed_ram);
    std.debug.assert(layout.meta_end_phys < layout.managed_ram_bytes);

    const bm = bitmapSlice();
    const rc = refcountSlice();
    @memset(bm, 0xFF);
    @memset(rc, 1);
    free_pages_count = 0;
    min_free_byte = 0;

    if (use_pvh) {
        for (local_entries[0..entry_count]) |e| {
            if (e.entry_type != PVH_MEMMAP_TYPE_RAM or e.size == 0) continue;
            const end_u64 = std.math.add(u64, e.addr, e.size) catch @as(u64, MAX_MANAGED_RAM_BYTES);
            if (e.addr >= @as(u64, layout.managed_ram_bytes)) continue;
            const start_phys: usize = @intCast(e.addr);
            const end_phys: usize = @intCast(@min(end_u64, @as(u64, layout.managed_ram_bytes)));
            freeUsableRange(start_phys, end_phys, bm, rc);
        }
    } else {
        freeUsableRange(layout.meta_end_phys, layout.managed_ram_bytes, bm, rc);
    }

    std.debug.assert(free_pages_count >= 30000);
}

pub fn allocPage() ?usize {
    const guard = pmm_lock.acquire();
    defer guard.release();
    if (layout.bitmap_bytes == 0) return null;
    const bm = bitmapSlice();
    const rc = refcountSlice();
    var byte_idx = min_free_byte;
    while (byte_idx < layout.bitmap_bytes) : (byte_idx += 1) {
        if (bm[byte_idx] != 0xFF) {
            const bit: u3 = @intCast(@ctz(~bm[byte_idx]));
            const page_idx = byte_idx * 8 + bit;
            if (page_idx >= layout.total_pages) return null;
            bm[byte_idx] |= (@as(u8, 1) << bit);
            rc[page_idx] = 1;
            if (free_pages_count > 0) {
                free_pages_count -= 1;
            }
            min_free_byte = byte_idx;
            return page_idx * PAGE_SIZE;
        }
    }
    return null;
}

pub fn allocZeroedPage() ?usize {
    const addr = allocPage() orelse return null;
    const slice = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(addr)))[0..PAGE_SIZE];
    @memset(slice, 0);
    return addr;
}

pub fn incRef(phys_addr: usize) void {
    const guard = pmm_lock.acquire();
    defer guard.release();
    std.debug.assert(phys_addr % PAGE_SIZE == 0);
    std.debug.assert(phys_addr < layout.managed_ram_bytes);
    const page_idx = phys_addr / PAGE_SIZE;
    const rc = refcountSlice();
    std.debug.assert(rc[page_idx] >= 1);
    std.debug.assert(rc[page_idx] < std.math.maxInt(u16));
    rc[page_idx] += 1;
}

pub fn decRef(phys_addr: usize) void {
    const guard = pmm_lock.acquire();
    defer guard.release();
    std.debug.assert(phys_addr % PAGE_SIZE == 0);
    std.debug.assert(phys_addr < layout.managed_ram_bytes);
    const page_idx = phys_addr / PAGE_SIZE;
    const rc = refcountSlice();
    std.debug.assert(rc[page_idx] >= 1);
    rc[page_idx] -= 1;
    if (rc[page_idx] == 0) {
        const bm = bitmapSlice();
        const byte_idx = page_idx / 8;
        const bit: u3 = @intCast(page_idx % 8);
        const mask = @as(u8, 1) << bit;
        std.debug.assert((bm[byte_idx] & mask) != 0);
        bm[byte_idx] &= ~mask;
        free_pages_count += 1;
        if (byte_idx < min_free_byte) {
            min_free_byte = byte_idx;
        }
    }
}

/// Pure host-testable scanner for `num_pages` contiguous free page bits in a PMM bitmap.
pub fn findContiguousFreeRun(
    bitmap: []const u8,
    total_pages: usize,
    num_pages: usize,
    start_page: usize,
) ?usize {
    if (num_pages == 0 or total_pages == 0 or num_pages > total_pages) return null;
    if (start_page >= total_pages or total_pages - start_page < num_pages) return null;

    var run_start: usize = start_page;
    var run_len: usize = 0;
    var p: usize = start_page;
    while (p < total_pages) : (p += 1) {
        const byte_idx = p / 8;
        if (byte_idx >= bitmap.len) return null;
        const bit: u3 = @intCast(p % 8);
        const is_used = (bitmap[byte_idx] & (@as(u8, 1) << bit)) != 0;
        if (!is_used) {
            if (run_len == 0) run_start = p;
            run_len += 1;
            if (run_len == num_pages) return run_start;
        } else {
            run_len = 0;
        }
    }
    return null;
}

pub fn allocContiguousPages(num_pages: usize) ?usize {
    if (num_pages == 0) return null;
    const first_page_phys: ?usize = blk: {
        const guard = pmm_lock.acquire();
        defer guard.release();
        if (layout.bitmap_bytes == 0 or num_pages > layout.total_pages) break :blk null;
        const bm = bitmapSlice();
        const rc = refcountSlice();
        const start_hint = min_free_byte * 8;
        const first_page = findContiguousFreeRun(bm, layout.total_pages, num_pages, start_hint) orelse
            findContiguousFreeRun(bm, layout.total_pages, num_pages, 0) orelse
            break :blk null;

        var i: usize = 0;
        while (i < num_pages) : (i += 1) {
            const p = first_page + i;
            const byte_idx = p / 8;
            const bit: u3 = @intCast(p % 8);
            bm[byte_idx] |= (@as(u8, 1) << bit);
            rc[p] = 1;
        }
        free_pages_count -|= num_pages;
        break :blk first_page * PAGE_SIZE;
    };
    return first_page_phys;
}

pub fn allocZeroedContiguousPages(num_pages: usize) ?usize {
    const addr = allocContiguousPages(num_pages) orelse return null;
    const total_bytes = num_pages * PAGE_SIZE;
    const slice = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(addr)))[0..total_bytes];
    @memset(slice, 0);
    return addr;
}

pub fn freeContiguousPages(phys_addr: usize, num_pages: usize) void {
    var i: usize = 0;
    while (i < num_pages) : (i += 1) {
        decRef(phys_addr + i * PAGE_SIZE);
    }
}

pub fn freePage(phys_addr: usize) void {
    decRef(phys_addr);
}

pub fn getRefCount(phys_addr: usize) u16 {
    const guard = pmm_lock.acquire();
    defer guard.release();
    if (phys_addr % PAGE_SIZE != 0 or phys_addr >= layout.managed_ram_bytes) return 0;
    return refcountSlice()[phys_addr / PAGE_SIZE];
}

pub fn getFreePageCount() usize {
    const guard = pmm_lock.acquire();
    defer guard.release();
    return free_pages_count;
}

pub fn getTotalPageCount() usize {
    return layout.total_pages;
}

pub fn getManagedRamBytes() usize {
    return layout.managed_ram_bytes;
}
