// Linux personality process lifecycle, execution, credentials, and CPU syscalls.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const hal = @import("../../arch/hal.zig");
const io = hal.platform;
const percpu = hal.percpu;
const syscall_arch = hal.syscall;
const SyscallFrame = syscall_arch.SyscallFrame;
const uaccess = @import("../../mm/uaccess.zig");
const pmm = @import("../../mm/pmm.zig");
const vmm = @import("../../mm/vmm.zig");
const vma = @import("../../mm/vma.zig");
const serial = @import("../../drivers/serial.zig");
const timer = @import("../../drivers/timer.zig");
const vfs = @import("../../fs/vfs.zig");
const ops = @import("../../fs/ops.zig");
const ext2 = @import("../../fs/ext2.zig");
const virtiofs = @import("../../fs/virtiofs.zig");
const elf = @import("../../proc/elf.zig");
const task = @import("../../proc/task.zig");
const sched = @import("../../proc/sched.zig");
const futex = @import("../../proc/futex.zig");
const signal = @import("../../proc/signal.zig");
const chacha20 = @import("../../crypto/chacha20.zig");
const sec_domain = @import("../../security/domain.zig");
const sec_ns = @import("../../security/ns.zig");
const sys_mm = @import("sys_mm.zig");

pub const MSR_FS_BASE: u32 = syscall_arch.MSR_FS_BASE;

var current_test_name: []const u8 = "TASK-004";

pub fn setCurrentTestName(name: []const u8) void {
    current_test_name = name;
}

pub fn getCurrentTestName() []const u8 {
    return current_test_name;
}

fn copyFixed(dst: []u8, src: []const u8) void {
    const n = @min(dst.len - 1, src.len);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
}

fn clearChildTid(t: *task.Task) void {
    if (t.clear_child_tid == 0) return;
    const tid_vaddr = t.clear_child_tid;
    const zero: i32 = 0;
    uaccess.writeStructIn(i32, t.pml4_phys, tid_vaddr, &zero) catch {};
    if (vmm.translate(t.pml4_phys, tid_vaddr)) |pa| {
        _ = futex.wakeByPaddr(pa, 1);
    }
    t.clear_child_tid = 0;
}

noinline fn handleExit(status: usize) linux.SyscallOutcome {
    const cur = task.currentTask();
    if (cur.is_thread) {
        clearChildTid(cur);
        cur.closeAllFds();
        const dead_as = cur.as_idx;
        cur.as_idx = null;
        cur.pml4_phys = 0;
        cur.saved_trap_frame = null;
        if (sched.isSmpEnabled()) {
            sched.exitDeadThreadAndSwitch(task.currentTaskIndex(), dead_as);
        }
        cur.state = .DEAD_THREAD;
        cur.pid = 0;
        const next_idx = task.scheduleNextOrWait();
        task.switchToTaskAfterRelease(next_idx, dead_as);
    }
    clearChildTid(cur);
    serial.print("[TINUX_SYSCALL] sys_exit({d}) received from Ring 3\n", .{status});
    if (cur.pid == 1) {
        if (status == 0) {
            serial.print("[TINUX_TEST] PASS: {s}\n", .{current_test_name});
            io.qemuExitSuccess();
        } else {
            serial.print("[TINUX_TEST] FAIL: {s} (exit status {d})\n", .{ current_test_name, status });
            io.qemuExitFailure();
        }
    }
    task.exitCurrentTask(@intCast(status));
}

noinline fn handleExitGroup(status: usize) linux.SyscallOutcome {
    const cur = task.currentTask();
    const tgid = if (cur.tgid != 0) cur.tgid else cur.pid;
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and (t.tgid == tgid or t.pid == tgid)) {
            if (sched.isSmpEnabled() and t != cur) {
                if (task.findSlotIndex(t)) |idx| {
                    sched.removeFromAllQueues(idx);
                }
                if (t.on_cpu.load(.acquire) != -1 and t.state == .RUNNING) {
                    continue;
                }
            }
            clearChildTid(t);
            t.closeAllFds();
            if (t.pid != tgid and t != cur) {
                const sib_as = t.as_idx;
                t.as_idx = null;
                t.pml4_phys = 0;
                t.saved_trap_frame = null;
                t.state = .DEAD_THREAD;
                t.pid = 0;
                if (sib_as) |idx| {
                    vma.release(idx);
                }
            }
        }
    }
    serial.print("[TINUX_SYSCALL] sys_exit({d}) received from Ring 3\n", .{status});
    if (cur.pid == 1 or tgid == 1) {
        if (status == 0) {
            serial.print("[TINUX_TEST] PASS: {s}\n", .{current_test_name});
            io.qemuExitSuccess();
        } else {
            serial.print("[TINUX_TEST] FAIL: {s} (exit status {d})\n", .{ current_test_name, status });
            io.qemuExitFailure();
        }
    }
    if (cur.pid != tgid) {
        const cur_as = cur.as_idx;
        cur.as_idx = null;
        cur.pml4_phys = 0;
        cur.saved_trap_frame = null;
        if (task.getTaskByPid(tgid)) |leader| {
            leader.state = .ZOMBIE;
            leader.exit_status = @intCast(status);
            task.wakeParentIfWaiting(leader.parent_pid);
            if (task.getTaskByPid(leader.parent_pid)) |parent| {
                signal.sendSignalToTask(parent, signal.SIGCHLD);
            }
        }
        if (sched.isSmpEnabled()) {
            sched.exitDeadThreadAndSwitch(task.currentTaskIndex(), cur_as);
        }
        cur.state = .DEAD_THREAD;
        cur.pid = 0;
        const next_idx = task.scheduleNextOrWait();
        task.switchToTaskAfterRelease(next_idx, cur_as);
    }
    task.exitCurrentTask(@intCast(status));
}

const ExecFileHandle = union(enum) {
    rootfs: []const u8,
    ext2_file: struct { entry: vfs.FdEntry, size: usize },
    virtiofs_file: struct { entry: vfs.FdEntry, size: usize },

    fn close(self: *ExecFileHandle) void {
        switch (self.*) {
            .rootfs => {},
            .ext2_file => |*ef| {
                _ = ext2.EXT2_FILE_OPS.close(&ef.entry);
            },
            .virtiofs_file => |*vf| {
                _ = virtiofs.VIRTIOFS_FILE_OPS.close(&vf.entry);
            },
        }
    }

    fn readAt(self: *ExecFileHandle, offset: usize, dst: []u8) bool {
        switch (self.*) {
            .rootfs => |bytes| {
                if (offset > bytes.len or dst.len > bytes.len - offset) return false;
                @memcpy(dst, bytes[offset .. offset + dst.len]);
                return true;
            },
            .ext2_file => |*ef| {
                return readFileOpsExact(&ext2.EXT2_FILE_OPS, &ef.entry, offset, dst);
            },
            .virtiofs_file => |*vf| {
                return readFileOpsExact(&virtiofs.VIRTIOFS_FILE_OPS, &vf.entry, offset, dst);
            },
        }
    }

    fn len(self: *const ExecFileHandle) usize {
        return switch (self.*) {
            .rootfs => |bytes| bytes.len,
            .ext2_file => |ef| ef.size,
            .virtiofs_file => |vf| vf.size,
        };
    }

    fn readPrefix(self: *ExecFileHandle, dst: []u8) usize {
        const n = @min(dst.len, self.len());
        if (n == 0) return 0;
        if (!self.readAt(0, dst[0..n])) return 0;
        return n;
    }
};

fn readFileOpsExact(fops: *const ops.FileOps, entry: *const vfs.FdEntry, offset: usize, dst: []u8) bool {
    var done: usize = 0;
    while (done < dst.len) {
        switch (fops.pread(entry, dst[done..], offset + done)) {
            .bytes => |n| {
                if (n == 0) return false;
                done += n;
            },
            else => return false,
        }
    }
    return true;
}

fn execSourceReadAt(ctx: *anyopaque, offset: usize, dst: []u8) bool {
    const h: *ExecFileHandle = @ptrCast(@alignCast(ctx));
    return h.readAt(offset, dst);
}

