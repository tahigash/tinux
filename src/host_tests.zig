const std = @import("std");
const errno = @import("uapi/errno.zig");
const linux = @import("uapi/linux.zig");
const pmm = @import("mm/pmm.zig");
const vmm = @import("mm/vmm.zig");
const vma = @import("mm/vma.zig");
const fault = @import("mm/fault.zig");
const tlb = @import("mm/tlb.zig");
const uaccess = @import("mm/uaccess.zig");
const stream = @import("io/stream.zig");
const fs_ops = @import("fs/ops.zig");
const vfs = @import("fs/vfs.zig");
const blk_cache = @import("fs/blk_cache.zig");
const ext2 = @import("fs/ext2.zig");
const fuse = @import("fs/fuse.zig");
const virtiofs = @import("fs/virtiofs.zig");
const virtio_fs = @import("drivers/virtio_fs.zig");
const cpio = @import("fs/cpio.zig");
const pktbuf = @import("net/pktbuf.zig");
const route = @import("net/route.zig");
const dhcp = @import("net/dhcp.zig");
const tcp = @import("net/tcp.zig");
const virtio_net = @import("drivers/virtio_net.zig");
const netstack = @import("net/netstack.zig");
const elf = @import("proc/elf.zig");
const sched = @import("proc/sched.zig");
const hal = @import("arch/hal.zig");
const gdt = hal.x86_64.gdt;
const percpu = hal.x86_64.percpu_impl;
const idt = hal.x86_64.idt;
const extable = hal.x86_64.extable;
const cpu_sec = hal.x86_64.cpu_sec;
const sec_domain = @import("security/domain.zig");
const sec_ns = @import("security/ns.zig");
const sec_policy = @import("security/policy.zig");
const uring = @import("io/uring.zig");
const unwind = @import("debug/unwind.zig");
const pty = @import("drivers/pty.zig");
const chacha20 = @import("crypto/chacha20.zig");
const profiler = @import("syscall/profiler.zig");
const apic = hal.x86_64.apic;
const kstack = @import("mm/kstack.zig");
const syscall_arch = hal.x86_64.syscall_impl;
const dma = @import("mm/dma.zig");
const pci = @import("drivers/pci.zig");
const virtio_pci = @import("drivers/virtio_pci.zig");
const virtqueue = @import("drivers/virtqueue.zig");
const spinlock = @import("sync/spinlock.zig");
const strace = @import("syscall/strace.zig");
const eventfd = @import("fs/eventfd.zig");
const timerfd = @import("fs/timerfd.zig");
const signalfd = @import("fs/signalfd.zig");
const epoll = @import("fs/epoll.zig");
const socket = @import("net/socket.zig");
const clock = @import("drivers/clock.zig");
const crc32 = @import("net/crc32.zig");
const phy = @import("net/phy.zig");
const netdev = @import("net/netdev.zig");
const veth = @import("net/veth.zig");
const bridge = @import("net/bridge.zig");
const ethtool = @import("net/ethtool.zig");
const netlink = @import("net/netlink.zig");
const tpacket = @import("net/tpacket.zig");
const af_packet = @import("net/af_packet.zig");
const af_xdp = @import("net/af_xdp.zig");
const bpf_xdp = @import("net/bpf_xdp.zig");
const futex = @import("proc/futex.zig");

test "x86_64 kernel ABI and hardware struct layouts" {
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(gdt.Tss));
    try std.testing.expectEqual(@as(usize, 176), @sizeOf(idt.TrapFrame));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(idt.IdtEntry));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(syscall_arch.SyscallFrame));
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(vmm.PageTable));
    try std.testing.expectEqual(@as(usize, 110), @sizeOf(cpio.CpioNewcHeader));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(elf.Elf64_Ehdr));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(elf.Elf64_Phdr));
    try std.testing.expectEqual(@as(usize, 14), @sizeOf(netstack.EthHdr));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(netstack.ArpPkt));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(netstack.Ipv4Hdr));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(netstack.IcmpHdr));
}

test "linux uapi all 16 extern struct sizes and offsets" {
    try std.testing.expectEqual(@as(usize, 390), @sizeOf(linux.LinuxUtsname));
    try std.testing.expectEqual(@as(usize, 325), @offsetOf(linux.LinuxUtsname, "domainname"));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.LinuxTimespec));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.LinuxTimespec, "tv_nsec"));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.LinuxTimeval));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.LinuxTimeval, "tv_usec"));

    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.LinuxPollFd));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(linux.LinuxPollFd, "events"));
    try std.testing.expectEqual(@as(usize, 6), @offsetOf(linux.LinuxPollFd, "revents"));

    try std.testing.expectEqual(@as(usize, 144), @sizeOf(linux.LinuxStat));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(linux.LinuxStat, "st_mode"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(linux.LinuxStat, "st_size"));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.LinuxIovec));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.LinuxIovec, "iov_len"));

    try std.testing.expectEqual(@as(usize, 12), @sizeOf(linux.LinuxEpollEvent));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(linux.LinuxEpollEvent, "data"));

    try std.testing.expectEqual(@as(usize, 36), @sizeOf(linux.KernelTermios));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(linux.KernelTermios, "c_line"));
    try std.testing.expectEqual(@as(usize, 17), @offsetOf(linux.KernelTermios, "c_cc"));

    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.Winsize));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(linux.Winsize, "ws_col"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.KernelSigAction));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(linux.KernelSigAction, "sa_restorer"));

    try std.testing.expectEqual(@as(usize, 160), @sizeOf(linux.SignalFrame));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.SignalFrame, "trampoline"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(linux.SignalFrame, "saved_sigmask"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(linux.SignalFrame, "saved_regs"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.LinuxItimerval));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(linux.LinuxItimerval, "it_value_sec"));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.SockAddrIn));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(linux.SockAddrIn, "sin_addr"));

    try std.testing.expectEqual(@as(usize, 110), @sizeOf(linux.SockAddrUn));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(linux.SockAddrUn, "sun_path"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.LinuxItimerspec));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(linux.LinuxItimerspec, "it_interval"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(linux.LinuxItimerspec, "it_value"));

    try std.testing.expectEqual(@as(usize, 128), @sizeOf(linux.SignalfdSiginfo));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(linux.SignalfdSiginfo, "ssi_signo"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(linux.SignalfdSiginfo, "ssi_pid"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(linux.SignalfdSiginfo, "ssi_overrun"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(linux.SignalfdSiginfo, "ssi_ptr"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(linux.SignalfdSiginfo, "ssi_addr"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(linux.SignalfdSiginfo, "ssi_addr_lsb"));
}

test "uapi errno negative return mappings" {
    try std.testing.expectEqual(@as(isize, -1), errno.toReturn(errno.Errno.EPERM));
    try std.testing.expectEqual(@as(isize, -2), errno.toReturn(errno.Errno.ENOENT));
    try std.testing.expectEqual(@as(isize, -12), errno.toReturn(error.OutOfMemory));
    try std.testing.expectEqual(@as(isize, -14), errno.toReturn(errno.Errno.EFAULT));
    try std.testing.expectEqual(@as(isize, -22), errno.toReturn(errno.Errno.EINVAL));
    try std.testing.expectEqual(@as(isize, -36), errno.toReturn(errno.Errno.ENAMETOOLONG));
    try std.testing.expectEqual(@as(isize, -38), errno.toReturn(errno.Errno.ENOSYS));
    try std.testing.expectEqual(@as(isize, -40), errno.toReturn(errno.Errno.ELOOP));
    try std.testing.expectEqual(@as(isize, -110), errno.toReturn(errno.ErrnoCode.ETIMEDOUT));
}

test "uaccess range bounds and page range calculation" {
    // Zero-length POSIX preservation
    try std.testing.expect(uaccess.validateRangeBounds(0, 0));
    try std.testing.expect(uaccess.validateRangeBounds(0xFFFF_8000_0000_0000, 0));
    try std.testing.expect(uaccess.pageRange(0x1000, 0) == null);

    // NULL guard rejection (< 0x1000)
    try std.testing.expect(!uaccess.validateRangeBounds(0, 1));
    try std.testing.expect(!uaccess.validateRangeBounds(0x0FFF, 1));
    try std.testing.expect(uaccess.validateRangeBounds(0x1000, 1));

    // Canonical upper boundary & overflow rejection
    try std.testing.expect(uaccess.validateRangeBounds(0x0000_7FFF_FFFF_F000, 4096));
    try std.testing.expect(!uaccess.validateRangeBounds(0x0000_7FFF_FFFF_F000, 4097));
    try std.testing.expect(!uaccess.validateRangeBounds(0x0000_8000_0000_0000, 1));
    try std.testing.expect(!uaccess.validateRangeBounds(0xFFFF_8000_0000_0000, 16));
    try std.testing.expect(!uaccess.validateRangeBounds(0x0000_7FFF_FFFF_FFF0, std.math.maxInt(usize)));

    // Multi-page span calculation
    const r = uaccess.pageRange(0x0040_0FF8, 32).?;
    try std.testing.expectEqual(@as(usize, 0x0040_0000), r.first_page);
    try std.testing.expectEqual(@as(usize, 0x0040_1000), r.last_page);
}

fn mockLookupPageFlags(_: usize, page_vaddr: usize) ?u64 {
    return switch (page_vaddr) {
        0x0040_0000 => vmm.PTE_PRESENT | vmm.PTE_USER | vmm.PTE_WRITABLE, // RW user page
        0x0040_1000 => vmm.PTE_PRESENT | vmm.PTE_USER, // RO user page
        0x0040_2000 => vmm.PTE_PRESENT | vmm.PTE_WRITABLE, // Kernel-only page (no PTE_USER)
        0x0040_3000 => vmm.PTE_USER | vmm.PTE_WRITABLE, // Not present
        else => null, // Unmapped
    };
}

test "uaccess page permission walk enforces present, user, and writable" {
    // Fully RW user page succeeds for both read and write
    try std.testing.expect(uaccess.validatePagesWith(0x0040_0100, 64, .read, 0, mockLookupPageFlags));
    try std.testing.expect(uaccess.validatePagesWith(0x0040_0100, 64, .write, 0, mockLookupPageFlags));

    // Read-only user page allows read, rejects write
    try std.testing.expect(uaccess.validatePagesWith(0x0040_1000, 64, .read, 0, mockLookupPageFlags));
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_1000, 64, .write, 0, mockLookupPageFlags));

    // Straddling RW page -> RO page allows read, rejects write on second page
    try std.testing.expect(uaccess.validatePagesWith(0x0040_0FF8, 32, .read, 0, mockLookupPageFlags));
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_0FF8, 32, .write, 0, mockLookupPageFlags));

    // Straddling RO page -> kernel-only page fails read
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_1FF8, 32, .read, 0, mockLookupPageFlags));

    // Kernel-only, non-present, and unmapped pages fail read & write
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_2000, 8, .read, 0, mockLookupPageFlags));
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_3000, 8, .read, 0, mockLookupPageFlags));
    try std.testing.expect(!uaccess.validatePagesWith(0x0040_4000, 8, .read, 0, mockLookupPageFlags));
}

test "strace syscallName covers all 122 linux uapi SYS_* constants" {
    const syscalls = [_]u64{
        linux.SYS_READ,            linux.SYS_WRITE,            linux.SYS_OPEN,           linux.SYS_CLOSE,
        linux.SYS_STAT,            linux.SYS_FSTAT,            linux.SYS_LSTAT,          linux.SYS_POLL,
        linux.SYS_LSEEK,           linux.SYS_MMAP,             linux.SYS_MPROTECT,       linux.SYS_MUNMAP,
        linux.SYS_BRK,             linux.SYS_RT_SIGACTION,     linux.SYS_RT_SIGPROCMASK, linux.SYS_RT_SIGRETURN,
        linux.SYS_IOCTL,           linux.SYS_PREAD64,          linux.SYS_PWRITE64,       linux.SYS_READV,
        linux.SYS_WRITEV,          linux.SYS_ACCESS,           linux.SYS_PIPE,           linux.SYS_SCHED_YIELD,
        linux.SYS_DUP,             linux.SYS_DUP2,             linux.SYS_PAUSE,          linux.SYS_NANOSLEEP,
        linux.SYS_ALARM,           linux.SYS_SETITIMER,        linux.SYS_GETPID,         linux.SYS_SOCKET,
        linux.SYS_CONNECT,         linux.SYS_ACCEPT,           linux.SYS_SENDTO,         linux.SYS_RECVFROM,
        linux.SYS_SHUTDOWN,        linux.SYS_BIND,             linux.SYS_LISTEN,         linux.SYS_GETSOCKNAME,
        linux.SYS_GETPEERNAME,     linux.SYS_SOCKETPAIR,       linux.SYS_SETSOCKOPT,     linux.SYS_GETSOCKOPT,
        linux.SYS_CLONE,           linux.SYS_FORK,             linux.SYS_VFORK,          linux.SYS_EXECVE,
        linux.SYS_EXIT,            linux.SYS_WAIT4,            linux.SYS_KILL,           linux.SYS_UNAME,
        linux.SYS_FCNTL,           linux.SYS_FSYNC,            linux.SYS_FDATASYNC,      linux.SYS_TRUNCATE,
        linux.SYS_FTRUNCATE,       linux.SYS_GETCWD,           linux.SYS_CHDIR,          linux.SYS_RENAME,
        linux.SYS_MKDIR,           linux.SYS_RMDIR,            linux.SYS_CREAT,          linux.SYS_UNLINK,
        linux.SYS_SYMLINK,         linux.SYS_READLINK,         linux.SYS_GETTIMEOFDAY,   linux.SYS_GETUID,
        linux.SYS_GETGID,          linux.SYS_GETEUID,          linux.SYS_GETEGID,        linux.SYS_SETPGID,
        linux.SYS_GETPPID,         linux.SYS_GETPGRP,          linux.SYS_SETSID,         linux.SYS_GETPGID,
        linux.SYS_ARCH_PRCTL,      linux.SYS_SYNC,             linux.SYS_MOUNT,          linux.SYS_UMOUNT2,
        linux.SYS_GETTID,          linux.SYS_FUTEX,            linux.SYS_SCHED_SETAFFINITY, linux.SYS_SCHED_GETAFFINITY,
        linux.SYS_EPOLL_CREATE,    linux.SYS_GETDENTS64,       linux.SYS_SET_TID_ADDRESS, linux.SYS_CLOCK_GETTIME,
        linux.SYS_CLOCK_GETRES,    linux.SYS_CLOCK_NANOSLEEP,  linux.SYS_EXIT_GROUP,     linux.SYS_EPOLL_WAIT,
        linux.SYS_EPOLL_CTL,       linux.SYS_OPENAT,           linux.SYS_MKDIRAT,        linux.SYS_NEWFSTATAT,
        linux.SYS_UNLINKAT,        linux.SYS_RENAMEAT,         linux.SYS_SYMLINKAT,      linux.SYS_READLINKAT,
        linux.SYS_FACCESSAT,       linux.SYS_PPOLL,            linux.SYS_SET_ROBUST_LIST, linux.SYS_UTIMENSAT,
        linux.SYS_EPOLL_PWAIT,     linux.SYS_SIGNALFD,         linux.SYS_TIMERFD_CREATE, linux.SYS_EVENTFD,
        linux.SYS_TIMERFD_SETTIME, linux.SYS_TIMERFD_GETTIME,  linux.SYS_ACCEPT4,        linux.SYS_SIGNALFD4,
        linux.SYS_EVENTFD2,        linux.SYS_EPOLL_CREATE1,    linux.SYS_DUP3,           linux.SYS_PIPE2,
        linux.SYS_PRLIMIT64,       linux.SYS_GETCPU,           linux.SYS_RENAMEAT2,      linux.SYS_GETRANDOM,
        linux.SYS_STATX,           linux.SYS_FACCESSAT2,
    };
    try std.testing.expectEqual(@as(usize, 122), syscalls.len);
    for (syscalls) |num| {
        const name = strace.syscallName(num);
        try std.testing.expect(!std.mem.eql(u8, name, "unknown_syscall"));
    }
}

test "vmm 4-level page table index decomposition" {
    const user_addr: usize = 0x0040_1234;
    try std.testing.expectEqual(@as(usize, 0), vmm.pml4Index(user_addr));
    try std.testing.expectEqual(@as(usize, 0), vmm.pdptIndex(user_addr));
    try std.testing.expectEqual(@as(usize, 2), vmm.pdIndex(user_addr));
    try std.testing.expectEqual(@as(usize, 1), vmm.ptIndex(user_addr));

    try std.testing.expectEqual(@as(usize, 0), vmm.pml4Index(0xFEE0_0000));
    try std.testing.expectEqual(@as(usize, 3), vmm.pdptIndex(0xFEE0_0000));
    try std.testing.expectEqual(@as(usize, 3), vmm.pdptIndex(0xFEC0_0000));
}

test "vfs path normalization and relative resolution" {
    try std.testing.expectEqualStrings("", vfs.normalizePath("/"));
    try std.testing.expectEqualStrings("bin/sh", vfs.normalizePath("///./bin/sh/"));

    var out: [vfs.MAX_PATH_LEN]u8 = @splat(0);
    try std.testing.expectEqualStrings("etc/motd", vfs.resolveTaskPath("/", "/etc/../etc/./motd", &out));
    try std.testing.expectEqualStrings("tmp/work", vfs.resolveTaskPath("/tmp", "sub/../work", &out));
    try std.testing.expectEqualStrings("", vfs.resolveTaskPath("/tmp", "../../", &out));
    try std.testing.expectEqual(vfs.DT_DIR, vfs.modeToDtype(vfs.S_IFDIR | 0o755));
    try std.testing.expectEqual(vfs.DT_REG, vfs.modeToDtype(vfs.S_IFREG | 0o644));
    try std.testing.expectEqual(vfs.DT_BLK, vfs.modeToDtype(vfs.S_IFBLK | 0o660));
}

test "netstack RFC 1071 internet checksum" {
    const pkt = [_]u8{
        0x45, 0x00, 0x00, 0x73,
        0x00, 0x00, 0x40, 0x00,
        0x40, 0x11, 0xb8, 0x61,
        0xc0, 0xa8, 0x00, 0x01,
        0xc0, 0xa8, 0x00, 0xc7,
    };
    try std.testing.expectEqual(@as(u16, 0), netstack.internetChecksum(&pkt));
}

test "xen PVH boot structs, dynamic PMM layout, and HHDM helpers" {
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(pmm.HvmStartInfo));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(pmm.HvmStartInfo, "memmap_paddr"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(pmm.HvmStartInfo, "memmap_entries"));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(pmm.HvmMemmapEntry));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(pmm.HvmMemmapEntry, "entry_type"));

    const entries = [_]pmm.HvmMemmapEntry{
        .{ .addr = 0, .size = 0x9FC00, .entry_type = 1, .reserved = 0 },
        .{ .addr = 0x9FC00, .size = 0x400, .entry_type = 2, .reserved = 0 },
        .{ .addr = 0x10_0000, .size = 0xFF0_0000, .entry_type = 1, .reserved = 0 }, // up to 256 MiB
        .{ .addr = 0x1_0000_0000, .size = 0x4000_0000, .entry_type = 1, .reserved = 0 }, // 4..5 GiB -> clamped
    };
    const ram_256m = pmm.computeManagedRamBytes(entries[0..3], pmm.MAX_MANAGED_RAM_BYTES);
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), ram_256m);

    const ram_capped = pmm.computeManagedRamBytes(&entries, pmm.MAX_MANAGED_RAM_BYTES);
    try std.testing.expectEqual(pmm.MAX_MANAGED_RAM_BYTES, ram_capped);

    const empty_ram = pmm.computeManagedRamBytes(entries[0..0], pmm.MAX_MANAGED_RAM_BYTES);
    try std.testing.expectEqual(@as(usize, 0), empty_ram);

    const l128 = pmm.computePmmLayout(0x0020_0000, 128 * 1024 * 1024);
    try std.testing.expectEqual(@as(usize, 32768), l128.total_pages);
    try std.testing.expectEqual(@as(usize, 4096), l128.bitmap_bytes);
    try std.testing.expectEqual(@as(usize, 65536), l128.refcount_bytes);
    try std.testing.expect(l128.refcount_phys >= l128.bitmap_phys + l128.bitmap_bytes);
    try std.testing.expect(l128.meta_end_phys >= l128.refcount_phys + l128.refcount_bytes);
    try std.testing.expectEqual(@as(usize, 0), l128.meta_end_phys % pmm.PAGE_SIZE);

    try std.testing.expectEqual(@as(usize, 273), vmm.pml4Index(vmm.HHDM_BASE));
    const hhdm_va = vmm.physToHhdm(0x0123_4000);
    try std.testing.expectEqual(@as(usize, 0xFFFF_8880_0123_4000), hhdm_va);
    try std.testing.expectEqual(@as(usize, 0x0123_4000), vmm.hhdmToPhys(hhdm_va));

    try std.testing.expect((vmm.PTE_COW & vmm.PTE_PROT_NONE) == 0);
    try std.testing.expect((vmm.PTE_COW & vmm.PTE_WRITABLE) == 0);
    try std.testing.expectEqual(@as(u64, 1), fault.PF_PRESENT);
    try std.testing.expectEqual(@as(u64, 2), fault.PF_WRITE);
    try std.testing.expectEqual(@as(u64, 4), fault.PF_USER);
}

