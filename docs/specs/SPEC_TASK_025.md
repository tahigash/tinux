# Tinux Implementation Specification: TASK-025

> **Document Status:** APPROVED FOR BUILDER EXECUTION
> * **Architect (Structure & Harness):** AI System Architect
> * **Auditor (Low-Level & ABI Contract):** AI Code Auditor
> * **Target Builder:** Autonomous AI Builder Agent
> * **Prerequisite:** `TASK-024` Passed (Polymorphic `VfsOps`/`FileOps`, explicit-buffer `ByteReader`/`ByteWriter`, upper-half kernel heap `PML4[274]`, dynamic `VfsTable`/`Task`/`AddressSpace`, `zig build test`, and Stage A regression PASS)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field offsets shared with assembly (`CpuLocal`, `TrapFrame`, `SyscallFrame`, `Tss`), alter `LockRank` ordering, or modify directory paths defined in this specification. Preserve 100% runtime behavior across `TASK-001`..`TASK-020`, `TASK-022`, `TASK-023`, and `TASK-024`.
2. **Strict Zig `0.17.1` Freestanding Idioms:**
   Follow Section 1 ("Zig Idiom Cheat Sheet") exclusively. Zero deprecated `0.13.0` built-ins.
3. **Compile-Time ABI Verification:**
   `CpuLocal`, `Tss`, `TrapFrame`, and `SyscallFrame` MUST retain `comptime` `@sizeOf`, `@alignOf`, and `@offsetOf` assertions matching `syscall_entry.S` and `isr.S` byte offsets (`%gs:0`, `%gs:8`, `%gs:16`, `144(%rsp)`).
4. **3-Strike Escalation Protocol (Halt on 3rd Failure):**
   * If compilation, `zig build test`, or `./scripts/verify_qemu.sh` fails **3 consecutive times**, halt speculative fixes.
   * Run `./scripts/triage_crash.py --out ESCALATION_REPORT.md` and complete the Section 7 escalation report template.
5. **Design-Doc-First & Original Implementation Gate:**
   * Verify `docs/architecture/SMP_SCHEDULER.md`, `docs/architecture/INTERRUPT_MAP.md`, and `docs/architecture/PHASE2_ARCHITECTURE.md` are reviewed before editing source files.
   * Implement strictly from scratch using only the normative public specifications in Section 2.1. Zero code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig `0.17.1`)

