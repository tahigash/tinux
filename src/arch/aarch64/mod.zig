// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// AArch64 (QEMU virt) Hardware Abstraction Layer backend contract (TASK-039 -> TASK-040).

const std = @import("std");
const builtin = @import("builtin");

pub const pl011 = @import("pl011.zig");
pub const gicv2 = @import("gicv2.zig");
pub const timer_impl = @import("timer.zig");
pub const dtb = @import("dtb.zig");
pub const mmu_impl = @import("mmu.zig");
pub const virtio_mmio = @import("virtio_mmio.zig");
pub const elf_loader = @import("elf_loader.zig");
pub const syscall_abi = @import("syscall_abi.zig");
pub const kernel_main = @import("kernel_main.zig");

pub const arch_name: []const u8 = "aarch64";
pub const irq_controller_name: []const u8 = "gicv2";

// QEMU virt canonical MMIO bases (ARMv8-A, GICv2, PL011, VirtIO-MMIO).
pub const GICD_PHYS_BASE: usize = 0x0800_0000;
pub const GICC_PHYS_BASE: usize = 0x0801_0000;
pub const PL011_PHYS_BASE: usize = 0x0900_0000;
pub const VIRTIO_MMIO_PHYS_BASE: usize = 0x0A00_0000;
pub const VIRTIO_MMIO_STRIDE: usize = 0x0200;

// ARMv8-A 4-level translation table descriptor flags (4 KiB granule).
pub const PTE_VALID: u64 = 1 << 0;
pub const PTE_TABLE_OR_PAGE: u64 = 1 << 1;
pub const PTE_AF: u64 = 1 << 10;
pub const PTE_AP_USER: u64 = 1 << 6;
pub const PTE_AP_RO: u64 = 1 << 7;
pub const PTE_PXN: u64 = 1 << 53;
pub const PTE_UXN: u64 = 1 << 54;
pub const PTE_ADDR_MASK: u64 = 0x0000_FFFF_FFFF_F000;

pub inline fn pteIndex(vaddr: usize, level: u2) usize {
    const shift: u6 = switch (level) {
        0 => 39,
        1 => 30,
        2 => 21,
        3 => 12,
    };
    return (vaddr >> shift) & 0x1FF;
}

pub fn encodePageDescriptor(phys_addr: usize, user: bool, writable: bool, executable: bool) u64 {
    var desc: u64 = (@as(u64, phys_addr) & PTE_ADDR_MASK) | PTE_VALID | PTE_TABLE_OR_PAGE | PTE_AF | PTE_PXN;
    if (user) desc |= PTE_AP_USER;
    if (!writable) desc |= PTE_AP_RO;
    if (!executable or !user) desc |= PTE_UXN;
    return desc;
}

const is_aarch64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

var host_barrier_word: std.atomic.Value(u32) = .init(0);
var tls_base_shadow: u64 = 0;

pub const cpu = struct {
    pub inline fn relax() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("yield");
        } else {
            std.atomic.spinLoopHint();
        }
    }

    pub inline fn halt() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("wfi" ::: .{ .memory = true });
        }
    }

    pub inline fn debugBreak() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("brk #0");
        }
    }

    pub inline fn framePointer() usize {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mov %[ret], x29"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }

    pub fn setTlsBase(addr: u64) void {
        tls_base_shadow = addr;
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr tpidr_el0, %[val]"
                :
                : [val] "r" (addr),
                : .{ .memory = true }
            );
        }
    }

    pub fn getTlsBase() u64 {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mrs %[ret], tpidr_el0"
                : [ret] "=r" (-> u64),
            );
        }
        return tls_base_shadow;
    }

    pub fn saveFpuState(state: *align(16) [512]u8) void {
        _ = state;
    }

    pub fn restoreFpuState(state: *align(16) const [512]u8) void {
        _ = state;
    }
};

pub const irq = struct {
    // GICv2 SGI/PPI/SPI INTIDs planned for TASK-040.
    pub const TIMER_VECTOR: u8 = 30;
    pub const RESCHED_VECTOR: u8 = 0;
    pub const TLB_VECTOR: u8 = 1;
    pub const VIRTIO_BLK_VECTOR: u8 = 48;
    pub const VIRTIO_NET_VECTOR: u8 = 49;
    pub const VIRTIO_FS_VECTOR: u8 = 50;

    pub inline fn disable() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr daifset, #2" ::: .{ .memory = true });
        }
    }

    pub inline fn enable() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr daifclr, #2" ::: .{ .memory = true });
        }
    }

    pub inline fn saveFlags() u64 {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mrs %[ret], daif"
                : [ret] "=r" (-> u64),
            );
        }
        return 0;
    }

    pub inline fn restoreFlags(flags: u64) void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr daif, %[val]"
                :
                : [val] "r" (flags),
                : .{ .memory = true }
            );
        }
    }

    pub inline fn saveAndDisable() u64 {
        const flags = saveFlags();
        disable();
        return flags;
    }

    pub inline fn restore(saved_flags: u64) void {
        restoreFlags(saved_flags);
    }

    pub inline fn waitForInterruptDisabled() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr daifclr, #2\n wfi\n msr daifset, #2" ::: .{ .memory = true });
        }
    }

    pub inline fn pollInterruptDisabled() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr daifclr, #2\n yield\n msr daifset, #2" ::: .{ .memory = true });
        }
    }

    pub fn sendEoi() void {
        if (comptime is_aarch64_freestanding) {
            const iar = gicv2.acknowledge();
            gicv2.endOfInterrupt(iar);
        }
    }
    pub fn sendLegacyPicEoi(_: u8) void {}
    pub fn isIoapicActive() bool {
        return false;
    }
    pub fn routeLevelLowIrq(_: u8, _: u8, _: u8, _: bool) void {}
    pub fn currentIrqTargetId() u8 {
        return 0;
    }
};

pub const barrier = struct {
    pub inline fn read() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("dmb ld" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }

    pub inline fn write() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("dmb st" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }

    pub inline fn full() void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("dmb sy" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }
};

pub const mmu = struct {
    pub inline fn invlpg(vaddr: usize) void {
        if (comptime is_aarch64_freestanding) {
            const page = vaddr >> 12;
            asm volatile ("dsb ishst\n tlbi vaae1is, %[p]\n dsb ish\n isb"
                :
                : [p] "r" (page),
                : .{ .memory = true }
            );
        }
    }

    pub inline fn readPageTableRoot() usize {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mrs %[ret], ttbr0_el1"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }

    pub inline fn writePageTableRoot(phys: usize) void {
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr ttbr0_el1, %[p]\n isb\n tlbi vmalle1is\n dsb ish\n isb"
                :
                : [p] "r" (phys),
                : .{ .memory = true }
            );
        }
    }

    pub inline fn readFaultAddress() usize {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mrs %[ret], far_el1"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }
};