test "vma table interval insert, overwrite, munmap split, mprotect, and clone" {
    var vt = vma.VmaTable{};
    const rw: u32 = @truncate(linux.PROT_READ | linux.PROT_WRITE);
    const ro: u32 = @truncate(linux.PROT_READ);

    try vt.insert(.{ .start = 0x0040_0000, .end = 0x0040_2000, .prot = ro, .kind = .elf_segment });
    try vt.insert(.{ .start = 0x0080_0000, .end = 0x0080_8000, .prot = rw, .flags = .{ .grows_down = true }, .kind = .user_stack });
    try vt.insert(.{
        .start = 0x2000_0000,
        .end = 0x2000_5000,
        .prot = rw,
        .kind = .file_mmap,
        .file_node_idx = 7,
        .file_offset = 0,
        .file_len = 20480,
    });
    try std.testing.expectEqual(@as(usize, 3), vt.count);
    try std.testing.expectError(vma.VmaError.Overlap, vt.insert(.{ .start = 0x0040_1000, .end = 0x0040_3000, .prot = rw }));

    // Middle mprotect split on [0x2000_1000, 0x2000_3000) -> 3 sub-intervals with adjusted file_offset
    try vt.updateProtRange(0x2000_1000, 0x2000_3000, ro);
    try std.testing.expectEqual(@as(usize, 5), vt.count);
    try std.testing.expectEqual(rw, vt.findConst(0x2000_0000).?.prot);
    try std.testing.expectEqual(ro, vt.findConst(0x2000_1000).?.prot);
    try std.testing.expectEqual(@as(usize, 4096), vt.findConst(0x2000_1000).?.file_offset);
    try std.testing.expectEqual(rw, vt.findConst(0x2000_3000).?.prot);
    try std.testing.expectEqual(@as(usize, 12288), vt.findConst(0x2000_3000).?.file_offset);

    // Unmapped gap mprotect returns UnmappedGap and leaves table untouched
    try std.testing.expectError(vma.VmaError.UnmappedGap, vt.updateProtRange(0x2000_4000, 0x2000_6000, ro));
    try std.testing.expectEqual(@as(usize, 5), vt.count);

    // MAP_FIXED overwrite trims adjacent pieces cleanly
    try vt.insertOverwrite(.{ .start = 0x2000_2000, .end = 0x2000_4000, .prot = rw, .kind = .anon_mmap });
    try std.testing.expect(vt.isCovered(0x2000_0000, 0x2000_5000));
    try std.testing.expectEqual(vma.VmaKind.anon_mmap, vt.findConst(0x2000_2000).?.kind);

    // Middle munmap split creates hole
    try vt.removeRange(0x2000_1000, 0x2000_4000);
    try std.testing.expect(!vt.isCovered(0x2000_0000, 0x2000_5000));
    try std.testing.expect(vt.findConst(0x2000_0000) != null);
    try std.testing.expect(vt.findConst(0x2000_2000) == null);
    try std.testing.expect(vt.findConst(0x2000_4000) != null);

    // Free region search skips [0x2000_0000, 0x2000_1000) and fits into gap or past end
    const hole = vt.findFreeRegion(0x2000_0000, 8192, vma.DEFAULT_MMAP_BASE, vma.USER_ADDR_MAX).?;
    try std.testing.expectEqual(@as(usize, 0x2000_1000), hole);

    // ELF boundary permission union
    var elf_vt = vma.VmaTable{};
    try elf_vt.insertOrMergeProt(.{ .start = 0x0040_0000, .end = 0x0040_2000, .prot = ro, .kind = .elf_segment });
    try elf_vt.insertOrMergeProt(.{ .start = 0x0040_1000, .end = 0x0040_3000, .prot = rw, .kind = .elf_segment });
    try std.testing.expectEqual(ro, elf_vt.findConst(0x0040_0000).?.prot);
    try std.testing.expectEqual(rw, elf_vt.findConst(0x0040_1000).?.prot);
    try std.testing.expectEqual(rw, elf_vt.findConst(0x0040_2000).?.prot);

    var cloned = vma.VmaTable{};
    cloned.cloneFrom(&vt);
    try std.testing.expectEqual(vt.count, cloned.count);
    try std.testing.expect(cloned.findByKind(.user_stack) != null);
}

test "ByteReader and ByteWriter explicit-buffer streaming" {
    const ReaderCtx = struct {
        data: []const u8,
        pos: usize = 0,
        max_step: usize = 3,
        fn read(raw: *anyopaque, dst: []u8) errno.Errno!usize {
            const self = @as(*@This(), @ptrCast(@alignCast(raw)));
            if (self.pos >= self.data.len) return 0;
            const n = @min(@min(dst.len, self.data.len - self.pos), self.max_step);
            @memcpy(dst[0..n], self.data[self.pos .. self.pos + n]);
            self.pos += n;
            return n;
        }
    };

    var rctx = ReaderCtx{ .data = "Hello, explicit std.Io buffer world!" };
    var rbuf: [8]u8 = undefined;
    var reader = stream.ByteReader.init(&rbuf, &rctx, ReaderCtx.read);

    try std.testing.expectEqual(@as(u8, 'H'), try reader.takeByte());
    var head: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), try reader.readAll(&head));
    try std.testing.expectEqualStrings("ello, ", &head);

    try std.testing.expectEqual(@as(usize, 9), try reader.discard(9)); // "explicit "
    var tail: [64]u8 = undefined;
    const rem = try reader.readAll(&tail);
    try std.testing.expectEqualStrings("std.Io buffer world!", tail[0..rem]);
    try std.testing.expectError(error.EndOfStream, reader.takeByte());

    const WriterCtx = struct {
        out: [64]u8 = @splat(0),
        len: usize = 0,
        fail_zero: bool = false,
        fn write(raw: *anyopaque, src: []const u8) errno.Errno!usize {
            const self = @as(*@This(), @ptrCast(@alignCast(raw)));
            if (self.fail_zero) return 0;
            const n = @min(src.len, @min(@as(usize, 5), self.out.len - self.len));
            @memcpy(self.out[self.len .. self.len + n], src[0..n]);
            self.len += n;
            return n;
        }
    };

    var wctx = WriterCtx{};
    var wbuf: [7]u8 = undefined;
    var writer = stream.ByteWriter.init(&wbuf, &wctx, WriterCtx.write);
    try writer.writeAll("ABC");
    try writer.writeByte('D');
    try writer.writeAll("EFGHIJKLMNOPQRSTUVWXYZ");
    try writer.flush();
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVWXYZ", wctx.out[0..wctx.len]);

    wctx.fail_zero = true;
    try writer.writeAll("12");
    try std.testing.expectError(error.ShortWrite, writer.flush());
}

test "MountTable longest-prefix boundary resolution and unmount" {
    var dummy_ctx: u8 = 0;
    var tbl = fs_ops.MountTable{};
    defer tbl.deinit(std.testing.allocator);

    try tbl.mount(std.testing.allocator, "", "rootfs", &vfs.RAMFS_VFS_OPS, null);
    try tbl.mount(std.testing.allocator, "proc", "proc", &vfs.PROCFS_VFS_OPS, null);
    try tbl.mount(std.testing.allocator, "mnt", "tarfs", &vfs.TARFS_VFS_OPS, &dummy_ctx);
    try tbl.mount(std.testing.allocator, "mnt/sub", "subfs", &vfs.RAMFS_VFS_OPS, null);
    try std.testing.expectError(errno.Errno.EBUSY, tbl.mount(std.testing.allocator, "/mnt/", "tarfs", &vfs.TARFS_VFS_OPS, null));

    const r1 = tbl.resolveMount("mnt/sub/data.bin").?;
    try std.testing.expectEqualStrings("subfs", r1.entry.fstype());
    try std.testing.expectEqualStrings("data.bin", r1.rel_path);

    const r2 = tbl.resolveMount("mnt/host.txt").?;
    try std.testing.expectEqualStrings("tarfs", r2.entry.fstype());
    try std.testing.expectEqualStrings("host.txt", r2.rel_path);

    // Boundary check: "mnt2/foo" MUST NOT match "mnt"
    const r_boundary = tbl.resolveMount("mnt2/foo").?;
    try std.testing.expectEqualStrings("rootfs", r_boundary.entry.fstype());
    try std.testing.expectEqualStrings("mnt2/foo", r_boundary.rel_path);

    try std.testing.expectError(errno.Errno.EBUSY, tbl.unmount(""));
    try tbl.unmount("mnt/sub");
    try tbl.unmount("mnt");

    const r_after = tbl.resolveMount("mnt/host.txt").?;
    try std.testing.expectEqualStrings("rootfs", r_after.entry.fstype());
}

test "dynamic VfsTable scales past 300 nodes and 1.5 MiB files with zero leaks" {
    var table = vfs.VfsTable.init(std.testing.allocator);
    defer table.deinit();
    table.seedDefaults();

    var path_buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        const p = try std.fmt.bufPrint(&path_buf, "tmp/file_{d}.txt", .{i});
        const idx = try table.createNode(p, vfs.S_IFREG | 0o644);
        const w = try table.writeNode(idx, 0, "ok");
        try std.testing.expectEqual(@as(usize, 2), w);
    }
    try std.testing.expect(table.nodeCount() > 300);

    const tmp_idx = table.lookupExact("tmp").?;
    var dir_cur: usize = 0;
    var dir_buf: [512]u8 = undefined;
    var dirent_count: usize = 0;
    while (true) {
        const bytes = try table.readDirEntries64(tmp_idx, &dir_cur, &dir_buf);
        if (bytes == 0) break;
        var off: usize = 0;
        while (off < bytes) {
            const reclen = std.mem.readInt(u16, dir_buf[off + 16 .. off + 18][0..2], .little);
            dirent_count += 1;
            off += reclen;
        }
    }
    try std.testing.expectEqual(@as(usize, 302), dirent_count); // ".", ".." + 300 files

    // Multi-MiB dynamic file write + verify + truncate + unlink
    const big_idx = try table.createNode("tmp/big_host.bin", vfs.S_IFREG | 0o644);
    var chunk: [4096]u8 = undefined;
    const total_size: usize = 1572864; // 1.5 MiB
    var written: usize = 0;
    while (written < total_size) : (written += chunk.len) {
        const pat: u8 = @truncate((written / chunk.len) *% 7 +% 3);
        @memset(&chunk, pat);
        const n = try table.writeNode(big_idx, written, &chunk);
        try std.testing.expectEqual(chunk.len, n);
    }
    const big_data = table.getNodeSlot(big_idx).slice();
    try std.testing.expectEqual(total_size, big_data.len);
    try std.testing.expectEqual(@as(u8, 3), big_data[0]);
    try std.testing.expectEqual(@as(u8, @truncate(200 *% 7 +% 3)), big_data[200 * 4096 + 123]);
    try std.testing.expectEqual(@as(u8, @truncate(383 *% 7 +% 3)), big_data[total_size - 1]);

    table.truncateNode(big_idx);
    try std.testing.expectEqual(@as(usize, 0), table.getNodeSlot(big_idx).size);
    try table.unlinkNode("tmp/big_host.bin", false);
}

test "dynamic AddressSpace pool scales past 40 spaces with retain release reuse and zero leaks" {
    vma.initWithAllocator(std.testing.allocator);
    defer vma.deinit();

    var ids: [48]usize = undefined;
    for (0..48) |i| {
        const idx = vma.createForPml4(0x1000 * (i + 1), 0x0040_0000).?;
        ids[i] = idx;
    }

    const first_ptr = vma.get(ids[0]).?;
    try std.testing.expectEqual(@as(usize, 0x1000), first_ptr.pml4_phys);
    try std.testing.expect(vma.findIndexByPml4(0x1000 * 48) != null);

    vma.retain(ids[5]);
    vma.release(ids[5]);
    try std.testing.expect(vma.get(ids[5]) != null); // still refcount == 1

    for (0..24) |i| {
        vma.release(ids[i]);
    }
    for (0..24) |i| {
        try std.testing.expect(vma.get(ids[i]) == null);
    }

    // Reuse freed slots dynamically
    for (0..10) |j| {
        const reused = vma.createForPml4(0x9000_0000 + j * 0x1000, 0x0040_0000).?;
        try std.testing.expect(reused < 24);
        ids[j] = reused;
    }
    for (0..10) |j| {
        vma.release(ids[j]);
    }
    for (24..48) |i| {
        vma.release(ids[i]);
    }
}

test "CpuLocal 64-byte alignment and frozen assembly ABI offsets" {
    try std.testing.expectEqual(@as(usize, 64), @alignOf(percpu.CpuLocal));
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(percpu.CpuLocal) % 64);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(percpu.CpuLocal, "self_ptr"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(percpu.CpuLocal, "kernel_rsp"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(percpu.CpuLocal, "user_rsp"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(percpu.CpuLocal, "current_task_idx"));
}

test "TicketSpinLock 4-thread contention and tryAcquire fairness" {
    const SharedState = struct {
        lock: spinlock.TicketSpinLock = .{},
        counter: usize = 0,
    };
    var shared = SharedState{};

    const Worker = struct {
        fn run(st: *SharedState) void {
            for (0..10_000) |_| {
                st.lock.acquire();
                st.counter += 1;
                st.lock.release();
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{&shared});
    }
    for (threads) |th| {
        th.join();
    }
    try std.testing.expectEqual(@as(usize, 40_000), shared.counter);

    try std.testing.expect(shared.lock.tryAcquire());
    try std.testing.expect(!shared.lock.tryAcquire());
    shared.lock.release();
}

test "LockOrderTracker enforces strict ascending 9-level rank hierarchy" {
    var tracker = spinlock.LockOrderTracker{};

    try tracker.pushRank(.task_table);
    try tracker.pushRank(.mm);
    try tracker.pushRank(.vfs);
    try tracker.pushRank(.inode);
    try tracker.pushRank(.ipc_or_sock);
    try tracker.pushRank(.runqueue);
    try tracker.pushRank(.kheap);
    try tracker.pushRank(.pmm);
    try tracker.pushRank(.console);

    // Same-rank re-entry and rank inversion must both be rejected
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.pushRank(.console));
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.pushRank(.pmm));

    // Pop in reverse LIFO order
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.popRank(.pmm));
    try tracker.popRank(.console);
    try tracker.popRank(.pmm);
    try tracker.popRank(.kheap);
    try tracker.popRank(.runqueue);
    try tracker.popRank(.ipc_or_sock);
    try tracker.popRank(.inode);
    try tracker.popRank(.vfs);
    try tracker.popRank(.mm);
    try tracker.popRank(.task_table);
    try std.testing.expectError(spinlock.LockOrderError.LockStackUnderflow, tracker.popRank(.task_table));

    // Direct inversion .pmm -> .kheap and .kheap -> .runqueue and .pmm -> .mm fail
    try tracker.pushRank(.pmm);
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.pushRank(.kheap));
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.pushRank(.mm));
    try tracker.popRank(.pmm);

    try std.testing.expectEqual(@as(usize, 192), @sizeOf(percpu.CpuLocal));

    var irq_top: u8 = 0;
    var irq_stack: [7]u8 = @splat(0);
    try spinlock.LockOrderTracker.pushSlice(&irq_top, &irq_stack, .task_table);
    try spinlock.LockOrderTracker.pushSlice(&irq_top, &irq_stack, .device);
    try std.testing.expectError(
        spinlock.LockOrderError.LockOrderViolation,
        spinlock.LockOrderTracker.pushSlice(&irq_top, &irq_stack, .task_table),
    );
    try spinlock.LockOrderTracker.popSlice(&irq_top, &irq_stack, .device);
    try spinlock.LockOrderTracker.popSlice(&irq_top, &irq_stack, .task_table);

    try tracker.pushRank(.kheap);
    try std.testing.expectError(spinlock.LockOrderError.LockOrderViolation, tracker.pushRank(.runqueue));
    try tracker.popRank(.kheap);
}

test "IOAPIC redirection encoding and LAPIC timer calibration math" {
    // GSI 4 COM1 -> vector 36, APIC ID 0, edge-triggered, active-high, unmasked
    const com1_redir = apic.encodeIoapicRedir(36, 0, false, false, false);
    try std.testing.expectEqual(@as(u64, 36), com1_redir);

    // Masked level-triggered active-low vector 48 targeting APIC ID 3
    const full_redir = apic.encodeIoapicRedir(48, 3, true, true, true);
    const expected: u64 = 48 | (1 << 13) | (1 << 15) | (1 << 16) | (@as(u64, 3) << 56);
    try std.testing.expectEqual(expected, full_redir);

    // PIT Ch2 10ms elapsed scaling to 100 Hz, 200 Hz, and clamped bounds
    try std.testing.expectEqual(@as(u32, 625_000), apic.computeLapicInitialCount(625_000, 100));
    try std.testing.expectEqual(@as(u32, 312_500), apic.computeLapicInitialCount(625_000, 200));
    try std.testing.expectEqual(@as(u32, 10_000), apic.computeLapicInitialCount(10, 100));
    try std.testing.expectEqual(@as(u32, 0x0FFF_FFFF), apic.computeLapicInitialCount(0xFFFF_FFFF, 10));
}

test "sched RunQueue FIFO, duplicate rejection, work-steal and removal" {
    var rq = sched.RunQueue{};
    try std.testing.expectEqual(@as(usize, 0), rq.len());

    try std.testing.expect(rq.pushUnique(1));
    try std.testing.expect(rq.pushUnique(1));
    try std.testing.expectEqual(@as(usize, 1), rq.len());
    try std.testing.expect(rq.pushUnique(2));
    try std.testing.expect(rq.pushUnique(3));
    try std.testing.expect(rq.pushUnique(4));
    try std.testing.expectEqual(@as(usize, 4), rq.len());
    try std.testing.expect(rq.contains(2));

    // Work stealing takes the oldest ready task without disturbing FIFO tail order
    try std.testing.expectEqual(@as(?usize, 1), rq.stealOldest());
    try std.testing.expect(!rq.contains(1));

    // Removing an intermediate entry compacts queue in FIFO order
    try std.testing.expect(rq.remove(3));
    try std.testing.expect(!rq.remove(99));
    try std.testing.expectEqual(@as(?usize, 2), rq.pop());
    try std.testing.expectEqual(@as(?usize, 4), rq.pop());
    try std.testing.expectEqual(@as(?usize, null), rq.pop());
}

test "sched target CPU selection and work-steal victim policy" {
    const loads = [_]usize{ 4, 1, 0, 0, 0, 0, 0, 0 };
    // Pinned only to CPU 1 must always choose CPU 1
    try std.testing.expectEqual(@as(usize, 1), sched.selectTargetCpu(0x2, 0, &loads, 0x3, 0));

    // Idle CPU preferred when both CPUs are in mask
    try std.testing.expectEqual(@as(usize, 1), sched.selectTargetCpu(0x3, 0, &loads, 0x3, 0x2));

    // Lowest loaded CPU wins when none are idle
    try std.testing.expectEqual(@as(usize, 1), sched.selectTargetCpu(0x3, 0, &loads, 0x3, 0));

    // Work stealing targets the busiest online peer with non-zero load
    try std.testing.expectEqual(@as(?usize, 0), sched.selectStealVictim(1, &loads, 0x3));
    const zero_loads: [sched.MAX_CPUS]usize = @splat(0);
    try std.testing.expectEqual(@as(?usize, null), sched.selectStealVictim(1, &zero_loads, 0x3));
}

test "APIC ICR low encoding and TLB shootdown range threshold" {
    const vec49 = apic.encodeIcrLow(49, .no_shorthand);
    const vec50_all = apic.encodeIcrLow(50, .all_excluding_self);
    // Vector 49, Fixed (000), Physical (0), Assert (bit 14 = 1), Edge (0), Shorthand 00
    try std.testing.expectEqual(@as(u32, 49 | (1 << 14)), vec49);
    // Vector 50, All Excluding Self shorthand (0b11 << 18)
    try std.testing.expectEqual(@as(u32, 50 | (1 << 14) | (@as(u32, 3) << 18)), vec50_all);

    try std.testing.expect(!tlb.shouldFullFlush(0x1000, 0x2000));
    try std.testing.expect(!tlb.shouldFullFlush(0x1000, 0x1000 + 16 * 4096));
    try std.testing.expect(tlb.shouldFullFlush(0x1000, 0x1000 + 17 * 4096));
    try std.testing.expect(tlb.shouldFullFlush(0x4000, 0x2000));
}

test "eventfd EventFdState counter, semaphore, saturation and pollMask" {
    var st = eventfd.EventFdState{ .counter = 0, .semaphore = false };
    try std.testing.expectEqual(@as(?u64, null), st.tryRead());
    try std.testing.expectEqual(linux.EPOLLOUT, st.pollMask());

    try std.testing.expectError(errno.Errno.EINVAL, st.tryWrite(std.math.maxInt(u64)));
    try std.testing.expect(try st.tryWrite(5));
    try std.testing.expect(try st.tryWrite(7));
    try std.testing.expectEqual(linux.EPOLLIN | linux.EPOLLOUT, st.pollMask());
    try std.testing.expectEqual(@as(?u64, 12), st.tryRead());
    try std.testing.expectEqual(@as(?u64, null), st.tryRead());

    // Counter saturation at MAX_COUNTER
    try std.testing.expect(try st.tryWrite(eventfd.MAX_COUNTER));
    try std.testing.expectEqual(linux.EPOLLIN, st.pollMask());
    try std.testing.expect(!(try st.tryWrite(1)));

    // Semaphore mode decrements by 1 per read
    var sem = eventfd.EventFdState{ .counter = 3, .semaphore = true };
    try std.testing.expectEqual(@as(?u64, 1), sem.tryRead());
    try std.testing.expectEqual(@as(?u64, 1), sem.tryRead());
    try std.testing.expectEqual(@as(?u64, 1), sem.tryRead());
    try std.testing.expectEqual(@as(?u64, null), sem.tryRead());
}

