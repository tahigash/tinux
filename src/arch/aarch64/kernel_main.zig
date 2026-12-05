// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet AArch64 QEMU virt kernel entry, trap/IRQ handlers & panic hook (TASK-040).

const std = @import("std");
const builtin = @import("builtin");
const hal = @import("../hal.zig");
const pl011 = @import("pl011.zig");
const gicv2 = @import("gicv2.zig");
const timer = @import("timer.zig");
const dtb = @import("dtb.zig");
const mmu = @import("mmu.zig");
const virtio_mmio = @import("virtio_mmio.zig");
const elf_loader = @import("elf_loader.zig");
const syscall_abi = @import("syscall_abi.zig");

const initramfs = @import("initramfs");
const initramfs_archive: []const u8 = initramfs.data;

const task_config = @import("task_config");
const _keep_task_config = task_config.arch;

const is_a64_freestanding = (builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64);

const asm_a64 = if (is_a64_freestanding) struct {
    extern fn aarch64EnterUserMode(entry_pc: usize, user_sp: usize, ttbr0_phys: usize) callconv(.c) noreturn;
    extern fn aarch64SemihostingExit(code: u64) callconv(.c) noreturn;
} else struct {};

pub fn aarch64Panic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    const ra = ret_addr orelse @returnAddress();
    pl011.print("\n[TINUX_AARCH64_PANIC] {s} (ra=0x{x})\n", .{ msg, ra });
    if (comptime is_a64_freestanding) {
        asm_a64.aarch64SemihostingExit(1);
    }
    while (true) {}
}

pub export fn aarch64HandleSync(frame: *hal.aarch64.trap.TrapFrame) callconv(.c) void {
    const ec: u32 = @truncate((frame.esr_el1 >> 26) & 0x3F);
    if (ec == 0x15) {
        // SVC instruction execution from AArch64 EL0
        syscall_abi.dispatch(frame);
        return;
    }

    var far: u64 = 0;
    if (comptime is_a64_freestanding) {
        far = asm volatile ("mrs %[ret], far_el1"
            : [ret] "=r" (-> u64),
        );
    }
    pl011.print(
        "\n[TINUX_AARCH64_TRAP] Sync exception ec=0x{x} esr=0x{x} elr=0x{x} far=0x{x} spsr=0x{x}\n",
        .{ ec, frame.esr_el1, frame.elr_el1, far, frame.spsr_el1 },
    );
    if (comptime is_a64_freestanding) {
        asm_a64.aarch64SemihostingExit(1);
    }
}

pub export fn aarch64HandleIrq(_: *hal.aarch64.trap.TrapFrame) callconv(.c) void {
    const iar = gicv2.acknowledge();
    const intid = iar & 0x3FF;
    if (intid == timer.TIMER_INTID) {
        timer.onTick();
    }
    gicv2.endOfInterrupt(iar);
}

pub export fn aarch64HandleUnhandled(frame: *hal.aarch64.trap.TrapFrame) callconv(.c) void {
    pl011.print(
        "\n[TINUX_AARCH64_TRAP] Unhandled exception esr=0x{x} elr=0x{x}\n",
        .{ frame.esr_el1, frame.elr_el1 },
    );
    if (comptime is_a64_freestanding) {
        asm_a64.aarch64SemihostingExit(1);
    }
}

pub export fn aarch64KernelMain(dtb_phys: usize) callconv(.c) noreturn {
    pl011.init();
    pl011.print("[TINUX_TEST] START: TASK-040\n", .{});
    pl011.print("[TINUX_AARCH64] Booted QEMU virt EL1h (task={s})\n", .{task_config.task});

    const mem = dtb.parseMemoryPhys(dtb_phys);
    hal.setBootInfo(.{
        .arch = .aarch64,
        .dtb_phys = dtb_phys,
        .ram_base = @intCast(mem.base),
        .ram_size = @intCast(mem.size),
    });
    hal.platform.initEarlyDescriptors();
    pl011.print(
        "[TINUX_DTB] Memory @ 0x{x} size={d} MiB (valid={d})\n",
        .{ mem.base, mem.size / (1024 * 1024), @intFromBool(mem.valid) },
    );
    pl011.print(
        "[TINUX_HAL] Architecture HAL initialized (arch={s}, cpus={d}, page_size={d}, irq={s})\n",
        .{ hal.arch_name, hal.smp.getOnlineCpuCount(), hal.PAGE_SIZE, hal.irq_controller_name },
    );

    if (!mmu.init(@intCast(mem.base), @intCast(mem.size))) {
        @panic("AArch64 MMU initialization failed");
    }
    pl011.print(
        "[TINUX_AARCH64_MMU] 4-level TTBR0/TTBR1 HHDM active (free_pages={d})\n",
        .{mmu.getFreePagesApprox()},
    );

    gicv2.init();
    timer.init();
    if (comptime is_a64_freestanding) {
        hal.irq.enable();
        // Verify at least 2 live Generic Timer PPI 30 ticks before starting userland
        const t0 = timer.getTicks();
        var waits: usize = 0;
        while (timer.getTicks() -% t0 < 2 and waits < 50_000_000) : (waits += 1) {
            asm volatile ("wfi");
        }
        hal.irq.disable();
    }
    pl011.print(
        "[TINUX_AARCH64_TIMER] GICv2 (max_irqs={d}) + CNTP_EL0 100Hz ticks={d} (freq={d})\n",
        .{ gicv2.getMaxIrqs(), timer.getTicks(), timer.getFreq() },
    );

    if (!virtio_mmio.init()) {
        @panic("AArch64 VirtIO-MMIO block device not found");
    }
    pl011.print(
        "[TINUX_AARCH64_VIRTIO] VirtIO-MMIO blk slot={d} irq={d} sectors={d}\n",
        .{ virtio_mmio.getSlot(), virtio_mmio.getIrq(), virtio_mmio.getCapacitySectors() },
    );

    const unpacked = syscall_abi.initFsAndUnpack(initramfs_archive);
    pl011.print("[TINUX_VFS] Unpacked {d} nodes from initramfs.cpio\n", .{unpacked});

    const user_elf = syscall_abi.lookupFile("bin/aarch64_musl_test") orelse {
        @panic("Missing /bin/aarch64_musl_test in initramfs.cpio");
    };
    const img = elf_loader.loadStaticElf(user_elf, "/bin/aarch64_musl_test") orelse {
        @panic("Failed to load EM_AARCH64 user ELF");
    };
    syscall_abi.setProcessContext(img.l0_phys, img.initial_brk);
    pl011.print(
        "[TINUX_INIT] Entering EL0 /bin/aarch64_musl_test (entry=0x{x}, sp=0x{x}, brk=0x{x})\n",
        .{ img.entry_pc, img.user_sp, img.initial_brk },
    );

    if (comptime is_a64_freestanding) {
        asm_a64.aarch64EnterUserMode(img.entry_pc, img.user_sp, img.l0_phys);
    }
    while (true) {}
}
