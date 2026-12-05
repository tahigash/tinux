# Tinux Interrupt and Exception Map

> **Purpose:**
> Documents the complete interrupt, exception, IRQ routing, and x86_64 Page Fault (`#PF` -> `SIGSEGV`) resolution architecture for the Tinux x86_64 kernel.

---

## 1. Overview of Interrupt Architecture

Tinux configures a 256-entry Interrupt Descriptor Table (IDT) loaded into the processor via the `lidt` instruction. The IDT manages three classes of events:
1. **CPU Exceptions (Vectors 0 to 31):** Hardware-generated traps, faults, and aborts.
2. **Hardware IRQs (Vectors 32 to 255):** External peripheral interrupts routed through the dual 8259A PIC, I/O APIC, and Local APIC.
3. **Software Interrupts (Vector 0x80):** Legacy Linux system call interface, operating alongside the primary fast `SYSCALL`/`SYSRET` mechanism.

All handlers and dispatchers are independent from-scratch implementations written in x86_64 assembly and Zig based strictly on the Intel 64 SDM Vol. 3A, System V AMD64 ABI, and POSIX.1-2024, without using any external or GPL-licensed kernel code.

---

## 2. CPU Exception Vectors (0 to 31)

When a CPU exception occurs, the hardware automatically pushes execution context onto the active stack. For exceptions that do not push a hardware error code, the low-level assembly stub pushes a dummy zero value to maintain a uniform stack frame.

| Vector | Mnemonic | Description | Type | Error Code | Action in Tinux |
| :---: | :---: | :--- | :---: | :---: | :--- |
| 0 | `#DE` | Divide Error | Fault | No (Dummy 0) | Terminates process with `SIGFPE` or panics if kernel |
| 1 | `#DB` | Debug Exception | Fault/Trap | No (Dummy 0) | Delivers `SIGTRAP` for single-step debugging |
| 2 | `#NMI`| Non-Maskable Interrupt | Interrupt | No (Dummy 0) | Kernel diagnostic report; halts CPU |
| 3 | `#BP` | Breakpoint (`int3`) | Trap | No (Dummy 0) | Halts/logs cleanly (`breakpoint_hit_count += 1`) |
| 4 | `#OF` | Overflow (`into`) | Trap | No (Dummy 0) | Delivers `SIGSEGV` |
| 5 | `#BR` | BOUND Range Exceeded | Fault | No (Dummy 0) | Delivers `SIGSEGV` |
| 6 | `#UD` | Invalid Opcode | Fault | No (Dummy 0) | Delivers `SIGILL` to user process or panics |
| 7 | `#NM` | Device Not Available | Fault | No (Dummy 0) | Initializes FPU/SSE state via `clts` |
| 8 | `#DF` | Double Fault | Abort | Yes | Uses dedicated IST1 stack; halts kernel |
| 9 | - | Coprocessor Segment Overrun | Fault | No (Dummy 0) | Reserved; panics |
| 10 | `#TS` | Invalid TSS | Fault | Yes | Panics with TSS selector diagnostics |
| 11 | `#NP` | Segment Not Present | Fault | Yes | Panics with segment selector index |
| 12 | `#SS` | Stack-Segment Fault | Fault | Yes | Delivers `SIGBUS` or expands stack |
| 13 | `#GP` | General Protection Fault | Fault | Yes | Diagnoses non-canonical access or SSE unalignment |
| 14 | `#PF` | Page Fault | Fault | Yes | Evaluates `CR2`; CoW break, demand paging, stack growth, or `SIGSEGV` (Sec 7) |
| 15 | - | Reserved | - | No (Dummy 0) | Ignored |
| 16 | `#MF` | x87 FPU Floating-Point | Fault | No (Dummy 0) | Delivers `SIGFPE` |
| 17 | `#AC` | Alignment Check | Fault | Yes | Delivers `SIGBUS` |
| 18 | `#MC` | Machine Check | Abort | No (Dummy 0) | Hardware error; halts CPU |
| 19 | `#XM` | SIMD Floating-Point | Fault | No (Dummy 0) | Delivers `SIGFPE` |
| 20 | `#VE` | Virtualization Exception | Fault | No (Dummy 0) | Reserved |
| 21..31| - | Reserved / Unused | - | No (Dummy 0) | Unhandled exception panic |

---

## 3. Register Context and `TrapFrame` Layout

