// Thin compatibility facade forwarding `syscallDispatch` to the modular Linux personality.
const linux_personality = @import("../personality/linux/mod.zig");
const sys_mm = @import("../personality/linux/sys_mm.zig");
const uaccess = @import("../mm/uaccess.zig");
const SyscallFrame = @import("../arch/hal.zig").syscall.SyscallFrame;

export fn syscallDispatch(frame: *SyscallFrame) callconv(.c) *SyscallFrame {
    return linux_personality.dispatchLinuxSyscall(frame);
}

pub fn setCurrentTestName(name: []const u8) void {
    linux_personality.setCurrentTestName(name);
}

pub fn initBrk(base: usize) void {
    sys_mm.initBrk(base);
}

pub fn validateUserBuffer(buf_ptr: usize, len: usize) bool {
    return uaccess.validateUserRead(buf_ptr, len);
}

pub fn readUserCString(ptr: usize, out_buf: []u8) uaccess.AccessError![]const u8 {
    return uaccess.copyCString(ptr, out_buf);
}
