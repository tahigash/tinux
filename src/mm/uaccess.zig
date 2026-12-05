// Audited Framekernel user-memory access (uaccess) TCB boundary.
// All kernel reads/writes across Ring 3 pointers flow through this module.
const std = @import("std");
const builtin = @import("builtin");
const vmm = @import("vmm.zig");
const fault = @import("fault.zig");
const hal = @import("../arch/hal.zig");
const cpu_sec = hal.sec;

const asm_uaccess = if (builtin.os.tag == .freestanding) struct {
    extern fn uaccessCopyRaw(dst: [*]u8, src: [*]const u8, len: usize, use_smap: u8) callconv(.c) usize;
} else struct {};

pub const USER_ADDR_MIN: usize = 0x1000;
pub const USER_ADDR_MAX: usize = 0x0000_8000_0000_0000;
pub const MAX_USER_CSTRING_LEN: usize = 4096;

pub const AccessMode = enum {
    read,
    write,
};

pub const AccessError = error{
    EFAULT,
    ENAMETOOLONG,
};

pub const PageRange = struct {
    first_page: usize,
    last_page: usize,
};

pub const PageFlagsLookupFn = *const fn (ctx: usize, page_vaddr: usize) ?u64;

/// Checks canonical lower-half bounds and arithmetic overflow without hardware access.
/// POSIX allows zero-length operations without dereferencing user pointers.
pub inline fn validateRangeBounds(addr: usize, len: usize) bool {
    if (len == 0) return true;
    if (addr < USER_ADDR_MIN or addr >= USER_ADDR_MAX) return false;
    const end_addr = std.math.add(usize, addr, len - 1) catch return false;
    return end_addr < USER_ADDR_MAX;
}

/// Computes the inclusive 4 KiB page range covered by `[addr, addr + len)`.
pub inline fn pageRange(addr: usize, len: usize) ?PageRange {
    if (len == 0 or !validateRangeBounds(addr, len)) return null;
    const page_mask = ~@as(usize, vmm.PAGE_SIZE - 1);
    const end_addr = addr + (len - 1);
    return .{
        .first_page = addr & page_mask,
        .last_page = end_addr & page_mask,
    };
}

/// Validates page permissions across `[addr, addr + len)` using an injected lookup callback.
pub fn validatePagesWith(
    addr: usize,
    len: usize,
    mode: AccessMode,
    ctx: usize,
    lookup_flags: PageFlagsLookupFn,
) bool {
    if (len == 0) return true;
    const range = pageRange(addr, len) orelse return false;
    var page = range.first_page;
    while (true) {
        const flags = lookup_flags(ctx, page) orelse return false;
        if ((flags & vmm.PTE_PRESENT) == 0) return false;
        if ((flags & vmm.PTE_USER) == 0) return false;
        if (mode == .write and (flags & vmm.PTE_WRITABLE) == 0) return false;
        if (page == range.last_page) break;
        page += vmm.PAGE_SIZE;
    }
    return true;
}

fn ensurePageAccess(pml4_phys: usize, page_vaddr: usize, mode: AccessMode) bool {
    if (vmm.getPteFlags(pml4_phys, page_vaddr)) |flags| {
        if ((flags & vmm.PTE_PRESENT) != 0 and (flags & vmm.PTE_USER) != 0) {
            if (mode == .read or (flags & vmm.PTE_WRITABLE) != 0) {
                return true;
            }
        }
    }
    return fault.resolveKernelUserAccessByPml4(pml4_phys, page_vaddr, mode == .write);
}

/// Validates a user virtual range in the specified address space (resolving lazy/CoW pages if legal).
pub fn validateUserRangeIn(pml4_phys: usize, addr: usize, len: usize, mode: AccessMode) bool {
    if (len == 0) return true;
    const range = pageRange(addr, len) orelse return false;
    var page = range.first_page;
    while (true) {
        if (!ensurePageAccess(pml4_phys, page, mode)) return false;
        if (page == range.last_page) break;
        page += vmm.PAGE_SIZE;
    }
    return true;
}

