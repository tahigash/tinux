const std = @import("std");
const heap = @import("../mm/heap.zig");
const pmm = @import("../mm/pmm.zig");
const vmm = @import("../mm/vmm.zig");
const vma = @import("../mm/vma.zig");
const kstack = @import("../mm/kstack.zig");
const uaccess = @import("../mm/uaccess.zig");
const vfs = @import("../fs/vfs.zig");
const hal = @import("../arch/hal.zig");
const idt = hal.trap;
const percpu = hal.percpu;
const syscall_arch = hal.syscall;
const SyscallFrame = syscall_arch.SyscallFrame;
const spinlock = @import("../sync/spinlock.zig");
const signal = @import("signal.zig");
const sched = @import("sched.zig");
const sec_domain = @import("../security/domain.zig");
const sec_ns = @import("../security/ns.zig");
const sec_policy = @import("../security/policy.zig");

pub const KERNEL_STACK_SIZE: usize = 65536;
pub const KSTACK_SIZE: usize = KERNEL_STACK_SIZE;
pub const DEFAULT_MMAP_BASE: usize = 0x2000_0000;
pub const PREEMPT_QUANTUM_TICKS: u32 = 2;

var task_table_lock: spinlock.IrqSpinLock = .init(.task_table);

pub const TaskState = enum(u8) {
    UNUSED = 0,
    RUNNING = 1,
    READY = 2,
    WAITING_CHILD = 3,
    ZOMBIE = 4,
    WAITING_PIPE_READ = 5,
    WAITING_PIPE_WRITE = 6,
    WAITING_SLEEP = 7,
    WAITING_TTY = 8,
    WAITING_SOCK_READ = 9,
    WAITING_FUTEX = 10,
    WAITING_EPOLL = 11,
    WAITING_SIGNAL = 12,
    WAITING_SOCK_ACCEPT = 13,
    DEAD_THREAD = 14,
    WAITING_EVENTFD_READ = 15,
    WAITING_EVENTFD_WRITE = 16,
    WAITING_TIMERFD = 17,
    WAITING_SIGNALFD = 18,
    WAITING_POLL = 19,
    WAITING_PTY = 20,

    pub const RUNNABLE = TaskState.READY;
    pub const WAITING = TaskState.WAITING_CHILD;
    pub const BLOCKED = TaskState.WAITING_CHILD;

    pub fn isAlive(self: TaskState) bool {
        return self != .UNUSED and self != .DEAD_THREAD;
    }

    pub fn isRunnable(self: TaskState) bool {
        return self == .READY or self == .RUNNING;
    }

    pub fn isBlocked(self: TaskState) bool {
        return switch (self) {
            .WAITING_CHILD,
            .WAITING_PIPE_READ,
            .WAITING_PIPE_WRITE,
            .WAITING_SLEEP,
            .WAITING_TTY,
            .WAITING_SOCK_READ,
            .WAITING_SOCK_ACCEPT,
            .WAITING_FUTEX,
            .WAITING_EPOLL,
            .WAITING_SIGNAL,
            .WAITING_EVENTFD_READ,
            .WAITING_EVENTFD_WRITE,
            .WAITING_TIMERFD,
            .WAITING_SIGNALFD,
            .WAITING_POLL,
            .WAITING_PTY => true,
            else => false,
        };
    }
};

pub inline fn loadState(t: *const Task) TaskState {
    return @enumFromInt(@atomicLoad(u8, @as(*const u8, @ptrCast(&t.state)), .seq_cst));
}

pub inline fn storeState(t: *Task, s: TaskState) void {
    @atomicStore(u8, @as(*u8, @ptrCast(&t.state)), @intFromEnum(s), .seq_cst);
}

fn closeLegacyFd(e: *vfs.FdEntry) void {
    const pipe_mod = @import("../fs/pipe.zig");
    const sock_mod = @import("../net/socket.zig");
    const epoll_mod = @import("../fs/epoll.zig");
    const eventfd_mod = @import("../fs/eventfd.zig");
    const timerfd_mod = @import("../fs/timerfd.zig");
    const signalfd_mod = @import("../fs/signalfd.zig");
    switch (e.kind) {
        .PIPE_READ => pipe_mod.closeReader(e.node_idx),
        .PIPE_WRITE => pipe_mod.closeWriter(e.node_idx),
        .SOCKET => {
            const s_idx = if (e.sock_idx != 0) e.sock_idx else e.node_idx;
            if (sock_mod.close(s_idx)) |peer_idx| {
                wakeSocketReadWaiters(peer_idx);
            }
        },
        .EPOLL => epoll_mod.close(e.node_idx),
        .EVENTFD => eventfd_mod.close(e.node_idx),
        .TIMERFD => timerfd_mod.close(e.node_idx),
        .SIGNALFD => signalfd_mod.close(e.node_idx),
        else => {},
    }
}

fn retainLegacyFd(e: *const vfs.FdEntry) void {
    const pipe_mod = @import("../fs/pipe.zig");
    const sock_mod = @import("../net/socket.zig");
    const epoll_mod = @import("../fs/epoll.zig");
    const eventfd_mod = @import("../fs/eventfd.zig");
    const timerfd_mod = @import("../fs/timerfd.zig");
    const signalfd_mod = @import("../fs/signalfd.zig");
    switch (e.kind) {
        .PIPE_READ => pipe_mod.retainReader(e.node_idx),
        .PIPE_WRITE => pipe_mod.retainWriter(e.node_idx),
        .SOCKET => {
            const s_idx = if (e.sock_idx != 0) e.sock_idx else e.node_idx;
            sock_mod.retain(s_idx);
        },
        .EPOLL => epoll_mod.retain(e.node_idx),
        .EVENTFD => eventfd_mod.retain(e.node_idx),
        .TIMERFD => timerfd_mod.retain(e.node_idx),
        .SIGNALFD => signalfd_mod.retain(e.node_idx),
        else => {},
    }
}

pub const FilesTable = struct {
    ref_count: std.atomic.Value(usize) = .init(1),
    entries: [vfs.MAX_OPEN_FILES]vfs.FdEntry = @splat(.{}),
};

var empty_fd_table: [vfs.MAX_OPEN_FILES]vfs.FdEntry = @splat(.{});

fn allocFilesTable() ?*FilesTable {
    const ft = heap.allocator().create(FilesTable) catch return null;
    ft.* = .{};
    return ft;
}

fn cloneFilesTable(src: *const [vfs.MAX_OPEN_FILES]vfs.FdEntry) ?*FilesTable {
    const ft = allocFilesTable() orelse return null;
    ft.entries = src.*;
    for (&ft.entries) |*e| {
        if (e.kind == .UNUSED) {
            e.* = .{};
            continue;
        }
        if (e.ops) |fops| {
            fops.retain(e);
        } else {
            retainLegacyFd(e);
        }
    }
    return ft;
}

pub const DEFAULT_FPU_STATE: [512]u8 align(16) = blk: {
    var buf: [512]u8 = @splat(0);
    // x87 FCW = 0x037F (all exceptions masked, 64-bit precision, round-to-nearest)
    buf[0] = 0x7F;
    buf[1] = 0x03;
    // MXCSR = 0x1F80 (all SSE exceptions masked, round-to-nearest)
    buf[24] = 0x80;
    buf[25] = 0x1F;
    break :blk buf;
};

