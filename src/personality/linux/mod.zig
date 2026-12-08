// Modular Linux x86_64 ABI personality router using labeled switch dispatch.
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const task = @import("../../proc/task.zig");
const sched = @import("../../proc/sched.zig");
const signal = @import("../../proc/signal.zig");
const sec_policy = @import("../../security/policy.zig");
const strace = @import("../../syscall/strace.zig");
const profiler = @import("../../syscall/profiler.zig");
const hal = @import("../../arch/hal.zig");
const percpu = hal.percpu;
const SyscallFrame = hal.syscall.SyscallFrame;

const sys_fs = @import("sys_fs.zig");
const sys_mm = @import("sys_mm.zig");
const sys_proc = @import("sys_proc.zig");
const sys_ipc = @import("sys_ipc.zig");
const sys_net = @import("sys_net.zig");
const sys_time = @import("sys_time.zig");
const sys_sec = @import("sys_sec.zig");
const sys_uring = @import("sys_uring.zig");
const bpf_xdp = @import("../../net/bpf_xdp.zig");

pub const SyscallOutcome = linux.SyscallOutcome;

const DispatchPhase = enum {
    route,
    block_task,
    finalize,
};

pub fn setCurrentTestName(name: []const u8) void {
    sys_proc.setCurrentTestName(name);
}

pub fn getCurrentTestName() []const u8 {
    return sys_proc.getCurrentTestName();
}

