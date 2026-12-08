const std = @import("std");
const builtin = @import("builtin");
const vmm = @import("vmm.zig");
const tlb = @import("tlb.zig");
const heap = @import("heap.zig");
const spinlock = @import("../sync/spinlock.zig");

pub var mm_lock: spinlock.IrqSpinLock = .init(.mm);

pub fn acquireLock() spinlock.IrqGuard {
    return mm_lock.acquire();
}

pub const USER_ADDR_MIN: usize = 0x1000;
pub const USER_ADDR_MAX: usize = 0x0000_8000_0000_0000;
pub const DEFAULT_MMAP_BASE: usize = 0x2000_0000;
pub const USER_STACK_LIMIT: usize = 0x17F0_0000;

pub const MAX_VMAS: usize = 512;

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

    pub fn isValidRange(start: usize, end: usize) bool {
        if (start >= end) return false;
        if ((start & (vmm.PAGE_SIZE - 1)) != 0) return false;
        if ((end & (vmm.PAGE_SIZE - 1)) != 0) return false;
        return start >= USER_ADDR_MIN and end <= USER_ADDR_MAX;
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

    pub fn clear(self: *VmaTable) void {
        self.count = 0;
        self.items = @splat(.{});
    }

    fn pushEntry(self: *VmaTable, entry: Vma) VmaError!void {
        if (self.count >= MAX_VMAS) return error.TableFull;
        self.items[self.count] = entry;
        self.count += 1;
    }

    fn insertAt(self: *VmaTable, idx: usize, entry: Vma) VmaError!void {
        if (self.count >= MAX_VMAS) return error.TableFull;
        var pos = self.count;
        while (pos > idx) : (pos -= 1) {
            self.items[pos] = self.items[pos - 1];
        }
        self.items[idx] = entry;
        self.count += 1;
    }

    fn removeAt(self: *VmaTable, idx: usize) void {
        var pos = idx;
        while (pos + 1 < self.count) : (pos += 1) {
            self.items[pos] = self.items[pos + 1];
        }
        self.count -= 1;
        self.items[self.count] = .{};
    }

    pub fn find(self: *VmaTable, addr: usize) ?*Vma {
        var lo: usize = 0;
        var hi: usize = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.items[mid];
            if (addr < v.start) {
                hi = mid;
            } else if (addr >= v.end) {
                lo = mid + 1;
            } else {
                return &self.items[mid];
            }
        }
        return null;
    }

    pub fn findConst(self: *const VmaTable, addr: usize) ?*const Vma {
        var lo: usize = 0;
        var hi: usize = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.items[mid];
            if (addr < v.start) {
                hi = mid;
            } else if (addr >= v.end) {
                lo = mid + 1;
            } else {
                return &self.items[mid];
            }
        }
        return null;
    }

    pub fn findByKind(self: *VmaTable, kind: VmaKind) ?*Vma {
        for (0..self.count) |i| {
            if (self.items[i].kind == kind) {
                return &self.items[i];
            }
        }
        return null;
    }

    pub fn hasOverlap(self: *const VmaTable, start: usize, end: usize) bool {
        if (start >= end) return false;
        for (self.items[0..self.count]) |v| {
            if (v.end <= start) continue;
            if (v.start >= end) break;
            return true;
        }
        return false;
    }

    pub fn isCovered(self: *const VmaTable, start: usize, end: usize) bool {
        if (start == end) return true;
        if (end < start) return false;
        var cur = start;
        for (self.items[0..self.count]) |v| {
            if (v.end <= cur) continue;
            if (v.start > cur) return false;
            cur = @min(end, v.end);
            if (cur >= end) return true;
        }
        return cur >= end;
    }

    pub fn insert(self: *VmaTable, new_vma: Vma) VmaError!void {
        if (!Vma.isValidRange(new_vma.start, new_vma.end)) return error.InvalidRange;
        if (self.count >= MAX_VMAS) return error.TableFull;

        var ins: usize = 0;
        while (ins < self.count and self.items[ins].start < new_vma.start) : (ins += 1) {}

        if (ins > 0 and self.items[ins - 1].end > new_vma.start) {
            return error.Overlap;
        }
        if (ins < self.count and self.items[ins].start < new_vma.end) {
            return error.Overlap;
        }

        var idx = self.count;
        while (idx > ins) : (idx -= 1) {
            self.items[idx] = self.items[idx - 1];
        }
        self.items[ins] = new_vma;
        self.count += 1;
    }

    fn countAfterRemove(self: *const VmaTable, start: usize, end: usize) usize {
        var cnt: usize = 0;
        for (self.items[0..self.count]) |v| {
            if (v.end <= start or v.start >= end) {
                cnt += 1;
                continue;
            }
            if (v.start < start) cnt += 1;
            if (end < v.end) cnt += 1;
        }
        return cnt;
    }

    pub fn insertOverwrite(self: *VmaTable, new_vma: Vma) VmaError!void {
        if (!Vma.isValidRange(new_vma.start, new_vma.end)) return error.InvalidRange;
        if (self.countAfterRemove(new_vma.start, new_vma.end) + 1 > MAX_VMAS) {
            return error.TableFull;
        }
        try self.removeRange(new_vma.start, new_vma.end);
        try self.insert(new_vma);
    }

    /// Inserts `new_vma`, unioning `prot` on any overlapping sub-range (used for ELF PT_LOAD boundaries).
    pub fn insertOrMergeProt(self: *VmaTable, new_vma: Vma) VmaError!void {
        if (!Vma.isValidRange(new_vma.start, new_vma.end)) return error.InvalidRange;
        // Estimate worst-case slot growth before mutating so TableFull leaves `self` untouched.
        var extra: usize = 1;
        for (self.items[0..self.count]) |ex| {
            if (ex.end <= new_vma.start or ex.start >= new_vma.end) continue;
            extra += 3;
        }
        if (self.count + extra > MAX_VMAS) return error.TableFull;

        var cursor = new_vma.start;
        while (cursor < new_vma.end) {
            var ov_idx: ?usize = null;
            for (0..self.count) |i| {
                const ex = self.items[i];
                if (ex.end <= cursor) continue;
                if (ex.start >= new_vma.end) break;
                ov_idx = i;
                break;
            }
            if (ov_idx == null) {
                var tail = new_vma;
                tail.start = cursor;
                try self.insert(tail);
                break;
            }

            const ex = self.items[ov_idx.?];
            if (cursor < ex.start) {
                var gap = new_vma;
                gap.start = cursor;
                gap.end = ex.start;
                try self.insert(gap);
                cursor = ex.start;
                continue;
            }

            const ov_end = @min(ex.end, new_vma.end);
            const merged_prot = ex.prot | new_vma.prot;
            try self.updateProtRange(cursor, ov_end, merged_prot);
            cursor = ov_end;
        }
    }

    pub fn removeRange(self: *VmaTable, start: usize, end: usize) VmaError!void {
        if (start > end or (start & (vmm.PAGE_SIZE - 1)) != 0 or (end & (vmm.PAGE_SIZE - 1)) != 0) {
            return error.InvalidRange;
        }
        if (start == end) return;
        if (self.countAfterRemove(start, end) > MAX_VMAS) return error.TableFull;

        var i: usize = 0;
        while (i < self.count) {
            const v = self.items[i];
            if (v.end <= start) {
                i += 1;
                continue;
            }
            if (v.start >= end) break;

            if (v.start < start and end < v.end) {
                var left = v;
                left.end = start;
                if (left.kind == .file_mmap) {
                    left.file_len = @min(left.file_len, start - left.start);
                }
                var right = v;
                const delta = end - v.start;
                right.start = end;
                if (right.kind == .file_mmap) {
                    right.file_offset += delta;
                    right.file_len -|= delta;
                }
                self.items[i] = left;
                try self.insertAt(i + 1, right);
                break;
            } else if (v.start < start) {
                self.items[i].end = start;
                if (v.kind == .file_mmap) {
                    self.items[i].file_len = @min(v.file_len, start - v.start);
                }
                i += 1;
            } else if (end < v.end) {
                const delta = end - v.start;
                self.items[i].start = end;
                if (v.kind == .file_mmap) {
                    self.items[i].file_offset += delta;
                    self.items[i].file_len -|= delta;
                }
                break;
            } else {
                self.removeAt(i);
            }
        }
    }

    pub fn updateProtRange(self: *VmaTable, start: usize, end: usize, new_prot: u32) VmaError!void {
        if (start > end or (start & (vmm.PAGE_SIZE - 1)) != 0 or (end & (vmm.PAGE_SIZE - 1)) != 0) {
            return error.InvalidRange;
        }
        if (start == end) return;
        if (start < USER_ADDR_MIN or end > USER_ADDR_MAX) return error.InvalidRange;
        if (!self.isCovered(start, end)) return error.UnmappedGap;

        var needed: usize = 0;
        for (self.items[0..self.count]) |v| {
            if (v.end <= start or v.start >= end) {
                needed += 1;
                continue;
            }
            if (v.start < start) needed += 1;
            needed += 1;
            if (end < v.end) needed += 1;
        }
        if (needed > MAX_VMAS) return error.TableFull;

        var i: usize = 0;
        while (i < self.count) {
            const v = self.items[i];
            if (v.end <= start) {
                i += 1;
                continue;
            }
            if (v.start >= end) break;

            if (v.start < start) {
                var left = v;
                left.end = start;
                if (left.kind == .file_mmap) {
                    left.file_len = @min(left.file_len, start - left.start);
                }
                var rest = v;
                const delta = start - v.start;
                rest.start = start;
                if (rest.kind == .file_mmap) {
                    rest.file_offset += delta;
                    rest.file_len -|= delta;
                }
                self.items[i] = left;
                try self.insertAt(i + 1, rest);
                i += 1;
                continue;
            }

            if (end < v.end) {
                var mid = v;
                mid.end = end;
                mid.prot = new_prot;
                if (mid.kind == .file_mmap) {
                    mid.file_len = @min(v.file_len, end - v.start);
                }
                var right = v;
                const delta = end - v.start;
                right.start = end;
                if (right.kind == .file_mmap) {
                    right.file_offset += delta;
                    right.file_len -|= delta;
                }
                self.items[i] = mid;
                try self.insertAt(i + 1, right);
                break;
            }

            self.items[i].prot = new_prot;
            i += 1;
        }
    }

    pub fn findFreeRegion(
        self: *const VmaTable,
        hint_start: usize,
        len: usize,
        min_vaddr: usize,
        max_vaddr: usize,
    ) ?usize {
        if (len == 0 or (len & (vmm.PAGE_SIZE - 1)) != 0) return null;
        if (min_vaddr < USER_ADDR_MIN or max_vaddr > USER_ADDR_MAX or min_vaddr >= max_vaddr) return null;
        if (len > max_vaddr - min_vaddr) return null;

        const hint_aligned = std.mem.alignForward(usize, @max(hint_start, min_vaddr), vmm.PAGE_SIZE);
        const start_cand = if (hint_aligned <= max_vaddr - len) hint_aligned else min_vaddr;

        // Pass 1: [start_cand, max_vaddr], Pass 2: [min_vaddr, max_vaddr]
        const passes = [_]usize{ start_cand, min_vaddr };
        for (passes) |pass_start| {
            var cur = pass_start;
            for (self.items[0..self.count]) |v| {
                if (v.end <= cur) continue;
                if (cur <= v.start and v.start - cur >= len) {
                    return cur;
                }
                if (v.end > cur) {
                    cur = v.end;
                }
                if (cur >= max_vaddr or len > max_vaddr - cur) break;
            }
            if (cur <= max_vaddr and len <= max_vaddr - cur) {
                return cur;
            }
        }
        return null;
    }

    pub fn cloneFrom(self: *VmaTable, src: *const VmaTable) void {
        self.clear();
        self.count = src.count;
        for (0..src.count) |i| {
            self.items[i] = src.items[i];
        }
    }
};