pub const Task = struct {
    pid: usize = 0,
    tgid: usize = 0,
    parent_pid: usize = 0,
    pgid: usize = 1,
    is_thread: bool = false,
    state: TaskState = .UNUSED,
    on_cpu: std.atomic.Value(i32) = .init(-1),
    cpu_affinity_mask: u64 = 0xFFFF_FFFF_FFFF_FFFF,
    last_cpu: u32 = 0,
    pml4_phys: usize = 0,
    as_idx: ?usize = null,
    kernel_stack_base: ?[*]align(16) u8 = null,
    kernel_stack_top: usize = 0,
    saved_frame: *SyscallFrame = undefined,
    saved_trap_frame: ?*idt.TrapFrame = null,
    fs_base: u64 = 0,
    fpu_state: [512]u8 align(16) = DEFAULT_FPU_STATE,
    initial_brk: usize = 0,
    current_brk: usize = 0,
    next_mmap_vaddr: usize = DEFAULT_MMAP_BASE,
    exit_status: i32 = 0,
    term_sig: u32 = 0,
    strace_enabled: bool = false,
    wait_target_pid: isize = -1,
    wait_pipe_idx: usize = 0,
    wait_sock_idx: usize = 0,
    wait_futex_paddr: usize = 0,
    wait_futex_bitset: u32 = 0xFFFF_FFFF,
    futex_has_deadline: bool = false,
    futex_deadline_ns: u64 = 0,
    futex_timed_out: bool = false,
    futex_wait_frame: ?*SyscallFrame = null,
    sleep_active: bool = false,
    sleep_deadline_ns: u64 = 0,
    wait_epoll_idx: usize = 0,
    wait_efd_idx: usize = 0,
    wait_tfd_idx: usize = 0,
    wait_sfd_idx: usize = 0,
    wait_pty_idx: usize = 0,
    ctty_pty_idx: ?usize = null,
    poll_deadline_active: bool = false,
    poll_has_deadline: bool = false,
    poll_deadline_tick: u64 = 0,
    poll_saved_sigmask: u64 = 0,
    poll_has_saved_sigmask: bool = false,
    wake_tick: u64 = 0,
    sleep_wake_tick: u64 = 0,
    alarm_wake_tick: u64 = 0,
    itimer_interval_ticks: u64 = 0,
    sigactions: [65]signal.KernelSigAction = @splat(.{}),
    sig_sender_pid: [65]u32 = @splat(0),
    pending_signals: u64 = 0,
    sig_mask: u64 = 0,
    in_signal_handler: bool = false,
    last_sigframe_vaddr: usize = 0,
    clear_child_tid: usize = 0,
    cwd_buf: [vfs.MAX_PATH_LEN]u8 = [_]u8{'/'} ++ @as([vfs.MAX_PATH_LEN - 1]u8, @splat(0)),
    cwd_len: usize = 1,
    comm_buf: [32]u8 = @splat(0),
    comm_len: usize = 0,
    exe_path_buf: [vfs.MAX_PATH_LEN]u8 = @splat(0),
    exe_path_len: usize = 0,
    cmdline_buf: [128]u8 = @splat(0),
    cmdline_len: usize = 0,
    proc_stat_buf: [256]u8 = @splat(0),
    proc_status_buf: [256]u8 = @splat(0),
    proc_cmdline_buf: [128]u8 = @splat(0),
    files: ?*FilesTable = null,
    fd_table: *[vfs.MAX_OPEN_FILES]vfs.FdEntry = &empty_fd_table,
    cred: sec_domain.TaskCred = .{},
    uts_ns_idx: usize = sec_ns.ROOT_NS_IDX,
    pid_ns_idx: usize = sec_ns.ROOT_NS_IDX,
    pid_ns_for_children: usize = sec_ns.ROOT_NS_IDX,
    mnt_ns_idx: usize = sec_ns.ROOT_NS_IDX,
    vpid: usize = 0,
    vparent_pid: usize = 0,
    policy_idx: ?usize = null,
    root_prefix_buf: [vfs.MAX_PATH_LEN]u8 = @splat(0),
    root_prefix_len: usize = 0,
    uring_submitted_accum: usize = 0,
    umask: u32 = 0o022,
    sid: usize = 1,
    altstack: @import("../uapi/linux.zig").LinuxSigAltStack = .{},

    pub fn kstackTop(self: *const Task) usize {
        return self.kernel_stack_top;
    }

    pub fn cwd(self: *const Task) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    pub fn visiblePid(self: *const Task) usize {
        return if (self.vpid != 0) self.vpid else self.pid;
    }

    pub fn visibleTgid(self: *const Task) usize {
        if (self.tgid == self.pid) return self.visiblePid();
        return self.tgid;
    }

    pub fn rootPrefix(self: *const Task) []const u8 {
        return self.root_prefix_buf[0..self.root_prefix_len];
    }

    pub fn setRootPrefix(self: *Task, prefix: []const u8) void {
        const trimmed = std.mem.trimStart(u8, prefix, "/");
        const n = @min(trimmed.len, self.root_prefix_buf.len - 1);
        @memset(&self.root_prefix_buf, 0);
        @memcpy(self.root_prefix_buf[0..n], trimmed[0..n]);
        self.root_prefix_len = n;
    }

    pub fn setExePath(self: *Task, path: []const u8) void {
        const n = @min(path.len, self.exe_path_buf.len - 1);
        @memset(&self.exe_path_buf, 0);
        @memcpy(self.exe_path_buf[0..n], path[0..n]);
        self.exe_path_len = n;
    }

    pub fn exePath(self: *const Task) []const u8 {
        if (self.exe_path_len > 0) return self.exe_path_buf[0..self.exe_path_len];
        return self.comm();
    }

    pub fn setComm(self: *Task, name: []const u8) void {
        const base = if (std.mem.findScalarLast(u8, name, '/')) |idx| name[idx + 1 ..] else name;
        const n = @min(base.len, self.comm_buf.len - 1);
        @memset(&self.comm_buf, 0);
        @memcpy(self.comm_buf[0..n], base[0..n]);
        self.comm_len = n;
    }

    pub fn setThreadName(self: *Task, name: []const u8) void {
        const max_len = @min(self.comm_buf.len - 1, 15);
        const n = @min(name.len, max_len);
        @memset(&self.comm_buf, 0);
        @memcpy(self.comm_buf[0..n], name[0..n]);
        self.comm_len = n;
    }

    pub fn comm(self: *const Task) []const u8 {
        if (self.comm_len == 0) return "tinux_task";
        return self.comm_buf[0..self.comm_len];
    }

    pub fn setCmdline(self: *Task, argv: []const []const u8) void {
        @memset(&self.cmdline_buf, 0);
        var pos: usize = 0;
        for (argv, 0..) |arg, i| {
            if (i > 0 and pos < self.cmdline_buf.len) {
                self.cmdline_buf[pos] = ' ';
                pos += 1;
            }
            const copy_len = @min(arg.len, self.cmdline_buf.len - pos);
            @memcpy(self.cmdline_buf[pos .. pos + copy_len], arg[0..copy_len]);
            pos += copy_len;
            if (pos >= self.cmdline_buf.len) break;
        }
        self.cmdline_len = pos;
    }

    pub fn cmdline(self: *const Task) []const u8 {
        if (self.cmdline_len == 0) return self.comm();
        return self.cmdline_buf[0..self.cmdline_len];
    }

    pub fn closeAllFds(self: *Task) void {
        const f = self.files orelse return;
        self.files = null;
        self.fd_table = &empty_fd_table;
        if (f.ref_count.fetchSub(1, .acq_rel) == 1) {
            for (&f.entries) |*e| {
                if (e.kind == .UNUSED) continue;
                if (e.ops) |fops| {
                    if (fops.close(e)) |peer_idx| {
                        wakeSocketReadWaiters(peer_idx);
                    }
                } else {
                    closeLegacyFd(e);
                }
                e.* = .{};
            }
            heap.allocator().destroy(f);
        }
    }

    pub fn closeCloexecFds(self: *Task) void {
        const cur_files = self.files orelse return;
        if (cur_files.ref_count.load(.acquire) > 1) {
            // Unshare before execve strips FD_CLOEXEC descriptors so peer threads are unaffected.
            const priv = cloneFilesTable(&cur_files.entries) orelse return;
            self.closeAllFds();
            self.files = priv;
            self.fd_table = &priv.entries;
        }
        for (self.fd_table) |*e| {
            if (e.cloexec and e.kind != .UNUSED) {
                if (e.ops) |fops| {
                    if (fops.close(e)) |peer_idx| {
                        wakeSocketReadWaiters(peer_idx);
                    }
                } else {
                    closeLegacyFd(e);
                }
                e.* = .{};
            }
        }
    }
};

