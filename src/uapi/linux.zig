// Canonical Linux x86_64 UAPI syscall numbers, constants, and extern structs.
const std = @import("std");
const SyscallFrame = @import("../arch/hal.zig").syscall.SyscallFrame;

pub const SyscallOutcome = union(enum) {
    ret: isize,
    block: void,
    switch_frame: *SyscallFrame,
};

pub const SYS_READ: u64 = 0;
pub const SYS_WRITE: u64 = 1;
pub const SYS_OPEN: u64 = 2;
pub const SYS_CLOSE: u64 = 3;
pub const SYS_STAT: u64 = 4;
pub const SYS_FSTAT: u64 = 5;
pub const SYS_LSTAT: u64 = 6;
pub const SYS_POLL: u64 = 7;
pub const SYS_LSEEK: u64 = 8;
pub const SYS_MMAP: u64 = 9;
pub const SYS_MPROTECT: u64 = 10;
pub const SYS_MUNMAP: u64 = 11;
pub const SYS_BRK: u64 = 12;
pub const SYS_RT_SIGACTION: u64 = 13;
pub const SYS_RT_SIGPROCMASK: u64 = 14;
pub const SYS_RT_SIGRETURN: u64 = 15;
pub const SYS_IOCTL: u64 = 16;
pub const SYS_PREAD64: u64 = 17;
pub const SYS_PWRITE64: u64 = 18;
pub const SYS_READV: u64 = 19;
pub const SYS_WRITEV: u64 = 20;
pub const SYS_ACCESS: u64 = 21;
pub const SYS_PIPE: u64 = 22;
pub const SYS_SELECT: u64 = 23;
pub const SYS_SCHED_YIELD: u64 = 24;
pub const SYS_MADVISE: u64 = 28;
pub const SYS_DUP: u64 = 32;
pub const SYS_DUP2: u64 = 33;
pub const SYS_PAUSE: u64 = 34;
pub const SYS_NANOSLEEP: u64 = 35;
pub const SYS_ALARM: u64 = 37;
pub const SYS_SETITIMER: u64 = 38;
pub const SYS_GETPID: u64 = 39;
pub const SYS_SOCKET: u64 = 41;
pub const SYS_CONNECT: u64 = 42;
pub const SYS_ACCEPT: u64 = 43;
pub const SYS_SENDTO: u64 = 44;
pub const SYS_RECVFROM: u64 = 45;
pub const SYS_SENDMSG: u64 = 46;
pub const SYS_RECVMSG: u64 = 47;
pub const SYS_SHUTDOWN: u64 = 48;
pub const SYS_BIND: u64 = 49;
pub const SYS_LISTEN: u64 = 50;
pub const SYS_GETSOCKNAME: u64 = 51;
pub const SYS_GETPEERNAME: u64 = 52;
pub const SYS_SOCKETPAIR: u64 = 53;
pub const SYS_SETSOCKOPT: u64 = 54;
pub const SYS_GETSOCKOPT: u64 = 55;
pub const SYS_CLONE: u64 = 56;
pub const SYS_FORK: u64 = 57;
pub const SYS_VFORK: u64 = 58;
pub const SYS_EXECVE: u64 = 59;
pub const SYS_EXIT: u64 = 60;
pub const SYS_WAIT4: u64 = 61;
pub const SYS_KILL: u64 = 62;
pub const SYS_UNAME: u64 = 63;
pub const SYS_FCNTL: u64 = 72;
pub const SYS_FSYNC: u64 = 74;
pub const SYS_FDATASYNC: u64 = 75;
pub const SYS_TRUNCATE: u64 = 76;
pub const SYS_FTRUNCATE: u64 = 77;
pub const SYS_GETCWD: u64 = 79;
pub const SYS_CHDIR: u64 = 80;
pub const SYS_FCHDIR: u64 = 81;
pub const SYS_RENAME: u64 = 82;
pub const SYS_MKDIR: u64 = 83;
pub const SYS_RMDIR: u64 = 84;
pub const SYS_CREAT: u64 = 85;
pub const SYS_UNLINK: u64 = 87;
pub const SYS_SYMLINK: u64 = 88;
pub const SYS_READLINK: u64 = 89;
pub const SYS_CHMOD: u64 = 90;
pub const SYS_FCHMOD: u64 = 91;
pub const SYS_CHOWN: u64 = 92;
pub const SYS_FCHOWN: u64 = 93;
pub const SYS_LCHOWN: u64 = 94;
pub const SYS_UMASK: u64 = 95;
pub const SYS_GETTIMEOFDAY: u64 = 96;
pub const SYS_SYSINFO: u64 = 99;
pub const SYS_GETUID: u64 = 102;
pub const SYS_GETGID: u64 = 104;
pub const SYS_GETEUID: u64 = 107;
pub const SYS_GETEGID: u64 = 108;
pub const SYS_SETPGID: u64 = 109;
pub const SYS_GETPPID: u64 = 110;
pub const SYS_GETPGRP: u64 = 111;
pub const SYS_SETSID: u64 = 112;
pub const SYS_GETPGID: u64 = 121;
pub const SYS_GETSID: u64 = 124;
pub const SYS_CAPGET: u64 = 125;
pub const SYS_CAPSET: u64 = 126;
pub const SYS_SIGALTSTACK: u64 = 131;
pub const SYS_STATFS: u64 = 137;
pub const SYS_FSTATFS: u64 = 138;
pub const SYS_PRCTL: u64 = 157;
pub const SYS_ARCH_PRCTL: u64 = 158;
pub const SYS_CHROOT: u64 = 161;
pub const SYS_SYNC: u64 = 162;
pub const SYS_MOUNT: u64 = 165;
pub const SYS_UMOUNT2: u64 = 166;
pub const SYS_SETHOSTNAME: u64 = 170;
pub const SYS_SETDOMAINNAME: u64 = 171;
pub const SYS_GETTID: u64 = 186;
pub const SYS_TKILL: u64 = 200;
pub const SYS_FUTEX: u64 = 202;
pub const SYS_SCHED_SETAFFINITY: u64 = 203;
pub const SYS_SCHED_GETAFFINITY: u64 = 204;
pub const SYS_EPOLL_CREATE: u64 = 213;
pub const SYS_GETDENTS64: u64 = 217;
pub const SYS_SET_TID_ADDRESS: u64 = 218;
pub const SYS_CLOCK_GETTIME: u64 = 228;
pub const SYS_CLOCK_GETRES: u64 = 229;
pub const SYS_CLOCK_NANOSLEEP: u64 = 230;
pub const SYS_EXIT_GROUP: u64 = 231;
pub const SYS_EPOLL_WAIT: u64 = 232;
pub const SYS_EPOLL_CTL: u64 = 233;
pub const SYS_TGKILL: u64 = 234;
pub const SYS_OPENAT: u64 = 257;
pub const SYS_MKDIRAT: u64 = 258;
pub const SYS_FCHOWNAT: u64 = 260;
pub const SYS_NEWFSTATAT: u64 = 262;
pub const SYS_UNLINKAT: u64 = 263;
pub const SYS_RENAMEAT: u64 = 264;
pub const SYS_SYMLINKAT: u64 = 266;
pub const SYS_READLINKAT: u64 = 267;
pub const SYS_FCHMODAT: u64 = 268;
pub const SYS_FACCESSAT: u64 = 269;
pub const SYS_PSELECT6: u64 = 270;
pub const SYS_PPOLL: u64 = 271;
pub const SYS_UNSHARE: u64 = 272;
pub const SYS_SET_ROBUST_LIST: u64 = 273;
pub const SYS_UTIMENSAT: u64 = 280;
pub const SYS_EPOLL_PWAIT: u64 = 281;
pub const SYS_SIGNALFD: u64 = 282;
pub const SYS_TIMERFD_CREATE: u64 = 283;
pub const SYS_EVENTFD: u64 = 284;
pub const SYS_TIMERFD_SETTIME: u64 = 286;
pub const SYS_TIMERFD_GETTIME: u64 = 287;
pub const SYS_ACCEPT4: u64 = 288;
pub const SYS_SIGNALFD4: u64 = 289;
pub const SYS_EVENTFD2: u64 = 290;
pub const SYS_EPOLL_CREATE1: u64 = 291;
pub const SYS_DUP3: u64 = 292;
pub const SYS_PIPE2: u64 = 293;
pub const SYS_PRLIMIT64: u64 = 302;
pub const SYS_GETCPU: u64 = 309;
pub const SYS_RENAMEAT2: u64 = 316;
pub const SYS_SECCOMP: u64 = 317;
pub const SYS_GETRANDOM: u64 = 318;
pub const SYS_BPF: u64 = 321;
pub const SYS_STATX: u64 = 332;
pub const SYS_IO_URING_SETUP: u64 = 425;
pub const SYS_IO_URING_ENTER: u64 = 426;
pub const SYS_IO_URING_REGISTER: u64 = 427;
pub const SYS_FACCESSAT2: u64 = 439;

pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

pub const AT_EMPTY_PATH: u32 = 0x1000;
pub const AT_SYMLINK_NOFOLLOW: u32 = 0x100;
pub const RENAME_NOREPLACE: u32 = 1;

pub const ARCH_SET_FS: usize = 0x1002;
pub const ARCH_GET_FS: usize = 0x1003;

pub const CLONE_NEWNS: usize = 0x0002_0000;
pub const CLONE_NEWUTS: usize = 0x0400_0000;
pub const CLONE_NEWPID: usize = 0x2000_0000;

pub const MS_RDONLY: usize = 0x1;
pub const MS_BIND: usize = 0x1000;

pub const PR_GET_SECCOMP: usize = 21;
pub const PR_SET_SECCOMP: usize = 22;
pub const PR_CAPBSET_READ: usize = 23;
pub const PR_CAPBSET_DROP: usize = 24;
pub const PR_SET_NO_NEW_PRIVS: usize = 38;
pub const PR_GET_NO_NEW_PRIVS: usize = 39;

pub const LINUX_CAPABILITY_VERSION_3: u32 = 0x20080522;
pub const SECCOMP_SET_MODE_STRICT: usize = 0;
pub const SECCOMP_SET_MODE_FILTER: usize = 1;
pub const SECCOMP_MODE_DISABLED: u8 = 0;
pub const SECCOMP_MODE_STRICT: u8 = 1;
pub const SECCOMP_MODE_FILTER: u8 = 2;
pub const TINUX_POLICY_MAGIC: u32 = 0x5450_4F4C;

pub const IORING_OFF_SQ_RING: u64 = 0;
pub const IORING_OFF_CQ_RING: u64 = 0x0800_0000;
pub const IORING_OFF_SQES: u64 = 0x1000_0000;

pub const IORING_FEAT_SINGLE_MMAP: u32 = 1 << 0;
pub const IORING_FEAT_NODROP: u32 = 1 << 1;
pub const IORING_FEAT_RW_CUR_POS: u32 = 1 << 3;

pub const IORING_ENTER_GETEVENTS: u32 = 1 << 0;

pub const IORING_REGISTER_BUFFERS: u32 = 0;
pub const IORING_UNREGISTER_BUFFERS: u32 = 1;
pub const IORING_REGISTER_FILES: u32 = 2;
pub const IORING_UNREGISTER_FILES: u32 = 3;

pub const IOSQE_FIXED_FILE: u8 = 1 << 0;
pub const IOSQE_IO_LINK: u8 = 1 << 2;

pub const IORING_OP_NOP: u8 = 0;
pub const IORING_OP_READV: u8 = 1;
pub const IORING_OP_WRITEV: u8 = 2;
pub const IORING_OP_FSYNC: u8 = 3;
pub const IORING_OP_READ_FIXED: u8 = 4;
pub const IORING_OP_WRITE_FIXED: u8 = 5;
pub const IORING_OP_POLL_ADD: u8 = 6;
pub const IORING_OP_READ: u8 = 22;
pub const IORING_OP_WRITE: u8 = 23;

pub const PROT_NONE: usize = 0x0;
pub const PROT_READ: usize = 0x1;
pub const PROT_WRITE: usize = 0x2;
pub const PROT_EXEC: usize = 0x4;

pub const MAP_SHARED: usize = 0x01;
pub const MAP_PRIVATE: usize = 0x02;
pub const MAP_FIXED: usize = 0x10;
pub const MAP_ANONYMOUS: usize = 0x20;

pub const EFD_SEMAPHORE: u32 = 0x1;
pub const EFD_NONBLOCK: u32 = 0x800;
pub const EFD_CLOEXEC: u32 = 0x80000;

pub const TFD_NONBLOCK: u32 = 0x800;
pub const TFD_CLOEXEC: u32 = 0x80000;
pub const TFD_TIMER_ABSTIME: u32 = 0x1;
pub const TFD_TIMER_CANCEL_ON_SET: u32 = 0x2;

pub const SFD_NONBLOCK: u32 = 0x800;
pub const SFD_CLOEXEC: u32 = 0x80000;

pub const TIOCGPTN: usize = 0x80045430;
pub const TIOCSPTLCK: usize = 0x40045431;
pub const TIOCGPTLCK: usize = 0x80045439;
pub const FIONREAD: usize = 0x541B;

pub const OPOST: u32 = 0o000001;
pub const ONLCR: u32 = 0o000004;

pub const GRND_NONBLOCK: usize = 0x0001;
pub const GRND_RANDOM: usize = 0x0002;
pub const GRND_INSECURE: usize = 0x0004;

pub const MADV_NORMAL: usize = 0;
pub const MADV_RANDOM: usize = 1;
pub const MADV_SEQUENTIAL: usize = 2;
pub const MADV_WILLNEED: usize = 3;
pub const MADV_DONTNEED: usize = 4;
pub const MADV_FREE: usize = 8;

pub const RLIMIT_CPU: usize = 0;
pub const RLIMIT_FSIZE: usize = 1;
pub const RLIMIT_DATA: usize = 2;
pub const RLIMIT_STACK: usize = 3;
pub const RLIMIT_CORE: usize = 4;
pub const RLIMIT_RSS: usize = 5;
pub const RLIMIT_NPROC: usize = 6;
pub const RLIMIT_NOFILE: usize = 7;
pub const RLIMIT_MEMLOCK: usize = 8;
pub const RLIMIT_AS: usize = 9;
pub const RLIMIT_LOCKS: usize = 10;
pub const RLIMIT_SIGPENDING: usize = 11;
pub const RLIMIT_MSGQUEUE: usize = 12;
pub const RLIMIT_NICE: usize = 13;
pub const RLIMIT_RTPRIO: usize = 14;
pub const RLIMIT_RTTIME: usize = 15;
pub const RLIM64_INFINITY: u64 = ~@as(u64, 0);

pub const SS_ONSTACK: i32 = 1;
pub const SS_DISABLE: i32 = 2;

pub const STATX_BASIC_STATS: u32 = 0x07ff;
pub const TMPFS_MAGIC: i64 = 0x0102_1994;
pub const EXT2_SUPER_MAGIC: i64 = 0xEF53;

pub const CLOCK_REALTIME: i32 = 0;
pub const CLOCK_MONOTONIC: i32 = 1;
pub const CLOCK_BOOTTIME: i32 = 7;

pub const POLLIN: i16 = 0x0001;
pub const POLLPRI: i16 = 0x0002;
pub const POLLOUT: i16 = 0x0004;
pub const POLLERR: i16 = 0x0008;
pub const POLLHUP: i16 = 0x0010;
pub const POLLNVAL: i16 = 0x0020;
pub const POLLRDHUP: i16 = 0x2000;