pub const AddressSpace = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    pml4_phys: usize = 0,
    brk_start: usize = 0,
    brk_current: usize = 0,
    next_mmap_vaddr: usize = DEFAULT_MMAP_BASE,
    vmas: VmaTable = .{},
};

var pool_alloc: ?std.mem.Allocator = null;
var spaces: std.ArrayListUnmanaged(?*AddressSpace) = .empty;

fn activeAlloc() std.mem.Allocator {
    if (pool_alloc) |a| return a;
    return heap.allocator();
}

pub fn initWithAllocator(allocator: std.mem.Allocator) void {
    deinit();
    pool_alloc = allocator;
    spaces = .empty;
}

pub fn init() void {
    initWithAllocator(heap.allocator());
}

pub fn deinit() void {
    if (pool_alloc) |alloc| {
        for (spaces.items) |slot_opt| {
            if (slot_opt) |sp| {
                alloc.destroy(sp);
            }
        }
        spaces.deinit(alloc);
        spaces = .empty;
        pool_alloc = null;
    }
}

pub fn getLocked(as_idx: usize) ?*AddressSpace {
    if (as_idx >= spaces.items.len) return null;
    const sp = spaces.items[as_idx] orelse return null;
    if (!sp.in_use) return null;
    return sp;
}

pub fn findIndexByPml4Locked(pml4_phys: usize) ?usize {
    if (pml4_phys == 0) return null;
    for (spaces.items, 0..) |slot_opt, i| {
        const sp = slot_opt orelse continue;
        if (sp.in_use and sp.pml4_phys == pml4_phys) {
            return i;
        }
    }
    return null;
}

