// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Framekernel Layer 1 Hardware Abstraction Layer (HAL) interface contract (TASK-039).

const std = @import("std");
const builtin = @import("builtin");

pub const Arch = enum {
    x86_64,
    aarch64,

    pub fn toSlice(self: Arch) []const u8 {
        return switch (self) {
            .x86_64 => "x86_64",
            .aarch64 => "aarch64",
        };
    }
};

pub const current_arch: Arch = switch (builtin.cpu.arch) {
    .x86_64 => .x86_64,
    .aarch64 => .aarch64,
    else => @compileError("Unsupported CPU architecture for Tinux HAL"),
};

pub const PAGE_SIZE: usize = 4096;

pub const BootInfo = struct {
    arch: Arch = current_arch,
    cmdline_phys: usize = 0,
    dtb_phys: usize = 0,
    ram_base: usize = 0,
    ram_size: usize = 0,
};

var boot_info: BootInfo = .{};

pub fn setBootInfo(info: BootInfo) void {
    boot_info = info;
}

pub fn getBootInfo() BootInfo {
    return boot_info;
}

pub const x86_64 = @import("x86_64/mod.zig");
pub const aarch64 = @import("aarch64/mod.zig");

pub const backend = switch (current_arch) {
    .x86_64 => x86_64,
    .aarch64 => aarch64,
};

pub const arch_name: []const u8 = backend.arch_name;
pub const irq_controller_name: []const u8 = backend.irq_controller_name;

pub const cpu = backend.cpu;
pub const irq = backend.irq;
pub const barrier = backend.barrier;
pub const mmu = backend.mmu;
pub const percpu = backend.percpu;
pub const syscall = backend.syscall;
pub const trap = backend.trap;
pub const smp = backend.smp;
pub const sec = backend.sec;
pub const entropy = backend.entropy;
pub const time = backend.time;
pub const platform = backend.platform;
pub const io_port = backend.io_port;

pub fn formatProcHal(buf: []u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "arch: {s}\npage_size: {d}\nirq_controller: {s}\nonline_cpus: {d}\nmax_cpus: {d}\nhal_contract: v1\n",
        .{
            arch_name,
            PAGE_SIZE,
            irq_controller_name,
            @max(smp.getOnlineCpuCount(), 1),
            percpu.MAX_CPUS,
        },
    ) catch buf[0..0];
}

fn requireDecl(comptime T: type, comptime name: []const u8) void {
    if (!@hasDecl(T, name)) {
        @compileError("Tinux HAL backend missing required declaration: " ++ @typeName(T) ++ "." ++ name);
    }
}

/// Validates at compile time that an ISA backend conforms completely to the HAL v1 contract.
/// Call this from top-level roots (`src/main.zig` and `src/host_tests.zig`), not inside `hal.zig`
/// top-level `comptime`, to keep lazy declaration resolution free of circular dependencies.
pub fn validateBackend(comptime B: type) void {
    comptime {
        requireDecl(B, "arch_name");
        requireDecl(B, "irq_controller_name");

        requireDecl(B, "cpu");
        for ([_][]const u8{ "relax", "halt", "debugBreak", "framePointer", "setTlsBase", "getTlsBase", "saveFpuState", "restoreFpuState" }) |n| {
            requireDecl(B.cpu, n);
        }

        requireDecl(B, "irq");
        for ([_][]const u8{
            "TIMER_VECTOR",       "RESCHED_VECTOR", "TLB_VECTOR",
            "VIRTIO_BLK_VECTOR",  "VIRTIO_NET_VECTOR", "VIRTIO_FS_VECTOR",
            "disable",            "enable",         "saveFlags",
            "restoreFlags",       "saveAndDisable", "restore",
            "waitForInterruptDisabled", "pollInterruptDisabled",
            "sendEoi",            "sendLegacyPicEoi", "isIoapicActive",
            "routeLevelLowIrq",   "currentIrqTargetId",
        }) |n| {
            requireDecl(B.irq, n);
        }

        requireDecl(B, "barrier");
        for ([_][]const u8{ "read", "write", "full" }) |n| {
            requireDecl(B.barrier, n);
        }

        requireDecl(B, "mmu");
        for ([_][]const u8{ "invlpg", "readPageTableRoot", "writePageTableRoot", "readFaultAddress" }) |n| {
            requireDecl(B.mmu, n);
        }

        requireDecl(B, "percpu");
        for ([_][]const u8{
            "CpuLocal", "MAX_CPUS", "MAX_LOCK_DEPTH", "IDLE_TASK_IDX",
            "initBsp", "initAp", "isInitialized", "current",
            "currentCpuId", "currentTaskIndex", "setCurrentTaskIndex", "getByIndex",
        }) |n| {
            requireDecl(B.percpu, n);
        }

        requireDecl(B, "syscall");
        for ([_][]const u8{
            "SyscallFrame", "MSR_FS_BASE", "init", "initForCpu",
            "setKernelRsp", "enterUserMode", "resumeSyscallFrame",
            "resumeTrapFrame", "switchToSchedStack", "rdmsr", "wrmsr",
        }) |n| {
            requireDecl(B.syscall, n);
        }

        requireDecl(B, "trap");
        for ([_][]const u8{ "TrapFrame", "IdtEntry", "init", "breakpointHitCount", "isUserFrame" }) |n| {
            requireDecl(B.trap, n);
        }

        requireDecl(B, "smp");
        for ([_][]const u8{
            "initAndBoot", "getOnlineCpuCount", "getIrqRedirCount",
            "isSmpReleased", "releaseApsIntoScheduler", "sendReschedIpi",
            "sendTlbShootdownIpiAllOthers", "enableInterruptControllerRouting",
            "calibrateAndStartTimer", "getTimerInitialCount",
        }) |n| {
            requireDecl(B.smp, n);
        }

        requireDecl(B, "sec");
        for ([_][]const u8{
            "SelfTestResults", "enableHardwareProtectionsForCpu",
            "runKernelSecuritySelfTests", "getSelfTestResults",
            "isWpEnabled", "isNxeEnabled", "isSmepEnabled",
            "isSmapEnabled", "hardenedCpuCount", "formatProcSecurity",
        }) |n| {
            requireDecl(B.sec, n);
        }

        requireDecl(B, "entropy");
        requireDecl(B.entropy, "sampleHardwareWords");

        requireDecl(B, "time");
        requireDecl(B.time, "readCycles");
        requireDecl(B.time, "cpuid");

        requireDecl(B, "platform");
        for ([_][]const u8{
            "QemuExitCode", "qemuExit", "qemuExitSuccess", "qemuExitFailure",
            "initEarlyDescriptors", "initInterruptTable", "maskLegacyPic",
        }) |n| {
            requireDecl(B.platform, n);
        }

        requireDecl(B, "io_port");
        for ([_][]const u8{ "outb", "inb", "outw", "inw", "outl", "inl", "ioWait" }) |n| {
            requireDecl(B.io_port, n);
        }
    }
}