pub const EPOLLIN: u32 = 0x0001;
pub const EPOLLPRI: u32 = 0x0002;
pub const EPOLLOUT: u32 = 0x0004;
pub const EPOLLERR: u32 = 0x0008;
pub const EPOLLHUP: u32 = 0x0010;
pub const EPOLLRDHUP: u32 = 0x2000;
pub const EPOLLONESHOT: u32 = 0x4000_0000;
pub const EPOLLET: u32 = 0x8000_0000;

pub const LinuxUtsname = extern struct {
    sysname: [65]u8 = @splat(0),
    nodename: [65]u8 = @splat(0),
    release: [65]u8 = @splat(0),
    version: [65]u8 = @splat(0),
    machine: [65]u8 = @splat(0),
    domainname: [65]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxUtsname) == 390);
        std.debug.assert(@offsetOf(LinuxUtsname, "domainname") == 325);
    }
};

pub const LinuxTimespec = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_nsec: i64 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxTimespec) == 16);
        std.debug.assert(@offsetOf(LinuxTimespec, "tv_nsec") == 8);
    }
};

pub const LinuxTimeval = extern struct {
    tv_sec: i64 align(1) = 0,
    tv_usec: i64 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxTimeval) == 16);
        std.debug.assert(@offsetOf(LinuxTimeval, "tv_usec") == 8);
    }
};

pub const LinuxPollFd = extern struct {
    fd: i32,
    events: i16,
    revents: i16 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxPollFd) == 8);
        std.debug.assert(@offsetOf(LinuxPollFd, "events") == 4);
        std.debug.assert(@offsetOf(LinuxPollFd, "revents") == 6);
    }
};

pub const LinuxStat = extern struct {
    st_dev: u64 = 1,
    st_ino: u64 = 1,
    st_nlink: u64 = 1,
    st_mode: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    __pad0: u32 = 0,
    st_rdev: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i64 = 4096,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [3]i64 = .{ 0, 0, 0 },

    comptime {
        std.debug.assert(@sizeOf(LinuxStat) == 144);
        std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
        std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
    }
};

pub const LinuxIovec = extern struct {
    iov_base: usize,
    iov_len: usize,

    comptime {
        std.debug.assert(@sizeOf(LinuxIovec) == 16);
        std.debug.assert(@offsetOf(LinuxIovec, "iov_len") == 8);
    }
};

pub const LinuxEpollEvent = extern struct {
    events: u32 align(1) = 0,
    data: u64 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxEpollEvent) == 12);
        std.debug.assert(@offsetOf(LinuxEpollEvent, "data") == 4);
    }
};

pub const KernelTermios = extern struct {
    c_iflag: u32 = 0x0500, // ICRNL | IXON
    c_oflag: u32 = 0x0005, // OPOST | ONLCR
    c_cflag: u32 = 0x00BF, // B38400 | CS8 | CREAD | HUPCL
    c_lflag: u32 = 0x8A3B, // ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN
    c_line: u8 = 0,
    c_cc: [19]u8 = .{
        3,   // VINTR (^C)
        28,  // VQUIT (^\)
        127, // VERASE (DEL)
        21,  // VKILL (^U)
        4,   // VEOF (^D)
        0,   // VTIME
        1,   // VMIN
        0, 17, 19, 26, 0, 18, 15, 23, 22, 0, 0, 0,
    },

    comptime {
        std.debug.assert(@sizeOf(KernelTermios) == 36);
        std.debug.assert(@offsetOf(KernelTermios, "c_line") == 16);
        std.debug.assert(@offsetOf(KernelTermios, "c_cc") == 17);
    }
};

pub const Winsize = extern struct {
    ws_row: u16 = 24,
    ws_col: u16 = 80,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(Winsize) == 8);
        std.debug.assert(@offsetOf(Winsize, "ws_col") == 2);
        std.debug.assert(@offsetOf(Winsize, "ws_xpixel") == 4);
        std.debug.assert(@offsetOf(Winsize, "ws_ypixel") == 6);
    }
};

pub const KernelSigAction = extern struct {
    sa_handler: usize align(1) = 0,
    sa_flags: u64 align(1) = 0,
    sa_restorer: usize align(1) = 0,
    sa_mask: u64 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(KernelSigAction) == 32);
        std.debug.assert(@offsetOf(KernelSigAction, "sa_flags") == 8);
        std.debug.assert(@offsetOf(KernelSigAction, "sa_restorer") == 16);
        std.debug.assert(@offsetOf(KernelSigAction, "sa_mask") == 24);
    }
};

pub const SignalFrame = extern struct {
    pretcode: u64 align(1),
    trampoline: [16]u8 align(1),
    saved_sigmask: u64 align(1),
    saved_regs: SyscallFrame align(1),

    comptime {
        std.debug.assert(@sizeOf(SignalFrame) == 160);
        std.debug.assert(@offsetOf(SignalFrame, "trampoline") == 8);
        std.debug.assert(@offsetOf(SignalFrame, "saved_sigmask") == 24);
        std.debug.assert(@offsetOf(SignalFrame, "saved_regs") == 32);
    }
};

pub const LinuxItimerval = extern struct {
    it_interval_sec: i64 align(1) = 0,
    it_interval_usec: i64 align(1) = 0,
    it_value_sec: i64 align(1) = 0,
    it_value_usec: i64 align(1) = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxItimerval) == 32);
        std.debug.assert(@offsetOf(LinuxItimerval, "it_interval_usec") == 8);
        std.debug.assert(@offsetOf(LinuxItimerval, "it_value_sec") == 16);
        std.debug.assert(@offsetOf(LinuxItimerval, "it_value_usec") == 24);
    }
};

pub const SockAddrIn = extern struct {
    sin_family: u16 align(1) = 2, // AF_INET
    sin_port: u16 align(1) = 0, // Big Endian
    sin_addr: u32 align(1) = 0x0100007F, // 127.0.0.1
    sin_zero: [8]u8 align(1) = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrIn) == 16);
        std.debug.assert(@offsetOf(SockAddrIn, "sin_port") == 2);
        std.debug.assert(@offsetOf(SockAddrIn, "sin_addr") == 4);
        std.debug.assert(@offsetOf(SockAddrIn, "sin_zero") == 8);
    }
};

pub const SockAddrUn = extern struct {
    sun_family: u16 align(1) = 1, // AF_UNIX
    sun_path: [108]u8 align(1) = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrUn) == 110);
        std.debug.assert(@offsetOf(SockAddrUn, "sun_path") == 2);
    }
};

pub const LinuxItimerspec = extern struct {
    it_interval: LinuxTimespec = .{},
    it_value: LinuxTimespec = .{},

    comptime {
        std.debug.assert(@sizeOf(LinuxItimerspec) == 32);
        std.debug.assert(@offsetOf(LinuxItimerspec, "it_interval") == 0);
        std.debug.assert(@offsetOf(LinuxItimerspec, "it_value") == 16);
    }
};

pub const SignalfdSiginfo = extern struct {
    ssi_signo: u32 = 0,
    ssi_errno: i32 = 0,
    ssi_code: i32 = 0,
    ssi_pid: u32 = 0,
    ssi_uid: u32 = 0,
    ssi_fd: i32 = 0,
    ssi_tid: u32 = 0,
    ssi_band: u32 = 0,
    ssi_overrun: u32 = 0,
    ssi_trapno: u32 = 0,
    ssi_status: i32 = 0,
    ssi_int: i32 = 0,
    ssi_ptr: u64 align(1) = 0,
    ssi_utime: u64 align(1) = 0,
    ssi_stime: u64 align(1) = 0,
    ssi_addr: u64 align(1) = 0,
    ssi_addr_lsb: u16 align(1) = 0,
    __pad2: u16 = 0,
    ssi_syscall: i32 = 0,
    ssi_call_addr: u64 align(1) = 0,
    ssi_arch: u32 = 0,
    __pad: [28]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SignalfdSiginfo) == 128);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_signo") == 0);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_pid") == 12);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_overrun") == 32);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_ptr") == 48);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_addr") == 72);
        std.debug.assert(@offsetOf(SignalfdSiginfo, "ssi_addr_lsb") == 80);
    }
};

