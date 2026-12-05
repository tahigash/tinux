const std = @import("std");
const task = @import("task.zig");
const vfs = @import("../fs/vfs.zig");
const signalfd = @import("../fs/signalfd.zig");
const uaccess = @import("../mm/uaccess.zig");
const vmm = @import("../mm/vmm.zig");
const hal = @import("../arch/hal.zig");
const percpu = hal.percpu;
const idt = hal.trap;
const syscall_arch = hal.syscall;
const SyscallFrame = syscall_arch.SyscallFrame;
const errno_mod = @import("../uapi/errno.zig");
const linux_uapi = @import("../uapi/linux.zig");

pub const SIGHUP: usize = 1;
pub const SIGINT: usize = 2;
pub const SIGQUIT: usize = 3;
pub const SIGILL: usize = 4;
pub const SIGABRT: usize = 6;
pub const SIGKILL: usize = 9;
pub const SIGUSR1: usize = 10;
pub const SIGSEGV: usize = 11;
pub const SIGUSR2: usize = 12;
pub const SIGPIPE: usize = 13;
pub const SIGALRM: usize = 14;
pub const SIGTERM: usize = 15;
pub const SIGCHLD: usize = 17;
pub const SIGCONT: usize = 18;
pub const SIGSTOP: usize = 19;
pub const SIGWINCH: usize = 28;
pub const SIGSYS: usize = 31;

pub const SIG_DFL: usize = 0;
pub const SIG_IGN: usize = 1;

pub const SA_SIGINFO: u64 = 0x0000_0004;
pub const SA_RESTORER: u64 = 0x0400_0000;
pub const SA_RESTART: u64 = 0x1000_0000;
pub const SA_NODEFER: u64 = 0x4000_0000;

pub const SIG_BLOCK: usize = 0;
pub const SIG_UNBLOCK: usize = 1;
pub const SIG_SETMASK: usize = 2;

pub const UNMASKABLE_SIGNALS: u64 = (@as(u64, 1) << (SIGKILL - 1)) | (@as(u64, 1) << (SIGSTOP - 1));

pub const KernelSigAction = linux_uapi.KernelSigAction;
pub const SignalFrame = linux_uapi.SignalFrame;
pub const LinuxItimerval = linux_uapi.LinuxItimerval;

// x86_64 machine code: movq $15, %rax ; syscall ; nop...
pub const TRAMPOLINE_BYTES: [16]u8 = .{
    0x48, 0xC7, 0xC0, 0x0F, 0x00, 0x00, 0x00, // movq $15, %rax (SYS_rt_sigreturn)
    0x0F, 0x05, // syscall
    0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, // nop padding
};

pub fn sendSignalToTask(t: *task.Task, sig: usize) void {
    if (sig == 0 or sig > 64) return;
    const sig_bit = @as(u64, 1) << @intCast(sig - 1);

    const cur_idx = task.currentTaskIndex();
    const is_cur = (cur_idx != percpu.IDLE_TASK_IDX) and (task.getTaskAt(cur_idx) == t);
    const sender_pid: u32 = if (cur_idx != percpu.IDLE_TASK_IDX)
        if (task.getTaskAt(cur_idx)) |cur_t| @intCast(@min(cur_t.pid, std.math.maxInt(u32))) else 0
    else
        0;
    @atomicStore(u32, &t.sig_sender_pid[sig], sender_pid, .seq_cst);
    _ = @atomicRmw(u64, &t.pending_signals, .Or, sig_bit, .seq_cst);

    if (sig == SIGKILL and !is_cur) {
        if (t.on_cpu.load(.acquire) == -1) {
            t.state = .ZOMBIE;
            t.exit_status = 128 + @as(i32, @intCast(sig));
            t.term_sig = @intCast(sig);
            t.closeAllFds();
            task.wakeParentIfWaiting(t.parent_pid);
            if (task.getTaskByPid(t.parent_pid)) |parent| {
                sendSignalToTask(parent, SIGCHLD);
            }
            return;
        }
    }

    const st = task.loadState(t);
    var should_wake = false;

    // Wake tasks waiting on signalfd/poll/epoll even if the signal is masked in t.sig_mask
    if (st == .WAITING_SIGNALFD or st == .WAITING_POLL or st == .WAITING_EPOLL) {
        for (&t.fd_table) |*e| {
            if (e.kind == .SIGNALFD and signalfd.matchesBit(e.node_idx, sig_bit)) {
                should_wake = true;
                break;
            }
        }
    }

    const is_unmasked = (sig_bit & ~t.sig_mask) != 0 or (sig_bit & UNMASKABLE_SIGNALS) != 0;
    if (!should_wake and is_unmasked) {
        should_wake = switch (st) {
            .WAITING_SIGNAL,
            .WAITING_SLEEP,
            .WAITING_POLL,
            .WAITING_EPOLL,
            .WAITING_EVENTFD_READ,
            .WAITING_EVENTFD_WRITE,
            .WAITING_TIMERFD,
            .WAITING_SIGNALFD => true,
            else => (sig == SIGKILL and st.isBlocked()),
        };
    }

    if (should_wake) {
        if (task.findSlotIndex(t)) |t_idx| {
            task.wakeTaskByIndex(t_idx);
        }
    }
}

pub fn hasDeliverableSignal(t: *const task.Task) bool {
    const pending = @atomicLoad(u64, &t.pending_signals, .seq_cst);
    const unmasked = ~t.sig_mask | UNMASKABLE_SIGNALS;
    var deliverable = pending & unmasked;
    while (deliverable != 0) {
        const sig_idx = @ctz(deliverable);
        const sig: usize = sig_idx + 1;
        const sig_bit = @as(u64, 1) << @intCast(sig_idx);
        deliverable &= ~sig_bit;
        const act = t.sigactions[sig];
        if (act.sa_handler == SIG_IGN) continue;
        if (act.sa_handler == SIG_DFL) {
            switch (sig) {
                SIGCHLD, 23, 28, SIGCONT, SIGSTOP => continue,
                else => return true,
            }
        }
        return true;
    }
    return false;
}

fn installTrapSignalFrame(
    cur: *task.Task,
    frame: *idt.TrapFrame,
    sig: usize,
    sig_bit: u64,
    act: KernelSigAction,
) bool {
    const frame_total = 128 + @sizeOf(SignalFrame) + 16;
    if (frame.rsp < frame_total) return false;

    const raw_top = frame.rsp - 128 - @sizeOf(SignalFrame);
    const sigframe_vaddr = (raw_top & ~@as(usize, 0xF)) - 8;

    const pretcode: u64 = if ((act.sa_flags & SA_RESTORER) != 0 and act.sa_restorer != 0)
        act.sa_restorer
    else
        vmm.SIGTRAMP_VADDR;

    const saved_regs = SyscallFrame{
        .r15 = frame.r15,
        .r14 = frame.r14,
        .r13 = frame.r13,
        .r12 = frame.r12,
        .rbp = frame.rbp,
        .rbx = frame.rbx,
        .r9 = frame.r9,
        .r8 = frame.r8,
        .r10 = frame.r10,
        .rdx = frame.rdx,
        .rsi = frame.rsi,
        .rdi = frame.rdi,
        .rax = frame.rax,
        .user_rflags = frame.rflags,
        .user_rip = frame.rip,
        .user_rsp = frame.rsp,
    };

    const sf = SignalFrame{
        .pretcode = pretcode,
        .trampoline = TRAMPOLINE_BYTES,
        .saved_sigmask = cur.sig_mask,
        .saved_regs = saved_regs,
    };
    uaccess.writeStruct(SignalFrame, sigframe_vaddr, &sf) catch return false;

    cur.last_sigframe_vaddr = sigframe_vaddr;
    cur.in_signal_handler = true;

    var new_mask = cur.sig_mask | act.sa_mask;
    if ((act.sa_flags & SA_NODEFER) == 0) {
        new_mask |= sig_bit;
    }
    cur.sig_mask = new_mask & ~UNMASKABLE_SIGNALS;

    frame.rip = act.sa_handler;
    frame.rsp = sigframe_vaddr;
    frame.rdi = sig;
    frame.rsi = 0;
    frame.rdx = 0;
    return true;
}