var task_slots: std.ArrayListUnmanaged(?*Task) = .empty;
pub var current_task_idx: usize = 0;
var next_pid: std.atomic.Value(usize) = .init(1);

pub fn init() void {
    kstack.init();
    sec_ns.init();
    sec_policy.init();
    task_slots = .empty;
    _ = task_slots.ensureTotalCapacity(heap.allocator(), 512) catch {};
    current_task_idx = 0;
    next_pid.store(1, .seq_cst);
    percpu.setCurrentTaskIndex(0);
}

pub fn taskCount() usize {
    return task_slots.items.len;
}

pub fn slotsSlice() []?*Task {
    return task_slots.items;
}

pub fn getTaskAt(idx: usize) ?*Task {
    if (idx >= task_slots.items.len) return null;
    return task_slots.items[idx];
}

pub fn getSavedFrame(idx: usize) *SyscallFrame {
    return task_slots.items[idx].?.saved_frame;
}

pub fn currentTask() *Task {
    const idx = currentTaskIndex();
    std.debug.assert(idx != percpu.IDLE_TASK_IDX);
    return task_slots.items[idx].?;
}

pub fn currentTaskIndex() usize {
    return percpu.currentTaskIndex();
}

pub fn findSlotIndex(t: *const Task) ?usize {
    const guard = task_table_lock.acquire();
    defer guard.release();
    for (task_slots.items, 0..) |slot_opt, idx| {
        if (slot_opt == t) return idx;
    }
    return null;
}

fn releaseTaskSecurityRefs(t: *Task) void {
    sec_ns.releaseUts(t.uts_ns_idx);
    t.uts_ns_idx = sec_ns.ROOT_NS_IDX;
    if (t.pid_ns_for_children != t.pid_ns_idx) {
        sec_ns.releasePidNs(t.pid_ns_for_children);
    }
    sec_ns.releasePidNs(t.pid_ns_idx);
    t.pid_ns_idx = sec_ns.ROOT_NS_IDX;
    t.pid_ns_for_children = sec_ns.ROOT_NS_IDX;
    sec_ns.releaseMntNs(t.mnt_ns_idx);
    t.mnt_ns_idx = sec_ns.ROOT_NS_IDX;
    if (t.policy_idx) |pi| {
        t.policy_idx = null;
        sec_policy.release(pi);
    }
}

fn destroyDetachedTask(t: *Task) void {
    t.closeAllFds();
    releaseTaskSecurityRefs(t);
    if (t.as_idx) |as_i| {
        t.as_idx = null;
        vma.release(as_i);
    }
    if (t.kernel_stack_top != 0) {
        kstack.free(t.kernel_stack_top);
        t.kernel_stack_base = null;
        t.kernel_stack_top = 0;
    }
    const alloc = heap.allocator();
    alloc.destroy(t);
}

pub fn freeTaskSlot(idx: usize) void {
    if (sched.isSmpEnabled()) {
        sched.removeFromAllQueues(idx);
    }
    var detached: ?*Task = null;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        if (idx >= task_slots.items.len) return;
        std.debug.assert(idx != currentTaskIndex());
        if (task_slots.items[idx]) |t| {
            std.debug.assert(t.on_cpu.load(.acquire) == -1);
            detached = t;
            task_slots.items[idx] = null;
        }
    }
    if (detached) |t| {
        t.closeAllFds();
        releaseTaskSecurityRefs(t);
        if (t.kernel_stack_top != 0) {
            kstack.free(t.kernel_stack_top);
            t.kernel_stack_base = null;
            t.kernel_stack_top = 0;
        }
        const alloc = heap.allocator();
        alloc.destroy(t);
    }
}

pub fn reapDeadThreads() void {
    var batch: [16]?*Task = @splat(null);
    while (true) {
        var count: usize = 0;
        {
            const guard = task_table_lock.acquire();
            defer guard.release();
            const cur_idx = currentTaskIndex();
            for (task_slots.items, 0..) |slot_opt, idx| {
                if (idx == cur_idx) continue;
                const t = slot_opt orelse continue;
                if (t.state == .DEAD_THREAD and t.on_cpu.load(.acquire) == -1) {
                    task_slots.items[idx] = null;
                    batch[count] = t;
                    count += 1;
                    if (count == batch.len) break;
                }
            }
        }
        if (count == 0) break;
        for (batch[0..count]) |dead_opt| {
            if (dead_opt) |dead| destroyDetachedTask(dead);
        }
        if (count < batch.len) break;
    }
}

fn allocTaskSlot() ?usize {
    reapDeadThreads();
    const alloc = heap.allocator();

    const new_task = alloc.create(Task) catch return null;
    const gs = kstack.alloc() orelse {
        alloc.destroy(new_task);
        return null;
    };
    new_task.* = .{
        .on_cpu = .init(@intCast(percpu.currentCpuId())),
        .kernel_stack_base = @ptrFromInt(gs.base),
        .kernel_stack_top = gs.top,
    };

    var stale_to_free: ?*Task = null;
    var assigned_idx: ?usize = null;
    var append_failed = false;

    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        const cur_idx = currentTaskIndex();

        for (task_slots.items, 0..) |slot_opt, idx| {
            if (slot_opt == null) {
                task_slots.items[idx] = new_task;
                assigned_idx = idx;
                break;
            }
            if (!slot_opt.?.state.isAlive() and idx != cur_idx and slot_opt.?.on_cpu.load(.acquire) == -1) {
                stale_to_free = slot_opt;
                task_slots.items[idx] = new_task;
                assigned_idx = idx;
                break;
            }
        }

        if (assigned_idx == null) {
            const idx = task_slots.items.len;
            if (task_slots.append(alloc, new_task)) {
                assigned_idx = idx;
            } else |_| {
                append_failed = true;
            }
        }
    }

    if (stale_to_free) |stale| {
        destroyDetachedTask(stale);
    }

    if (append_failed) {
        kstack.free(gs.top);
        alloc.destroy(new_task);
        return null;
    }

    return assigned_idx;
}