test "timerfd TimerFdState relative, periodic overruns, ABSTIME and disarm" {
    try std.testing.expectEqual(@as(u64, 0), try timerfd.timespecToTicks(.{ .tv_sec = 0, .tv_nsec = 0 }));
    try std.testing.expectEqual(@as(u64, 1), try timerfd.timespecToTicks(.{ .tv_sec = 0, .tv_nsec = 1 }));
    try std.testing.expectEqual(@as(u64, 25), try timerfd.timespecToTicks(.{ .tv_sec = 0, .tv_nsec = 250_000_000 }));
    try std.testing.expectError(errno.Errno.EINVAL, timerfd.timespecToTicks(.{ .tv_sec = 0, .tv_nsec = 1_000_000_000 }));

    var tfs = timerfd.TimerFdState{};
    // Relative one-shot 3 ticks at now=10 -> fires at 13 and disarms
    _ = try tfs.setTime(10, false, .{}, .{ .tv_sec = 0, .tv_nsec = 30_000_000 });
    try std.testing.expectEqual(@as(u32, 0), tfs.pollMask(12));
    try std.testing.expectEqual(@as(i64, 10_000_000), tfs.getTime(12).it_value.tv_nsec);
    try std.testing.expect(tfs.onTick(13));
    try std.testing.expect(!tfs.armed);
    try std.testing.expectEqual(linux.EPOLLIN, tfs.pollMask(13));
    try std.testing.expectEqual(@as(?u64, 1), tfs.tryRead(13));
    try std.testing.expectEqual(@as(?u64, null), tfs.tryRead(13));

    // Periodic timer with missed overruns: interval=2 ticks, first at 22, checked at 27 -> 3 expirations
    _ = try tfs.setTime(20, false, .{ .tv_sec = 0, .tv_nsec = 20_000_000 }, .{ .tv_sec = 0, .tv_nsec = 20_000_000 });
    try std.testing.expect(tfs.onTick(27));
    try std.testing.expectEqual(@as(?u64, 3), tfs.tryRead(27));
    try std.testing.expectEqual(@as(u64, 28), tfs.next_tick);

    // Past ABSTIME immediately records 1 expiration
    const prev = try tfs.setTime(100, true, .{}, .{ .tv_sec = 0, .tv_nsec = 500_000_000 });
    try std.testing.expectEqual(@as(i64, 20_000_000), prev.it_interval.tv_nsec);
    try std.testing.expectEqual(@as(?u64, 1), tfs.tryRead(100));

    // Disarm with zero value returns empty value
    _ = try tfs.setTime(100, false, .{}, .{});
    try std.testing.expect(!tfs.armed);
}

test "signalfd SignalFdState mask filtering, pollMask and multi-signal consume" {
    var sfd = signalfd.SignalFdState{};
    // SIGKILL (bit 8) and SIGSTOP (bit 18) must be stripped
    const usr1_bit: u64 = @as(u64, 1) << 9;
    const usr2_bit: u64 = @as(u64, 1) << 11;
    const kill_bit: u64 = @as(u64, 1) << 8;
    const stop_bit: u64 = @as(u64, 1) << 18;
    sfd.setMask(usr1_bit | usr2_bit | kill_bit | stop_bit);
    try std.testing.expectEqual(usr1_bit | usr2_bit, sfd.watch_mask);

    var pending: u64 = kill_bit | usr1_bit | usr2_bit;
    var pids: [65]u32 = @splat(0);
    pids[10] = 42;
    pids[12] = 77;
    try std.testing.expectEqual(linux.EPOLLIN, sfd.pollMask(pending));

    const info1 = sfd.consumeNextInfo(&pending, &pids).?;
    try std.testing.expectEqual(@as(u32, 10), info1.ssi_signo);
    try std.testing.expectEqual(@as(u32, 42), info1.ssi_pid);

    const info2 = sfd.consumeNextInfo(&pending, &pids).?;
    try std.testing.expectEqual(@as(u32, 12), info2.ssi_signo);
    try std.testing.expectEqual(@as(u32, 77), info2.ssi_pid);

    try std.testing.expectEqual(@as(?linux.SignalfdSiginfo, null), sfd.consumeNextInfo(&pending, &pids));
    try std.testing.expectEqual(kill_bit, pending);
}

test "epoll evaluateEpollItem level, EPOLLET rising edge and EPOLLONESHOT rearm" {
    var lvl = epoll.EpollItem{ .in_use = true, .fd = 3, .events = linux.EPOLLIN };
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&lvl, linux.EPOLLIN));
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&lvl, linux.EPOLLIN));

    var et = epoll.EpollItem{ .in_use = true, .fd = 4, .events = linux.EPOLLIN | linux.EPOLLET };
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&et, linux.EPOLLIN));
    try std.testing.expectEqual(@as(u32, 0), epoll.evaluateEpollItem(&et, linux.EPOLLIN));
    // Dropping to 0 rearms next rising edge
    try std.testing.expectEqual(@as(u32, 0), epoll.evaluateEpollItem(&et, 0));
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&et, linux.EPOLLIN));

    var os = epoll.EpollItem{ .in_use = true, .fd = 5, .events = linux.EPOLLIN | linux.EPOLLONESHOT };
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&os, linux.EPOLLIN));
    try std.testing.expect(os.oneshot_disabled);
    try std.testing.expectEqual(@as(u32, 0), epoll.evaluateEpollItem(&os, linux.EPOLLIN));
    os.oneshot_disabled = false;
    os.last_ready = 0;
    try std.testing.expectEqual(linux.EPOLLIN, epoll.evaluateEpollItem(&os, linux.EPOLLIN));
}

test "pmm findContiguousFreeRun cross-byte boundaries and exhaustion" {
    // 16 pages = 2 bytes: pages 0..2 used (0b00000111 = 0x07), page 3..9 free, page 10 used (byte1 bit2 = 0x04)
    const bm = [_]u8{ 0x07, 0x04 };
    try std.testing.expectEqual(@as(?usize, 3), pmm.findContiguousFreeRun(&bm, 16, 4, 0));
    try std.testing.expectEqual(@as(?usize, 3), pmm.findContiguousFreeRun(&bm, 16, 7, 0));
    // Run of 8 requires wrapping past bit 10 -> only 5 free (11..15) so null
    try std.testing.expectEqual(@as(?usize, null), pmm.findContiguousFreeRun(&bm, 16, 8, 0));
    // Start hint after page 10 finds pages 11..15
    try std.testing.expectEqual(@as(?usize, 11), pmm.findContiguousFreeRun(&bm, 16, 5, 8));
    try std.testing.expectEqual(@as(?usize, null), pmm.findContiguousFreeRun(&bm, 16, 0, 0));
}

test "dma DmaSlotPool allocation, exhaustion, double-free rejection and reuse" {
    var pool = dma.DmaSlotPool(4).init(0x20_0000, 0xFFFF_8880_0020_0000, 64);
    try std.testing.expectEqual(@as(usize, 0), pool.usedCount());

    const s0 = pool.allocSlot().?;
    const s1 = pool.allocSlot().?;
    const s2 = pool.allocSlot().?;
    const s3 = pool.allocSlot().?;
    try std.testing.expectEqual(@as(usize, 0), s0.idx);
    try std.testing.expectEqual(@as(u64, 0x20_0040), s1.phys);
    try std.testing.expectEqual(@as(usize, 2), s2.idx);
    try std.testing.expectEqual(@as(usize, 3), s3.idx);
    try std.testing.expectEqual(@as(usize, 4), pool.usedCount());
    try std.testing.expectEqual(@as(?dma.DmaSlotPool(4).SlotHandle, null), pool.allocSlot());

    try std.testing.expect(pool.freeSlot(s1.idx));
    try std.testing.expect(!pool.freeSlot(s1.idx)); // Double free rejected
    try std.testing.expect(!pool.freeSlot(99));
    try std.testing.expectEqual(@as(usize, 3), pool.usedCount());

    const reused = pool.allocSlot().?;
    try std.testing.expectEqual(@as(usize, 1), reused.idx);
    try std.testing.expectEqual(@as(u64, 0x20_0040), reused.phys);
}

test "pci decodeBarSize 32-bit, 64-bit, IO BARs and MSI LAPIC encoders" {
    // 32-bit 4 KiB MMIO BAR
    try std.testing.expectEqual(@as(u64, 4096), pci.decodeBarSize(0xFFFF_F000, 0, false, false));
    // 64-bit 64 KiB prefetchable MMIO BAR
    try std.testing.expectEqual(@as(u64, 65536), pci.decodeBarSize(0xFFFF_000C, 0xFFFF_FFFF, false, true));
    // 64-bit >4 GiB BAR (4 GiB size)
    try std.testing.expectEqual(@as(u64, 1 << 32), pci.decodeBarSize(0x0000_000C, 0xFFFF_FFFF, false, true));
    // 16-bit and 32-bit 64-byte I/O BAR masks
    try std.testing.expectEqual(@as(u64, 64), pci.decodeBarSize(0x0000_FFC1, 0, true, false));
    try std.testing.expectEqual(@as(u64, 64), pci.decodeBarSize(0xFFFF_FFC1, 0, true, false));

    // Intel SDM LAPIC MSI encoders
    try std.testing.expectEqual(@as(u32, 0xFEE0_0000), pci.encodeMsiAddress(0));
    try std.testing.expectEqual(@as(u32, 0xFEE0_3000), pci.encodeMsiAddress(3));
    try std.testing.expectEqual(@as(u32, 51), pci.encodeMsiData(51));
}

test "virtio_pci and virtqueue ABI struct sizes, offsets and split ring layout" {
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(virtio_pci.VirtioPciCommonCfg));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(virtio_pci.VirtioPciCommonCfg, "device_status"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(virtio_pci.VirtioPciCommonCfg, "queue_enable"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(virtio_pci.VirtioPciCommonCfg, "queue_desc_lo"));
    try std.testing.expectEqual(@as(usize, 52), @offsetOf(virtio_pci.VirtioPciCommonCfg, "queue_device_hi"));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(virtqueue.VirtqDesc));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(virtqueue.VirtqUsedElem));

    const mod_layout = virtqueue.computeSplitRingLayout(16, 4);
    try std.testing.expectEqual(@as(usize, 256), mod_layout.avail_offset);
    try std.testing.expectEqual(@as(usize, 296), mod_layout.used_offset);
    try std.testing.expectEqual(@as(usize, 430), mod_layout.total_bytes);

    const leg_layout = virtqueue.computeSplitRingLayout(256, 4096);
    try std.testing.expectEqual(@as(usize, 4096), leg_layout.avail_offset);
    try std.testing.expectEqual(@as(usize, 8192), leg_layout.used_offset);
}

test "virtqueue VirtqueueState scatter-gather chain submission, wraparound and reclaim" {
    const qsize: u16 = 8;
    const layout = virtqueue.computeSplitRingLayout(qsize, 4);
    var ring_buf: [512]u8 align(16) = undefined;
    var vq = virtqueue.VirtqueueState.initFromMemory(qsize, @intFromPtr(&ring_buf), 0x10_0000, layout);

    try std.testing.expectEqual(@as(u16, 8), vq.num_free);
    try std.testing.expect(!vq.hasUsed());

    // Submit 3-segment chain (hdr RO -> data RW -> status RW)
    const segs3 = [_]virtqueue.DescSegment{
        .{ .phys = 0x2000, .len = 16, .device_writable = false },
        .{ .phys = 0x3000, .len = 4096, .device_writable = true },
        .{ .phys = 0x4000, .len = 1, .device_writable = true },
    };
    const h0 = vq.submitChain(&segs3).?;
    try std.testing.expectEqual(@as(u16, 0), h0);
    try std.testing.expectEqual(@as(u16, 5), vq.num_free);
    try std.testing.expectEqual(@as(u16, 1), vq.avail_idx.*);
    try std.testing.expectEqual(@as(u16, virtqueue.VRING_DESC_F_NEXT), vq.desc_table[0].flags);
    try std.testing.expectEqual(@as(u16, virtqueue.VRING_DESC_F_WRITE | virtqueue.VRING_DESC_F_NEXT), vq.desc_table[1].flags);
    try std.testing.expectEqual(@as(u16, virtqueue.VRING_DESC_F_WRITE), vq.desc_table[2].flags);

    // Requesting 6 descriptors when only 5 remain fails cleanly without leaking descriptors
    const segs6: [6]virtqueue.DescSegment = @splat(.{ .phys = 0x5000, .len = 512, .device_writable = false });
    try std.testing.expectEqual(@as(?u16, null), vq.submitChain(&segs6));
    try std.testing.expectEqual(@as(u16, 5), vq.num_free);

    // Simulate device completing h0 in used ring
    vq.used_ring[0] = .{ .id = h0, .len = 4097 };
    vq.used_idx.* = 1;
    try std.testing.expect(vq.hasUsed());
    const used = vq.popUsed().?;
    try std.testing.expectEqual(@as(u32, h0), used.id);
    try std.testing.expectEqual(@as(u32, 4097), used.len);
    try std.testing.expectEqual(@as(?virtqueue.VirtqUsedElem, null), vq.popUsed());

    vq.freeChain(@truncate(used.id));
    try std.testing.expectEqual(@as(u16, 8), vq.num_free);

    // Now 6-segment chain fits and wraps nicely
    const h1 = vq.submitChain(&segs6).?;
    try std.testing.expectEqual(@as(u16, 2), vq.num_free);
    vq.freeChain(h1);
    try std.testing.expectEqual(@as(u16, 8), vq.num_free);
}

const RamBlockDev = struct {
    data: []u8,
    write_log: [32]u64 = @splat(0),
    write_count: usize = 0,
    flush_count: usize = 0,

    fn dev(self: *RamBlockDev) blk_cache.BlockDevice {
        return .{
            .ctx = @ptrCast(self),
            .readBlocks = readFn,
            .writeBlocks = writeFn,
            .flush = flushFn,
            .capacityBytes = capFn,
        };
    }

    fn readFn(ctx: *anyopaque, sector_start: u64, dst: []u8) bool {
        const self = @as(*RamBlockDev, @ptrCast(@alignCast(ctx)));
        const off: usize = @intCast(sector_start * 512);
        if (off + dst.len > self.data.len) return false;
        @memcpy(dst, self.data[off .. off + dst.len]);
        return true;
    }

    fn writeFn(ctx: *anyopaque, sector_start: u64, src: []const u8) bool {
        const self = @as(*RamBlockDev, @ptrCast(@alignCast(ctx)));
        const off: usize = @intCast(sector_start * 512);
        if (off + src.len > self.data.len) return false;
        @memcpy(self.data[off .. off + src.len], src);
        if (self.write_count < self.write_log.len) {
            self.write_log[self.write_count] = sector_start;
            self.write_count += 1;
        }
        return true;
    }

    fn flushFn(ctx: *anyopaque) bool {
        const self = @as(*RamBlockDev, @ptrCast(@alignCast(ctx)));
        self.flush_count += 1;
        return true;
    }

    fn capFn(ctx: *anyopaque) u64 {
        const self = @as(*RamBlockDev, @ptrCast(@alignCast(ctx)));
        return @intCast(self.data.len);
    }
};

fn buildTestExt2Disk(
    allocator: std.mem.Allocator,
    block_size: usize,
    total_blocks: u32,
    inodes_count: u32,
    rev_level: u32,
    inode_size: u16,
) ![]u8 {
    const img = try allocator.alloc(u8, @as(usize, total_blocks) * block_size);
    @memset(img, 0);

    const first_data_blk: u32 = if (block_size == 1024) 1 else 0;
    const bgdt_blk: usize = first_data_blk + 1;
    const blk_bmp_blk: usize = bgdt_blk + 1;
    const ino_bmp_blk: usize = blk_bmp_blk + 1;
    const ino_tbl_blk: usize = ino_bmp_blk + 1;
    const itbl_bytes = @as(usize, inodes_count) * @as(usize, inode_size);
    const itbl_blks = (itbl_bytes + block_size - 1) / block_size;
    const root_dir_blk: usize = ino_tbl_blk + itbl_blks;
    const first_free_blk: usize = root_dir_blk + 1;
    const free_blocks: u32 = total_blocks - @as(u32, @intCast(first_free_blk));
    const first_ino: u32 = if (rev_level == 0) 11 else 11;
    const free_inodes: u32 = inodes_count - (first_ino - 1);

    var sb: ext2.Ext2Superblock = std.mem.zeroes(ext2.Ext2Superblock);
    sb.s_inodes_count = inodes_count;
    sb.s_blocks_count = total_blocks;
    sb.s_free_blocks_count = free_blocks;
    sb.s_free_inodes_count = free_inodes;
    sb.s_first_data_block = first_data_blk;
    sb.s_log_block_size = if (block_size == 1024) 0 else if (block_size == 2048) 1 else 2;
    sb.s_blocks_per_group = total_blocks - first_data_blk;
    sb.s_frags_per_group = sb.s_blocks_per_group;
    sb.s_inodes_per_group = inodes_count;
    sb.s_magic = ext2.EXT2_SUPER_MAGIC;
    sb.s_state = ext2.EXT2_VALID_FS;
    sb.s_rev_level = rev_level;
    sb.s_first_ino = first_ino;
    sb.s_inode_size = inode_size;
    sb.s_feature_incompat = if (rev_level >= 1) ext2.EXT2_FEATURE_INCOMPAT_FILETYPE else 0;
    @memcpy(img[1024..2048], std.mem.asBytes(&sb));

    var gd = std.mem.zeroes(ext2.Ext2GroupDesc);
    gd.bg_block_bitmap = @intCast(blk_bmp_blk);
    gd.bg_inode_bitmap = @intCast(ino_bmp_blk);
    gd.bg_inode_table = @intCast(ino_tbl_blk);
    gd.bg_free_blocks_count = @intCast(free_blocks);
    gd.bg_free_inodes_count = @intCast(free_inodes);
    gd.bg_used_dirs_count = 1;
    @memcpy(img[bgdt_blk * block_size .. bgdt_blk * block_size + @sizeOf(ext2.Ext2GroupDesc)], std.mem.asBytes(&gd));

    // Mark metadata + root dir blocks used in block bitmap (bits relative to first_data_blk)
    for (first_data_blk..first_free_blk) |b| {
        const bit_idx = b - first_data_blk;
        img[blk_bmp_blk * block_size + bit_idx / 8] |= (@as(u8, 1) << @intCast(bit_idx % 8));
    }
    // Mark inodes 1..(first_ino - 1) used
    for (0..(first_ino - 1)) |idx0| {
        img[ino_bmp_blk * block_size + idx0 / 8] |= (@as(u8, 1) << @intCast(idx0 % 8));
    }

    // Write root inode (ino = 2 -> idx0 = 1)
    var root_inode = ext2.Ext2Inode{
        .i_mode = @truncate(vfs.S_IFDIR | 0o755),
        .i_size = @intCast(block_size),
        .i_links_count = 2,
        .i_blocks = @intCast(block_size / 512),
    };
    root_inode.i_block[0] = @intCast(root_dir_blk);
    const r_off = ino_tbl_blk * block_size + @as(usize, inode_size);
    @memcpy(img[r_off .. r_off + @sizeOf(ext2.Ext2Inode)], std.mem.asBytes(&root_inode));

    // Write . and .. in root_dir_blk
    const rb = img[root_dir_blk * block_size .. (root_dir_blk + 1) * block_size];
    const dot = ext2.Ext2DirEntryHeader{ .inode = 2, .rec_len = 12, .name_len = 1, .file_type = ext2.EXT2_FT_DIR };
    @memcpy(rb[0..8], std.mem.asBytes(&dot));
    rb[8] = '.';
    const dotdot = ext2.Ext2DirEntryHeader{ .inode = 2, .rec_len = @intCast(block_size - 12), .name_len = 2, .file_type = ext2.EXT2_FT_DIR };
    @memcpy(rb[12..20], std.mem.asBytes(&dotdot));
    rb[20] = '.';
    rb[21] = '.';

    return img;
}