The low-level assembly stubs in `src/arch/x86_64/isr.S` push general-purpose registers `rax` first and `r15` last above the exception vector and hardware/dummy error code, consolidating execution context into the exact 176-byte `TrapFrame` defined in `src/arch/x86_64/idt.zig`:

```zig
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
    }
};
```

### Memory Layout on Stack

```text
Higher Memory Addresses (Pushed by CPU hardware)
  [RSP + 168] SS          (Interrupted stack segment, 0x1B if Ring 3)
  [RSP + 160] RSP         (Interrupted stack pointer)
  [RSP + 152] RFLAGS      (Processor flags)
  [RSP + 144] CS          (Code segment, RPL bits [1:0] == 3 if Ring 3)
  [RSP + 136] RIP         (Faulting/interrupted instruction pointer)
  [RSP + 128] ERROR_CODE  (Hardware error code or dummy 0)
  [RSP + 120] VECTOR      (Interrupt vector number 0..255)
  [RSP + 112] RAX
  [RSP + 104] RBX
  [RSP +  96] RCX
  [RSP +  88] RDX
  [RSP +  80] RSI
  [RSP +  72] RDI
  [RSP +  64] RBP
  [RSP +  56] R8
  [RSP +  48] R9
  [RSP +  40] R10
  [RSP +  32] R11
  [RSP +  24] R12
  [RSP +  16] R13
  [RSP +   8] R14
  [RSP +   0] R15         (Top of stack passed to isrDispatch)
Lower Memory Addresses
```

### Kernel Ring 0 No-SSE and No-Red-Zone Interrupt Safety Invariant

`TrapFrame` saves general-purpose registers (`rax..r15`) without executing an `fxsave64`/`xsave` per interrupt or `#PF`. To guarantee that asynchronous hardware IRQs and synchronous demand-page/`#PF` handlers (such as `pmm.allocZeroedPage()` zeroing frames) never clobber userland `%xmm0..%xmm15` state across `iretq`, `build.zig` compiles the freestanding kernel target with `soft_float` enabled, `.mmx`/`.sse`/`.sse2`/`.avx`/`.avx2`/`.x87` disabled, and `.red_zone = false`, while `boot.S` retains `CR0.MP` and `CR4.OSFXSR` so Ring 3 userland processes can freely execute SSE/SIMD instructions.

---

## 4. Hardware IRQ Routing (Vectors 32 to 255)

The legacy 8259A Programmable Interrupt Controller (PIC) lines are remapped from the default IBM PC vectors (0..15) to vectors 32..47 to prevent collisions with Intel CPU exception vectors:
* Master PIC base vector: `0x20` (Vector 32)
* Slave PIC base vector: `0x28` (Vector 40)

| Vector | Legacy IRQ | Device / Controller | Function in Tinux |
| :---: | :---: | :--- | :--- |
| 32 | IRQ0 | 8254 PIT Timer | System clock tick (100 Hz); preemptive scheduling |
| 33 | IRQ1 | PS/2 Keyboard | Keyboard scan code processing |
| 34 | IRQ2 | Cascaded Slave PIC | Internal cascade routing |
| 35 | IRQ3 | Serial COM2 / COM4 | Auxiliary serial port |
| 36 | IRQ4 / GSI 4 | Serial COM1 (16550A) | UART input interrupt; routed via 8259A PIC (`TASK-006..019`) or IOAPIC GSI 4 (`TASK-025+`) |
| 37 | IRQ5 | Parallel Port 2 | Unused |
| 38 | IRQ6 | Floppy Controller | Unused |
| 39 | IRQ7 | Spurious PIC Interrupt | Spurious interrupt handler |
| 40 | IRQ8 | Real-Time Clock (RTC) | Periodic hardware clock |
| 41 | IRQ9 | ACPI / Free | Power management |
| 42 | IRQ10| Open PCI Line | PCI peripheral interrupt line |
| 43 | IRQ11| PCI Shared Line | VirtIO block device and VirtIO network notifications |
| 44 | IRQ12| PS/2 Mouse | Mouse input stream |
| 45 | IRQ13| Coprocessor Error | FPU error handling |
| 46 | IRQ14| Primary IDE / ATA | Legacy hard disk interface |
| 47 | IRQ15| Secondary IDE / ATA | CD-ROM interface |
| 48 | LVT Timer | Local APIC Timer | Per-core `100 Hz` preemption tick (BSP-only global ticks/alarms; all CPUs run quantum/steal, [SMP_SCHEDULER.md](SMP_SCHEDULER.md)) |
| 49 | IPI | SMP Reschedule IPI | Cross-core reschedule wakeup & affinity migration (`TASK-026`, `EOI` before switch) |
| 50 | IPI | SMP TLB Shootdown IPI | Cross-core `invlpg` / full `CR3` shootdown & atomic ack (`TASK-026`, deadlock-free poll) |
| 51 | MSI-X / IOAPIC | VirtIO-Block (`TASK-028`) | Modern VirtIO 1.0 Block completion IRQ (fallback to IOAPIC INTx when MSI-X absent) |
| 52 | MSI-X / IOAPIC | VirtIO-Net (`TASK-031`) | Modern VirtIO 1.0 `virtio-net-pci` (`0x1041` / `0x1000`) RX/TX completion IRQ (`virtio_net.onIrq()`) |
| 53 | MSI-X / IOAPIC | VirtIO-FS (`TASK-030`) | Modern VirtIO 1.0 `virtio-fs` (`0x105A` / `0x1043` bridge) FUSE completion IRQ (`virtio_fs.onIrq()`) |
| 54..55 | MSI-X | Reserved PCI MSI-X | Future PCIe MSI-X device vectors |
| 128| 0x80 | Software Syscall Gate | Legacy Linux 32-bit/64-bit int 0x80 fallback |
| 255| - | APIC Spurious Interrupt | Handles spurious bus cycles; MUST NOT issue EOI |

