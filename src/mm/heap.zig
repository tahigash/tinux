const std = @import("std");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");
const spinlock = @import("../sync/spinlock.zig");

var heap_lock: spinlock.IrqSpinLock = .init(.kheap);

pub const KERNEL_HEAP_START: usize = 0x1000_0000;
pub const KERNEL_HEAP_INITIAL_PAGES: usize = 64; // 256 KiB
pub const KERNEL_HEAP_INITIAL_SIZE: usize = KERNEL_HEAP_INITIAL_PAGES * vmm.PAGE_SIZE;
pub const KERNEL_HEAP_SIZE: usize = KERNEL_HEAP_INITIAL_SIZE;

pub const KERNEL_HEAP_EXT_BASE: usize = vmm.KERNEL_HEAP_EXT_BASE;
pub const KERNEL_HEAP_EXT_MAX_BYTES: usize = 64 * 1024 * 1024;
pub const HEAP_GROW_MIN_PAGES: usize = 16; // 64 KiB minimum expansion quantum

const BlockHeader = struct {
    size: usize, // Total size of payload following this header
    is_free: bool,
    next: ?*BlockHeader,
};

const HEADER_SIZE: usize = std.mem.alignForward(usize, @sizeOf(BlockHeader), 16);

var head_block: ?*BlockHeader = null;
var ext_heap_top: usize = KERNEL_HEAP_EXT_BASE;

pub fn init() void {
    const pml4 = vmm.getKernelPml4Phys();
    var i: usize = 0;
    while (i < KERNEL_HEAP_INITIAL_PAGES) : (i += 1) {
        const phys = pmm.allocZeroedPage() orelse @panic("Heap: out of physical pages");
        const vaddr = KERNEL_HEAP_START + (i * vmm.PAGE_SIZE);
        if (!vmm.mapPage(pml4, vaddr, phys, vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.nxFlag())) {
            @panic("Heap: failed to map heap page");
        }
    }

    const first = @as(*BlockHeader, @ptrFromInt(KERNEL_HEAP_START));
    first.* = .{
        .size = KERNEL_HEAP_INITIAL_SIZE - HEADER_SIZE,
        .is_free = true,
        .next = null,
    };
    head_block = first;
    ext_heap_top = KERNEL_HEAP_EXT_BASE;
}

pub fn isValidHeapPtr(addr: usize) bool {
    const in_initial = addr >= KERNEL_HEAP_START + HEADER_SIZE and
        addr < KERNEL_HEAP_START + KERNEL_HEAP_INITIAL_SIZE;
    const in_ext = ext_heap_top > KERNEL_HEAP_EXT_BASE and
        addr >= KERNEL_HEAP_EXT_BASE + HEADER_SIZE and
        addr < ext_heap_top;
    return in_initial or in_ext;
}

fn coalesceFreeBlocksLocked() void {
    var curr = head_block;
    while (curr) |block| {
        if (block.is_free) {
            if (block.next) |next_blk| {
                const expected_next_addr = @intFromPtr(block) + HEADER_SIZE + block.size;
                if (next_blk.is_free and @intFromPtr(next_blk) == expected_next_addr) {
                    block.size += HEADER_SIZE + next_blk.size;
                    block.next = next_blk.next;
                    continue;
                }
            }
        }
        curr = block.next;
    }
}

pub fn coalesceFreeBlocks() void {
    const guard = heap_lock.acquire();
    defer guard.release();
    coalesceFreeBlocksLocked();
}