pub fn getTaskByPid(pid: usize) ?*Task {
    const guard = task_table_lock.acquire();
    defer guard.release();
    for (task_slots.items) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pid == pid) {
            return t;
        }
    }
    return null;
}

pub fn getTaskByVisiblePid(ns_idx: usize, target_vpid: usize) ?*Task {
    const guard = task_table_lock.acquire();
    defer guard.release();
    for (task_slots.items) |slot_opt| {
        const t = slot_opt orelse continue;
        if (!t.state.isAlive()) continue;
        if (ns_idx == sec_ns.ROOT_NS_IDX) {
            if (t.pid == target_vpid) return t;
        } else {
            if (t.pid_ns_idx == ns_idx and t.visiblePid() == target_vpid) return t;
        }
    }
    return null;
}

pub fn getTaskIndexByPid(pid: usize) ?usize {
    const guard = task_table_lock.acquire();
    defer guard.release();
    for (task_slots.items, 0..) |slot_opt, idx| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pid == pid) {
            return idx;
        }
    }
    return null;
}

pub fn initPid1(pml4_phys: usize, initial_brk: usize, comm_name: []const u8) *Task {
    const as_i = vma.findIndexByPml4(pml4_phys) orelse vma.createForPml4(pml4_phys, initial_brk);
    if (as_i) |idx| {
        if (vma.get(idx)) |sp| {
            if (sp.brk_start == 0) sp.brk_start = initial_brk;
            if (sp.brk_current == 0) sp.brk_current = initial_brk;
        }
    }
    const idx = allocTaskSlot() orelse @panic("Task: failed to allocate PID 1 slot");
    const t0 = task_slots.items[idx].?;
    const stack_base = t0.kernel_stack_base;
    const stack_top = t0.kernel_stack_top;

    t0.* = .{
        .pid = 1,
        .tgid = 1,
        .parent_pid = 0,
        .pgid = 1,
        .vpid = 1,
        .vparent_pid = 0,
        .state = .RUNNING,
        .on_cpu = .init(0),
        .cpu_affinity_mask = 0xFFFF_FFFF_FFFF_FFFF,
        .last_cpu = 0,
        .pml4_phys = pml4_phys,
        .as_idx = as_i,
        .kernel_stack_base = stack_base,
        .kernel_stack_top = stack_top,
        .saved_trap_frame = null,
        .initial_brk = initial_brk,
        .current_brk = initial_brk,
    };
    t0.setComm(comm_name);
    t0.setExePath(comm_name);
    const ft = allocFilesTable() orelse @panic("Task: failed to allocate PID 1 files table");
    vfs.initTaskFdTable(&ft.entries);
    t0.files = ft;
    t0.fd_table = &ft.entries;
    current_task_idx = idx;
    percpu.setCurrentTaskIndex(idx);
    next_pid.store(2, .seq_cst);
    activateTask(idx);
    hal.cpu.restoreFpuState(&t0.fpu_state);
    return t0;
}

pub fn saveTaskFpuState(idx: usize) void {
    if (idx == percpu.IDLE_TASK_IDX) return;
    if (getTaskAt(idx)) |t| {
        hal.cpu.saveFpuState(&t.fpu_state);
    }
}

pub fn activateTask(next_idx: usize) void {
    const cpu = percpu.current();
    const smp = sched.isSmpEnabled();
    var switched_on_up = false;
    if (!smp) {
        const prev_idx = currentTaskIndex();
        if (prev_idx != next_idx) {
            switched_on_up = true;
            if (prev_idx != percpu.IDLE_TASK_IDX) {
                if (getTaskAt(prev_idx)) |prev| {
                    hal.cpu.saveFpuState(&prev.fpu_state);
                    prev.on_cpu.store(-1, .release);
                }
            }
        }
    }
    if (cpu.cpu_id == 0) {
        current_task_idx = next_idx;
    }
    percpu.setCurrentTaskIndex(next_idx);
    cpu.quantum_remaining = PREEMPT_QUANTUM_TICKS;
    cpu.need_resched = 0;

    const t = task_slots.items[next_idx].?;
    if (!smp) {
        t.on_cpu.store(@intCast(cpu.cpu_id), .release);
    }
    storeState(t, .RUNNING);
    syscall_arch.setKernelRsp(t.kernel_stack_top);
    vmm.loadCr3(t.pml4_phys);
    hal.cpu.setTlsBase(t.fs_base);
    if (smp or switched_on_up) {
        hal.cpu.restoreFpuState(&t.fpu_state);
    }
}

pub fn forkCurrentTask(frame: *SyscallFrame) ?usize {
    const parent = currentTask();

    var child_as_idx: ?usize = null;
    var child_pml4: usize = 0;
    if (parent.as_idx) |p_as| {
        const c_as = vma.cloneCow(p_as) orelse return null;
        child_as_idx = c_as;
        child_pml4 = vma.get(c_as).?.pml4_phys;
    } else {
        child_pml4 = vmm.cloneUserPml4Cow(parent.pml4_phys) orelse return null;
    }

    const child_files = cloneFilesTable(parent.fd_table) orelse return null;

    const child_idx = allocTaskSlot() orelse {
        for (&child_files.entries) |*e| {
            if (e.kind == .UNUSED) continue;
            if (e.ops) |fops| {
                if (fops.close(e)) |peer_idx| wakeSocketReadWaiters(peer_idx);
            } else {
                closeLegacyFd(e);
            }
            e.* = .{};
        }
        heap.allocator().destroy(child_files);
        if (child_as_idx) |c_as| {
            vma.release(c_as);
        } else {
            vmm.destroyUserPml4(child_pml4);
        }
        return null;
    };

    const child = task_slots.items[child_idx].?;
    const child_stack_base = child.kernel_stack_base;
    const child_stack_top = child.kernel_stack_top;

    const assigned_pid = next_pid.fetchAdd(1, .monotonic);
    const child_pid_ns = parent.pid_ns_for_children;
    sec_ns.retainUts(parent.uts_ns_idx);
    sec_ns.retainPidNs(child_pid_ns);
    sec_ns.retainMntNs(parent.mnt_ns_idx);
    sec_policy.retain(parent.policy_idx);
    const child_vpid: usize = if (child_pid_ns == sec_ns.ROOT_NS_IDX) assigned_pid else sec_ns.allocVpid(child_pid_ns, assigned_pid);
    const child_vparent_pid: usize = if (child_pid_ns != parent.pid_ns_idx) 0 else parent.visiblePid();

    hal.cpu.saveFpuState(&parent.fpu_state);

    child.* = .{
        .pid = assigned_pid,
        .tgid = assigned_pid,
        .parent_pid = parent.pid,
        .pgid = parent.pgid,
        .is_thread = false,
        .state = .UNUSED,
        .on_cpu = .init(@intCast(percpu.currentCpuId())),
        .cpu_affinity_mask = parent.cpu_affinity_mask,
        .last_cpu = parent.last_cpu,
        .pml4_phys = child_pml4,
        .as_idx = child_as_idx,
        .kernel_stack_base = child_stack_base,
        .kernel_stack_top = child_stack_top,
        .saved_trap_frame = null,
        .fs_base = parent.fs_base,
        .fpu_state = parent.fpu_state,
        .initial_brk = parent.initial_brk,
        .current_brk = parent.current_brk,
        .next_mmap_vaddr = parent.next_mmap_vaddr,
        .cwd_buf = parent.cwd_buf,
        .cwd_len = parent.cwd_len,
        .comm_buf = parent.comm_buf,
        .comm_len = parent.comm_len,
        .exe_path_buf = parent.exe_path_buf,
        .exe_path_len = parent.exe_path_len,
        .cmdline_buf = parent.cmdline_buf,
        .cmdline_len = parent.cmdline_len,
        .files = child_files,
        .fd_table = &child_files.entries,
        .cred = parent.cred,
        .uts_ns_idx = parent.uts_ns_idx,
        .pid_ns_idx = child_pid_ns,
        .pid_ns_for_children = child_pid_ns,
        .mnt_ns_idx = parent.mnt_ns_idx,
        .vpid = child_vpid,
        .vparent_pid = child_vparent_pid,
        .policy_idx = parent.policy_idx,
        .ctty_pty_idx = parent.ctty_pty_idx,
        .umask = parent.umask,
        .sid = parent.sid,
        .altstack = parent.altstack,
        .root_prefix_buf = parent.root_prefix_buf,
        .root_prefix_len = parent.root_prefix_len,
        .sigactions = parent.sigactions,
        .sig_mask = parent.sig_mask,
        .pending_signals = 0,
        .in_signal_handler = false,
        .last_sigframe_vaddr = 0,
        .alarm_wake_tick = 0,
        .itimer_interval_ticks = 0,
    };

    const child_frame_ptr = @as(*SyscallFrame, @ptrFromInt(child_stack_top - @sizeOf(SyscallFrame)));
    child_frame_ptr.* = frame.*;
    child_frame_ptr.rax = 0; // Fork return in child = 0
    child.saved_frame = child_frame_ptr;

    storeState(child, .READY);
    child.on_cpu.store(-1, .seq_cst);
    if (sched.isSmpEnabled()) {
        sched.enqueueTask(child_idx, percpu.currentCpuId());
    }
    return child_idx;
}

