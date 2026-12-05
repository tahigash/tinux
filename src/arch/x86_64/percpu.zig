const std = @import("std");
const builtin = @import("builtin");

pub const MAX_CPUS: usize = 8;
pub const MAX_LOCK_DEPTH: usize = 16;
pub const IDLE_TASK_IDX: usize = std.math.maxInt(usize);

pub const MSR_GS_BASE: u32 = 0xC000_0101;
pub const MSR_KERNEL_GS_BASE: u32 = 0xC000_0102;

pub const CpuLocal = extern struct {
    self_ptr: usize align(64) = 0, // +0  (%gs:0) - align(64) gives 64B cache-line alignment & 128B stride
    kernel_rsp: usize = 0, // +8  (%gs:8)
    user_rsp: usize = 0, // +16 (%gs:16)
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
    sched_stack_top: usize = 0, // +88 (after 7-byte natural alignment pad)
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
        std.debug.assert(@offsetOf(CpuLocal, "cpu_id") == 24);
        std.debug.assert(@offsetOf(CpuLocal, "apic_id") == 28);
        std.debug.assert(@offsetOf(CpuLocal, "current_task_idx") == 32);
        std.debug.assert(@offsetOf(CpuLocal, "sched_stack_top") == 88);
    }
};

var cpu_locals: [MAX_CPUS]CpuLocal align(64) = @splat(.{});
var gs_initialized: bool = false;

inline fn wrmsrLocal(msr: u32, val: u64) void {
    if (comptime builtin.os.tag == .freestanding) {
        const low: u32 = @truncate(val);
        const high: u32 = @truncate(val >> 32);
        asm volatile ("wrmsr"
            :
            : [msr] "{ecx}" (msr),
              [low] "{eax}" (low),
              [high] "{edx}" (high),
            : .{ .memory = true }
        );
    }
}

pub fn initBsp() void {
    const base_addr = @intFromPtr(&cpu_locals[0]);
    const saved_krsp = cpu_locals[0].kernel_rsp;
    const saved_srsp = cpu_locals[0].sched_stack_top;
    cpu_locals[0] = .{
        .self_ptr = base_addr,
        .kernel_rsp = saved_krsp,
        .user_rsp = 0,
        .cpu_id = 0,
        .apic_id = 0,
        .current_task_idx = 0,
        .online = 1,
        .irq_depth = 0,
        .preempt_ticks = 0,
        .quantum_remaining = 2,
        .need_resched = 0,
        .lock_rank_top = 0,
        .sched_stack_top = saved_srsp,
    };
    if (comptime builtin.os.tag == .freestanding) {
        wrmsrLocal(MSR_GS_BASE, base_addr);
        wrmsrLocal(MSR_KERNEL_GS_BASE, 0);
    }
    @atomicStore(bool, &gs_initialized, true, .release);
}

pub fn initAp(cpu_id: u32, apic_id: u32) void {
    std.debug.assert(cpu_id < MAX_CPUS);
    const idx: usize = cpu_id;
    const base_addr = @intFromPtr(&cpu_locals[idx]);
    cpu_locals[idx] = .{
        .self_ptr = base_addr,
        .kernel_rsp = 0,
        .user_rsp = 0,
        .cpu_id = cpu_id,
        .apic_id = apic_id,
        .current_task_idx = 0,
        .online = 1,
        .irq_depth = 0,
        .preempt_ticks = 0,
        .quantum_remaining = 2,
        .need_resched = 0,
        .lock_rank_top = 0,
    };
    if (comptime builtin.os.tag == .freestanding) {
        wrmsrLocal(MSR_GS_BASE, base_addr);
        wrmsrLocal(MSR_KERNEL_GS_BASE, 0);
    }
}

pub fn isInitialized() bool {
    if (comptime builtin.os.tag != .freestanding) return false;
    return @atomicLoad(bool, &gs_initialized, .acquire);
}

pub inline fn current() *CpuLocal {
    if (comptime builtin.os.tag == .freestanding) {
        if (@atomicLoad(bool, &gs_initialized, .acquire)) {
            const ptr_val = asm volatile ("movq %%gs:0, %[ret]"
                : [ret] "=r" (-> usize),
            );
            if (ptr_val != 0) {
                return @ptrFromInt(ptr_val);
            }
        }
    }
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