pub const CapUserHeader = extern struct {
    version: u32 = 0,
    pid: i32 = 0,

    comptime {
        std.debug.assert(@sizeOf(CapUserHeader) == 8);
        std.debug.assert(@offsetOf(CapUserHeader, "version") == 0);
        std.debug.assert(@offsetOf(CapUserHeader, "pid") == 4);
    }
};

pub const CapUserData = extern struct {
    effective: u32 = 0,
    permitted: u32 = 0,
    inheritable: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(CapUserData) == 12);
        std.debug.assert(@offsetOf(CapUserData, "effective") == 0);
        std.debug.assert(@offsetOf(CapUserData, "permitted") == 4);
        std.debug.assert(@offsetOf(CapUserData, "inheritable") == 8);
    }
};

pub const PolicyRule = extern struct {
    syscall_nr: u32 = 0,
    action: u16 = 0,
    errno_val: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(PolicyRule) == 8);
        std.debug.assert(@offsetOf(PolicyRule, "syscall_nr") == 0);
        std.debug.assert(@offsetOf(PolicyRule, "action") == 4);
        std.debug.assert(@offsetOf(PolicyRule, "errno_val") == 6);
    }
};

pub const TinuxSyscallPolicy = extern struct {
    magic: u32 = TINUX_POLICY_MAGIC,
    version: u32 = 1,
    default_action: u16 = 0,
    default_errno: u16 = 1,
    rule_count: u32 = 0,
    rules_ptr: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(TinuxSyscallPolicy) == 24);
        std.debug.assert(@offsetOf(TinuxSyscallPolicy, "magic") == 0);
        std.debug.assert(@offsetOf(TinuxSyscallPolicy, "default_action") == 8);
        std.debug.assert(@offsetOf(TinuxSyscallPolicy, "rule_count") == 12);
        std.debug.assert(@offsetOf(TinuxSyscallPolicy, "rules_ptr") == 16);
    }
};

pub const IoSqringOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    flags: u32 = 0,
    dropped: u32 = 0,
    array: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(IoSqringOffsets) == 40);
        std.debug.assert(@offsetOf(IoSqringOffsets, "head") == 0);
        std.debug.assert(@offsetOf(IoSqringOffsets, "tail") == 4);
        std.debug.assert(@offsetOf(IoSqringOffsets, "array") == 24);
        std.debug.assert(@offsetOf(IoSqringOffsets, "user_addr") == 32);
    }
};

pub const IoCqringOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    overflow: u32 = 0,
    cqes: u32 = 0,
    flags: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(IoCqringOffsets) == 40);
        std.debug.assert(@offsetOf(IoCqringOffsets, "head") == 0);
        std.debug.assert(@offsetOf(IoCqringOffsets, "tail") == 4);
        std.debug.assert(@offsetOf(IoCqringOffsets, "overflow") == 16);
        std.debug.assert(@offsetOf(IoCqringOffsets, "cqes") == 20);
        std.debug.assert(@offsetOf(IoCqringOffsets, "flags") == 24);
        std.debug.assert(@offsetOf(IoCqringOffsets, "user_addr") == 32);
    }
};

pub const IoUringParams = extern struct {
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    flags: u32 = 0,
    sq_thread_cpu: u32 = 0,
    sq_thread_idle: u32 = 0,
    features: u32 = 0,
    wq_fd: u32 = 0,
    resv: [3]u32 = @splat(0),
    sq_off: IoSqringOffsets = .{},
    cq_off: IoCqringOffsets = .{},

    comptime {
        std.debug.assert(@sizeOf(IoUringParams) == 120);
        std.debug.assert(@offsetOf(IoUringParams, "sq_entries") == 0);
        std.debug.assert(@offsetOf(IoUringParams, "features") == 20);
        std.debug.assert(@offsetOf(IoUringParams, "sq_off") == 40);
        std.debug.assert(@offsetOf(IoUringParams, "cq_off") == 80);
    }
};

pub const IoUringSqe = extern struct {
    opcode: u8 = 0,
    flags: u8 = 0,
    ioprio: u16 = 0,
    fd: i32 = -1,
    off: u64 = 0,
    addr: u64 = 0,
    len: u32 = 0,
    op_flags: u32 = 0,
    user_data: u64 = 0,
    buf_index: u16 = 0,
    personality: u16 = 0,
    splice_fd_in: i32 = 0,
    addr3: u64 = 0,
    __pad2: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(IoUringSqe) == 64);
        std.debug.assert(@offsetOf(IoUringSqe, "opcode") == 0);
        std.debug.assert(@offsetOf(IoUringSqe, "fd") == 4);
        std.debug.assert(@offsetOf(IoUringSqe, "off") == 8);
        std.debug.assert(@offsetOf(IoUringSqe, "addr") == 16);
        std.debug.assert(@offsetOf(IoUringSqe, "len") == 24);
        std.debug.assert(@offsetOf(IoUringSqe, "op_flags") == 28);
        std.debug.assert(@offsetOf(IoUringSqe, "user_data") == 32);
        std.debug.assert(@offsetOf(IoUringSqe, "buf_index") == 40);
    }
};

pub const IoUringCqe = extern struct {
    user_data: u64 = 0,
    res: i32 = 0,
    flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(IoUringCqe) == 16);
        std.debug.assert(@offsetOf(IoUringCqe, "user_data") == 0);
        std.debug.assert(@offsetOf(IoUringCqe, "res") == 8);
        std.debug.assert(@offsetOf(IoUringCqe, "flags") == 12);
    }
};

pub const LinuxRLimit64 = extern struct {
    rlim_cur: u64 = 0,
    rlim_max: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxRLimit64) == 16);
        std.debug.assert(@offsetOf(LinuxRLimit64, "rlim_cur") == 0);
        std.debug.assert(@offsetOf(LinuxRLimit64, "rlim_max") == 8);
    }
};

pub const LinuxSysinfo = extern struct {
    uptime: i64 = 0,
    loads: [3]u64 = @splat(0),
    totalram: u64 = 0,
    freeram: u64 = 0,
    sharedram: u64 = 0,
    bufferram: u64 = 0,
    totalswap: u64 = 0,
    freeswap: u64 = 0,
    procs: u16 = 0,
    pad: u16 = 0,
    _pad2: u32 = 0,
    totalhigh: u64 = 0,
    freehigh: u64 = 0,
    mem_unit: u32 = 1,
    _f: [4]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxSysinfo) == 112);
        std.debug.assert(@offsetOf(LinuxSysinfo, "uptime") == 0);
        std.debug.assert(@offsetOf(LinuxSysinfo, "loads") == 8);
        std.debug.assert(@offsetOf(LinuxSysinfo, "totalram") == 32);
        std.debug.assert(@offsetOf(LinuxSysinfo, "freeram") == 40);
        std.debug.assert(@offsetOf(LinuxSysinfo, "procs") == 80);
        std.debug.assert(@offsetOf(LinuxSysinfo, "totalhigh") == 88);
        std.debug.assert(@offsetOf(LinuxSysinfo, "freehigh") == 96);
        std.debug.assert(@offsetOf(LinuxSysinfo, "mem_unit") == 104);
    }
};

pub const LinuxStatfs = extern struct {
    f_type: i64 = 0,
    f_bsize: i64 = 4096,
    f_blocks: u64 = 0,
    f_bfree: u64 = 0,
    f_bavail: u64 = 0,
    f_files: u64 = 0,
    f_ffree: u64 = 0,
    f_fsid: [2]i32 = @splat(0),
    f_namelen: i64 = 255,
    f_frsize: i64 = 4096,
    f_flags: i64 = 0,
    f_spare: [4]i64 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxStatfs) == 120);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_type") == 0);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_bsize") == 8);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_blocks") == 16);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_bfree") == 24);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_namelen") == 64);
        std.debug.assert(@offsetOf(LinuxStatfs, "f_frsize") == 72);
    }
};