/// Validates a user virtual range against the currently active CR3 page tables.
pub fn validateUserRange(addr: usize, len: usize, mode: AccessMode) bool {
    if (len == 0) return true;
    if (!validateRangeBounds(addr, len)) return false;
    return validateUserRangeIn(vmm.readCr3(), addr, len, mode);
}

pub inline fn validateUserRead(addr: usize, len: usize) bool {
    return validateUserRange(addr, len, .read);
}

pub inline fn validateUserWrite(addr: usize, len: usize) bool {
    return validateUserRange(addr, len, .write);
}

/// Copies `dst.len` bytes from validated user virtual memory into `dst`.
pub fn copyFromUser(dst: []u8, user_ptr: usize) AccessError!void {
    if (dst.len == 0) return;
    const pml4 = vmm.readCr3();
    if (!validateUserRangeIn(pml4, user_ptr, dst.len, .read)) {
        return error.EFAULT;
    }
    if (comptime builtin.os.tag == .freestanding) {
        const smap_flag: u8 = if (cpu_sec.isSmapEnabled()) 1 else 0;
        const src_ptr = @as([*]const u8, @ptrFromInt(user_ptr));
        if (asm_uaccess.uaccessCopyRaw(dst.ptr, src_ptr, dst.len, smap_flag) != 0) {
            return error.EFAULT;
        }
        return;
    }
    var copied: usize = 0;
    while (copied < dst.len) {
        const curr_vaddr = user_ptr + copied;
        const page_off = curr_vaddr & (vmm.PAGE_SIZE - 1);
        const chunk = @min(dst.len - copied, vmm.PAGE_SIZE - page_off);
        const phys = vmm.translate(pml4, curr_vaddr) orelse return error.EFAULT;
        const src_bytes = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(phys)))[0..chunk];
        @memcpy(dst[copied .. copied + chunk], src_bytes);
        copied += chunk;
    }
}

/// Copies `src` into validated writable user memory in `pml4_phys`.
pub fn copyToUserIn(pml4_phys: usize, user_ptr: usize, src: []const u8) AccessError!void {
    if (src.len == 0) return;
    if (!validateUserRangeIn(pml4_phys, user_ptr, src.len, .write)) {
        return error.EFAULT;
    }
    if (comptime builtin.os.tag == .freestanding) {
        if (pml4_phys == vmm.readCr3()) {
            const smap_flag: u8 = if (cpu_sec.isSmapEnabled()) 1 else 0;
            const dst_ptr = @as([*]u8, @ptrFromInt(user_ptr));
            if (asm_uaccess.uaccessCopyRaw(dst_ptr, src.ptr, src.len, smap_flag) != 0) {
                return error.EFAULT;
            }
            return;
        }
    }
    var copied: usize = 0;
    while (copied < src.len) {
        const curr_vaddr = user_ptr + copied;
        const page_off = curr_vaddr & (vmm.PAGE_SIZE - 1);
        const chunk = @min(src.len - copied, vmm.PAGE_SIZE - page_off);
        const phys = vmm.translate(pml4_phys, curr_vaddr) orelse return error.EFAULT;
        const dst_bytes = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(phys)))[0..chunk];
        @memcpy(dst_bytes, src[copied .. copied + chunk]);
        copied += chunk;
    }
}

/// Copies `src` into validated writable user memory of the active task.
pub fn copyToUser(user_ptr: usize, src: []const u8) AccessError!void {
    if (src.len == 0) return;
    const pml4 = vmm.readCr3();
    return copyToUserIn(pml4, user_ptr, src);
}

/// Safely reads an arbitrary `T` value from user space without assuming alignment.
pub fn readStruct(comptime T: type, user_ptr: usize) AccessError!T {
    var val: T = undefined;
    try copyFromUser(std.mem.asBytes(&val), user_ptr);
    return val;
}

/// Safely writes an arbitrary `T` value into `pml4_phys` user space without assuming alignment.
pub fn writeStructIn(comptime T: type, pml4_phys: usize, user_ptr: usize, val: *const T) AccessError!void {
    return copyToUserIn(pml4_phys, user_ptr, std.mem.asBytes(val));
}

/// Safely writes an arbitrary `T` value into active user space without assuming alignment.
pub fn writeStruct(comptime T: type, user_ptr: usize, val: *const T) AccessError!void {
    return copyToUser(user_ptr, std.mem.asBytes(val));
}

