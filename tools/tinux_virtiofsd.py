#!/usr/bin/env python3
"""Clean-sheet FUSE 7.31 binary protocol daemon serving a host directory over TCP for QEMU."""

import argparse
import errno
import os
import shutil
import socket
import stat
import struct
import sys

FUSE_KERNEL_VERSION = 7
FUSE_KERNEL_MINOR_VERSION = 31
FUSE_ROOT_ID = 1

FATTR_MODE = 1 << 0
FATTR_SIZE = 1 << 3

FUSE_RENAME_NOREPLACE = 1

OP_LOOKUP = 1
OP_FORGET = 2
OP_GETATTR = 3
OP_SETATTR = 4
OP_READLINK = 5
OP_SYMLINK = 6
OP_MKDIR = 9
OP_UNLINK = 10
OP_RMDIR = 11
OP_RENAME = 12
OP_OPEN = 14
OP_READ = 15
OP_WRITE = 16
OP_STATFS = 17
OP_RELEASE = 18
OP_FSYNC = 20
OP_FLUSH = 25
OP_INIT = 26
OP_OPENDIR = 27
OP_READDIR = 28
OP_RELEASEDIR = 29
OP_FSYNCDIR = 30
OP_CREATE = 35
OP_DESTROY = 38
OP_RENAME2 = 45

IN_HDR_FMT = "<IIQQIIII"
OUT_HDR_FMT = "<IiQ"
INIT_IN_FMT = "<IIII"
INIT_OUT_FMT = "<IIIIHHIIHHI7I"
ATTR_FMT = "<QQQQQQIIIIIIIIII"
ENTRY_OUT_FMT = "<QQQQII" + ATTR_FMT[1:]
ATTR_OUT_FMT = "<QII" + ATTR_FMT[1:]
OPEN_IN_FMT = "<II"
OPEN_OUT_FMT = "<QII"
CREATE_IN_FMT = "<IIII"
MKDIR_IN_FMT = "<II"
READ_IN_FMT = "<QQIIQII"
WRITE_IN_FMT = "<QQIIQII"
WRITE_OUT_FMT = "<II"
SETATTR_IN_FMT = "<IIQQQQQQIIIIIIII"
FLUSH_IN_FMT = "<QIIQ"
RELEASE_IN_FMT = "<QIIQ"
FSYNC_IN_FMT = "<QII"
RENAME_IN_FMT = "<Q"
RENAME2_IN_FMT = "<QII"
FORGET_IN_FMT = "<Q"
DIRENT_FMT = "<QQII"
STATFS_FMT = "<QQQQQIIII6I"

assert struct.calcsize(IN_HDR_FMT) == 40
assert struct.calcsize(OUT_HDR_FMT) == 16
assert struct.calcsize(INIT_IN_FMT) == 16
assert struct.calcsize(INIT_OUT_FMT) == 64
assert struct.calcsize("<" + ATTR_FMT[1:]) == 88
assert struct.calcsize(ENTRY_OUT_FMT) == 128
assert struct.calcsize(ATTR_OUT_FMT) == 104
assert struct.calcsize(SETATTR_IN_FMT) == 88
assert struct.calcsize(DIRENT_FMT) == 24
assert struct.calcsize(STATFS_FMT) == 80

LINUX_EPERM = 1
LINUX_ENOENT = 2
LINUX_EIO = 5
LINUX_EBADF = 9
LINUX_EAGAIN = 11
LINUX_ENOMEM = 12
LINUX_EACCES = 13
LINUX_EEXIST = 17
LINUX_EXDEV = 18
LINUX_ENOTDIR = 20
LINUX_EISDIR = 21
LINUX_EINVAL = 22
LINUX_ENOSPC = 28
LINUX_ENAMETOOLONG = 36
LINUX_ENOSYS = 38
LINUX_ENOTEMPTY = 39
LINUX_ELOOP = 40

ERRNO_MAP = {
    errno.EPERM: LINUX_EPERM,
    errno.ENOENT: LINUX_ENOENT,
    errno.EIO: LINUX_EIO,
    errno.EBADF: LINUX_EBADF,
    errno.EAGAIN: LINUX_EAGAIN,
    errno.ENOMEM: LINUX_ENOMEM,
    errno.EACCES: LINUX_EACCES,
    errno.EEXIST: LINUX_EEXIST,
    errno.EXDEV: LINUX_EXDEV,
    errno.ENOTDIR: LINUX_ENOTDIR,
    errno.EISDIR: LINUX_EISDIR,
    errno.EINVAL: LINUX_EINVAL,
    errno.ENOSPC: LINUX_ENOSPC,
    errno.ENAMETOOLONG: LINUX_ENAMETOOLONG,
    errno.ENOSYS: LINUX_ENOSYS,
    errno.ENOTEMPTY: LINUX_ENOTEMPTY,
}
if hasattr(errno, "ELOOP"):
    ERRNO_MAP[errno.ELOOP] = LINUX_ELOOP


