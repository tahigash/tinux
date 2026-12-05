const std = @import("std");
const builtin = @import("builtin");
const io = @import("io.zig");
const gdt = @import("gdt.zig");
const percpu = @import("percpu.zig");
const idt = @import("idt.zig");
const cpu_sec = @import("cpu_sec.zig");
const syscall_arch = @import("syscall.zig");
const vmm = @import("../../mm/vmm.zig");
const serial = @import("../../drivers/serial.zig");

pub const MAX_CPUS: usize = percpu.MAX_CPUS;
pub const AP_STACK_SIZE: usize = 16384;

pub const LAPIC_PHYS_BASE: usize = 0xFEE0_0000;
pub const IOAPIC_PHYS_BASE: usize = 0xFEC0_0000;

pub const LAPIC_REG_ID: usize = 0x0020;
pub const LAPIC_REG_VER: usize = 0x0030;
pub const LAPIC_REG_TPR: usize = 0x0080;
pub const LAPIC_REG_EOI: usize = 0x00B0;
pub const LAPIC_REG_SVR: usize = 0x00F0;
pub const LAPIC_REG_ICR_LOW: usize = 0x0300;
pub const LAPIC_REG_ICR_HIGH: usize = 0x0310;
pub const LAPIC_REG_LVT_TIMER: usize = 0x0320;
pub const LAPIC_REG_TMRINITCNT: usize = 0x0380;
pub const LAPIC_REG_TMRCURRCNT: usize = 0x0390;
pub const LAPIC_REG_TMRDIV: usize = 0x03E0;

pub const LAPIC_TIMER_VECTOR: u8 = 48;
pub const LAPIC_RESCHED_VECTOR: u8 = 49;
pub const LAPIC_TLB_VECTOR: u8 = 50;
pub const VIRTIO_BLK_VECTOR: u8 = 51;
pub const VIRTIO_NET_VECTOR: u8 = 52;
pub const VIRTIO_FS_VECTOR: u8 = 53;
pub const LAPIC_SPURIOUS_VECTOR: u8 = 255;

pub const TRAMPOLINE_ADDR: usize = 0x0000_8000;
pub const TRAMPOLINE_VECTOR: u8 = 0x08; // 0x08 * 0x1000 = 0x8000
pub const MAILBOX_CR3: usize = 0x0000_8F00;
pub const MAILBOX_RSP: usize = 0x0000_8F08;
pub const MAILBOX_ENTRY: usize = 0x0000_8F10;
pub const MAILBOX_READY: usize = 0x0000_8F18;
pub const MAILBOX_CPU_ID: usize = 0x0000_8F1C;

extern const ap_trampoline_start: u8;
extern const ap_trampoline_end: u8;

var ap_stacks: [MAX_CPUS][AP_STACK_SIZE]u8 align(16) = undefined;
var online_cpus: usize = 1;
var ioapic_max_entries: u32 = 0;
var ioapic_active: bool = false;
var lapic_timer_active: bool = false;
var lapic_initial_count: u32 = 0;
var ap_boot_cpu_id: u32 = 1;
var smp_released: std.atomic.Value(bool) = .init(false);
var ap_sched_entry: std.atomic.Value(usize) = .init(0);

pub const DeliveryShorthand = enum(u2) {
    no_shorthand = 0,
    self = 1,
    all_including_self = 2,
    all_excluding_self = 3,
};

pub inline fn lapicRead(reg_offset: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(LAPIC_PHYS_BASE + reg_offset))).*;
}

pub inline fn lapicWrite(reg_offset: usize, val: u32) void {
    @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(LAPIC_PHYS_BASE + reg_offset))).* = val;
}

pub inline fn ioapicRead(reg: u8) u32 {
    @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(IOAPIC_PHYS_BASE))).* = reg;
    return @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(IOAPIC_PHYS_BASE + 0x10))).*;
}

pub inline fn ioapicWrite(reg: u8, val: u32) void {
    @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(IOAPIC_PHYS_BASE))).* = reg;
    @as(*volatile u32, @ptrFromInt(vmm.physToKernelVirt(IOAPIC_PHYS_BASE + 0x10))).* = val;
}

pub fn readLapicId() u32 {
    return lapicRead(LAPIC_REG_ID) >> 24;
}

pub fn getOnlineCpuCount() usize {
    return @atomicLoad(usize, &online_cpus, .seq_cst);
}

pub fn getIoapicRedirCount() u32 {
    return ioapic_max_entries;
}

pub fn encodeIoapicRedir(
    vector: u8,
    dest_apic_id: u8,
    masked: bool,
    level_triggered: bool,
    active_low: bool,
) u64 {
    var entry: u64 = @as(u64, vector);
    // Delivery Mode = Fixed (000), Destination Mode = Physical (0)
    if (active_low) entry |= (@as(u64, 1) << 13);
    if (level_triggered) entry |= (@as(u64, 1) << 15);
    if (masked) entry |= (@as(u64, 1) << 16);
    entry |= (@as(u64, dest_apic_id) << 56);
    return entry;
}

pub fn computeLapicInitialCount(elapsed_10ms: u32, target_hz: u32) u32 {
    const hz: u64 = if (target_hz == 0) 100 else target_hz;
    const raw: u64 = (@as(u64, elapsed_10ms) * 100) / hz;
    const clamped: u64 = @min(@max(raw, 10_000), 0x0FFF_FFFF);
    return @intCast(clamped);
}

pub fn routeIoapicIrq(gsi: u8, vector: u8, dest_apic_id: u8, masked: bool) void {
    const entry = encodeIoapicRedir(vector, dest_apic_id, masked, false, false);
    const reg_low: u8 = @intCast(0x10 + (@as(u16, gsi) * 2));
    const reg_high: u8 = reg_low + 1;
    // Write destination high dword first so low unmasked write observes complete target
    ioapicWrite(reg_high, @truncate(entry >> 32));
    ioapicWrite(reg_low, @truncate(entry));
}

pub fn routeIoapicLevelLowIrq(gsi: u8, vector: u8, dest_apic_id: u8, masked: bool) void {
    const entry = encodeIoapicRedir(vector, dest_apic_id, masked, true, true);
    const reg_low: u8 = @intCast(0x10 + (@as(u16, gsi) * 2));
    const reg_high: u8 = reg_low + 1;
    ioapicWrite(reg_high, @truncate(entry >> 32));
    ioapicWrite(reg_low, @truncate(entry));
}

pub fn maskAllIoapicIrqs() void {
    const entries: u32 = if (ioapic_max_entries > 0) ioapic_max_entries else 24;
    var gsi: u8 = 0;
    while (gsi < entries and gsi < 64) : (gsi += 1) {
        routeIoapicIrq(gsi, 0x20 +% gsi, 0, true);
    }
}

pub fn enableIoapicRouting() void {
    // Mask legacy 8259A PIC Master/Slave IMR cleanly to prevent duplicate IRQs
    io.outb(0x21, 0xFF);
    io.outb(0xA1, 0xFF);

    if (ioapic_max_entries == 0) {
        const ver_reg = ioapicRead(0x01);
        ioapic_max_entries = ((ver_reg >> 16) & 0xFF) + 1;
    }

    maskAllIoapicIrqs();

    // Route COM1 UART GSI 4 -> IDT Vector 36 on BSP Local APIC ID
    const bsp_apic: u8 = @truncate(readLapicId());
    routeIoapicIrq(4, 36, bsp_apic, false);
    @atomicStore(bool, &ioapic_active, true, .seq_cst);
}

pub fn isIoapicActive() bool {
    return @atomicLoad(bool, &ioapic_active, .acquire);
}

pub fn sendEoi() void {
    lapicWrite(LAPIC_REG_EOI, 0);
}

pub fn calibrateAndStartLapicTimer(target_hz: u32) void {
    // 1. Mask LVT Timer and set divide-by-16 (0x3)
    lapicWrite(LAPIC_REG_LVT_TIMER, 0x0001_0000);
    lapicWrite(LAPIC_REG_TMRDIV, 0x0000_0003);

    // 2. Program 8254 PIT Channel 2 Mode 0 for 10 ms (1193182 / 100 = 11932 = 0x2E9C)
    const gate_base: u8 = (io.inb(0x61) & 0xFD) | 0x01; // Speaker off, Gate2 mask
    io.outb(0x61, gate_base & ~@as(u8, 0x01)); // Gate2 LOW before loading count
    io.outb(0x43, 0xB0); // Ch2, lobyte/hibyte, Mode 0, binary
    const pit_10ms: u16 = 11932;
    io.outb(0x42, @truncate(pit_10ms & 0xFF));
    io.outb(0x42, @truncate((pit_10ms >> 8) & 0xFF));

    // 3. Latch rising edge on Gate2 and start LAPIC down-counter from 0xFFFF_FFFF
    io.outb(0x61, gate_base | 0x01);
    lapicWrite(LAPIC_REG_TMRINITCNT, 0xFFFF_FFFF);

    // 4. Poll Port 0x61 Bit 5 (OUT2 goes high after 10 ms)
    var polls: usize = 0;
    while ((io.inb(0x61) & 0x20) == 0 and polls < 10_000_000) : (polls += 1) {
        asm volatile ("pause");
    }

    const curr = lapicRead(LAPIC_REG_TMRCURRCNT);
    lapicWrite(LAPIC_REG_LVT_TIMER, 0x0001_0000); // Stop during configuration
    io.outb(0x61, gate_base & ~@as(u8, 0x01)); // Disable Gate2

    const raw_elapsed: u32 = 0xFFFF_FFFF -% curr;
    const elapsed: u32 = if (polls >= 10_000_000 and raw_elapsed == 0) 625_000 else raw_elapsed;
    const init_cnt = computeLapicInitialCount(elapsed, target_hz);
    lapic_initial_count = init_cnt;

    // 5. Arm periodic LAPIC timer on Vector 48 (Periodic = bit 17 = 0x0002_0000)
    lapicWrite(LAPIC_REG_TMRDIV, 0x0000_0003);
    lapicWrite(LAPIC_REG_LVT_TIMER, 0x0002_0000 | @as(u32, LAPIC_TIMER_VECTOR));
    lapicWrite(LAPIC_REG_TMRINITCNT, init_cnt);
    @atomicStore(bool, &lapic_timer_active, true, .seq_cst);
}