---

## 5. End of Interrupt (EOI) Protocol

When an IRQ finishes servicing, the kernel issues an End of Interrupt (EOI) signal according to the active interrupt controller:
* **For Master PIC only (Vectors 32..39 in legacy 8259A mode):**
  Write `0x20` to I/O port `0x20`.
* **For Slave PIC (Vectors 40..47 in legacy 8259A mode):**
  Write `0x20` to I/O port `0xA0`, followed by `0x20` to I/O port `0x20`.
* **For IOAPIC-Routed IRQs, MSI-X Vectors & Local APIC Vectors (`Vector 36` when `apic.isIoapicActive()`, `Vector 48`..`55`):**
  Write `0x00000000` to the Local APIC EOI register via HHDM at `vmm.physToKernelVirt(0xFEE0_00B0)`. When IOAPIC routing is active, legacy 8259A PIC lines are masked (`0x21 = 0xFF`, `0xA1 = 0xFF`). Direct MSI-X messages delivered to LAPIC Vectors `51..55` MUST issue `apic.sendEoi()` upon draining device rings.
* **For APIC Spurious Interrupt (`Vector 255`):**
  Return directly via `iretq` with **NO EOI**.
* **Preemptive Switch Ordering Invariant:** Local APIC Vector `48` MUST execute `apic.sendEoi()` **before** invoking `task.preemptCurrentTask(frame)` / switching tasks via `resumeTrapFrame`/`resumeSyscallFrame`, otherwise LAPIC ISR bit 48 stays set and blocks subsequent timer ticks.

---

## 6. System Call Invocation Pathways

Tinux provides two distinct mechanisms for entering kernel mode from user space:

1. **Fast Syscall Path (`SYSCALL` instruction):**
   * Configured via Model-Specific Registers (`MSR_STAR`, `MSR_LSTAR`, `MSR_FMASK`).
   * On `syscallEntry` (`IF=0` via `FMASK`), executes `swapgs` to bring the calling core's `*CpuLocal` into `MSR_GS_BASE`, saves user `%rsp` into `%gs:16`, switches to kernel stack `%gs:8`, pushes the 128-byte `SyscallFrame`, and calls `syscallDispatch`.
   * On exit (`cli`), executes `swapgs; sysretq` to restore Ring 3 `GS_BASE` and return cleanly.
   * Does not touch the IDT, avoiding memory accesses and descriptor table lookups.
   * Primary interface used by in-tree userland binaries and standard Linux libraries.

2. **Legacy Syscall Gate (`int 0x80`, Vector 128):**
   * Configured in the IDT with Privilege Level 3 (`DPL=3`), allowing user processes to execute software interrupts.
   * Provides compatibility with 32-bit legacy Linux binaries.

