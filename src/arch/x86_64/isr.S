.section .text
.code64

.macro ISR_NOERR vec
.global isr\vec
.align 16
isr\vec:
    pushq $0
    pushq $\vec
    jmp isr_common_stub
.endm

.macro ISR_ERR vec
.global isr\vec
.align 16
isr\vec:
    pushq $\vec
    jmp isr_common_stub
.endm

ISR_NOERR 0
ISR_NOERR 1
ISR_NOERR 2
ISR_NOERR 3
ISR_NOERR 4
ISR_NOERR 5
ISR_NOERR 6
ISR_NOERR 7
ISR_ERR   8
ISR_NOERR 9
ISR_ERR   10
ISR_ERR   11
ISR_ERR   12
ISR_ERR   13
ISR_ERR   14
ISR_NOERR 15
ISR_NOERR 16
ISR_ERR   17
ISR_NOERR 18
ISR_NOERR 19
ISR_NOERR 20
ISR_ERR   21
ISR_NOERR 22
ISR_NOERR 23
ISR_NOERR 24
ISR_NOERR 25
ISR_NOERR 26
ISR_NOERR 27
ISR_NOERR 28
ISR_ERR   29
ISR_ERR   30
ISR_NOERR 31
ISR_NOERR 32
ISR_NOERR 33
ISR_NOERR 34
ISR_NOERR 35
ISR_NOERR 36
ISR_NOERR 37
ISR_NOERR 38
ISR_NOERR 39
ISR_NOERR 40
ISR_NOERR 41
ISR_NOERR 42
ISR_NOERR 43
ISR_NOERR 44
ISR_NOERR 45
ISR_NOERR 46
ISR_NOERR 47
ISR_NOERR 48
ISR_NOERR 49
ISR_NOERR 50
ISR_NOERR 51
ISR_NOERR 52
ISR_NOERR 53
ISR_NOERR 54
ISR_NOERR 55
ISR_NOERR 255

/* Hardware IRQ & Local APIC aliases */
.global irq0
.set irq0, isr32

.global irq4
.set irq4, isr36

.global lapic_timer_isr
.set lapic_timer_isr, isr48

.global lapic_spurious_isr
.set lapic_spurious_isr, isr255

.extern isrDispatch

.global isr_common_stub
.align 16
isr_common_stub:
    pushq %rax
    pushq %rbx
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %rbp
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15

    /* @offsetOf(TrapFrame, "cs") == 144; swapgs only if interrupted from Ring 3 */
    testq $3, 144(%rsp)
    jz 1f
    swapgs
1:
    movq %rsp, %rdi
    cld
    /* Clear RFLAGS.AC (Bit 18) on interrupt/exception entry to maintain SMAP discipline */
    pushfq
    andq $~0x40000, (%rsp)
    popfq
    call isrDispatch

    cli
    testq $3, 144(%rsp)
    jz 2f
    swapgs
2:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax

    addq $16, %rsp   /* Pop vector and error_code */
    iretq

/* fn resumeTrapFrame(frame: *const anyopaque) callconv(.c) noreturn */
.global resumeTrapFrame
.align 16
resumeTrapFrame:
    cli
    movq %rdi, %rsp
    testq $3, 144(%rsp)
    jz 3f
    swapgs
3:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax
    addq $16, %rsp
    iretq

/* fn switchToSchedStack(sched_rsp: usize, entry: *const fn (usize) callconv(.c) noreturn, arg: usize) callconv(.c) noreturn */
.global switchToSchedStack
.align 16
switchToSchedStack:
    cli
    movq %rdi, %rsp
    xorq %rbp, %rbp
    movq %rdx, %rdi
    call *%rsi
1:
    cli
    hlt
    jmp 1b

.global isr_stub_table
.section .rodata
.align 8
isr_stub_table:
    .quad isr0,  isr1,  isr2,  isr3,  isr4,  isr5,  isr6,  isr7
    .quad isr8,  isr9,  isr10, isr11, isr12, isr13, isr14, isr15
    .quad isr16, isr17, isr18, isr19, isr20, isr21, isr22, isr23
    .quad isr24, isr25, isr26, isr27, isr28, isr29, isr30, isr31
    .quad isr32, isr33, isr34, isr35, isr36, isr37, isr38, isr39
    .quad isr40, isr41, isr42, isr43, isr44, isr45, isr46, isr47
    .quad isr48, isr49, isr50, isr51, isr52, isr53, isr54, isr55