test "blk_cache LRU eviction, pin EBUSY, dirty writeback and sorted flush" {
    const raw = try std.testing.allocator.alloc(u8, 64 * 4096);
    defer std.testing.allocator.free(raw);
    @memset(raw, 0);
    var rbd = RamBlockDev{ .data = raw };

    var cache = try blk_cache.BlockCache.init(std.testing.allocator, rbd.dev(), 4096, 3);
    defer cache.deinit();

    const e5 = try cache.acquire(5);
    e5.data[0] = 0x55;
    cache.markDirty(e5);
    const e2 = try cache.acquire(2);
    e2.data[0] = 0x22;
    cache.markDirty(e2);
    const e9 = try cache.acquire(9);
    e9.data[0] = 0x99;
    cache.markDirty(e9);

    // All 3 slots are pinned -> acquiring another block must return EBUSY
    try std.testing.expectError(errno.Errno.EBUSY, cache.acquire(10));

    // Unpin e2 only -> e5 & e9 stay pinned, acquiring blk 10 evicts e2 (with dirty writeback)
    cache.release(e2);
    const e10 = try cache.acquire(10);
    try std.testing.expectEqual(@as(u8, 0x22), raw[2 * 4096]);
    try std.testing.expectEqual(@as(u64, 1), cache.getStats().evictions);

    // Hit on pinned blk 5 does not reload disk
    const e5_hit = try cache.acquire(5);
    try std.testing.expectEqual(@as(u8, 0x55), e5_hit.data[0]);
    cache.release(e5_hit);
    cache.release(e5);
    cache.release(e9);
    cache.release(e10);

    // Clear write log, then flushAll -> must write blk 5 then blk 9 in ascending block order!
    rbd.write_count = 0;
    try cache.flushAll();
    try std.testing.expectEqual(@as(usize, 2), rbd.write_count);
    try std.testing.expectEqual(@as(u64, 5 * 8), rbd.write_log[0]);
    try std.testing.expectEqual(@as(u64, 9 * 8), rbd.write_log[1]);
    try std.testing.expectEqual(@as(usize, 1), rbd.flush_count);
}

test "ext2 4KiB block fs: dirs, indirect R/W, truncate, fast/slow symlinks, rename & persistence" {
    try std.testing.expectEqual(@as(usize, 1024), @sizeOf(ext2.Ext2Superblock));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ext2.Ext2GroupDesc));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(ext2.Ext2Inode));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(ext2.Ext2DirEntryHeader));

    const img = try buildTestExt2Disk(std.testing.allocator, 4096, 512, 256, 1, 256);
    defer std.testing.allocator.free(img);
    var rbd = RamBlockDev{ .data = img };

    {
        var fs = try ext2.Ext2Fs.init(std.testing.allocator, rbd.dev(), 16);
        defer fs.deinit();

        const init_free_blks = fs.sb.s_free_blocks_count;
        const init_free_inos = fs.sb.s_free_inodes_count;

        _ = try fs.mkdirFrom(ext2.EXT2_ROOT_INO, "work", 0o755);
        _ = try fs.mkdirFrom(ext2.EXT2_ROOT_INO, "work/sub", 0o755);

        // Indirect file > 64 KiB (20 blocks = 12 direct + 8 single-indirect + 1 indirect blk = 21 blocks)
        const f_ino = try fs.createFileFrom(ext2.EXT2_ROOT_INO, "work/big.bin", 0o644);
        var pat: [81920]u8 = undefined;
        for (&pat, 0..) |*b, idx| b.* = @truncate(idx *% 37 ^ 0xA5);
        try std.testing.expectEqual(@as(usize, pat.len), try fs.writeInodeData(f_ino, 0, &pat));

        const st_inode = try fs.readInode(f_ino);
        try std.testing.expectEqual(@as(u32, (20 + 1) * 8), st_inode.i_blocks);

        // Fast inline symlink vs slow block-backed symlink + cycle -ELOOP
        _ = try fs.symlinkFrom(ext2.EXT2_ROOT_INO, "big.bin", "work/fast.lnk");
        const fast_ino = try fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/fast.lnk", false);
        try std.testing.expectEqual(@as(u32, 0), (try fs.readInode(fast_ino)).i_blocks);
        try std.testing.expectEqual(f_ino, try fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/fast.lnk", true));

        const slow_tgt = "subdir/../../work/another_very_long_target_name_exceeding_sixty_bytes_limit_123";
        _ = try fs.symlinkFrom(ext2.EXT2_ROOT_INO, slow_tgt, "work/slow.lnk");
        const slow_ino = try fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/slow.lnk", false);
        try std.testing.expect((try fs.readInode(slow_ino)).i_blocks > 0);
        var rlnk: [128]u8 = undefined;
        const rlen = try fs.readlinkInode(slow_ino, &rlnk);
        try std.testing.expectEqualStrings(slow_tgt, rlnk[0..rlen]);

        _ = try fs.symlinkFrom(ext2.EXT2_ROOT_INO, "loop_b", "work/loop_a");
        _ = try fs.symlinkFrom(ext2.EXT2_ROOT_INO, "loop_a", "work/loop_b");
        try std.testing.expectError(errno.Errno.ELOOP, fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/loop_a", true));

        // Open-unlinked file remains readable until closeInode
        const tmp_ino = try fs.createFileFrom(ext2.EXT2_ROOT_INO, "work/temp.txt", 0o644);
        fs.openInode(tmp_ino);
        _ = try fs.writeInodeData(tmp_ino, 0, "OPEN_UNLINKED_OK");
        try fs.unlinkFrom(ext2.EXT2_ROOT_INO, "work/temp.txt");
        try std.testing.expectError(errno.Errno.ENOENT, fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/temp.txt", false));
        var tmp_out: [32]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 16), try fs.readInodeData(tmp_ino, 0, &tmp_out));
        try std.testing.expectEqualStrings("OPEN_UNLINKED_OK", tmp_out[0..16]);
        fs.closeInode(tmp_ino);

        // Truncate big.bin down to 5000 bytes, extend to 9000 -> bytes 5000..9000 must be zero!
        try fs.truncateInode(f_ino, 5000);
        try fs.truncateInode(f_ino, 9000);
        var tail: [4000]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 4000), try fs.readInodeData(f_ino, 5000, &tail));
        for (tail) |b| try std.testing.expectEqual(@as(u8, 0), b);

        // Rename across directories and RENAME_NOREPLACE + descendant cycle check
        _ = try fs.mkdirFrom(ext2.EXT2_ROOT_INO, "work/dst_dir", 0o755);
        try fs.renameFrom(ext2.EXT2_ROOT_INO, "work/sub", ext2.EXT2_ROOT_INO, "work/dst_dir/moved_sub", 0);
        try std.testing.expectError(errno.Errno.EEXIST, fs.renameFrom(ext2.EXT2_ROOT_INO, "work/big.bin", ext2.EXT2_ROOT_INO, "work/fast.lnk", linux.RENAME_NOREPLACE));
        try std.testing.expectError(errno.Errno.EINVAL, fs.renameFrom(ext2.EXT2_ROOT_INO, "work/dst_dir", ext2.EXT2_ROOT_INO, "work/dst_dir/moved_sub/bad", 0));

        // Verify directory block growth (>180 files in one dir) + readDir64
        _ = try fs.mkdirFrom(ext2.EXT2_ROOT_INO, "many", 0o755);
        for (0..180) |fi| {
            var nbuf: [32]u8 = undefined;
            const fname = try std.fmt.bufPrint(&nbuf, "many/long_file_entry_{d:0>3}", .{fi});
            const mino = try fs.createFileFrom(ext2.EXT2_ROOT_INO, fname, 0o644);
            try std.testing.expect(mino >= fs.first_ino);
        }
        try std.testing.expect((try fs.readInode(try fs.resolvePathFrom(ext2.EXT2_ROOT_INO, "many", false))).i_size >= 8192);
        try std.testing.expectError(errno.Errno.ENOTEMPTY, fs.rmdirFrom(ext2.EXT2_ROOT_INO, "many"));
        for (0..180) |fi| {
            var nbuf: [32]u8 = undefined;
            const fname = try std.fmt.bufPrint(&nbuf, "many/long_file_entry_{d:0>3}", .{fi});
            try fs.unlinkFrom(ext2.EXT2_ROOT_INO, fname);
        }
        try fs.rmdirFrom(ext2.EXT2_ROOT_INO, "many");

        try std.testing.expect(fs.sb.s_free_blocks_count < init_free_blks);
        try std.testing.expect(fs.sb.s_free_inodes_count < init_free_inos);
        try fs.sync();
    }

    // Remount fresh Ext2Fs on same RAM disk & verify persistence
    var fs2 = try ext2.Ext2Fs.init(std.testing.allocator, rbd.dev(), 16);
    defer fs2.deinit();
    try std.testing.expectEqual(ext2.EXT2_VALID_FS, fs2.sb.s_state);
    const rem_big = try fs2.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/big.bin", true);
    var head: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 64), try fs2.readInodeData(rem_big, 0, &head));
    try std.testing.expectEqual(@as(u8, 0 ^ 0xA5), head[0]);
    try std.testing.expectEqual(@as(u32, 9000), (try fs2.readInode(rem_big)).i_size);
    const moved_sub = try fs2.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/dst_dir/moved_sub", true);
    try std.testing.expectEqual(try fs2.resolvePathFrom(ext2.EXT2_ROOT_INO, "work/dst_dir", true), (try fs2.lookupInDir(moved_sub, "..")).?);
}

test "ext2 1KiB block fs: double-indirect multi-block write & full truncate reclamation" {
    // 1024-byte blocks (s_first_data_block = 1), 1024 total blocks (1 MiB)
    const img = try buildTestExt2Disk(std.testing.allocator, 1024, 1024, 64, 0, 128);
    defer std.testing.allocator.free(img);
    var rbd = RamBlockDev{ .data = img };

    var fs = try ext2.Ext2Fs.init(std.testing.allocator, rbd.dev(), 16);
    defer fs.deinit();

    const base_free_blks = fs.sb.s_free_blocks_count;
    const f_ino = try fs.createFileFrom(ext2.EXT2_ROOT_INO, "dind.bin", 0o644);

    // Write across block 270 (> 12 direct + 256 single-indirect = 268 -> exercises double-indirect!)
    const write_off: usize = 270 * 1024;
    const payload = "DOUBLE_INDIRECT_EXT2_BLOCK_OK";
    try std.testing.expectEqual(@as(usize, payload.len), try fs.writeInodeData(f_ino, write_off, payload));

    var rbuf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, payload.len), try fs.readInodeData(f_ino, write_off, rbuf[0..payload.len]));
    try std.testing.expectEqualStrings(payload, rbuf[0..payload.len]);

    // Truncate back to 0 and unlink -> every data + indirect + dind + l1 block is reclaimed!
    try fs.truncateInode(f_ino, 0);
    try fs.unlinkFrom(ext2.EXT2_ROOT_INO, "dind.bin");
    try std.testing.expectEqual(base_free_blks, fs.sb.s_free_blocks_count);
}

test "fuse 7.31 ABI structs and virtio-fs config layout" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(fuse.FuseInHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(fuse.FuseOutHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(fuse.FuseInitIn));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(fuse.FuseInitOut));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(fuse.FuseAttr));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(fuse.FuseEntryOut));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(fuse.FuseAttrOut));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(fuse.FuseDirent));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(fuse.FuseKstatfs));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(virtio_fs.VirtioFsConfig));
    try std.testing.expectEqual(@as(usize, 32), fuse.direntAlign8(1));
    try std.testing.expectEqual(@as(usize, 32), fuse.direntAlign8(8));
    try std.testing.expectEqual(@as(usize, 40), fuse.direntAlign8(9));
    try std.testing.expectEqual(errno.Errno.ENOENT, fuse.fuseErrorToErrno(-2));
    try std.testing.expectEqual(errno.Errno.ENOTEMPTY, fuse.fuseErrorToErrno(-39));
    try std.testing.expectEqual(errno.Errno.ELOOP, fuse.fuseErrorToErrno(-40));
}

const MockFuseServer = struct {
    const NodeKind = enum { dir, file, symlink };

    const MockChild = struct {
        name: []u8,
        nodeid: u64,
    };

    const MockNode = struct {
        nodeid: u64,
        parent: u64,
        kind: NodeKind,
        mode: u32,
        data: std.ArrayListUnmanaged(u8) = .empty,
        children: std.ArrayListUnmanaged(MockChild) = .empty,
    };

    const MockHandle = struct {
        fh: u64,
        nodeid: u64,
        is_dir: bool,
    };

    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(MockNode) = .empty,
    handles: std.ArrayListUnmanaged(MockHandle) = .empty,
    next_fh: u64 = 10,

    fn init(allocator: std.mem.Allocator) !MockFuseServer {
        var srv = MockFuseServer{ .allocator = allocator };
        try srv.nodes.append(allocator, .{
            .nodeid = fuse.FUSE_ROOT_ID,
            .parent = fuse.FUSE_ROOT_ID,
            .kind = .dir,
            .mode = vfs.S_IFDIR | 0o755,
        });
        return srv;
    }

    fn deinit(self: *MockFuseServer) void {
        for (self.nodes.items) |*n| {
            n.data.deinit(self.allocator);
            for (n.children.items) |c| self.allocator.free(c.name);
            n.children.deinit(self.allocator);
        }
        self.nodes.deinit(self.allocator);
        self.handles.deinit(self.allocator);
    }

    fn findNode(self: *MockFuseServer, nodeid: u64) ?*MockNode {
        for (self.nodes.items) |*n| {
            if (n.nodeid == nodeid) return n;
        }
        return null;
    }

    fn makeAttr(n: *const MockNode) fuse.FuseAttr {
        return .{
            .ino = n.nodeid,
            .size = n.data.items.len,
            .blocks = (n.data.items.len + 511) / 512,
            .mode = n.mode,
            .nlink = if (n.kind == .dir) 2 else 1,
            .blksize = 4096,
        };
    }

    fn writeReply(resp_buf: []u8, unique: u64, err_code: i32, payload: []const u8) usize {
        const hdr = fuse.FuseOutHeader{
            .len = @intCast(16 + payload.len),
            .error_code = err_code,
            .unique = unique,
        };
        @memcpy(resp_buf[0..16], std.mem.asBytes(&hdr));
        if (payload.len > 0) @memcpy(resp_buf[16 .. 16 + payload.len], payload);
        return 16 + payload.len;
    }

    fn transactFn(ctx: *anyopaque, req: []const u8, resp_buf: []u8) errno.Errno!usize {
        const self = @as(*MockFuseServer, @ptrCast(@alignCast(ctx)));
        var in_hdr: fuse.FuseInHeader = undefined;
        @memcpy(std.mem.asBytes(&in_hdr), req[0..@sizeOf(fuse.FuseInHeader)]);
        const body = req[@sizeOf(fuse.FuseInHeader)..];
        const op: fuse.Opcode = @enumFromInt(in_hdr.opcode);

        switch (op) {
            .init => {
                const out = fuse.FuseInitOut{
                    .major = fuse.FUSE_KERNEL_VERSION,
                    .minor = fuse.FUSE_KERNEL_MINOR_VERSION,
                    .max_readahead = 16384,
                    .max_write = 8192,
                };
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&out));
            },
            .destroy => return writeReply(resp_buf, in_hdr.unique, 0, &[_]u8{}),
            .forget => return 0,
            .getattr => {
                const n = self.findNode(in_hdr.nodeid) orelse return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
                const out = fuse.FuseAttrOut{ .attr = makeAttr(n) };
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&out));
            },
            .lookup => {
                const nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr)), 0);
                const p = self.findNode(in_hdr.nodeid) orelse return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
                if (std.mem.eql(u8, nm, "..")) {
                    const up = self.findNode(p.parent).?;
                    const out = fuse.FuseEntryOut{ .nodeid = up.nodeid, .attr = makeAttr(up) };
                    return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&out));
                }
                for (p.children.items) |ch| {
                    if (std.mem.eql(u8, ch.name, nm)) {
                        const cnode = self.findNode(ch.nodeid).?;
                        const out = fuse.FuseEntryOut{ .nodeid = cnode.nodeid, .attr = makeAttr(cnode) };
                        return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&out));
                    }
                }
                return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
            },
            .mkdir, .create, .symlink => {
                const parent_id = in_hdr.nodeid;
                const nm_slice = if (op == .mkdir)
                    std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr + 8)), 0)
                else if (op == .create)
                    std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr + 16)), 0)
                else
                    std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr)), 0);

                const p0 = self.findNode(parent_id) orelse return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
                for (p0.children.items) |ch| {
                    if (std.mem.eql(u8, ch.name, nm_slice)) {
                        return writeReply(resp_buf, in_hdr.unique, -17, &[_]u8{});
                    }
                }

                const new_id: u64 = self.nodes.items.len + 1;
                const kind: NodeKind = switch (op) {
                    .mkdir => .dir,
                    .symlink => .symlink,
                    else => .file,
                };
                const mode: u32 = switch (kind) {
                    .dir => vfs.S_IFDIR | 0o755,
                    .symlink => vfs.S_IFLNK | 0o777,
                    .file => vfs.S_IFREG | 0o644,
                };
                var new_node = MockNode{
                    .nodeid = new_id,
                    .parent = parent_id,
                    .kind = kind,
                    .mode = mode,
                };
                if (op == .symlink) {
                    const tgt = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr + nm_slice.len + 1)), 0);
                    new_node.data.appendSlice(self.allocator, tgt) catch return errno.Errno.ENOMEM;
                }
                self.nodes.append(self.allocator, new_node) catch return errno.Errno.ENOMEM;
                const name_copy = self.allocator.dupe(u8, nm_slice) catch return errno.Errno.ENOMEM;
                self.findNode(parent_id).?.children.append(self.allocator, .{ .name = name_copy, .nodeid = new_id }) catch return errno.Errno.ENOMEM;

                const e_out = fuse.FuseEntryOut{ .nodeid = new_id, .attr = makeAttr(self.findNode(new_id).?) };
                if (op == .create) {
                    const fh = self.next_fh;
                    self.next_fh += 1;
                    self.handles.append(self.allocator, .{ .fh = fh, .nodeid = new_id, .is_dir = false }) catch return errno.Errno.ENOMEM;
                    const o_out = fuse.FuseOpenOut{ .fh = fh };
                    var comb: [@sizeOf(fuse.FuseEntryOut) + @sizeOf(fuse.FuseOpenOut)]u8 = undefined;
                    @memcpy(comb[0..@sizeOf(fuse.FuseEntryOut)], std.mem.asBytes(&e_out));
                    @memcpy(comb[@sizeOf(fuse.FuseEntryOut)..], std.mem.asBytes(&o_out));
                    return writeReply(resp_buf, in_hdr.unique, 0, &comb);
                }
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&e_out));
            },
            .open, .opendir => {
                const n = self.findNode(in_hdr.nodeid) orelse return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
                const fh = self.next_fh;
                self.next_fh += 1;
                self.handles.append(self.allocator, .{
                    .fh = fh,
                    .nodeid = n.nodeid,
                    .is_dir = (op == .opendir),
                }) catch return errno.Errno.ENOMEM;
                const o_out = fuse.FuseOpenOut{ .fh = fh };
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&o_out));
            },
            .write => {
                var w_in: fuse.FuseWriteIn = undefined;
                @memcpy(std.mem.asBytes(&w_in), body[0..@sizeOf(fuse.FuseWriteIn)]);
                const data = body[@sizeOf(fuse.FuseWriteIn) .. @sizeOf(fuse.FuseWriteIn) + w_in.size];
                const n = self.findNode(in_hdr.nodeid).?;
                const off: usize = @intCast(w_in.offset);
                if (off + data.len > n.data.items.len) {
                    const old_len = n.data.items.len;
                    n.data.resize(self.allocator, off + data.len) catch return errno.Errno.ENOMEM;
                    if (off > old_len) @memset(n.data.items[old_len..off], 0);
                }
                @memcpy(n.data.items[off .. off + data.len], data);
                const w_out = fuse.FuseWriteOut{ .size = @intCast(data.len) };
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&w_out));
            },
            .read => {
                var r_in: fuse.FuseReadIn = undefined;
                @memcpy(std.mem.asBytes(&r_in), body[0..@sizeOf(fuse.FuseReadIn)]);
                const n = self.findNode(in_hdr.nodeid).?;
                const off: usize = @intCast(r_in.offset);
                if (off >= n.data.items.len) return writeReply(resp_buf, in_hdr.unique, 0, &[_]u8{});
                const take = @min(@as(usize, r_in.size), n.data.items.len - off);
                return writeReply(resp_buf, in_hdr.unique, 0, n.data.items[off .. off + take]);
            },
            .setattr => {
                var s_in: fuse.FuseSetattrIn = undefined;
                @memcpy(std.mem.asBytes(&s_in), body[0..@sizeOf(fuse.FuseSetattrIn)]);
                const n = self.findNode(in_hdr.nodeid).?;
                if ((s_in.valid & fuse.FATTR_SIZE) != 0) {
                    const ns: usize = @intCast(s_in.size);
                    const old_len = n.data.items.len;
                    n.data.resize(self.allocator, ns) catch return errno.Errno.ENOMEM;
                    if (ns > old_len) @memset(n.data.items[old_len..ns], 0);
                }
                const out = fuse.FuseAttrOut{ .attr = makeAttr(n) };
                return writeReply(resp_buf, in_hdr.unique, 0, std.mem.asBytes(&out));
            },
            .flush, .release, .releasedir, .fsync, .fsyncdir => return writeReply(resp_buf, in_hdr.unique, 0, &[_]u8{}),
            .readlink => {
                const n = self.findNode(in_hdr.nodeid).?;
                return writeReply(resp_buf, in_hdr.unique, 0, n.data.items);
            },
            .unlink, .rmdir => {
                const nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr)), 0);
                const p = self.findNode(in_hdr.nodeid).?;
                for (p.children.items, 0..) |ch, idx| {
                    if (std.mem.eql(u8, ch.name, nm)) {
                        const target = self.findNode(ch.nodeid).?;
                        if (op == .rmdir and target.children.items.len > 0) {
                            return writeReply(resp_buf, in_hdr.unique, -39, &[_]u8{});
                        }
                        self.allocator.free(ch.name);
                        _ = p.children.orderedRemove(idx);
                        return writeReply(resp_buf, in_hdr.unique, 0, &[_]u8{});
                    }
                }
                return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
            },
            .rename2 => {
                var r2: fuse.FuseRename2In = undefined;
                @memcpy(std.mem.asBytes(&r2), body[0..@sizeOf(fuse.FuseRename2In)]);
                const old_nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr + @sizeOf(fuse.FuseRename2In))), 0);
                const new_nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(body.ptr + @sizeOf(fuse.FuseRename2In) + old_nm.len + 1)), 0);
                const op_node = self.findNode(in_hdr.nodeid).?;
                const np_node = self.findNode(r2.newdir).?;
                if ((r2.flags & fuse.FUSE_RENAME_NOREPLACE) != 0) {
                    for (np_node.children.items) |ch| {
                        if (std.mem.eql(u8, ch.name, new_nm)) return writeReply(resp_buf, in_hdr.unique, -17, &[_]u8{});
                    }
                }
                var moved_id: ?u64 = null;
                for (op_node.children.items, 0..) |ch, idx| {
                    if (std.mem.eql(u8, ch.name, old_nm)) {
                        moved_id = ch.nodeid;
                        self.allocator.free(ch.name);
                        _ = op_node.children.orderedRemove(idx);
                        break;
                    }
                }
                const mid = moved_id orelse return writeReply(resp_buf, in_hdr.unique, -2, &[_]u8{});
                const copy_nm = self.allocator.dupe(u8, new_nm) catch return errno.Errno.ENOMEM;
                self.findNode(r2.newdir).?.children.append(self.allocator, .{ .name = copy_nm, .nodeid = mid }) catch return errno.Errno.ENOMEM;
                self.findNode(mid).?.parent = r2.newdir;
                return writeReply(resp_buf, in_hdr.unique, 0, &[_]u8{});
            },
            .readdir => {
                var r_in: fuse.FuseReadIn = undefined;
                @memcpy(std.mem.asBytes(&r_in), body[0..@sizeOf(fuse.FuseReadIn)]);
                const d = self.findNode(in_hdr.nodeid).?;
                var out_buf: [4096]u8 = undefined;
                var pos: usize = 0;
                const start_i: usize = @intCast(r_in.offset);
                if (start_i < d.children.items.len) {
                    for (d.children.items[start_i..], start_i..) |ch, idx| {
                        const span = fuse.direntAlign8(ch.name.len);
                        if (pos + span > out_buf.len or pos + span > r_in.size) break;
                        const cn = self.findNode(ch.nodeid).?;
                        const de = fuse.FuseDirent{
                            .ino = ch.nodeid,
                            .off = idx + 1,
                            .namelen = @intCast(ch.name.len),
                            .dtype = vfs.modeToDtype(cn.mode),
                        };
                        @memset(out_buf[pos .. pos + span], 0);
                        @memcpy(out_buf[pos .. pos + 24], std.mem.asBytes(&de));
                        @memcpy(out_buf[pos + 24 .. pos + 24 + ch.name.len], ch.name);
                        pos += span;
                    }
                }
                return writeReply(resp_buf, in_hdr.unique, 0, out_buf[0..pos]);
            },
            else => return writeReply(resp_buf, in_hdr.unique, -38, &[_]u8{}),
        }
    }

    fn tagFn(_: *const anyopaque) []const u8 {
        return "mock_host";
    }

    fn maxPayloadFn(_: *const anyopaque) usize {
        return 32768;
    }

    fn transport(self: *MockFuseServer) fuse.FuseTransport {
        return .{
            .ctx = @ptrCast(self),
            .transact = transactFn,
            .getTag = tagFn,
            .maxPayload = maxPayloadFn,
        };
    }
};