3. **Non-Returning Syscall Resume (`resumeSyscallFrame` in `src/arch/x86_64/syscall_entry.S`):**
   * Exports `pub extern fn resumeSyscallFrame(frame: *SyscallFrame) callconv(.c) noreturn`.
   * Executes `cli; movq %rdi, %rsp;`, restores `r15..rax, r11 (user_rflags), rcx (user_rip), rsp (user_rsp)` directly from `frame`, executes `swapgs`, and returns to Ring 3 via `sysretq`.
   * Used when switching to a task that originally blocked or yielded in a syscall, or when exiting a fatal Ring 3 `#PF` via another task's `SyscallFrame`.

4. **Preempted TrapFrame Resume (`resumeTrapFrame` in `src/arch/x86_64/isr.S`):**
   * Exports `pub extern fn resumeTrapFrame(frame: *const TrapFrame) callconv(.c) noreturn`.
   * Executes `cli; movq %rdi, %rsp;`, checks `testq $3, 144(%rsp)` (`@offsetOf(TrapFrame, "cs")`), executes conditional `swapgs` when returning to Ring 3, pops all 15 GPRs (`r15..rax`), executes `addq $16, %rsp` over `vector` and `error_code`, and returns via `iretq`.
   * **Register Preservation Invariant:** Unlike `sysretq` (which overwrites `%rcx` and `%r11`), `iretq` preserves all 15 Ring 3 general-purpose registers across asynchronous Local APIC timer preemption.

---

## 7. Page Fault (`#PF`, Vector 14) Resolution & `SIGSEGV` Delivery Pipeline

When Vector 14 raises `#PF`, hardware loads the linear faulting address into `CR2` and pushes the 64-bit `error_code`:

| Constant | Bit | Value | Meaning When Set (`1`) |
| :--- | :---: | :---: | :--- |
| `PF_PRESENT` | 0 | `1 << 0` | Protection violation on present page (0 = non-present page) |
| `PF_WRITE` | 1 | `1 << 1` | Write access (0 = read or fetch) |
| `PF_USER` | 2 | `1 << 2` | Ring 3 user-mode access (0 = Ring 0 supervisor access) |
| `PF_RSVD` | 3 | `1 << 3` | Reserved PTE/PDE bit violation (always fatal in kernel) |
| `PF_INSTR` | 4 | `1 << 4` | Instruction fetch |

### 7.1 Decision Tree (`fault.handlePageFault`)

```text
Vector 14 (#PF) -> isrDispatch(frame: *TrapFrame)
  cr2 = readCr2()
  err = frame.error_code
  |
  +-- (err & PF_USER) == 0 OR (err & PF_RSVD) != 0 OR (frame.cs & 3) != 3
  |     -> Return .kernel_panic
  |        Dump CR2, ErrorCode, RIP, CS, GPRs -> io.qemuExit(.failure)
  |
  +-- User Fault: cr2 < USER_ADDR_MIN or cr2 >= USER_ADDR_MAX
  |     -> Return .sigsegv
  |
  +-- Branch A: CoW Write Break
  |     (err & PF_PRESENT) != 0 AND (err & PF_WRITE) != 0
  |     Lookup PTE flags: (flags & PTE_USER) != 0 AND (flags & PTE_COW) != 0
  |     Lookup VMA at cr2: (vma.prot & PROT_WRITE) != 0
  |       -> Break CoW (refcount == 1 ? in-place : alloc+copy+decRef) + invlpg
  |       -> Return .resolved -> isr_common_stub iretq retries instruction
  |
  +-- Branch B: Demand Paging (Anonymous Lazy Mapping)
  |     (err & PF_PRESENT) == 0
  |     Lookup PTE flags: not PTE_PROT_NONE
  |     Lookup VMA at cr2: VMA exists and VMA.prot allows fault access:
  |       if PF_WRITE: (vma.prot & PROT_WRITE) != 0
  |       else:        (vma.prot & (PROT_READ | PROT_EXEC)) != 0
  |       -> allocZeroedPage(), mapPage with VMA flags, invlpg
  |       -> Return .resolved -> isr_common_stub iretq retries instruction
  |
  +-- Branch C: User Stack Auto-Growth
  |     (err & PF_PRESENT) == 0 AND no VMA contains cr2
  |     cr2 in [USER_STACK_LIMIT, stack_vma.start) AND stack_vma.flags.grows_down
  |     page_vaddr >= cur_as.brk_current + PAGE_SIZE AND no VMA in [page_vaddr, stack_vma.start)
  |       -> Expand stack_vma.start = page_vaddr
  |       -> allocZeroedPage(), mapPage(PTE_PRESENT | PTE_WRITABLE | PTE_USER), invlpg
  |       -> Return .resolved -> isr_common_stub iretq retries instruction
  |
  +-- Branch D: All Other Faults (NULL, unmapped, PROT_NONE, read-only write)
        -> Return .sigsegv
```

