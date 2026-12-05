/* Copyright (c) 2026 Tinux Project Developers
 * Dual-licensed under MIT or Apache-2.0
 * Clean-sheet ARMv8-A EL1 exception vectors, 288-byte TrapFrame save/restore,
 * EL0 entry trampoline, and Semihosting/PSCI shutdown helper (TASK-040).
 */

.macro SAVE_TRAP_FRAME
    sub sp, sp, #288
    stp x0, x1, [sp, #0]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    str x30, [sp, #240]
    mrs x9, sp_el0
    str x9, [sp, #248]
    mrs x9, elr_el1
    str x9, [sp, #256]
    mrs x9, spsr_el1
    str x9, [sp, #264]
    mrs x9, esr_el1
    str x9, [sp, #272]
    str xzr, [sp, #280]
.endm

.macro RESTORE_TRAP_FRAME
    ldr x9, [sp, #248]
    msr sp_el0, x9
    ldr x9, [sp, #256]
    msr elr_el1, x9
    ldr x9, [sp, #264]
    msr spsr_el1, x9
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x19, [sp, #144]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    ldr x30, [sp, #240]
    add sp, sp, #288
    eret
.endm

.section .text
.extern aarch64HandleSync
.extern aarch64HandleIrq
.extern aarch64HandleUnhandled

.balign 2048
.global aarch64_vectors
aarch64_vectors:
    /* 0: EL1t Sync */
    b aarch64_unhandled_stub
    .balign 128
    /* 1: EL1t IRQ */
    b aarch64_unhandled_stub
    .balign 128
    /* 2: EL1t FIQ */
    b aarch64_unhandled_stub
    .balign 128
    /* 3: EL1t SError */
    b aarch64_unhandled_stub
    .balign 128

    /* 4: EL1h Sync */
    b el1_sync_entry
    .balign 128
    /* 5: EL1h IRQ */
    b el1_irq_entry
    .balign 128
    /* 6: EL1h FIQ */
    b aarch64_unhandled_stub
    .balign 128
    /* 7: EL1h SError */
    b aarch64_unhandled_stub
    .balign 128

    /* 8: EL0 AArch64 Sync (SVC #0 + faults) */
    b el0_sync_entry
    .balign 128
    /* 9: EL0 AArch64 IRQ */
    b el0_irq_entry
    .balign 128
    /* 10: EL0 AArch64 FIQ */
    b aarch64_unhandled_stub
    .balign 128
    /* 11: EL0 AArch64 SError */
    b aarch64_unhandled_stub
    .balign 128

    /* 12..15: EL0 AArch32 */
    b aarch64_unhandled_stub
    .balign 128
    b aarch64_unhandled_stub
    .balign 128
    b aarch64_unhandled_stub
    .balign 128
    b aarch64_unhandled_stub
    .balign 128

el1_sync_entry:
el0_sync_entry:
    SAVE_TRAP_FRAME
    mov x0, sp
    bl aarch64HandleSync
    RESTORE_TRAP_FRAME

el1_irq_entry:
el0_irq_entry:
    SAVE_TRAP_FRAME
    mov x0, sp
    bl aarch64HandleIrq
    RESTORE_TRAP_FRAME

aarch64_unhandled_stub:
    SAVE_TRAP_FRAME
    mov x0, sp
    bl aarch64HandleUnhandled
    RESTORE_TRAP_FRAME

.global aarch64EnterUserMode
aarch64EnterUserMode:
    /* x0 = entry_pc, x1 = user_sp, x2 = ttbr0_phys */
    msr daifset, #0xF
    dsb ish
    msr ttbr0_el1, x2
    isb
    tlbi vmalle1is
    dsb ish
    isb

    msr sp_el0, x1
    msr elr_el1, x0
    msr spsr_el1, xzr           /* EL0t, DAIF unmasked */

    mov x0, xzr
    mov x1, xzr
    mov x2, xzr
    mov x3, xzr
    mov x4, xzr
    mov x5, xzr
    mov x6, xzr
    mov x7, xzr
    mov x8, xzr
    mov x9, xzr
    mov x10, xzr
    mov x11, xzr
    mov x12, xzr
    mov x13, xzr
    mov x14, xzr
    mov x15, xzr
    mov x16, xzr
    mov x17, xzr
    mov x18, xzr
    mov x19, xzr
    mov x20, xzr
    mov x21, xzr
    mov x22, xzr
    mov x23, xzr
    mov x24, xzr
    mov x25, xzr
    mov x26, xzr
    mov x27, xzr
    mov x28, xzr
    mov x29, xzr
    mov x30, xzr
    eret

.global aarch64SemihostingExit
aarch64SemihostingExit:
    /* x0 = exit_code; Arm64 Semihosting SYS_EXIT (0x18) */
    sub sp, sp, #16
    movz x9, #0x0026
    movk x9, #0x0002, lsl #16   /* ADP_Stopped_ApplicationExit = 0x20026 */
    str x9, [sp, #0]
    str x0, [sp, #8]
    mov x1, sp
    mov x0, #0x18
    hlt #0xF000

    /* Fallback PSCI SYSTEM_OFF (0x8400_0008) */
    movz x0, #0x0008
    movk x0, #0x8400, lsl #16
    hvc #0
1:
    wfi
    b 1b