pub fn findByPml4Locked(pml4_phys: usize) ?*AddressSpace {
    const idx = findIndexByPml4Locked(pml4_phys) orelse return null;
    return spaces.items[idx];
}

fn allocSlotLocked() ?usize {
    const alloc = activeAlloc();
    if (pool_alloc == null) pool_alloc = alloc;

    const sp = alloc.create(AddressSpace) catch return null;
    sp.* = .{
        .in_use = true,
        .ref_count = 1,
    };

    for (spaces.items, 0..) |slot_opt, i| {
        if (slot_opt == null) {
            spaces.items[i] = sp;
            return i;
        }
    }

    const idx = spaces.items.len;
    spaces.append(alloc, sp) catch {
        alloc.destroy(sp);
        return null;
    };
    return idx;
}

fn createForPml4Locked(pml4_phys: usize, brk_base: usize) ?usize {
    const idx = allocSlotLocked() orelse return null;
    const sp = spaces.items[idx].?;
    sp.pml4_phys = pml4_phys;
    sp.brk_start = brk_base;
    sp.brk_current = brk_base;
    sp.next_mmap_vaddr = DEFAULT_MMAP_BASE;
    return idx;
}

pub fn createForPml4(pml4_phys: usize, brk_base: usize) ?usize {
    const guard = mm_lock.acquire();
    defer guard.release();
    return createForPml4Locked(pml4_phys, brk_base);
}