fn growHeapLocked(min_bytes: usize) bool {
    const pml4 = vmm.getKernelPml4Phys();
    if (pml4 == 0) return false;

    const needed = std.math.add(usize, min_bytes, HEADER_SIZE + 64) catch return false;
    const min_quantum = HEAP_GROW_MIN_PAGES * vmm.PAGE_SIZE;
    const add_bytes = std.mem.alignForward(usize, @max(needed, min_quantum), vmm.PAGE_SIZE);
    const new_top = std.math.add(usize, ext_heap_top, add_bytes) catch return false;
    if (new_top > KERNEL_HEAP_EXT_BASE + KERNEL_HEAP_EXT_MAX_BYTES) return false;

    const num_pages = add_bytes / vmm.PAGE_SIZE;
    var mapped: usize = 0;
    while (mapped < num_pages) : (mapped += 1) {
        const phys = pmm.allocZeroedPage() orelse {
            rollbackExtPages(pml4, mapped);
            return false;
        };
        const vaddr = ext_heap_top + mapped * vmm.PAGE_SIZE;
        if (!vmm.mapPage(pml4, vaddr, phys, vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.nxFlag())) {
            pmm.decRef(phys);
            rollbackExtPages(pml4, mapped);
            return false;
        }
    }

    const new_blk = @as(*BlockHeader, @ptrFromInt(ext_heap_top));
    new_blk.* = .{
        .size = add_bytes - HEADER_SIZE,
        .is_free = true,
        .next = null,
    };

    if (head_block) |head| {
        var tail = head;
        while (tail.next) |nxt| {
            tail = nxt;
        }
        tail.next = new_blk;
    } else {
        head_block = new_blk;
    }

    ext_heap_top = new_top;
    coalesceFreeBlocksLocked();
    return true;
}

pub fn growHeap(min_bytes: usize) bool {
    const guard = heap_lock.acquire();
    defer guard.release();
    return growHeapLocked(min_bytes);
}

fn rollbackExtPages(pml4: usize, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const vaddr = ext_heap_top + i * vmm.PAGE_SIZE;
        if (vmm.unmapKernelPage(pml4, vaddr)) |phys| {
            pmm.decRef(phys);
        }
    }
}

fn allocFromFreeList(aligned_len: usize, eff_align: usize) ?[*]u8 {
    var curr = head_block;
    while (curr) |block| : (curr = block.next) {
        if (!block.is_free) continue;

        const payload_start = @intFromPtr(block) + HEADER_SIZE;
        var aligned_start = std.mem.alignForward(usize, payload_start, eff_align);
        var align_pad = aligned_start - payload_start;

        while (align_pad > 0 and align_pad < HEADER_SIZE + 32) {
            aligned_start += eff_align;
            align_pad = aligned_start - payload_start;
        }

        if (block.size < align_pad or block.size - align_pad < aligned_len) continue;

        if (align_pad >= HEADER_SIZE + 32) {
            // Split front padding into a separate free block
            const new_blk_addr = aligned_start - HEADER_SIZE;
            const new_blk = @as(*BlockHeader, @ptrFromInt(new_blk_addr));
            new_blk.* = .{
                .size = block.size - align_pad,
                .is_free = true,
                .next = block.next,
            };
            block.size = align_pad - HEADER_SIZE;
            block.next = new_blk;

            // Tail split on new_blk if space permits
            const rem_new = new_blk.size - aligned_len;
            if (rem_new >= HEADER_SIZE + 32) {
                const split_addr = aligned_start + aligned_len;
                const split_blk = @as(*BlockHeader, @ptrFromInt(split_addr));
                split_blk.* = .{
                    .size = rem_new - HEADER_SIZE,
                    .is_free = true,
                    .next = new_blk.next,
                };
                new_blk.size = aligned_len;
                new_blk.next = split_blk;
            }
            new_blk.is_free = false;
            return @as([*]u8, @ptrFromInt(aligned_start));
        }

        if (align_pad == 0) {
            const remaining = block.size - aligned_len;
            if (remaining >= HEADER_SIZE + 32) {
                const split_addr = payload_start + aligned_len;
                const split_blk = @as(*BlockHeader, @ptrFromInt(split_addr));
                split_blk.* = .{
                    .size = remaining - HEADER_SIZE,
                    .is_free = true,
                    .next = block.next,
                };
                block.size = aligned_len;
                block.next = split_blk;
            }
            block.is_free = false;
            return @as([*]u8, @ptrFromInt(payload_start));
        }
    }
    return null;
}