pub fn cloneCurrentTask(
    parent_frame: *SyscallFrame,
    flags: usize,
    child_stack: usize,
    ptid_ptr: usize,
    ctid_ptr: usize,
    newtls: usize,
) ?usize {
    const parent = currentTask();

    const is_vm_shared = (flags & 0x0100) != 0; // CLONE_VM
    const is_files_shared = (flags & 0x0400) != 0; // CLONE_FILES
    const is_thread_flag = (flags & 0x0001_0000) != 0; // CLONE_THREAD
    const is_new_mnt = (flags & 0x0002_0000) != 0; // CLONE_NEWNS
    const is_settls = (flags & 0x0008_0000) != 0; // CLONE_SETTLS
    const is_parent_settid = (flags & 0x0010_0000) != 0; // CLONE_PARENT_SETTID
    const is_child_cleartid = (flags & 0x0020_0000) != 0; // CLONE_CHILD_CLEARTID
    const is_child_settid = (flags & 0x0100_0000) != 0; // CLONE_CHILD_SETTID
    const is_new_uts = (flags & 0x0400_0000) != 0; // CLONE_NEWUTS
    const is_new_pid = (flags & 0x2000_0000) != 0; // CLONE_NEWPID

    var child_as_idx: ?usize = null;
    var child_pml4: usize = 0;
    if (is_vm_shared) {
        child_pml4 = parent.pml4_phys;
        if (parent.as_idx) |p_as| {
            vma.retain(p_as);
            child_as_idx = p_as;
        }
    } else if (parent.as_idx) |p_as| {
        const c_as = vma.cloneCow(p_as) orelse return null;
        child_as_idx = c_as;
        child_pml4 = vma.get(c_as).?.pml4_phys;
    } else {
        child_pml4 = vmm.cloneUserPml4Cow(parent.pml4_phys) orelse return null;
    }

    const child_idx = allocTaskSlot() orelse {
        if (child_as_idx) |c_as| {
            vma.release(c_as);
        } else if (!is_vm_shared) {
            vmm.destroyUserPml4(child_pml4);
        }
        return null;
    };

    const child = task_slots.items[child_idx].?;
    const child_stack_base = child.kernel_stack_base;
    const child_stack_top = child.kernel_stack_top;

    const child_uts_ns: usize = if (is_new_uts) blk: {
        break :blk sec_ns.cloneUts(parent.uts_ns_idx) orelse {
            if (child_as_idx) |c_as| {
                vma.release(c_as);
            } else if (!is_vm_shared) {
                vmm.destroyUserPml4(child_pml4);
            }
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
    } else blk: {
        sec_ns.retainUts(parent.uts_ns_idx);
        break :blk parent.uts_ns_idx;
    };

    const child_pid_ns: usize = if (is_new_pid) blk: {
        break :blk sec_ns.createChildPidNs(parent.pid_ns_idx) orelse {
            sec_ns.releaseUts(child_uts_ns);
            if (child_as_idx) |c_as| {
                vma.release(c_as);
            } else if (!is_vm_shared) {
                vmm.destroyUserPml4(child_pml4);
            }
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
    } else blk: {
        sec_ns.retainPidNs(parent.pid_ns_for_children);
        break :blk parent.pid_ns_for_children;
    };

    const child_mnt_ns: usize = if (is_new_mnt) blk: {
        break :blk sec_ns.cloneMntNs(parent.mnt_ns_idx) orelse {
            sec_ns.releasePidNs(child_pid_ns);
            sec_ns.releaseUts(child_uts_ns);
            if (child_as_idx) |c_as| {
                vma.release(c_as);
            } else if (!is_vm_shared) {
                vmm.destroyUserPml4(child_pml4);
            }
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
    } else blk: {
        sec_ns.retainMntNs(parent.mnt_ns_idx);
        break :blk parent.mnt_ns_idx;
    };

    sec_policy.retain(parent.policy_idx);

    const assigned_pid = next_pid.fetchAdd(1, .monotonic);
    const child_vpid: usize = if (child_pid_ns == sec_ns.ROOT_NS_IDX) assigned_pid else sec_ns.allocVpid(child_pid_ns, assigned_pid);
    const child_vparent_pid: usize = if (child_pid_ns != parent.pid_ns_idx)
        0
    else if (is_thread_flag)
        parent.vparent_pid
    else
        parent.visiblePid();

    hal.cpu.saveFpuState(&parent.fpu_state);

    child.* = .{
        .pid = assigned_pid,
        .tgid = if (is_thread_flag) parent.tgid else assigned_pid,
        .parent_pid = if (is_thread_flag) parent.parent_pid else parent.pid,
        .pgid = parent.pgid,
        .is_thread = is_thread_flag,
        .state = .UNUSED,
        .on_cpu = .init(@intCast(percpu.currentCpuId())),
        .cpu_affinity_mask = parent.cpu_affinity_mask,
        .last_cpu = parent.last_cpu,
        .pml4_phys = child_pml4,
        .as_idx = child_as_idx,
        .kernel_stack_base = child_stack_base,
        .kernel_stack_top = child_stack_top,
        .saved_trap_frame = null,
        .fs_base = if (is_settls) @intCast(newtls) else parent.fs_base,
        .fpu_state = parent.fpu_state,
        .initial_brk = parent.initial_brk,
        .current_brk = parent.current_brk,
        .next_mmap_vaddr = parent.next_mmap_vaddr,
        .clear_child_tid = if (is_child_cleartid) ctid_ptr else 0,
        .cwd_buf = parent.cwd_buf,
        .cwd_len = parent.cwd_len,
        .comm_buf = parent.comm_buf,
        .comm_len = parent.comm_len,
        .exe_path_buf = parent.exe_path_buf,
        .exe_path_len = parent.exe_path_len,
        .cmdline_buf = parent.cmdline_buf,
        .cmdline_len = parent.cmdline_len,
        .cred = parent.cred,
        .uts_ns_idx = child_uts_ns,
        .pid_ns_idx = child_pid_ns,
        .pid_ns_for_children = child_pid_ns,
        .mnt_ns_idx = child_mnt_ns,
        .vpid = child_vpid,
        .vparent_pid = child_vparent_pid,
        .policy_idx = parent.policy_idx,
        .ctty_pty_idx = parent.ctty_pty_idx,
        .umask = parent.umask,
        .sid = parent.sid,
        .altstack = parent.altstack,
        .root_prefix_buf = parent.root_prefix_buf,
        .root_prefix_len = parent.root_prefix_len,
        .sigactions = parent.sigactions,
        .sig_mask = parent.sig_mask,
        .pending_signals = 0,
        .in_signal_handler = false,
        .last_sigframe_vaddr = 0,
        .alarm_wake_tick = 0,
        .itimer_interval_ticks = 0,
    };

    // If CLONE_PARENT_SETTID, write child PID to ptid_ptr
    if (is_parent_settid and ptid_ptr != 0) {
        const ptid_val: usize = if (child_pid_ns == parent.pid_ns_idx) child_vpid else assigned_pid;
        const tid_val: i32 = @intCast(ptid_val);
        uaccess.writeStructIn(i32, parent.pml4_phys, ptid_ptr, &tid_val) catch {
            if (child_as_idx) |c_as| vma.release(c_as);
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
    }

    // If CLONE_CHILD_SETTID, write child PID to ctid_ptr
    if (is_child_settid and ctid_ptr != 0) {
        const tid_val: i32 = @intCast(child_vpid);
        uaccess.writeStructIn(i32, child_pml4, ctid_ptr, &tid_val) catch {
            if (child_as_idx) |c_as| vma.release(c_as);
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
    }

    if (is_files_shared) {
        if (parent.files) |pf| {
            _ = pf.ref_count.fetchAdd(1, .acq_rel);
            child.files = pf;
            child.fd_table = &pf.entries;
        }
    } else {
        const child_files = cloneFilesTable(parent.fd_table) orelse {
            if (child_as_idx) |c_as| {
                vma.release(c_as);
            } else if (!is_vm_shared) {
                vmm.destroyUserPml4(child_pml4);
            }
            child.on_cpu.store(-1, .seq_cst);
            freeTaskSlot(child_idx);
            return null;
        };
        child.files = child_files;
        child.fd_table = &child_files.entries;
    }

    // Set up child's saved frame on child's kernel stack
    const child_frame_ptr = @as(*SyscallFrame, @ptrFromInt(child_stack_top - @sizeOf(SyscallFrame)));
    child_frame_ptr.* = parent_frame.*;
    child_frame_ptr.rax = 0; // Clone return in child = 0
    if (child_stack != 0) {
        child_frame_ptr.user_rsp = child_stack;
    }
    child.saved_frame = child_frame_ptr;

    storeState(child, .READY);
    child.on_cpu.store(-1, .seq_cst);
    if (sched.isSmpEnabled()) {
        sched.enqueueTask(child_idx, percpu.currentCpuId());
    }
    return child_idx;
}

pub fn finalizeZombieTaskLocked(idx: usize, exit_status: i32, term_sig: u32) void {
    const guard = task_table_lock.acquire();
    defer guard.release();
    if (getTaskAt(idx)) |t| {
        t.exit_status = exit_status;
        t.term_sig = term_sig;
        storeState(t, .ZOMBIE);
    }
}

pub fn tryClaimFallbackReadyTask(cpu_id: usize) ?usize {
    const my_bit = @as(u64, 1) << @intCast(cpu_id);
    const guard = task_table_lock.acquire();
    defer guard.release();
    for (task_slots.items, 0..) |slot_opt, idx| {
        const t = slot_opt orelse continue;
        if (t.state != .READY) continue;
        if ((t.cpu_affinity_mask & my_bit) == 0) continue;
        if (t.on_cpu.cmpxchgStrong(-1, @intCast(cpu_id), .acq_rel, .acquire) == null) {
            if (t.state == .READY) {
                return idx;
            }
            t.on_cpu.store(-1, .release);
        }
    }
    return null;
}

pub const WaitCheckResult = union(enum) {
    zombie_idx: usize,
    no_children: void,
    would_block: void,
    blocked: void,
    retry_spin: void,
};

pub fn findZombieOrWait(parent_pid: usize, cur_idx: usize, target_pid: isize, wnohang: bool) WaitCheckResult {
    const guard = task_table_lock.acquire();
    defer guard.release();

    const parent_ns = if (getTaskAt(cur_idx)) |pt| pt.pid_ns_idx else sec_ns.ROOT_NS_IDX;
    var has_children = false;
    var saw_dying_zombie = false;

    for (task_slots.items, 0..) |slot_opt, i| {
        const t = slot_opt orelse continue;
        if (t.parent_pid == parent_pid and t.state.isAlive()) {
            const match_pid = if (t.pid_ns_idx == parent_ns) t.visiblePid() else t.pid;
            if (target_pid == -1 or target_pid == @as(isize, @intCast(match_pid))) {
                has_children = true;
                if (t.state == .ZOMBIE) {
                    if (t.on_cpu.load(.acquire) == -1) {
                        return .{ .zombie_idx = i };
                    }
                    saw_dying_zombie = true;
                }
            }
        }
    }

    if (saw_dying_zombie) return .retry_spin;
    if (!has_children) return .no_children;
    if (wnohang) return .would_block;

    if (getTaskAt(cur_idx)) |cur_t| {
        cur_t.wait_target_pid = target_pid;
        storeState(cur_t, .WAITING_CHILD);
    }
    return .blocked;
}

pub fn switchToTaskAfterRelease(next_idx: usize, deferred_as: ?usize) noreturn {
    hal.irq.disable();
    activateTask(next_idx);
    if (deferred_as) |idx| {
        vma.release(idx);
    }
    const next = getTaskAt(next_idx).?;
    if (next.saved_trap_frame) |tf| {
        next.saved_trap_frame = null;
        if (signal.deliverPendingSignalsToTrap(tf)) |exit_sf| {
            syscall_arch.resumeSyscallFrame(exit_sf);
        }
        syscall_arch.resumeTrapFrame(tf);
    }
    const next_sf = signal.deliverPendingSignals(next.saved_frame);
    syscall_arch.resumeSyscallFrame(next_sf);
}

pub fn switchToTask(next_idx: usize) noreturn {
    switchToTaskAfterRelease(next_idx, null);
}

pub fn preemptCurrentTask(frame: *idt.TrapFrame) noreturn {
    const cur_idx = currentTaskIndex();
    const cur = getTaskAt(cur_idx).?;
    cur.saved_trap_frame = frame;
    if (sched.isSmpEnabled()) {
        sched.preemptAndSwitch(cur_idx);
    }
    cur.state = .READY;
    const next_idx = scheduleNextReady() orelse cur_idx;
    switchToTask(next_idx);
}

pub fn yieldCurrentTask(frame: *SyscallFrame) *SyscallFrame {
    frame.rax = 0;
    const cur_idx = currentTaskIndex();
    if (sched.isSmpEnabled()) {
        const cur = getTaskAt(cur_idx).?;
        const my_bit = @as(u64, 1) << @intCast(percpu.currentCpuId());
        const must_migrate = (cur.cpu_affinity_mask & my_bit) == 0;
        if (must_migrate or scheduleNextReady() != null) {
            cur.saved_frame = frame;
            cur.saved_trap_frame = null;
            if (must_migrate) {
                sched.migrateAndSwitch(cur_idx);
            } else {
                sched.yieldAndSwitch(cur_idx);
            }
        }
        return frame;
    }
    if (scheduleNextReady()) |next_idx| {
        if (next_idx != cur_idx) {
            const cur = getTaskAt(cur_idx).?;
            cur.saved_frame = frame;
            cur.saved_trap_frame = null;
            cur.state = .READY;
            switchToTask(next_idx);
        }
    }
    return frame;
}

pub fn exitCurrentTask(exit_status: i32) noreturn {
    const cur_idx = currentTaskIndex();
    const cur = getTaskAt(cur_idx).?;
    cur.saved_trap_frame = null;
    cur.closeAllFds();

    if (sched.isSmpEnabled()) {
        sched.exitZombieAndSwitch(cur_idx, exit_status, cur.term_sig);
    }

    cur.state = .ZOMBIE;
    cur.exit_status = exit_status;
    wakeParentIfWaiting(cur.parent_pid);
    if (getTaskByPid(cur.parent_pid)) |parent| {
        signal.sendSignalToTask(parent, signal.SIGCHLD);
    }
    const next_idx = scheduleNextOrWait();
    switchToTask(next_idx);
}

pub fn terminateCurrentTaskBySignal(sig: usize) noreturn {
    const cur_idx = currentTaskIndex();
    const cur = getTaskAt(cur_idx).?;
    cur.saved_trap_frame = null;
    const tgid = if (cur.tgid != 0) cur.tgid else cur.pid;
    const exit_status: i32 = 128 + @as(i32, @intCast(sig));
    var deferred_as: ?usize = null;
    var leader_task: ?*Task = null;

    for (task_slots.items, 0..) |slot_opt, idx| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and (t.tgid == tgid or t.pid == tgid)) {
            t.closeAllFds();
            if (t.pid != tgid) {
                if (sched.isSmpEnabled() and idx != cur_idx) {
                    sched.removeFromAllQueues(idx);
                }
                const sib_as = t.as_idx;
                t.as_idx = null;
                t.pml4_phys = 0;
                t.pid = 0;
                if (t == cur) {
                    deferred_as = sib_as;
                    if (!sched.isSmpEnabled()) {
                        t.state = .DEAD_THREAD;
                    }
                } else {
                    t.state = .DEAD_THREAD;
                    if (sib_as) |as_i| {
                        vma.release(as_i);
                    }
                }
            } else {
                leader_task = t;
            }
        }
    }

    if (sched.isSmpEnabled()) {
        if (cur.pid != tgid) {
            if (leader_task) |leader| {
                const l_idx = findSlotIndex(leader).?;
                finalizeZombieTaskLocked(l_idx, exit_status, @intCast(sig));
                wakeParentIfWaiting(leader.parent_pid);
                if (getTaskByPid(leader.parent_pid)) |parent| {
                    signal.sendSignalToTask(parent, signal.SIGCHLD);
                }
            }
            sched.exitDeadThreadAndSwitch(cur_idx, deferred_as);
        }
        sched.exitZombieAndSwitch(cur_idx, exit_status, @intCast(sig));
    }

    const zombie = leader_task orelse cur;
    zombie.state = .ZOMBIE;
    zombie.term_sig = @intCast(sig);
    zombie.exit_status = exit_status;
    wakeParentIfWaiting(zombie.parent_pid);
    if (getTaskByPid(zombie.parent_pid)) |parent| {
        signal.sendSignalToTask(parent, signal.SIGCHLD);
    }

    const next_idx = scheduleNextOrWait();
    switchToTaskAfterRelease(next_idx, deferred_as);
}

pub fn acquireTaskTableLock() spinlock.IrqGuard {
    return task_table_lock.acquire();
}

pub fn finishWakeIndices(ids: []const usize) void {
    finishWakeList(ids);
}

fn finishWakeList(ids: []const usize) void {
    if (!sched.isSmpEnabled()) return;
    for (ids) |idx| {
        if (getTaskAt(idx)) |t| {
            // Dekker check: if off-CPU, enqueue now; if still on_cpu, schedContinueOnStack sees READY
            if (t.on_cpu.load(.seq_cst) == -1) {
                sched.enqueueTask(idx, t.last_cpu);
            }
        }
    }
}

pub fn wakeTaskByIndex(idx: usize) void {
    var woke = false;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        if (getTaskAt(idx)) |t| {
            if (t.state.isBlocked()) {
                storeState(t, .READY);
                woke = true;
            }
        }
    }
    if (woke) {
        const single = [_]usize{idx};
        finishWakeList(&single);
    }
}

pub fn wakeFutexTaskByIndexBitset(idx: usize, paddr: usize, bitset: u32) bool {
    var woke = false;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        if (getTaskAt(idx)) |t| {
            if (t.state == .WAITING_FUTEX and t.wait_futex_paddr == paddr and (t.wait_futex_bitset & bitset) != 0) {
                storeState(t, .READY);
                t.wait_futex_paddr = 0;
                t.wait_futex_bitset = 0xFFFF_FFFF;
                t.futex_has_deadline = false;
                t.futex_deadline_ns = 0;
                t.futex_timed_out = false;
                if (t.futex_wait_frame) |wf| {
                    wf.rax = 0;
                    t.futex_wait_frame = null;
                }
                woke = true;
            }
        }
    }
    if (woke) {
        const single = [_]usize{idx};
        finishWakeList(&single);
    }
    return woke;
}

pub fn wakeFutexTaskByIndex(idx: usize, paddr: usize) bool {
    return wakeFutexTaskByIndexBitset(idx, paddr, 0xFFFF_FFFF);
}

pub fn wakeFutexWaitersFallbackBitset(paddr: usize, max_wake: usize, bitset: u32) usize {
    if (max_wake == 0 or bitset == 0) return 0;
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_FUTEX and t.wait_futex_paddr == paddr and (t.wait_futex_bitset & bitset) != 0) {
                storeState(t, .READY);
                t.wait_futex_paddr = 0;
                t.wait_futex_bitset = 0xFFFF_FFFF;
                t.futex_has_deadline = false;
                t.futex_deadline_ns = 0;
                t.futex_timed_out = false;
                if (t.futex_wait_frame) |wf| {
                    wf.rax = 0;
                    t.futex_wait_frame = null;
                }
                batch[count] = idx;
                count += 1;
                if (count >= max_wake or count == batch.len) break;
            }
        }
    }
    finishWakeList(batch[0..count]);
    return count;
}

