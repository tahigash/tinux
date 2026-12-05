/* Copyright (c) 2026 Tinux Project Developers
 * Dual-licensed under MIT or Apache-2.0
 * Clean-sheet AArch64 QEMU virt EL2->EL1 boot entry stub (TASK-040).
 */

.section .boot.text, "ax"
.global _start_el1
.extern aarch64KernelMain
.extern aarch64_vectors
.extern __bss_start
.extern __bss_end

_start_el1:
    msr daifset, #0xF
    /* Preserve QEMU DTB physical pointer (x0) in callee-saved x19 */
    mov x19, x0

    mrs x1, CurrentEL
    lsr x1, x1, #2
    cmp x1, #2
    b.ne .Lel1_entry

    /* Drop from EL2 non-secure hypervisor state into EL1h */
    mov x1, #(1 << 31)          /* HCR_EL2.RW = 1 (AArch64 at EL1) */
    msr hcr_el2, x1

    mrs x1, cnthctl_el2
    orr x1, x1, #3              /* Allow EL1/EL0 access to physical timer & counter */
    msr cnthctl_el2, x1
    msr cntvoff_el2, xzr
    msr cptr_el2, xzr

    mov x1, #0x3C5              /* SPSR_EL2: EL1h (0b0101), DAIF masked */
    msr spsr_el2, x1

    adrp x1, .Lel1_entry
    add x1, x1, :lo12:.Lel1_entry
    msr elr_el2, x1
    eret

.Lel1_entry:
    /* Enable FP/SIMD for EL1 and EL0 so musl NEON/FP code executes without trapping */
    mov x2, #(3 << 20)
    msr cpacr_el1, x2
    isb

    /* Zero .bss + .boot.bss cleanly before establishing stack */
    adrp x2, __bss_start
    add x2, x2, :lo12:__bss_start
    adrp x3, __bss_end
    add x3, x3, :lo12:__bss_end
1:
    cmp x2, x3
    b.hs 2f
    str xzr, [x2], #8
    b 1b
2:

    /* Set 16-byte aligned 64 KiB EL1 boot stack */
    adrp x2, boot_stack_top
    add x2, x2, :lo12:boot_stack_top
    mov sp, x2

    /* Install early 1:1 boot page tables so Normal RAM is cacheable before Zig runs
     * (prevents DFSC=0x21 alignment faults from unaligned/compiler accesses when MMU=0). */
    adrp x2, boot_l1
    add x2, x2, :lo12:boot_l1
    orr x3, x2, #0x3                /* VALID | TABLE */
    adrp x4, boot_l0
    add x4, x4, :lo12:boot_l0
    str x3, [x4, #0]

    /* boot_l1[0]: 0x0000_0000..0x3FFF_FFFF Device-nGnRnE (PXN|UXN|AF|Attr1|VALID) */
    movz x3, #0x0405
    movk x3, #0x0060, lsl #48
    str x3, [x2, #0]

    /* boot_l1[1]: 0x4000_0000..0x7FFF_FFFF Normal WBWA ISH EL1 RWX (UXN|AF|SH3|Attr0|VALID) */
    movz x3, #0x0701
    movk x3, #0x4000, lsl #16
    movk x3, #0x0040, lsl #48
    str x3, [x2, #8]

    mov x2, #0x00FF                 /* MAIR Attr0=0xFF Normal WBWA, Attr1=0x00 Device-nGnRnE */
    msr mair_el1, x2

    movz x2, #0x3510                /* T0SZ=16, IRGN0=1, ORGN0=1, SH0=3, TG0=0 */
    movk x2, #0xB510, lsl #16       /* T1SZ=16, IRGN1=1, ORGN1=1, SH1=3, TG1=2 (4K) */
    mrs x3, id_aa64mmfr0_el1
    and x3, x3, #0x7
    lsl x3, x3, #32
    orr x2, x2, x3                  /* IPS = PARange */
    msr tcr_el1, x2

    msr ttbr0_el1, x4
    msr ttbr1_el1, x4
    dsb ish
    isb
    tlbi vmalle1
    dsb ish
    isb

    mrs x2, sctlr_el1
    orr x2, x2, #(1 << 0)           /* M: MMU enable */
    orr x2, x2, #(1 << 2)           /* C: Data cache enable */
    orr x2, x2, #(1 << 12)          /* I: Instruction cache enable */
    bic x2, x2, #(1 << 19)          /* Clear WXN */
    msr sctlr_el1, x2
    isb

    /* Install 2048-byte aligned EL1 vector table */
    adrp x2, aarch64_vectors
    add x2, x2, :lo12:aarch64_vectors
    msr vbar_el1, x2
    isb

    mov x29, xzr
    mov x0, x19
    bl aarch64KernelMain

.Lhalt:
    wfi
    b .Lhalt

.section .boot.bss, "aw", @nobits
.balign 4096
boot_l0:
    .space 4096
.balign 4096
boot_l1:
    .space 4096
.balign 16
boot_stack_bottom:
    .space 65536
boot_stack_top:
