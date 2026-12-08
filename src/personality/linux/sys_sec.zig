// Linux personality security syscalls: capget, capset, prctl, seccomp,
// sethostname, setdomainname, and unshare.
const std = @import("std");
const linux = @import("../../uapi/linux.zig");
const errno_mod = @import("../../uapi/errno.zig");
const uaccess = @import("../../mm/uaccess.zig");
const task = @import("../../proc/task.zig");
const domain = @import("../../security/domain.zig");
const ns = @import("../../security/ns.zig");
const policy = @import("../../security/policy.zig");
const SyscallFrame = @import("../../arch/hal.zig").syscall.SyscallFrame;

noinline fn handleCapget(hdr_ptr: usize, data_ptr: usize) isize {
    if (hdr_ptr == 0 or !uaccess.validateUserWrite(hdr_ptr, @sizeOf(linux.CapUserHeader))) {
        return errno_mod.toReturn(.EFAULT);
    }
    var hdr = uaccess.readStruct(linux.CapUserHeader, hdr_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (hdr.version != linux.LINUX_CAPABILITY_VERSION_3) {
        hdr.version = linux.LINUX_CAPABILITY_VERSION_3;
        uaccess.writeStruct(linux.CapUserHeader, hdr_ptr, &hdr) catch return errno_mod.toReturn(.EFAULT);
        return errno_mod.toReturn(.EINVAL);
    }
    if (data_ptr == 0) return 0;

    const cur_task = task.currentTask();
    var target = cur_task;
    if (hdr.pid > 0) {
        const vis_pid: usize = @intCast(hdr.pid);
        target = task.getTaskByVisiblePid(cur_task.pid_ns_idx, vis_pid) orelse return errno_mod.toReturn(.ESRCH);
    } else if (hdr.pid < 0) {
        return errno_mod.toReturn(.EINVAL);
    }

    const out_data = domain.toCapData(target.cred);
    uaccess.writeStruct([2]linux.CapUserData, data_ptr, &out_data) catch return errno_mod.toReturn(.EFAULT);
    return 0;
}

noinline fn handleCapset(hdr_ptr: usize, data_ptr: usize) isize {
    if (hdr_ptr == 0 or data_ptr == 0) return errno_mod.toReturn(.EFAULT);
    if (!uaccess.validateUserWrite(hdr_ptr, @sizeOf(linux.CapUserHeader))) {
        return errno_mod.toReturn(.EFAULT);
    }
    var hdr = uaccess.readStruct(linux.CapUserHeader, hdr_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (hdr.version != linux.LINUX_CAPABILITY_VERSION_3) {
        hdr.version = linux.LINUX_CAPABILITY_VERSION_3;
        uaccess.writeStruct(linux.CapUserHeader, hdr_ptr, &hdr) catch return errno_mod.toReturn(.EFAULT);
        return errno_mod.toReturn(.EINVAL);
    }

    const cur_task = task.currentTask();
    if (hdr.pid != 0 and hdr.pid != @as(i32, @intCast(cur_task.visiblePid()))) {
        return errno_mod.toReturn(.EPERM);
    }

    const in_data = uaccess.readStruct([2]linux.CapUserData, data_ptr) catch return errno_mod.toReturn(.EFAULT);
    const decoded = domain.fromCapData(in_data);
    domain.applyCapSet(&cur_task.cred, decoded.eff, decoded.prm, decoded.inh) catch |err| {
        return errno_mod.toReturn(err);
    };
    return 0;
}

fn installSeccompFilterFromUser(cur_task: *task.Task, pol_ptr: usize) isize {
    if (!cur_task.cred.no_new_privs and !domain.hasCap(cur_task.cred, domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EACCES);
    }
    if (pol_ptr == 0) return errno_mod.toReturn(.EFAULT);
    const pol = uaccess.readStruct(linux.TinuxSyscallPolicy, pol_ptr) catch return errno_mod.toReturn(.EFAULT);
    if (pol.magic != linux.TINUX_POLICY_MAGIC or pol.version != 1 or pol.default_action > 2) {
        return errno_mod.toReturn(.EINVAL);
    }
    if (pol.rule_count > policy.MAX_RULES) {
        return errno_mod.toReturn(.EINVAL);
    }

    var krules: [policy.MAX_RULES]linux.PolicyRule = @splat(.{});
    if (pol.rule_count > 0) {
        if (pol.rules_ptr == 0) return errno_mod.toReturn(.EFAULT);
        const rule_bytes = @as(usize, pol.rule_count) * @sizeOf(linux.PolicyRule);
        uaccess.copyFromUser(std.mem.sliceAsBytes(krules[0..pol.rule_count]), @intCast(pol.rules_ptr)) catch {
            return errno_mod.toReturn(.EFAULT);
        };
        _ = rule_bytes;
        for (krules[0..pol.rule_count]) |r| {
            if (r.action > 2) return errno_mod.toReturn(.EINVAL);
        }
    }

    const old_pol = cur_task.policy_idx;
    const new_pol = policy.installFilter(
        old_pol,
        pol.default_action,
        pol.default_errno,
        krules[0..pol.rule_count],
    ) orelse return errno_mod.toReturn(.ENOMEM);
    cur_task.policy_idx = new_pol;
    if (old_pol) |op| {
        policy.release(op);
    }
    if (cur_task.cred.domain_id == 0) {
        cur_task.cred.domain_id = ns.allocDomainId();
    }
    return 0;
}

fn installSeccompStrict(cur_task: *task.Task) isize {
    const old_pol = cur_task.policy_idx;
    const new_pol = policy.installStrict(old_pol) orelse return errno_mod.toReturn(.ENOMEM);
    cur_task.policy_idx = new_pol;
    if (old_pol) |op| {
        policy.release(op);
    }
    if (cur_task.cred.domain_id == 0) {
        cur_task.cred.domain_id = ns.allocDomainId();
    }
    return 0;
}

const PR_SET_NAME: usize = 15;
const PR_GET_NAME: usize = 16;

noinline fn handlePrctl(frame: *SyscallFrame) isize {
    const cur_task = task.currentTask();
    const option = frame.rdi;
    const arg2 = frame.rsi;
    const arg3 = frame.rdx;
    const arg4 = frame.r10;
    const arg5 = frame.r8;

    return switch (option) {
        PR_SET_NAME => blk: {
            if (arg2 == 0) break :blk errno_mod.toReturn(.EFAULT);
            var kbuf: [64]u8 = @splat(0);
            const name_slice = uaccess.copyCString(arg2, &kbuf) catch |err| switch (err) {
                error.ENAMETOOLONG => inner: {
                    uaccess.copyFromUser(kbuf[0..15], arg2) catch |e2| {
                        break :blk errno_mod.toReturn(e2);
                    };
                    break :inner kbuf[0..15];
                },
                else => break :blk errno_mod.toReturn(err),
            };
            cur_task.setThreadName(name_slice);
            break :blk 0;
        },
        PR_GET_NAME => blk: {
            if (arg2 == 0) break :blk errno_mod.toReturn(.EFAULT);
            var out_buf: [16]u8 = @splat(0);
            const cur_name = cur_task.comm();
            const n = @min(cur_name.len, 15);
            @memcpy(out_buf[0..n], cur_name[0..n]);
            uaccess.copyToUser(arg2, &out_buf) catch |err| {
                break :blk errno_mod.toReturn(err);
            };
            break :blk 0;
        },
        linux.PR_SET_NO_NEW_PRIVS => blk: {
            if (arg2 != 1 or arg3 != 0 or arg4 != 0 or arg5 != 0) {
                break :blk errno_mod.toReturn(.EINVAL);
            }
            domain.setNoNewPrivs(&cur_task.cred);
            break :blk 0;
        },
        linux.PR_GET_NO_NEW_PRIVS => @intFromBool(cur_task.cred.no_new_privs),
        linux.PR_CAPBSET_READ => blk: {
            if (arg2 > domain.CAP_LAST_CAP) break :blk errno_mod.toReturn(.EINVAL);
            const bit = domain.readBoundingCap(cur_task.cred, @truncate(arg2)) catch |err| {
                break :blk errno_mod.toReturn(err);
            };
            break :blk bit;
        },
        linux.PR_CAPBSET_DROP => blk: {
            if (arg2 > domain.CAP_LAST_CAP) break :blk errno_mod.toReturn(.EINVAL);
            domain.dropBoundingCap(&cur_task.cred, @truncate(arg2)) catch |err| {
                break :blk errno_mod.toReturn(err);
            };
            break :blk 0;
        },
        linux.PR_GET_SECCOMP => policy.getMode(cur_task.policy_idx),
        linux.PR_SET_SECCOMP => switch (arg2) {
            linux.SECCOMP_MODE_STRICT => installSeccompStrict(cur_task),
            linux.SECCOMP_MODE_FILTER => installSeccompFilterFromUser(cur_task, arg3),
            else => errno_mod.toReturn(.EINVAL),
        },
        else => errno_mod.toReturn(.EINVAL),
    };
}

noinline fn handleSeccomp(op: usize, flags: usize, args_ptr: usize) isize {
    if (flags != 0) return errno_mod.toReturn(.EINVAL);
    const cur_task = task.currentTask();
    return switch (op) {
        linux.SECCOMP_SET_MODE_STRICT => blk: {
            if (args_ptr != 0) break :blk errno_mod.toReturn(.EINVAL);
            break :blk installSeccompStrict(cur_task);
        },
        linux.SECCOMP_SET_MODE_FILTER => installSeccompFilterFromUser(cur_task, args_ptr),
        else => errno_mod.toReturn(.EINVAL),
    };
}

noinline fn handleSethostname(name_ptr: usize, len: usize) isize {
    const cur_task = task.currentTask();
    if (!domain.hasCap(cur_task.cred, domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EPERM);
    }
    if (len > 64) return errno_mod.toReturn(.EINVAL);
    var kbuf: [65]u8 = @splat(0);
    if (len > 0) {
        uaccess.copyFromUser(kbuf[0..len], name_ptr) catch |err| return errno_mod.toReturn(err);
    }
    ns.setHostname(cur_task.uts_ns_idx, kbuf[0..len]) catch |err| return errno_mod.toReturn(err);
    return 0;
}

noinline fn handleSetdomainname(name_ptr: usize, len: usize) isize {
    const cur_task = task.currentTask();
    if (!domain.hasCap(cur_task.cred, domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EPERM);
    }
    if (len > 64) return errno_mod.toReturn(.EINVAL);
    var kbuf: [65]u8 = @splat(0);
    if (len > 0) {
        uaccess.copyFromUser(kbuf[0..len], name_ptr) catch |err| return errno_mod.toReturn(err);
    }
    ns.setDomainname(cur_task.uts_ns_idx, kbuf[0..len]) catch |err| return errno_mod.toReturn(err);
    return 0;
}

noinline fn handleUnshare(flags: usize) isize {
    const supported = linux.CLONE_NEWUTS | linux.CLONE_NEWPID | linux.CLONE_NEWNS;
    if ((flags & ~supported) != 0) {
        return errno_mod.toReturn(.EINVAL);
    }
    const cur_task = task.currentTask();
    if (flags == 0) return 0;
    if (!domain.hasCap(cur_task.cred, domain.CAP_SYS_ADMIN)) {
        return errno_mod.toReturn(.EPERM);
    }

    var new_uts: ?usize = null;
    var new_pid_ns: ?usize = null;
    var new_mnt: ?usize = null;

    if ((flags & linux.CLONE_NEWUTS) != 0) {
        new_uts = ns.cloneUts(cur_task.uts_ns_idx) orelse return errno_mod.toReturn(.ENOMEM);
    }
    if ((flags & linux.CLONE_NEWPID) != 0) {
        new_pid_ns = ns.createChildPidNs(cur_task.pid_ns_for_children) orelse {
            if (new_uts) |u| ns.releaseUts(u);
            return errno_mod.toReturn(.ENOMEM);
        };
    }
    if ((flags & linux.CLONE_NEWNS) != 0) {
        new_mnt = ns.cloneMntNs(cur_task.mnt_ns_idx) orelse {
            if (new_uts) |u| ns.releaseUts(u);
            if (new_pid_ns) |p| ns.releasePidNs(p);
            return errno_mod.toReturn(.ENOMEM);
        };
    }

    if (new_uts) |u| {
        const old = cur_task.uts_ns_idx;
        cur_task.uts_ns_idx = u;
        ns.releaseUts(old);
    }
    if (new_pid_ns) |p| {
        const old = cur_task.pid_ns_for_children;
        cur_task.pid_ns_for_children = p;
        if (old != cur_task.pid_ns_idx) {
            ns.releasePidNs(old);
        }
    }
    if (new_mnt) |m| {
        const old = cur_task.mnt_ns_idx;
        cur_task.mnt_ns_idx = m;
        ns.releaseMntNs(old);
    }
    if (cur_task.cred.domain_id == 0) {
        cur_task.cred.domain_id = ns.allocDomainId();
    }
    return 0;
}

pub noinline fn dispatch(num: u64, frame: *SyscallFrame) linux.SyscallOutcome {
    return .{ .ret = switch (num) {
        linux.SYS_CAPGET => handleCapget(frame.rdi, frame.rsi),
        linux.SYS_CAPSET => handleCapset(frame.rdi, frame.rsi),
        linux.SYS_PRCTL => handlePrctl(frame),
        linux.SYS_SECCOMP => handleSeccomp(frame.rdi, frame.rsi, frame.rdx),
        linux.SYS_SETHOSTNAME => handleSethostname(frame.rdi, frame.rsi),
        linux.SYS_SETDOMAINNAME => handleSetdomainname(frame.rdi, frame.rsi),
        linux.SYS_UNSHARE => handleUnshare(frame.rdi),
        else => errno_mod.toReturn(.ENOSYS),
    } };
}