pub fn wakeFutexWaitersFallback(paddr: usize, max_wake: usize) usize {
    return wakeFutexWaitersFallbackBitset(paddr, max_wake, 0xFFFF_FFFF);
}

pub fn wakeParentIfWaiting(parent_pid: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.pid == parent_pid and t.state == .WAITING_CHILD) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn wakePipeWaiters(pipe_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if ((t.state == .WAITING_PIPE_READ or t.state == .WAITING_PIPE_WRITE) and t.wait_pipe_idx == pipe_idx) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn wakePtyWaiters(pty_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_PTY and t.wait_pty_idx == pty_idx) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn tickSleepWaiters() void {
    const timer = @import("../drivers/timer.zig");
    wakeSleepingTasks(timer.getTicks());
}

pub fn wakeSleepingTasks(now_ticks: u64) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            const wake_sleep = t.state == .WAITING_SLEEP and
                (now_ticks >= t.wake_tick or now_ticks >= t.sleep_wake_tick);
            const wake_poll = (t.state == .WAITING_POLL or t.state == .WAITING_EPOLL) and
                t.poll_has_deadline and now_ticks >= t.poll_deadline_tick;
            if (wake_sleep or wake_poll) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
    @import("futex.zig").expireTimedOutWaiters(@import("../drivers/clock.zig").nowMonotonicNs());
}

