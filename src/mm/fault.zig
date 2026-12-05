// x86_64 Page Fault (#PF) resolver and uaccess demand/CoW fault handler.
const std = @import("std");
const hal = @import("../arch/hal.zig");
const linux = @import("../uapi/linux.zig");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");
const vma = @import("vma.zig");
const tlb = @import("tlb.zig");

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

const FaultResolveResult = struct {
    ok: bool = false,
    shootdown: bool = false,
    old_phys: usize = 0,
};

pub inline fn readCr2() usize {
    return hal.mmu.readFaultAddress();
}

fn breakCowPageLocked(pml4_phys: usize, page_vaddr: usize) FaultResolveResult {
    std.debug.assert((page_vaddr & (vmm.PAGE_SIZE - 1)) == 0);
    const pte_ptr = vmm.getLeafPtePtr(pml4_phys, page_vaddr) orelse return .{};
    const pte = pte_ptr.*;
    if ((pte & vmm.PTE_PRESENT) == 0 or (pte & vmm.PTE_USER) == 0 or (pte & vmm.PTE_COW) == 0) {
        return .{};
    }

    const old_phys: usize = @intCast(pte & vmm.PTE_ADDR_MASK);
    if (pmm.getRefCount(old_phys) <= 1) {
        pte_ptr.* = (pte & ~vmm.PTE_COW) | vmm.PTE_WRITABLE;
        vmm.invlpg(page_vaddr);
        return .{ .ok = true, .shootdown = true, .old_phys = 0 };
    }

    const new_phys = pmm.allocZeroedPage() orelse return .{};
    const src_slice = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(old_phys)))[0..vmm.PAGE_SIZE];
    const dst_slice = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(new_phys)))[0..vmm.PAGE_SIZE];
    @memcpy(dst_slice, src_slice);

    const preserved_flags = ((pte & vmm.PTE_FLAGS_MASK) & ~vmm.PTE_COW) | vmm.PTE_WRITABLE | vmm.PTE_PRESENT | vmm.PTE_USER;
    pte_ptr.* = (@as(u64, new_phys) & vmm.PTE_ADDR_MASK) | preserved_flags;
    vmm.invlpg(page_vaddr);
    // Return old_phys so caller drops mm_lock -> shoots down peer TLBs -> decRefs old_phys
    return .{ .ok = true, .shootdown = true, .old_phys = old_phys };
}

pub fn breakCowPage(pml4_phys: usize, page_vaddr: usize) bool {
    const res = blk: {
        const guard = vma.acquireLock();
        defer guard.release();
        break :blk breakCowPageLocked(pml4_phys, page_vaddr);
    };
    if (!res.ok) return false;
    if (res.shootdown) {
        tlb.shootdownRange(pml4_phys, page_vaddr, page_vaddr + vmm.PAGE_SIZE);
    }
    if (res.old_phys != 0) {
        pmm.decRef(res.old_phys);
    }
    return true;
}

