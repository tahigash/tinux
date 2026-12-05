.section .text
.code64

.macro EXTABLE fault_lbl, fixup_lbl
.pushsection .tinux_extable, "a", @progbits
.align 8
    .quad \fault_lbl
    .quad \fixup_lbl
.popsection
.endm

/*
 * fn uaccessCopyRaw(dst: [*]u8, src: [*]const u8, len: usize, use_smap: u8) callconv(.c) usize
 * Copies `len` bytes from `src` to `dst` on the active CR3, optionally bracketing
 * with stac/clac when SMAP is active. Returns remaining uncopied byte count (0 = success).
 */
.global uaccessCopyRaw
.align 16
uaccessCopyRaw:
    testq %rdx, %rdx
    jz .Lcopy_ret_zero
    movb %cl, %r8b
    testb %r8b, %r8b
    jz .Lcopy_loop
    stac
.Lcopy_loop:
.Lcopy_load:
    movb (%rsi), %al
.Lcopy_store:
    movb %al, (%rdi)
    incq %rsi
    incq %rdi
    decq %rdx
    jnz .Lcopy_loop
.Lcopy_done:
    testb %r8b, %r8b
    jz .Lcopy_ret
    clac
.Lcopy_ret:
    movq %rdx, %rax
    ret
.Lcopy_ret_zero:
    xorl %eax, %eax
    ret
EXTABLE .Lcopy_load, .Lcopy_done
EXTABLE .Lcopy_store, .Lcopy_done

/*
 * fn uaccessProbeUserByte(addr: usize, use_smap: u8) callconv(.c) isize
 * Reads one byte from `addr` with optional SMAP stac/clac.
 * Returns byte value (0..255) on success, or -14 (-EFAULT) on #PF recovery.
 */
.global uaccessProbeUserByte
.align 16
uaccessProbeUserByte:
    movb %sil, %r8b
    testb %r8b, %r8b
    jz .Lprobe_u_read
    stac
.Lprobe_u_read:
    movzbl (%rdi), %eax
    testb %r8b, %r8b
    jz .Lprobe_u_ok
    clac
.Lprobe_u_ok:
    ret
.Lprobe_u_fault:
    testb %r8b, %r8b
    jz .Lprobe_u_efault
    clac
.Lprobe_u_efault:
    movq $-14, %rax
    ret
EXTABLE .Lprobe_u_read, .Lprobe_u_fault

/*
 * fn uaccessProbeRawNoStac(addr: usize) callconv(.c) isize
 * Reads one byte from `addr` without setting RFLAGS.AC.
 * Used to verify SMAP faults and unmapped guard-page faults recover cleanly.
 */
.global uaccessProbeRawNoStac
.align 16
uaccessProbeRawNoStac:
.Lprobe_nostac_read:
    movzbl (%rdi), %eax
    ret
.Lprobe_nostac_fault:
    movq $-14, %rax
    ret
EXTABLE .Lprobe_nostac_read, .Lprobe_nostac_fault

/*
 * fn kernelWriteRoProbe(addr: usize, val: u64) callconv(.c) isize
 * Attempts a Ring 0 write to verify CR0.WP enforcement + extable recovery.
 */
.global kernelWriteRoProbe
.align 16
kernelWriteRoProbe:
.Lro_write:
    movq %rsi, (%rdi)
    xorl %eax, %eax
    ret
.Lro_fault:
    movq $-14, %rax
    ret
EXTABLE .Lro_write, .Lro_fault

/*
 * fn kernelExecUserProbe(user_addr: usize, fixup_slot: *usize) callconv(.c) isize
 * Registers per-CPU fixup RIP before calling `user_addr` to verify SMEP traps PF_INSTR.
 */
.global kernelExecUserProbe
.align 16
kernelExecUserProbe:
    leaq .Lsmep_fault(%rip), %rax
    movq %rax, (%rsi)
    call *%rdi
    movq $0, (%rsi)
    xorl %eax, %eax
    ret
.Lsmep_fault:
    movq $-14, %rax
    ret