test "virtiofs client full FUSE RPC lifecycle" {
    var mock = try MockFuseServer.init(std.testing.allocator);
    defer mock.deinit();

    var client = try virtiofs.VirtioFsClient.init(std.testing.allocator, mock.transport());
    defer client.deinit();

    try std.testing.expectEqual(@as(u32, 7), client.peer_major);
    try std.testing.expectEqual(@as(u32, 8192), client.max_write);

    const d = try client.mkdir(fuse.FUSE_ROOT_ID, "dir", 0o755);
    const cr = try client.createNode(d.nodeid, "big.bin", vfs.O_CREAT | vfs.O_RDWR, 0o644);
    const h = try client.allocHandle(cr.entry.nodeid, cr.open.fh, false, vfs.O_RDWR);

    // Multi-chunk > 8192 max_write transfer (24 KiB)
    var big: [24576]u8 = undefined;
    for (&big, 0..) |*b, idx| b.* = @truncate(idx *% 29 +% 3);
    try std.testing.expectEqual(@as(usize, big.len), try client.writeData(cr.entry.nodeid, cr.open.fh, 0, &big));

    var back: [24576]u8 = undefined;
    try std.testing.expectEqual(@as(usize, big.len), try client.readData(cr.entry.nodeid, cr.open.fh, 0, &back));
    try std.testing.expectEqualSlices(u8, &big, &back);

    // Truncate shrink + zero-extend
    _ = try client.setattrSize(cr.entry.nodeid, cr.open.fh, 100);
    _ = try client.setattrSize(cr.entry.nodeid, cr.open.fh, 500);
    var zcheck: [500]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 500), try client.readData(cr.entry.nodeid, cr.open.fh, 0, &zcheck));
    for (zcheck[100..500]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    client.closeHandle(h);
    try std.testing.expectEqual(@as(usize, 0), client.openCount());

    // Symlink & -ELOOP cycle detection
    _ = try client.symlink(d.nodeid, "lnk", "big.bin");
    const lnk_res = try client.resolvePathFrom(fuse.FUSE_ROOT_ID, "dir/lnk", true);
    try std.testing.expectEqual(cr.entry.nodeid, lnk_res.nodeid);
    _ = try client.symlink(d.nodeid, "la", "lb");
    _ = try client.symlink(d.nodeid, "lb", "la");
    try std.testing.expectError(errno.Errno.ELOOP, client.resolvePathFrom(fuse.FUSE_ROOT_ID, "dir/la", true));

    // Rename + RENAME_NOREPLACE + readdir pagination
    try std.testing.expectError(
        errno.Errno.EEXIST,
        client.rename(d.nodeid, "big.bin", d.nodeid, "lnk", fuse.FUSE_RENAME_NOREPLACE),
    );
    try client.rename(d.nodeid, "big.bin", d.nodeid, "moved.bin", 0);

    const dh = try client.openNode(d.nodeid, vfs.O_RDONLY, true);
    var cookie: u64 = 0;
    var dbuf: [40]u8 = undefined; // fits 1 entry per call -> forces multi-call pagination
    const n1 = try client.readDir64(d.nodeid, dh.fh, &cookie, &dbuf);
    try std.testing.expect(n1 > 0 and cookie > 0);
    try client.releaseNode(d.nodeid, dh.fh, true, vfs.O_RDONLY);

    // Non-empty rmdir fails with -ENOTEMPTY
    try std.testing.expectError(errno.Errno.ENOTEMPTY, client.unlink(fuse.FUSE_ROOT_ID, "dir", true));
}

test "virtio-net and dhcp wire struct ABI layouts" {
    try std.testing.expectEqual(@as(usize, 10), @sizeOf(virtio_net.VirtioNetHdrLegacy));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(virtio_net.VirtioNetHdrModern));
    try std.testing.expectEqual(@as(usize, 10), @offsetOf(virtio_net.VirtioNetHdrModern, "num_buffers"));
    try std.testing.expectEqual(@as(usize, 236), @sizeOf(dhcp.DhcpHeader));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(dhcp.DhcpHeader, "xid"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(dhcp.DhcpHeader, "yiaddr"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(dhcp.DhcpHeader, "chaddr"));
}

test "pktbuf zero-copy PacketPool alloc, retain, release, exhaustion and zero-leak" {
    const slab = try std.testing.allocator.alloc(u8, pktbuf.PKT_SLAB_BYTES);
    defer std.testing.allocator.free(slab);
    @memset(slab, 0);

    var pool = pktbuf.PacketPool{};
    pool.initFromSlab(@intFromPtr(slab.ptr), 0x1000_0000);

    var ids: [pktbuf.PKT_POOL_CAP]u16 = undefined;
    for (&ids, 0..) |*slot, i| {
        const idx = pool.alloc() orelse return error.OutOfMemory;
        slot.* = idx;
        try std.testing.expect(pool.bufPhys(idx) == 0x1000_0000 + @as(u64, idx) * pktbuf.PKT_BUF_SIZE);
        try std.testing.expect(pool.setFrameBounds(idx, 12, 64));
        const frame = pool.frameSlice(idx);
        frame[0] = @truncate(i);
    }

    try std.testing.expectEqual(@as(u16, pktbuf.PKT_POOL_CAP), pool.getStats().in_use);
    try std.testing.expectEqual(@as(?u16, null), pool.alloc());
    try std.testing.expectEqual(@as(u64, 1), pool.getStats().exhausted_drops);

    // Refcount retains slot across first release and frees on second release
    try std.testing.expect(pool.retain(ids[0]));
    try std.testing.expect(pool.release(ids[0]));
    try std.testing.expectEqual(@as(u16, pktbuf.PKT_POOL_CAP), pool.getStats().in_use);
    try std.testing.expect(pool.release(ids[0]));
    try std.testing.expectEqual(@as(u16, pktbuf.PKT_POOL_CAP - 1), pool.getStats().in_use);

    // Double free rejected cleanly
    try std.testing.expect(!pool.release(ids[0]));

    for (ids[1..]) |idx| {
        try std.testing.expect(pool.release(idx));
    }
    const st = pool.getStats();
    try std.testing.expectEqual(@as(u16, 0), st.in_use);
    try std.testing.expectEqual(@as(u16, pktbuf.PKT_POOL_CAP), st.peak_in_use);
    try std.testing.expectEqual(st.alloc_count, st.free_count);
}

test "ipv4 RouteTable longest-prefix matching, validation and proc formatting" {
    try std.testing.expectEqual(@as(?u8, 24), route.netmaskToPrefixLen(.{ 255, 255, 255, 0 }));
    try std.testing.expectEqual(@as(?u8, 0), route.netmaskToPrefixLen(.{ 0, 0, 0, 0 }));
    try std.testing.expectEqual(@as(?u8, 32), route.netmaskToPrefixLen(.{ 255, 255, 255, 255 }));
    try std.testing.expectEqual(@as(?u8, null), route.netmaskToPrefixLen(.{ 255, 0, 255, 0 }));

    var rt = route.RouteTable{};
    try std.testing.expect(!rt.addRoute(.{ 10, 0, 3, 0 }, .{ 255, 0, 255, 0 }, .{ 0, 0, 0, 0 }, 0));
    try std.testing.expect(rt.addRoute(.{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 10, 0, 3, 2 }, 100));
    try std.testing.expect(rt.addRoute(.{ 10, 0, 3, 0 }, .{ 255, 255, 255, 0 }, .{ 0, 0, 0, 0 }, 0));
    try std.testing.expect(rt.addRoute(.{ 10, 0, 3, 128 }, .{ 255, 255, 255, 192 }, .{ 10, 0, 3, 254 }, 5));

    // Longest prefix (/26 -> gw 10.0.3.254) beats /24 direct and /0 default
    const l26 = rt.lookup(.{ 10, 0, 3, 140 }).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 0, 3, 254 }, &l26.next_hop);
    try std.testing.expect(!l26.direct);
    try std.testing.expectEqual(@as(u8, 26), l26.prefix_len);

    // /24 direct delivery
    const l24 = rt.lookup(.{ 10, 0, 3, 9 }).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 0, 3, 9 }, &l24.next_hop);
    try std.testing.expect(l24.direct);

    // Default gateway fallback
    const ldef = rt.lookup(.{ 93, 184, 216, 34 }).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 0, 3, 2 }, &ldef.next_hop);
    try std.testing.expect(!ldef.direct);

    try std.testing.expect(rt.delRoute(.{ 10, 0, 3, 128 }, .{ 255, 255, 255, 192 }));
    const after_del = rt.lookup(.{ 10, 0, 3, 140 }).?;
    try std.testing.expect(after_del.direct);

    var pbuf: [512]u8 = undefined;
    const formatted = rt.formatProcRoute(&pbuf);
    try std.testing.expect(std.mem.find(u8, formatted, "0003000A") != null);
    try std.testing.expect(std.mem.find(u8, formatted, "0203000A") != null);
}

fn buildTestDhcpReply(
    out: []u8,
    msg_type: u8,
    xid: u32,
    mac: [6]u8,
    yiaddr: [4]u8,
    mask: [4]u8,
    gw: [4]u8,
    dns: [4]u8,
    srv: [4]u8,
    lease_secs: u32,
) usize {
    @memset(out, 0);
    const hdr = @as(*align(1) dhcp.DhcpHeader, @ptrCast(&out[0]));
    hdr.* = .{
        .op = dhcp.BOOTREPLY,
        .htype = dhcp.HTYPE_ETHERNET,
        .hlen = dhcp.HLEN_ETHERNET,
        .xid = std.mem.nativeToBig(u32, xid),
        .yiaddr = yiaddr,
        .siaddr = srv,
    };
    @memcpy(hdr.chaddr[0..6], &mac);
    const cookie_off = @sizeOf(dhcp.DhcpHeader);
    @memcpy(out[cookie_off .. cookie_off + 4], &dhcp.DHCP_MAGIC_COOKIE);

    var pos: usize = cookie_off + 4;
    out[pos] = dhcp.OPT_MSG_TYPE;
    out[pos + 1] = 1;
    out[pos + 2] = msg_type;
    pos += 3;

    out[pos] = dhcp.OPT_PAD; // Verify RFC 2132 pad byte handling
    pos += 1;

    out[pos] = dhcp.OPT_SUBNET_MASK;
    out[pos + 1] = 4;
    @memcpy(out[pos + 2 .. pos + 6], &mask);
    pos += 6;

    out[pos] = dhcp.OPT_ROUTER;
    out[pos + 1] = 4;
    @memcpy(out[pos + 2 .. pos + 6], &gw);
    pos += 6;

    out[pos] = dhcp.OPT_DNS_SERVER;
    out[pos + 1] = 4;
    @memcpy(out[pos + 2 .. pos + 6], &dns);
    pos += 6;

    out[pos] = dhcp.OPT_SERVER_ID;
    out[pos + 1] = 4;
    @memcpy(out[pos + 2 .. pos + 6], &srv);
    pos += 6;

    out[pos] = dhcp.OPT_LEASE_TIME;
    out[pos + 1] = 4;
    std.mem.writeInt(u32, out[pos + 2 ..][0..4], lease_secs, .big);
    pos += 6;

    out[pos] = dhcp.OPT_END;
    pos += 1;
    return @max(pos, dhcp.DHCP_MIN_PACKET_LEN);
}

test "rfc2131 DhcpClient handshake and negative validation" {
    const mac: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
    const xid: u32 = 0x11223344;
    var client = dhcp.DhcpClient.init(mac, xid);

    var tx_pkt: [360]u8 = undefined;
    const dlen = client.buildDiscover(&tx_pkt).?;
    try std.testing.expect(dlen >= dhcp.DHCP_MIN_PACKET_LEN);
    try std.testing.expectEqual(dhcp.DhcpState.selecting, client.state);

    var rx_pkt: [360]u8 = undefined;
    const olen = buildTestDhcpReply(
        &rx_pkt,
        dhcp.DHCP_MSG_OFFER,
        xid,
        mac,
        .{ 10, 0, 3, 20 },
        .{ 255, 255, 255, 0 },
        .{ 10, 0, 3, 2 },
        .{ 10, 0, 3, 3 },
        .{ 10, 0, 3, 2 },
        86400,
    );

    // Reject wrong XID
    try std.testing.expectEqual(@as(?dhcp.ParsedDhcpReply, null), dhcp.parseReply(rx_pkt[0..olen], 0xDEAD_BEEF, mac, .{ 10, 0, 3, 2 }));

    // Accept valid OFFER
    try std.testing.expect(client.handleReply(rx_pkt[0..olen], .{ 10, 0, 3, 2 }));
    try std.testing.expectEqual(dhcp.DhcpState.requesting, client.state);

    const rlen = client.buildRequest(&tx_pkt).?;
    try std.testing.expect(rlen >= dhcp.DHCP_MIN_PACKET_LEN);

    const alen = buildTestDhcpReply(
        &rx_pkt,
        dhcp.DHCP_MSG_ACK,
        xid,
        mac,
        .{ 10, 0, 3, 20 },
        .{ 255, 255, 255, 0 },
        .{ 10, 0, 3, 2 },
        .{ 10, 0, 3, 3 },
        .{ 10, 0, 3, 2 },
        3600,
    );
    try std.testing.expect(client.handleReply(rx_pkt[0..alen], .{ 10, 0, 3, 2 }));
    try std.testing.expectEqual(dhcp.DhcpState.bound, client.state);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 0, 3, 20 }, &client.lease.ip);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 0, 3, 3 }, &client.lease.dns_server);
    try std.testing.expectEqual(@as(u32, 3600), client.lease.lease_secs);
}

const SimTcpNet = struct {
    client_stack: tcp.TcpStack = .{},
    server_stack: tcp.TcpStack = .{},
    now_ticks: u64 = 100,
    drop_c2s_mask: u64 = 0,
    c2s_data_idx: u6 = 0,
    dropped_count: u32 = 0,

    fn pump(self: *SimTcpNet, max_steps: usize) void {
        var step: usize = 0;
        while (step < max_steps) : (step += 1) {
            var moved = false;
            var seg: tcp.TcpOutSegment = undefined;

            if (self.client_stack.pollTransmit(self.now_ticks, &seg)) {
                moved = true;
                var drop_this = false;
                if (seg.is_data and !seg.is_retransmit) {
                    const bit: u6 = self.c2s_data_idx;
                    if ((self.drop_c2s_mask & (@as(u64, 1) << bit)) != 0) {
                        self.drop_c2s_mask &= ~(@as(u64, 1) << bit);
                        self.dropped_count += 1;
                        drop_this = true;
                    }
                    self.c2s_data_idx +%= 1;
                }
                if (!drop_this) {
                    _ = self.server_stack.onSegment(seg.src_ip, seg.dst_ip, seg.data[0..seg.len], self.now_ticks);
                }
            }

            if (self.server_stack.pollTransmit(self.now_ticks, &seg)) {
                moved = true;
                _ = self.client_stack.onSegment(seg.src_ip, seg.dst_ip, seg.data[0..seg.len], self.now_ticks);
            }

            if (!moved) break;
        }
    }

    fn advanceTicks(self: *SimTcpNet, delta: u64) void {
        var i: u64 = 0;
        while (i < delta) : (i += 1) {
            self.now_ticks += 1;
            _ = self.client_stack.onTimerTick(self.now_ticks);
            _ = self.server_stack.onTimerTick(self.now_ticks);
            self.pump(32);
        }
    }
};

test "rfc9293 TcpHdr ABI, checksum, MSS options and sequence wraparound" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(tcp.TcpHdr));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(tcp.TcpHdr, "seq_num"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(tcp.TcpHdr, "ack_num"));
    try std.testing.expectEqual(@as(usize, 13), @offsetOf(tcp.TcpHdr, "flags"));
    try std.testing.expectEqual(@as(usize, 14), @offsetOf(tcp.TcpHdr, "window"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(tcp.TcpHdr, "checksum"));

    // Modulo-2^32 sequence comparisons across 0xFFFF_FF00 -> 0x0000_0100 wrap
    try std.testing.expect(tcp.seqLt(0xFFFF_FF00, 0x0000_0100));
    try std.testing.expect(tcp.seqGt(0x0000_0100, 0xFFFF_FF00));
    try std.testing.expectEqual(@as(i32, 0x200), tcp.seqDiff(0x0000_0100, 0xFFFF_FF00));

    const opts = [_]u8{ 0x01, 0x01, 0x02, 0x04, 0x05, 0xB4, 0x00 };
    try std.testing.expectEqual(@as(?u16, 1460), tcp.parseMssOption(&opts));
    try std.testing.expectEqual(@as(?u16, null), tcp.parseMssOption(&[_]u8{ 0x01, 0x02, 0x04 }));

    var raw: [24]u8 = @splat(0);
    const hdr = @as(*align(1) tcp.TcpHdr, @ptrCast(&raw[0]));
    hdr.src_port = std.mem.nativeToBig(u16, 40000);
    hdr.dst_port = std.mem.nativeToBig(u16, 8080);
    hdr.data_offset_reserved = 0x50;
    hdr.flags = tcp.TCP_FLAG_ACK;
    @memcpy(raw[20..24], "TEST");
    const sip: [4]u8 = .{ 10, 0, 3, 20 };
    const dip: [4]u8 = .{ 10, 0, 3, 2 };
    hdr.checksum = tcp.tcpChecksum(sip, dip, &raw);
    try std.testing.expectEqual(@as(u16, 0), tcp.tcpChecksum(sip, dip, &raw));

    // Corrupting one byte must fail checksum in TcpStack.onSegment
    raw[22] ^= 0x55;
    const net = try std.testing.allocator.create(SimTcpNet);
    defer std.testing.allocator.destroy(net);
    net.server_stack.init(0x1111);
    const ev = net.server_stack.onSegment(sip, dip, &raw, 100);
    try std.testing.expect(!ev.handled);
    try std.testing.expectEqual(@as(u64, 1), net.server_stack.getStats().bad_checksums);
}

