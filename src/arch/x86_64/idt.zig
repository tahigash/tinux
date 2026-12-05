const std = @import("std");
const builtin = @import("builtin");
const gdt = @import("gdt.zig");
const percpu = @import("percpu.zig");
const extable = @import("extable.zig");
const unwind = @import("../../debug/unwind.zig");
const io = @import("io.zig");
const apic = @import("apic.zig");
const fault = @import("../../mm/fault.zig");
const kstack = @import("../../mm/kstack.zig");
const uaccess = @import("../../mm/uaccess.zig");
const tlb = @import("../../mm/tlb.zig");
const serial = @import("../../drivers/serial.zig");
const timer = @import("../../drivers/timer.zig");
const tty = @import("../../drivers/tty.zig");
const virtio_blk = @import("../../drivers/virtio_blk.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const virtio_fs = @import("../../drivers/virtio_fs.zig");
const signal = @import("../../proc/signal.zig");
const task = @import("../../proc/task.zig");
const sched = @import("../../proc/sched.zig");

pub const TrapFrame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    vector: u64,
    error_code: u64,
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,

    comptime {
        std.debug.assert(@sizeOf(TrapFrame) == 176);
        std.debug.assert(@offsetOf(TrapFrame, "vector") == 120);
        std.debug.assert(@offsetOf(TrapFrame, "rip") == 136);
        std.debug.assert(@offsetOf(TrapFrame, "cs") == 144);
    }
};

pub const IdtEntry = extern struct {
    offset_low: u16 = 0,
    selector: u16 = 0,
    ist: u8 = 0,
    type_attr: u8 = 0,
    offset_mid: u16 = 0,
    offset_high: u32 = 0,
    reserved: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(IdtEntry) == 16);
    }
};

pub const IdtGate = IdtEntry;

var idt_entries: [256]IdtEntry align(16) = @splat(.{});
var idtr: [10]u8 align(16) = undefined;
extern const isr_stub_table: [56]usize;
extern const isr255: u8;

pub var breakpoint_hit_count: usize = 0;

pub fn setGate(vec: u8, handler_addr: usize, ist: u8, type_attr: u8) void {
    idt_entries[vec] = .{
        .offset_low = @truncate(handler_addr),
        .selector = gdt.KERNEL_CODE_SEL,
        .ist = ist & 0x7,
        .type_attr = type_attr,
        .offset_mid = @truncate(handler_addr >> 16),
        .offset_high = @truncate(handler_addr >> 32),
        .reserved = 0,
    };
}

pub fn init() void {
    for (0..56) |vec| {
        const handler_addr = isr_stub_table[vec];
        if (vec == 3) {
            setGate(@truncate(vec), handler_addr, 0, 0xEE); // Interrupt Gate, DPL=3 (IF=0)
        } else if (vec == 8) {
            setGate(@truncate(vec), handler_addr, 1, 0x8E); // Interrupt Gate, IST=1 (IF=0)
        } else {
            setGate(@truncate(vec), handler_addr, 0, 0x8E); // Interrupt Gate, DPL=0 (IF=0)
        }
    }
    setGate(255, @intFromPtr(&isr255), 0, 0x8E);

    const idt_limit: u16 = @intCast(@sizeOf(@TypeOf(idt_entries)) - 1);
    const idt_base: u64 = @intFromPtr(&idt_entries);
    std.mem.writeInt(u16, idtr[0..2], idt_limit, .little);
    std.mem.writeInt(u64, idtr[2..10], idt_base, .little);

    asm volatile (
        \\ lidtq (%%rax)
        :
        : [idtr] "{rax}" (&idtr),
        : .{ .memory = true }
    );
}

pub fn loadIdtOnAp() void {
    asm volatile (
        \\ lidtq (%%rax)
        :
        : [p] "{rax}" (&idtr),
        : .{ .memory = true }
    );
}