pub const LinuxStatxTimestamp = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: u32 = 0,
    __reserved: i32 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxStatxTimestamp) == 16);
        std.debug.assert(@offsetOf(LinuxStatxTimestamp, "tv_sec") == 0);
        std.debug.assert(@offsetOf(LinuxStatxTimestamp, "tv_nsec") == 8);
    }
};

pub const LinuxStatx = extern struct {
    stx_mask: u32 = 0,
    stx_blksize: u32 = 4096,
    stx_attributes: u64 = 0,
    stx_nlink: u32 = 1,
    stx_uid: u32 = 0,
    stx_gid: u32 = 0,
    stx_mode: u16 = 0,
    __spare0: [1]u16 = @splat(0),
    stx_ino: u64 = 0,
    stx_size: u64 = 0,
    stx_blocks: u64 = 0,
    stx_attributes_mask: u64 = 0,
    stx_atime: LinuxStatxTimestamp = .{},
    stx_btime: LinuxStatxTimestamp = .{},
    stx_ctime: LinuxStatxTimestamp = .{},
    stx_mtime: LinuxStatxTimestamp = .{},
    stx_rdev_major: u32 = 0,
    stx_rdev_minor: u32 = 0,
    stx_dev_major: u32 = 0,
    stx_dev_minor: u32 = 0,
    stx_mnt_id: u64 = 0,
    stx_dio_mem_align: u32 = 0,
    stx_dio_offset_align: u32 = 0,
    __spare3: [12]u64 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LinuxStatx) == 256);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_mask") == 0);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_blksize") == 4);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_nlink") == 16);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_uid") == 20);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_gid") == 24);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_mode") == 28);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_ino") == 32);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_size") == 40);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_blocks") == 48);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_atime") == 64);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_mtime") == 112);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_rdev_major") == 128);
        std.debug.assert(@offsetOf(LinuxStatx, "stx_dev_major") == 136);
    }
};

pub const LinuxMsghdr = extern struct {
    msg_name: usize = 0,
    msg_namelen: u32 = 0,
    _pad0: u32 = 0,
    msg_iov: usize = 0,
    msg_iovlen: usize = 0,
    msg_control: usize = 0,
    msg_controllen: usize = 0,
    msg_flags: i32 = 0,
    _pad1: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxMsghdr) == 56);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_name") == 0);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_namelen") == 8);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_iov") == 16);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_iovlen") == 24);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_control") == 32);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_controllen") == 40);
        std.debug.assert(@offsetOf(LinuxMsghdr, "msg_flags") == 48);
    }
};

pub const LinuxSigAltStack = extern struct {
    ss_sp: usize = 0,
    ss_flags: i32 = SS_DISABLE,
    _pad: i32 = 0,
    ss_size: usize = 0,

    comptime {
        std.debug.assert(@sizeOf(LinuxSigAltStack) == 24);
        std.debug.assert(@offsetOf(LinuxSigAltStack, "ss_sp") == 0);
        std.debug.assert(@offsetOf(LinuxSigAltStack, "ss_flags") == 8);
        std.debug.assert(@offsetOf(LinuxSigAltStack, "ss_size") == 16);
    }
};

// ---------------------------------------------------------------------------
// Phase 3: Dataplane Networking, Netlink, Ethtool, AF_PACKET, AF_XDP, BPF
// ---------------------------------------------------------------------------

pub const AF_UNIX: u16 = 1;
pub const AF_INET: u16 = 2;
pub const AF_NETLINK: u16 = 16;
pub const AF_PACKET: u16 = 17;
pub const AF_XDP: u16 = 44;

pub const SOCK_STREAM: u32 = 1;
pub const SOCK_DGRAM: u32 = 2;
pub const SOCK_RAW: u32 = 3;

pub const NETLINK_ROUTE: u32 = 0;

pub const SOL_IP: u32 = 0;
pub const SOL_SOCKET: u32 = 1;
pub const IPPROTO_TCP: u32 = 6;
pub const SOL_PACKET: u32 = 263;
pub const SOL_XDP: u32 = 283;

pub const SO_REUSEADDR: u32 = 2;
pub const SO_TYPE: u32 = 3;
pub const SO_ERROR: u32 = 4;
pub const SO_SNDBUF: u32 = 7;
pub const SO_RCVBUF: u32 = 8;
pub const SO_KEEPALIVE: u32 = 9;
pub const SO_REUSEPORT: u32 = 15;
pub const SO_RCVTIMEO: u32 = 20;
pub const SO_SNDTIMEO: u32 = 21;
pub const SO_BINDTODEVICE: u32 = 25;
pub const SO_ACCEPTCONN: u32 = 30;
pub const SO_TIMESTAMPING: u32 = 37;
pub const SO_NOFCS: u32 = 43;
pub const SO_TXTIME: u32 = 61;

pub const IP_TTL: u32 = 2;
pub const IP_PKTINFO: u32 = 8;

pub const SCM_TIMESTAMPING: i32 = 37;
pub const SCM_TXTIME: i32 = 61;

pub const SOF_TIMESTAMPING_TX_HARDWARE: u32 = 1 << 0;
pub const SOF_TIMESTAMPING_TX_SOFTWARE: u32 = 1 << 1;
pub const SOF_TIMESTAMPING_RX_HARDWARE: u32 = 1 << 2;
pub const SOF_TIMESTAMPING_RX_SOFTWARE: u32 = 1 << 3;
pub const SOF_TIMESTAMPING_SOFTWARE: u32 = 1 << 4;
pub const SOF_TIMESTAMPING_RAW_HARDWARE: u32 = 1 << 6;
pub const SOF_TIMESTAMPING_OPT_TSONLY: u32 = 1 << 11;

pub const MSG_PEEK: u32 = 0x02;
pub const MSG_CTRUNC: i32 = 0x08;
pub const MSG_TRUNC: i32 = 0x20;
pub const MSG_DONTWAIT: u32 = 0x40;

pub const FIONBIO: usize = 0x5421;
pub const SIOCGIFNAME: usize = 0x8910;
pub const SIOCGIFFLAGS: usize = 0x8913;
pub const SIOCSIFFLAGS: usize = 0x8914;
pub const SIOCGIFADDR: usize = 0x8915;
pub const SIOCSIFADDR: usize = 0x8916;
pub const SIOCGIFMTU: usize = 0x8921;
pub const SIOCSIFMTU: usize = 0x8922;
pub const SIOCGIFHWADDR: usize = 0x8927;
pub const SIOCGIFINDEX: usize = 0x8933;
pub const SIOCETHTOOL: usize = 0x8946;
pub const SIOCSHWTSTAMP: usize = 0x89B0;
pub const SIOCGHWTSTAMP: usize = 0x89B1;

pub const Cmsghdr = extern struct {
    cmsg_len: usize = 0,
    cmsg_level: i32 = 0,
    cmsg_type: i32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Cmsghdr) == 16);
        std.debug.assert(@offsetOf(Cmsghdr, "cmsg_level") == 8);
        std.debug.assert(@offsetOf(Cmsghdr, "cmsg_type") == 12);
    }
};

pub inline fn cmsgAlign(len: usize) usize {
    return (len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
}

pub const SockTxtime = extern struct {
    clockid: i32 = 1,
    flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(SockTxtime) == 8);
    }
};

pub const InPktInfo = extern struct {
    ipi_ifindex: i32 = 0,
    ipi_spec_dst: u32 = 0,
    ipi_addr: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(InPktInfo) == 12);
    }
};

pub const SockAddrGeneric = extern struct {
    sa_family: u16 = 0,
    sa_data: [14]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrGeneric) == 16);
    }
};

pub const IfReq = extern struct {
    ifr_name: [16]u8 = @splat(0),
    ifr_ifru: extern union {
        addr: SockAddrGeneric,
        flags: i16,
        ifindex: i32,
        mtu: i32,
        data: usize,
        raw: [24]u8,
    } = .{ .raw = @splat(0) },

    comptime {
        std.debug.assert(@sizeOf(IfReq) == 40);
        std.debug.assert(@offsetOf(IfReq, "ifr_ifru") == 16);
    }
};

// Ethtool UAPI
pub const ETHTOOL_GSET: u32 = 0x00000001;
pub const ETHTOOL_SSET: u32 = 0x00000002;
pub const ETHTOOL_GDRVINFO: u32 = 0x00000003;
pub const ETHTOOL_GLINK: u32 = 0x0000000A;
pub const ETHTOOL_GPAUSEPARAM: u32 = 0x00000012;
pub const ETHTOOL_SPAUSEPARAM: u32 = 0x00000013;
pub const ETHTOOL_GFEATURES: u32 = 0x0000003A;
pub const ETHTOOL_SFEATURES: u32 = 0x0000003B;
pub const ETHTOOL_GET_TS_INFO: u32 = 0x00000041;
pub const ETHTOOL_GLINKSETTINGS: u32 = 0x0000004C;
pub const ETHTOOL_SLINKSETTINGS: u32 = 0x0000004D;
pub const ETHTOOL_GFECPARAM: u32 = 0x00000050;
pub const ETHTOOL_SFECPARAM: u32 = 0x00000051;

pub const ETHTOOL_FEC_NONE: u32 = 1 << 0;
pub const ETHTOOL_FEC_AUTO: u32 = 1 << 1;
pub const ETHTOOL_FEC_OFF: u32 = 1 << 2;
pub const ETHTOOL_FEC_RS: u32 = 1 << 3;
pub const ETHTOOL_FEC_BASER: u32 = 1 << 4;
pub const ETHTOOL_FEC_LLRS: u32 = 1 << 5;

pub const EthtoolValue = extern struct {
    cmd: u32 = 0,
    data: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolValue) == 8);
    }
};

pub const EthtoolPauseParam = extern struct {
    cmd: u32 = 0,
    autoneg: u32 = 0,
    rx_pause: u32 = 0,
    tx_pause: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolPauseParam) == 16);
    }
};

pub const EthtoolFecParam = extern struct {
    cmd: u32 = 0,
    active_fec: u32 = 0,
    fec: u32 = 0,
    reserved: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolFecParam) == 16);
    }
};

pub const EthtoolTsInfo = extern struct {
    cmd: u32 = 0,
    so_timestamping: u32 = 0,
    phc_index: i32 = 0,
    tx_types: u32 = 0,
    tx_reserved: [3]u32 = @splat(0),
    rx_filters: u32 = 0,
    rx_reserved: [3]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(EthtoolTsInfo) == 44);
    }
};

pub const EthtoolCmd = extern struct {
    cmd: u32 = 0,
    supported: u32 = 0,
    advertising: u32 = 0,
    speed: u16 = 0,
    duplex: u8 = 0,
    port: u8 = 0,
    phy_address: u8 = 0,
    transceiver: u8 = 0,
    autoneg: u8 = 0,
    mdio_support: u8 = 0,
    maxtxpkt: u32 = 0,
    maxrxpkt: u32 = 0,
    speed_hi: u16 = 0,
    eth_tp_mdix: u8 = 0,
    eth_tp_mdix_ctrl: u8 = 0,
    lp_advertising: u32 = 0,
    reserved: [2]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(EthtoolCmd) == 44);
    }
};

pub const EthtoolDrvInfo = extern struct {
    cmd: u32 = 0,
    driver: [32]u8 = @splat(0),
    version: [32]u8 = @splat(0),
    fw_version: [32]u8 = @splat(0),
    bus_info: [32]u8 = @splat(0),
    erom_version: [32]u8 = @splat(0),
    reserved2: [12]u8 = @splat(0),
    n_priv_flags: u32 = 0,
    n_stats: u32 = 0,
    testinfo_len: u32 = 0,
    eedump_len: u32 = 0,
    regdump_len: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolDrvInfo) == 196);
    }
};

pub const EthtoolLinkSettings = extern struct {
    cmd: u32 = 0,
    speed: u32 = 0,
    duplex: u8 = 0,
    port: u8 = 0,
    phy_address: u8 = 0,
    autoneg: u8 = 0,
    mdio_support: u8 = 0,
    eth_tp_mdix: u8 = 0,
    eth_tp_mdix_ctrl: u8 = 0,
    link_mode_masks_nwords: i8 = 0,
    transceiver: u8 = 0,
    master_slave_cfg: u8 = 0,
    master_slave_state: u8 = 0,
    rate_matching: u8 = 0,
    reserved: [7]u32 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(EthtoolLinkSettings) == 48);
        std.debug.assert(@offsetOf(EthtoolLinkSettings, "link_mode_masks_nwords") == 15);
    }
};

pub const EthtoolGetFeaturesBlock = extern struct {
    available: u32 = 0,
    requested: u32 = 0,
    active: u32 = 0,
    never_changed: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolGetFeaturesBlock) == 16);
    }
};

pub const EthtoolSetFeaturesBlock = extern struct {
    valid: u32 = 0,
    requested: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolSetFeaturesBlock) == 8);
    }
};

pub const EthtoolGFeatures = extern struct {
    cmd: u32 = 0,
    size: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(EthtoolGFeatures) == 8);
    }
};

// Netlink UAPI
pub const NLMSG_NOOP: u16 = 1;
pub const NLMSG_ERROR: u16 = 2;
pub const NLMSG_DONE: u16 = 3;
pub const NLMSG_OVERRUN: u16 = 4;

pub const NLM_F_REQUEST: u16 = 0x0001;
pub const NLM_F_MULTI: u16 = 0x0002;
pub const NLM_F_ACK: u16 = 0x0004;
pub const NLM_F_ECHO: u16 = 0x0008;
pub const NLM_F_ROOT: u16 = 0x0100;
pub const NLM_F_MATCH: u16 = 0x0200;
pub const NLM_F_ATOMIC: u16 = 0x0400;
pub const NLM_F_DUMP: u16 = NLM_F_ROOT | NLM_F_MATCH;
pub const NLM_F_REPLACE: u16 = 0x0100;
pub const NLM_F_EXCL: u16 = 0x0200;
pub const NLM_F_CREATE: u16 = 0x0400;

pub const RTM_NEWLINK: u16 = 16;
pub const RTM_DELLINK: u16 = 17;
pub const RTM_GETLINK: u16 = 18;
pub const RTM_SETLINK: u16 = 19;
pub const RTM_NEWADDR: u16 = 20;
pub const RTM_DELADDR: u16 = 21;
pub const RTM_GETADDR: u16 = 22;

pub const IFLA_UNSPEC: u16 = 0;
pub const IFLA_ADDRESS: u16 = 1;
pub const IFLA_BROADCAST: u16 = 2;
pub const IFLA_IFNAME: u16 = 3;
pub const IFLA_MTU: u16 = 4;
pub const IFLA_LINK: u16 = 5;
pub const IFLA_QDISC: u16 = 6;
pub const IFLA_STATS: u16 = 7;
pub const IFLA_MASTER: u16 = 10;
pub const IFLA_OPERSTATE: u16 = 16;
pub const IFLA_LINKMODE: u16 = 17;
pub const IFLA_LINKINFO: u16 = 18;
pub const IFLA_XDP: u16 = 43;

pub const IFLA_INFO_KIND: u16 = 1;
pub const IFLA_INFO_DATA: u16 = 2;
pub const VETH_INFO_PEER: u16 = 1;