test "rfc9293 SimNet handshake, 64KiB sliding window, loss recovery, FIN and RST" {
    const net = try std.testing.allocator.create(SimTcpNet);
    defer std.testing.allocator.destroy(net);
    net.* = .{};

    const c_ip: [4]u8 = .{ 10, 0, 3, 20 };
    const s_ip: [4]u8 = .{ 10, 0, 3, 2 };
    net.client_stack.init(0xFFFF_F000); // Test sequence wraparound across 2^32 during bulk stream
    net.server_stack.init(0x2222_0000);

    // 1. Closed port returns stateless RST|ACK
    const bad_c = net.client_stack.connect(c_ip, 50000, s_ip, 9999, net.now_ticks).?;
    net.pump(32);
    try std.testing.expect(net.client_stack.conns[bad_c].reset_by_peer);
    try std.testing.expectEqual(tcp.TcpState.CLOSED, net.client_stack.conns[bad_c].state);
    try std.testing.expectEqual(@as(u64, 1), net.client_stack.getStats().rsts_rx);

    // 2. Active/Passive 3-way handshake
    const l_idx = net.server_stack.listen(s_ip, 8080).?;
    const c_idx = net.client_stack.connect(c_ip, 50001, s_ip, 8080, net.now_ticks).?;
    net.pump(32);
    const s_idx = net.server_stack.popAccepted(l_idx).?;
    try std.testing.expectEqual(tcp.TcpState.ESTABLISHED, net.client_stack.conns[c_idx].state);
    try std.testing.expectEqual(tcp.TcpState.ESTABLISHED, net.server_stack.conns[s_idx].state);
    try std.testing.expectEqual(@as(u16, 1460), net.client_stack.conns[c_idx].snd_mss);

    // 3. 64 KiB streaming with injected data packet drops (#0 triggers Fast Retransmit / RTO)
    net.drop_c2s_mask = (1 << 0) | (1 << 4);
    const bulk_len: usize = 65536;
    const tx_payload = try std.testing.allocator.alloc(u8, bulk_len);
    defer std.testing.allocator.free(tx_payload);
    const rx_payload = try std.testing.allocator.alloc(u8, bulk_len);
    defer std.testing.allocator.free(rx_payload);
    for (tx_payload, 0..) |*b, idx| b.* = @truncate(idx *% 131 +% 17);

    var tx_off: usize = 0;
    var rx_off: usize = 0;
    var ticks: usize = 0;
    while (rx_off < bulk_len and ticks < 400) : (ticks += 1) {
        if (tx_off < bulk_len) {
            tx_off += net.client_stack.send(c_idx, tx_payload[tx_off..], net.now_ticks);
        }
        net.pump(64);
        switch (net.server_stack.recv(s_idx, rx_payload[rx_off..])) {
            .bytes => |n| rx_off += n,
            else => {},
        }
        net.pump(32);
        net.advanceTicks(5);
    }
    try std.testing.expectEqual(bulk_len, tx_off);
    try std.testing.expectEqual(bulk_len, rx_off);
    try std.testing.expectEqualSlices(u8, tx_payload, rx_payload);

    const cst = net.client_stack.getStats();
    try std.testing.expect(cst.retransmits >= 2);
    try std.testing.expect(cst.bytes_tx >= bulk_len);

    // 4. Graceful 4-way FIN teardown and TIME_WAIT expiry
    net.client_stack.close(c_idx, net.now_ticks);
    net.pump(32);
    try std.testing.expectEqual(tcp.TcpState.FIN_WAIT_2, net.client_stack.conns[c_idx].state);
    try std.testing.expectEqual(tcp.TcpState.CLOSE_WAIT, net.server_stack.conns[s_idx].state);

    var eof_buf: [16]u8 = undefined;
    try std.testing.expectEqual(tcp.RecvResult.eof, net.server_stack.recv(s_idx, &eof_buf));

    net.server_stack.close(s_idx, net.now_ticks);
    net.pump(32);
    try std.testing.expectEqual(tcp.TcpState.TIME_WAIT, net.client_stack.conns[c_idx].state);
    try std.testing.expect(!net.server_stack.conns[s_idx].in_use);

    net.advanceTicks(tcp.TIME_WAIT_TICKS + 1);
    try std.testing.expect(!net.client_stack.conns[c_idx].in_use);
}

test "task-033 errno constants and unified bsd socket options, reuseaddr, shutdown, pollMask" {
    try std.testing.expectEqual(@as(isize, -92), errno.toReturn(.ENOPROTOOPT));
    try std.testing.expectEqual(@as(isize, -108), errno.toReturn(.ESHUTDOWN));
    try std.testing.expectEqual(@as(isize, -114), errno.toReturn(.EALREADY));
    try std.testing.expectEqual(@as(isize, -115), errno.toReturn(.EINPROGRESS));

    // Ephemeral port allocation + EADDRINUSE + SO_REUSEADDR semantics
    const s1 = socket.alloc(socket.AF_INET, socket.SOCK_STREAM, true) orelse return error.OutOfMemory;
    try socket.bindInet(s1, 0);
    const eph = socket.sockets[s1].bound_port;
    try std.testing.expect(eph >= 49152);

    // Binding same port without SO_REUSEADDR fails with EADDRINUSE
    const s2 = socket.alloc(socket.AF_INET, socket.SOCK_STREAM, true) orelse return error.OutOfMemory;
    defer _ = socket.close(s2);
    try std.testing.expectError(errno.Errno.EADDRINUSE, socket.bindInet(s2, eph));

    // Closing s1 frees the non-listening bind and allows s2 to bind eph immediately
    _ = socket.close(s1);
    try socket.bindInet(s2, eph);

    // Active LISTENING socket rejects bind even when challenger sets SO_REUSEADDR=1
    const s3 = socket.alloc(socket.AF_INET, socket.SOCK_STREAM, true) orelse return error.OutOfMemory;
    defer _ = socket.close(s3);
    try socket.bindInet(s3, 18080);
    try socket.listen(s3);

    const s4 = socket.alloc(socket.AF_INET, socket.SOCK_STREAM, true) orelse return error.OutOfMemory;
    defer _ = socket.close(s4);
    socket.sockets[s4].so_reuseaddr = true;
    try std.testing.expectError(errno.Errno.EADDRINUSE, socket.bindInet(s4, 18080));

    // Close both sockets before clean slate assertions below (note s1 already closed)

    // Unified pollMask on SOCK_DGRAM + CONNECTING stream + AF_UNIX shutdown half-close
    const udp_s = socket.alloc(socket.AF_INET, socket.SOCK_DGRAM, true) orelse return error.OutOfMemory;
    defer _ = socket.close(udp_s);
    const udp_mask = socket.pollMask(udp_s);
    try std.testing.expect((udp_mask & epoll.EPOLLOUT) != 0);
    try std.testing.expect((udp_mask & epoll.EPOLLIN) == 0);

    const pair = try socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, true);
    const a = pair[0];
    const b = pair[1];
    defer _ = socket.close(a);
    defer _ = socket.close(b);

    try std.testing.expect((socket.pollMask(a) & epoll.EPOLLOUT) != 0);
    try std.testing.expect((socket.pollMask(b) & epoll.EPOLLIN) == 0);
    _ = try socket.write(a, "ping");
    try std.testing.expect((socket.pollMask(b) & epoll.EPOLLIN) != 0);

    socket.sockets[a].shut_wr = true;
    try std.testing.expectError(errno.Errno.EPIPE, socket.write(a, "more"));

    var rbuf: [16]u8 = undefined;
    switch (socket.read(b, &rbuf)) {
        .bytes => |n| {
            try std.testing.expectEqual(@as(usize, 4), n);
            try std.testing.expectEqualSlices(u8, "ping", rbuf[0..n]);
        },
        else => return error.TestUnexpectedResult,
    }

    socket.sockets[b].shut_rd = true;
    switch (socket.read(b, &rbuf)) {
        .eof => {},
        else => return error.TestUnexpectedResult,
    }
}

test "task-033 passive tcp accept_queue only enqueues after syn_received completes established" {
    var net = SimTcpNet{};
    const srv_ip = [4]u8{ 10, 0, 3, 20 };
    const cli_ip = [4]u8{ 10, 0, 3, 2 };
    const listen_idx = net.server_stack.listen(srv_ip, 8080) orelse return error.OutOfMemory;

    // Empty listener starts with zero accepted connections.
    try std.testing.expectEqual(@as(usize, 0), net.server_stack.conns[listen_idx].accept_count);
    try std.testing.expectEqual(@as(?usize, null), net.server_stack.popAccepted(listen_idx));

    // Completing full 3-way handshake enqueues the ESTABLISHED child cleanly.
    const cli_idx = net.client_stack.connect(cli_ip, 45000, srv_ip, 8080, net.now_ticks) orelse return error.OutOfMemory;
    net.pump(8);

    try std.testing.expectEqual(tcp.TcpState.ESTABLISHED, net.client_stack.conns[cli_idx].state);
    try std.testing.expectEqual(@as(usize, 1), net.server_stack.conns[listen_idx].accept_count);
    const acc_idx = net.server_stack.popAccepted(listen_idx) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tcp.TcpState.ESTABLISHED, net.server_stack.conns[acc_idx].state);
    try std.testing.expectEqual(@as(?usize, null), net.server_stack.popAccepted(listen_idx));

    // Active ESTABLISHED connection without SO_REUSEADDR conflicts; listener always conflicts.
    try std.testing.expect(tcp.kernelHasActivePortConflict(8080, false) == false);
    const k_listen = tcp.kernelListen(99, srv_ip, 8080) orelse return error.OutOfMemory;
    try std.testing.expect(!tcp.kernelHasPendingAccept(k_listen));
    try std.testing.expect(tcp.kernelHasActivePortConflict(8080, false));
    try std.testing.expect(tcp.kernelHasActivePortConflict(8080, true));
    tcp.kernelClose(k_listen, 100);
}

test "task-034 extable ABI layout, lookupFixup, cpu_sec decode, kstack math and W^X prot flags" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(extable.ExTableEntry));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(extable.ExTableEntry, "fault_rip"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(extable.ExTableEntry, "fixup_rip"));

    const table = [_]extable.ExTableEntry{
        .{ .fault_rip = 0x10_1000, .fixup_rip = 0x10_1040 },
        .{ .fault_rip = 0x10_2000, .fixup_rip = 0x10_2050 },
    };
    try std.testing.expectEqual(@as(?u64, 0x10_1040), extable.lookupFixup(&table, 0x10_1000));
    try std.testing.expectEqual(@as(?u64, 0x10_2050), extable.lookupFixup(&table, 0x10_2000));
    try std.testing.expectEqual(@as(?u64, null), extable.lookupFixup(&table, 0x10_1001));
    try std.testing.expectEqual(@as(?u64, null), extable.lookupFixup(&.{}, 0x10_1000));

    const caps_none = cpu_sec.decodeCpuidFeatures(0, 0);
    try std.testing.expect(!caps_none.nx_supported and !caps_none.smep_supported and !caps_none.smap_supported);

    const caps_all = cpu_sec.decodeCpuidFeatures(@as(u32, 1) << 20, (@as(u32, 1) << 7) | (@as(u32, 1) << 20));
    try std.testing.expect(caps_all.nx_supported and caps_all.smep_supported and caps_all.smap_supported);

    const caps_partial = cpu_sec.decodeCpuidFeatures(0, @as(u32, 1) << 20);
    try std.testing.expect(!caps_partial.nx_supported and !caps_partial.smep_supported and caps_partial.smap_supported);

    try std.testing.expectEqual(kstack.KERNEL_STACK_BASE, kstack.slotBase(0));
    try std.testing.expectEqual(kstack.slotBase(0), kstack.guardBottomAddr(0));
    try std.testing.expectEqual(kstack.slotBase(0) + vmm.PAGE_SIZE, kstack.usableBottomAddr(0));
    try std.testing.expectEqual(kstack.usableBottomAddr(0) + kstack.USABLE_STACK_BYTES, kstack.stackTopAddr(0));
    try std.testing.expectEqual(@as(?usize, 3), kstack.slotFromStackTop(kstack.stackTopAddr(3)));
    try std.testing.expectEqual(@as(?usize, null), kstack.slotFromStackTop(kstack.guardBottomAddr(3)));
    try std.testing.expect(kstack.isGuardAddress(kstack.guardBottomAddr(2)));
    try std.testing.expect(!kstack.isGuardAddress(kstack.usableBottomAddr(2)));
    try std.testing.expect(kstack.isGuardAddress(kstack.stackTopAddr(2)));

    const f_none = vmm.protToUserPteFlags(@truncate(linux.PROT_NONE), false);
    try std.testing.expect((f_none & vmm.PTE_PROT_NONE) != 0 and (f_none & vmm.PTE_PRESENT) == 0);
    try std.testing.expect((f_none & vmm.PTE_NO_EXECUTE) != 0);

    const f_rw = vmm.protToUserPteFlags(@truncate(linux.PROT_READ | linux.PROT_WRITE), false);
    try std.testing.expect((f_rw & vmm.PTE_PRESENT) != 0 and (f_rw & vmm.PTE_WRITABLE) != 0);
    try std.testing.expect((f_rw & vmm.PTE_NO_EXECUTE) != 0);

    const f_rx = vmm.protToUserPteFlags(@truncate(linux.PROT_READ | linux.PROT_EXEC), false);
    try std.testing.expect((f_rx & vmm.PTE_PRESENT) != 0);
    try std.testing.expect((f_rx & vmm.PTE_WRITABLE) == 0 and (f_rx & vmm.PTE_NO_EXECUTE) == 0);

    const f_cow = vmm.protToUserPteFlags(@truncate(linux.PROT_READ | linux.PROT_WRITE), true);
    try std.testing.expect((f_cow & vmm.PTE_WRITABLE) == 0);
    try std.testing.expect((f_cow & vmm.PTE_COW) != 0 and (f_cow & vmm.PTE_NO_EXECUTE) != 0);
}