export fn isrDispatch(frame: *TrapFrame) callconv(.c) void {
    const is_ring0_hw_irq = ((frame.cs & 3) == 0) and
        (frame.vector >= 32 and frame.vector != 128) and
        percpu.isInitialized();
    if (is_ring0_hw_irq) {
        percpu.current().irq_depth += 1;
    }
    defer {
        if (is_ring0_hw_irq) {
            percpu.current().irq_depth -= 1;
        }
    }

    if (frame.vector == 3) {
        breakpoint_hit_count += 1;
        serial.writeString("[TINUX_INTR] Handled #BP (Vector 3) cleanly\n");
        return;
    }
    if (frame.vector == 32) {
        timer.onTick();
        return;
    }
    if (frame.vector == 36) {
        tty.onIrq4();
        return;
    }
    if (frame.vector == 48) {
        timer.onLapicTick(frame);
        return;
    }
    if (frame.vector == 49) {
        sched.onReschedIpi(frame);
        return;
    }
    if (frame.vector == 50) {
        tlb.onShootdownIpi();
        return;
    }
    if (frame.vector == apic.VIRTIO_BLK_VECTOR) {
        virtio_blk.onIrq();
        apic.sendEoi();
        return;
    }
    if (frame.vector == apic.VIRTIO_NET_VECTOR) {
        virtio_net.onIrq();
        apic.sendEoi();
        return;
    }
    if (frame.vector == apic.VIRTIO_FS_VECTOR) {
        virtio_fs.onIrq();
        apic.sendEoi();
        return;
    }
    if (frame.vector == 54 or frame.vector == 55) {
        apic.sendEoi();
        return;
    }
    if (frame.vector == 255) {
        // APIC Spurious Interrupt Vector requires no EOI
        return;
    }
    if (frame.vector >= 32 and frame.vector < 48) {
        if (apic.isIoapicActive()) {
            apic.sendEoi();
        } else {
            io.outb(0x20, 0x20);
        }
        return;
    }

    if (frame.vector == 14) {
        const cr2 = fault.readCr2();
        const is_user_cs = (frame.cs & 3) == 3;
        if (!is_user_cs) {
            if (percpu.isInitialized()) {
                const cpu_l = percpu.current();
                if (cpu_l.smep_probe_fixup != 0 and (frame.error_code & fault.PF_INSTR) != 0 and cr2 < uaccess.USER_ADDR_MAX) {
                    const fixup = cpu_l.smep_probe_fixup;
                    cpu_l.smep_probe_fixup = 0;
                    frame.rsp += 8;
                    frame.rip = fixup;
                    extable.recordRecovery();
                    return;
                }
            }
            if (extable.lookupKernelFixup(frame.rip)) |fixup| {
                frame.rip = fixup;
                extable.recordRecovery();
                return;
            }
            if (kstack.isGuardAddress(cr2)) {
                serial.printRaw("\n[TINUX_GUARD] Kernel stack guard page fault CR2=0x{x} RIP=0x{x}\n", .{ cr2, frame.rip });
            }
        } else if (percpu.currentTaskIndex() != percpu.IDLE_TASK_IDX) {
            const cur = task.currentTask();
            const action = fault.handlePageFault(cur.as_idx, cur.pml4_phys, frame.error_code, is_user_cs, cr2);
            switch (action) {
                .resolved => return,
                .sigsegv => {
                    if (signal.deliverTrapSignal(frame, signal.SIGSEGV)) {
                        return;
                    }
                    if (cur.state != .UNUSED and cur.pid > 1 and cur.tgid > 1) {
                        serial.printRaw(
                            "[TINUX_FAULT] PID {d} terminated by SIGSEGV (CR2=0x{x}, RIP=0x{x}, err=0x{x})\n",
                            .{ cur.pid, cr2, frame.rip, frame.error_code },
                        );
                        if (builtin.os.tag == .freestanding) {
                            task.terminateCurrentTaskBySignal(signal.SIGSEGV);
                        }
                        unreachable;
                    }
                },
                .kernel_panic => {},
            }
        }
    }

    serial.writeStringRaw("\n[TINUX_TRAP] CPU EXCEPTION Vector: ");
    serial.writeHexRaw(frame.vector);
    serial.writeStringRaw(" ErrorCode: ");
    serial.writeHexRaw(frame.error_code);
    serial.writeStringRaw(" RIP: ");
    serial.writeHexRaw(frame.rip);
    serial.writeStringRaw(" CS: ");
    serial.writeHexRaw(frame.cs);
    serial.writeStringRaw("\n");

    if (frame.vector == 14) {
        const cr2: u64 = asm volatile ("mov %%cr2, %[ret]"
            : [ret] "=r" (-> u64),
        );
        serial.writeStringRaw("[TINUX_TRAP] CR2 (Fault Addr): ");
        serial.writeHexRaw(cr2);
        serial.writeStringRaw("\n");
    }

    serial.writeStringRaw("[TINUX_TRAP] RAX: ");
    serial.writeHexRaw(frame.rax);
    serial.writeStringRaw(" RBX: ");
    serial.writeHexRaw(frame.rbx);
    serial.writeStringRaw(" RCX: ");
    serial.writeHexRaw(frame.rcx);
    serial.writeStringRaw(" RDX: ");
    serial.writeHexRaw(frame.rdx);
    serial.writeStringRaw("\n[TINUX_TRAP] RSI: ");
    serial.writeHexRaw(frame.rsi);
    serial.writeStringRaw(" RDI: ");
    serial.writeHexRaw(frame.rdi);
    serial.writeStringRaw(" RBP: ");
    serial.writeHexRaw(frame.rbp);
    serial.writeStringRaw(" RSP: ");
    serial.writeHexRaw(frame.rsp);
    serial.writeStringRaw("\n");
    unwind.printBacktraceRaw(frame.rbp, frame.rip);

    io.qemuExit(.failure);
}