### 7.2 Custom `SIGSEGV` Handler Delivery (`signal.deliverTrapSignal`)

When `fault.handlePageFault` returns `.sigsegv`:

1. **Eligibility Check:**
   * A custom handler can run ONLY if:
     * `cur.state == .RUNNING` and `!cur.in_signal_handler`
     * `act = cur.sigactions[SIGSEGV]` has `act.sa_handler > 1` (`SIG_DFL == 0`, `SIG_IGN == 1` are ignored/unblockable for hardware faults)
     * `SIGSEGV` bit (`1 << 10`) is NOT masked in `cur.sig_mask` (per POSIX, synchronous hardware faults when `SIGSEGV` is blocked or set to `SIG_IGN` force default termination).
2. **TrapFrame -> SignalFrame Transformation:**
   * Construct a `SyscallFrame` snapshot from `TrapFrame` (`r15..rax`, `user_rflags = frame.rflags`, `user_rip = frame.rip`, `user_rsp = frame.rsp`).
   * Reserve the 128-byte System V AMD64 red zone below `frame.rsp` and compute a 16B-aligned slot minus return address: `sigframe_vaddr = ((frame.rsp - 128 - @sizeOf(SignalFrame)) & ~@as(usize, 0xF)) - 8`.
   * Write `SignalFrame` (`pretcode = act.sa_restorer` if `SA_RESTORER` else inline `TRAMPOLINE_BYTES` for `rt_sigreturn`, `saved_sigmask`, `saved_regs`) through `uaccess.writeStruct(SignalFrame, sigframe_vaddr, &sf)`.
   * On `uaccess.writeStruct` failure (`EFAULT`, e.g., stack exhausted or corrupted RSP), return `false` to fall back immediately to default termination without recursive fault loops.
3. **Enter Handler:**
   * Record `cur.last_sigframe_vaddr = sigframe_vaddr`, `cur.in_signal_handler = true`, update `cur.sig_mask` (unless `SA_NODEFER`), rewrite `frame.rip = act.sa_handler`, `frame.rsp = sigframe_vaddr`, `frame.rdi = SIGSEGV`, and return `true`.
   * `isr_common_stub` pops registers and executes `iretq` straight into the Ring 3 handler; if the handler repairs the mapping (for example via `sys_mprotect`) and returns via `rt_sigreturn`, `restoreSignalFrame` restores `saved_regs` and retries the faulting instruction.

### 7.3 Default `SIGSEGV` Termination & `wait4` Status Encoding

When `signal.deliverTrapSignal` returns `false` (no eligible custom handler):