fn openExecTarget(cur_task: *task.Task, raw_path: []const u8, resolved_out: *[vfs.MAX_PATH_LEN]u8, resolved_len_out: *usize) errno_mod.Errno!ExecFileHandle {
    var chroot_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    var priv_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
    const resolved = vfs.resolveTaskPath(cur_task.cwd(), raw_path, resolved_out);
    resolved_len_out.* = resolved.len;
    const after_chroot = sec_ns.applyChrootPrefix(cur_task.rootPrefix(), resolved, &chroot_buf);
    const effective = if (sec_ns.resolvePrivateMount(cur_task.mnt_ns_idx, after_chroot, &priv_buf)) |pm|
        pm.path
    else
        after_chroot;

    const ex_rel = ext2.stripMountPrefix(effective);
    const vf_rel = virtiofs.stripMountPrefix(effective);
    const use_virtiofs = (vf_rel != null) and (ex_rel == null or virtiofs.mountPrefix().len >= ext2.mountPrefix().len);

    if (use_virtiofs) {
        const res = try virtiofs.openFromDir(null, vf_rel.?, vfs.O_RDONLY, 0);
        var entry = vfs.FdEntry{ .kind = .VIRTIOFS_FILE, .node_idx = res.handle_idx, .ops = &virtiofs.VIRTIOFS_FILE_OPS };
        var st: linux.LinuxStat = .{};
        virtiofs.VIRTIOFS_FILE_OPS.stat(&entry, &st) catch |err| {
            _ = virtiofs.VIRTIOFS_FILE_OPS.close(&entry);
            return err;
        };
        if ((st.st_mode & vfs.S_IFMT) == vfs.S_IFDIR) {
            _ = virtiofs.VIRTIOFS_FILE_OPS.close(&entry);
            return errno_mod.Errno.EACCES;
        }
        return .{ .virtiofs_file = .{ .entry = entry, .size = if (st.st_size > 0) @intCast(st.st_size) else 0 } };
    } else if (ex_rel) |rel| {
        const res = try ext2.openFromDir(null, rel, vfs.O_RDONLY, 0);
        var entry = vfs.FdEntry{ .kind = .EXT2_FILE, .node_idx = res.ino, .ops = &ext2.EXT2_FILE_OPS };
        var st: linux.LinuxStat = .{};
        ext2.EXT2_FILE_OPS.stat(&entry, &st) catch |err| {
            _ = ext2.EXT2_FILE_OPS.close(&entry);
            return err;
        };
        if ((st.st_mode & vfs.S_IFMT) == vfs.S_IFDIR) {
            _ = ext2.EXT2_FILE_OPS.close(&entry);
            return errno_mod.Errno.EACCES;
        }
        return .{ .ext2_file = .{ .entry = entry, .size = if (st.st_size > 0) @intCast(st.st_size) else 0 } };
    }

    const n_idx = try vfs.lookupFollowSymlinks(effective, true);
    const node = vfs.getNode(n_idx);
    if (node.isDir()) return errno_mod.Errno.EACCES;
    return .{ .rootfs = node.slice() };
}

