// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// x86_64 Hardware Abstraction Layer backend (Framekernel Layer 1 TCB).

const std = @import("std");
const builtin = @import("builtin");

pub const io = @import("io.zig");
pub const gdt = @import("gdt.zig");
pub const percpu_impl = @import("percpu.zig");
pub const idt = @import("idt.zig");
pub const extable = @import("extable.zig");
pub const cpu_sec = @import("cpu_sec.zig");
pub const apic = @import("apic.zig");
pub const syscall_impl = @import("syscall.zig");

pub const arch_name: []const u8 = "x86_64";
pub const irq_controller_name: []const u8 = "lapic+ioapic";

var host_barrier_word: std.atomic.Value(u32) = .init(0);

pub const cpu = struct {
    pub inline fn relax() void {
        if (comptime builtin.os.tag == .freestanding) {
            io.cpuRelax();
        } else {
            std.atomic.spinLoopHint();
        }
    }

    pub inline fn halt() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("hlt" ::: .{ .memory = true });
        }
    }

    pub inline fn debugBreak() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("int3");
        }
    }

    pub inline fn framePointer() usize {
        if (comptime builtin.os.tag == .freestanding) {
            return asm volatile ("mov %%rbp, %[ret]"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }

    pub fn setTlsBase(addr: u64) void {
        if (comptime builtin.os.tag == .freestanding) {
            syscall_impl.wrmsr(syscall_impl.MSR_FS_BASE, addr);
        }
    }

    pub fn getTlsBase() u64 {
        if (comptime builtin.os.tag == .freestanding) {
            return syscall_impl.rdmsr(syscall_impl.MSR_FS_BASE);
        }
        return 0;
    }

    pub fn saveFpuState(state: *align(16) [512]u8) void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("fxsave64 (%[ptr])"
                :
                : [ptr] "r" (state),
                : .{ .memory = true }
            );
        }
    }

    pub fn restoreFpuState(state: *align(16) const [512]u8) void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("fxrstor64 (%[ptr])"
                :
                : [ptr] "r" (state),
                : .{ .memory = true }
            );
        }
    }
};

pub const irq = struct {
    pub const TIMER_VECTOR: u8 = apic.LAPIC_TIMER_VECTOR;
    pub const RESCHED_VECTOR: u8 = apic.LAPIC_RESCHED_VECTOR;
    pub const TLB_VECTOR: u8 = apic.LAPIC_TLB_VECTOR;
    pub const VIRTIO_BLK_VECTOR: u8 = apic.VIRTIO_BLK_VECTOR;
    pub const VIRTIO_NET_VECTOR: u8 = apic.VIRTIO_NET_VECTOR;
    pub const VIRTIO_FS_VECTOR: u8 = apic.VIRTIO_FS_VECTOR;

    pub inline fn disable() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("cli" ::: .{ .memory = true });
        }
    }

    pub inline fn enable() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("sti" ::: .{ .memory = true });
        }
    }

    pub inline fn saveFlags() u64 {
        if (comptime builtin.os.tag == .freestanding) {
            return asm volatile (
                \\ pushfq
                \\ popq %[flags]
                : [flags] "=r" (-> u64),
                :
                : .{ .memory = true }
            );
        }
        return 0;
    }

    pub inline fn restoreFlags(flags: u64) void {
        if (comptime builtin.os.tag == .freestanding) {
            if ((flags & 0x200) != 0) {
                asm volatile ("sti" ::: .{ .memory = true });
            } else {
                asm volatile ("cli" ::: .{ .memory = true });
            }
        }
    }

    pub inline fn saveAndDisable() u64 {
        if (comptime builtin.os.tag == .freestanding) {
            return asm volatile (
                \\ pushfq
                \\ popq %[flags]
                \\ cli
                : [flags] "=r" (-> u64),
                :
                : .{ .memory = true }
            );
        }
        return 0;
    }

    pub inline fn restore(saved_flags: u64) void {
        if (comptime builtin.os.tag == .freestanding) {
            if ((saved_flags & 0x200) != 0) {
                asm volatile ("sti" ::: .{ .memory = true });
            }
        }
    }

    pub inline fn waitForInterruptDisabled() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
        }
    }

    pub inline fn pollInterruptDisabled() void {
        if (comptime builtin.os.tag == .freestanding) {
            // Execute `nop` after `sti` so the 1-instruction interrupt shadow ends before `cli`.
            asm volatile ("sti; nop; pause; cli" ::: .{ .memory = true });
        }
    }

    pub fn sendEoi() void {
        if (comptime builtin.os.tag == .freestanding) {
            apic.sendEoi();
        }
    }

    pub fn sendLegacyPicEoi(irq_line: u8) void {
        if (comptime builtin.os.tag == .freestanding) {
            if (irq_line >= 8) {
                io.outb(0xA0, 0x20);
            }
            io.outb(0x20, 0x20);
        }
    }

    pub fn isIoapicActive() bool {
        return apic.isIoapicActive();
    }

    pub fn routeLevelLowIrq(irq_line: u8, vector: u8, dest_id: u8, masked: bool) void {
        if (comptime builtin.os.tag == .freestanding) {
            apic.routeIoapicLevelLowIrq(irq_line, vector, dest_id, masked);
        }
    }

    pub fn currentIrqTargetId() u8 {
        if (comptime builtin.os.tag == .freestanding) {
            return @truncate(apic.readLapicId());
        }
        return 0;
    }
};