fn resolveUserPageInSpaceLocked(
    space: *vma.AddressSpace,
    pml4_phys: usize,
    page_vaddr: usize,
    is_write: bool,
    is_exec: bool,
) FaultResolveResult {
    if (page_vaddr < vma.USER_ADDR_MIN or page_vaddr >= vma.USER_ADDR_MAX) {
        return .{};
    }

    if (vmm.getLeafPtePtr(pml4_phys, page_vaddr)) |pte_ptr| {
        const pte = pte_ptr.*;
        if ((pte & vmm.PTE_USER) != 0 and (pte & vmm.PTE_PROT_NONE) != 0 and (pte & vmm.PTE_PRESENT) == 0) {
            return .{};
        }
        if ((pte & vmm.PTE_PRESENT) != 0 and (pte & vmm.PTE_USER) != 0) {
            if (is_exec and (pte & vmm.PTE_NO_EXECUTE) != 0) return .{};
            if (is_write and (pte & vmm.PTE_COW) != 0) {
                const v = space.vmas.findConst(page_vaddr) orelse return .{};
                if ((v.prot & linux.PROT_WRITE) == 0) return .{};
                if (v.flags.shared) {
                    pte_ptr.* = (pte & ~vmm.PTE_COW) | vmm.PTE_WRITABLE;
                    vmm.invlpg(page_vaddr);
                    return .{ .ok = true, .shootdown = true };
                }
                return breakCowPageLocked(pml4_phys, page_vaddr);
            }
            // Another SMP thread already broke CoW or mapped the page while this CPU entered #PF
            if ((!is_write or (pte & vmm.PTE_WRITABLE) != 0) and (!is_exec or (pte & vmm.PTE_NO_EXECUTE) == 0)) {
                vmm.invlpg(page_vaddr);
                return .{ .ok = true };
            }
            return .{};
        }
    }

    // Demand paging: VMA already covers page_vaddr
    if (space.vmas.findConst(page_vaddr)) |v| {
        if (is_exec) {
            if ((v.prot & linux.PROT_EXEC) == 0) return .{};
        } else if (is_write) {
            if ((v.prot & linux.PROT_WRITE) == 0) return .{};
        } else {
            if ((v.prot & (linux.PROT_READ | linux.PROT_EXEC)) == 0) return .{};
        }
        const phys = pmm.allocZeroedPage() orelse return .{};
        const flags = vmm.protToUserPteFlags(v.prot, false);
        if (!vmm.mapPage(pml4_phys, page_vaddr, phys, flags)) {
            pmm.decRef(phys);
            return .{};
        }
        return .{ .ok = true };
    }

    // Automatic downward user stack growth within [USER_STACK_LIMIT, stack_vma.start)
    if (space.vmas.findByKind(.user_stack)) |stack_vma| {
        if (!is_exec and
            stack_vma.flags.grows_down and
            page_vaddr < stack_vma.start and
            page_vaddr >= vma.USER_STACK_LIMIT)
        {
            if (space.brk_start < stack_vma.start) {
                const aligned_brk = std.mem.alignForward(usize, space.brk_current, vmm.PAGE_SIZE);
                if (page_vaddr < aligned_brk + vmm.PAGE_SIZE) return .{};
            }
            if (space.vmas.hasOverlap(page_vaddr, stack_vma.start)) return .{};

            const old_start = stack_vma.start;
            stack_vma.start = page_vaddr;

            const phys = pmm.allocZeroedPage() orelse {
                stack_vma.start = old_start;
                return .{};
            };
            if (!vmm.mapPage(pml4_phys, page_vaddr, phys, vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.PTE_USER | vmm.nxFlag())) {
                pmm.decRef(phys);
                stack_vma.start = old_start;
                return .{};
            }
            return .{ .ok = true };
        }
    }

    return .{};
}

fn resolveUserPage(
    as_idx: ?usize,
    pml4_phys: usize,
    page_vaddr: usize,
    is_write: bool,
    is_exec: bool,
) bool {
    const res = blk: {
        const guard = vma.acquireLock();
        defer guard.release();
        const space = (if (as_idx) |idx| vma.getLocked(idx) else vma.findByPml4Locked(pml4_phys)) orelse {
            return false;
        };
        break :blk resolveUserPageInSpaceLocked(space, pml4_phys, page_vaddr, is_write, is_exec);
    };
    if (!res.ok) return false;
    if (res.shootdown) {
        tlb.shootdownRange(pml4_phys, page_vaddr, page_vaddr + vmm.PAGE_SIZE);
    }
    if (res.old_phys != 0) {
        pmm.decRef(res.old_phys);
    }
    return true;
}

pub fn handlePageFault(
    as_idx: ?usize,
    pml4_phys: usize,
    error_code: u64,
    is_user_cs: bool,
    cr2: usize,
) FaultAction {
    if ((error_code & PF_USER) == 0 or (error_code & PF_RSVD) != 0 or !is_user_cs) {
        return .kernel_panic;
    }
    if (cr2 < vma.USER_ADDR_MIN or cr2 >= vma.USER_ADDR_MAX) {
        return .sigsegv;
    }
    const page_vaddr = cr2 & ~@as(usize, vmm.PAGE_SIZE - 1);
    const is_write = (error_code & PF_WRITE) != 0;
    const is_exec = (error_code & PF_INSTR) != 0;
    if (resolveUserPage(as_idx, pml4_phys, page_vaddr, is_write, is_exec)) {
        return .resolved;
    }
    return .sigsegv;
}

pub fn resolveKernelUserAccess(
    as_idx: ?usize,
    pml4_phys: usize,
    page_vaddr: usize,
    is_write: bool,
) bool {
    return resolveUserPage(as_idx, pml4_phys, page_vaddr & ~@as(usize, vmm.PAGE_SIZE - 1), is_write, false);
}

pub fn resolveKernelUserAccessByPml4(
    pml4_phys: usize,
    page_vaddr: usize,
    is_write: bool,
) bool {
    return resolveKernelUserAccess(null, pml4_phys, page_vaddr, is_write);
}