noinline fn handleExecve(frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();

    var init_path_buf: [256]u8 = undefined;
    const initial_path_str = uaccess.copyCString(frame.rdi, &init_path_buf) catch |err| {
        return .{ .ret = errno_mod.toReturn(err) };
    };

    var exec_pool: [8192]u8 = undefined;
    var pool_used: usize = 0;
    var raw_argv_buf: [64][]const u8 = undefined;
    var raw_envp_buf: [64][]const u8 = undefined;
    const argv_slice = uaccess.copyCStringArray(frame.rsi, &raw_argv_buf, &exec_pool, &pool_used) catch |err| {
        return .{ .ret = errno_mod.toReturn(err) };
    };
    const envp_slice = uaccess.copyCStringArray(frame.rdx, &raw_envp_buf, &exec_pool, &pool_used) catch |err| {
        return .{ .ret = errno_mod.toReturn(err) };
    };

    var current_path_str = initial_path_str;
    var interp_argv_storage: [66][]const u8 = undefined;
    var current_argv: []const []const u8 = argv_slice;
    var target_handle: ?ExecFileHandle = null;
    var final_resolved_path: [vfs.MAX_PATH_LEN]u8 = undefined;
    var final_path_len: usize = 0;

    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        var path_buf: [vfs.MAX_PATH_LEN]u8 = undefined;
        var res_len: usize = 0;
        var handle = openExecTarget(cur_task, current_path_str, &path_buf, &res_len) catch |err| {
            return .{ .ret = errno_mod.toReturn(err) };
        };

        var shebang_buf: [256]u8 = undefined;
        const prefix_len = handle.readPrefix(&shebang_buf);
        const data = shebang_buf[0..prefix_len];
        if (data.len >= 2 and data[0] == '#' and data[1] == '!') {
            handle.close();
            var end_line: usize = 2;
            while (end_line < data.len and data[end_line] != '\n' and data[end_line] != '\r') : (end_line += 1) {}
            const line = std.mem.trim(u8, data[2..end_line], " \t");
            if (line.len == 0) {
                return .{ .ret = errno_mod.toReturn(.ENOEXEC) };
            }

            var interp_path: []const u8 = line;
            var opt_arg: ?[]const u8 = null;
            if (std.mem.findAny(u8, line, " \t")) |space_pos| {
                interp_path = line[0..space_pos];
                opt_arg = std.mem.trim(u8, line[space_pos + 1 ..], " \t");
            }

            interp_argv_storage[0] = interp_path;
            var new_argc: usize = 1;
            if (opt_arg) |arg| {
                if (arg.len > 0) {
                    interp_argv_storage[new_argc] = arg;
                    new_argc += 1;
                }
            }
            interp_argv_storage[new_argc] = current_path_str;
            new_argc += 1;
            if (current_argv.len > 1) {
                for (current_argv[1..]) |arg| {
                    if (new_argc < interp_argv_storage.len) {
                        interp_argv_storage[new_argc] = arg;
                        new_argc += 1;
                    }
                }
            }

            current_argv = interp_argv_storage[0..new_argc];
            current_path_str = interp_path;
            continue;
        }

        target_handle = handle;
        @memcpy(final_resolved_path[0..res_len], path_buf[0..res_len]);
        final_path_len = res_len;
        break;
    }

    var exec_handle = target_handle orelse {
        return .{ .ret = errno_mod.toReturn(.ENOEXEC) };
    };
    defer exec_handle.close();

    cur_task.setCmdline(current_argv);
    const new_as_idx = vma.createFresh() orelse {
        return .{ .ret = errno_mod.toReturn(.ENOMEM) };
    };
    const new_as = vma.get(new_as_idx).?;

    const elf_src = elf.ElfSource{
        .ctx = &exec_handle,
        .len = exec_handle.len(),
        .read_at = execSourceReadAt,
    };
    const loaded = elf.loadStaticElfFromSourceIntoAs(new_as, elf_src, current_argv, envp_slice) catch {
        vma.release(new_as_idx);
        return .{ .ret = errno_mod.toReturn(.ENOEXEC) };
    };

    const old_as = cur_task.as_idx;
    cur_task.as_idx = new_as_idx;
    cur_task.pml4_phys = new_as.pml4_phys;
    cur_task.initial_brk = loaded.initial_brk;
    cur_task.current_brk = loaded.initial_brk;
    sys_mm.initial_brk = loaded.initial_brk;
    sys_mm.current_brk = loaded.initial_brk;
    cur_task.next_mmap_vaddr = task.DEFAULT_MMAP_BASE;
    cur_task.fs_base = 0;
    hal.cpu.setTlsBase(0);
    cur_task.fpu_state = task.DEFAULT_FPU_STATE;
    hal.cpu.restoreFpuState(&cur_task.fpu_state);
    vmm.loadCr3(new_as.pml4_phys);
    if (old_as) |idx| {
        vma.release(idx);
    }
    cur_task.setComm(final_resolved_path[0..final_path_len]);
    cur_task.setExePath(final_resolved_path[0..final_path_len]);
    cur_task.closeCloexecFds();

    frame.r15 = 0;
    frame.r14 = 0;
    frame.r13 = 0;
    frame.r12 = 0;
    frame.rbp = 0;
    frame.rbx = 0;
    frame.r9 = 0;
    frame.r8 = 0;
    frame.r10 = 0;
    frame.rdx = 0;
    frame.rsi = 0;
    frame.rdi = 0;
    frame.rax = 0;
    frame.user_rflags = 0x202;
    frame.user_rip = loaded.entry_rip;
    frame.user_rsp = loaded.user_rsp;

    for (&cur_task.sigactions) |*act| {
        if (act.sa_handler > 1) {
            act.sa_handler = signal.SIG_DFL;
            act.sa_restorer = 0;
            act.sa_flags = 0;
            act.sa_mask = 0;
        }
    }
    cur_task.saved_trap_frame = null;
    cur_task.in_signal_handler = false;
    cur_task.last_sigframe_vaddr = 0;
    cur_task.clear_child_tid = 0;
    cur_task.altstack = .{};
    cur_task.alarm_wake_tick = 0;
    cur_task.itimer_interval_ticks = 0;
    cur_task.poll_deadline_active = false;
    cur_task.poll_has_deadline = false;
    cur_task.poll_has_saved_sigmask = false;
    cur_task.sleep_active = false;
    cur_task.sleep_deadline_ns = 0;
    cur_task.futex_has_deadline = false;
    cur_task.futex_deadline_ns = 0;
    cur_task.futex_wait_frame = null;
    @memset(&cur_task.sig_sender_pid, 0);

    return .{ .switch_frame = signal.deliverPendingSignals(frame) };
}