def to_linux_errno(exc):
    if isinstance(exc, FileNotFoundError):
        return LINUX_ENOENT
    if isinstance(exc, FileExistsError):
        return LINUX_EEXIST
    if isinstance(exc, IsADirectoryError):
        return LINUX_EISDIR
    if isinstance(exc, NotADirectoryError):
        return LINUX_ENOTDIR
    if isinstance(exc, PermissionError):
        return LINUX_EACCES
    if isinstance(exc, FuseErrno):
        return exc.code
    err = getattr(exc, "errno", None)
    if err in ERRNO_MAP:
        return ERRNO_MAP[err]
    return LINUX_EIO


class FuseErrno(Exception):
    def __init__(self, code):
        super().__init__(f"errno {code}")
        self.code = code


def recv_exact(sock, n):
    chunks = []
    got = 0
    while got < n:
        try:
            part = sock.recv(n - got)
        except OSError:
            return None
        if not part:
            return None
        chunks.append(part)
        got += len(part)
    return b"".join(chunks)


def pack_attr(ino, size, mode, nlink, mtime=1700000000):
    blocks = (size + 511) // 512 if stat.S_ISREG(mode) else 0
    return (
        ino,
        size,
        blocks,
        mtime,
        mtime,
        mtime,
        0,
        0,
        0,
        mode & 0xFFFFFFFF,
        max(1, nlink),
        0,
        0,
        0,
        4096,
        0,
    )