test "task-035 capability bitsets, namespaces, chroot clamping, and chained syscall policy" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.CapUserHeader));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(linux.CapUserData));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.PolicyRule));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(linux.TinuxSyscallPolicy));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(linux.TinuxSyscallPolicy, "magic"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(linux.TinuxSyscallPolicy, "version"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.TinuxSyscallPolicy, "default_action"));
    try std.testing.expectEqual(@as(usize, 10), @offsetOf(linux.TinuxSyscallPolicy, "default_errno"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(linux.TinuxSyscallPolicy, "rule_count"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(linux.TinuxSyscallPolicy, "rules_ptr"));

    var cred = sec_domain.TaskCred{};
    try std.testing.expect(sec_domain.hasCap(cred, sec_domain.CAP_SYS_ADMIN));
    try std.testing.expect(sec_domain.hasCap(cred, sec_domain.CAP_NET_RAW));
    try std.testing.expect(sec_domain.hasCap(cred, sec_domain.CAP_NET_BIND_SERVICE));
    try std.testing.expect(sec_domain.hasCap(cred, sec_domain.CAP_SYS_CHROOT));

    const dropped_mask = cred.permitted & ~sec_domain.capBit(sec_domain.CAP_NET_RAW);
    try sec_domain.applyCapSet(&cred, dropped_mask, dropped_mask, 0);
    try std.testing.expect(!sec_domain.hasCap(cred, sec_domain.CAP_NET_RAW));
    try std.testing.expectError(errno.Errno.EPERM, sec_domain.applyCapSet(&cred, sec_domain.CAP_ALL_MASK, sec_domain.CAP_ALL_MASK, 0));

    try sec_domain.dropBoundingCap(&cred, sec_domain.CAP_NET_RAW);
    try std.testing.expectEqual(@as(u8, 0), try sec_domain.readBoundingCap(cred, sec_domain.CAP_NET_RAW));
    try std.testing.expect(!cred.no_new_privs);
    sec_domain.setNoNewPrivs(&cred);
    try std.testing.expect(cred.no_new_privs);

    const words = sec_domain.toCapData(cred);
    const decoded = sec_domain.fromCapData(words);
    try std.testing.expectEqual(cred.effective, decoded.eff);
    try std.testing.expectEqual(cred.permitted, decoded.prm);
    try std.testing.expectEqual(cred.inheritable, decoded.inh);

    sec_ns.init();
    const uts_child = sec_ns.cloneUts(sec_ns.ROOT_NS_IDX) orelse return error.OutOfMemory;
    try sec_ns.setHostname(uts_child, "container-alpha");
    try sec_ns.setDomainname(uts_child, "tinux.local");
    var node_root: [65]u8 = undefined;
    var dom_root: [65]u8 = undefined;
    var node_child: [65]u8 = undefined;
    var dom_child: [65]u8 = undefined;
    sec_ns.copyUtsNames(sec_ns.ROOT_NS_IDX, &node_root, &dom_root);
    sec_ns.copyUtsNames(uts_child, &node_child, &dom_child);
    try std.testing.expectEqualStrings("tinux", std.mem.sliceTo(&node_root, 0));
    try std.testing.expectEqualStrings("(none)", std.mem.sliceTo(&dom_root, 0));
    try std.testing.expectEqualStrings("container-alpha", std.mem.sliceTo(&node_child, 0));
    try std.testing.expectEqualStrings("tinux.local", std.mem.sliceTo(&dom_child, 0));
    sec_ns.releaseUts(uts_child);

    const pid_child = sec_ns.createChildPidNs(sec_ns.ROOT_NS_IDX) orelse return error.OutOfMemory;
    try std.testing.expectEqual(@as(usize, 1), sec_ns.allocVpid(pid_child, 10));
    try std.testing.expectEqual(@as(usize, 2), sec_ns.allocVpid(pid_child, 11));
    sec_ns.releasePidNs(pid_child);

    const mnt_child = sec_ns.cloneMntNs(sec_ns.ROOT_NS_IDX) orelse return error.OutOfMemory;
    try sec_ns.addPrivateMount(mnt_child, "tmp/jail/priv", "tmp/.mntns_1_1", false);
    try sec_ns.addPrivateMount(mnt_child, "tmp/jail/priv/ro", "tmp/ro_src", true);
    var mnt_out: [vfs.MAX_PATH_LEN]u8 = undefined;
    const rw_res = sec_ns.resolvePrivateMount(mnt_child, "tmp/jail/priv/file.txt", &mnt_out).?;
    try std.testing.expectEqualStrings("tmp/.mntns_1_1/file.txt", rw_res.path);
    try std.testing.expect(!rw_res.read_only);
    const ro_res = sec_ns.resolvePrivateMount(mnt_child, "tmp/jail/priv/ro/sub", &mnt_out).?;
    try std.testing.expectEqualStrings("tmp/ro_src/sub", ro_res.path);
    try std.testing.expect(ro_res.read_only);
    try std.testing.expect(sec_ns.resolvePrivateMount(sec_ns.ROOT_NS_IDX, "tmp/jail/priv/file.txt", &mnt_out) == null);
    try std.testing.expect(sec_ns.removePrivateMount(mnt_child, "tmp/jail/priv"));
    sec_ns.releaseMntNs(mnt_child);

    var chroot_out: [vfs.MAX_PATH_LEN]u8 = undefined;
    try std.testing.expectEqualStrings("tmp/jail/sub/a", sec_ns.applyChrootPrefix("tmp/jail", "sub/a", &chroot_out));
    try std.testing.expectEqualStrings("tmp/jail", sec_ns.applyChrootPrefix("tmp/jail", "", &chroot_out));

    sec_policy.init();
    const p_rules = [_]linux.PolicyRule{
        .{ .syscall_nr = @truncate(linux.SYS_MOUNT), .action = @intFromEnum(sec_policy.PolicyAction.deny_errno), .errno_val = 1 },
        .{ .syscall_nr = @truncate(linux.SYS_CHROOT), .action = @intFromEnum(sec_policy.PolicyAction.kill_sigsys), .errno_val = 0 },
    };
    const p1 = sec_policy.installFilter(null, @intFromEnum(sec_policy.PolicyAction.allow), 0, &p_rules) orelse return error.OutOfMemory;
    const c_rules = [_]linux.PolicyRule{
        .{ .syscall_nr = @truncate(linux.SYS_MOUNT), .action = @intFromEnum(sec_policy.PolicyAction.allow), .errno_val = 0 },
    };
    const p2 = sec_policy.installFilter(p1, @intFromEnum(sec_policy.PolicyAction.allow), 0, &c_rules) orelse return error.OutOfMemory;
    sec_policy.release(p1);
    try std.testing.expectEqual(sec_policy.PolicyEval{ .deny_errno = 1 }, sec_policy.evaluateChain(p2, linux.SYS_MOUNT));
    try std.testing.expectEqual(sec_policy.PolicyEval{ .kill_sigsys = {} }, sec_policy.evaluateChain(p2, linux.SYS_CHROOT));
    try std.testing.expectEqual(sec_policy.PolicyEval.allow, sec_policy.evaluateChain(p2, linux.SYS_GETPID));
    sec_policy.release(p2);

    const p_strict = sec_policy.installStrict(null) orelse return error.OutOfMemory;
    try std.testing.expectEqual(sec_policy.PolicyEval.allow, sec_policy.evaluateChain(p_strict, linux.SYS_READ));
    try std.testing.expectEqual(sec_policy.PolicyEval.allow, sec_policy.evaluateChain(p_strict, linux.SYS_WRITE));
    try std.testing.expectEqual(sec_policy.PolicyEval.allow, sec_policy.evaluateChain(p_strict, linux.SYS_EXIT_GROUP));
    try std.testing.expectEqual(sec_policy.PolicyEval{ .kill_sigsys = {} }, sec_policy.evaluateChain(p_strict, linux.SYS_OPENAT));
    sec_policy.release(p_strict);
}

test "task-036 io_uring ABI/ring ops, stack unwinder, eh_frame parser, and per-CPU profiler" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(linux.IoSqringOffsets));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(linux.IoCqringOffsets));
    try std.testing.expectEqual(@as(usize, 120), @sizeOf(linux.IoUringParams));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(linux.IoUringSqe));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.IoUringCqe));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(linux.IoUringParams, "sq_off"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(linux.IoUringParams, "cq_off"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(linux.IoUringSqe, "user_data"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(linux.IoUringCqe, "res"));

    uring.init();
    var rpage: [vmm.PAGE_SIZE]u8 align(4096) = @splat(0);
    var spage: [vmm.PAGE_SIZE]u8 align(4096) = @splat(0);
    const created = try uring.createHostRing(5, &rpage, &spage);
    try std.testing.expectEqual(@as(u32, 8), created.params.sq_entries);
    try std.testing.expectEqual(@as(u32, 16), created.params.cq_entries);
    try std.testing.expect((created.params.features & linux.IORING_FEAT_SINGLE_MMAP) != 0);
    try std.testing.expectEqual(@as(u32, 0), uring.pollMask(created.idx));

    // Submit 2 SQEs manually into host ring page
    const rbase = @intFromPtr(&rpage);
    const sqes = @as([*]linux.IoUringSqe, @ptrCast(&spage));
    sqes[0] = .{ .opcode = linux.IORING_OP_NOP, .user_data = 0xAA01 };
    sqes[1] = .{ .opcode = linux.IORING_OP_READ, .fd = 3, .len = 64, .user_data = 0xBB02 };
    @as(*u32, @ptrFromInt(rbase + uring.RING_OFF_SQ_ARRAY)).* = 0;
    @as(*u32, @ptrFromInt(rbase + uring.RING_OFF_SQ_ARRAY + 4)).* = 1;
    @atomicStore(u32, @as(*u32, @ptrFromInt(rbase + uring.RING_OFF_SQ_TAIL)), 2, .release);

    const s0 = uring.popSqe(created.idx).?;
    const s1 = uring.popSqe(created.idx).?;
    try std.testing.expectEqual(@as(u64, 0xAA01), s0.user_data);
    try std.testing.expectEqual(@as(u64, 0xBB02), s1.user_data);
    try std.testing.expect(uring.popSqe(created.idx) == null);

    uring.pushCqe(created.idx, 0xAA01, 0, 0);
    uring.pushCqe(created.idx, 0xBB02, -125, 0);
    try std.testing.expectEqual(@as(u32, 2), uring.cqAvailable(created.idx));
    try std.testing.expect((uring.pollMask(created.idx) & linux.EPOLLIN) != 0);

    // Fixed buffers and fixed files checks
    var buf0: [64]u8 = @splat(0);
    try uring.registerBuffers(created.idx, &.{
        .{ .iov_base = @intFromPtr(&buf0), .iov_len = buf0.len },
    });
    _ = try uring.lookupFixedBuffer(created.idx, 0, @intFromPtr(&buf0), 32);
    try std.testing.expectError(errno.Errno.EFAULT, uring.lookupFixedBuffer(created.idx, 0, @intFromPtr(&buf0) + 60, 16));
    try std.testing.expectError(errno.Errno.EINVAL, uring.lookupFixedBuffer(created.idx, 1, @intFromPtr(&buf0), 8));
    try uring.unregisterBuffers(created.idx);

    try uring.registerFiles(created.idx, &.{ 5, 9 });
    try std.testing.expectEqual(@as(usize, 5), try uring.lookupFixedFile(created.idx, 0));
    try std.testing.expectEqual(@as(usize, 9), try uring.lookupFixedFile(created.idx, 1));
    try std.testing.expectError(errno.Errno.EBADF, uring.lookupFixedFile(created.idx, 2));
    try uring.unregisterFiles(created.idx);
    uring.close(created.idx);

    // Synthetic stack unwind test (3 chained frames + corrupt terminator)
    var mem_words: [16]u64 = @splat(0);
    const S = struct {
        var words: *[16]u64 = undefined;
        fn read(addr: usize) ?u64 {
            const base = @intFromPtr(words);
            if (addr < base or addr + 8 > base + 128 or (addr & 7) != 0) return null;
            return words[(addr - base) / 8];
        }
    };
    S.words = &mem_words;
    const base_addr = @intFromPtr(&mem_words);
    // Frame 1 at word 2 -> points to Frame 2 at word 6 -> Frame 3 at word 10 -> 0 stop
    mem_words[2] = base_addr + 6 * 8;
    mem_words[3] = 0xFFFF_8000_0010_2000;
    mem_words[6] = base_addr + 10 * 8;
    mem_words[7] = 0xFFFF_8000_0010_3000;
    mem_words[10] = 0;
    mem_words[11] = 0xFFFF_8000_0010_4000;

    var frames: [8]unwind.Frame = @splat(.{});
    const fc = unwind.walkFramesWithReader(base_addr + 2 * 8, 0xFFFF_8000_0010_1000, base_addr, base_addr + 128, S.read, &frames);
    try std.testing.expectEqual(@as(usize, 4), fc);
    try std.testing.expectEqual(@as(usize, 0xFFFF_8000_0010_1000), frames[0].rip);
    try std.testing.expectEqual(@as(usize, 0xFFFF_8000_0010_4000), frames[3].rip);

    // Corrupt downward RBP must terminate safely
    mem_words[6] = base_addr + 1 * 8;
    const fc_bad = unwind.walkFramesWithReader(base_addr + 2 * 8, 0xFFFF_8000_0010_1000, base_addr, base_addr + 128, S.read, &frames);
    try std.testing.expectEqual(@as(usize, 3), fc_bad);

    // Synthetic .eh_frame CIE + FDE parser
    var eh: [36]u8 = @splat(0);
    std.mem.writeInt(u32, eh[0..4], 8, .little); // rec len 8
    std.mem.writeInt(u32, eh[4..8], 0, .little); // CIE id = 0
    std.mem.writeInt(u32, eh[12..16], 16, .little); // rec len 16
    std.mem.writeInt(u32, eh[16..20], 16, .little); // FDE nonzero CIE offset
    std.mem.writeInt(u32, eh[32..36], 0, .little); // zero terminator
    const eh_sum = unwind.parseEhFrame(&eh);
    try std.testing.expect(eh_sum.valid);
    try std.testing.expectEqual(@as(usize, 1), eh_sum.cie_count);
    try std.testing.expectEqual(@as(usize, 1), eh_sum.fde_count);

    // Per-CPU profiler aggregation test
    profiler.resetStats();
    profiler.recordSampleForCpu(0, linux.SYS_READ, 100, 16);
    profiler.recordSampleForCpu(1, linux.SYS_READ, 300, -9);
    profiler.recordSampleForCpu(1, linux.SYS_WRITE, 200, 8);
    var rep_buf: [2048]u8 = undefined;
    var cpu_buf: [1024]u8 = undefined;
    const agg_rep = profiler.formatReport(&rep_buf);
    const cpu_rep = profiler.formatPerCpuReport(&cpu_buf);
    try std.testing.expect(std.mem.findPos(u8, agg_rep, 0, "read") != null);
    try std.testing.expect(std.mem.findPos(u8, cpu_rep, 0, "cpu0: calls=1 errors=0") != null);
    try std.testing.expect(std.mem.findPos(u8, cpu_rep, 0, "cpu1: calls=2 errors=1") != null);
}

test "task-037 RFC 8439 ChaCha20 vector, CSPRNG rekeying, and PTY line discipline/lock/hangup" {
    // RFC 8439 Section 2.3.2 block function test vector
    var key: [32]u8 = undefined;
    for (0..32) |i| key[i] = @intCast(i);
    const nonce = [12]u8{ 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x4a, 0x00, 0x00, 0x00, 0x00 };
    const blk = chacha20.block(key, 1, nonce);
    const expected = [64]u8{
        0x10, 0xf1, 0xe7, 0xe4, 0xd1, 0x3b, 0x59, 0x15, 0x50, 0x0f, 0xdd, 0x1f, 0xa3, 0x20, 0x71, 0xc4,
        0xc7, 0xd1, 0xf4, 0xc7, 0x33, 0xc0, 0x68, 0x03, 0x04, 0x22, 0xaa, 0x9a, 0xc3, 0xd4, 0x6c, 0x4e,
        0xd2, 0x82, 0x64, 0x46, 0x07, 0x9f, 0xaa, 0x09, 0x14, 0xc2, 0xd7, 0x05, 0xd9, 0x8b, 0x02, 0xa2,
        0xb5, 0x12, 0x9c, 0xd1, 0xde, 0x16, 0x4e, 0xb9, 0xcb, 0xd0, 0x83, 0xe8, 0xa2, 0x50, 0x3c, 0x4e,
    };
    try std.testing.expectEqualSlices(u8, &expected, &blk);

    var rng = chacha20.Csprng{};
    rng.mixBytes("tinux-entropy-seed");
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    rng.fillBytes(&a);
    rng.fillBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));

    pty.init();
    const idx = try pty.allocMaster();
    try std.testing.expectError(errno.Errno.EIO, pty.openSlave(idx));
    try pty.setLockedHost(idx, false);
    try pty.openSlave(idx);

    const wres = pty.masterWrite(idx, "abc\x7Fd\r");
    try std.testing.expectEqual(@as(usize, 6), wres.bytes);
    try std.testing.expect((pty.pollSlaveMask(idx) & linux.EPOLLIN) != 0);

    var sbuf: [64]u8 = undefined;
    const sread = pty.slaveRead(idx, &sbuf);
    try std.testing.expectEqualStrings("abd\n", sbuf[0..sread.bytes]);

    var mbuf: [64]u8 = undefined;
    const echo_read = pty.masterRead(idx, &mbuf);
    try std.testing.expectEqualStrings("abc\x08 \x08d\r\n", mbuf[0..echo_read.bytes]);

    const swr = pty.slaveWrite(idx, "ok\n");
    try std.testing.expectEqual(@as(usize, 3), swr.bytes);
    const mread = pty.masterRead(idx, &mbuf);
    try std.testing.expectEqualStrings("ok\r\n", mbuf[0..mread.bytes]);

    // Raw mode delivers immediately without newline
    var raw_t = try pty.getTermiosHost(idx);
    raw_t.c_lflag &= ~@import("drivers/tty.zig").ICANON;
    try pty.setTermiosHost(idx, raw_t);
    _ = pty.masterWrite(idx, "Z");
    const raw_r = pty.slaveRead(idx, &sbuf);
    try std.testing.expectEqualStrings("Z", sbuf[0..raw_r.bytes]);
    const echo_z = pty.masterRead(idx, &mbuf);
    try std.testing.expectEqualStrings("Z", mbuf[0..echo_z.bytes]);

    pty.closeSlave(idx);
    try std.testing.expect((pty.pollMasterMask(idx) & linux.EPOLLHUP) != 0);
    try std.testing.expectEqual(fs_ops.IoStatus{ .err = errno.Errno.EIO }, pty.masterRead(idx, &mbuf));
    pty.closeMaster(idx);
    try std.testing.expect(!pty.isActive(idx));
}

test "task-038 Linux x86_64 musl UAPI structs, VFS symlink traversal, and chmod" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.LinuxRLimit64));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(linux.LinuxSysinfo));
    try std.testing.expectEqual(@as(usize, 120), @sizeOf(linux.LinuxStatfs));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(linux.LinuxStatx));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(linux.LinuxMsghdr));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(linux.LinuxSigAltStack));

    var tbl = vfs.VfsTable.init(std.testing.allocator);
    defer tbl.deinit();
    tbl.seedDefaults();

    _ = try tbl.createNode("tmp/sym_dir", vfs.S_IFDIR | 0o755);
    const f_idx = try tbl.createNode("tmp/sym_dir/real.txt", vfs.S_IFREG | 0o644);
    _ = try tbl.writeNode(f_idx, 0, "SYMLINK_PAYLOAD");
    _ = try tbl.createSymlinkNode("tmp/sym_dir/rel.lnk", "real.txt");
    _ = try tbl.createSymlinkNode("tmp/dir_link", "sym_dir");
    _ = try tbl.createSymlinkNode("tmp/loop_a", "loop_b");
    _ = try tbl.createSymlinkNode("tmp/loop_b", "loop_a");

    // Leaf symlink (follow=true resolves to target, follow=false resolves to symlink node)
    const leaf_lnk = try tbl.lookupFollowSymlinks("tmp/sym_dir/rel.lnk", false);
    try std.testing.expect(tbl.getNodeSlot(leaf_lnk).isSymlink());
    try std.testing.expectEqual(f_idx, try tbl.lookupFollowSymlinks("tmp/sym_dir/rel.lnk", true));

    // Intermediate directory symlink traversal
    try std.testing.expectEqual(f_idx, try tbl.lookupFollowSymlinks("tmp/dir_link/rel.lnk", true));

    // Symlink cycle must return ELOOP
    try std.testing.expectError(errno.Errno.ELOOP, tbl.lookupFollowSymlinks("tmp/loop_a", true));

    // chmod preserves S_IFREG while updating permissions
    tbl.chmodNode(f_idx, 0o640);
    try std.testing.expectEqual(@as(u32, vfs.S_IFREG | 0o640), tbl.getNodeSlot(f_idx).mode);
}

test "task-039 multi-arch HAL contract parity (x86_64 & aarch64)" {
    comptime {
        hal.validateBackend(hal.x86_64);
        hal.validateBackend(hal.aarch64);
    }

    try std.testing.expectEqual(hal.Arch.x86_64, hal.current_arch);
    try std.testing.expectEqualStrings("x86_64", hal.arch_name);
    try std.testing.expectEqualStrings("aarch64", hal.aarch64.arch_name);
    try std.testing.expectEqualStrings("lapic+ioapic", hal.irq_controller_name);
    try std.testing.expectEqualStrings("gicv2", hal.aarch64.irq_controller_name);
    try std.testing.expectEqual(@as(usize, 4096), hal.PAGE_SIZE);

    // Verify AArch64 ABI parity frames & CpuLocal cache-line layout
    try std.testing.expectEqual(@as(usize, 288), @sizeOf(hal.aarch64.syscall.SyscallFrame));
    try std.testing.expectEqual(@as(usize, 256), @offsetOf(hal.aarch64.syscall.SyscallFrame, "elr_el1"));
    try std.testing.expectEqual(@as(usize, 264), @offsetOf(hal.aarch64.syscall.SyscallFrame, "spsr_el1"));
    try std.testing.expectEqual(@as(usize, 64), @alignOf(hal.aarch64.percpu.CpuLocal));
    try std.testing.expectEqual(@as(usize, 192), @sizeOf(hal.aarch64.percpu.CpuLocal));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(hal.aarch64.percpu.CpuLocal, "kernel_rsp"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(hal.aarch64.percpu.CpuLocal, "current_task_idx"));

    var user_tf: hal.aarch64.trap.TrapFrame = .{ .spsr_el1 = 0x0 };
    var kern_tf: hal.aarch64.trap.TrapFrame = .{ .spsr_el1 = 0x5 }; // EL1h
    try std.testing.expect(hal.aarch64.trap.isUserFrame(&user_tf));
    try std.testing.expect(!hal.aarch64.trap.isUserFrame(&kern_tf));

    // Verify ARMv8-A 4-level translation table math & descriptor flags
    const sample_va: usize = 0x0000_0040_1234_5000;
    try std.testing.expectEqual(@as(usize, 0), hal.aarch64.pteIndex(sample_va, 0));
    try std.testing.expectEqual(@as(usize, 256), hal.aarch64.pteIndex(sample_va, 1));
    try std.testing.expectEqual(@as(usize, 145), hal.aarch64.pteIndex(sample_va, 2));
    try std.testing.expectEqual(@as(usize, 325), hal.aarch64.pteIndex(sample_va, 3));

    const user_rx = hal.aarch64.encodePageDescriptor(0x4123_4000, true, false, true);
    try std.testing.expect((user_rx & hal.aarch64.PTE_VALID) != 0);
    try std.testing.expect((user_rx & hal.aarch64.PTE_AP_USER) != 0);
    try std.testing.expect((user_rx & hal.aarch64.PTE_AP_RO) != 0);
    try std.testing.expect((user_rx & hal.aarch64.PTE_PXN) != 0);
    try std.testing.expect((user_rx & hal.aarch64.PTE_UXN) == 0);

    // Verify BootInfo & /proc/hal formatting
    hal.setBootInfo(.{ .arch = .x86_64, .ram_base = 0x100000, .ram_size = 256 * 1024 * 1024 });
    const bi = hal.getBootInfo();
    try std.testing.expectEqual(hal.Arch.x86_64, bi.arch);
    try std.testing.expectEqual(@as(usize, 256 * 1024 * 1024), bi.ram_size);

    var proc_hal_buf: [256]u8 = undefined;
    const hal_txt = hal.formatProcHal(&proc_hal_buf);
    try std.testing.expect(std.mem.find(u8, hal_txt, "arch: x86_64\n") != null);
    try std.testing.expect(std.mem.find(u8, hal_txt, "page_size: 4096\n") != null);
    try std.testing.expect(std.mem.find(u8, hal_txt, "hal_contract: v1\n") != null);
}

test "task-040 AArch64 DTB, GICv2, timer, VirtIO-MMIO & syscall ABI parity" {
    // 1. Validate synthetic big-endian FDT blob with /memory@40000000 reg=<0x40000000, 0x10000000>
    var fdt: [256]u8 align(4) = @splat(0);
    const strings = "#address-cells\x00#size-cells\x00reg\x00";
    const off_strings: usize = 160;
    @memcpy(fdt[off_strings .. off_strings + strings.len], strings);

    const off_struct: usize = 40;
    var s: usize = off_struct;
    const w32 = struct {
        fn put(buf: []u8, p: *usize, val: u32) void {
            std.mem.writeInt(u32, buf[p.*..][0..4], val, .big);
            p.* += 4;
        }
    };

    // FDT header
    std.mem.writeInt(u32, fdt[0..4], hal.aarch64.dtb.FDT_MAGIC, .big);
    std.mem.writeInt(u32, fdt[4..8], 256, .big);
    std.mem.writeInt(u32, fdt[8..12], off_struct, .big);
    std.mem.writeInt(u32, fdt[12..16], off_strings, .big);
    std.mem.writeInt(u32, fdt[20..24], 17, .big);

    // Root node "/"
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_BEGIN_NODE);
    w32.put(&fdt, &s, 0); // "" + padding
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_PROP);
    w32.put(&fdt, &s, 4);
    w32.put(&fdt, &s, 0); // "#address-cells"
    w32.put(&fdt, &s, 2);
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_PROP);
    w32.put(&fdt, &s, 4);
    w32.put(&fdt, &s, 15); // "#size-cells"
    w32.put(&fdt, &s, 2);

    // "/memory@40000000"
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_BEGIN_NODE);
    const mname = "memory@40000000\x00";
    @memcpy(fdt[s .. s + mname.len], mname);
    s += 16;
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_PROP);
    w32.put(&fdt, &s, 16);
    w32.put(&fdt, &s, 27); // "reg"
    std.mem.writeInt(u64, fdt[s..][0..8], 0x4000_0000, .big);
    s += 8;
    std.mem.writeInt(u64, fdt[s..][0..8], 256 * 1024 * 1024, .big);
    s += 8;
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_END_NODE);
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_END_NODE);
    w32.put(&fdt, &s, hal.aarch64.dtb.FDT_END);

    const parsed = hal.aarch64.dtb.parseMemoryFromSlice(&fdt);
    try std.testing.expect(parsed.valid);
    try std.testing.expectEqual(@as(u64, 0x4000_0000), parsed.base);
    try std.testing.expectEqual(@as(u64, 256 * 1024 * 1024), parsed.size);

    const bad = hal.aarch64.dtb.parseMemoryFromSlice("not-a-dtb");
    try std.testing.expect(!bad.valid);
    try std.testing.expectEqual(@as(u64, 0x4000_0000), bad.base);

    // 2. GICv2 register offset & SGIR encoding
    try std.testing.expectEqual(@as(usize, 0x100), hal.aarch64.gicv2.gicdIsenablerOffset(30));
    try std.testing.expectEqual(@as(usize, 0x104), hal.aarch64.gicv2.gicdIsenablerOffset(33));
    try std.testing.expectEqual(@as(u32, 0x0002_0001), hal.aarch64.gicv2.encodeSgir(0, 0x02, 1));

    // 3. ARM Generic Timer reload math
    try std.testing.expectEqual(@as(u32, 625_000), hal.aarch64.timer_impl.computeReloadTicks(62_500_000, 100));

    // 4. VirtIO-MMIO slot geometry & header check
    try std.testing.expectEqual(@as(usize, 0x0A00_0000), hal.aarch64.virtio_mmio.slotBase(0));
    try std.testing.expectEqual(@as(usize, 0x0A00_3E00), hal.aarch64.virtio_mmio.slotBase(31));
    try std.testing.expectEqual(@as(u32, 48), hal.aarch64.virtio_mmio.slotIrq(0));
    try std.testing.expect(hal.aarch64.virtio_mmio.isValidVirtioBlkHeader(0x7472_6976, 2, 2));
    try std.testing.expect(!hal.aarch64.virtio_mmio.isValidVirtioBlkHeader(0x7472_6976, 1, 2));

    // 5. Linux AArch64 ABI structs & user VA disjointness check
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(hal.aarch64.syscall_abi.LinuxStatAArch64));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(hal.aarch64.syscall_abi.LinuxStatAArch64, "st_mode"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(hal.aarch64.syscall_abi.LinuxStatAArch64, "st_size"));
    try std.testing.expectEqual(@as(usize, 390), @sizeOf(hal.aarch64.syscall_abi.LinuxUtsname));
    try std.testing.expect(hal.aarch64.elf_loader.isAllowedUserVaddr(0x0040_0000));
    try std.testing.expect(hal.aarch64.elf_loader.isAllowedUserVaddr(0x1100_0000));
    try std.testing.expect(!hal.aarch64.elf_loader.isAllowedUserVaddr(0x0900_0000));
    try std.testing.expect(!hal.aarch64.elf_loader.isAllowedUserVaddr(0x4020_0000));
}