noinline fn handleWait4(target_pid: isize, status_ptr: usize, options: u32) linux.SyscallOutcome {
    task.reapDeadThreads();
    const cur_task = task.currentTask();
    const cur_idx = task.currentTaskIndex();
    const wnohang = (options & 1) != 0;

    while (true) {
        switch (task.findZombieOrWait(cur_task.pid, cur_idx, target_pid, wnohang)) {
            .retry_spin => std.atomic.spinLoopHint(),
            .no_children => return .{ .ret = errno_mod.toReturn(.ECHILD) },
            .would_block => return .{ .ret = 0 },
            .blocked => return .block,
            .zombie_idx => |z_idx| {
                if (status_ptr != 0 and !uaccess.validateUserWrite(status_ptr, @sizeOf(i32))) {
                    return .{ .ret = errno_mod.toReturn(.EFAULT) };
                }
                const z = task.getTaskAt(z_idx).?;
                const reaped_pid = if (z.pid_ns_idx == cur_task.pid_ns_idx) z.visiblePid() else z.pid;
                if (status_ptr != 0) {
                    const status_val: i32 = if (z.term_sig != 0)
                        (((z.exit_status & 0xFF) << 8) | @as(i32, @intCast(z.term_sig & 0x7F)))
                    else
                        ((z.exit_status & 0xFF) << 8);
                    uaccess.writeStruct(i32, status_ptr, &status_val) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
                }
                const reaped_as = z.as_idx;
                z.as_idx = null;
                z.state = .UNUSED;
                z.pid = 0;
                z.pml4_phys = 0;
                z.term_sig = 0;
                if (reaped_as) |idx| {
                    vma.release(idx);
                }
                task.freeTaskSlot(z_idx);
                return .{ .ret = @intCast(reaped_pid) };
            },
        }
    }
}

noinline fn handleUname(buf_ptr: usize) isize {
    var uts = linux.LinuxUtsname{};
    copyFixed(&uts.sysname, "Linux");
    copyFixed(&uts.release, "6.6.0-tinux");
    copyFixed(&uts.version, "#1 SMP PREEMPT Tinux 2026");
    copyFixed(&uts.machine, "x86_64");
    sec_ns.copyUtsNames(task.currentTask().uts_ns_idx, &uts.nodename, &uts.domainname);
    uaccess.writeStruct(linux.LinuxUtsname, buf_ptr, &uts) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleArchPrctl(code: usize, addr: usize) isize {
    const cur_task = task.currentTask();
    if (code == linux.ARCH_SET_FS) {
        if (addr >= uaccess.USER_ADDR_MAX) {
            return errno_mod.toReturn(.EINVAL);
        }
        cur_task.fs_base = addr;
        hal.cpu.setTlsBase(addr);
        return 0;
    } else if (code == linux.ARCH_GET_FS) {
        const fs_val: u64 = cur_task.fs_base;
        uaccess.writeStruct(u64, addr, &fs_val) catch return errno_mod.toReturn(.EFAULT);
        return 0;
    }
    return errno_mod.toReturn(.EINVAL);
}

noinline fn handleSetpgid(pid_arg: usize, pgid_arg: usize) isize {
    const cur_task = task.currentTask();
    const target_pid = if (pid_arg == 0) cur_task.pid else pid_arg;
    const new_pgid = if (pgid_arg == 0) target_pid else pgid_arg;
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pid == target_pid) {
            t.pgid = new_pgid;
            return 0;
        }
    }
    return errno_mod.toReturn(.ESRCH);
}

noinline fn handleGetpgid(pid_arg: usize) isize {
    const cur_task = task.currentTask();
    const target_pid = if (pid_arg == 0) cur_task.pid else pid_arg;
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive() and t.pid == target_pid) {
            return @intCast(t.pgid);
        }
    }
    return errno_mod.toReturn(.ESRCH);
}