pub const barrier = struct {
    pub inline fn read() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("lfence" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }

    pub inline fn write() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("sfence" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }

    pub inline fn full() void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("mfence" ::: .{ .memory = true });
        } else {
            _ = host_barrier_word.fetchAdd(0, .seq_cst);
        }
    }
};

pub const mmu = struct {
    pub inline fn invlpg(vaddr: usize) void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("invlpg (%%rax)"
                :
                : [vaddr] "{rax}" (vaddr),
                : .{ .memory = true }
            );
        }
    }

    pub inline fn readPageTableRoot() usize {
        if (comptime builtin.os.tag == .freestanding) {
            return asm volatile ("mov %%cr3, %[ret]"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }

    pub inline fn writePageTableRoot(phys: usize) void {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("mov %[phys], %%cr3"
                :
                : [phys] "r" (phys),
                : .{ .memory = true }
            );
        }
    }

    pub inline fn readFaultAddress() usize {
        if (comptime builtin.os.tag == .freestanding) {
            return asm volatile ("mov %%cr2, %[ret]"
                : [ret] "=r" (-> usize),
            );
        }
        return 0;
    }
};

pub const percpu = struct {
    pub const CpuLocal = percpu_impl.CpuLocal;
    pub const MAX_CPUS: usize = percpu_impl.MAX_CPUS;
    pub const MAX_LOCK_DEPTH: usize = percpu_impl.MAX_LOCK_DEPTH;
    pub const IDLE_TASK_IDX: usize = percpu_impl.IDLE_TASK_IDX;

    pub fn initBsp() void {
        percpu_impl.initBsp();
    }

    pub fn initAp(cpu_id: u32, apic_id: u32) void {
        percpu_impl.initAp(cpu_id, apic_id);
    }

    pub fn isInitialized() bool {
        return percpu_impl.isInitialized();
    }

    pub inline fn current() *CpuLocal {
        return percpu_impl.current();
    }

    pub inline fn currentCpuId() u32 {
        return percpu_impl.currentCpuId();
    }

    pub inline fn currentTaskIndex() usize {
        return percpu_impl.currentTaskIndex();
    }

    pub inline fn setCurrentTaskIndex(idx: usize) void {
        percpu_impl.setCurrentTaskIndex(idx);
    }

    pub fn getByIndex(cpu_id: usize) *CpuLocal {
        return percpu_impl.getByIndex(cpu_id);
    }
};

pub const syscall = struct {
    pub const SyscallFrame = syscall_impl.SyscallFrame;
    pub const MSR_FS_BASE: u32 = syscall_impl.MSR_FS_BASE;

    pub fn init() void {
        syscall_impl.init();
    }

    pub fn initForCpu() void {
        syscall_impl.initForCpu();
    }

    pub fn setKernelRsp(rsp: usize) void {
        syscall_impl.setKernelRsp(rsp);
    }

    pub fn enterUserMode(entry_rip: usize, user_rsp: usize) noreturn {
        syscall_impl.enterUserMode(entry_rip, user_rsp);
    }

    pub fn resumeSyscallFrame(frame: *SyscallFrame) noreturn {
        syscall_impl.resumeSyscallFrame(frame);
    }

    pub fn resumeTrapFrame(frame: *const anyopaque) noreturn {
        syscall_impl.resumeTrapFrame(frame);
    }

    pub fn switchToSchedStack(
        sched_rsp: usize,
        entry: *const fn (usize) callconv(.c) noreturn,
        arg: usize,
    ) noreturn {
        syscall_impl.switchToSchedStack(sched_rsp, entry, arg);
    }

    pub inline fn rdmsr(msr: u32) u64 {
        return syscall_impl.rdmsr(msr);
    }

    pub inline fn wrmsr(msr: u32, val: u64) void {
        syscall_impl.wrmsr(msr, val);
    }
};