pub fn deliverPendingSignals(frame: *SyscallFrame) *SyscallFrame {
    const cur = task.currentTask();
    if (cur.state == .UNUSED or cur.state == .ZOMBIE) return frame;
    if (cur.in_signal_handler) return frame;
    if (cur.poll_deadline_active) return frame;

    const unmasked = ~cur.sig_mask | UNMASKABLE_SIGNALS;

    while (true) {
        const pending = @atomicLoad(u64, &cur.pending_signals, .seq_cst);
        const deliverable = pending & unmasked;
        if (deliverable == 0) return frame;

        const sig_idx = @ctz(deliverable);
        const sig: usize = sig_idx + 1;
        const sig_bit = @as(u64, 1) << @intCast(sig_idx);
        _ = @atomicRmw(u64, &cur.pending_signals, .And, ~sig_bit, .seq_cst);

        const act = cur.sigactions[sig];

        // 1. Explicitly Ignored
        if (act.sa_handler == SIG_IGN) {
            continue;
        }

        // 2. Default Disposition
        if (act.sa_handler == SIG_DFL) {
            switch (sig) {
                SIGCHLD, 23, 28 => continue, // SIGCHLD (17), SIGURG (23), SIGWINCH (28) ignored by default
                SIGCONT, SIGSTOP => continue,
                else => {
                    cur.exit_status = 128 + @as(i32, @intCast(sig));
                    cur.term_sig = @intCast(sig);
                    task.exitCurrentTask(cur.exit_status);
                },
            }
        }

        // 3. Custom User Handler (act.sa_handler > 1)
        const frame_total = 128 + @sizeOf(SignalFrame) + 16;
        if (frame.user_rsp < frame_total) {
            cur.exit_status = 128 + @as(i32, @intCast(SIGSEGV));
            cur.term_sig = @intCast(SIGSEGV);
            task.exitCurrentTask(cur.exit_status);
        }

        const raw_top = frame.user_rsp - 128 - @sizeOf(SignalFrame);
        const sigframe_vaddr = (raw_top & ~@as(usize, 0xF)) - 8;

        const pretcode: u64 = if ((act.sa_flags & SA_RESTORER) != 0 and act.sa_restorer != 0)
            act.sa_restorer
        else
            vmm.SIGTRAMP_VADDR;

        const saved_mask = if (cur.poll_has_saved_sigmask) cur.poll_saved_sigmask else cur.sig_mask;
        cur.poll_has_saved_sigmask = false;

        const sf = SignalFrame{
            .pretcode = pretcode,
            .trampoline = TRAMPOLINE_BYTES,
            .saved_sigmask = saved_mask,
            .saved_regs = frame.*,
        };
        uaccess.writeStruct(SignalFrame, sigframe_vaddr, &sf) catch {
            cur.exit_status = 128 + @as(i32, @intCast(SIGSEGV));
            cur.term_sig = @intCast(SIGSEGV);
            task.exitCurrentTask(cur.exit_status);
        };

        cur.last_sigframe_vaddr = sigframe_vaddr;
        cur.in_signal_handler = true;

        var new_mask = cur.sig_mask | act.sa_mask;
        if ((act.sa_flags & SA_NODEFER) == 0) {
            new_mask |= sig_bit;
        }
        cur.sig_mask = new_mask & ~UNMASKABLE_SIGNALS;

        frame.user_rip = act.sa_handler;
        frame.user_rsp = sigframe_vaddr;
        frame.rdi = sig;

        return frame;
    }
}

pub fn deliverPendingSignalsToTrap(frame: *idt.TrapFrame) ?*SyscallFrame {
    const cur = task.currentTask();
    if (cur.state == .UNUSED or cur.state == .ZOMBIE) return null;
    if (cur.in_signal_handler) return null;
    if (cur.poll_deadline_active) return null;

    const unmasked = ~cur.sig_mask | UNMASKABLE_SIGNALS;

    while (true) {
        const pending = @atomicLoad(u64, &cur.pending_signals, .seq_cst);
        const deliverable = pending & unmasked;
        if (deliverable == 0) return null;

        const sig_idx = @ctz(deliverable);
        const sig: usize = sig_idx + 1;
        const sig_bit = @as(u64, 1) << @intCast(sig_idx);
        _ = @atomicRmw(u64, &cur.pending_signals, .And, ~sig_bit, .seq_cst);

        const act = cur.sigactions[sig];

        if (act.sa_handler == SIG_IGN) {
            continue;
        }

        if (act.sa_handler == SIG_DFL) {
            switch (sig) {
                SIGCHLD, 23, 28, SIGCONT, SIGSTOP => continue,
                else => {
                    cur.exit_status = 128 + @as(i32, @intCast(sig));
                    cur.term_sig = @intCast(sig);
                    task.exitCurrentTask(cur.exit_status);
                },
            }
        }

        if (!installTrapSignalFrame(cur, frame, sig, sig_bit, act)) {
            cur.exit_status = 128 + @as(i32, @intCast(SIGSEGV));
            cur.term_sig = @intCast(SIGSEGV);
            task.exitCurrentTask(cur.exit_status);
        }
        return null;
    }
}

pub fn deliverTrapSignal(frame: *idt.TrapFrame, sig: usize) bool {
    if (sig == 0 or sig > 64) return false;
    const cur = task.currentTask();
    if (cur.state != .RUNNING or cur.in_signal_handler) return false;

    const sig_bit = @as(u64, 1) << @intCast(sig - 1);
    if ((cur.sig_mask & sig_bit) != 0) return false;

    const act = cur.sigactions[sig];
    if (act.sa_handler <= SIG_IGN) return false;

    return installTrapSignalFrame(cur, frame, sig, sig_bit, act);
}

pub fn restoreSignalFrame(frame: *SyscallFrame) *SyscallFrame {
    const cur = task.currentTask();
    if (cur.last_sigframe_vaddr == 0) return frame;

    const sf_vaddr = cur.last_sigframe_vaddr;
    const sf = uaccess.readStruct(SignalFrame, sf_vaddr) catch return frame;

    cur.sig_mask = sf.saved_sigmask & ~UNMASKABLE_SIGNALS;
    cur.in_signal_handler = false;
    cur.last_sigframe_vaddr = 0;

    frame.* = sf.saved_regs;
    return deliverPendingSignals(frame);
}