* **PID 1 (Init) Fatal Guard:** If `cur.pid == 1` or `cur.tgid == 1`, Tinux prints the full `#PF` trap dump (including `CR2`, `ErrorCode`, `RIP`, `RSP`, and registers) and exits QEMU cleanly with failure status (`io.qemuExit(.failure)`), terminating bad init binaries immediately instead of hanging.
* **Child / Thread-Group Termination (`task.terminateCurrentTaskBySignal(SIGSEGV)`):**
  1. Terminates sibling threads if multi-threaded (`cur.tgid`), marks process `.ZOMBIE` with `term_sig = 11` and `exit_status = 128 + 11` (`139`), closes open FDs (`closeAllFds()`), wakes any parent in `WAITING_CHILD`, and sends `SIGCHLD` to `parent_pid`.
  2. Selects the next runnable task via `scheduleNextOrWait()`, calls `activateTask(next_idx)` (which switches `CR3` away from the dead task's `pml4_phys`), runs `signal.deliverPendingSignals(next_frame)`, and exits the `#PF` ISR without returning to the dead task via `syscall_arch.resumeSyscallFrame(next_frame)`.
* **`wait4` Status Encoding & Phase 1 Compatibility Contract:**
  * Normal exit (`term_sig == 0`): `wstatus = (exit_status & 0xFF) << 8`.
  * Signal termination (`term_sig != 0`): `wstatus = ((exit_status & 0xFF) << 8) | (term_sig & 0x7F)`:
    * For `SIGSEGV` (11): `wstatus = (139 << 8) | 11 = 0x8B0B`.
    * For `SIGKILL` (9): `wstatus = (137 << 8) | 9 = 0x8909`.
  * This encoding preserves backward compatibility with existing Phase 1 `adversarial_task10_challenger.zig` (which asserts `((reaped_status >> 8) & 0xFF) == 137` after `SIGKILL`) while providing valid low-byte `WTERMSIG(wstatus) = wstatus & 0x7F` (`11` for `SIGSEGV`, `9` for `SIGKILL`) and `WIFEXITED(wstatus) == false`.
  * **Phase 2 Forward Note (`TASK-038` Dynamic Userland):** Standard Linux `wait4` encodes signal termination purely in the low byte `(sig & 0x7F)` so musl `WIFSIGNALED(s)` (`(((s) & 0xffff) - 1U < 0xffu)`) evaluates `(wstatus & 0xFF00) == 0`; when `TASK-038` introduces unmodified musl binaries, test assertions in `TASK-010` and `wait4` encoding will be reconciled together.

---

## 8. Local APIC Timer Preemption (Vector 48) and `swapgs` Safety Contract

Starting in `TASK-025`, PIT Channel 2 (`10 ms` one-shot) calibrates the Local APIC periodic timer to fire IDT Vector `48` at `100 Hz`. See [SMP_SCHEDULER.md](SMP_SCHEDULER.md) for full lock-ordering and Per-CPU `CpuLocal` contracts:

1. **Conditional `swapgs` on Every IDT Vector:** Every IDT stub enters through an Interrupt Gate (`0x8E` or `0xEE`, guaranteeing hardware `IF=0`), pushes all 15 GPRs (`TrapFrame`), and executes `testq $3, 144(%rsp); jz; swapgs` on BOTH entry and exit (`144 == @offsetOf(TrapFrame, "cs")`). Interrupts arriving while in Ring 0 (`(cs & 3) == 0`) leave `MSR_GS_BASE` untouched, while interrupts from Ring 3 swap cleanly.
2. **Ring 0 Non-Preemption Rule:** If Vector `48` interrupts Ring 0 kernel mode (`(frame.cs & 3) == 0`), `timer.onLapicTick` advances system ticks, fires alarms/sleepers, sets `percpu.current().need_resched = 1` on quantum expiry, calls `apic.sendEoi()`, and returns directly via `iretq`.
3. **Ring 3 Preemption Path:** If Vector `48` interrupts Ring 3 (`(frame.cs & 3) == 3`), quantum expires, and `sched.pickNextRunnable()` / work stealing returns another runnable task, `timer.onLapicTick` calls `apic.sendEoi()` FIRST, then invokes `task.preemptCurrentTask(frame)` which records `cur.saved_trap_frame = frame`, moves `cur` to `.READY`, transitions cleanly through the per-CPU scheduler stack (`switchToSchedStack`), releases `cur.on_cpu`, activates the next task, and dispatches either via `resumeTrapFrame` (`iretq`) or `resumeSyscallFrame` (`sysretq`).

### 8.1 Reschedule IPI (Vector 49) & Cross-CPU TLB Shootdown IPI (Vector 50)

* **Vector `49` (SMP Reschedule IPI):**
  1. Calls `apic.sendEoi()` **before** any dispatch decision.
  2. Increments `percpu.current().resched_ipi_count`.
  3. If the CPU was halted inside idle (`percpu.currentTaskIndex() == IDLE_TASK_IDX`), returning via `iretq` breaks `hlt` and resumes the idle dispatch loop immediately.
  4. If the CPU was executing Ring 3 (`(frame.cs & 3) == 3`) and the task's `cpu_affinity_mask` excludes the current CPU (or `sched.onReschedIpi(frame)` chooses to switch), calls `task.preemptCurrentTask(frame)` after `sendEoi()`.
* **Vector `50` (Cross-CPU TLB Shootdown IPI):**
  1. Invokes `tlb.onShootdownIpi()`, which tests the current CPU bit in `pending_mask` (idempotent if already serviced inside `tlb.shootdownRange` `tryAcquire` contention polling).
  2. If pending, checks `target_pml4 == 0 or vmm.readCr3() == target_pml4`; executes `invlpg` per page (when `<= 16` pages) or full `CR3` reload (`> 16` pages or full address space).
  3. Increments `percpu.current().tlb_shootdown_count`, clears its bit in `pending_mask` with `.release` ordering, and executes `apic.sendEoi()`.
  4. Never acquires any `IrqSpinLock` inside Vector `50` so peer cores waiting on `pending_mask` can never deadlock.
