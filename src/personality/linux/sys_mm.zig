// Linux personality virtual memory management syscalls (mmap, mprotect, munmap, brk).
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const vmm = @import("../../mm/vmm.zig");
const pmm = @import("../../mm/pmm.zig");
const vma = @import("../../mm/vma.zig");
const tlb = @import("../../mm/tlb.zig");
const uaccess = @import("../../mm/uaccess.zig");
const vfs = @import("../../fs/vfs.zig");
const uring = @import("../../io/uring.zig");
const socket = @import("../../net/socket.zig");
const af_packet = @import("../../net/af_packet.zig");
const af_xdp = @import("../../net/af_xdp.zig");
const bpf_xdp = @import("../../net/bpf_xdp.zig");
const task = @import("../../proc/task.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

pub const MAX_BRK_GROWTH: usize = 128 * 1024 * 1024; // 128 MiB max heap growth

pub var current_brk: usize = 0;
pub var initial_brk: usize = 0;

pub fn initBrk(base: usize) void {
    initial_brk = base;
    current_brk = base;
    const cur = task.currentTask();
    cur.initial_brk = base;
    cur.current_brk = base;
    if (cur.as_idx) |idx| {
        const guard = vma.acquireLock();
        defer guard.release();
        if (vma.getLocked(idx)) |sp| {
            sp.brk_start = base;
            sp.brk_current = base;
        }
    }
}

fn activeAddressSpaceLocked(as_idx: ?usize, pml4_phys: usize) ?*vma.AddressSpace {
    if (as_idx) |idx| {
        if (vma.getLocked(idx)) |sp| return sp;
    }
    return vma.findByPml4Locked(pml4_phys);
}

fn unmapRangeBatched(
    as_idx: ?usize,
    pml4_hint: usize,
    start_vaddr: usize,
    end_vaddr: usize,
    remove_vma: bool,
) vma.VmaError!usize {
    var cursor = start_vaddr;
    var removed_vma = false;
    var effective_pml4 = pml4_hint;

    while (cursor < end_vaddr or (remove_vma and !removed_vma)) {
        var freed: [64]usize = undefined;
        var freed_count: usize = 0;
        const batch_start = cursor;

        {
            const guard = vma.acquireLock();
            defer guard.release();
            if (activeAddressSpaceLocked(as_idx, pml4_hint)) |sp| {
                effective_pml4 = sp.pml4_phys;
                if (remove_vma and !removed_vma) {
                    try sp.vmas.removeRange(start_vaddr, end_vaddr);
                    removed_vma = true;
                }
            } else {
                if (remove_vma and !removed_vma) return error.UnmappedGap;
                removed_vma = true;
            }

            while (cursor < end_vaddr and freed_count < freed.len) : (cursor += vmm.PAGE_SIZE) {
                if (vmm.unmapUserPage(effective_pml4, cursor)) |old_phys| {
                    freed[freed_count] = old_phys;
                    freed_count += 1;
                }
            }
        }

        if (freed_count > 0) {
            // Shoot down peer TLBs before returning freed frames to PMM
            tlb.shootdownRange(effective_pml4, batch_start, cursor);
            for (freed[0..freed_count]) |phys| {
                pmm.decRef(phys);
            }
        }

        if (cursor >= end_vaddr and (!remove_vma or removed_vma)) break;
    }

    return effective_pml4;
}

pub fn sysBrk(new_brk: usize) usize {
    const cur_task = task.currentTask();
    var need_shrink = false;
    var shrink_from: usize = 0;
    var shrink_to: usize = 0;
    var pml4_for_shrink: usize = cur_task.pml4_phys;

    const result_brk: usize = blk: {
        const guard = vma.acquireLock();
        defer guard.release();
        const space_opt = activeAddressSpaceLocked(cur_task.as_idx, cur_task.pml4_phys);

        const init_b = if (space_opt) |sp|
            (if (sp.brk_start != 0) sp.brk_start else cur_task.initial_brk)
        else if (cur_task.initial_brk != 0)
            cur_task.initial_brk
        else
            initial_brk;

        const cur_b = if (space_opt) |sp|
            (if (sp.brk_current != 0) sp.brk_current else cur_task.current_brk)
        else if (cur_task.current_brk != 0)
            cur_task.current_brk
        else
            current_brk;

        if (new_brk == 0 or new_brk < init_b) {
            break :blk cur_b;
        }
        if (new_brk >= uaccess.USER_ADDR_MAX or new_brk > init_b + MAX_BRK_GROWTH) {
            break :blk cur_b;
        }

        const old_top = std.mem.alignForward(usize, cur_b, vmm.PAGE_SIZE);
        const new_top = std.mem.alignForward(usize, new_brk, vmm.PAGE_SIZE);

        if (space_opt) |sp| {
            pml4_for_shrink = sp.pml4_phys;
            if (new_top > old_top) {
                if (sp.vmas.hasOverlap(old_top, new_top)) {
                    break :blk cur_b;
                }
                if (sp.vmas.findByKind(.heap_brk)) |hv| {
                    if (hv.end == old_top) {
                        hv.end = new_top;
                    } else {
                        sp.vmas.insert(.{
                            .start = old_top,
                            .end = new_top,
                            .prot = @truncate(linux.PROT_READ | linux.PROT_WRITE),
                            .flags = .{ .private = true, .anonymous = true },
                            .kind = .heap_brk,
                        }) catch break :blk cur_b;
                    }
                } else {
                    sp.vmas.insert(.{
                        .start = old_top,
                        .end = new_top,
                        .prot = @truncate(linux.PROT_READ | linux.PROT_WRITE),
                        .flags = .{ .private = true, .anonymous = true },
                        .kind = .heap_brk,
                    }) catch break :blk cur_b;
                }
            } else if (new_top < old_top) {
                need_shrink = true;
                shrink_from = new_top;
                shrink_to = old_top;
            }
            sp.brk_start = init_b;
            sp.brk_current = new_brk;
        } else if (new_top > old_top) {
            const pml4 = if (cur_task.pml4_phys != 0) cur_task.pml4_phys else vmm.getKernelPml4Phys();
            var v = old_top;
            while (v < new_top) : (v += vmm.PAGE_SIZE) {
                const flags = vmm.getPteFlags(pml4, v);
                if (flags == null or (flags.? & vmm.PTE_USER) == 0) {
                    const p = pmm.allocZeroedPage() orelse break :blk cur_b;
                    if (!vmm.mapPage(pml4, v, p, vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.PTE_USER | vmm.nxFlag())) {
                        pmm.decRef(p);
                        break :blk cur_b;
                    }
                }
            }
        }

        current_brk = new_brk;
        cur_task.current_brk = new_brk;
        break :blk new_brk;
    };

    if (need_shrink) {
        _ = unmapRangeBatched(cur_task.as_idx, pml4_for_shrink, shrink_from, shrink_to, true) catch {};
    }

    return result_brk;
}

fn applyProtToPte(pml4_phys: usize, vaddr: usize, prot: usize) void {
    const pte_ptr = vmm.getLeafPtePtr(pml4_phys, vaddr) orelse return;
    const pte = pte_ptr.*;
    if ((pte & vmm.PTE_USER) == 0) return;
    if ((pte & (vmm.PTE_PRESENT | vmm.PTE_PROT_NONE)) == 0) return;

    const is_cow = (pte & vmm.PTE_COW) != 0;
    const phys_bits = pte & vmm.PTE_ADDR_MASK;
    pte_ptr.* = phys_bits | vmm.protToUserPteFlags(@truncate(prot), is_cow);
    vmm.invlpg(vaddr);
}

noinline fn handleMmap(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const addr = frame.rdi;
    const len = frame.rsi;
    const prot = frame.rdx;
    const flags = frame.r10;
    const fd = frame.r8;
    const offset = frame.r9;

    if (len == 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if ((prot & ~@as(usize, linux.PROT_READ | linux.PROT_WRITE | linux.PROT_EXEC)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }

    const is_shared = (flags & linux.MAP_SHARED) != 0;
    const is_private = (flags & linux.MAP_PRIVATE) != 0;
    if (is_shared == is_private) {
        return errno_mod.toReturn(.EINVAL);
    }

    const aligned_len = std.mem.alignForward(usize, len, vmm.PAGE_SIZE);
    if (aligned_len == 0 or aligned_len > uaccess.USER_ADDR_MAX) {
        return errno_mod.toReturn(.ENOMEM);
    }

    const is_fixed = (flags & linux.MAP_FIXED) != 0;
    const is_anon = (flags & linux.MAP_ANONYMOUS) != 0;
    if (!is_anon and (offset & (vmm.PAGE_SIZE - 1)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }

    var file_node_idx: usize = 0;
    var is_uring = false;
    var uring_phys: usize = 0;
    var sock_ring_kind: enum { none, packet, xdp } = .none;
    var sock_ring_idx: usize = 0;
    if (!is_anon) {
        if (fd >= vfs.MAX_OPEN_FILES) return errno_mod.toReturn(.EBADF);
        const f_entry = &cur_task.fd_table[fd];
        if (f_entry.kind == .IO_URING) {
            if (!is_shared or aligned_len != vmm.PAGE_SIZE) {
                return errno_mod.toReturn(.EINVAL);
            }
            uring_phys = uring.getMmapPhysPage(f_entry.node_idx, offset) catch |e| {
                return errno_mod.toReturn(e);
            };
            is_uring = true;
            file_node_idx = f_entry.node_idx;
        } else if (f_entry.kind == .SOCKET) {
            if (!is_shared) return errno_mod.toReturn(.EINVAL);
            const s_idx = if (f_entry.sock_idx != 0) f_entry.sock_idx else f_entry.node_idx;
            if (s_idx >= socket.MAX_SOCKETS or !socket.sockets[s_idx].in_use) {
                return errno_mod.toReturn(.EBADF);
            }
            if (socket.sockets[s_idx].packet_idx) |pkt_idx| {
                const total = af_packet.getMmapTotalBytes(pkt_idx) catch |e| return errno_mod.toReturn(e);
                const end_off = std.math.add(usize, offset, aligned_len) catch return errno_mod.toReturn(.EINVAL);
                if (end_off > total) return errno_mod.toReturn(.EINVAL);
                _ = af_packet.getMmapPhysPage(pkt_idx, offset) catch |e| return errno_mod.toReturn(e);
                sock_ring_kind = .packet;
                sock_ring_idx = pkt_idx;
                file_node_idx = s_idx;
            } else if (socket.sockets[s_idx].xdp_idx) |xsk_idx| {
                var off_chk: usize = 0;
                while (off_chk < aligned_len) : (off_chk += vmm.PAGE_SIZE) {
                    _ = af_xdp.getMmapPhysPage(xsk_idx, offset + off_chk) catch |e| return errno_mod.toReturn(e);
                }
                sock_ring_kind = .xdp;
                sock_ring_idx = xsk_idx;
                file_node_idx = s_idx;
            } else {
                return errno_mod.toReturn(.ENODEV);
            }
        } else if (f_entry.kind == .VFS_FILE) {
            if (bpf_xdp.isBpfFdEntry(f_entry)) {
                return errno_mod.toReturn(.ENODEV);
            }
            file_node_idx = f_entry.node_idx;
        } else {
            return errno_mod.toReturn(.EBADF);
        }
    }

    var base_vaddr: usize = 0;
    var top: usize = 0;
    var space_pml4: usize = cur_task.pml4_phys;

    {
        const guard = vma.acquireLock();
        defer guard.release();
        const space = activeAddressSpaceLocked(cur_task.as_idx, cur_task.pml4_phys) orelse {
            return errno_mod.toReturn(.ENOMEM);
        };
        space_pml4 = space.pml4_phys;

        base_vaddr = if (is_fixed and addr != 0) blk: {
            if ((addr & (vmm.PAGE_SIZE - 1)) != 0 or addr < uaccess.USER_ADDR_MIN) {
                return errno_mod.toReturn(.EINVAL);
            }
            break :blk addr;
        } else blk: {
            if (is_fixed and addr == 0) {
                return errno_mod.toReturn(.EINVAL);
            }
            const hint = if (addr >= uaccess.USER_ADDR_MIN and (addr & (vmm.PAGE_SIZE - 1)) == 0)
                addr
            else
                space.next_mmap_vaddr;
            break :blk space.vmas.findFreeRegion(hint, aligned_len, vma.DEFAULT_MMAP_BASE, uaccess.USER_ADDR_MAX) orelse {
                return errno_mod.toReturn(.ENOMEM);
            };
        };

        if (base_vaddr < uaccess.USER_ADDR_MIN) {
            return errno_mod.toReturn(.EINVAL);
        }
        top = std.math.add(usize, base_vaddr, aligned_len) catch return errno_mod.toReturn(.ENOMEM);
        if (top > uaccess.USER_ADDR_MAX) {
            return errno_mod.toReturn(.ENOMEM);
        }

        const vma_entry = vma.Vma{
            .start = base_vaddr,
            .end = top,
            .prot = @truncate(prot),
            .flags = .{
                .shared = is_shared,
                .private = is_private,
                .anonymous = is_anon,
                .grows_down = false,
            },
            .kind = if (is_anon) .anon_mmap else .file_mmap,
            .file_node_idx = file_node_idx,
            .file_offset = if (!is_anon) offset else 0,
            .file_len = if (!is_anon) len else 0,
        };

        if (is_fixed) {
            space.vmas.insertOverwrite(vma_entry) catch return errno_mod.toReturn(.ENOMEM);
        } else {
            space.vmas.insert(vma_entry) catch return errno_mod.toReturn(.ENOMEM);
            space.next_mmap_vaddr = top;
            cur_task.next_mmap_vaddr = top;
        }
    }

    if (is_fixed) {
        _ = unmapRangeBatched(cur_task.as_idx, space_pml4, base_vaddr, top, false) catch {};
    }

    if (sock_ring_kind != .none) {
        {
            const guard = vma.acquireLock();
            defer guard.release();
            const pte_flags = vmm.protToUserPteFlags(@truncate(prot), false);
            var page_off: usize = 0;
            while (page_off < aligned_len) : (page_off += vmm.PAGE_SIZE) {
                const phys = switch (sock_ring_kind) {
                    .packet => af_packet.getMmapPhysPage(sock_ring_idx, offset + page_off) catch return errno_mod.toReturn(.EINVAL),
                    .xdp => af_xdp.getMmapPhysPage(sock_ring_idx, offset + page_off) catch return errno_mod.toReturn(.EINVAL),
                    .none => unreachable,
                };
                pmm.incRef(phys);
                if (!vmm.mapPage(space_pml4, base_vaddr + page_off, phys, pte_flags)) {
                    pmm.decRef(phys);
                    return errno_mod.toReturn(.ENOMEM);
                }
            }
        }
        tlb.shootdownRange(space_pml4, base_vaddr, top);
        return @intCast(base_vaddr);
    }

    if (is_uring) {
        {
            const guard = vma.acquireLock();
            defer guard.release();
            pmm.incRef(uring_phys);
            if (!vmm.mapPage(space_pml4, base_vaddr, uring_phys, vmm.protToUserPteFlags(@truncate(prot), false))) {
                pmm.decRef(uring_phys);
                return errno_mod.toReturn(.ENOMEM);
            }
        }
        tlb.shootdownRange(space_pml4, base_vaddr, top);
        return @intCast(base_vaddr);
    }

    if (!is_anon) {
        {
            const guard = vma.acquireLock();
            defer guard.release();
            var pv = base_vaddr;
            while (pv < top) : (pv += vmm.PAGE_SIZE) {
                const p = pmm.allocZeroedPage() orelse return errno_mod.toReturn(.ENOMEM);
                if (!vmm.mapPage(space_pml4, pv, p, vmm.PTE_PRESENT | vmm.PTE_WRITABLE | vmm.PTE_USER)) {
                    pmm.decRef(p);
                    return errno_mod.toReturn(.ENOMEM);
                }
            }
        }

        var kchunk: [4096]u8 = undefined;
        var copied: usize = 0;
        while (copied < len) {
            const want = @min(kchunk.len, len - copied);
            const got = vfs.readNodeChunk(file_node_idx, offset + copied, kchunk[0..want]);
            if (got == 0) break;
            uaccess.copyToUserIn(space_pml4, base_vaddr + copied, kchunk[0..got]) catch {
                return errno_mod.toReturn(.EFAULT);
            };
            copied += got;
        }

        {
            const guard = vma.acquireLock();
            defer guard.release();
            var rp = base_vaddr;
            while (rp < top) : (rp += vmm.PAGE_SIZE) {
                applyProtToPte(space_pml4, rp, prot);
            }
        }
        tlb.shootdownRange(space_pml4, base_vaddr, top);
    }

    return @intCast(base_vaddr);
}

noinline fn handleMprotect(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const addr = frame.rdi;
    const len = frame.rsi;
    const prot = frame.rdx;

    if ((addr & (vmm.PAGE_SIZE - 1)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if ((prot & ~@as(usize, linux.PROT_READ | linux.PROT_WRITE | linux.PROT_EXEC)) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (len == 0) {
        return 0;
    }

    const aligned_len = std.mem.alignForward(usize, len, vmm.PAGE_SIZE);
    if (aligned_len == 0 or addr < uaccess.USER_ADDR_MIN) {
        return errno_mod.toReturn(.ENOMEM);
    }
    const top = std.math.add(usize, addr, aligned_len) catch return errno_mod.toReturn(.ENOMEM);
    if (top > uaccess.USER_ADDR_MAX) {
        return errno_mod.toReturn(.ENOMEM);
    }

    const space_pml4: usize = blk: {
        const guard = vma.acquireLock();
        defer guard.release();
        const space = activeAddressSpaceLocked(cur_task.as_idx, cur_task.pml4_phys) orelse {
            return errno_mod.toReturn(.ENOMEM);
        };
        space.vmas.updateProtRange(addr, top, @truncate(prot)) catch return errno_mod.toReturn(.ENOMEM);

        var pv = addr;
        while (pv < top) : (pv += vmm.PAGE_SIZE) {
            applyProtToPte(space.pml4_phys, pv, prot);
        }
        break :blk space.pml4_phys;
    };

    tlb.shootdownRange(space_pml4, addr, top);
    return 0;
}

noinline fn handleMunmap(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const addr = frame.rdi;
    const len = frame.rsi;

    if ((addr & (vmm.PAGE_SIZE - 1)) != 0 or len == 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    const aligned_len = std.mem.alignForward(usize, len, vmm.PAGE_SIZE);
    if (aligned_len == 0 or addr < uaccess.USER_ADDR_MIN) {
        return errno_mod.toReturn(.EINVAL);
    }
    const top = std.math.add(usize, addr, aligned_len) catch return errno_mod.toReturn(.EINVAL);
    if (top > uaccess.USER_ADDR_MAX) {
        return errno_mod.toReturn(.EINVAL);
    }

    _ = unmapRangeBatched(cur_task.as_idx, cur_task.pml4_phys, addr, top, true) catch {
        return errno_mod.toReturn(.ENOMEM);
    };
    return 0;
}

noinline fn handleMadvise(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const addr = frame.rdi;
    const len = frame.rsi;
    const advice = frame.rdx;

    if ((addr & (vmm.PAGE_SIZE - 1)) != 0 or advice > 25) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (len == 0) return 0;
    if (addr < uaccess.USER_ADDR_MIN) return errno_mod.toReturn(.ENOMEM);
    const aligned_len = std.mem.alignForward(usize, len, vmm.PAGE_SIZE);
    if (aligned_len == 0) return errno_mod.toReturn(.ENOMEM);
    const top = std.math.add(usize, addr, aligned_len) catch return errno_mod.toReturn(.ENOMEM);
    if (top > uaccess.USER_ADDR_MAX) return errno_mod.toReturn(.ENOMEM);

    if (advice == linux.MADV_DONTNEED) {
        const can_discard = blk: {
            const guard = vma.acquireLock();
            defer guard.release();
            const sp = activeAddressSpaceLocked(cur_task.as_idx, cur_task.pml4_phys) orelse break :blk false;
            var pv = addr;
            while (pv < top) : (pv += vmm.PAGE_SIZE) {
                const v = sp.vmas.findConst(pv) orelse break :blk false;
                if (!v.flags.private or !v.flags.anonymous) break :blk false;
                if (v.kind != .anon_mmap and v.kind != .heap_brk) break :blk false;
            }
            break :blk true;
        };
        if (can_discard) {
            _ = unmapRangeBatched(cur_task.as_idx, cur_task.pml4_phys, addr, top, false) catch {};
        }
    }
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return switch (num) {
        linux.SYS_BRK => .{ .ret = @intCast(sysBrk(frame.rdi)) },
        linux.SYS_MMAP => .{ .ret = handleMmap(frame) },
        linux.SYS_MPROTECT => .{ .ret = handleMprotect(frame) },
        linux.SYS_MUNMAP => .{ .ret = handleMunmap(frame) },
        linux.SYS_MADVISE => .{ .ret = handleMadvise(frame) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