fn hardwareOnlineCpuMask() u64 {
    if (sched.isSmpEnabled()) {
        return sched.onlineCpuMask();
    }
    const online = hal.smp.getOnlineCpuCount();
    const cpus: u6 = @intCast(@min(online, 64));
    return if (cpus == 64) std.math.maxInt(u64) else (@as(u64, 1) << cpus) - 1;
}

fn resolveAffinityTargetIndex(pid_arg: isize) !usize {
    if (pid_arg < 0) {
        return error.InvalidPid;
    }
    if (pid_arg == 0) {
        return task.currentTaskIndex();
    }
    return task.getTaskIndexByPid(@intCast(pid_arg)) orelse error.NotFound;
}

noinline fn handleSchedSetaffinity(frame: *SyscallFrame) linux.SyscallOutcome {
    const pid_arg: isize = @bitCast(frame.rdi);
    const cpusetsize: usize = frame.rsi;
    const mask_ptr: usize = frame.rdx;

    if (cpusetsize == 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }
    if (mask_ptr == 0 or !uaccess.validateUserRead(mask_ptr, cpusetsize)) {
        return .{ .ret = errno_mod.toReturn(.EFAULT) };
    }

    const target_idx = resolveAffinityTargetIndex(pid_arg) catch |err| switch (err) {
        error.InvalidPid => return .{ .ret = errno_mod.toReturn(.EINVAL) },
        error.NotFound => return .{ .ret = errno_mod.toReturn(.ESRCH) },
    };

    var mask_bytes: [8]u8 = @splat(0);
    const read_len = @min(cpusetsize, @sizeOf(u64));
    uaccess.copyFromUser(mask_bytes[0..read_len], mask_ptr) catch return .{ .ret = errno_mod.toReturn(.EFAULT) };
    const req_mask = std.mem.readInt(u64, &mask_bytes, .little);
    const valid_mask = req_mask & hardwareOnlineCpuMask();
    if (valid_mask == 0) {
        return .{ .ret = errno_mod.toReturn(.EINVAL) };
    }

    const target = task.getTaskAt(target_idx).?;
    target.cpu_affinity_mask = valid_mask;
    if (sched.isSmpEnabled()) {
        sched.migrateReadyTask(target_idx, valid_mask);
    }
    return .{ .ret = 0 };
}

noinline fn handleSchedGetaffinity(pid_arg: isize, cpusetsize: usize, mask_ptr: usize) isize {
    if (cpusetsize < @sizeOf(u64)) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (mask_ptr == 0 or !uaccess.validateUserWrite(mask_ptr, cpusetsize)) {
        return errno_mod.toReturn(.EFAULT);
    }
    const target_idx = resolveAffinityTargetIndex(pid_arg) catch |err| switch (err) {
        error.InvalidPid => return errno_mod.toReturn(.EINVAL),
        error.NotFound => return errno_mod.toReturn(.ESRCH),
    };
    const target = task.getTaskAt(target_idx).?;
    const eff_mask: u64 = target.cpu_affinity_mask & hardwareOnlineCpuMask();
    uaccess.writeStruct(u64, mask_ptr, &eff_mask) catch return errno_mod.toReturn(.EFAULT);
    if (cpusetsize > 8) {
        const zeros: [128]u8 = @splat(0);
        const extra = cpusetsize - 8;
        var off: usize = 0;
        while (off < extra) {
            const chunk = @min(extra - off, zeros.len);
            uaccess.copyToUser(mask_ptr + 8 + off, zeros[0..chunk]) catch return errno_mod.toReturn(.EFAULT);
            off += chunk;
        }
    }
    return 8;
}

noinline fn handleGetcpu(cpu_ptr: usize, node_ptr: usize) isize {
    if (cpu_ptr != 0) {
        const cur_cpu: u32 = percpu.currentCpuId();
        uaccess.writeStruct(u32, cpu_ptr, &cur_cpu) catch return errno_mod.toReturn(.EFAULT);
    }
    if (node_ptr != 0) {
        const cur_node: u32 = 0;
        uaccess.writeStruct(u32, node_ptr, &cur_node) catch return errno_mod.toReturn(.EFAULT);
    }
    return 0;
}

