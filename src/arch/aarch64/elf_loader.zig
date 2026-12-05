// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet AArch64 static ELF64 loader (EM_AARCH64=183) with SVR4 newc stack builder.

const std = @import("std");
const mmu = @import("mmu.zig");

pub const EM_AARCH64: u16 = 183;
pub const ET_EXEC: u16 = 2;
pub const ET_DYN: u16 = 3;
pub const PT_LOAD: u32 = 1;
pub const PT_PHDR: u32 = 6;

pub const PF_X: u32 = 1 << 0;
pub const PF_W: u32 = 1 << 1;
pub const PF_R: u32 = 1 << 2;

pub const MAIN_PIE_LOAD_BIAS: usize = 0x1100_0000;
pub const USER_STACK_BOTTOM: usize = 0x17F8_0000;
pub const USER_STACK_PAGES: usize = 16; // 64 KiB
pub const USER_STACK_TOP: usize = USER_STACK_BOTTOM + USER_STACK_PAGES * mmu.PAGE_SIZE;

// System V / Linux AArch64 auxv tags
pub const AT_NULL: u64 = 0;
pub const AT_PHDR: u64 = 3;
pub const AT_PHENT: u64 = 4;
pub const AT_PHNUM: u64 = 5;
pub const AT_PAGESZ: u64 = 6;
pub const AT_BASE: u64 = 7;
pub const AT_ENTRY: u64 = 9;
pub const AT_UID: u64 = 11;
pub const AT_EUID: u64 = 12;
pub const AT_GID: u64 = 13;
pub const AT_EGID: u64 = 14;
pub const AT_HWCAP: u64 = 16;
pub const AT_CLKTCK: u64 = 17;
pub const AT_SECURE: u64 = 23;
pub const AT_RANDOM: u64 = 25;
pub const AT_EXECFN: u64 = 31;

pub const Elf64_Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const Elf64_Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

pub const LoadedImage = struct {
    l0_phys: usize,
    entry_pc: usize,
    user_sp: usize,
    initial_brk: usize,
};

pub fn isAllowedUserVaddr(vaddr: usize) bool {
    if (vaddr < 0x1000 or vaddr >= 0x4000_0000) return false;
    if (vaddr >= mmu.MMIO_START and vaddr < mmu.MMIO_END) return false;
    return true;
}

fn writeToUser(l0_phys: usize, vaddr: usize, data: []const u8) bool {
    var written: usize = 0;
    while (written < data.len) {
        const va = vaddr + written;
        const page_off = va & (mmu.PAGE_SIZE - 1);
        const chunk = @min(data.len - written, mmu.PAGE_SIZE - page_off);
        const pa = mmu.translate(l0_phys, va) orelse return false;
        const dst = @as([*]u8, @ptrFromInt(mmu.physToVirt(pa)))[0..chunk];
        @memcpy(dst, data[written .. written + chunk]);
        written += chunk;
    }
    return true;
}