pub fn isLapicTimerActive() bool {
    return @atomicLoad(bool, &lapic_timer_active, .acquire);
}

pub fn getLapicInitialCount() u32 {
    return lapic_initial_count;
}

pub fn encodeIcrLow(vector: u8, shorthand: DeliveryShorthand) u32 {
    // Fixed Delivery (000), Physical Dest (0), Assert (bit 14 = 1), Edge Trigger (bit 15 = 0)
    return @as(u32, vector) | (@as(u32, 1) << 14) | (@as(u32, @intFromEnum(shorthand)) << 18);
}

inline fn saveIrqFlagsAndCli() u64 {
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

inline fn restoreIrqFlags(flags: u64) void {
    if (comptime builtin.os.tag == .freestanding) {
        if ((flags & 0x200) != 0) {
            asm volatile ("sti" ::: .{ .memory = true });
        }
    }
}

pub fn waitIcrIdle() void {
    if (comptime builtin.os.tag != .freestanding) return;
    var spins: usize = 0;
    while ((lapicRead(LAPIC_REG_ICR_LOW) & (1 << 12)) != 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause");
    }
}

pub fn sendIpi(dest_apic_id: u32, vector: u8) void {
    if (comptime builtin.os.tag != .freestanding) return;
    const flags = saveIrqFlagsAndCli();
    defer restoreIrqFlags(flags);
    waitIcrIdle();
    lapicWrite(LAPIC_REG_ICR_HIGH, dest_apic_id << 24);
    lapicWrite(LAPIC_REG_ICR_LOW, encodeIcrLow(vector, .no_shorthand));
    waitIcrIdle();
}

pub fn sendIpiAllExcludingSelf(vector: u8) void {
    if (comptime builtin.os.tag != .freestanding) return;
    const flags = saveIrqFlagsAndCli();
    defer restoreIrqFlags(flags);
    waitIcrIdle();
    lapicWrite(LAPIC_REG_ICR_LOW, encodeIcrLow(vector, .all_excluding_self));
    waitIcrIdle();
}

pub fn startApLapicTimer() void {
    if (comptime builtin.os.tag != .freestanding) return;
    const cnt: u32 = if (lapic_initial_count >= 10_000) lapic_initial_count else 625_000;
    lapicWrite(LAPIC_REG_TMRDIV, 0x0000_0003);
    lapicWrite(LAPIC_REG_LVT_TIMER, 0x0002_0000 | @as(u32, LAPIC_TIMER_VECTOR));
    lapicWrite(LAPIC_REG_TMRINITCNT, cnt);
}

pub fn isSmpReleased() bool {
    return smp_released.load(.acquire);
}

pub fn releaseApsIntoScheduler(ap_entry_fn: *const fn () callconv(.c) noreturn) void {
    ap_sched_entry.store(@intFromPtr(ap_entry_fn), .release);
    smp_released.store(true, .release);
    if (getOnlineCpuCount() > 1) {
        sendIpiAllExcludingSelf(LAPIC_RESCHED_VECTOR);
    }
}

pub export fn apMain() callconv(.c) noreturn {
    const logical_id = @atomicLoad(u32, &ap_boot_cpu_id, .seq_cst);

    // 1. Load dedicated per-CPU GDT & TSS (clears %gs base, so percpu.initAp follows strictly after)
    gdt.initForCpu(logical_id);

    // 2. Enable Local APIC on AP and read hardware APIC ID
    const apic_base = syscall_arch.rdmsr(0x1B);
    syscall_arch.wrmsr(0x1B, apic_base | 0x800);
    lapicWrite(LAPIC_REG_TPR, 0x00);
    lapicWrite(LAPIC_REG_SVR, 0x0000_0100 | @as(u32, LAPIC_SPURIOUS_VECTOR));
    const my_id = readLapicId();

    // 3. Initialize AP's CpuLocal (%gs base), hardware protections, IDT, and SYSCALL MSRs
    percpu.initAp(logical_id, my_id);
    cpu_sec.enableHardwareProtectionsForCpu();
    percpu.setCurrentTaskIndex(percpu.IDLE_TASK_IDX);
    const ap_kstack_top = @intFromPtr(&ap_stacks[logical_id]) + AP_STACK_SIZE;
    percpu.current().kernel_rsp = ap_kstack_top;
    gdt.setKernelStackForCpu(logical_id, ap_kstack_top);
    idt.loadIdtOnAp();
    syscall_arch.initForCpu();

    // 4. Report online status to BSP mailbox
    @atomicStore(u32, @as(*u32, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_CPU_ID))), my_id, .seq_cst);
    _ = @atomicRmw(usize, &online_cpus, .Add, 1, .seq_cst);
    @atomicStore(u32, @as(*u32, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_READY))), 1, .seq_cst);

    while (!smp_released.load(.acquire)) {
        if (comptime builtin.os.tag == .freestanding) {
            asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
        }
    }

    startApLapicTimer();
    const entry_addr = ap_sched_entry.load(.acquire);
    const entry_fn: *const fn () callconv(.c) noreturn = @ptrFromInt(entry_addr);
    entry_fn();
}