pub fn kmallocAligned(size: usize, alignment: usize) ?[*]u8 {
    if (size == 0) return null;
    const eff_align = @max(alignment, 16);
    const aligned_len = std.mem.alignForward(usize, @max(size, 16), 16);

    const guard = heap_lock.acquire();
    defer guard.release();

    if (allocFromFreeList(aligned_len, eff_align)) |ptr| {
        return ptr;
    }

    const overhead = std.math.add(usize, eff_align, HEADER_SIZE + 64) catch return null;
    const grow_need = std.math.add(usize, aligned_len, overhead) catch return null;
    if (!growHeapLocked(grow_need)) return null;

    return allocFromFreeList(aligned_len, eff_align);
}

pub fn kfree(ptr: [*]u8) void {
    const addr = @intFromPtr(ptr);
    const guard = heap_lock.acquire();
    defer guard.release();
    if (!isValidHeapPtr(addr)) return;
    const block = @as(*BlockHeader, @ptrFromInt(addr - HEADER_SIZE));
    block.is_free = true;
    coalesceFreeBlocksLocked();
}

pub const rawAlloc = kmallocAligned;
pub const rawFree = kfree;

// --- Zig 0.17.1 std.mem.Allocator.VTable ---
fn allocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    return kmallocAligned(len, alignment.toByteUnits());
}

fn resizeFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = alignment;
    _ = ret_addr;
    const addr = @intFromPtr(buf.ptr);
    const guard = heap_lock.acquire();
    defer guard.release();
    if (!isValidHeapPtr(addr)) return false;

    const block = @as(*BlockHeader, @ptrFromInt(addr - HEADER_SIZE));
    if (block.is_free) return false;
    const aligned_new = std.mem.alignForward(usize, @max(new_len, 16), 16);

    if (aligned_new <= block.size) {
        const rem = block.size - aligned_new;
        if (rem >= HEADER_SIZE + 32) {
            const split_addr = addr + aligned_new;
            const split_blk = @as(*BlockHeader, @ptrFromInt(split_addr));
            split_blk.* = .{
                .size = rem - HEADER_SIZE,
                .is_free = true,
                .next = block.next,
            };
            block.size = aligned_new;
            block.next = split_blk;
            coalesceFreeBlocksLocked();
        }
        return true;
    }

    if (block.next) |next_blk| {
        const expected_next = addr + block.size;
        if (next_blk.is_free and @intFromPtr(next_blk) == expected_next) {
            const combined = block.size + HEADER_SIZE + next_blk.size;
            if (combined >= aligned_new) {
                block.size = combined;
                block.next = next_blk.next;
                const rem = block.size - aligned_new;
                if (rem >= HEADER_SIZE + 32) {
                    const split_addr = addr + aligned_new;
                    const split_blk = @as(*BlockHeader, @ptrFromInt(split_addr));
                    split_blk.* = .{
                        .size = rem - HEADER_SIZE,
                        .is_free = true,
                        .next = block.next,
                    };
                    block.size = aligned_new;
                    block.next = split_blk;
                    coalesceFreeBlocksLocked();
                }
                return true;
            }
        }
    }

    return false;
}

fn freeFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = alignment;
    _ = ret_addr;
    kfree(buf.ptr);
}

fn remapFn(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = memory;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return null;
}

const heap_vtable: std.mem.Allocator.VTable = .{
    .alloc = allocFn,
    .resize = resizeFn,
    .remap = remapFn,
    .free = freeFn,
};

var dummy_state: u8 = 0;

pub fn allocator() std.mem.Allocator {
    return .{
        .ptr = @ptrCast(&dummy_state),
        .vtable = &heap_vtable,
    };
}