pub fn loadStaticElf(elf_bytes: []const u8, argv0: []const u8) ?LoadedImage {
    if (elf_bytes.len < @sizeOf(Elf64_Ehdr)) return null;
    const ehdr = @as(*align(1) const Elf64_Ehdr, @ptrCast(elf_bytes.ptr));
    if (!std.mem.eql(u8, ehdr.e_ident[0..4], "\x7FELF")) return null;
    if (ehdr.e_ident[4] != 2 or ehdr.e_ident[5] != 1) return null; // ELF64 LSB
    if (ehdr.e_machine != EM_AARCH64) return null;
    if (ehdr.e_type != ET_EXEC and ehdr.e_type != ET_DYN) return null;
    if (ehdr.e_phentsize < @sizeOf(Elf64_Phdr)) return null;

    const bias: usize = if (ehdr.e_type == ET_DYN) MAIN_PIE_LOAD_BIAS else 0;
    const l0_phys = mmu.createUserL0() orelse return null;

    var max_vaddr: usize = 0x0040_0000;
    var phdr_vaddr: u64 = 0;

    var i: usize = 0;
    while (i < ehdr.e_phnum) : (i += 1) {
        const ph_off = @as(usize, @intCast(ehdr.e_phoff)) + i * ehdr.e_phentsize;
        if (ph_off + @sizeOf(Elf64_Phdr) > elf_bytes.len) return null;
        const ph = @as(*align(1) const Elf64_Phdr, @ptrCast(elf_bytes.ptr + ph_off));

        if (ph.p_type == PT_PHDR) {
            phdr_vaddr = ph.p_vaddr + bias;
        }
        if (ph.p_type != PT_LOAD or ph.p_memsz == 0) continue;

        const seg_vaddr = @as(usize, @intCast(ph.p_vaddr)) + bias;
        const seg_memsz = @as(usize, @intCast(ph.p_memsz));
        const seg_filesz = @as(usize, @intCast(ph.p_filesz));
        const seg_offset = @as(usize, @intCast(ph.p_offset));
        if (seg_offset + seg_filesz > elf_bytes.len) return null;

        if (phdr_vaddr == 0 and ph.p_offset <= ehdr.e_phoff and
            ehdr.e_phoff < ph.p_offset + ph.p_filesz)
        {
            phdr_vaddr = seg_vaddr + (ehdr.e_phoff - ph.p_offset);
        }

        const page_start = seg_vaddr & ~@as(usize, mmu.PAGE_SIZE - 1);
        const page_end = std.mem.alignForward(usize, seg_vaddr + seg_memsz, mmu.PAGE_SIZE);
        if (!isAllowedUserVaddr(page_start) or !isAllowedUserVaddr(page_end - 1)) return null;

        const writable = (ph.p_flags & PF_W) != 0;
        const executable = (ph.p_flags & PF_X) != 0;

        var va = page_start;
        while (va < page_end) : (va += mmu.PAGE_SIZE) {
            const pa = mmu.translate(l0_phys, va) orelse blk: {
                const new_pa = mmu.allocZeroedPage() orelse return null;
                if (!mmu.mapUserPage(l0_phys, va, new_pa, true, executable)) return null;
                break :blk new_pa;
            };
            // Copy overlapping segment bytes
            const va_end = va + mmu.PAGE_SIZE;
            const seg_file_end = seg_vaddr + seg_filesz;
            if (seg_vaddr < va_end and seg_file_end > va) {
                const copy_lo = @max(va, seg_vaddr);
                const copy_hi = @min(va_end, seg_file_end);
                const dst_off = copy_lo - va;
                const src_off = seg_offset + (copy_lo - seg_vaddr);
                const n = copy_hi - copy_lo;
                const page_bytes = @as([*]u8, @ptrFromInt(mmu.physToVirt(pa)))[0..mmu.PAGE_SIZE];
                @memcpy(page_bytes[dst_off .. dst_off + n], elf_bytes[src_off .. src_off + n]);
            }
            if (!writable) {
                _ = mmu.updateUserPageProt(l0_phys, va, true, false, executable);
            }
        }
        if (page_end > max_vaddr) max_vaddr = page_end;
    }

    if (phdr_vaddr == 0) {
        phdr_vaddr = 0x0FFF_F000;
    }

    // Allocate & map 64 KiB user stack (RW NX)
    var st_va = USER_STACK_BOTTOM;
    while (st_va < USER_STACK_TOP) : (st_va += mmu.PAGE_SIZE) {
        const pa = mmu.allocZeroedPage() orelse return null;
        if (!mmu.mapUserPage(l0_phys, st_va, pa, true, false)) return null;
    }

    // Populate initial stack: strings, AT_RANDOM, auxv, envp, argv, argc
    var sp = USER_STACK_TOP;
    const env_path = "PATH=/bin:/sbin:/usr/bin\x00";
    sp -= env_path.len;
    const env0_vaddr = sp;
    if (!writeToUser(l0_phys, env0_vaddr, env_path)) return null;

    sp -= (argv0.len + 1);
    const argv0_vaddr = sp;
    if (!writeToUser(l0_phys, argv0_vaddr, argv0)) return null;
    if (!writeToUser(l0_phys, argv0_vaddr + argv0.len, "\x00")) return null;

    sp -= 16;
    const rand_vaddr = sp;
    const rand_seed = [_]u8{ 0x54, 0x49, 0x4E, 0x55, 0x58, 0x41, 0x36, 0x34, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    if (!writeToUser(l0_phys, rand_vaddr, &rand_seed)) return null;

    sp &= ~@as(usize, 0xF);

    const entry_pc = @as(usize, @intCast(ehdr.e_entry)) + bias;
    const words = [_]u64{
        1, // argc
        argv0_vaddr,
        0, // argv[1]
        env0_vaddr,
        0, // envp[1]
        AT_PHDR, phdr_vaddr,
        AT_PHENT, ehdr.e_phentsize,
        AT_PHNUM, ehdr.e_phnum,
        AT_PAGESZ, mmu.PAGE_SIZE,
        AT_CLKTCK, 100,
        AT_BASE, 0,
        AT_ENTRY, entry_pc,
        AT_UID, 0,
        AT_EUID, 0,
        AT_GID, 0,
        AT_EGID, 0,
        AT_HWCAP, 0,
        AT_SECURE, 0,
        AT_RANDOM, rand_vaddr,
        AT_EXECFN, argv0_vaddr,
        AT_NULL, 0,
    };

    const total_bytes = words.len * 8;
    // Ensure initial SP is 16-byte aligned
    if ((words.len % 2) != 0) sp -= 8;
    sp -= total_bytes;
    var word_bytes: [words.len * 8]u8 = undefined;
    for (words, 0..) |w, idx| {
        std.mem.writeInt(u64, word_bytes[idx * 8 ..][0..8], w, .little);
    }
    if (!writeToUser(l0_phys, sp, &word_bytes)) return null;

    return .{
        .l0_phys = l0_phys,
        .entry_pc = entry_pc,
        .user_sp = sp,
        .initial_brk = std.mem.alignForward(usize, max_vaddr, mmu.PAGE_SIZE),
    };
}