| Operation | Prohibited (Deprecated / Unsafe) | Required (Zig `0.17.1` Pattern) |
| :--- | :--- | :--- |
| Atomic counters / ticket locks | Plain non-atomic loads/stores or inline lock asm in sync layer | `std.atomic.Value(u32)` with `.acq_rel` / `.acquire` / `.release` + `cpuRelax()` |
| Spinlock IRQ masking | Blind `sti` on unlock inside nested critical section | Save `RFLAGS`, execute `cli`, restore `sti` ONLY if `(saved_rflags & 0x200) != 0` |
| Inline asm clobbers | `::: "memory"` | `::: .{ .memory = true }` (confined to `src/arch/` and `src/sync/`) |
| Interrupt `swapgs` safety | Unconditional `swapgs` in `isr_common_stub` | Conditional `testq $3, 144(%rsp); jz` (`@offsetOf(TrapFrame, "cs") == 144`) on BOTH entry and exit with `IF == 0` |
| Preempted task return | Using `sysretq` (`resumeSyscallFrame`) for timer-preempted task | Restore `TrapFrame` via `resumeTrapFrame(tf)` + `iretq` so `%rcx` and `%r11` remain intact |
| APIC / IOAPIC MMIO access | Assuming identity-mapped MMIO after user CR3 switches | Access through `vmm.physToKernelVirt(LAPIC_PHYS_BASE + off)` / `IOAPIC_PHYS_BASE` |
| Host-compatible locks & helpers | Unconditional `rdmsr`/`cli`/`pushfq` during host tests | Guard CPU-privileged instructions with `if (builtin.os.tag == .freestanding)` |
| Array initialization & hints | `[_]T{v} ** N` / `@setCold(true)` | `@splat(v)` / `@branchHint(.cold)` / `@branchHint(.likely)` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-025`
* **Title:** `Per-CPU State (GS_BASE/swapgs), Ticket Spinlocks & Lock Ordering, IOAPIC IRQ Routing, and Local APIC Timer Preemption`
* **Subsystem:** `arch/x86_64`, `sync`, `drivers`, `mm`, `proc`, `personality/linux`
* **Roadmap Reference:** `docs/ROADMAP_PHASE2.md` (Stage B)
* **Target Files to Create:**
  * `src/arch/x86_64/percpu.zig` (`CpuLocal` 64-byte aligned Per-CPU struct, `MAX_CPUS`, `initBsp`, `initAp`, `current`, `currentCpuId`, `currentTaskIndex`, `setCurrentTaskIndex`)
  * `src/sync/spinlock.zig` (`LockRank`, `LockOrderTracker`, `TicketSpinLock`, `IrqGuard`, `IrqSpinLock` supporting both freestanding kernel and host `std.Thread` tests)
  * `src/user/preempt_test.zig` (Ring 3 `TASK-025` verifier: CPU-bound `CLONE_VM` thread preemption with zero `sched_yield` in spin loops, `%rcx`/`%r11`/GPR integrity verification across timer preemptions, CPU-bound multi-process `fork` fairness, `SYS_SCHED_YIELD`, and `CLOCK_MONOTONIC`/`nanosleep` under `100 Hz` LAPIC timer)
* **Target Files to Modify:**
  * `src/arch/x86_64/gdt.zig` (Per-CPU `[MAX_CPUS]` GDT tables, `[MAX_CPUS]Tss`, `[MAX_CPUS]` 16 KiB `#DF` IST1 stacks, `initForCpu(cpu_id)`, `setKernelStackForCpu(cpu_id, rsp0)`, `setKernelStack(rsp0)` delegating to current CPU)
  * `src/arch/x86_64/syscall.zig` (Retire global `kernel_rsp_scratch`/`user_rsp_scratch`, add `initForCpu()`, update `setKernelRsp` to write `percpu.current().kernel_rsp` and `gdt.setKernelStack`, declare `pub extern fn resumeTrapFrame(frame: *const anyopaque) callconv(.c) noreturn;`)
  * `src/arch/x86_64/syscall_entry.S` (`swapgs` and `%gs:16`/`%gs:8` scratch stack switch on `syscallEntry` entry, `cli; swapgs; sysretq` on `syscallEntry` exit, `swapgs` before `iretq` in `enterUserMode` and before `sysretq` in `resumeSyscallFrame`)
  * `src/arch/x86_64/isr.S` (Add `isr37..isr50` and `isr255` stubs + `isr_stub_table` entries; conditional `testq $3, 144(%rsp); jz; swapgs` on `isr_common_stub` entry and exit; export `resumeTrapFrame`)
  * `src/arch/x86_64/idt.zig` (Install gates `0..50` and `255` (`0x8E`/`0xEE`); route Vector `36` via IOAPIC or legacy PIC EOI; route Vector `48` LAPIC timer -> `timer.onLapicTick(frame)` with EOI before preemption; handle Vector `255` spurious with NO EOI; `comptime` check `@offsetOf(TrapFrame, "cs") == 144`; update `#PF` `cur` check and panic print)
  * `src/arch/x86_64/apic.zig` (Route LAPIC/IOAPIC MMIO through `vmm.physToKernelVirt`; add `ioapicWrite`, `encodeIoapicRedir`, `routeIoapicIrq`, `maskAllIoapicIrqs`, `enableIoapicRouting`, `sendEoi`, `isIoapicActive`, `computeLapicInitialCount`, `calibrateAndStartLapicTimer(hz)`, `isLapicTimerActive`; initialize per-CPU GDT + `percpu.initAp` + `syscall_arch.initForCpu` in `apMain`)
  * `src/drivers/serial.zig` (Add `console_lock: IrqSpinLock` with `.console` rank + `writeStringRaw` / `printRaw` bypass for `tinuxPanic` and fatal trap diagnostics)
  * `src/drivers/timer.zig` (Retain legacy PIT `onTick()` for `TASK-006..019` and add LAPIC `onLapicTick(frame: *TrapFrame)` advancing ticks/alarms/sleepers, running EOI before preemptive Ring 3 switch, and flagging `need_resched` on Ring 0 ticks)
  * `src/drivers/tty.zig` (Use `apic.sendEoi()` in `onIrq4()` when `apic.isIoapicActive()`, otherwise legacy `outb(0x20, 0x20)`)
  * `src/mm/pmm.zig` (Guard `allocPage` / `freePage` / `incRef` / `decRef` / `getRefCount` / `getFreePageCount` with `pmm_lock: IrqSpinLock` at `.pmm` rank)
  * `src/mm/heap.zig` (Guard `init` / `kmallocAligned` / `kfree` / `resizeFn` with `heap_lock: IrqSpinLock` at `.mm` rank so `growHeap` acquires `.mm -> .pmm` cleanly)
  * `src/proc/signal.zig` (Protect signal updates cleanly and add `deliverPendingSignalsToTrap(frame: *idt.TrapFrame) ?*syscall_arch.SyscallFrame` for resuming timer-preempted tasks with pending ignored/fatal/custom signals)
  * `src/proc/task.zig` (Add `saved_trap_frame: ?*idt.TrapFrame = null` on `Task`, `PREEMPT_QUANTUM_TICKS: u32 = 2`, `task_table_lock: IrqSpinLock` at `.task_table` rank, `switchToTask(next_idx) noreturn`, `preemptCurrentTask(frame: *idt.TrapFrame) noreturn`, `yieldCurrentTask(frame: *SyscallFrame) *SyscallFrame`; sync `percpu.current().current_task_idx`)
  * `src/personality/linux/mod.zig` (Use `task.switchToTask(next_idx)` on `.block_task` so syscall blockers can resume either `TrapFrame` or `SyscallFrame` peers)
  * `src/personality/linux/sys_proc.zig`, `sys_ipc.zig`, `sys_time.zig` (Route blocking/exit task switches via `task.switchToTask(next_idx)`; implement real yielding on `SYS_SCHED_YIELD`)
  * `src/main.zig` (Add `.TASK_025` to `TaskId`, `comptime` `refAllDecls` for `percpu` and `spinlock`, call `percpu.initBsp()` immediately after `gdt.init()` in every boot path `runTask002..runFullKernel`, enable IOAPIC GSI 4 routing and `apic.calibrateAndStartLapicTimer(timer.HZ)` in `runFullKernel` for `.TASK_025`+)
  * `src/host_tests.zig` (Host unit tests for `CpuLocal` offsets, `TicketSpinLock` FIFO & multi-thread `std.Thread` stress, `LockOrderTracker`, `encodeIoapicRedir`, and `computeLapicInitialCount`)
  * `scripts/verify_qemu.sh` (Build `src/user/preempt_test.zig` into `/bin/preempt_test` for `TASK_NUM >= 25`, add `25)` interactive case and `[TINUX_PREEMPT]` pass check)
