// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Ring 3 TASK-047 launcher: mounts /dev/vda (ext2) at /mnt if needed and execve's
// /mnt/otgxd with full 16-argument CLI flags (avoiding busybox 8-arg limit).

const std = @import("std");

const SYS_WRITE: usize = 1;
const SYS_EXECVE: usize = 59;
const SYS_MOUNT: usize = 165;
const SYS_EXIT_GROUP: usize = 231;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ movq %rsp, %rdi
        \\ andq $-16, %rsp
        \\ call otgxLaunchMain
    );
}

inline fn sys1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys5(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn cstrLen(p: [*:0]const u8) usize {
    var i: usize = 0;
    while (p[i] != 0) : (i += 1) {}
    return i;
}

export fn otgxLaunchMain(stack_ptr: [*]const usize) callconv(.c) noreturn {
    const argc = stack_ptr[0];
    var backend_z: [*:0]const u8 = "auto";
    if (argc >= 2) {
        const arg1: [*:0]const u8 = @ptrFromInt(stack_ptr[2]);
        const s = arg1[0..cstrLen(arg1)];
        if (std.mem.eql(u8, s, "tpacket")) {
            backend_z = "tpacket";
        } else if (std.mem.eql(u8, s, "af_packet")) {
            backend_z = "af_packet";
        } else if (std.mem.eql(u8, s, "af_xdp")) {
            backend_z = "af_xdp";
        }
    }

    // Mount /dev/vda ext2 onto /mnt (ignore -EBUSY = -16 if already mounted)
    const mrc = sys5(
        SYS_MOUNT,
        @intFromPtr("/dev/vda".ptr),
        @intFromPtr("/mnt".ptr),
        @intFromPtr("ext2".ptr),
        0,
        0,
    );
    if (mrc < 0 and mrc != -16) {
        const msg = "[OTGX_LAUNCH] mount /dev/vda failed\n";
        _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
        _ = sys1(SYS_EXIT_GROUP, 1);
        unreachable;
    }

    const argv = [_]?[*:0]const u8{
        "/mnt/otgxd",
        "--port",
        "p1=veth0:400",
        "--port",
        "p2=veth1:400",
        "--backend",
        backend_z,
        "--cp-backend",
        "none",
        "--otg-http-plain",
        "--netconf-ssh-addr",
        "none",
        "--netconf-tcp-addr",
        "none",
        "--netconf-uds",
        "none",
        null,
    };
    const envp = [_]?[*:0]const u8{
        "PATH=/bin:/mnt",
        "RUST_LOG=info",
        null,
    };

    const rc = sys3(SYS_EXECVE, @intFromPtr("/mnt/otgxd".ptr), @intFromPtr(&argv), @intFromPtr(&envp));
    var buf: [96]u8 = undefined;
    const err_line = std.fmt.bufPrint(&buf, "[OTGX_LAUNCH] execve /mnt/otgxd failed rc={d}\n", .{rc}) catch "[OTGX_LAUNCH] execve failed\n";
    _ = sys3(SYS_WRITE, 1, @intFromPtr(err_line.ptr), err_line.len);
    _ = sys1(SYS_EXIT_GROUP, 2);
    unreachable;
}
