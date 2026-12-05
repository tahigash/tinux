#!/usr/bin/env python3
"""Clean-sheet Rev 1 ext2 disk image builder and fsck-grade verifier for Tinux."""

import argparse
import math
import os
import struct
import sys

EXT2_SUPER_MAGIC = 0xEF53
EXT2_VALID_FS = 1
EXT2_ERROR_FS = 2
EXT2_OS_LINUX = 0
EXT2_DYNAMIC_REV = 1

EXT2_ROOT_INO = 2
EXT2_FIRST_INO = 11

EXT2_FEATURE_INCOMPAT_FILETYPE = 0x0002
EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER = 0x0001
EXT2_FEATURE_RO_COMPAT_LARGE_FILE = 0x0002

EXT2_FT_UNKNOWN = 0
EXT2_FT_REG_FILE = 1
EXT2_FT_DIR = 2
EXT2_FT_CHRDEV = 3
EXT2_FT_BLKDEV = 4
EXT2_FT_FIFO = 5
EXT2_FT_SOCK = 6
EXT2_FT_SYMLINK = 7

S_IFMT = 0o170000
S_IFSOCK = 0o140000
S_IFLNK = 0o120000
S_IFREG = 0o100000
S_IFBLK = 0o060000
S_IFDIR = 0o040000
S_IFCHR = 0o020000
S_IFIFO = 0o010000

MODE_TO_FT = {
    S_IFREG: EXT2_FT_REG_FILE,
    S_IFDIR: EXT2_FT_DIR,
    S_IFCHR: EXT2_FT_CHRDEV,
    S_IFBLK: EXT2_FT_BLKDEV,
    S_IFIFO: EXT2_FT_FIFO,
    S_IFSOCK: EXT2_FT_SOCK,
    S_IFLNK: EXT2_FT_SYMLINK,
}

SB_FMT = "<13I6H4I2HI2H3I16s16s64sI2BH816s"
GD_FMT = "<3I3H14s"
INODE_FMT = "<2H5I2H3I60s4I12s"
DIR_HDR_FMT = "<IHBB"

assert struct.calcsize(SB_FMT) == 1024
assert struct.calcsize(GD_FMT) == 32
assert struct.calcsize(INODE_FMT) == 128
assert struct.calcsize(DIR_HDR_FMT) == 8

SEED_TXT = b"TINUX_EXT2_HOST_SEED_V1\n"
NESTED_TXT = b"TINUX_EXT2_NESTED_SEED_V1\n"
SEED_LINK_TARGET = b"seed.txt"
SLOW_LINK_TARGET = b"./sub_b/" + (b"./" * 24) + b"moved.txt"
assert len(SLOW_LINK_TARGET) == 65


def _is_power_of(n, base):
    if n < 1:
        return False
    while n % base == 0:
        n //= base
    return n == 1


def has_sparse_super(group_idx):
    if group_idx <= 1:
        return True
    return _is_power_of(group_idx, 3) or _is_power_of(group_idx, 5) or _is_power_of(group_idx, 7)