* **Read-Only Reference Files:**
  * `docs/architecture/SMP_SCHEDULER.md`
  * `docs/architecture/INTERRUPT_MAP.md`
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `docs/ROADMAP_PHASE2.md`
  * `src/uapi/linux.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SMP_SCHEDULER.md` (Created: specifies 64-byte aligned `CpuLocal` `%gs` layout, Per-CPU GDT/TSS/IST1, complete `swapgs` balance matrix, FIFO `TicketSpinLock`/`IrqSpinLock` with 8-rank `LockOrderTracker`, IOAPIC `IOREDTBL` GSI 4 routing, PIT Ch2 LAPIC timer calibration, dual `TrapFrame`/`SyscallFrame` preemption & `iretq` register preservation, `TASK-026` forward contract, and host unit test plan)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: updates Vector `36`, `48`, `49`, `50`, `255` routing, IOAPIC vs PIC EOI + EOI-before-switch rule, `swapgs` IDT/syscall contract, `resumeTrapFrame`, and Section 8 LAPIC timer preemption)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Baseline Stage B canonical lock hierarchy `.task_table -> .mm -> .vfs -> .inode -> .ipc_or_sock -> .runqueue -> .pmm -> .console` and `MSR_GS_BASE` design)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A (Local APIC Timer, `ICR`, `EOI`, Spurious Vector, `MSR_GS_BASE`, `MSR_KERNEL_GS_BASE`, `SWAPGS`, `SYSCALL`/`SYSRET`, `IRET`, 64-bit TSS Busy bit semantics)
  * Intel 82093AA I/O Advanced Programmable Interrupt Controller (IOAPIC) Datasheet (`IOREGSEL`, `IOWIN`, `IOREDTBL0..23`)
  * Intel 8254 Programmable Interval Timer Datasheet & PC/AT System Timer PPI Port `0x61` (PIT Channel 2 `10 ms` gate calibration)
  * System V AMD64 Application Binary Interface Specification (Preserved vs Scratch Registers, 16-Byte Stack Alignment)
  * POSIX.1-2024 (IEEE Std 1003.1) (`sched_yield`, `nanosleep`, `clock_gettime`, signals, process/thread preemptive progress)
  * Zig `0.17.1` Language Reference (`std.atomic.Value`, `extern struct`, `packed struct`, `std.Thread`, `callconv(.c)`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and x86_64 assembly based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external OS repository.

---

## 3. Hardware Registers, MSRs, IDT Vectors & Syscall ABI Contract (Audited)

### 3.1 MSR & Local APIC / IOAPIC Registers

| Register / MSR | Address / MSR ID | Configuration in `TASK-025` |
| :--- | :---: | :--- |
| `MSR_FS_BASE` | `0xC000_0100` | Per-task user TLS base (`ARCH_SET_FS` / `CLONE_SETTLS`) |
| `MSR_GS_BASE` | `0xC000_0101` | Active Ring 0 `&cpu_locals[cpu_id]`; swapped on `SYSCALL`/Ring 3 `ISR` |
| `MSR_KERNEL_GS_BASE` | `0xC000_0102` | Holds `&cpu_locals[cpu_id]` while CPU executes Ring 3; `0` in kernel init |
| `LAPIC_REG_EOI` | `0xFEE0_00B0` (via HHDM) | Write `0` before any preemptive switch or IOAPIC/LAPIC ISR exit |
| `LAPIC_REG_SVR` | `0xFEE0_00F0` (via HHDM) | `0x0000_01FF` (APIC software enable bit 8 + spurious vector `0xFF`) |
| `LAPIC_REG_LVT_TIMER` | `0xFEE0_0320` (via HHDM) | `0x0002_0030` (Periodic mode bit 17, unmasked, Vector `48`) |
| `LAPIC_REG_TMRINITCNT` | `0xFEE0_0380` (via HHDM) | PIT Ch2 calibrated initial count for `100 Hz` (`10 ms` tick) |
| `LAPIC_REG_TMRCURRCNT` | `0xFEE0_0390` (via HHDM) | Current down-counter read during PIT Ch2 calibration |
| `LAPIC_REG_TMRDIV` | `0xFEE0_03E0` (via HHDM) | `0x0000_0003` (Divide configuration = divide by `16`) |
| `IOAPIC IOREGSEL/IOWIN` | `0xFEC0_0000` / `+0x10` | `IOREDTBL4` (`0x18`/`0x19`) routes COM1 GSI `4` -> Vector `36`, APIC ID `0` |

### 3.2 Linux Syscall Interface (`x86_64`)

| Syscall | Number | `rdi` | `rsi` | `rdx` | Return (`rax`) | `TASK-025` Behavior |
| :--- | :---: | :--- | :--- | :--- | :---: | :--- |
| `sys_sched_yield` | `24` | `-` | `-` | `-` | `0` | Saves `frame`, yields `.READY`, calls `switchToTask(next_idx)` if another `.READY` task exists, resumes cleanly returning `0` |

---

## 4. Exact Data Structures, Assembly Contracts & Signatures

### 4.1 `src/arch/x86_64/percpu.zig`

```zig
const std = @import("std");
const builtin = @import("builtin");

pub const MAX_CPUS: usize = 8;
pub const MAX_LOCK_DEPTH: usize = 16;

pub const CpuLocal = extern struct {
    self_ptr: usize = 0,          // +0  (%gs:0)
    kernel_rsp: usize = 0,        // +8  (%gs:8)
    user_rsp: usize = 0,          // +16 (%gs:16)
    cpu_id: u32 = 0,              // +24
    apic_id: u32 = 0,             // +28
    current_task_idx: usize = 0,  // +32
    online: u32 = 0,              // +40
    irq_depth: u32 = 0,           // +44
    preempt_ticks: u64 = 0,       // +48
    quantum_remaining: u32 = 2,   // +56
    need_resched: u32 = 0,        // +60
    lock_rank_top: u8 = 0,        // +64
    lock_rank_stack: [MAX_LOCK_DEPTH]u8 = @splat(0), // +65..80

    comptime {
        std.debug.assert(@offsetOf(CpuLocal, "self_ptr") == 0);
        std.debug.assert(@offsetOf(CpuLocal, "kernel_rsp") == 8);
        std.debug.assert(@offsetOf(CpuLocal, "user_rsp") == 16);
        std.debug.assert(@offsetOf(CpuLocal, "current_task_idx") == 32);
    }
};

pub fn initBsp() void;
pub fn initAp(cpu_id: u32, apic_id: u32) void;
pub fn current() *CpuLocal;
pub fn currentCpuId() u32;
pub fn currentTaskIndex() usize;
pub fn setCurrentTaskIndex(idx: usize) void;
```

### 4.2 `src/sync/spinlock.zig`

```zig
const std = @import("std");
const builtin = @import("builtin");

pub const LockRank = enum(u8) {
    unordered = 0,
    task_table = 10,
    mm = 20,
    vfs = 30,
    inode = 40,
    ipc_or_sock = 50,
    runqueue = 60,
    pmm = 70,
    console = 80,
};

pub const LockOrderError = error{
    LockOrderViolation,
    LockStackOverflow,
    LockStackUnderflow,
};

pub const LockOrderTracker = struct {
    top: u8 = 0,
    stack: [16]u8 = @splat(0),

    pub fn pushRank(self: *LockOrderTracker, rank: LockRank) LockOrderError!void;
    pub fn popRank(self: *LockOrderTracker, rank: LockRank) LockOrderError!void;
};

pub const TicketSpinLock = struct {
    next_ticket: std.atomic.Value(u32) = .init(0),
    now_serving: std.atomic.Value(u32) = .init(0),
    rank: LockRank = .unordered,

    pub fn acquire(self: *TicketSpinLock) void;
    pub fn tryAcquire(self: *TicketSpinLock) bool;
    pub fn release(self: *TicketSpinLock) void;
};

pub const IrqGuard = struct {
    lock: *IrqSpinLock,
    saved_rflags: u64,

    pub fn release(self: IrqGuard) void;
};

pub const IrqSpinLock = struct {
    inner: TicketSpinLock = .{},

    pub fn init(rank: LockRank) IrqSpinLock;
    pub fn acquire(self: *IrqSpinLock) IrqGuard;
};
```

### 4.3 `src/arch/x86_64/apic.zig`, `gdt.zig`, `syscall.zig`, and Assembly Contracts

```zig
// src/arch/x86_64/gdt.zig
pub fn initForCpu(cpu_id: usize) void;
pub fn setKernelStackForCpu(cpu_id: usize, rsp0: u64) void;

// src/arch/x86_64/syscall.zig
pub fn initForCpu() void;
pub extern fn resumeTrapFrame(frame: *const anyopaque) callconv(.c) noreturn;

// src/arch/x86_64/apic.zig
pub const LAPIC_REG_LVT_TIMER: usize = 0x0320;
pub const LAPIC_REG_TMRINITCNT: usize = 0x0380;
pub const LAPIC_REG_TMRCURRCNT: usize = 0x0390;
pub const LAPIC_REG_TMRDIV: usize = 0x03E0;
pub const LAPIC_TIMER_VECTOR: u8 = 48;
pub const LAPIC_SPURIOUS_VECTOR: u8 = 255;

pub fn encodeIoapicRedir(
    vector: u8,
    dest_apic_id: u8,
    masked: bool,
    level_triggered: bool,
    active_low: bool,
) u64;
pub fn computeLapicInitialCount(elapsed_10ms: u32, target_hz: u32) u32;
pub fn routeIoapicIrq(gsi: u8, vector: u8, dest_apic_id: u8, masked: bool) void;
pub fn maskAllIoapicIrqs() void;
pub fn enableIoapicRouting() void;
pub fn isIoapicActive() bool;
pub fn sendEoi() void;
pub fn calibrateAndStartLapicTimer(target_hz: u32) void;
pub fn isLapicTimerActive() bool;
```

```asm
/* src/arch/x86_64/syscall_entry.S */
syscallEntry:
    swapgs
    movq %rsp, %gs:16        /* CpuLocal.user_rsp */
    movq %gs:8, %rsp         /* CpuLocal.kernel_rsp */
    ... /* push 128-byte SyscallFrame (pushq %gs:16 first) */
    call syscallDispatch
    movq %rax, %rsp
    cli
    ... /* pop r15..rax, r11, rcx */
    swapgs
    popq %rsp                /* user_rsp */
    sysretq

/* src/arch/x86_64/isr.S */
isr_common_stub:
    pushq %rax ... pushq %r15
    testq $3, 144(%rsp)      /* @offsetOf(TrapFrame, "cs") == 144 */
    jz 1f
    swapgs
1:
    movq %rsp, %rdi
    cld
    call isrDispatch
    cli
    testq $3, 144(%rsp)
    jz 2f
    swapgs
2:
    popq %r15 ... popq %rax
    addq $16, %rsp
    iretq

resumeTrapFrame:
    cli
    movq %rdi, %rsp
    testq $3, 144(%rsp)
    jz 3f
    swapgs
3:
    popq %r15 ... popq %rax
    addq $16, %rsp
    iretq
```

### 4.4 `src/proc/task.zig`, `src/proc/signal.zig`, and `src/drivers/timer.zig`

```zig
// In src/proc/task.zig
pub const PREEMPT_QUANTUM_TICKS: u32 = 2;
// Added field on Task:
//   saved_trap_frame: ?*idt.TrapFrame = null,
pub fn switchToTask(next_idx: usize) noreturn;
pub fn preemptCurrentTask(frame: *idt.TrapFrame) noreturn;
pub fn yieldCurrentTask(frame: *SyscallFrame) *SyscallFrame;

// In src/proc/signal.zig
pub fn deliverPendingSignalsToTrap(frame: *idt.TrapFrame) ?*SyscallFrame;

// In src/drivers/timer.zig
pub fn onLapicTick(frame: *idt.TrapFrame) void;
```

---

## 5. Step-by-Step Implementation Logic & State Transitions

1. **Step 1: `src/arch/x86_64/percpu.zig`, `gdt.zig`, and `syscall.zig`**
   - Create `percpu.zig` with 64-byte aligned `CpuLocal` array `[MAX_CPUS]CpuLocal`, `initBsp()`, `initAp()`, and inline `%gs:0` read guarded by `if (builtin.os.tag == .freestanding and gs_initialized)`.
   - Refactor `gdt.zig` to per-CPU `[MAX_CPUS]` GDT, TSS, and `#DF` IST1 stacks with `initForCpu(cpu_id)` and `setKernelStackForCpu(cpu_id, rsp0)`.
   - Update `syscall.zig`: retire `kernel_rsp_scratch` / `user_rsp_scratch`, add `initForCpu()` (retaining default fallback RSP before `task.initPid1`), update `setKernelRsp(rsp)` to populate `percpu.current().kernel_rsp` and `gdt.setKernelStack(rsp)`, and declare `resumeTrapFrame`.
   - Update `src/main.zig` so EVERY kernel boot mode (`runTask002..runFullKernel`) calls `percpu.initBsp()` immediately after `gdt.init()` (remembering `gdt.init()` clears `MSR_GS_BASE`).

2. **Step 2: `src/sync/spinlock.zig` + Locking Core Subsystems (`serial.zig`, `pmm.zig`, `heap.zig`, `task.zig`)**
   - Implement `LockOrderTracker`, `TicketSpinLock`, `IrqGuard`, `IrqSpinLock`. Track active rank stack on `percpu.current().lock_rank_*` in freestanding kernel builds and test `LockOrderTracker` directly in host unit tests.
   - Add `console_lock` (`LockRank.console`) to `serial.zig` (wrapping `writeString`/`print`, while providing lock-free `writeStringRaw`/`printRaw` for `tinuxPanic` & `idt` fatal dumps).
   - Add `pmm_lock` (`LockRank.pmm`) to `pmm.zig` and `heap_lock` (`LockRank.mm`) to `heap.zig` (calling internal unlocked helpers cleanly during nested ops or `growHeap -> pmm.allocZeroedPage()` verifying `.mm (20) < .pmm (70)`!).
   - Add `task_table_lock` (`LockRank.task_table`) to `task.zig` for slot allocation/reap/lookup/wake mutations (releasing before calling `switchToTask` / `timer.waitForNextTick`!).

3. **Step 3: `syscall_entry.S`, `isr.S`, and `idt.zig` `swapgs` + Vector `36`/`48`/`49`/`50`/`255`**
   - Update `syscall_entry.S` (`swapgs` on `syscallEntry` entry & exit + `enterUserMode` + `resumeSyscallFrame`).
   - Update `isr.S` (`isr37..50` + `isr255`, symmetric `testq $3, 144(%rsp); swapgs` on `isr_common_stub`, `resumeTrapFrame`).
   - Update `idt.zig`: extend `isr_stub_table` to `37..50` + `isr255`, bind IDT gate `255` (`0x8E`), dispatch `frame.vector == 48` -> `timer.onLapicTick(frame)`, `frame.vector == 255` -> return (NO EOI), and keep `frame.vector == 32` (`timer.onTick()`) and `frame.vector == 36` (`tty.onIrq4()`).

4. **Step 4: IOAPIC Routing & PIT Ch2 Calibrated LAPIC Timer (`apic.zig`, `tty.zig`, `timer.zig`)**
   - Convert all `LAPIC` and `IOAPIC` MMIO pointer casts in `apic.zig` to `vmm.physToKernelVirt(LAPIC_PHYS_BASE + off)`.
   - Implement `ioapicWrite`, `encodeIoapicRedir`, `routeIoapicIrq`, `maskAllIoapicIrqs`, `enableIoapicRouting` (masks 8259A PIC `0x21`/`0xA1 = 0xFF`, routes GSI 4 -> Vector `36` APIC ID `0`), `sendEoi`, `computeLapicInitialCount`, and `calibrateAndStartLapicTimer(100)`.
   - Upgrade `apic.apMain` to initialize `gdt.initForCpu(logical_id)`, `percpu.initAp(logical_id, my_id)`, `idt.loadIdtOnAp()`, and `syscall_arch.initForCpu()` cleanly before parking in `hlt`.
   - Update `tty.onIrq4()` to issue `apic.sendEoi()` if `apic.isIoapicActive()`, otherwise legacy `outb(0x20, 0x20)`.

5. **Step 5: Dual-Frame Preemptive Switching & Signals (`signal.zig`, `task.zig`, `mod.zig`, `sys_*.zig`, `main.zig`)**
   - In `task.zig`, add `saved_trap_frame: ?*idt.TrapFrame = null` on `Task`.
   - Ensure `activateTask(next_idx)` sets `percpu.setCurrentTaskIndex(next_idx)`, clears `percpu.current().need_resched = 0`, resets `quantum_remaining = PREEMPT_QUANTUM_TICKS`, sets `RSP0`, `CR3`, and `MSR_FS_BASE`.
   - Implement `switchToTask(next_idx) noreturn`:
     * If `next.saved_trap_frame` is non-null: clear `next.saved_trap_frame = null`, call `if (signal.deliverPendingSignalsToTrap(tf)) |exit_f| syscall_arch.resumeSyscallFrame(exit_f);` else `syscall_arch.resumeTrapFrame(tf)`.
     * Else: resume via `const sf = signal.deliverPendingSignals(next.saved_frame); syscall_arch.resumeSyscallFrame(sf);`.
   - Implement `preemptCurrentTask(frame: *idt.TrapFrame) noreturn`: sets `cur.saved_trap_frame = frame`, sets `cur.state = .READY`, finds `next_idx = scheduleNextReady() orelse current_task_idx`, calls `activateTask(next_idx)`, and calls `switchToTask(next_idx)`.
   - In `timer.onLapicTick(frame: *TrapFrame)`: increment ticks, poll UART & VirtIO-Net, check alarms/sleepers, **call `apic.sendEoi()` FIRST**, then if `(frame.cs & 3) == 3` and quantum hits `0` and another `.READY` task exists, call `task.preemptCurrentTask(frame)`. Otherwise reset `need_resched = 1` on `(frame.cs & 3) == 0` and return normally.
   - Route `.block_task` in `mod.zig`, `handleExit` / `handleExitGroup` / `SYS_SCHED_YIELD` in `sys_proc.zig`, `handlePause` / `handleFutex` in `sys_ipc.zig`, and `handleNanosleep` in `sys_time.zig` cleanly through `task.switchToTask(next_idx)`.
   - Clear `saved_trap_frame = null` in `forkCurrentTask` / `cloneCurrentTask` / `handleExecve` so children and `execve` images always enter through their `SyscallFrame`.

6. **Step 6: Ring 3 `TASK-025` Preemption Challenger (`src/user/preempt_test.zig`), `host_tests.zig`, and `verify_qemu.sh`**
   - `preempt_test.zig` tests:
     1. Pure CPU-bound `CLONE_VM` thread preemption (`thread_a` & `thread_b` run busy counter loops up to `5_000_000+` iterations with ZERO `sched_yield` / syscalls inside their loops, proving APIC timer preemption switches threads cleanly via atomic flag handoff!).
     2. Register integrity across preemption: assembly or naked helper loads distinct poison patterns into `%rcx`, `%r11`, `%rbx`, `%rbp`, `%r12`..`%r15` across tight CPU spin iterations covering several `10 ms` timer interrupts and asserts zero corruption (`sysretq` would instantly corrupt `%rcx`/`%r11` if accidentally used!).
     3. Multi-process CPU-bound `fork` fairness: fork 2 CPU-bound child processes that spin and reach target iterations concurrently, then exit `0` cleanly.
     4. Real `SYS_SCHED_YIELD` (`24`) and `CLOCK_MONOTONIC` / `nanosleep` monotonicity verification under `100 Hz` LAPIC Timer + IOAPIC COM1 console responsiveness.

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **`percpu.initBsp()` AFTER `gdt.init()`:** `gdt.init()` reloads `%gs = 0x10`, zeroing `MSR_GS_BASE`. Initialize `percpu.initBsp()` strictly after `gdt.init()`, including inside `runTask002..runTask005`.
2. **Symmetric `IF = 0` Across `swapgs`:** Every IDT gate entering `isr_common_stub` MUST be Interrupt Gate (`0x8E` or `0xEE`, clearing `IF`), `enterUserMode` / `resumeSyscallFrame` / `resumeTrapFrame` MUST start with `cli`, and `syscallEntry` MUST execute `cli` before restoring Ring 3 `swapgs` + `sysretq`.
3. **Never Resume Preempted `TrapFrame` via `sysretq`:** `sysretq` overwrites `%rcx` and `%r11`. Always resume timer-preempted tasks through `resumeTrapFrame` (`iretq`).
4. **LAPIC `sendEoi()` BEFORE Context Switch:** `timer.onLapicTick` MUST call `apic.sendEoi()` BEFORE `task.preemptCurrentTask(frame)` switches stacks via `iretq`/`sysretq`, otherwise LAPIC ISR bit 48 remains stuck forever.
5. **Ring 0 Non-Preemption Rule:** Never preempt when `(frame.cs & 3) == 0`; defer via `need_resched` and return cleanly.
6. **Per-CPU GDT/TSS Before `apMain`:** Calling `ltr $0x28` on BSP's Busy TSS causes `#GP` on AP1. Each CPU MUST call `gdt.initForCpu(cpu_id)`.
7. **Mask 8259A PIC in IOAPIC Mode:** When IOAPIC GSI 4 -> Vector `36` is active (`TASK-025`+), mask Master/Slave 8259A PIC (`0x21 = 0xFF`, `0xA1 = 0xFF`) so UART/PIT IRQs do not double-deliver; keep Vector `255` EOI-free.
8. **Lock-Free Panic Output:** `tinuxPanic()` and `#PF`/`#GP` trap dumps MUST use `serial.writeStringRaw` / `serial.printRaw`, never acquiring `console_lock`.
9. **Interruptible Stack Reclamation:** `task_table_lock` MUST be released BEFORE calling `switchToTask` or `timer.waitForNextTick()` (never spin-sleep or `sti; hlt` while holding an `IrqSpinLock`).

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & spec readiness
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host unit tests (including multi-threaded TicketSpinLock & IOAPIC/APIC helpers)
zig build test --summary all

# Tier 2: QEMU verification (TASK-025 2x + 256M, regressions TASK-022..024, full Phase 1 TASK-020)
./scripts/verify_qemu.sh TASK-025 20
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-025 20
./scripts/verify_qemu.sh TASK-024 20
./scripts/verify_qemu.sh TASK-023 15
./scripts/verify_qemu.sh TASK-022 15
./scripts/run_regression.sh --stage TASK-020 --timeout 25
./scripts/preflight_check.sh
```

### 6.2 Expected Output (Pass Criteria)

* `zig build test`: all host unit tests PASS (including `CpuLocal` offset checks, 4-thread `TicketSpinLock` contention, `LockOrderTracker`, `encodeIoapicRedir`, and `computeLapicInitialCount`).
* `zig build -Dtask=TASK-025`: finishes with zero errors and zero warnings.
* QEMU serial output contains IOAPIC + LAPIC Timer init log and `preempt_test` markers and exits with QEMU code `33` (`exit 0` from harness):
  ```text
  [TINUX_TEST] START: TASK-025
  [PREEMPT_TEST] PASS: CPU-bound CLONE_VM thread preemption (zero yield) verified
  [PREEMPT_TEST] PASS: %rcx/%r11/GPR preservation across timer preemption verified
  [PREEMPT_TEST] PASS: Multi-process CPU-bound fork fairness verified
  [PREEMPT_TEST] PASS: sched_yield and LAPIC CLOCK_MONOTONIC/nanosleep verified
  [TINUX_PREEMPT] Per-CPU GS_BASE/swapgs, TicketSpinLock, IOAPIC GSI4 & LAPIC 100Hz preemption verified!
  [TINUX_TEST] PASS: TASK-025
  ```
* Zero unexpected `#PF`, `#GP`, `#DF`, lock-order violations, `swapgs` panics, or deadlocks across `TASK-025`, `TASK-024`, `TASK-023`, `TASK-022`, and all `25` checks in `run_regression.sh --stage TASK-020`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If compilation, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-025

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / QEMU Boot / APIC Calibration / Thread Preemption / Register Check]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / RIP, RSP, CS, RFLAGS, GS_BASE]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on swapgs balance, iretq vs sysretq, LAPIC EOI order, IOAPIC masking, or lock rank]
```