noinline fn handleGetrandom(buf_ptr: usize, len: usize, flags: usize) isize {
    const supported = linux.GRND_NONBLOCK | linux.GRND_RANDOM | linux.GRND_INSECURE;
    if ((flags & ~supported) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (len == 0) return 0;
    if (!uaccess.validateUserWrite(buf_ptr, len)) {
        return errno_mod.toReturn(.EFAULT);
    }
    var kbuf: [512]u8 = undefined;
    var off: usize = 0;
    while (off < len) {
        const chunk = @min(len - off, kbuf.len);
        chacha20.fillBytes(kbuf[0..chunk]);
        uaccess.copyToUser(buf_ptr + off, kbuf[0..chunk]) catch return errno_mod.toReturn(.EFAULT);
        off += chunk;
    }
    return @intCast(len);
}

noinline fn handlePrlimit64(pid_arg: usize, resource: usize, new_ptr: usize, old_ptr: usize) isize {
    const cur_task = task.currentTask();
    if (pid_arg != 0 and pid_arg != cur_task.visiblePid()) {
        return errno_mod.toReturn(.ESRCH);
    }
    if (resource > linux.RLIMIT_RTTIME) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (new_ptr != 0) {
        const new_rl = uaccess.readStruct(linux.LinuxRLimit64, new_ptr) catch return errno_mod.toReturn(.EFAULT);
        if (new_rl.rlim_cur > new_rl.rlim_max) {
            return errno_mod.toReturn(.EINVAL);
        }
    }
    if (old_ptr != 0) {
        const out_rl: linux.LinuxRLimit64 = switch (resource) {
            linux.RLIMIT_NOFILE => .{ .rlim_cur = vfs.MAX_OPEN_FILES, .rlim_max = vfs.MAX_OPEN_FILES },
            linux.RLIMIT_MEMLOCK => .{ .rlim_cur = 64 * 1024 * 1024, .rlim_max = linux.RLIM64_INFINITY },
            linux.RLIMIT_STACK => .{ .rlim_cur = 512 * 1024, .rlim_max = 8 * 1024 * 1024 },
            linux.RLIMIT_NPROC => .{ .rlim_cur = 1024, .rlim_max = 1024 },
            else => .{ .rlim_cur = linux.RLIM64_INFINITY, .rlim_max = linux.RLIM64_INFINITY },
        };
        uaccess.writeStruct(linux.LinuxRLimit64, old_ptr, &out_rl) catch return errno_mod.toReturn(.EFAULT);
    }
    return 0;
}

noinline fn handleUmask(mask: usize) isize {
    const cur_task = task.currentTask();
    const prev = cur_task.umask;
    cur_task.umask = @truncate(mask & 0o777);
    return @intCast(prev);
}

noinline fn handleSysinfo(info_ptr: usize) isize {
    if (info_ptr == 0) return errno_mod.toReturn(.EFAULT);
    var alive_procs: u16 = 0;
    for (task.slotsSlice()) |slot_opt| {
        const t = slot_opt orelse continue;
        if (t.state.isAlive()) alive_procs +|= 1;
    }
    const info = linux.LinuxSysinfo{
        .uptime = @intCast(timer.getTicks() / timer.HZ),
        .totalram = @as(u64, pmm.getTotalPageCount()) * @as(u64, pmm.PAGE_SIZE),
        .freeram = @as(u64, pmm.getFreePageCount()) * @as(u64, pmm.PAGE_SIZE),
        .procs = alive_procs,
        .mem_unit = 1,
    };
    uaccess.writeStruct(linux.LinuxSysinfo, info_ptr, &info) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleGetsid(pid_arg: usize) isize {
    const cur_task = task.currentTask();
    if (pid_arg == 0) return @intCast(cur_task.sid);
    if (task.getTaskByVisiblePid(cur_task.pid_ns_idx, pid_arg)) |t| {
        return @intCast(t.sid);
    }
    return errno_mod.toReturn(.ESRCH);
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    const cur_task = task.currentTask();
    return switch (num) {
        linux.SYS_SCHED_YIELD => .{ .switch_frame = task.yieldCurrentTask(frame) },
        linux.SYS_GETPID => .{ .ret = @intCast(if (cur_task.visibleTgid() != 0) cur_task.visibleTgid() else 1) },
        linux.SYS_GETPPID => .{ .ret = @intCast(cur_task.vparent_pid) },
        linux.SYS_GETUID, linux.SYS_GETGID, linux.SYS_GETEUID, linux.SYS_GETEGID => .{ .ret = 0 },
        linux.SYS_GETTID => .{ .ret = @intCast(if (cur_task.visiblePid() != 0) cur_task.visiblePid() else 1) },
        linux.SYS_SET_ROBUST_LIST => .{ .ret = 0 },
        linux.SYS_PRLIMIT64 => .{ .ret = handlePrlimit64(frame.rdi, frame.rsi, frame.rdx, frame.r10) },
        linux.SYS_UMASK => .{ .ret = handleUmask(frame.rdi) },
        linux.SYS_SYSINFO => .{ .ret = handleSysinfo(frame.rdi) },
        linux.SYS_GETSID => .{ .ret = handleGetsid(frame.rdi) },
        linux.SYS_SET_TID_ADDRESS => blk: {
            cur_task.clear_child_tid = frame.rdi;
            break :blk .{ .ret = @intCast(if (cur_task.visiblePid() != 0) cur_task.visiblePid() else 1) };
        },
        linux.SYS_FORK, linux.SYS_VFORK => blk: {
            if (task.forkCurrentTask(frame)) |child_idx| {
                const c = task.getTaskAt(child_idx).?;
                const rpid = if (c.pid_ns_idx == cur_task.pid_ns_idx) c.visiblePid() else c.pid;
                break :blk .{ .ret = @intCast(rpid) };
            }
            break :blk .{ .ret = errno_mod.toReturn(.EAGAIN) };
        },
        linux.SYS_CLONE => blk: {
            const ns_mask = linux.CLONE_NEWUTS | linux.CLONE_NEWPID | linux.CLONE_NEWNS;
            if ((frame.rdi & ns_mask) != 0 and !sec_domain.hasCap(cur_task.cred, sec_domain.CAP_SYS_ADMIN)) {
                break :blk .{ .ret = errno_mod.toReturn(.EPERM) };
            }
            if ((frame.rdi & 0x0001_0000) != 0 and (frame.rdi & linux.CLONE_NEWPID) != 0) {
                break :blk .{ .ret = errno_mod.toReturn(.EINVAL) };
            }
            if (task.cloneCurrentTask(frame, frame.rdi, frame.rsi, frame.rdx, frame.r10, frame.r8)) |child_idx| {
                const c = task.getTaskAt(child_idx).?;
                const rpid = if (c.pid_ns_idx == cur_task.pid_ns_idx) c.visiblePid() else c.pid;
                break :blk .{ .ret = @intCast(rpid) };
            }
            break :blk .{ .ret = errno_mod.toReturn(.EAGAIN) };
        },
        linux.SYS_EXECVE => handleExecve(frame),
        linux.SYS_EXIT => handleExit(frame.rdi),
        linux.SYS_EXIT_GROUP => handleExitGroup(frame.rdi),
        linux.SYS_WAIT4 => handleWait4(@bitCast(frame.rdi), frame.rsi, @truncate(frame.rdx)),
        linux.SYS_UNAME => .{ .ret = handleUname(frame.rdi) },
        linux.SYS_ARCH_PRCTL => .{ .ret = handleArchPrctl(frame.rdi, frame.rsi) },
        linux.SYS_SETPGID => .{ .ret = handleSetpgid(frame.rdi, frame.rsi) },
        linux.SYS_GETPGRP => .{ .ret = @intCast(cur_task.pgid) },
        linux.SYS_SETSID => blk: {
            cur_task.sid = cur_task.pid;
            cur_task.pgid = cur_task.pid;
            break :blk .{ .ret = @intCast(cur_task.pid) };
        },
        linux.SYS_GETPGID => .{ .ret = handleGetpgid(frame.rdi) },
        linux.SYS_SCHED_SETAFFINITY => handleSchedSetaffinity(frame),
        linux.SYS_SCHED_GETAFFINITY => .{ .ret = handleSchedGetaffinity(@bitCast(frame.rdi), frame.rsi, frame.rdx) },
        linux.SYS_GETCPU => .{ .ret = handleGetcpu(frame.rdi, frame.rsi) },
        linux.SYS_GETRANDOM => .{ .ret = handleGetrandom(frame.rdi, frame.rsi, frame.rdx) },
        else => blk: {
            @branchHint(.cold);
            break :blk .{ .ret = errno_mod.toReturn(.ENOSYS) };
        },
    };
}