pub const percpu = struct {
    pub const MAX_CPUS: usize = 8;
    pub const MAX_LOCK_DEPTH: usize = 16;
    pub const IDLE_TASK_IDX: usize = std.math.maxInt(usize);

    pub const CpuLocal = extern struct {
        self_ptr: usize align(64) = 0, // +0 (TPIDR_EL1)
        kernel_rsp: usize = 0, // +8
        user_rsp: usize = 0, // +16
        cpu_id: u32 = 0, // +24
        apic_id: u32 = 0, // +28
        current_task_idx: usize = 0, // +32
        online: u32 = 0, // +40
        irq_depth: u32 = 0, // +44
        preempt_ticks: u64 = 0, // +48
        quantum_remaining: u32 = 2, // +56
        need_resched: u32 = 0, // +60
        lock_rank_top: u8 = 0, // +64
        lock_rank_stack: [MAX_LOCK_DEPTH]u8 = @splat(0), // +65..80
        sched_stack_top: usize = 0, // +88
        resched_ipi_count: u64 = 0, // +96
        tlb_shootdown_count: u64 = 0, // +104
        idle_ticks: u64 = 0, // +112
        irq_lock_rank_top: u8 = 0, // +120
        irq_lock_rank_stack: [7]u8 = @splat(0), // +121..127
        smep_probe_fixup: usize = 0, // +128

        comptime {
            std.debug.assert(@alignOf(CpuLocal) == 64);
            std.debug.assert(@sizeOf(CpuLocal) == 192);
            std.debug.assert(@offsetOf(CpuLocal, "self_ptr") == 0);
            std.debug.assert(@offsetOf(CpuLocal, "kernel_rsp") == 8);
            std.debug.assert(@offsetOf(CpuLocal, "user_rsp") == 16);
            std.debug.assert(@offsetOf(CpuLocal, "current_task_idx") == 32);
            std.debug.assert(@offsetOf(CpuLocal, "sched_stack_top") == 88);
        }
    };

    var cpu_locals: [MAX_CPUS]CpuLocal align(64) = @splat(.{});
    var initialized: bool = false;

    pub fn initBsp() void {
        const base = @intFromPtr(&cpu_locals[0]);
        cpu_locals[0].self_ptr = base;
        cpu_locals[0].cpu_id = 0;
        cpu_locals[0].online = 1;
        if (comptime is_aarch64_freestanding) {
            asm volatile ("msr tpidr_el1, %[base]"
                :
                : [base] "r" (base),
                : .{ .memory = true }
            );
        }
        @atomicStore(bool, &initialized, true, .release);
    }

    pub fn initAp(cpu_id: u32, hw_id: u32) void {
        std.debug.assert(cpu_id < MAX_CPUS);
        const base = @intFromPtr(&cpu_locals[cpu_id]);
        cpu_locals[cpu_id].self_ptr = base;
        cpu_locals[cpu_id].cpu_id = cpu_id;
        cpu_locals[cpu_id].apic_id = hw_id;
        cpu_locals[cpu_id].online = 1;
    }

    pub fn isInitialized() bool {
        return @atomicLoad(bool, &initialized, .acquire);
    }

    pub inline fn current() *CpuLocal {
        return &cpu_locals[0];
    }

    pub inline fn currentCpuId() u32 {
        return current().cpu_id;
    }

    pub inline fn currentTaskIndex() usize {
        return current().current_task_idx;
    }

    pub inline fn setCurrentTaskIndex(idx: usize) void {
        current().current_task_idx = idx;
    }

    pub fn getByIndex(cpu_id: usize) *CpuLocal {
        std.debug.assert(cpu_id < MAX_CPUS);
        return &cpu_locals[cpu_id];
    }
};

pub const syscall = struct {
    pub const MSR_FS_BASE: u32 = 0;

    pub const SyscallFrame = extern struct {
        x: [31]u64 = @splat(0),
        sp_el0: u64 = 0,
        elr_el1: u64 = 0,
        spsr_el1: u64 = 0,
        esr_el1: u64 = 0,
        _pad0: u64 = 0,

        comptime {
            std.debug.assert(@sizeOf(SyscallFrame) == 288);
            std.debug.assert(@offsetOf(SyscallFrame, "sp_el0") == 248);
            std.debug.assert(@offsetOf(SyscallFrame, "elr_el1") == 256);
            std.debug.assert(@offsetOf(SyscallFrame, "spsr_el1") == 264);
        }
    };

    pub fn init() void {}
    pub fn initForCpu() void {}
    pub fn setKernelRsp(rsp: usize) void {
        percpu.current().kernel_rsp = rsp;
    }

    pub fn enterUserMode(_: usize, _: usize) noreturn {
        while (true) {
            cpu.halt();
        }
    }

    pub fn resumeSyscallFrame(_: *SyscallFrame) noreturn {
        while (true) {
            cpu.halt();
        }
    }

    pub fn resumeTrapFrame(_: *const anyopaque) noreturn {
        while (true) {
            cpu.halt();
        }
    }

    pub fn switchToSchedStack(
        _: usize,
        entry: *const fn (usize) callconv(.c) noreturn,
        arg: usize,
    ) noreturn {
        entry(arg);
    }

    pub inline fn rdmsr(_: u32) u64 {
        return 0;
    }

    pub inline fn wrmsr(_: u32, _: u64) void {}
};