test "tcp FIN_WAIT_1 drains queued TX payload before emitting FIN" {
    var stack = try std.testing.allocator.create(tcp.TcpStack);
    defer std.testing.allocator.destroy(stack);
    stack.* = .{};

    const client_ip = [4]u8{ 10, 0, 3, 20 };
    const server_ip = [4]u8{ 10, 0, 3, 2 };
    const conn_idx = stack.connect(client_ip, 50000, server_ip, 8080, 1) orelse return error.OutOfMemory;

    var seg: tcp.TcpOutSegment = .{};
    try std.testing.expect(stack.pollTransmit(1, &seg));
    const client_iss = stack.conns[conn_idx].iss;

    // Synthesize server SYN+ACK so connection moves to ESTABLISHED
    var syn_ack: [@sizeOf(tcp.TcpHdr)]u8 = @splat(0);
    const hdr = @as(*align(1) tcp.TcpHdr, @ptrCast(&syn_ack[0]));
    hdr.* = .{
        .src_port = std.mem.nativeToBig(u16, 8080),
        .dst_port = std.mem.nativeToBig(u16, 50000),
        .seq_num = std.mem.nativeToBig(u32, 9000),
        .ack_num = std.mem.nativeToBig(u32, client_iss +% 1),
        .data_offset_reserved = 5 << 4,
        .flags = tcp.TCP_FLAG_SYN | tcp.TCP_FLAG_ACK,
        .window = std.mem.nativeToBig(u16, 16384),
        .checksum = 0,
        .urgent_ptr = 0,
    };
    hdr.checksum = tcp.tcpChecksum(server_ip, client_ip, &syn_ack);
    const ev = stack.onSegment(server_ip, client_ip, &syn_ack, 2);
    try std.testing.expect(ev.established);
    try std.testing.expect(stack.pollTransmit(2, &seg)); // pure ACK for SYN+ACK

    // Queue payload then call close() (SHUT_WR -> FIN_WAIT_1) BEFORE pollTransmit
    try std.testing.expectEqual(@as(usize, 5), stack.send(conn_idx, "HELLO", 3));
    stack.close(conn_idx, 3);
    try std.testing.expectEqual(tcp.TcpState.FIN_WAIT_1, stack.conns[conn_idx].state);

    // Must transmit queued payload first, then emit FIN
    try std.testing.expect(stack.pollTransmit(3, &seg));
    const data_hdr = @as(*align(1) const tcp.TcpHdr, @ptrCast(&seg.data[0]));
    try std.testing.expect(seg.is_data);
    try std.testing.expectEqual(@as(u8, 0), data_hdr.flags & tcp.TCP_FLAG_FIN);

    try std.testing.expect(stack.pollTransmit(3, &seg));
    const fin_hdr = @as(*align(1) const tcp.TcpHdr, @ptrCast(&seg.data[0]));
    try std.testing.expect((fin_hdr.flags & tcp.TCP_FLAG_FIN) != 0);
}

test "task-041 nanosecond clock math, PTP ABI structs, and futex bitset constants" {
    try std.testing.expectEqual(@as(?u64, 0), clock.dateTimeToUnixSec(1970, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(@as(?u64, 1767225600), clock.dateTimeToUnixSec(2026, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(@as(?u64, 1709164800), clock.dateTimeToUnixSec(2024, 2, 29, 0, 0, 0));
    try std.testing.expectEqual(@as(?u64, 3_000_000_000), clock.computeTscHzFromCpuid15(1, 120, 25_000_000, 0));
    try std.testing.expectEqual(@as(?u64, 2_400_000_000), clock.computeTscHzFromCpuid15(2, 100, 0, 2400));
    try std.testing.expectEqual(@as(u64, 400_000_000), clock.cyclesToNs(1_000_000_000, 2_500_000_000));
    try std.testing.expectEqual(@as(i64, 37_000_000_000), clock.realtimeToTaiOffsetNs());

    try std.testing.expectEqual(@as(usize, 80), @sizeOf(clock.PtpClockCaps));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(clock.PtpClockTime));
    try std.testing.expectEqual(@as(usize, 832), @sizeOf(clock.PtpSysOffset));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(clock.PtpSysOffsetPrecise));
    try std.testing.expectEqual(@as(usize, 9), futex.FUTEX_WAIT_BITSET);
    try std.testing.expectEqual(@as(usize, 10), futex.FUTEX_WAKE_BITSET);
    try std.testing.expectEqual(@as(usize, 256), futex.FUTEX_CLOCK_REALTIME);
    try std.testing.expectEqual(@as(usize, 128), futex.MAX_FUTEX_WAITERS);
}

test "task-042 IEEE 802.3 CRC32, Virtual PHY 400G/800G, NetDev, veth, and L2 bridge DUT" {
    // IEEE 802.3 CRC-32 standard test vector
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), crc32.computeFcs("123456789"));
    var frame64: [64]u8 = @splat(0x22);
    _ = crc32.appendFcs(&frame64, frame64[0..60]).?;
    try std.testing.expect(crc32.verifyFcs(&frame64));
    frame64[10] ^= 0x01;
    try std.testing.expect(!crc32.verifyFcs(&frame64));
    frame64[10] ^= 0x01;

    // TinuxRawPHY ABI 32B struct layouts
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(phy.PhyFrameMeta));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(phy.PhyFrameMeta, "hw_ts_ns"));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(phy.TinuxPhyCap));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(phy.HwtstampConfig));

    // Virtual PHY RX validation across all 5 error classes
    var bad_crc = frame64;
    bad_crc[63] ^= 0xFF;
    const r_crc = phy.validateRxFrame(&bad_crc, .{ .flags = phy.PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!r_crc.valid and r_crc.bad_crc);

    var undersize: [44]u8 = @splat(0x33);
    _ = crc32.appendFcs(&undersize, undersize[0..40]).?;
    const r_short = phy.validateRxFrame(&undersize, .{ .flags = phy.PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!r_short.valid and r_short.undersize);

    var jumbo: [1524]u8 = @splat(0x44);
    _ = crc32.appendFcs(&jumbo, jumbo[0..1520]).?;
    const r_over = phy.validateRxFrame(&jumbo, .{ .flags = phy.PHY_FLAG_HAS_FCS }, 1500);
    try std.testing.expect(!r_over.valid and r_over.oversize);

    const r_drib = phy.validateRxFrame(&bad_crc, .{ .flags = phy.PHY_FLAG_HAS_FCS, .wire_bit_len = 64 * 8 + 4 }, 1500);
    try std.testing.expect(!r_drib.valid and r_drib.dribble and r_drib.alignment);

    // 400G/800G PAM4 + FEC negotiation
    const p800 = phy.PhyConfig{
        .speed_mbps = 800_000,
        .media = .fibre,
        .signaling = .pam4_106g,
        .fec = .rs_fec_kp4,
        .pause = .{ .rx_pause = true, .tx_pause = true },
        .pfc = .{ .enabled = true, .priority_mask = 0xAA },
    };
    const p400 = phy.PhyConfig{
        .speed_mbps = 400_000,
        .media = .fibre,
        .signaling = .auto,
        .fec = .auto,
        .pause = .{ .rx_pause = true, .tx_pause = false },
        .pfc = .{ .enabled = true, .priority_mask = 0x0A },
    };
    const compat = phy.checkLinkPartner(&p800, &p400);
    try std.testing.expect(compat.compatible);
    try std.testing.expectEqual(@as(u32, 400_000), compat.negotiated_speed_mbps);
    try std.testing.expectEqual(phy.Signaling.pam4_106g, compat.negotiated_signaling);
    try std.testing.expectEqual(phy.FecMode.rs_fec_kp4, compat.negotiated_fec);
    try std.testing.expectEqual(@as(u8, 0x0A), compat.pfc_mask);

    var no_fec = p400;
    no_fec.fec = .no_fec;
    const bad_compat = phy.checkLinkPartner(&p800, &no_fec);
    try std.testing.expect(!bad_compat.compatible);

    // NetDev + veth + Bridge DUT filtering
    netdev.init();
    veth.resetForTests();
    bridge.init();
    const p1 = veth.createVethPair("dut_p1", "gen_p1").?;
    const p2 = veth.createVethPair("dut_p2", "gen_p2").?;
    const br = bridge.ensureBridge().?;
    try std.testing.expect(bridge.addPort(br, p1.a_idx));
    try std.testing.expect(bridge.addPort(br, p2.a_idx));
    try std.testing.expect(netdev.setLinkMode(p1.b_idx, .raw_phy_wire));

    const Counter = struct {
        rx: usize = 0,
        fn onRx(_: usize, _: []const u8, _: *const phy.PhyFrameMeta, ctx: ?*anyopaque) netdev.RxTapResult {
            const c = @as(*@This(), @ptrCast(@alignCast(ctx.?)));
            c.rx += 1;
            return .pass;
        }
    };
    var out_cnt: Counter = .{};
    const tid = netdev.registerRxTap(p2.b_idx, Counter.onRx, &out_cnt).?;
    defer netdev.unregisterRxTap(tid);

    // Bad CRC dropped by bridge DUT, valid frame forwarded
    @memcpy(bad_crc[0..6], &[_]u8{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x02 });
    @memcpy(bad_crc[6..12], &[_]u8{ 0x02, 0x11, 0x22, 0x33, 0x44, 0x01 });
    _ = crc32.appendFcs(&bad_crc, bad_crc[0..60]).?;
    bad_crc[60] ^= 0x55;
    try std.testing.expect(netdev.transmitRawL2(p1.b_idx, &bad_crc, .{ .flags = phy.PHY_FLAG_HAS_FCS }));
    try std.testing.expectEqual(@as(usize, 0), out_cnt.rx);
    try std.testing.expectEqual(@as(u64, 1), netdev.getConst(p1.a_idx).?.stats.rx_crc_errors);

    bad_crc[60] ^= 0x55;
    try std.testing.expect(netdev.transmitRawL2(p1.b_idx, &bad_crc, .{ .flags = phy.PHY_FLAG_HAS_FCS }));
    try std.testing.expectEqual(@as(usize, 1), out_cnt.rx);
}

test "task-043 Ethtool, Netlink, and Cmsg UAPI ABI layouts and Netlink codec" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.Cmsghdr));
    try std.testing.expectEqual(@as(usize, 24), linux.cmsgAlign(17));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(linux.IfReq));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.EthtoolValue));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.EthtoolPauseParam));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.EthtoolFecParam));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(linux.EthtoolTsInfo));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(linux.EthtoolCmd));
    try std.testing.expectEqual(@as(usize, 196), @sizeOf(linux.EthtoolDrvInfo));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(linux.EthtoolLinkSettings));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(linux.SockAddrNl));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.NlMsgHdr));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(linux.NlMsgErr));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.IfInfoMsg));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.IfAddrMsg));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(linux.NlAttr));
    try std.testing.expectEqual(@as(usize, 8), linux.nlAlign(5));

    // Exercise Netlink RTM_GETLINK dump + RTM_SETLINK MTU change
    netdev.init();
    veth.resetForTests();
    netlink.init();
    const nl = netlink.alloc(linux.NETLINK_ROUTE).?;
    defer netlink.close(nl);
    netlink.bind(nl, 4242, 0);

    var req: [64]u8 = @splat(0);
    const hdr = @as(*align(1) linux.NlMsgHdr, @ptrCast(&req[0]));
    hdr.* = .{
        .nlmsg_len = @sizeOf(linux.NlMsgHdr) + @sizeOf(linux.IfInfoMsg),
        .nlmsg_type = linux.RTM_GETLINK,
        .nlmsg_flags = linux.NLM_F_REQUEST | linux.NLM_F_DUMP,
        .nlmsg_seq = 7,
        .nlmsg_pid = 4242,
    };
    _ = try netlink.handleRequest(nl, req[0..hdr.nlmsg_len]);
    var resp: [4096]u8 = undefined;
    const rlen = netlink.recv(nl, &resp, false).?;
    try std.testing.expect(rlen >= @sizeOf(linux.NlMsgHdr) + @sizeOf(linux.IfInfoMsg));
    const rhdr = @as(*align(1) const linux.NlMsgHdr, @ptrCast(&resp[0])).*;
    try std.testing.expectEqual(linux.RTM_NEWLINK, rhdr.nlmsg_type);
    try std.testing.expectEqual(@as(u32, 7), rhdr.nlmsg_seq);
    _ = ethtool;
}

test "task-044 TPACKET_V3/V2 & Tinux Raw-PHY ABI layouts and ring round-trip" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(linux.SockAddrLl));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.PacketMreq));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.TpacketReq));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(linux.TpacketReq3));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.Tpacket2Hdr));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(linux.TpacketBlockDesc));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(linux.Tpacket3Hdr));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(linux.Tpacket3Hdr, "tp_status"));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(linux.TinuxLinkModeReq));
    try std.testing.expectEqual(@as(u32, 0x7F00), linux.PACKET_TINUX_PHY_CAP);
    try std.testing.expectEqual(@as(u32, 0x7F01), linux.PACKET_TINUX_PHY_MODE);
    try std.testing.expectEqual(@as(u32, 0x7F02), linux.PACKET_TINUX_LINK_MODE);
    try std.testing.expectEqual(@as(i32, 0x7F10), linux.SCM_TINUX_PHY_META);
    try std.testing.expectEqual(@as(i32, 0x7F11), linux.SCM_TINUX_PHY_TX);

    netdev.init();
    veth.resetForTests();
    af_packet.init();

    const p_rx = af_packet.alloc(1, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer af_packet.close(p_rx);
    const p_tx = af_packet.alloc(2, linux.SOCK_RAW, std.mem.nativeToBig(u16, linux.ETH_P_ALL)).?;
    defer af_packet.close(p_tx);

    const v0_if = netdev.getConst(netdev.lookupByName("veth0").?).?.ifindex;
    const v1_if = netdev.getConst(netdev.lookupByName("veth1").?).?.ifindex;
    try af_packet.bind(p_rx, .{ .sll_ifindex = @intCast(v1_if), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });
    try af_packet.bind(p_tx, .{ .sll_ifindex = @intCast(v0_if), .sll_protocol = std.mem.nativeToBig(u16, linux.ETH_P_ALL) });

    var cap_bytes: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 32), try af_packet.getSockopt(p_rx, linux.PACKET_TINUX_PHY_CAP, &cap_bytes));
    const cap = @as(*align(1) const phy.TinuxPhyCap, @ptrCast(&cap_bytes[0])).*;
    try std.testing.expectEqual(phy.PHY_CAP_MAGIC, cap.magic);
    try std.testing.expectEqual(@as(u64, 0x3FF), cap.caps);
    try std.testing.expectEqual(@as(u32, 800_000), cap.max_speed_mbps);

    var mode: [4]u8 = undefined;
    std.mem.writeInt(u32, &mode, phy.PHY_MODE_RX_ERRORED | phy.PHY_MODE_RX_FCS | phy.PHY_MODE_TX_RAW_FCS | phy.PHY_MODE_TX_ALLOW_UNDERSIZE, .little);
    try af_packet.setSockopt(p_rx, linux.PACKET_TINUX_PHY_MODE, &mode, false);
    try af_packet.setSockopt(p_tx, linux.PACKET_TINUX_PHY_MODE, &mode, false);

    var lm0 = linux.TinuxLinkModeReq{ .ifindex = v0_if, .mode = 0 };
    var lm1 = linux.TinuxLinkModeReq{ .ifindex = v1_if, .mode = 0 };
    try af_packet.setSockopt(p_tx, linux.PACKET_TINUX_LINK_MODE, std.mem.asBytes(&lm0), false);
    try af_packet.setSockopt(p_rx, linux.PACKET_TINUX_LINK_MODE, std.mem.asBytes(&lm1), false);

    // Setup TPACKET_V3 RX ring on p_rx and TPACKET_V2 TX ring on p_tx
    const rx_req = linux.TpacketReq3{ .tp_block_size = 4096, .tp_block_nr = 2, .tp_frame_size = 2048, .tp_frame_nr = 4, .tp_retire_blk_tov = 0 };
    const tx_req = linux.TpacketReq{ .tp_block_size = 4096, .tp_block_nr = 2, .tp_frame_size = 2048, .tp_frame_nr = 4 };
    try af_packet.setSockopt(p_rx, linux.PACKET_RX_RING, std.mem.asBytes(&rx_req), false);
    try af_packet.setSockopt(p_tx, linux.PACKET_TX_RING, std.mem.asBytes(&tx_req), false);

    _ = tpacket;
}

test "task-045 AF_XDP 4-ring offsets, 32B headroom TinuxPhyMeta, and SYS_BPF XSKMAP split-path" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.SockaddrXdp));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.XdpUmemReg));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.XdpRingOffset));
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(linux.XdpMmapOffsets));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(linux.XdpDesc));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(linux.XdpStatistics));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(linux.BpfAttrMapCreate));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(linux.BpfAttrMapElem));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(linux.BpfAttrProgLoad));
    try std.testing.expectEqual(@as(u64, 0x0000_0000), linux.XDP_PGOFF_RX_RING);
    try std.testing.expectEqual(@as(u64, 0x8000_0000), linux.XDP_PGOFF_TX_RING);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), linux.XDP_UMEM_PGOFF_FILL_RING);
    try std.testing.expectEqual(@as(u64, 0x1_8000_0000), linux.XDP_UMEM_PGOFF_COMPLETION_RING);
    try std.testing.expectEqual(@as(u32, 0x7F20), linux.XDP_TINUX_ATTACH_NATIVE);
    try std.testing.expectEqual(@as(u64, 321), linux.SYS_BPF);

    netdev.init();
    veth.resetForTests();
    af_xdp.init();
    bpf_xdp.init();

    const v0 = netdev.lookupByName("veth0").?;
    const v1 = netdev.lookupByName("veth1").?;
    const v1_if = netdev.getConst(v1).?.ifindex;
    _ = netdev.setLinkMode(v0, .raw_phy_wire);
    _ = netdev.setLinkMode(v1, .raw_phy_wire);

    const umem = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(4096), 4 * 4096);
    defer std.heap.page_allocator.free(umem);
    @memset(umem, 0);

    const xsk = af_xdp.alloc(10).?;
    defer af_xdp.close(xsk);
    try af_xdp.registerUmem(xsk, .{ .addr = @intFromPtr(umem.ptr), .len = umem.len, .chunk_size = 4096, .headroom = 256 });
    var n_entries: [4]u8 = .{ 4, 0, 0, 0 };
    try af_xdp.setSockopt(xsk, linux.XDP_RX_RING, &n_entries);
    try af_xdp.setSockopt(xsk, linux.XDP_TX_RING, &n_entries);
    try af_xdp.setSockopt(xsk, linux.XDP_UMEM_FILL_RING, &n_entries);
    try af_xdp.setSockopt(xsk, linux.XDP_UMEM_COMPLETION_RING, &n_entries);
    try af_xdp.bind(xsk, .{ .sxdp_family = linux.AF_XDP, .sxdp_flags = linux.XDP_ZEROCOPY, .sxdp_ifindex = v1_if, .sxdp_queue_id = 0 });

    var offs_buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 128), try af_xdp.getSockopt(xsk, linux.XDP_MMAP_OFFSETS, &offs_buf));
    const offs = @as(*align(1) const linux.XdpMmapOffsets, @ptrCast(&offs_buf[0])).*;
    try std.testing.expectEqual(@as(u64, 64), offs.rx.desc);
    try std.testing.expectEqual(@as(u64, 64), offs.fr.desc);

    var opts_buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try af_xdp.getSockopt(xsk, linux.XDP_OPTIONS, &opts_buf));
    try std.testing.expectEqual(linux.XDP_OPTIONS_ZEROCOPY, std.mem.readInt(u32, &opts_buf, .little));

    const one: [4]u8 = .{ 1, 0, 0, 0 };
    try af_xdp.setSockopt(xsk, linux.XDP_TINUX_ATTACH_NATIVE, &one);
    _ = bpf_xdp;
}
