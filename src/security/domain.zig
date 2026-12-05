// Clean-sheet POSIX.1e / Linux capability bitsets, bounding set, and no_new_privs.
const linux = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;

pub const CAP_CHOWN: u6 = 0;
pub const CAP_DAC_OVERRIDE: u6 = 1;
pub const CAP_FOWNER: u6 = 3;
pub const CAP_KILL: u6 = 5;
pub const CAP_SETGID: u6 = 6;
pub const CAP_SETUID: u6 = 7;
pub const CAP_SETPCAP: u6 = 8;
pub const CAP_NET_BIND_SERVICE: u6 = 10;
pub const CAP_NET_ADMIN: u6 = 12;
pub const CAP_NET_RAW: u6 = 13;
pub const CAP_SYS_CHROOT: u6 = 18;
pub const CAP_SYS_ADMIN: u6 = 21;
pub const CAP_SYS_BOOT: u6 = 22;
pub const CAP_SYS_RESOURCE: u6 = 24;
pub const CAP_LAST_CAP: u32 = 40;
pub const CAP_ALL_MASK: u64 = 0x0000_01FF_FFFF_FFFF;

pub const TaskCred = struct {
    domain_id: u32 = 0,
    effective: u64 = CAP_ALL_MASK,
    permitted: u64 = CAP_ALL_MASK,
    inheritable: u64 = 0,
    bounding: u64 = CAP_ALL_MASK,
    no_new_privs: bool = false,
};

pub inline fn capBit(cap: u6) u64 {
    return @as(u64, 1) << cap;
}

pub inline fn hasCap(cred: TaskCred, cap: u6) bool {
    return (cred.effective & capBit(cap)) != 0;
}

pub fn applyCapSet(cred: *TaskCred, new_eff_raw: u64, new_prm_raw: u64, new_inh_raw: u64) Errno!void {
    const new_eff = new_eff_raw & CAP_ALL_MASK;
    const new_prm = new_prm_raw & CAP_ALL_MASK;
    const new_inh = new_inh_raw & CAP_ALL_MASK;

    if ((new_eff & ~new_prm) != 0) return Errno.EPERM;
    if ((new_prm & ~cred.permitted) != 0) return Errno.EPERM;
    if ((new_inh & ~(cred.permitted | cred.inheritable)) != 0) return Errno.EPERM;

    cred.effective = new_eff;
    cred.permitted = new_prm;
    cred.inheritable = new_inh;
}

pub fn dropBoundingCap(cred: *TaskCred, cap: u32) Errno!void {
    if (cap > CAP_LAST_CAP) return Errno.EINVAL;
    if (!hasCap(cred.*, CAP_SETPCAP) and !hasCap(cred.*, CAP_SYS_ADMIN)) {
        return Errno.EPERM;
    }
    cred.bounding &= ~capBit(@intCast(cap));
}

pub fn readBoundingCap(cred: TaskCred, cap: u32) Errno!u8 {
    if (cap > CAP_LAST_CAP) return Errno.EINVAL;
    return if ((cred.bounding & capBit(@intCast(cap))) != 0) 1 else 0;
}

pub fn setNoNewPrivs(cred: *TaskCred) void {
    cred.no_new_privs = true;
}

pub fn toCapData(cred: TaskCred) [2]linux.CapUserData {
    return .{
        .{
            .effective = @truncate(cred.effective),
            .permitted = @truncate(cred.permitted),
            .inheritable = @truncate(cred.inheritable),
        },
        .{
            .effective = @truncate(cred.effective >> 32),
            .permitted = @truncate(cred.permitted >> 32),
            .inheritable = @truncate(cred.inheritable >> 32),
        },
    };
}

pub fn fromCapData(data: [2]linux.CapUserData) struct { eff: u64, prm: u64, inh: u64 } {
    return .{
        .eff = (@as(u64, data[1].effective) << 32) | data[0].effective,
        .prm = (@as(u64, data[1].permitted) << 32) | data[0].permitted,
        .inh = (@as(u64, data[1].inheritable) << 32) | data[0].inheritable,
    };
}