pub const trap = struct {
    pub const TrapFrame = syscall.SyscallFrame;
    pub const IdtEntry = extern struct {
        low: u64 = 0,
        high: u64 = 0,

        comptime {
            std.debug.assert(@sizeOf(IdtEntry) == 16);
        }
    };

    var bp_count: usize = 0;

    pub fn init() void {}

    pub fn breakpointHitCount() usize {
        return bp_count;
    }

    pub inline fn isUserFrame(frame: *const TrapFrame) bool {
        // SPSR_EL1[3:0] == 0 indicates EL0 user execution state.
        return (frame.spsr_el1 & 0xF) == 0;
    }
};

pub const smp = struct {
    pub fn initAndBoot(_: usize) usize {
        return 1;
    }

    pub fn getOnlineCpuCount() usize {
        return 1;
    }

    pub fn getIrqRedirCount() u32 {
        return 0;
    }

    pub fn isSmpReleased() bool {
        return false;
    }

    pub fn releaseApsIntoScheduler(_: *const fn () callconv(.c) noreturn) void {}
    pub fn sendReschedIpi(_: usize) void {}
    pub fn sendTlbShootdownIpiAllOthers() void {}
    pub fn enableInterruptControllerRouting() void {}
    pub fn calibrateAndStartTimer(_: u32) void {}
    pub fn getTimerInitialCount() u32 {
        return 0;
    }
};

pub const sec = struct {
    pub const SelfTestResults = struct {
        ran: bool = false,
        wp_ro_blocked: bool = false,
        smap_blocked: bool = false,
        smep_blocked: bool = false,
        kstack_guard_blocked: bool = false,
        uaccess_efault_recovered: bool = false,
        kernel_wx_violations: usize = 0,
    };

    pub fn enableHardwareProtectionsForCpu() void {}
    pub fn runKernelSecuritySelfTests() void {}
    pub fn getSelfTestResults() SelfTestResults {
        return .{};
    }
    pub inline fn isWpEnabled() bool {
        return false;
    }
    pub inline fn isNxeEnabled() bool {
        return false;
    }
    pub inline fn isSmepEnabled() bool {
        return false;
    }
    pub inline fn isSmapEnabled() bool {
        return false;
    }
    pub fn hardenedCpuCount() u32 {
        return 0;
    }
    pub fn formatProcSecurity(out: []u8) []const u8 {
        return std.fmt.bufPrint(out, "arch: aarch64\n", .{}) catch out[0..0];
    }
};

pub const entropy = struct {
    pub fn sampleHardwareWords() ?[8]u64 {
        return null;
    }
};

pub const time = struct {
    pub const CpuidResult = struct {
        eax: u32 = 0,
        ebx: u32 = 0,
        ecx: u32 = 0,
        edx: u32 = 0,
    };

    pub inline fn readCycles() u64 {
        if (comptime is_aarch64_freestanding) {
            return asm volatile ("mrs %[ret], cntvct_el0"
                : [ret] "=r" (-> u64),
            );
        }
        return 0;
    }

    pub fn cpuid(_: u32, _: u32) CpuidResult {
        return .{};
    }
};

pub const platform = struct {
    pub const QemuExitCode = enum(u8) {
        success = 0x10,
        failure = 0x11,
    };

    pub fn qemuExit(_: QemuExitCode) noreturn {
        while (true) {
            cpu.halt();
        }
    }

    pub inline fn qemuExitSuccess() noreturn {
        qemuExit(.success);
    }

    pub inline fn qemuExitFailure() noreturn {
        qemuExit(.failure);
    }

    pub fn initEarlyDescriptors() void {
        percpu.initBsp();
    }

    pub fn initInterruptTable() void {}
    pub fn maskLegacyPic() void {}
};

pub const io_port = struct {
    pub inline fn outb(_: u16, _: u8) void {}
    pub inline fn inb(_: u16) u8 {
        return 0;
    }
    pub inline fn outw(_: u16, _: u16) void {}
    pub inline fn inw(_: u16) u16 {
        return 0;
    }
    pub inline fn outl(_: u16, _: u32) void {}
    pub inline fn inl(_: u16) u32 {
        return 0;
    }
    pub inline fn ioWait() void {}
};
