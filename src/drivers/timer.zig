const std = @import("std");
const hal = @import("../arch/hal.zig");
const io = hal.io_port;
const idt = hal.trap;
const apic = hal.irq;
const percpu = hal.percpu;
const syscall_arch = hal.syscall;
const task = @import("../proc/task.zig");
const sched = @import("../proc/sched.zig");
const signal = @import("../proc/signal.zig");
const timerfd = @import("../fs/timerfd.zig");
const tlb = @import("../mm/tlb.zig");

pub const PIC1_CMD: u16 = 0x20;
pub const PIC1_DATA: u16 = 0x21;
pub const PIC2_CMD: u16 = 0xA0;
pub const PIC2_DATA: u16 = 0xA1;
pub const PIC_EOI: u8 = 0x20;

pub const PIT_CH0_DATA: u16 = 0x40;
pub const PIT_CMD: u16 = 0x43;
pub const PIT_BASE_FREQ: u32 = 1193182;
pub const HZ: u32 = 100;

var ticks: u64 = 0;

fn remapPicRaw() void {
    io.outb(PIC1_CMD, 0x11);
    io.ioWait();
    io.outb(PIC2_CMD, 0x11);
    io.ioWait();

    io.outb(PIC1_DATA, 0x20); // Master PIC offset = 0x20 (32)
    io.ioWait();
    io.outb(PIC2_DATA, 0x28); // Slave PIC offset = 0x28 (40)
    io.ioWait();

    io.outb(PIC1_DATA, 0x04); // Master has slave on IRQ2
    io.ioWait();
    io.outb(PIC2_DATA, 0x02); // Slave identity
    io.ioWait();

    io.outb(PIC1_DATA, 0x01); // 8086 mode
    io.ioWait();
    io.outb(PIC2_DATA, 0x01);
    io.ioWait();
}

pub fn init() void {
    // 1. Remap 8259A PIC to vectors 0x20..0x27 and 0x28..0x2F
    remapPicRaw();

    // Unmask IRQ0 (Timer) and IRQ4 (UART COM1) on Master PIC (0xEE); mask others
    io.outb(PIC1_DATA, 0xEE);
    io.ioWait();
    io.outb(PIC2_DATA, 0xFF);
    io.ioWait();

    // 2. Program 8254 PIT Channel 0 for 100 Hz
    const divisor: u16 = @intCast(PIT_BASE_FREQ / HZ);
    io.outb(PIT_CMD, 0x36);
    io.outb(PIT_CH0_DATA, @truncate(divisor & 0xFF));
    io.outb(PIT_CH0_DATA, @truncate((divisor >> 8) & 0xFF));
}

pub fn remapAndMaskLegacyPic() void {
    remapPicRaw();
    io.outb(PIC1_DATA, 0xFF);
    io.ioWait();
    io.outb(PIC2_DATA, 0xFF);
    io.ioWait();
}

pub fn sendEoi(irq: u8) void {
    if (irq >= 8) {
        io.outb(PIC2_CMD, PIC_EOI);
    }
    io.outb(PIC1_CMD, PIC_EOI);
}

pub fn onTick() void {
    _ = @atomicRmw(u64, &ticks, .Add, 1, .seq_cst);
    const now = getTicks();
    // Poll UART in case an edge was missed
    const tty = @import("tty.zig");
    tty.pollSerialRx();

    const virtio_net = @import("virtio_net.zig");
    if (virtio_net.isReady() and virtio_net.isPollingMode()) {
        virtio_net.pollRx();
    }
    if (virtio_net.isReady()) {
        @import("../net/tcp.zig").kernelOnTimerTick(now);
    }

    task.checkAlarmTimers(now);
    task.wakeSleepingTasks(now);
    timerfd.tickAll(now);
    sendEoi(0);
}

pub fn onLapicTick(frame: *idt.TrapFrame) void {
    tlb.servicePendingForCurrentCpu();
    const cpu = percpu.current();
    cpu.preempt_ticks += 1;

    // Only BSP (cpu_id == 0) drives global wall-clock ticks, device polling, and timer wakeups
    if (cpu.cpu_id == 0) {
        _ = @atomicRmw(u64, &ticks, .Add, 1, .seq_cst);
        const now = getTicks();

        const tty = @import("tty.zig");
        tty.pollSerialRx();

        const virtio_net = @import("virtio_net.zig");
        if (virtio_net.isReady() and virtio_net.isPollingMode()) {
            virtio_net.pollRx();
        }
        if (virtio_net.isReady()) {
            @import("../net/tcp.zig").kernelOnTimerTick(now);
        }

        task.checkAlarmTimers(now);
        task.wakeSleepingTasks(now);
        timerfd.tickAll(now);
    }

    if (cpu.quantum_remaining > 0) {
        cpu.quantum_remaining -= 1;
    }

    // CRITICAL EOI-BEFORE-SWITCH RULE: acknowledge LAPIC before any preemptive context switch
    apic.sendEoi();

    const cur_idx = percpu.currentTaskIndex();
    if (cur_idx == percpu.IDLE_TASK_IDX) {
        cpu.idle_ticks += 1;
        return;
    }

    if (!hal.trap.isUserFrame(frame)) {
        if (cpu.quantum_remaining == 0) {
            cpu.need_resched = 1;
        }
        return;
    }

    const my_bit = @as(u64, 1) << @intCast(cpu.cpu_id);
    if (task.getTaskAt(cur_idx)) |cur| {
        const affinity_mismatch = sched.isSmpEnabled() and ((cur.cpu_affinity_mask & my_bit) == 0);
        if (affinity_mismatch or cpu.quantum_remaining == 0) {
            cpu.quantum_remaining = task.PREEMPT_QUANTUM_TICKS;
            task.reapDeadThreads();
            if (affinity_mismatch or task.scheduleNextReady() != null) {
                task.preemptCurrentTask(frame);
            }
        }
    }

    if (signal.deliverPendingSignalsToTrap(frame)) |exit_frame| {
        syscall_arch.resumeSyscallFrame(exit_frame);
    }
}

pub fn getTicks() u64 {
    return @atomicLoad(u64, &ticks, .seq_cst);
}

pub fn waitForNextTick() void {
    hal.irq.waitForInterruptDisabled();
}
