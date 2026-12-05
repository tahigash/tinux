// Guarded per-task kernel stack arena (KERNEL_STACK_BASE = 0xFFFF_8B00_0000_0000).
// Each 128 KiB slot places a 4 KiB unmapped bottom guard page before 64 KiB of RW- stack
// pages and unmapped top guard pages so kernel stack overflow triggers #PF/#DF cleanly.
const std = @import("std");
const builtin = @import("builtin");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");
const tlb = @import("tlb.zig");
const spinlock = @import("../sync/spinlock.zig");

pub const KERNEL_STACK_BASE: usize = vmm.KERNEL_STACK_BASE;
pub const GUARD_PAGES: usize = 1;
pub const USABLE_PAGES: usize = 16; // 64 KiB
pub const SLOT_STRIDE_PAGES: usize = 32; // 128 KiB virtual stride per task stack
pub const SLOT_STRIDE_BYTES: usize = SLOT_STRIDE_PAGES * vmm.PAGE_SIZE;
pub const USABLE_STACK_BYTES: usize = USABLE_PAGES * vmm.PAGE_SIZE;
pub const MAX_KSTACK_SLOTS: usize = 512;

pub const GuardedStack = struct {
    slot: usize,
    guard_bottom: usize,
    base: usize,
    top: usize,
};

var kstack_lock: spinlock.IrqSpinLock = .init(.kstack);
var used_slots: [MAX_KSTACK_SLOTS]bool = @splat(false);
var active_stacks: usize = 0;

pub inline fn slotBase(slot: usize) usize {
    return KERNEL_STACK_BASE + slot * SLOT_STRIDE_BYTES;
}

pub inline fn guardBottomAddr(slot: usize) usize {
    return slotBase(slot);
}

pub inline fn usableBottomAddr(slot: usize) usize {
    return slotBase(slot) + GUARD_PAGES * vmm.PAGE_SIZE;
}

pub inline fn stackTopAddr(slot: usize) usize {
    return usableBottomAddr(slot) + USABLE_STACK_BYTES;
}

pub fn slotFromStackTop(top: usize) ?usize {
    if (top <= KERNEL_STACK_BASE) return null;
    const rel = top - KERNEL_STACK_BASE;
    const slot = rel / SLOT_STRIDE_BYTES;
    if (slot >= MAX_KSTACK_SLOTS) return null;
    if (stackTopAddr(slot) != top) return null;
    return slot;
}

pub fn isGuardAddress(vaddr: usize) bool {
    if (vaddr < KERNEL_STACK_BASE) return false;
    const total_span = MAX_KSTACK_SLOTS * SLOT_STRIDE_BYTES;
    if (vaddr >= KERNEL_STACK_BASE + total_span) return false;
    const off_in_slot = (vaddr - KERNEL_STACK_BASE) % SLOT_STRIDE_BYTES;
    const usable_off = GUARD_PAGES * vmm.PAGE_SIZE;
    return off_in_slot < usable_off or off_in_slot >= usable_off + USABLE_STACK_BYTES;
}

pub fn init() void {
    const guard = kstack_lock.acquire();
    defer guard.release();
    for (&used_slots) |*b| b.* = false;
    active_stacks = 0;
}

pub fn activeGuardPageCount() usize {
    const guard = kstack_lock.acquire();
    defer guard.release();
    return active_stacks;
}

pub fn alloc() ?GuardedStack {
    if (comptime builtin.os.tag != .freestanding) return null;
    const kpml4 = vmm.getKernelPml4Phys();
    if (kpml4 == 0) return null;

    var chosen_slot: ?usize = null;
    {
        const guard = kstack_lock.acquire();
        defer guard.release();
        for (used_slots, 0..) |used, i| {
            if (!used) {
                used_slots[i] = true;
                active_stacks += 1;
                chosen_slot = i;
                break;
            }
        }
    }
    const slot = chosen_slot orelse return null;

    const u_base = usableBottomAddr(slot);
    const u_top = stackTopAddr(slot);
    const rw_nx_flags = vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.nxFlag();

    var mapped: usize = 0;
    while (mapped < USABLE_PAGES) : (mapped += 1) {
        const phys = pmm.allocZeroedPage() orelse {
            rollbackMapped(kpml4, slot, mapped);
            return null;
        };
        const va = u_base + mapped * vmm.PAGE_SIZE;
        if (!vmm.mapPage(kpml4, va, phys, rw_nx_flags)) {
            pmm.decRef(phys);
            rollbackMapped(kpml4, slot, mapped);
            return null;
        }
    }

    return .{
        .slot = slot,
        .guard_bottom = guardBottomAddr(slot),
        .base = u_base,
        .top = u_top,
    };
}

fn rollbackMapped(kpml4: usize, slot: usize, count: usize) void {
    const u_base = usableBottomAddr(slot);
    var freed: [USABLE_PAGES]usize = undefined;
    var freed_cnt: usize = 0;

    {
        const guard = kstack_lock.acquire();
        defer guard.release();
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (vmm.unmapKernelPage(kpml4, u_base + i * vmm.PAGE_SIZE)) |pa| {
                freed[freed_cnt] = pa;
                freed_cnt += 1;
            }
        }
        used_slots[slot] = false;
        if (active_stacks > 0) active_stacks -= 1;
    }

    if (freed_cnt > 0) {
        tlb.shootdownRange(kpml4, u_base, u_base + count * vmm.PAGE_SIZE);
        for (freed[0..freed_cnt]) |pa| {
            pmm.decRef(pa);
        }
    }
}

pub fn free(stack_top: usize) void {
    if (comptime builtin.os.tag != .freestanding) return;
    const slot = slotFromStackTop(stack_top) orelse return;
    const kpml4 = vmm.getKernelPml4Phys();
    if (kpml4 == 0) return;

    const u_base = usableBottomAddr(slot);
    const u_top = stackTopAddr(slot);
    var freed: [USABLE_PAGES]usize = undefined;
    var freed_cnt: usize = 0;

    {
        const guard = kstack_lock.acquire();
        defer guard.release();
        if (!used_slots[slot]) return;
        for (0..USABLE_PAGES) |i| {
            if (vmm.unmapKernelPage(kpml4, u_base + i * vmm.PAGE_SIZE)) |pa| {
                freed[freed_cnt] = pa;
                freed_cnt += 1;
            }
        }
        used_slots[slot] = false;
        if (active_stacks > 0) active_stacks -= 1;
    }

    if (freed_cnt > 0) {
        tlb.shootdownRange(kpml4, u_base, u_top);
        for (freed[0..freed_cnt]) |pa| {
            pmm.decRef(pa);
        }
    }
}
