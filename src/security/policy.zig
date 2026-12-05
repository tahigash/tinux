// Reference-counted monotonic syscall policy filter (SECCOMP_MODE_STRICT / TinuxSyscallPolicy).
const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const linux = @import("../uapi/linux.zig");

pub const MAX_POLICIES: usize = 64;
pub const MAX_RULES: usize = 64;

pub const PolicyAction = enum(u16) {
    allow = 0,
    deny_errno = 1,
    kill_sigsys = 2,
};

pub const PolicyEval = union(enum) {
    allow: void,
    deny_errno: u16,
    kill_sigsys: void,
};

pub const PolicySlot = struct {
    in_use: bool = false,
    ref_count: u32 = 0,
    parent_idx: ?usize = null,
    mode: u8 = linux.SECCOMP_MODE_DISABLED,
    default_action: u16 = 0,
    default_errno: u16 = 1,
    rule_count: usize = 0,
    rules: [MAX_RULES]linux.PolicyRule = @splat(.{}),
};

var policy_lock: spinlock.IrqSpinLock = .init(.security);
var policy_pool: [MAX_POLICIES]PolicySlot = @splat(.{});
var total_blocked: std.atomic.Value(u64) = .init(0);
var total_killed: std.atomic.Value(u64) = .init(0);

pub fn init() void {
    const guard = policy_lock.acquire();
    defer guard.release();
    policy_pool = @splat(.{});
    total_blocked.store(0, .monotonic);
    total_killed.store(0, .monotonic);
}

pub fn recordBlocked() void {
    _ = total_blocked.fetchAdd(1, .monotonic);
}

pub fn recordKilled() void {
    _ = total_killed.fetchAdd(1, .monotonic);
}

pub fn getBlockedCount() u64 {
    return total_blocked.load(.monotonic);
}

pub fn getKilledCount() u64 {
    return total_killed.load(.monotonic);
}

pub fn allocSlot(slot_val: PolicySlot) ?usize {
    const guard = policy_lock.acquire();
    defer guard.release();
    for (&policy_pool, 0..) |*p, i| {
        if (!p.in_use) {
            p.* = slot_val;
            p.in_use = true;
            p.ref_count = 1;
            if (p.parent_idx) |par| {
                if (par < MAX_POLICIES and policy_pool[par].in_use) {
                    policy_pool[par].ref_count += 1;
                }
            }
            return i;
        }
    }
    return null;
}

pub fn installStrict(parent_idx: ?usize) ?usize {
    return allocSlot(.{
        .parent_idx = parent_idx,
        .mode = linux.SECCOMP_MODE_STRICT,
    });
}

pub fn installFilter(
    parent_idx: ?usize,
    default_action: u16,
    default_errno: u16,
    rules: []const linux.PolicyRule,
) ?usize {
    if (rules.len > MAX_RULES or default_action > 2) return null;
    var slot = PolicySlot{
        .parent_idx = parent_idx,
        .mode = linux.SECCOMP_MODE_FILTER,
        .default_action = default_action,
        .default_errno = if (default_errno == 0) 1 else default_errno,
        .rule_count = rules.len,
    };
    for (rules, 0..) |r, i| {
        slot.rules[i] = r;
    }
    return allocSlot(slot);
}

pub fn retain(idx_opt: ?usize) void {
    const idx = idx_opt orelse return;
    const guard = policy_lock.acquire();
    defer guard.release();
    if (idx < MAX_POLICIES and policy_pool[idx].in_use) {
        policy_pool[idx].ref_count += 1;
    }
}

pub fn release(idx_opt: ?usize) void {
    var cur = idx_opt;
    const guard = policy_lock.acquire();
    defer guard.release();
    var depth: usize = 0;
    while (cur != null and depth < MAX_POLICIES) : (depth += 1) {
        const idx = cur.?;
        cur = null;
        if (idx < MAX_POLICIES and policy_pool[idx].in_use and policy_pool[idx].ref_count > 0) {
            policy_pool[idx].ref_count -= 1;
            if (policy_pool[idx].ref_count == 0) {
                const par = policy_pool[idx].parent_idx;
                policy_pool[idx] = .{};
                cur = par;
            }
        }
    }
}

pub fn getMode(idx_opt: ?usize) u8 {
    const idx = idx_opt orelse return linux.SECCOMP_MODE_DISABLED;
    const guard = policy_lock.acquire();
    defer guard.release();
    if (idx < MAX_POLICIES and policy_pool[idx].in_use) {
        return policy_pool[idx].mode;
    }
    return linux.SECCOMP_MODE_DISABLED;
}

fn actionToEval(action: u16, errno_val: u16) PolicyEval {
    return switch (action) {
        @intFromEnum(PolicyAction.allow) => .{ .allow = {} },
        @intFromEnum(PolicyAction.deny_errno) => .{ .deny_errno = if (errno_val == 0) 1 else errno_val },
        else => .{ .kill_sigsys = {} },
    };
}

pub fn evaluateSingle(slot: *const PolicySlot, syscall_nr: u64) PolicyEval {
    if (slot.mode == linux.SECCOMP_MODE_STRICT) {
        return switch (syscall_nr) {
            linux.SYS_READ,
            linux.SYS_WRITE,
            linux.SYS_RT_SIGRETURN,
            linux.SYS_EXIT,
            linux.SYS_EXIT_GROUP,
            => .{ .allow = {} },
            else => .{ .kill_sigsys = {} },
        };
    }
    if (slot.mode == linux.SECCOMP_MODE_FILTER) {
        for (slot.rules[0..slot.rule_count]) |r| {
            if (@as(u64, r.syscall_nr) == syscall_nr) {
                return actionToEval(r.action, r.errno_val);
            }
        }
        return actionToEval(slot.default_action, slot.default_errno);
    }
    return .{ .allow = {} };
}

pub fn evaluateChain(idx: usize, syscall_nr: u64) PolicyEval {
    const guard = policy_lock.acquire();
    defer guard.release();
    var cur: ?usize = idx;
    var depth: usize = 0;
    var worst: PolicyEval = .{ .allow = {} };

    while (cur != null and depth < MAX_POLICIES) : (depth += 1) {
        const i = cur.?;
        if (i >= MAX_POLICIES or !policy_pool[i].in_use) break;
        const res = evaluateSingle(&policy_pool[i], syscall_nr);
        switch (res) {
            .kill_sigsys => return .{ .kill_sigsys = {} },
            .deny_errno => {
                if (worst == .allow) {
                    worst = res;
                }
            },
            .allow => {},
        }
        cur = policy_pool[i].parent_idx;
    }
    return worst;
}