pub const IFLA_XDP_FD: u16 = 1;
pub const IFLA_XDP_ATTACHED: u16 = 2;
pub const IFLA_XDP_FLAGS: u16 = 3;
pub const IFLA_XDP_PROG_ID: u16 = 4;

pub const IFA_ADDRESS: u16 = 1;
pub const IFA_LOCAL: u16 = 2;
pub const IFA_LABEL: u16 = 3;

pub const SockAddrNl = extern struct {
    nl_family: u16 = AF_NETLINK,
    nl_pad: u16 = 0,
    nl_pid: u32 = 0,
    nl_groups: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(SockAddrNl) == 12);
    }
};

pub const NlMsgHdr = extern struct {
    nlmsg_len: u32 = 0,
    nlmsg_type: u16 = 0,
    nlmsg_flags: u16 = 0,
    nlmsg_seq: u32 = 0,
    nlmsg_pid: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(NlMsgHdr) == 16);
    }
};

pub const NlMsgErr = extern struct {
    err: i32 = 0,
    msg: NlMsgHdr = .{},

    comptime {
        std.debug.assert(@sizeOf(NlMsgErr) == 20);
    }
};

pub const IfInfoMsg = extern struct {
    ifi_family: u8 = 0,
    __ifi_pad: u8 = 0,
    ifi_type: u16 = 0,
    ifi_index: i32 = 0,
    ifi_flags: u32 = 0,
    ifi_change: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(IfInfoMsg) == 16);
    }
};

pub const IfAddrMsg = extern struct {
    ifa_family: u8 = 0,
    ifa_prefixlen: u8 = 0,
    ifa_flags: u8 = 0,
    ifa_scope: u8 = 0,
    ifa_index: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(IfAddrMsg) == 8);
    }
};

pub const NlAttr = extern struct {
    nla_len: u16 = 0,
    nla_type: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(NlAttr) == 4);
    }
};

pub inline fn nlAlign(len: usize) usize {
    return (len + 3) & ~@as(usize, 3);
}

// AF_PACKET, TPACKET_V2/V3 & Frozen Tinux Raw-PHY ABI
pub const ETH_P_ALL: u16 = 0x0003;

pub const PACKET_ADD_MEMBERSHIP: u32 = 1;
pub const PACKET_DROP_MEMBERSHIP: u32 = 2;
pub const PACKET_RX_RING: u32 = 5;
pub const PACKET_STATISTICS: u32 = 6;
pub const PACKET_AUXDATA: u32 = 8;
pub const PACKET_VERSION: u32 = 10;
pub const PACKET_HDRLEN: u32 = 11;
pub const PACKET_TX_RING: u32 = 13;
pub const PACKET_LOSS: u32 = 14;
pub const PACKET_TIMESTAMP: u32 = 17;
pub const PACKET_FANOUT: u32 = 18;
pub const PACKET_TX_HAS_OFF: u32 = 19;
pub const PACKET_IGNORE_OUTGOING: u32 = 23;

pub const PACKET_MR_MULTICAST: u16 = 0;
pub const PACKET_MR_PROMISC: u16 = 1;
pub const PACKET_MR_ALLMULTI: u16 = 2;

pub const PACKET_TINUX_PHY_CAP: u32 = 0x7F00;
pub const PACKET_TINUX_PHY_MODE: u32 = 0x7F01;
pub const PACKET_TINUX_LINK_MODE: u32 = 0x7F02;
pub const SCM_TINUX_PHY_META: i32 = 0x7F10;
pub const SCM_TINUX_PHY_TX: i32 = 0x7F11;

pub const TPACKET_V1: u32 = 0;
pub const TPACKET_V2: u32 = 1;
pub const TPACKET_V3: u32 = 2;

pub const TP_STATUS_KERNEL: u32 = 0;
pub const TP_STATUS_USER: u32 = 1 << 0;
pub const TP_STATUS_COPY: u32 = 1 << 1;
pub const TP_STATUS_LOSING: u32 = 1 << 2;
pub const TP_STATUS_CSUMNOTREADY: u32 = 1 << 3;
pub const TP_STATUS_AVAILABLE: u32 = 0;
pub const TP_STATUS_SEND_REQUEST: u32 = 1 << 0;
pub const TP_STATUS_SENDING: u32 = 1 << 1;
pub const TP_STATUS_WRONG_FORMAT: u32 = 1 << 2;
pub const TP_STATUS_TS_SOFTWARE: u32 = 1 << 29;
pub const TP_STATUS_TS_RAW_HARDWARE: u32 = 1 << 31;

pub const TPACKET2_HDRLEN_ALIGNED: usize = 32;
pub const TPACKET3_HDRLEN_ALIGNED: usize = 48;

pub const SockAddrLl = extern struct {
    sll_family: u16 = AF_PACKET,
    sll_protocol: u16 = 0,
    sll_ifindex: i32 = 0,
    sll_hatype: u16 = 0,
    sll_pkttype: u8 = 0,
    sll_halen: u8 = 0,
    sll_addr: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(SockAddrLl) == 20);
        std.debug.assert(@offsetOf(SockAddrLl, "sll_ifindex") == 4);
        std.debug.assert(@offsetOf(SockAddrLl, "sll_addr") == 12);
    }
};

pub const PacketMreq = extern struct {
    mr_ifindex: i32 = 0,
    mr_type: u16 = 0,
    mr_alen: u16 = 0,
    mr_address: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(PacketMreq) == 16);
    }
};

pub const TpacketStats = extern struct {
    tp_packets: u32 = 0,
    tp_drops: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketStats) == 8);
    }
};

pub const TpacketAuxdata = extern struct {
    tp_status: u32 = 0,
    tp_len: u32 = 0,
    tp_snaplen: u32 = 0,
    tp_mac: u16 = 0,
    tp_net: u16 = 0,
    tp_vlan_tci: u16 = 0,
    tp_vlan_tpid: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketAuxdata) == 20);
    }
};

pub const TpacketReq = extern struct {
    tp_block_size: u32 = 0,
    tp_block_nr: u32 = 0,
    tp_frame_size: u32 = 0,
    tp_frame_nr: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketReq) == 16);
    }
};

pub const TpacketReq3 = extern struct {
    tp_block_size: u32 = 0,
    tp_block_nr: u32 = 0,
    tp_frame_size: u32 = 0,
    tp_frame_nr: u32 = 0,
    tp_retire_blk_tov: u32 = 0,
    tp_sizeof_priv: u32 = 0,
    tp_feature_req_word: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketReq3) == 28);
    }
};

pub const Tpacket2Hdr = extern struct {
    tp_status: u32 = 0,
    tp_len: u32 = 0,
    tp_snaplen: u32 = 0,
    tp_mac: u16 = 0,
    tp_net: u16 = 0,
    tp_sec: u32 = 0,
    tp_nsec: u32 = 0,
    tp_vlan_tci: u16 = 0,
    tp_vlan_tpid: u16 = 0,
    tp_padding: [4]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Tpacket2Hdr) == 32);
    }
};

pub const TpacketHdrV1 = extern struct {
    block_status: u32 = 0,
    num_pkts: u32 = 0,
    offset_to_first_pkt: u32 = 0,
    blk_len: u32 = 0,
    seq_num: u64 = 0,
    ts_first_pkt_sec: u32 = 0,
    ts_first_pkt_nsec: u32 = 0,
    ts_last_pkt_sec: u32 = 0,
    ts_last_pkt_nsec: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketHdrV1) == 40);
    }
};

pub const TpacketBlockDesc = extern struct {
    version: u32 = TPACKET_V3,
    offset_to_priv: u32 = 0,
    hdr: TpacketHdrV1 = .{},

    comptime {
        std.debug.assert(@sizeOf(TpacketBlockDesc) == 48);
        std.debug.assert(@offsetOf(TpacketBlockDesc, "hdr") == 8);
    }
};