def _set_bit(buf, bit_idx):
    buf[bit_idx // 8] |= 1 << (bit_idx % 8)


def _get_bit(buf, bit_idx):
    return (buf[bit_idx // 8] >> (bit_idx % 8)) & 1


def _align4(n):
    return (n + 3) & ~3


def _pack_dir_block(entries, block_size):
    buf = bytearray(block_size)
    offset = 0
    for idx, (ino, name, ftype) in enumerate(entries):
        min_len = _align4(8 + len(name))
        is_last = idx == len(entries) - 1
        rec_len = (block_size - offset) if is_last else min_len
        if offset + rec_len > block_size or rec_len < min_len:
            raise ValueError("Directory entries overflow single block")
        struct.pack_into(DIR_HDR_FMT, buf, offset, ino, rec_len, len(name), ftype)
        buf[offset + 8 : offset + 8 + len(name)] = name
        offset += rec_len
    return bytes(buf)


def _pack_inode(mode, size, links_count, blocks_512, block_ptrs=None, inline_data=None):
    if inline_data is not None:
        if len(inline_data) > 60:
            raise ValueError("Inline inode payload exceeds 60 bytes")
        iblock = inline_data + (b"\x00" * (60 - len(inline_data)))
    else:
        ptrs = [0] * 15
        if block_ptrs:
            for i, val in enumerate(block_ptrs[:15]):
                ptrs[i] = val
        iblock = struct.pack("<15I", *ptrs)

    return struct.pack(
        INODE_FMT,
        mode & 0xFFFF,
        0,  # i_uid
        size & 0xFFFFFFFF,
        1700000000,  # i_atime
        1700000000,  # i_ctime
        1700000000,  # i_mtime
        0,  # i_dtime
        0,  # i_gid
        links_count,
        blocks_512,
        0,  # i_flags
        0,  # i_osd1
        iblock,
        1,  # i_generation
        0,  # i_file_acl
        0,  # i_dir_acl
        0,  # i_faddr
        b"\x00" * 12,  # i_osd2
    )


def create_ext2_image(img_path, size_mb=8, block_size=4096):
    if block_size not in (1024, 2048, 4096):
        raise ValueError(f"Unsupported block_size {block_size}; expected 1024, 2048, or 4096")
    if size_mb < 1:
        raise ValueError("size_mb must be >= 1")

    total_bytes = size_mb * 1024 * 1024
    blocks_count = total_bytes // block_size
    first_data_block = 1 if block_size == 1024 else 0
    log_block_size = {1024: 0, 2048: 1, 4096: 2}[block_size]
    blocks_per_group = 8 * block_size

    data_span = blocks_count - first_data_block
    num_groups = math.ceil(data_span / blocks_per_group)
    if num_groups < 1:
        raise ValueError("Image too small for a single block group")

    inodes_per_block = block_size // 128
    raw_ipg = max(256, min(2048, (blocks_per_group // 4)))
    if num_groups == 1:
        raw_ipg = max(256, min(1024, blocks_count // 4))
    inodes_per_group = max(inodes_per_block, (raw_ipg // inodes_per_block) * inodes_per_block)
    inodes_count = num_groups * inodes_per_group
    inode_table_blocks = (inodes_per_group * 128) // block_size
    bgdt_blocks = math.ceil((num_groups * 32) / block_size)

    img = bytearray(blocks_count * block_size)
    groups = []
    free_blocks_total = 0

    for g in range(num_groups):
        g_start = first_data_block + g * blocks_per_group
        g_blocks = min(blocks_per_group, blocks_count - g_start)
        meta_offset = (1 + bgdt_blocks) if has_sparse_super(g) else 0
        blk_bitmap_blk = g_start + meta_offset
        ino_bitmap_blk = blk_bitmap_blk + 1
        ino_table_blk = ino_bitmap_blk + 1
        data_start_rel = meta_offset + 2 + inode_table_blocks
        if data_start_rel >= g_blocks:
            raise ValueError(f"Block group {g} too small for ext2 metadata")

        blk_bm = bytearray(block_size)
        for rel in range(data_start_rel):
            _set_bit(blk_bm, rel)
        for rel in range(g_blocks, 8 * block_size):
            _set_bit(blk_bm, rel)

        ino_bm = bytearray(block_size)
        for bit in range(inodes_per_group, 8 * block_size):
            _set_bit(ino_bm, bit)

        free_in_grp = g_blocks - data_start_rel
        free_blocks_total += free_in_grp
        groups.append(
            {
                "g_start": g_start,
                "g_blocks": g_blocks,
                "blk_bitmap": blk_bitmap_blk,
                "ino_bitmap": ino_bitmap_blk,
                "ino_table": ino_table_blk,
                "free_blocks": free_in_grp,
                "free_inodes": inodes_per_group,
                "used_dirs": 0,
                "blk_bm": blk_bm,
                "ino_bm": ino_bm,
                "next_data_rel": data_start_rel,
            }
        )

    def write_block(blk_num, data):
        if len(data) != block_size:
            raise ValueError("Block payload size mismatch")
        off = blk_num * block_size
        img[off : off + block_size] = data

    def alloc_block_g0():
        grp = groups[0]
        rel = grp["next_data_rel"]
        if rel >= grp["g_blocks"]:
            raise ValueError("Out of space in group 0 while creating seed tree")
        grp["next_data_rel"] += 1
        _set_bit(grp["blk_bm"], rel)
        grp["free_blocks"] -= 1
        nonlocal free_blocks_total
        free_blocks_total -= 1
        return grp["g_start"] + rel

    # Mark reserved inodes 1..10 + seed inodes 11..15 in group 0 bitmap
    g0 = groups[0]
    for ino in range(1, 16):
        _set_bit(g0["ino_bm"], ino - 1)
    g0["free_inodes"] -= 15
    g0["used_dirs"] = 3  # /, lost+found, seed_dir

    sectors_per_block = block_size // 512

    root_blk = alloc_block_g0()
    lf_blk = alloc_block_g0()
    seed_txt_blk = alloc_block_g0()
    seed_dir_blk = alloc_block_g0()
    nested_txt_blk = alloc_block_g0()

    write_block(
        root_blk,
        _pack_dir_block(
            [
                (2, b".", EXT2_FT_DIR),
                (2, b"..", EXT2_FT_DIR),
                (11, b"lost+found", EXT2_FT_DIR),
                (12, b"seed.txt", EXT2_FT_REG_FILE),
                (13, b"seed_dir", EXT2_FT_DIR),
                (15, b"seed_link", EXT2_FT_SYMLINK),
            ],
            block_size,
        ),
    )
    write_block(
        lf_blk,
        _pack_dir_block([(11, b".", EXT2_FT_DIR), (2, b"..", EXT2_FT_DIR)], block_size),
    )
    write_block(seed_txt_blk, SEED_TXT + b"\x00" * (block_size - len(SEED_TXT)))
    write_block(
        seed_dir_blk,
        _pack_dir_block(
            [(13, b".", EXT2_FT_DIR), (2, b"..", EXT2_FT_DIR), (14, b"nested.txt", EXT2_FT_REG_FILE)],
            block_size,
        ),
    )
    write_block(nested_txt_blk, NESTED_TXT + b"\x00" * (block_size - len(NESTED_TXT)))

    def write_inode(ino, raw_inode):
        idx0 = ino - 1
        g = idx0 // inodes_per_group
        local_idx = idx0 % inodes_per_group
        tbl_off = groups[g]["ino_table"] * block_size + local_idx * 128
        img[tbl_off : tbl_off + 128] = raw_inode

    write_inode(2, _pack_inode(S_IFDIR | 0o755, block_size, 4, sectors_per_block, [root_blk]))
    write_inode(11, _pack_inode(S_IFDIR | 0o700, block_size, 2, sectors_per_block, [lf_blk]))
    write_inode(12, _pack_inode(S_IFREG | 0o644, len(SEED_TXT), 1, sectors_per_block, [seed_txt_blk]))
    write_inode(13, _pack_inode(S_IFDIR | 0o755, block_size, 2, sectors_per_block, [seed_dir_blk]))
    write_inode(14, _pack_inode(S_IFREG | 0o644, len(NESTED_TXT), 1, sectors_per_block, [nested_txt_blk]))
    write_inode(
        15,
        _pack_inode(
            S_IFLNK | 0o777,
            len(SEED_LINK_TARGET),
            1,
            0,
            inline_data=SEED_LINK_TARGET,
        ),
    )

    free_inodes_total = sum(grp["free_inodes"] for grp in groups)

    # Flush per-group bitmaps
    for grp in groups:
        write_block(grp["blk_bitmap"], bytes(grp["blk_bm"]))
        write_block(grp["ino_bitmap"], bytes(grp["ino_bm"]))

    # Pack BGDT once
    bgdt_buf = bytearray(bgdt_blocks * block_size)
    for g_idx, grp in enumerate(groups):
        struct.pack_into(
            GD_FMT,
            bgdt_buf,
            g_idx * 32,
            grp["blk_bitmap"],
            grp["ino_bitmap"],
            grp["ino_table"],
            grp["free_blocks"],
            grp["free_inodes"],
            grp["used_dirs"],
            b"\x00" * 14,
        )

    uuid_bytes = b"TINUX_EXT2_IMGV1"
    vol_name = b"TINUX_EXT2\x00".ljust(16, b"\x00")
    last_mnt = b"/mnt/ext2\x00".ljust(64, b"\x00")

    def pack_sb(group_nr):
        return struct.pack(
            SB_FMT,
            inodes_count,
            blocks_count,
            max(1, blocks_count // 20),
            free_blocks_total,
            free_inodes_total,
            first_data_block,
            log_block_size,
            log_block_size,
            blocks_per_group,
            blocks_per_group,
            inodes_per_group,
            1700000000,
            1700000000,
            0,
            64,
            EXT2_SUPER_MAGIC,
            EXT2_VALID_FS,
            1,  # errors=continue
            0,
            1700000000,
            0,
            EXT2_OS_LINUX,
            EXT2_DYNAMIC_REV,
            0,
            0,
            EXT2_FIRST_INO,
            128,
            group_nr,
            0,
            EXT2_FEATURE_INCOMPAT_FILETYPE,
            EXT2_FEATURE_RO_COMPAT_SPARSE_SUPER,
            uuid_bytes,
            vol_name,
            last_mnt,
            0,
            0,
            0,
            0,
            b"\x00" * 816,
        )

    for g_idx, grp in enumerate(groups):
        if has_sparse_super(g_idx):
            sb_raw = pack_sb(g_idx)
            if g_idx == 0 and first_data_block == 0:
                img[1024:2048] = sb_raw
                bgdt_start_blk = 1
            else:
                img[grp["g_start"] * block_size : grp["g_start"] * block_size + 1024] = sb_raw
                bgdt_start_blk = grp["g_start"] + 1
            for bi in range(bgdt_blocks):
                write_block(
                    bgdt_start_blk + bi,
                    bytes(bgdt_buf[bi * block_size : (bi + 1) * block_size]),
                )

    parent_dir = os.path.dirname(os.path.abspath(img_path))
    if parent_dir:
        os.makedirs(parent_dir, exist_ok=True)
    with open(img_path, "wb") as f:
        f.write(img)

    verify_ext2_image(img_path, expect_phase1=False)
    print(
        f"[EXT2_IMG] Created {img_path}: {size_mb} MiB, block_size={block_size}, "
        f"blocks={blocks_count}, free_blocks={free_blocks_total}, free_inodes={free_inodes_total}"
    )


def _unpack_inode(img, groups, inodes_per_group, inode_size, block_size, ino):
    idx0 = ino - 1
    g = idx0 // inodes_per_group
    local_idx = idx0 % inodes_per_group
    off = groups[g]["ino_table"] * block_size + local_idx * inode_size
    fields = struct.unpack_from(INODE_FMT, img, off)
    i_block_raw = fields[12]
    ptrs = struct.unpack("<15I", i_block_raw)
    return {
        "ino": ino,
        "i_mode": fields[0],
        "i_size": fields[2],
        "i_dtime": fields[6],
        "i_links_count": fields[8],
        "i_blocks": fields[9],
        "i_block_raw": i_block_raw,
        "ptrs": ptrs,
    }


def _collect_inode_blocks(img, sb, inode, block_size, errors):
    ptrs = inode["ptrs"]
    ptrs_per_block = block_size // 4
    is_lnk = (inode["i_mode"] & S_IFMT) == S_IFLNK
    if is_lnk and inode["i_blocks"] == 0 and inode["i_size"] <= 60:
        return [], {}

    allocated_blocks = []
    data_map = {}

    def record_ptr(blk_num, label):
        if blk_num < sb["first_data_block"] or blk_num >= sb["blocks_count"]:
            errors.append(f"inode {inode['ino']} invalid {label} pointer {blk_num}")
            return False
        allocated_blocks.append(blk_num)
        return True

    for lbn in range(12):
        b = ptrs[lbn]
        if b != 0 and record_ptr(b, f"direct[{lbn}]"):
            data_map[lbn] = b

    ind = ptrs[12]
    if ind != 0 and record_ptr(ind, "IND"):
        off = ind * block_size
        entries = struct.unpack_from(f"<{ptrs_per_block}I", img, off)
        for i, b in enumerate(entries):
            if b != 0 and record_ptr(b, f"IND[{i}]"):
                data_map[12 + i] = b

    dind = ptrs[13]
    if dind != 0 and record_ptr(dind, "DIND"):
        d_off = dind * block_size
        l1_entries = struct.unpack_from(f"<{ptrs_per_block}I", img, d_off)
        for i, l1_blk in enumerate(l1_entries):
            if l1_blk != 0 and record_ptr(l1_blk, f"DIND[{i}]"):
                l1_off = l1_blk * block_size
                l2_entries = struct.unpack_from(f"<{ptrs_per_block}I", img, l1_off)
                for j, b in enumerate(l2_entries):
                    if b != 0 and record_ptr(b, f"DIND[{i}][{j}]"):
                        lbn = 12 + ptrs_per_block + i * ptrs_per_block + j
                        data_map[lbn] = b

    if ptrs[14] != 0:
        errors.append(f"inode {inode['ino']} unexpectedly uses triple-indirect block {ptrs[14]}")

    return allocated_blocks, data_map


def _read_inode_range(img, block_size, inode, data_map, offset, length):
    is_lnk = (inode["i_mode"] & S_IFMT) == S_IFLNK
    if is_lnk and inode["i_blocks"] == 0 and inode["i_size"] <= 60:
        return inode["i_block_raw"][offset : offset + length]

    out = bytearray()
    end = min(inode["i_size"], offset + length)
    cur = offset
    while cur < end:
        lbn = cur // block_size
        boff = cur % block_size
        chunk = min(end - cur, block_size - boff)
        phys = data_map.get(lbn, 0)
        if phys == 0:
            out.extend(b"\x00" * chunk)
        else:
            p_off = phys * block_size + boff
            out.extend(img[p_off : p_off + chunk])
        cur += chunk
    return bytes(out)


def verify_ext2_image(img_path, expect_phase1=False):
    with open(img_path, "rb") as f:
        img = f.read()

    if len(img) < 2048:
        raise AssertionError(f"{img_path} is too small ({len(img)} bytes) for ext2 superblock")

    sb_raw = struct.unpack_from(SB_FMT, img, 1024)
    (
        inodes_count,
        blocks_count,
        _r_blocks,
        free_blocks_sb,
        free_inodes_sb,
        first_data_block,
        log_block_size,
        log_frag_size,
        blocks_per_group,
        _frags_per_group,
        inodes_per_group,
        _mtime,
        _wtime,
        _mnt_cnt,
        _max_mnt,
        magic,
        state,
        _errors_beh,
        _minor_rev,
        _lastchk,
        _chkint,
        _creator_os,
        rev_level,
        _resuid,
        _resgid,
        first_ino,
        inode_size,
    ) = sb_raw[:27]

    errors = []
    if magic != EXT2_SUPER_MAGIC:
        errors.append(f"Invalid superblock magic: 0x{magic:04x}")
    if state != EXT2_VALID_FS:
        errors.append(f"Superblock s_state is not clean ({state} != {EXT2_VALID_FS})")
    if log_block_size > 2 or log_block_size != log_frag_size:
        errors.append(f"Unsupported block/frag log size ({log_block_size}, {log_frag_size})")
    block_size = 1024 << log_block_size
    if len(img) < blocks_count * block_size:
        errors.append(f"Image truncated: {len(img)} < {blocks_count * block_size}")
    if rev_level < 1 or inode_size < 128 or (inode_size % 128) != 0:
        errors.append(f"Unsupported rev/inode_size ({rev_level}, {inode_size})")

    sb = {
        "inodes_count": inodes_count,
        "blocks_count": blocks_count,
        "free_blocks_count": free_blocks_sb,
        "free_inodes_count": free_inodes_sb,
        "first_data_block": first_data_block,
        "blocks_per_group": blocks_per_group,
        "inodes_per_group": inodes_per_group,
        "first_ino": first_ino,
        "inode_size": inode_size,
    }

    data_span = blocks_count - first_data_block
    num_groups = math.ceil(data_span / blocks_per_group)
    if num_groups * inodes_per_group != inodes_count:
        errors.append(
            f"Inode count mismatch: num_groups({num_groups}) * ipg({inodes_per_group}) != {inodes_count}"
        )

    bgdt_start_blk = first_data_block + 1
    bgdt_blocks = math.ceil((num_groups * 32) / block_size)
    inode_table_blocks = math.ceil((inodes_per_group * inode_size) / block_size)

    groups = []
    block_refs = {}
    free_blk_from_gd = 0
    free_ino_from_gd = 0

    for g in range(num_groups):
        off = bgdt_start_blk * block_size + g * 32
        bg_blk_bm, bg_ino_bm, bg_ino_tbl, bg_free_blk, bg_free_ino, bg_used_dirs = struct.unpack_from(
            GD_FMT, img, off
        )[:6]
        g_start = first_data_block + g * blocks_per_group
        g_blocks = min(blocks_per_group, blocks_count - g_start)

        blk_bm = img[bg_blk_bm * block_size : (bg_blk_bm + 1) * block_size]
        ino_bm = img[bg_ino_bm * block_size : (bg_ino_bm + 1) * block_size]

        bm_free_blk = sum(1 for i in range(g_blocks) if _get_bit(blk_bm, i) == 0)
        bm_free_ino = sum(1 for i in range(inodes_per_group) if _get_bit(ino_bm, i) == 0)
        if bm_free_blk != bg_free_blk:
            errors.append(f"Group {g} free blocks mismatch: bitmap={bm_free_blk} bgdt={bg_free_blk}")
        if bm_free_ino != bg_free_ino:
            errors.append(f"Group {g} free inodes mismatch: bitmap={bm_free_ino} bgdt={bg_free_ino}")

        free_blk_from_gd += bg_free_blk
        free_ino_from_gd += bg_free_ino

        # Record metadata blocks as referenced once
        meta_blocks = [bg_blk_bm, bg_ino_bm] + list(range(bg_ino_tbl, bg_ino_tbl + inode_table_blocks))
        if has_sparse_super(g):
            sb_blk = g_start
            meta_blocks.append(sb_blk)
            for bi in range(bgdt_blocks):
                meta_blocks.append(sb_blk + 1 + bi)
        for mb in meta_blocks:
            block_refs[mb] = block_refs.get(mb, 0) + 1
            if block_refs[mb] > 1:
                errors.append(f"Metadata block {mb} referenced multiple times in group {g}")

        groups.append(
            {
                "g_start": g_start,
                "g_blocks": g_blocks,
                "blk_bitmap": bg_blk_bm,
                "ino_bitmap": bg_ino_bm,
                "ino_table": bg_ino_tbl,
                "free_blocks": bg_free_blk,
                "free_inodes": bg_free_ino,
                "used_dirs": bg_used_dirs,
                "blk_bm": blk_bm,
                "ino_bm": ino_bm,
            }
        )

    if free_blk_from_gd != free_blocks_sb:
        errors.append(f"Superblock free_blocks={free_blocks_sb} != BGDT sum={free_blk_from_gd}")
    if free_ino_from_gd != free_inodes_sb:
        errors.append(f"Superblock free_inodes={free_inodes_sb} != BGDT sum={free_ino_from_gd}")

    if errors:
        raise AssertionError("Ext2 verification failed:\n  " + "\n  ".join(errors))

    # Inspect all bitmap-allocated inodes and blocks
    inode_cache = {}
    inode_data_maps = {}
    bitmap_used_inodes = set()
    dir_count_per_group = [0] * num_groups
    sectors_per_block = block_size // 512

    for ino in range(1, inodes_count + 1):
        idx0 = ino - 1
        g = idx0 // inodes_per_group
        bit = idx0 % inodes_per_group
        if _get_bit(groups[g]["ino_bm"], bit) == 1:
            inode = _unpack_inode(img, groups, inodes_per_group, inode_size, block_size, ino)
            if ino < first_ino and ino != EXT2_ROOT_INO and inode["i_mode"] == 0:
                continue
            bitmap_used_inodes.add(ino)
            inode_cache[ino] = inode
            if inode["i_mode"] == 0 or inode["i_dtime"] != 0:
                errors.append(f"Allocated inode {ino} has i_mode=0 or i_dtime!=0")
            if (inode["i_mode"] & S_IFMT) == S_IFDIR:
                dir_count_per_group[g] += 1
            alloc_blks, dmap = _collect_inode_blocks(img, sb, inode, block_size, errors)
            inode_data_maps[ino] = dmap
            expected_i_blocks = len(alloc_blks) * sectors_per_block
            if inode["i_blocks"] != expected_i_blocks:
                errors.append(
                    f"Inode {ino} i_blocks={inode['i_blocks']} != allocated*sec={expected_i_blocks}"
                )
            for b in alloc_blks:
                block_refs[b] = block_refs.get(b, 0) + 1
                if block_refs[b] > 1:
                    errors.append(f"Block {b} cross-linked (inode {ino})")

    for g_idx, grp in enumerate(groups):
        if dir_count_per_group[g_idx] != grp["used_dirs"]:
            errors.append(
                f"Group {g_idx} bg_used_dirs_count={grp['used_dirs']} != actual={dir_count_per_group[g_idx]}"
            )

    # Walk directory hierarchy from root
    observed_links = {}
    visited_dirs = set()
    path_to_ino = {"/": EXT2_ROOT_INO}

    def walk_dir(dir_ino, parent_ino, cur_path):
        if dir_ino in visited_dirs:
            errors.append(f"Directory cycle at inode {dir_ino} ({cur_path})")
            return
        visited_dirs.add(dir_ino)
        dir_inode = inode_cache.get(dir_ino)
        if dir_inode is None or (dir_inode["i_mode"] & S_IFMT) != S_IFDIR:
            errors.append(f"Path {cur_path} (ino {dir_ino}) is not an allocated directory")
            return

        dmap = inode_data_maps[dir_ino]
        saw_dot = False
        saw_dotdot = False
        total_blocks = math.ceil(dir_inode["i_size"] / block_size)

        for lbn in range(total_blocks):
            phys = dmap.get(lbn, 0)
            if phys == 0:
                errors.append(f"Directory {cur_path} missing block lbn={lbn}")
                continue
            blk_off = phys * block_size
            pos = 0
            while pos < block_size:
                if pos + 8 > block_size:
                    errors.append(f"Dir {cur_path} truncated dirent header at offset {pos}")
                    break
                entry_ino, rec_len, name_len, ftype = struct.unpack_from(DIR_HDR_FMT, img, blk_off + pos)
                if rec_len < 8 or (rec_len % 4) != 0 or pos + rec_len > block_size:
                    errors.append(f"Dir {cur_path} bad rec_len={rec_len} at offset {pos}")
                    break
                if entry_ino == 0:
                    pos += rec_len
                    continue
                if name_len == 0:
                    errors.append(f"Dir {cur_path} has active inode={entry_ino} with name_len=0")
                else:
                    if 8 + name_len > rec_len:
                        errors.append(f"Dir {cur_path} name_len={name_len} > rec_len={rec_len}")
                        break
                    name_bytes = img[blk_off + pos + 8 : blk_off + pos + 8 + name_len]
                    name = name_bytes.decode("ascii", errors="replace")
                    if entry_ino not in inode_cache:
                        errors.append(f"Dir {cur_path} entry '{name}' points to unallocated inode {entry_ino}")
                    else:
                        observed_links[entry_ino] = observed_links.get(entry_ino, 0) + 1
                        target_inode = inode_cache[entry_ino]
                        expected_ft = MODE_TO_FT.get(target_inode["i_mode"] & S_IFMT, EXT2_FT_UNKNOWN)
                        if ftype != EXT2_FT_UNKNOWN and ftype != expected_ft:
                            errors.append(
                                f"Dir {cur_path} '{name}' ftype={ftype} != inode mode ft={expected_ft}"
                            )
                        if name == ".":
                            saw_dot = True
                            if entry_ino != dir_ino:
                                errors.append(f"Dir {cur_path} '.' points to {entry_ino} != {dir_ino}")
                        elif name == "..":
                            saw_dotdot = True
                            if entry_ino != parent_ino:
                                errors.append(f"Dir {cur_path} '..' points to {entry_ino} != {parent_ino}")
                        else:
                            child_path = f"/{name}" if cur_path == "/" else f"{cur_path}/{name}"
                            if child_path in path_to_ino:
                                errors.append(f"Duplicate directory entry '{child_path}'")
                            path_to_ino[child_path] = entry_ino
                            if (target_inode["i_mode"] & S_IFMT) == S_IFDIR:
                                walk_dir(entry_ino, dir_ino, child_path)
                pos += rec_len

        if not saw_dot or not saw_dotdot:
            errors.append(f"Dir {cur_path} missing '.' or '..'")

    walk_dir(EXT2_ROOT_INO, EXT2_ROOT_INO, "/")

    for ino in sorted(bitmap_used_inodes):
        obs = observed_links.get(ino, 0)
        decl = inode_cache[ino]["i_links_count"]
        if obs != decl:
            errors.append(f"Inode {ino} link mismatch: tree_refs={obs} != i_links_count={decl}")

    # Verify bitmap allocation matches tracked block references 1-to-1
    for blk in range(first_data_block, blocks_count):
        rel = blk - first_data_block
        g = rel // blocks_per_group
        bit = rel % blocks_per_group
        bm_used = _get_bit(groups[g]["blk_bm"], bit) == 1
        ref_used = block_refs.get(blk, 0) > 0
        if bm_used and not ref_used:
            errors.append(f"Orphan/leaked block {blk} marked used in bitmap")
        elif ref_used and not bm_used:
            errors.append(f"Referenced block {blk} marked free in bitmap")

    if expect_phase1:
        def get_inode_or_err(p):
            ino = path_to_ino.get(p)
            if ino is None:
                errors.append(f"Missing expected Phase 1 path: {p}")
                return None
            return inode_cache[ino]

        def check_absent(p):
            if p in path_to_ino:
                errors.append(f"Deleted/renamed path unexpectedly present: {p}")

        def check_file_bytes(p, expected):
            inode = get_inode_or_err(p)
            if inode is None:
                return
            if (inode["i_mode"] & S_IFMT) != S_IFREG:
                errors.append(f"{p} expected regular file")
                return
            if inode["i_size"] != len(expected):
                errors.append(f"{p} size={inode['i_size']} != expected={len(expected)}")
                return
            actual = _read_inode_range(img, block_size, inode, inode_data_maps[inode["ino"]], 0, len(expected))
            if actual != expected:
                errors.append(f"{p} content mismatch")

        def check_symlink(p, expected_target, expect_slow):
            inode = get_inode_or_err(p)
            if inode is None:
                return
            if (inode["i_mode"] & S_IFMT) != S_IFLNK:
                errors.append(f"{p} expected symlink")
                return
            if inode["i_size"] != len(expected_target):
                errors.append(f"{p} symlink size={inode['i_size']} != {len(expected_target)}")
                return
            if expect_slow and inode["i_blocks"] == 0:
                errors.append(f"{p} expected slow symlink allocating data block")
            if not expect_slow and inode["i_blocks"] != 0:
                errors.append(f"{p} expected fast inline symlink (i_blocks=0)")
            actual = _read_inode_range(
                img, block_size, inode, inode_data_maps[inode["ino"]], 0, len(expected_target)
            )
            if actual != expected_target:
                errors.append(f"{p} symlink target {actual!r} != {expected_target!r}")

        check_file_bytes("/seed.txt", SEED_TXT)
        check_file_bytes("/seed_dir/nested.txt", NESTED_TXT)
        check_symlink("/seed_link", SEED_LINK_TARGET, expect_slow=False)

        check_absent("/work/draft.txt")
        check_absent("/work/ghost.tmp")
        check_absent("/work/rm_test")
        check_absent("/work/sub_a/moved.txt")
        check_absent("/work/sub_a/child")

        check_file_bytes("/work/msg.txt", b"TINUX_EXT2V1_TAIL\n_PERSIST\n")
        check_file_bytes("/work/trunc.bin", (b"T" * 64) + (b"\x00" * 4036))
        check_file_bytes("/work/sub_b/moved.txt", b"CROSS_DIR_RENAME_OK\n")
        check_file_bytes("/work/sub_b/child_renamed/inside.txt", b"SUBDIR_MOVE_OK\n")

        check_symlink("/work/fast_lnk", b"msg.txt", expect_slow=False)
        check_symlink("/work/slow_lnk", SLOW_LINK_TARGET, expect_slow=True)
        check_symlink("/work/loop_a", b"loop_b", expect_slow=False)
        check_symlink("/work/loop_b", b"loop_a", expect_slow=False)

        dind_inode = get_inode_or_err("/work/big_dind.bin")
        if dind_inode is not None:
            expected_dind_size = 1036 * block_size + 16
            if dind_inode["i_size"] != expected_dind_size:
                errors.append(f"/work/big_dind.bin size={dind_inode['i_size']} != {expected_dind_size}")
            if dind_inode["ptrs"][13] == 0:
                errors.append("/work/big_dind.bin missing double-indirect block pointer")
            dmap = inode_data_maps[dind_inode["ino"]]
            if _read_inode_range(img, block_size, dind_inode, dmap, 0, 16) != b"HEAD_DIRECT_BLK0":
                errors.append("/work/big_dind.bin direct blk0 mismatch")
            if _read_inode_range(img, block_size, dind_inode, dmap, block_size, 64) != (b"\x00" * 64):
                errors.append("/work/big_dind.bin sparse hole mismatch")
            if _read_inode_range(img, block_size, dind_inode, dmap, 12 * block_size, 10) != b"IND_BLK_12":
                errors.append("/work/big_dind.bin indirect blk12 mismatch")
            if (
                _read_inode_range(img, block_size, dind_inode, dmap, 1036 * block_size, 16)
                != b"DIND_BLK_1036_OK"
            ):
                errors.append("/work/big_dind.bin double-indirect blk1036 mismatch")

        evict_inode = get_inode_or_err("/work/cache_evict.bin")
        if evict_inode is not None:
            expected_evict_size = 70 * block_size
            if evict_inode["i_size"] != expected_evict_size:
                errors.append(
                    f"/work/cache_evict.bin size={evict_inode['i_size']} != {expected_evict_size}"
                )
            else:
                emap = inode_data_maps[evict_inode["ino"]]
                for blk_idx in range(70):
                    tag = f"EVICT_BLK_{blk_idx:04d}!".encode("ascii")
                    off = blk_idx * block_size
                    head = _read_inode_range(img, block_size, evict_inode, emap, off, len(tag))
                    tail = _read_inode_range(
                        img, block_size, evict_inode, emap, off + block_size - len(tag), len(tag)
                    )
                    if head != tag or tail != tag:
                        errors.append(f"/work/cache_evict.bin mismatch at block {blk_idx}")
                        break

    if errors:
        raise AssertionError("Ext2 verification failed:\n  " + "\n  ".join(errors))

    print(
        f"[EXT2_FSCK] OK: blocks={blocks_count} (free={free_blocks_sb}), "
        f"inodes={inodes_count} (free={free_inodes_sb}), live_inodes={len(bitmap_used_inodes)}"
        + (" [expect-phase1=PASS]" if expect_phase1 else "")
    )


def main():
    parser = argparse.ArgumentParser(description="Clean-sheet Ext2 Rev 1 disk image tool")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_create = sub.add_parser("create", help="Create formatted ext2 image with host seed data")
    p_create.add_argument("img_path")
    p_create.add_argument("--size-mb", type=int, default=8)
    p_create.add_argument("--block-size", type=int, default=4096)

    p_verify = sub.add_parser("verify", help="Verify ext2 image structural integrity")
    p_verify.add_argument("img_path")
    p_verify.add_argument("--expect-phase1", action="store_true")

    args = parser.parse_args()
    if args.cmd == "create":
        create_ext2_image(args.img_path, size_mb=args.size_mb, block_size=args.block_size)
    elif args.cmd == "verify":
        verify_ext2_image(args.img_path, expect_phase1=args.expect_phase1)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"[EXT2_FSCK] ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