pub fn initAndBootSmp(target_cpus: usize) usize {
    // 1. Enable APIC on BSP via IA32_APIC_BASE MSR (0x1B bit 11)
    const apic_base = syscall_arch.rdmsr(0x1B);
    syscall_arch.wrmsr(0x1B, apic_base | 0x800);

    // 2. Clear TPR to unmask all interrupt priorities
    lapicWrite(LAPIC_REG_TPR, 0x00);

    // 3. Enable BSP Local APIC via SVR (Vector 255)
    lapicWrite(LAPIC_REG_SVR, 0x0000_0100 | @as(u32, LAPIC_SPURIOUS_VECTOR));
    percpu.current().apic_id = readLapicId();

    // 4. Read IOAPIC version register (index 0x01)
    const ver_reg = ioapicRead(0x01);
    ioapic_max_entries = ((ver_reg >> 16) & 0xFF) + 1;

    // 5. Copy AP trampoline to physical address 0x0000_8000
    const tramp_len = @intFromPtr(&ap_trampoline_end) - @intFromPtr(&ap_trampoline_start);
    const src = @as([*]const u8, @ptrFromInt(@intFromPtr(&ap_trampoline_start)))[0..tramp_len];
    const dst = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(TRAMPOLINE_ADDR)))[0..tramp_len];
    @memcpy(dst, src);

    // 6. Boot Application Processors 1..(target_cpus - 1)
    var apic_id: usize = 1;
    while (apic_id < target_cpus) : (apic_id += 1) {
        if (apic_id >= MAX_CPUS) break;

        @atomicStore(u32, &ap_boot_cpu_id, @intCast(apic_id), .seq_cst);

        // Prepare mailbox
        @as(*volatile u64, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_CR3))).* = vmm.getKernelPml4Phys();
        @as(*volatile u64, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_RSP))).* = @intFromPtr(&ap_stacks[apic_id]) + AP_STACK_SIZE;
        @as(*volatile u64, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_ENTRY))).* = @intFromPtr(&apMain);
        @atomicStore(u32, @as(*u32, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_READY))), 0, .seq_cst);
        asm volatile ("mfence" ::: .{ .memory = true });

        // Send INIT IPI
        lapicWrite(LAPIC_REG_ICR_HIGH, @as(u32, @intCast(apic_id)) << 24);
        lapicWrite(LAPIC_REG_ICR_LOW, 0x0000_4500);

        // Wait 10 ms
        for (0..10_000) |_| io.ioWait();

        // Send SIPI (Vector 0x08 -> 0x8000)
        lapicWrite(LAPIC_REG_ICR_HIGH, @as(u32, @intCast(apic_id)) << 24);
        lapicWrite(LAPIC_REG_ICR_LOW, 0x0000_4600 | @as(u32, TRAMPOLINE_VECTOR));

        // Poll mailbox ready (up to 100,000 iterations)
        var polled: usize = 0;
        while (polled < 100_000) : (polled += 1) {
            if (@atomicLoad(u32, @as(*u32, @ptrFromInt(vmm.physToKernelVirt(MAILBOX_READY))), .seq_cst) == 1) {
                serial.print("[TINUX_SMP] Application Processor (APIC ID {d}) booted into 64-bit Long Mode!\n", .{apic_id});
                break;
            }
            io.ioWait();
        }
    }

    return getOnlineCpuCount();
}