pub fn dispatchLinuxSyscall(frame: *SyscallFrame) *SyscallFrame {
    const start_tsc = profiler.readTsc();
    const cur_task = task.currentTask();
    const orig_pid = cur_task.pid;
    const num = frame.rax;
    const orig_rip = frame.user_rip;
    const a1 = frame.rdi;
    const a2 = frame.rsi;
    const a3 = frame.rdx;
    const a4 = frame.r10;

    var outcome: SyscallOutcome = .{ .ret = 0 };

    dispatch_phase: switch (DispatchPhase.route) {
        .route => {
            if (cur_task.policy_idx) |pi| {
                switch (sec_policy.evaluateChain(pi, num)) {
                    .allow => {},
                    .deny_errno => |e| {
                        sec_policy.recordBlocked();
                        outcome = .{ .ret = -@as(isize, @intCast(e)) };
                        continue :dispatch_phase .finalize;
                    },
                    .kill_sigsys => {
                        sec_policy.recordKilled();
                        const elapsed = profiler.readTsc() -% start_tsc;
                        profiler.recordSample(num, elapsed, errno_mod.toReturn(.ENOSYS));
                        task.terminateCurrentTaskBySignal(signal.SIGSYS);
                    },
                }
            }
            outcome = switch (num) {
                linux.SYS_READ,
                linux.SYS_WRITE,
                linux.SYS_OPEN,
                linux.SYS_CLOSE,
                linux.SYS_STAT,
                linux.SYS_FSTAT,
                linux.SYS_LSTAT,
                linux.SYS_LSEEK,
                linux.SYS_IOCTL,
                linux.SYS_PREAD64,
                linux.SYS_PWRITE64,
                linux.SYS_READV,
                linux.SYS_WRITEV,
                linux.SYS_ACCESS,
                linux.SYS_DUP,
                linux.SYS_DUP2,
                linux.SYS_FCNTL,
                linux.SYS_FSYNC,
                linux.SYS_FDATASYNC,
                linux.SYS_TRUNCATE,
                linux.SYS_FTRUNCATE,
                linux.SYS_GETCWD,
                linux.SYS_CHDIR,
                linux.SYS_FCHDIR,
                linux.SYS_RENAME,
                linux.SYS_MKDIR,
                linux.SYS_RMDIR,
                linux.SYS_CREAT,
                linux.SYS_UNLINK,
                linux.SYS_SYMLINK,
                linux.SYS_READLINK,
                linux.SYS_CHMOD,
                linux.SYS_FCHMOD,
                linux.SYS_CHOWN,
                linux.SYS_FCHOWN,
                linux.SYS_LCHOWN,
                linux.SYS_STATFS,
                linux.SYS_FSTATFS,
                linux.SYS_SYNC,
                linux.SYS_CHROOT,
                linux.SYS_MOUNT,
                linux.SYS_UMOUNT2,
                linux.SYS_GETDENTS64,
                linux.SYS_OPENAT,
                linux.SYS_MKDIRAT,
                linux.SYS_FCHOWNAT,
                linux.SYS_NEWFSTATAT,
                linux.SYS_UNLINKAT,
                linux.SYS_RENAMEAT,
                linux.SYS_SYMLINKAT,
                linux.SYS_READLINKAT,
                linux.SYS_FCHMODAT,
                linux.SYS_FACCESSAT,
                linux.SYS_UTIMENSAT,
                linux.SYS_DUP3,
                linux.SYS_RENAMEAT2,
                linux.SYS_STATX,
                linux.SYS_FACCESSAT2,
                => sys_fs.dispatch(num, frame),

                linux.SYS_MMAP,
                linux.SYS_MPROTECT,
                linux.SYS_MUNMAP,
                linux.SYS_BRK,
                linux.SYS_MADVISE,
                => sys_mm.dispatch(num, frame),

                linux.SYS_SCHED_YIELD,
                linux.SYS_GETPID,
                linux.SYS_CLONE,
                linux.SYS_FORK,
                linux.SYS_VFORK,
                linux.SYS_EXECVE,
                linux.SYS_EXIT,
                linux.SYS_WAIT4,
                linux.SYS_UNAME,
                linux.SYS_UMASK,
                linux.SYS_SYSINFO,
                linux.SYS_GETUID,
                linux.SYS_GETGID,
                linux.SYS_GETEUID,
                linux.SYS_GETEGID,
                linux.SYS_SETPGID,
                linux.SYS_GETPPID,
                linux.SYS_GETPGRP,
                linux.SYS_SETSID,
                linux.SYS_GETPGID,
                linux.SYS_GETSID,
                linux.SYS_ARCH_PRCTL,
                linux.SYS_GETTID,
                linux.SYS_SCHED_SETAFFINITY,
                linux.SYS_SCHED_GETAFFINITY,
                linux.SYS_SET_TID_ADDRESS,
                linux.SYS_EXIT_GROUP,
                linux.SYS_SET_ROBUST_LIST,
                linux.SYS_PRLIMIT64,
                linux.SYS_GETCPU,
                linux.SYS_GETRANDOM,
                => sys_proc.dispatch(num, frame),

                linux.SYS_POLL,
                linux.SYS_SELECT,
                linux.SYS_RT_SIGACTION,
                linux.SYS_RT_SIGPROCMASK,
                linux.SYS_RT_SIGRETURN,
                linux.SYS_SIGALTSTACK,
                linux.SYS_PIPE,
                linux.SYS_PAUSE,
                linux.SYS_KILL,
                linux.SYS_TKILL,
                linux.SYS_FUTEX,
                linux.SYS_EPOLL_CREATE,
                linux.SYS_EPOLL_WAIT,
                linux.SYS_EPOLL_CTL,
                linux.SYS_TGKILL,
                linux.SYS_PSELECT6,
                linux.SYS_PPOLL,
                linux.SYS_EPOLL_PWAIT,
                linux.SYS_SIGNALFD,
                linux.SYS_EVENTFD,
                linux.SYS_SIGNALFD4,
                linux.SYS_EVENTFD2,
                linux.SYS_EPOLL_CREATE1,
                linux.SYS_PIPE2,
                => sys_ipc.dispatch(num, frame),

                linux.SYS_SOCKET,
                linux.SYS_CONNECT,
                linux.SYS_ACCEPT,
                linux.SYS_SENDTO,
                linux.SYS_RECVFROM,
                linux.SYS_SENDMSG,
                linux.SYS_RECVMSG,
                linux.SYS_SHUTDOWN,
                linux.SYS_BIND,
                linux.SYS_LISTEN,
                linux.SYS_GETSOCKNAME,
                linux.SYS_GETPEERNAME,
                linux.SYS_SOCKETPAIR,
                linux.SYS_SETSOCKOPT,
                linux.SYS_GETSOCKOPT,
                linux.SYS_ACCEPT4,
                => sys_net.dispatch(num, frame),

                linux.SYS_NANOSLEEP,
                linux.SYS_ALARM,
                linux.SYS_SETITIMER,
                linux.SYS_GETTIMEOFDAY,
                linux.SYS_CLOCK_GETTIME,
                linux.SYS_CLOCK_GETRES,
                linux.SYS_CLOCK_NANOSLEEP,
                linux.SYS_TIMERFD_CREATE,
                linux.SYS_TIMERFD_SETTIME,
                linux.SYS_TIMERFD_GETTIME,
                => sys_time.dispatch(num, frame),

                linux.SYS_CAPGET,
                linux.SYS_CAPSET,
                linux.SYS_PRCTL,
                linux.SYS_SETHOSTNAME,
                linux.SYS_SETDOMAINNAME,
                linux.SYS_UNSHARE,
                linux.SYS_SECCOMP,
                => sys_sec.dispatch(num, frame),

                linux.SYS_IO_URING_SETUP,
                linux.SYS_IO_URING_ENTER,
                linux.SYS_IO_URING_REGISTER,
                => sys_uring.dispatch(num, frame),

                linux.SYS_BPF => bpf_xdp.dispatch(frame),

                else => blk: {
                    @branchHint(.cold);
                    break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
                },
            };

            switch (outcome) {
                .ret => continue :dispatch_phase .finalize,
                .block => continue :dispatch_phase .block_task,
                .switch_frame => |next_frame| return next_frame,
            }
        },
        .block_task => {
            @branchHint(.cold);
            // Rewind RIP over the 2-byte `syscall` opcode to re-execute when woken.
            frame.user_rip -= 2;
            cur_task.saved_frame = frame;
            cur_task.saved_trap_frame = null;
            if (sched.isSmpEnabled()) {
                sched.blockAndSwitch(task.currentTaskIndex(), null);
            }
            const next_idx = task.scheduleNextOrWait();
            task.switchToTask(next_idx);
        },
        .finalize => {
            const ret_val = outcome.ret;
            frame.rax = @bitCast(ret_val);
            if (task.currentTask().pid == orig_pid and frame.user_rip == orig_rip) {
                const elapsed = profiler.readTsc() -% start_tsc;
                profiler.recordSample(num, elapsed, ret_val);
                strace.traceSyscall(num, a1, a2, a3, a4, orig_rip, ret_val);
            }
            const out_frame = signal.deliverPendingSignals(frame);
            const cur = task.currentTask();
            if (cur.poll_has_saved_sigmask) {
                cur.sig_mask = cur.poll_saved_sigmask;
                cur.poll_has_saved_sigmask = false;
            }
            const cpu = percpu.current();
            if (cur.state == .RUNNING) {
                const cur_idx = task.currentTaskIndex();
                const affinity_mismatch = sched.isSmpEnabled() and
                    ((cur.cpu_affinity_mask & (@as(u64, 1) << @intCast(cpu.cpu_id))) == 0);
                if (affinity_mismatch) {
                    cpu.need_resched = 0;
                    cur.saved_frame = out_frame;
                    cur.saved_trap_frame = null;
                    sched.migrateAndSwitch(cur_idx);
                } else if (cpu.need_resched != 0) {
                    cpu.need_resched = 0;
                    if (task.scheduleNextReady()) |next_idx| {
                        if (sched.isSmpEnabled()) {
                            cur.saved_frame = out_frame;
                            cur.saved_trap_frame = null;
                            sched.yieldAndSwitch(cur_idx);
                        } else if (next_idx != cur_idx) {
                            cur.saved_frame = out_frame;
                            cur.saved_trap_frame = null;
                            cur.state = .READY;
                            task.switchToTask(next_idx);
                        }
                    }
                }
            }
            return out_frame;
        },
    }
}