class HostFuseServer:
    def __init__(self, root_dir, max_write=16384):
        self.root = os.path.abspath(root_dir)
        self.max_write = max_write
        self.next_nodeid = 2
        self.next_fh = 1
        # Bidirectional maps track active host paths cleanly across renames/unlinks
        self.node_to_rel = {FUSE_ROOT_ID: ""}
        self.rel_to_node = {"": FUSE_ROOT_ID}
        # Fallback table for symlinks on hosts that restrict unprivileged os.symlink
        self.virtual_symlinks = {}
        self.handles = {}

    def _safe_host_path(self, rel):
        candidate = os.path.abspath(os.path.join(self.root, rel)) if rel else self.root
        if os.path.commonpath([self.root, candidate]) != self.root:
            raise FuseErrno(LINUX_EACCES)
        return candidate

    def _child_rel(self, parent_rel, name):
        if not name or "/" in name or "\\" in name or "\x00" in name:
            raise FuseErrno(LINUX_EINVAL)
        return name if not parent_rel else os.path.join(parent_rel, name)

    def _get_rel(self, nodeid):
        if nodeid not in self.node_to_rel:
            raise FuseErrno(LINUX_ENOENT)
        return self.node_to_rel[nodeid]

    def _intern_rel(self, rel):
        if rel in self.rel_to_node:
            return self.rel_to_node[rel]
        nid = self.next_nodeid
        self.next_nodeid += 1
        self.node_to_rel[nid] = rel
        self.rel_to_node[rel] = nid
        return nid

    def _drop_rel(self, rel):
        nid = self.rel_to_node.pop(rel, None)
        if nid is not None:
            self.node_to_rel.pop(nid, None)
        self.virtual_symlinks.pop(rel, None)

    def _rename_tracked_tree(self, old_rel, new_rel):
        moved_items = []
        prefix = old_rel + os.sep
        for k in list(self.rel_to_node.keys()):
            if k == old_rel or k.startswith(prefix):
                nid = self.rel_to_node.pop(k)
                suffix = k[len(old_rel) :]
                nk = new_rel + suffix
                moved_items.append((nk, nid))
        for nk, nid in moved_items:
            self.rel_to_node[nk] = nid
            self.node_to_rel[nid] = nk

        for k in list(self.virtual_symlinks.keys()):
            if k == old_rel or k.startswith(prefix):
                tgt = self.virtual_symlinks.pop(k)
                self.virtual_symlinks[new_rel + k[len(old_rel) :]] = tgt

        for h in self.handles.values():
            r = h["rel"]
            if r == old_rel or r.startswith(prefix):
                h["rel"] = new_rel + r[len(old_rel) :]

    def _stat_rel(self, rel):
        if rel in self.virtual_symlinks:
            nid = self._intern_rel(rel)
            tgt = self.virtual_symlinks[rel]
            return pack_attr(nid, len(tgt), stat.S_IFLNK | 0o777, 1)

        host_path = self._safe_host_path(rel)
        st = os.lstat(host_path)
        nid = self._intern_rel(rel)
        mode = st.st_mode
        if stat.S_ISLNK(mode):
            pmode = stat.S_IFLNK | 0o777
        elif stat.S_ISDIR(mode):
            pmode = stat.S_IFDIR | (stat.S_IMODE(mode) or 0o755)
        else:
            pmode = stat.S_IFREG | (stat.S_IMODE(mode) or 0o644)
        size = st.st_size
        return pack_attr(nid, size, pmode, max(1, st.st_nlink), int(st.st_mtime))

    def _exists_rel(self, rel):
        if rel in self.virtual_symlinks:
            return True
        host_path = self._safe_host_path(rel)
        return os.path.lexists(host_path)

    def _is_dir_rel(self, rel):
        if rel in self.virtual_symlinks:
            return False
        return os.path.isdir(self._safe_host_path(rel)) and not os.path.islink(self._safe_host_path(rel))

    def _reply(self, unique, err_code, payload=b""):
        hdr = struct.pack(OUT_HDR_FMT, 16 + len(payload), -err_code if err_code > 0 else err_code, unique)
        return hdr + payload

    def _cstr_at(self, buf, offset):
        end = buf.find(b"\x00", offset)
        if end < 0:
            raise FuseErrno(LINUX_EINVAL)
        return buf[offset:end].decode("ascii"), end + 1

    def handle_packet(self, pkt):
        if len(pkt) < 40:
            return self._reply(0, LINUX_EINVAL)
        _len, opcode, unique, nodeid, _uid, _gid, _pid, _pad = struct.unpack_from(IN_HDR_FMT, pkt, 0)
        body = pkt[40:]

        try:
            if opcode == OP_INIT:
                maj, min_v, max_ra, _flags = struct.unpack_from(INIT_IN_FMT, body, 0)
                if maj != FUSE_KERNEL_VERSION:
                    raise FuseErrno(LINUX_EINVAL)
                payload = struct.pack(
                    INIT_OUT_FMT,
                    FUSE_KERNEL_VERSION,
                    min(min_v, FUSE_KERNEL_MINOR_VERSION),
                    min(max_ra, 16384),
                    0,
                    16,
                    12,
                    self.max_write,
                    1,
                    0,
                    0,
                    0,
                    0, 0, 0, 0, 0, 0, 0,
                )
                return self._reply(unique, 0, payload)

            if opcode == OP_DESTROY:
                self.handles.clear()
                return self._reply(unique, 0)

            if opcode == OP_FORGET:
                return None

            if opcode == OP_LOOKUP:
                parent_rel = self._get_rel(nodeid)
                name, _ = self._cstr_at(body, 0)
                if name == ".":
                    child_rel = parent_rel
                elif name == "..":
                    child_rel = os.path.dirname(parent_rel) if parent_rel else ""
                else:
                    child_rel = self._child_rel(parent_rel, name)
                attr = self._stat_rel(child_rel)
                nid = attr[0]
                payload = struct.pack(ENTRY_OUT_FMT, nid, 1, 1, 1, 0, 0, *attr)
                return self._reply(unique, 0, payload)

            if opcode == OP_GETATTR:
                rel = self._get_rel(nodeid)
                attr = self._stat_rel(rel)
                payload = struct.pack(ATTR_OUT_FMT, 1, 0, 0, *attr)
                return self._reply(unique, 0, payload)

            if opcode == OP_SETATTR:
                valid, _p, _fh, size, *_rest = struct.unpack_from(SETATTR_IN_FMT, body, 0)
                mode_val = struct.unpack_from("<I", body, 68)[0]
                rel = self._get_rel(nodeid)
                host_path = self._safe_host_path(rel)
                if not os.path.lexists(host_path):
                    raise FuseErrno(LINUX_ENOENT)
                if (valid & FATTR_SIZE) != 0:
                    if os.path.isdir(host_path):
                        raise FuseErrno(LINUX_EISDIR)
                    with open(host_path, "r+b") as f:
                        f.truncate(size)
                if (valid & FATTR_MODE) != 0:
                    try:
                        os.chmod(host_path, mode_val & 0o777)
                    except OSError:
                        pass
                attr = self._stat_rel(rel)
                payload = struct.pack(ATTR_OUT_FMT, 1, 0, 0, *attr)
                return self._reply(unique, 0, payload)

            if opcode == OP_OPEN or opcode == OP_OPENDIR:
                flags, _oflags = struct.unpack_from(OPEN_IN_FMT, body, 0)
                rel = self._get_rel(nodeid)
                if not self._exists_rel(rel):
                    raise FuseErrno(LINUX_ENOENT)
                is_dir = self._is_dir_rel(rel)
                if opcode == OP_OPENDIR and not is_dir:
                    raise FuseErrno(LINUX_ENOTDIR)
                if opcode == OP_OPEN and is_dir:
                    raise FuseErrno(LINUX_EISDIR)
                fh = self.next_fh
                self.next_fh += 1
                self.handles[fh] = {"rel": rel, "is_dir": is_dir, "flags": flags}
                return self._reply(unique, 0, struct.pack(OPEN_OUT_FMT, fh, 0, 0))

            if opcode == OP_CREATE:
                flags, mode, _umask, _oflags = struct.unpack_from(CREATE_IN_FMT, body, 0)
                parent_rel = self._get_rel(nodeid)
                if not self._is_dir_rel(parent_rel):
                    raise FuseErrno(LINUX_ENOTDIR)
                name, _ = self._cstr_at(body, 16)
                child_rel = self._child_rel(parent_rel, name)
                host_path = self._safe_host_path(child_rel)
                if os.path.lexists(host_path):
                    raise FuseErrno(LINUX_EEXIST)
                with open(host_path, "wb"):
                    pass
                try:
                    os.chmod(host_path, mode & 0o777)
                except OSError:
                    pass
                attr = self._stat_rel(child_rel)
                nid = attr[0]
                fh = self.next_fh
                self.next_fh += 1
                self.handles[fh] = {"rel": child_rel, "is_dir": False, "flags": flags}
                payload = struct.pack(ENTRY_OUT_FMT, nid, 1, 1, 1, 0, 0, *attr) + struct.pack(
                    OPEN_OUT_FMT, fh, 0, 0
                )
                return self._reply(unique, 0, payload)

            if opcode == OP_READ:
                fh, offset, size, *_r = struct.unpack_from(READ_IN_FMT, body, 0)
                h = self.handles.get(fh)
                if h is None:
                    raise FuseErrno(LINUX_EBADF)
                host_path = self._safe_host_path(h["rel"])
                with open(host_path, "rb") as f:
                    f.seek(offset)
                    data = f.read(size)
                return self._reply(unique, 0, data)

            if opcode == OP_WRITE:
                fh, offset, size, *_w = struct.unpack_from(WRITE_IN_FMT, body, 0)
                h = self.handles.get(fh)
                if h is None:
                    raise FuseErrno(LINUX_EBADF)
                data = body[40 : 40 + size]
                host_path = self._safe_host_path(h["rel"])
                mode = "r+b" if os.path.exists(host_path) else "w+b"
                with open(host_path, mode) as f:
                    f.seek(offset)
                    wrote = f.write(data)
                    f.flush()
                return self._reply(unique, 0, struct.pack(WRITE_OUT_FMT, wrote, 0))

            if opcode == OP_FLUSH or opcode == OP_FSYNC or opcode == OP_FSYNCDIR:
                fh = struct.unpack_from("<Q", body, 0)[0]
                if fh not in self.handles:
                    raise FuseErrno(LINUX_EBADF)
                return self._reply(unique, 0)

            if opcode == OP_RELEASE or opcode == OP_RELEASEDIR:
                fh = struct.unpack_from("<Q", body, 0)[0]
                self.handles.pop(fh, None)
                return self._reply(unique, 0)

            if opcode == OP_MKDIR:
                mode, _umask = struct.unpack_from(MKDIR_IN_FMT, body, 0)
                parent_rel = self._get_rel(nodeid)
                name, _ = self._cstr_at(body, 8)
                child_rel = self._child_rel(parent_rel, name)
                host_path = self._safe_host_path(child_rel)
                os.mkdir(host_path, mode & 0o777)
                attr = self._stat_rel(child_rel)
                payload = struct.pack(ENTRY_OUT_FMT, attr[0], 1, 1, 1, 0, 0, *attr)
                return self._reply(unique, 0, payload)

            if opcode == OP_UNLINK:
                parent_rel = self._get_rel(nodeid)
                name, _ = self._cstr_at(body, 0)
                child_rel = self._child_rel(parent_rel, name)
                if child_rel in self.virtual_symlinks:
                    self._drop_rel(child_rel)
                    return self._reply(unique, 0)
                host_path = self._safe_host_path(child_rel)
                if not os.path.lexists(host_path):
                    raise FuseErrno(LINUX_ENOENT)
                if os.path.isdir(host_path) and not os.path.islink(host_path):
                    raise FuseErrno(LINUX_EISDIR)
                os.unlink(host_path)
                self._drop_rel(child_rel)
                return self._reply(unique, 0)

            if opcode == OP_RMDIR:
                parent_rel = self._get_rel(nodeid)
                name, _ = self._cstr_at(body, 0)
                child_rel = self._child_rel(parent_rel, name)
                host_path = self._safe_host_path(child_rel)
                if not os.path.lexists(host_path):
                    raise FuseErrno(LINUX_ENOENT)
                if not os.path.isdir(host_path):
                    raise FuseErrno(LINUX_ENOTDIR)
                os.rmdir(host_path)
                self._drop_rel(child_rel)
                return self._reply(unique, 0)

            if opcode == OP_RENAME or opcode == OP_RENAME2:
                if opcode == OP_RENAME2:
                    newdir, rflags, _p = struct.unpack_from(RENAME2_IN_FMT, body, 0)
                    pos = 16
                else:
                    (newdir,) = struct.unpack_from(RENAME_IN_FMT, body, 0)
                    rflags = 0
                    pos = 8
                if (rflags & ~FUSE_RENAME_NOREPLACE) != 0:
                    raise FuseErrno(LINUX_EINVAL)
                old_parent_rel = self._get_rel(nodeid)
                new_parent_rel = self._get_rel(newdir)
                old_name, pos = self._cstr_at(body, pos)
                new_name, _ = self._cstr_at(body, pos)
                old_rel = self._child_rel(old_parent_rel, old_name)
                new_rel = self._child_rel(new_parent_rel, new_name)

                if not self._exists_rel(old_rel):
                    raise FuseErrno(LINUX_ENOENT)
                if old_rel == new_rel:
                    return self._reply(unique, 0)
                if (rflags & FUSE_RENAME_NOREPLACE) != 0 and self._exists_rel(new_rel):
                    raise FuseErrno(LINUX_EEXIST)

                old_is_dir = self._is_dir_rel(old_rel)
                if self._exists_rel(new_rel):
                    new_is_dir = self._is_dir_rel(new_rel)
                    if old_is_dir and not new_is_dir:
                        raise FuseErrno(LINUX_ENOTDIR)
                    if not old_is_dir and new_is_dir:
                        raise FuseErrno(LINUX_EISDIR)

                if old_is_dir and new_rel.startswith(old_rel + os.sep):
                    raise FuseErrno(LINUX_EINVAL)

                if old_rel in self.virtual_symlinks:
                    tgt = self.virtual_symlinks.pop(old_rel)
                    self.virtual_symlinks[new_rel] = tgt
                    self._rename_tracked_tree(old_rel, new_rel)
                    return self._reply(unique, 0)

                old_hp = self._safe_host_path(old_rel)
                new_hp = self._safe_host_path(new_rel)
                if os.path.isdir(new_hp):
                    os.rmdir(new_hp)
                os.replace(old_hp, new_hp)
                self._rename_tracked_tree(old_rel, new_rel)
                return self._reply(unique, 0)

            if opcode == OP_SYMLINK:
                parent_rel = self._get_rel(nodeid)
                link_name, pos = self._cstr_at(body, 0)
                target, _ = self._cstr_at(body, pos)
                link_rel = self._child_rel(parent_rel, link_name)
                if self._exists_rel(link_rel):
                    raise FuseErrno(LINUX_EEXIST)
                host_path = self._safe_host_path(link_rel)
                try:
                    os.symlink(target, host_path)
                except OSError:
                    # Windows non-admin accounts disallow os.symlink (WinError 1314).
                    self.virtual_symlinks[link_rel] = target
                attr = self._stat_rel(link_rel)
                payload = struct.pack(ENTRY_OUT_FMT, attr[0], 1, 1, 1, 0, 0, *attr)
                return self._reply(unique, 0, payload)

            if opcode == OP_READLINK:
                rel = self._get_rel(nodeid)
                if rel in self.virtual_symlinks:
                    return self._reply(unique, 0, self.virtual_symlinks[rel].encode("ascii"))
                host_path = self._safe_host_path(rel)
                if not os.path.islink(host_path):
                    raise FuseErrno(LINUX_EINVAL)
                target = os.readlink(host_path)
                return self._reply(unique, 0, target.encode("ascii"))

            if opcode == OP_READDIR:
                fh, offset, max_size, *_r = struct.unpack_from(READ_IN_FMT, body, 0)
                h = self.handles.get(fh)
                if h is None or not h["is_dir"]:
                    raise FuseErrno(LINUX_EBADF)
                dir_rel = h["rel"]
                dir_hp = self._safe_host_path(dir_rel)
                parent_rel = os.path.dirname(dir_rel) if dir_rel else ""

                dir_attr = self._stat_rel(dir_rel)
                parent_attr = self._stat_rel(parent_rel)
                entries = [
                    (dir_attr[0], b".", 4),
                    (parent_attr[0], b"..", 4),
                ]

                names = sorted(os.listdir(dir_hp))
                for v_rel in sorted(self.virtual_symlinks.keys()):
                    if os.path.dirname(v_rel) == dir_rel:
                        bn = os.path.basename(v_rel)
                        if bn not in names:
                            names.append(bn)
                names.sort()

                for nm in names:
                    crel = self._child_rel(dir_rel, nm)
                    cattr = self._stat_rel(crel)
                    dtype = (cattr[9] >> 12) & 0xF
                    entries.append((cattr[0], nm.encode("ascii", errors="replace"), dtype))

                out = bytearray()
                for idx in range(offset, len(entries)):
                    e_ino, e_name, e_dt = entries[idx]
                    rec_len = (24 + len(e_name) + 7) & ~7
                    if len(out) + rec_len > max_size:
                        break
                    rec = bytearray(rec_len)
                    struct.pack_into(DIRENT_FMT, rec, 0, e_ino, idx + 1, len(e_name), e_dt)
                    rec[24 : 24 + len(e_name)] = e_name
                    out.extend(rec)
                return self._reply(unique, 0, bytes(out))

            if opcode == OP_STATFS:
                usage = shutil.disk_usage(self.root)
                bsize = 4096
                payload = struct.pack(
                    STATFS_FMT,
                    usage.total // bsize,
                    usage.free // bsize,
                    usage.free // bsize,
                    1024,
                    512,
                    bsize,
                    255,
                    bsize,
                    0,
                    0, 0, 0, 0, 0, 0,
                )
                return self._reply(unique, 0, payload)

            raise FuseErrno(LINUX_ENOSYS)
        except Exception as exc:
            return self._reply(unique, to_linux_errno(exc))


def serve_loop(srv_sock, handler):
    conn, _addr = srv_sock.accept()
    with conn:
        while True:
            len_raw = recv_exact(conn, 4)
            if len_raw is None:
                break
            total_len = struct.unpack("<I", len_raw)[0]
            if total_len < 40 or total_len > 65536:
                break
            rest = recv_exact(conn, total_len - 4)
            if rest is None:
                break
            resp = handler.handle_packet(len_raw + rest)
            if resp is not None:
                conn.sendall(resp)


def main():
    parser = argparse.ArgumentParser(description="Clean-sheet host directory FUSE daemon for Tinux")
    parser.add_argument("--root", required=True, help="Host directory to share")
    parser.add_argument("--port", type=int, default=0, help="TCP port (0 for ephemeral)")
    parser.add_argument("--port-file", required=True, help="File to receive the bound port")
    parser.add_argument("--tag", default="tinux_host", help="VirtIO-FS mount tag")
    args = parser.parse_args()

    os.makedirs(args.root, exist_ok=True)
    handler = HostFuseServer(args.root)

    srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_sock.bind(("127.0.0.1", args.port))
    srv_sock.listen(4)
    bound_port = srv_sock.getsockname()[1]

    tmp_port = args.port_file + ".tmp"
    with open(tmp_port, "w", encoding="ascii") as f:
        f.write(f"{bound_port}\n")
    os.replace(tmp_port, args.port_file)

    try:
        serve_loop(srv_sock, handler)
    finally:
        srv_sock.close()


if __name__ == "__main__":
    main()
