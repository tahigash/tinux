// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Cross-CPU TLB shootdown coordinator (Vector 50 IPI) with deadlock-free tryAcquire polling.

const std = @import("std");
const builtin = @import("builtin");
const vmm = @import("vmm.zig");
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;
const spinlock = @import("../sync/spinlock.zig");

pub const MAX_INVLPG_PAGES: usize = 16;

var shootdown_lock: spinlock.TicketSpinLock = .init(.unordered);
var req_pml4: std.atomic.Value(usize) = .init(0);
var req_start: std.atomic.Value(usize) = .init(0);
var req_end: std.atomic.Value(usize) = .init(0);
var pending_mask: std.atomic.Value(u64) = .init(0);

/// Pure calculation: use full CR3 flush above 16 pages or for degenerate/full-space ranges.
pub fn shouldFullFlush(start_vaddr: usize, end_vaddr: usize) bool {
    if (end_vaddr <= start_vaddr) return true;
    const span = end_vaddr - start_vaddr;
    const rounded = std.math.add(usize, span, vmm.PAGE_SIZE - 1) catch return true;
    const pages = rounded / vmm.PAGE_SIZE;
    return pages > MAX_INVLPG_PAGES;
}

fn flushLocal(target_pml4: usize, start_vaddr: usize, end_vaddr: usize) void {
    if (comptime builtin.os.tag != .freestanding) return;
    const cur_cr3 = vmm.readCr3();
    if (target_pml4 != 0 and cur_cr3 != target_pml4) return;

    if (shouldFullFlush(start_vaddr, end_vaddr)) {
        vmm.loadCr3(cur_cr3);
        return;
    }

    var page = start_vaddr & ~@as(usize, vmm.PAGE_SIZE - 1);
    const aligned_end = std.mem.alignForward(usize, end_vaddr, vmm.PAGE_SIZE);
    while (page < aligned_end) : (page += vmm.PAGE_SIZE) {
        vmm.invlpg(page);
    }
}

/// Idempotently services any pending TLB shootdown targeted at the calling CPU.
/// Safe to invoke both from Vector 50 ISR and from spin-poll loops under IF=0.
pub fn servicePendingForCurrentCpu() void {
    if (comptime builtin.os.tag != .freestanding) return;
    const cpu_id = percpu.currentCpuId();
    if (cpu_id >= 64) return;
    const my_bit = @as(u64, 1) << @intCast(cpu_id);

    if ((pending_mask.load(.acquire) & my_bit) != 0) {
        const pml4 = req_pml4.load(.acquire);
        const start_v = req_start.load(.acquire);
        const end_v = req_end.load(.acquire);
        flushLocal(pml4, start_v, end_v);
        percpu.current().tlb_shootdown_count += 1;
        _ = pending_mask.fetchAnd(~my_bit, .release);
    }
}

/// Vector 50 IDT handler entry point.
pub fn onShootdownIpi() void {
    servicePendingForCurrentCpu();
    hal.irq.sendEoi();
}

/// Synchronously invalidates local and remote CPU TLB entries for `[start_vaddr, end_vaddr)`.
/// Caller MUST hold zero IrqSpinLocks so remote cores and lock contenders cannot deadlock.
pub fn shootdownRange(target_pml4: usize, start_vaddr: usize, end_vaddr: usize) void {
    flushLocal(target_pml4, start_vaddr, end_vaddr);
    if (comptime builtin.os.tag != .freestanding) return;
    if (!hal.smp.isSmpReleased()) return;

    const total_cpus = hal.smp.getOnlineCpuCount();
    if (total_cpus <= 1) return;

    // Deadlock-free contention loop: service incoming IPIs/requests while waiting for lock
    while (!shootdown_lock.tryAcquire()) {
        servicePendingForCurrentCpu();
        std.atomic.spinLoopHint();
    }
    defer shootdown_lock.release();

    const my_cpu = percpu.currentCpuId();
    const my_bit = if (my_cpu < 64) (@as(u64, 1) << @intCast(my_cpu)) else 0;
    const capped: u6 = @intCast(@min(total_cpus, 63));
    const online_mask: u64 = (@as(u64, 1) << capped) - 1;
    const other_mask = online_mask & ~my_bit;
    if (other_mask == 0) return;

    req_pml4.store(target_pml4, .release);
    req_start.store(start_vaddr, .release);
    req_end.store(end_vaddr, .release);
    pending_mask.store(other_mask, .seq_cst);

    hal.smp.sendTlbShootdownIpiAllOthers();

    var spins: usize = 0;
    while (pending_mask.load(.acquire) != 0 and spins < 2_000_000) : (spins += 1) {
        if ((spins & 0xFFFF) == 0xFFFF) {
            hal.smp.sendTlbShootdownIpiAllOthers();
        }
        servicePendingForCurrentCpu();
        std.atomic.spinLoopHint();
    }
    if (pending_mask.load(.acquire) != 0) {
        pending_mask.store(0, .seq_cst);
    }
}