pub const trap = struct {
    pub const TrapFrame = idt.TrapFrame;
    pub const IdtEntry = idt.IdtEntry;

    pub fn init() void {
        idt.init();
    }

    pub fn breakpointHitCount() usize {
        return idt.breakpoint_hit_count;
    }

    pub inline fn isUserFrame(frame: *const TrapFrame) bool {
        return (frame.cs & 3) != 0;
    }
};

pub const smp = struct {
    pub fn initAndBoot(target_cpus: usize) usize {
        return apic.initAndBootSmp(target_cpus);
    }

    pub fn getOnlineCpuCount() usize {
        return apic.getOnlineCpuCount();
    }

    pub fn getIrqRedirCount() u32 {
        return apic.getIoapicRedirCount();
    }

    pub fn isSmpReleased() bool {
        return apic.isSmpReleased();
    }

    pub fn releaseApsIntoScheduler(ap_entry_fn: *const fn () callconv(.c) noreturn) void {
        apic.releaseApsIntoScheduler(ap_entry_fn);
    }

    pub fn sendReschedIpi(target_cpu_idx: usize) void {
        if (comptime builtin.os.tag == .freestanding) {
            const target_apic = percpu_impl.getByIndex(target_cpu_idx).apic_id;
            apic.sendIpi(target_apic, apic.LAPIC_RESCHED_VECTOR);
        }
    }

    pub fn sendTlbShootdownIpiAllOthers() void {
        if (comptime builtin.os.tag == .freestanding) {
            apic.sendIpiAllExcludingSelf(apic.LAPIC_TLB_VECTOR);
        }
    }

    pub fn enableInterruptControllerRouting() void {
        apic.enableIoapicRouting();
    }

    pub fn calibrateAndStartTimer(target_hz: u32) void {
        apic.calibrateAndStartLapicTimer(target_hz);
    }

    pub fn getTimerInitialCount() u32 {
        return apic.getLapicInitialCount();
    }
};

pub const sec = struct {
    pub const SelfTestResults = cpu_sec.SelfTestResults;

    pub fn enableHardwareProtectionsForCpu() void {
        cpu_sec.enableHardwareProtectionsForCpu();
    }

    pub fn runKernelSecuritySelfTests() void {
        cpu_sec.runKernelSecuritySelfTests();
    }

    pub fn getSelfTestResults() SelfTestResults {
        return cpu_sec.getSelfTestResults();
    }

    pub inline fn isWpEnabled() bool {
        return cpu_sec.isWpEnabled();
    }

    pub inline fn isNxeEnabled() bool {
        return cpu_sec.isNxeEnabled();
    }

    pub inline fn isSmepEnabled() bool {
        return cpu_sec.isSmepEnabled();
    }

    pub inline fn isSmapEnabled() bool {
        return cpu_sec.isSmapEnabled();
    }

    pub fn hardenedCpuCount() u32 {
        return cpu_sec.hardenedCpuCount();
    }

    pub fn formatProcSecurity(out: []u8) []const u8 {
        return cpu_sec.formatProcSecurity(out);
    }
};