pub fn wakeTtyWaiters() void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_TTY) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn wakeSocketReadWaiters(sock_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (loadState(t) == .WAITING_SOCK_READ and t.wait_sock_idx == sock_idx) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
    wakePollAndEpollWaiters();
}

pub fn wakeSocketAcceptWaiters(sock_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (loadState(t) == .WAITING_SOCK_ACCEPT and t.wait_sock_idx == sock_idx) {
                storeState(t, .READY);
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
    wakePollAndEpollWaiters();
}

pub fn wakePollAndEpollWaiters() void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_EPOLL or t.state == .WAITING_POLL) {
                storeState(t, .READY);
                t.wait_epoll_idx = 0;
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn wakeEpollWaiters() void {
    wakePollAndEpollWaiters();
}

pub fn wakeEventfdWaiters(efd_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if ((t.state == .WAITING_EVENTFD_READ or t.state == .WAITING_EVENTFD_WRITE) and t.wait_efd_idx == efd_idx) {
                storeState(t, .READY);
                t.wait_efd_idx = 0;
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn wakeTimerfdWaiters(tfd_idx: usize) void {
    var batch: [64]usize = undefined;
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items, 0..) |slot_opt, idx| {
            const t = slot_opt orelse continue;
            if (t.state == .WAITING_TIMERFD and t.wait_tfd_idx == tfd_idx) {
                storeState(t, .READY);
                t.wait_tfd_idx = 0;
                if (count < batch.len) {
                    batch[count] = idx;
                    count += 1;
                }
            }
        }
    }
    finishWakeList(batch[0..count]);
}

pub fn checkAlarmTimers(now_ticks: u64) void {
    var expired: [32]?*Task = @splat(null);
    var count: usize = 0;
    {
        const guard = task_table_lock.acquire();
        defer guard.release();
        for (task_slots.items) |slot_opt| {
            const t = slot_opt orelse continue;
            if (t.state.isAlive() and t.alarm_wake_tick > 0 and now_ticks >= t.alarm_wake_tick) {
                if (t.itimer_interval_ticks > 0) {
                    t.alarm_wake_tick = now_ticks + t.itimer_interval_ticks;
                } else {
                    t.alarm_wake_tick = 0;
                }
                if (count < expired.len) {
                    expired[count] = t;
                    count += 1;
                }
            }
        }
    }
    for (expired[0..count]) |t_opt| {
        if (t_opt) |t| {
            signal.sendSignalToTask(t, signal.SIGALRM);
        }
    }
}

pub fn scheduleNextReady() ?usize {
    const my_bit = @as(u64, 1) << @intCast(percpu.currentCpuId());
    const guard = task_table_lock.acquire();
    defer guard.release();
    const n = task_slots.items.len;
    if (n == 0) return null;
    const cur = currentTaskIndex();
    const start = if (cur == percpu.IDLE_TASK_IDX) 0 else (cur + 1) % n;
    for (0..n) |i| {
        const idx = (start + i) % n;
        if (task_slots.items[idx]) |t| {
            if (t.state == .READY and (!sched.isSmpEnabled() or ((t.cpu_affinity_mask & my_bit) != 0 and t.on_cpu.load(.acquire) == -1))) {
                return idx;
            }
        }
    }
    return null;
}

pub fn scheduleNextOrWait() usize {
    const timer = @import("../drivers/timer.zig");
    const tty = @import("../drivers/tty.zig");
    while (true) {
        reapDeadThreads();
        const now = timer.getTicks();
        checkAlarmTimers(now);
        wakeSleepingTasks(now);
        @import("../fs/timerfd.zig").tickAll(now);
        if (tty.hasReadableData()) {
            wakeTtyWaiters();
        }

        if (scheduleNextReady()) |next_idx| {
            return next_idx;
        }

        const cur_idx = currentTaskIndex();
        if (cur_idx != percpu.IDLE_TASK_IDX) {
            if (getTaskAt(cur_idx)) |cur_t| {
                if (cur_t.state == .RUNNING) {
                    return cur_idx;
                }
            }
        }

        timer.waitForNextTick();
    }
}

test "Task fpu_state alignment and DEFAULT_FPU_STATE layout" {
    try std.testing.expect(@alignOf(Task) >= 16);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Task, "fpu_state") % 16);
    try std.testing.expectEqual(@as(usize, 512), DEFAULT_FPU_STATE.len);
    try std.testing.expectEqual(@as(u16, 0x037F), std.mem.readInt(u16, DEFAULT_FPU_STATE[0..2], .little));
    try std.testing.expectEqual(@as(u32, 0x1F80), std.mem.readInt(u32, DEFAULT_FPU_STATE[24..28], .little));
}