/// Copies a NUL-terminated string from user space into `out_buf` (excluding trailing NUL).
pub fn copyCString(user_ptr: usize, out_buf: []u8) AccessError![]const u8 {
    if (user_ptr < USER_ADDR_MIN or user_ptr >= USER_ADDR_MAX) return error.EFAULT;
    const pml4 = vmm.readCr3();
    var len: usize = 0;
    var cached_page: usize = 0;
    var cached_phys_page: usize = 0;
    var has_cached = false;

    while (len < out_buf.len) : (len += 1) {
        const curr_addr = std.math.add(usize, user_ptr, len) catch return error.EFAULT;
        if (curr_addr >= USER_ADDR_MAX) return error.EFAULT;
        const page = curr_addr & ~@as(usize, vmm.PAGE_SIZE - 1);
        if (!has_cached or page != cached_page) {
            if (!ensurePageAccess(pml4, page, .read)) return error.EFAULT;
            cached_phys_page = vmm.translate(pml4, page) orelse return error.EFAULT;
            cached_page = page;
            has_cached = true;
        }
        const byte_off = curr_addr & (vmm.PAGE_SIZE - 1);
        const ch = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(cached_phys_page)))[byte_off];
        if (ch == 0) {
            return out_buf[0..len];
        }
        out_buf[len] = ch;
    }
    return error.ENAMETOOLONG;
}

/// Reads a bounded printable ASCII preview of a user string for strace diagnostics (non-mutating).
pub fn copyCStringPreview(user_ptr: usize, out_buf: *[64]u8) []const u8 {
    if (user_ptr < USER_ADDR_MIN or user_ptr >= USER_ADDR_MAX) return "<bad-ptr>";
    const pml4 = vmm.readCr3();
    var len: usize = 0;
    var cached_page: usize = 0;
    var cached_phys_page: usize = 0;
    var has_cached = false;

    while (len < out_buf.len) : (len += 1) {
        const curr_addr = std.math.add(usize, user_ptr, len) catch break;
        if (curr_addr >= USER_ADDR_MAX) break;
        const page = curr_addr & ~@as(usize, vmm.PAGE_SIZE - 1);
        if (!has_cached or page != cached_page) {
            const flags = vmm.getPteFlags(pml4, page) orelse {
                if (len == 0) return "<bad-ptr>";
                break;
            };
            if ((flags & vmm.PTE_PRESENT) == 0 or (flags & vmm.PTE_USER) == 0) {
                if (len == 0) return "<bad-ptr>";
                break;
            }
            cached_phys_page = vmm.translate(pml4, page) orelse {
                if (len == 0) return "<bad-ptr>";
                break;
            };
            cached_page = page;
            has_cached = true;
        }
        const byte_off = curr_addr & (vmm.PAGE_SIZE - 1);
        const b = @as([*]const u8, @ptrFromInt(vmm.physToKernelVirt(cached_phys_page)))[byte_off];
        if (b == 0) break;
        out_buf[len] = if (b >= 0x20 and b < 0x7F) b else '.';
    }
    return out_buf[0..len];
}

/// Copies a NUL-terminated array of user C-string pointers into a caller-owned pool.
pub fn copyCStringArray(
    array_ptr: usize,
    out_items: [][]const u8,
    pool_buf: []u8,
    pool_used: *usize,
) AccessError![]const []const u8 {
    if (array_ptr == 0) return out_items[0..0];
    var cnt: usize = 0;
    while (cnt < out_items.len) : (cnt += 1) {
        const elem_off = std.math.mul(usize, cnt, @sizeOf(usize)) catch return error.EFAULT;
        const entry_addr = std.math.add(usize, array_ptr, elem_off) catch return error.EFAULT;
        const str_ptr = try readStruct(usize, entry_addr);
        if (str_ptr == 0) break;
        if (pool_used.* >= pool_buf.len) return error.ENAMETOOLONG;
        const copied = try copyCString(str_ptr, pool_buf[pool_used.*..]);
        out_items[cnt] = copied;
        pool_used.* += copied.len;
    }
    return out_items[0..cnt];
}