pub const entropy = struct {
    pub fn sampleHardwareWords() ?[8]u64 {
        if (comptime builtin.os.tag != .freestanding) return null;
        const CpuidRes = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };
        const cpuid1 = blk: {
            var eax: u32 = 1;
            var ebx: u32 = 0;
            var ecx: u32 = 0;
            var edx: u32 = 0;
            asm volatile ("cpuid"
                : [eax] "+{eax}" (eax),
                  [ebx] "={ebx}" (ebx),
                  [ecx] "+{ecx}" (ecx),
                  [edx] "={edx}" (edx),
            );
            break :blk CpuidRes{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
        };
        const has_rdrand = (cpuid1.ecx & (@as(u32, 1) << 30)) != 0;

        var max_leaf: u32 = 0;
        {
            var ebx: u32 = 0;
            var ecx: u32 = 0;
            var edx: u32 = 0;
            asm volatile ("cpuid"
                : [eax] "+{eax}" (max_leaf),
                  [ebx] "={ebx}" (ebx),
                  [ecx] "={ecx}" (ecx),
                  [edx] "={edx}" (edx),
            );
        }
        var has_rdseed = false;
        if (max_leaf >= 7) {
            var eax7: u32 = 7;
            var ebx7: u32 = 0;
            var ecx7: u32 = 0;
            var edx7: u32 = 0;
            asm volatile ("cpuid"
                : [eax] "+{eax}" (eax7),
                  [ebx] "={ebx}" (ebx7),
                  [ecx] "={ecx}" (ecx7),
                  [edx] "={edx}" (edx7),
            );
            has_rdseed = (ebx7 & (@as(u32, 1) << 18)) != 0;
        }

        var words: [8]u64 = @splat(0);
        if (has_rdseed) {
            for (0..4) |i| {
                var val: u64 = 0;
                var ok: u8 = 0;
                asm volatile (
                    \\ rdseed %[val]
                    \\ setc %[ok]
                    : [val] "=r" (val),
                      [ok] "=r" (ok),
                    :
                    : .{ .cc = true }
                );
                words[i] = if (ok != 0) val else io.readTsc();
            }
        }
        if (has_rdrand) {
            for (4..8) |i| {
                var val: u64 = 0;
                var ok: u8 = 0;
                asm volatile (
                    \\ rdrand %[val]
                    \\ setc %[ok]
                    : [val] "=r" (val),
                      [ok] "=r" (ok),
                    :
                    : .{ .cc = true }
                );
                words[i] = if (ok != 0) val else io.readTsc();
            }
        }
        if (!has_rdseed and !has_rdrand) return null;
        return words;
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
        if (comptime builtin.os.tag == .freestanding) {
            return io.readTsc();
        }
        return 0;
    }

    pub fn cpuid(leaf: u32, subleaf: u32) CpuidResult {
        if (comptime builtin.os.tag == .freestanding and builtin.cpu.arch == .x86_64) {
            var eax: u32 = leaf;
            var ebx: u32 = 0;
            var ecx: u32 = subleaf;
            var edx: u32 = 0;
            asm volatile ("cpuid"
                : [eax] "+{eax}" (eax),
                  [ebx] "={ebx}" (ebx),
                  [ecx] "+{ecx}" (ecx),
                  [edx] "={edx}" (edx),
            );
            return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
        }
        return .{};
    }
};

pub const platform = struct {
    pub const QemuExitCode = io.QemuExitCode;

    pub fn qemuExit(code: QemuExitCode) noreturn {
        io.qemuExit(code);
    }

    pub inline fn qemuExitSuccess() noreturn {
        io.qemuExitSuccess();
    }

    pub inline fn qemuExitFailure() noreturn {
        io.qemuExitFailure();
    }

    pub fn initEarlyDescriptors() void {
        gdt.init();
        percpu_impl.initBsp();
    }

    pub fn initInterruptTable() void {
        idt.init();
    }

    pub fn maskLegacyPic() void {
        if (comptime builtin.os.tag == .freestanding) {
            io.outb(0x21, 0xFF);
            io.outb(0xA1, 0xFF);
        }
    }
};

pub const io_port = struct {
    pub inline fn outb(port: u16, val: u8) void {
        if (comptime builtin.os.tag == .freestanding) io.outb(port, val);
    }

    pub inline fn inb(port: u16) u8 {
        return if (comptime builtin.os.tag == .freestanding) io.inb(port) else 0;
    }

    pub inline fn outw(port: u16, val: u16) void {
        if (comptime builtin.os.tag == .freestanding) io.outw(port, val);
    }

    pub inline fn inw(port: u16) u16 {
        return if (comptime builtin.os.tag == .freestanding) io.inw(port) else 0;
    }

    pub inline fn outl(port: u16, val: u32) void {
        if (comptime builtin.os.tag == .freestanding) io.outl(port, val);
    }

    pub inline fn inl(port: u16) u32 {
        return if (comptime builtin.os.tag == .freestanding) io.inl(port) else 0;
    }

    pub inline fn ioWait() void {
        if (comptime builtin.os.tag == .freestanding) io.ioWait();
    }
};