pub const TpacketHdrVariant1 = extern struct {
    tp_rxhash: u32 = 0,
    tp_vlan_tci: u32 = 0,
    tp_vlan_tpid: u16 = 0,
    tp_padding: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(TpacketHdrVariant1) == 12);
    }
};

pub const Tpacket3Hdr = extern struct {
    tp_next_offset: u32 = 0,
    tp_sec: u32 = 0,
    tp_nsec: u32 = 0,
    tp_snaplen: u32 = 0,
    tp_len: u32 = 0,
    tp_status: u32 = 0,
    tp_mac: u16 = 0,
    tp_net: u16 = 0,
    hv1: TpacketHdrVariant1 = .{},
    tp_padding: [8]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Tpacket3Hdr) == 48);
        std.debug.assert(@offsetOf(Tpacket3Hdr, "tp_status") == 20);
        std.debug.assert(@offsetOf(Tpacket3Hdr, "hv1") == 28);
    }
};

pub const TinuxLinkModeReq = extern struct {
    ifindex: u32 = 0,
    mode: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(TinuxLinkModeReq) == 8);
    }
};

// AF_XDP & SYS_BPF UAPI
pub const XDP_MMAP_OFFSETS: u32 = 1;
pub const XDP_RX_RING: u32 = 2;
pub const XDP_TX_RING: u32 = 3;
pub const XDP_UMEM_REG: u32 = 4;
pub const XDP_UMEM_FILL_RING: u32 = 5;
pub const XDP_UMEM_COMPLETION_RING: u32 = 6;
pub const XDP_STATISTICS: u32 = 7;
pub const XDP_OPTIONS: u32 = 8;
pub const XDP_TINUX_ATTACH_NATIVE: u32 = 0x7F20;

pub const XDP_OPTIONS_ZEROCOPY: u32 = 1 << 0;
pub const XDP_SHARED_UMEM: u16 = 1 << 0;
pub const XDP_COPY: u16 = 1 << 1;
pub const XDP_ZEROCOPY: u16 = 1 << 2;
pub const XDP_USE_NEED_WAKEUP: u16 = 1 << 3;

pub const XDP_RING_NEED_WAKEUP: u32 = 1 << 0;

pub const XDP_PGOFF_RX_RING: u64 = 0x0000_0000;
pub const XDP_PGOFF_TX_RING: u64 = 0x8000_0000;
pub const XDP_UMEM_PGOFF_FILL_RING: u64 = 0x1_0000_0000;
pub const XDP_UMEM_PGOFF_COMPLETION_RING: u64 = 0x1_8000_0000;

pub const SockaddrXdp = extern struct {
    sxdp_family: u16 = AF_XDP,
    sxdp_flags: u16 = 0,
    sxdp_ifindex: u32 = 0,
    sxdp_queue_id: u32 = 0,
    sxdp_shared_umem_fd: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(SockaddrXdp) == 16);
    }
};

pub const XdpUmemReg = extern struct {
    addr: u64 = 0,
    len: u64 = 0,
    chunk_size: u32 = 0,
    headroom: u32 = 0,
    flags: u32 = 0,
    tx_metadata_len: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(XdpUmemReg) == 32);
    }
};

pub const XdpRingOffset = extern struct {
    producer: u64 = 0,
    consumer: u64 = 0,
    desc: u64 = 0,
    flags: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(XdpRingOffset) == 32);
    }
};

pub const XdpMmapOffsets = extern struct {
    rx: XdpRingOffset = .{},
    tx: XdpRingOffset = .{},
    fr: XdpRingOffset = .{},
    cr: XdpRingOffset = .{},

    comptime {
        std.debug.assert(@sizeOf(XdpMmapOffsets) == 128);
    }
};

pub const XdpDesc = extern struct {
    addr: u64 = 0,
    len: u32 = 0,
    options: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(XdpDesc) == 16);
    }
};

pub const XdpStatistics = extern struct {
    rx_dropped: u64 = 0,
    rx_invalid_descs: u64 = 0,
    tx_invalid_descs: u64 = 0,
    rx_ring_full: u64 = 0,
    rx_fill_ring_empty_descs: u64 = 0,
    tx_ring_empty_descs: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(XdpStatistics) == 48);
    }
};

pub const BPF_MAP_CREATE: u32 = 0;
pub const BPF_MAP_LOOKUP_ELEM: u32 = 1;
pub const BPF_MAP_UPDATE_ELEM: u32 = 2;
pub const BPF_MAP_DELETE_ELEM: u32 = 3;
pub const BPF_MAP_GET_NEXT_KEY: u32 = 4;
pub const BPF_PROG_LOAD: u32 = 5;
pub const BPF_OBJ_GET_INFO_BY_FD: u32 = 15;
pub const BPF_LINK_CREATE: u32 = 28;

pub const BPF_MAP_TYPE_HASH: u32 = 1;
pub const BPF_MAP_TYPE_ARRAY: u32 = 2;
pub const BPF_MAP_TYPE_PERCPU_ARRAY: u32 = 6;
pub const BPF_MAP_TYPE_XSKMAP: u32 = 17;

pub const BPF_PROG_TYPE_XDP: u32 = 6;

pub const XDP_ABORTED: u32 = 0;
pub const XDP_DROP: u32 = 1;
pub const XDP_PASS: u32 = 2;
pub const XDP_TX: u32 = 3;
pub const XDP_REDIRECT: u32 = 4;

pub const BpfAttrMapCreate = extern struct {
    map_type: u32 = 0,
    key_size: u32 = 0,
    value_size: u32 = 0,
    max_entries: u32 = 0,
    map_flags: u32 = 0,
    inner_map_fd: u32 = 0,
    numa_node: u32 = 0,
    map_name: [16]u8 = @splat(0),
    map_ifindex: u32 = 0,
    btf_fd: u32 = 0,
    btf_key_type_id: u32 = 0,
    btf_value_type_id: u32 = 0,
    btf_vmlinux_value_type_id: u32 = 0,
    map_extra: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(BpfAttrMapCreate) == 72);
    }
};

pub const BpfAttrMapElem = extern struct {
    map_fd: u32 = 0,
    _pad0: u32 = 0,
    key: u64 = 0,
    value_or_next_key: u64 = 0,
    flags: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(BpfAttrMapElem) == 32);
    }
};

pub const BpfAttrProgLoad = extern struct {
    prog_type: u32 = 0,
    insn_cnt: u32 = 0,
    insns: u64 = 0,
    license: u64 = 0,
    log_level: u32 = 0,
    log_size: u32 = 0,
    log_buf: u64 = 0,
    kern_version: u32 = 0,
    prog_flags: u32 = 0,
    prog_name: [16]u8 = @splat(0),
    prog_ifindex: u32 = 0,
    expected_attach_type: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(BpfAttrProgLoad) == 72);
    }
};

pub const BpfAttrGetInfo = extern struct {
    bpf_fd: u32 = 0,
    info_len: u32 = 0,
    info: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(BpfAttrGetInfo) == 16);
    }
};

pub const BpfAttrLinkCreate = extern struct {
    prog_fd: u32 = 0,
    target_fd: u32 = 0, // or target_ifindex
    attach_type: u32 = 0,
    flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(BpfAttrLinkCreate) == 16);
    }
};

pub const BpfProgInfo = extern struct {
    type: u32 = BPF_PROG_TYPE_XDP,
    id: u32 = 0,
    tag: [8]u8 = @splat(0),
    jited_prog_len: u32 = 0,
    xlated_prog_len: u32 = 0,
    jited_prog_insns: u64 = 0,
    xlated_prog_insns: u64 = 0,
    load_time: u64 = 0,
    created_by_uid: u32 = 0,
    nr_map_ids: u32 = 0,
    map_ids: u64 = 0,
    name: [16]u8 = @splat(0),
};
