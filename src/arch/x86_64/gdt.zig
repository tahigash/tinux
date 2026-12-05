const std = @import("std");
const percpu = @import("percpu.zig");

pub const MAX_CPUS: usize = percpu.MAX_CPUS;

// Canonical selectors defined in SPEC_TASK_002
pub const KERNEL_CODE_SEL: u16 = 0x08;
pub const KERNEL_DATA_SEL: u16 = 0x10;
pub const USER_DATA_SEL: u16 = 0x18 | 3;
pub const USER_CODE_SEL: u16 = 0x20 | 3;
pub const TSS_SEL: u16 = 0x28;

// Backward-compatibility aliases
pub const KERNEL_CS: u16 = KERNEL_CODE_SEL;
pub const KERNEL_DS: u16 = KERNEL_DATA_SEL;
pub const USER_DS: u16 = USER_DATA_SEL;
pub const USER_CS: u16 = USER_CODE_SEL;

pub const Tss = extern struct {
    reserved0: u32 align(1) = 0,
    rsp0: u64 align(1) = 0,
    rsp1: u64 align(1) = 0,
    rsp2: u64 align(1) = 0,
    reserved1: u64 align(1) = 0,
    ist1: u64 align(1) = 0,
    ist2: u64 align(1) = 0,
    ist3: u64 align(1) = 0,
    ist4: u64 align(1) = 0,
    ist5: u64 align(1) = 0,
    ist6: u64 align(1) = 0,
    ist7: u64 align(1) = 0,
    reserved2: u64 align(1) = 0,
    reserved3: u16 align(1) = 0,
    iomap_base: u16 align(1) = @sizeOf(Tss),

    comptime {
        std.debug.assert(@sizeOf(Tss) == 104);
        std.debug.assert(@offsetOf(Tss, "reserved0") == 0);
        std.debug.assert(@offsetOf(Tss, "rsp0") == 4);
        std.debug.assert(@offsetOf(Tss, "ist1") == 36);
        std.debug.assert(@offsetOf(Tss, "iomap_base") == 102);
    }
};

const BASE_GDT_TEMPLATE = [7]u64{
    0x0000000000000000, // 0x00: Null
    0x00209A0000000000, // 0x08: Kernel Code 64
    0x0000920000000000, // 0x10: Kernel Data
    0x0000F20000000000, // 0x18: User Data
    0x0020FA0000000000, // 0x20: User Code 64
    0x0000000000000000, // 0x28: TSS Low (Filled at initForCpu)
    0x0000000000000000, // 0x30: TSS High (Filled at initForCpu)
};

var percpu_gdts: [MAX_CPUS][7]u64 align(16) = @splat(BASE_GDT_TEMPLATE);
pub var percpu_tss: [MAX_CPUS]Tss align(16) = @splat(.{});
var percpu_df_stacks: [MAX_CPUS][16384]u8 align(16) = undefined;
var percpu_gdtrs: [MAX_CPUS][10]u8 align(16) = undefined;

pub fn initForCpu(cpu_id: usize) void {
    std.debug.assert(cpu_id < MAX_CPUS);

    // 1. Configure per-CPU TSS and IST1 for Double Fault (#DF) handler
    percpu_tss[cpu_id] = .{
        .ist1 = @intFromPtr(&percpu_df_stacks[cpu_id]) + percpu_df_stacks[cpu_id].len,
        .iomap_base = @sizeOf(Tss),
    };

    // 2. Construct fresh 16-byte Available 64-bit TSS descriptor (type 0x89)
    percpu_gdts[cpu_id] = BASE_GDT_TEMPLATE;
    const tss_base: u64 = @intFromPtr(&percpu_tss[cpu_id]);
    const tss_limit: u64 = @sizeOf(Tss) - 1; // 103

    // Low 64 bits (Index 5, 0x28)
    percpu_gdts[cpu_id][5] = (tss_limit & 0xFFFF) |
        ((tss_base & 0xFFFFFF) << 16) |
        (@as(u64, 0x89) << 40) |
        (((tss_limit >> 16) & 0xF) << 48) |
        (((tss_base >> 24) & 0xFF) << 56);

    // High 64 bits (Index 6, 0x30)
    percpu_gdts[cpu_id][6] = tss_base >> 32;

    // 3. Populate 10-byte GDTR descriptor buffer
    const gdt_limit: u16 = @intCast(@sizeOf([7]u64) - 1);
    const gdt_base: u64 = @intFromPtr(&percpu_gdts[cpu_id]);
    std.mem.writeInt(u16, percpu_gdtrs[cpu_id][0..2], gdt_limit, .little);
    std.mem.writeInt(u64, percpu_gdtrs[cpu_id][2..10], gdt_base, .little);

    // 4. Load GDTR, reload CS via far return, reload data segments with 0x10, and load TSS via ltr.
    // Note: moving $0x10 into %gs clears MSR_GS_BASE, so percpu.initBsp/initAp must run strictly after this.
    asm volatile (
        \\ lgdtq (%%rcx)
        \\ pushq $0x08
        \\ leaq 1f(%%rip), %%rax
        \\ pushq %%rax
        \\ lretq
        \\ 1:
        \\ movw $0x10, %%ax
        \\ movw %%ax, %%ds
        \\ movw %%ax, %%es
        \\ movw %%ax, %%fs
        \\ movw %%ax, %%gs
        \\ movw %%ax, %%ss
        \\ movw $0x28, %%ax
        \\ ltr %%ax
        :
        : [gdtr] "{rcx}" (&percpu_gdtrs[cpu_id]),
        : .{ .rax = true, .memory = true }
    );
}

pub fn init() void {
    initForCpu(0);
}

pub fn setKernelStackForCpu(cpu_id: usize, rsp0: u64) void {
    std.debug.assert(cpu_id < MAX_CPUS);
    percpu_tss[cpu_id].rsp0 = rsp0;
}

pub fn setKernelStack(rsp0: u64) void {
    setKernelStackForCpu(percpu.currentCpuId(), rsp0);
}

pub fn setKernelRsp(rsp: usize) void {
    setKernelStack(rsp);
}