pub fn createFresh() ?usize {
    const pml4 = vmm.createFreshUserPml4() orelse return null;
    const idx = blk: {
        const guard = mm_lock.acquire();
        defer guard.release();
        break :blk createForPml4Locked(pml4, 0);
    };
    return idx orelse {
        vmm.destroyUserPml4(pml4);
        return null;
    };
}

pub fn cloneCow(src_as_idx: usize) ?usize {
    var src_pml4: usize = 0;
    const dst_idx = blk: {
        const guard = mm_lock.acquire();
        defer guard.release();
        const src = getLocked(src_as_idx) orelse return null;
        const idx = allocSlotLocked() orelse return null;
        const dst = spaces.items[idx].?;
        const dst_pml4 = vmm.cloneUserPml4Cow(src.pml4_phys) orelse {
            activeAlloc().destroy(dst);
            spaces.items[idx] = null;
            return null;
        };
        src_pml4 = src.pml4_phys;
        dst.pml4_phys = dst_pml4;
        dst.brk_start = src.brk_start;
        dst.brk_current = src.brk_current;
        dst.next_mmap_vaddr = src.next_mmap_vaddr;
        dst.vmas.cloneFrom(&src.vmas);
        break :blk idx;
    };
    tlb.shootdownRange(src_pml4, 0, 0);
    return dst_idx;
}

pub fn retain(as_idx: usize) void {
    const guard = mm_lock.acquire();
    defer guard.release();
    const sp = getLocked(as_idx) orelse return;
    sp.ref_count += 1;
}

pub fn release(as_idx: usize) void {
    var free_sp: ?*AddressSpace = null;
    var free_pml4: usize = 0;
    {
        const guard = mm_lock.acquire();
        defer guard.release();
        const sp = getLocked(as_idx) orelse return;
        if (sp.ref_count == 0) return;
        sp.ref_count -= 1;
        if (sp.ref_count == 0) {
            free_pml4 = sp.pml4_phys;
            free_sp = sp;
            spaces.items[as_idx] = null;
        }
    }
    if (free_sp) |sp| {
        activeAlloc().destroy(sp);
        if (builtin.os.tag == .freestanding) {
            if (free_pml4 != 0 and free_pml4 != vmm.getKernelPml4Phys()) {
                std.debug.assert(vmm.readCr3() != free_pml4);
                vmm.destroyUserPml4(free_pml4);
            }
        }
    }
}

pub fn get(as_idx: usize) ?*AddressSpace {
    const guard = mm_lock.acquire();
    defer guard.release();
    return getLocked(as_idx);
}

pub fn findIndexByPml4(pml4_phys: usize) ?usize {
    const guard = mm_lock.acquire();
    defer guard.release();
    return findIndexByPml4Locked(pml4_phys);
}

pub fn findByPml4(pml4_phys: usize) ?*AddressSpace {
    const guard = mm_lock.acquire();
    defer guard.release();
    return findByPml4Locked(pml4_phys);
}
