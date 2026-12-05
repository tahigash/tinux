# Tinux Stage B SMP, Locking, Interrupt Routing & Preemptive Scheduler Design

> **Purpose:**
> Authoritative architectural design document for Tinux Stage B (`TASK-025` .. `TASK-026`), specifying Per-CPU state (`MSR_GS_BASE` / `swapgs`), Per-CPU GDT/TSS, FIFO `TicketSpinLock` / `IrqSpinLock` and canonical lock ordering, IOAPIC IRQ routing, Local APIC PIT-calibrated `100 Hz` timer preemption via `TrapFrame`/`iretq`, and full multi-core SMP runqueues, `Vector 49`/`50` IPIs, cross-CPU TLB shootdown, and affinity scheduling (`TASK-026`).

---

## 1. Overview, Scope, and Originality Boundary

Phase 2 Stage A (`TASK-021` .. `TASK-024`) established Zig `0.17.1`, the Framekernel `uaccess` TCB boundary, dynamic PMM/VMA/CoW/HHDM, and dynamic VFS/Task/Heap capacity scaling. However, scheduling in Stage A remained purely cooperative (blocking only on syscalls or `hlt` loops) on the Bootstrap Processor (BSP), while AP1 idled after `INIT-SIPI-SIPI`, global scratch slots (`kernel_rsp_scratch`, `user_rsp_scratch`) and static `tss` could not scale across cores, and all hardware IRQs relied solely on the legacy 8259A PIC.

Stage B eliminates these limitations cleanly across two milestones:

1. **`TASK-025` (Per-CPU Foundations, Synchronization, IOAPIC & APIC Timer Preemption):**
   * Per-CPU context struct `CpuLocal` anchored via `MSR_GS_BASE` (`0xC000_0101`) / `MSR_KERNEL_GS_BASE` (`0xC000_0102`) with symmetric `swapgs` discipline across `SYSCALL`, `enterUserMode`, `resumeSyscallFrame`, and all IDT traps/IRQs (`isr_common_stub` / `resumeTrapFrame`).
   * Per-CPU GDT, `Tss`, and `#DF` IST1 stacks (`gdt.initForCpu`) so BSP and AP cores never collide on Busy TSS (`0x8B`) or `tss.rsp0`.
   * Fair FIFO `TicketSpinLock`, interrupt-safe `IrqSpinLock`, and an explicit lock-ordering validator (`LockOrderTracker`) preventing deadlocks across `task_table`, `mm`, `vfs`, `inode`, `ipc_or_sock`, `runqueue`, `kheap`, `pmm`, and `console`.
   * IOAPIC `IOREDTBL` IRQ routing (COM1 UART GSI 4 -> Vector `36`, legacy 8259A masked when APIC mode active) and PIT Channel 2 (`10 ms`) calibrated Local APIC periodic timer (`100 Hz`, Vector `48`).
   * Preemptive Ring 3 multitasking saving full GPRs in `TrapFrame` and resuming preempted tasks strictly via `resumeTrapFrame` + `iretq` (preserving `%rcx` and `%r11`), plus real `SYS_SCHED_YIELD`.
2. **`TASK-026` (True SMP Multi-Core Scheduler & Cross-CPU IPIs):**
   * Per-CPU `RunQueue` arrays (`LockRank.runqueue = 60`), lock-free idle/load-aware `selectTargetCpu` placement, and single-lock work stealing (`selectStealVictim`).
   * Dedicated per-CPU scheduler trampoline stack (`switchToSchedStack`) + atomic `Task.on_cpu` handoff ownership preventing kernel stack races and lost wakeups.
   * AP1 startup barrier release + per-core calibrated LAPIC `100 Hz` timer (BSP-only global tick ownership), `Vector 49` Reschedule IPI, deadlock-free `Vector 50` TLB Shootdown IPI (`src/mm/tlb.zig`), and real affinity-enforcing `sched_setaffinity` / `sched_getaffinity` / `getcpu`.

All code is an independent clean-sheet Zig `0.17.1` and x86_64 assembly implementation derived strictly from Intel 64 SDM Vol. 3A, Intel 82093AA I/O APIC Datasheet, Intel 8254 PIT Datasheet, System V AMD64 ABI, and POSIX.1-2024, without copying code from any external OS project.

---

## 2. Per-CPU Context (`src/arch/x86_64/percpu.zig`), `swapgs`, and Per-CPU GDT/TSS

### 2.1 Cache-Aligned `CpuLocal` ABI Contract

Each online CPU (`0 .. MAX_CPUS - 1`, `MAX_CPUS = 8`) owns a dedicated 64-byte aligned `CpuLocal` slot stored in `cpu_locals: [MAX_CPUS]CpuLocal align(64)` so neighboring cores never suffer cache-line false sharing on hot syscall/timer counters.

The first three fields form a frozen assembly ABI shared with `src/arch/x86_64/syscall_entry.S` and verified via `comptime` `@offsetOf` assertions:

```text
Offset   Size   Field               Assembly Access (in Ring 0 after swapgs)
+0       8      self_ptr            %gs:0   -> *CpuLocal (self-pointer for Zig current())
+8       8      kernel_rsp          %gs:8   -> Per-CPU active task kernel stack top (RSP0)
+16      8      user_rsp            %gs:16  -> Per-CPU temporary Ring 3 RSP scratch on SYSCALL entry
+24      4      cpu_id              Logical CPU index (0 = BSP, 1..7 = APs)
+28      4      apic_id             Hardware Local APIC ID
+32      8      current_task_idx    Active task slot index running on this CPU
+40      4      online              1 once initialized and online
+44      4      irq_depth           Nested interrupt/ISR depth on this CPU
+48      8      preempt_ticks       Per-CPU timer preemption counter
+56      4      quantum_remaining   Remaining ticks before Ring 3 reschedule
+60      4      need_resched        Non-zero when Ring 0 deferred reschedule requested
+64      17     lock_rank_top +     Per-CPU LockOrderTracker stack (rank[0..16])
                lock_rank_stack
+88      8      sched_stack_top     Per-CPU 16 KiB trampoline stack top (TASK-026)
+96      8      resched_ipi_count   Count of Vector 49 reschedule IPIs serviced
+104     8      tlb_shootdown_count Count of Vector 50 TLB shootdowns serviced
+112     8      idle_ticks          Per-CPU idle hlt tick count (fits in 128B struct)
```

* Because `percpu.current()` reads `movq %gs:0, %rax` in freestanding Ring 0 builds (and safely returns `&cpu_locals[0]` before `initBsp()` or in host unit tests), global `kernel_rsp_scratch` and `user_rsp_scratch` variables in `syscall.zig` are retired cleanly.
* `percpu.initBsp()` runs right after `gdt.init()` in every kernel entry path (`runTask002..runFullKernel`) so `#PF`, `#BP`, `SYSCALL`, and lock-order checks never read uninitialized `%gs:0`.
* `percpu.initAp(cpu_id, apic_id)` writes `MSR_GS_BASE = @intFromPtr(&cpu_locals[cpu_id])` and `MSR_KERNEL_GS_BASE = 0` inside `apic.apMain()` before enabling interrupts.

### 2.2 Per-CPU GDT, TSS, and `#DF` IST1 Stack (`src/arch/x86_64/gdt.zig`)

In x86_64, executing `ltr` marks the TSS descriptor's Busy bit (`0x89 -> 0x8B`), causing a `#GP` if a second CPU executes `ltr` on the same GDT slot, and a single shared `tss.rsp0` corrupts Ring 3 -> Ring 0 interrupt stacks across SMP cores. Therefore:

* `gdt.zig` maintains per-CPU tables: `gdt_tables: [MAX_CPUS][7]u64 align(16)`, `tss_table: [MAX_CPUS]Tss align(16)`, and `df_stacks: [MAX_CPUS][16384]u8 align(16)`.
* Selector offsets remain identical across all CPUs (`0x08` Kernel CS, `0x10` Kernel DS, `0x18|3` User DS, `0x20|3` User CS, `0x28` TSS).
* `gdt.initForCpu(cpu_id)` populates TSS descriptor entries `[5..6]` pointing to `&tss_table[cpu_id]`, binds `ist1` to `&df_stacks[cpu_id] + 16384`, loads `lgdt`, reloads `cs/ds/es/fs/gs/ss`, and loads `ltr $0x28`.
* **CRITICAL GDT Ordering:** `gdt.initForCpu(0)` writes `gdt_tables[0]` and resets `gs = 0x10`, clearing `MSR_GS_BASE`! Therefore `percpu.initBsp()` (or `percpu.initAp`) MUST run **after** `gdt.initForCpu(...)`, never before.
* `gdt.setKernelStack(rsp0)` updates `tss_table[percpu.currentCpuId()].rsp0`; `syscall_arch.setKernelRsp(rsp)` updates both `percpu.current().kernel_rsp` and `gdt.setKernelStack(rsp)`.

### 2.3 Complete `swapgs` Balance Matrix

To guarantee `MSR_GS_BASE` ALWAYS holds `&cpu_locals[cpu_id]` inside Ring 0 and `MSR_KERNEL_GS_BASE` holds `&cpu_locals[cpu_id]` while executing Ring 3 userland (so Ring 3 TLS / `%gs` remains isolated in `MSR_GS_BASE` and can never observe kernel pointers), EVERY Ring 0 <-> Ring 3 and interrupt transition follows this exact `IF = 0`-protected contract:

| Transition | `IF` State | Assembly Action | Invariant at Target |
| :--- | :---: | :--- | :--- |
| Boot (`percpu.initBsp` / `initAp`) | `0` | `wrmsr(MSR_GS_BASE, &cpu_locals[cpu_id])`, `wrmsr(MSR_KERNEL_GS_BASE, 0)` | Ring 0 active `GS` = `&CpuLocal` |
| `enterUserMode` (Ring 0 -> Ring 3) | `0` (`cli`) | Clear user GPRs, build `iretq` frame, execute **`swapgs; iretq`** | Ring 3 `KERNEL_GS_BASE` = `&CpuLocal` |
| `syscallEntry` (Ring 3 -> Ring 0) | `0` (`FMASK`) | **`swapgs`**, save `%rsp -> %gs:16`, load `%gs:8 -> %rsp`, push `SyscallFrame`, `call syscallDispatch` | Ring 0 active `GS` = `&CpuLocal` |
| `syscallEntry` return (Ring 0 -> Ring 3) | `0` (`cli` before `swapgs`) | `mov %rax, %rsp`, pop `SyscallFrame`, **`cli; swapgs; sysretq`** | Ring 3 `KERNEL_GS_BASE` = `&CpuLocal` |
| `resumeSyscallFrame` (Ring 0 -> Ring 3) | `0` (`cli`) | `mov %rdi, %rsp`, pop `SyscallFrame`, **`swapgs; sysretq`** | Ring 3 `KERNEL_GS_BASE` = `&CpuLocal` |
| `isr_common_stub` entry | `0` (`0x8E`/`0xEE` gate) | Push 15 GPRs, `testq $3, 144(%rsp); jz 1f; swapgs; 1:` (`144 = @offsetOf(TrapFrame, "cs")`) | Swaps ONLY if interrupted CS was Ring 3 |
| `isr_common_stub` exit / `resumeTrapFrame` | `0` (`cli`) | `cli; testq $3, 144(%rsp); jz 2f; swapgs; 2:` pop 15 GPRs, `add $16, %rsp`, **`iretq`** | Swaps ONLY if returning to Ring 3 |

> [!IMPORTANT]
> In `syscallEntry` return, C/Zig `syscallDispatch` or `scheduleNextOrWait()` may temporarily execute `sti; hlt; cli` inside idle loops before returning to `syscallEntry`. Therefore `syscallEntry`'s return path MUST execute `cli` before `swapgs; popq ... sysretq` (after switching `%rsp` off `SyscallFrame`? Wait: execute `cli` before `swapgs` and after restoring `%r11`/`%rcx`/`%rsp` OR right before `swapgs` while still on kernel stack since `sysretq` reloads `RFLAGS` from `%r11` atomically on transition to Ring 3!). Checking `RFLAGS.IF == 0` across `swapgs; popq %rsp; sysretq` prevents any timer IRQ from arriving between `swapgs` (now holding user GS!) and `sysretq`!

---

## 3. FIFO Ticket Spinlocks & Lock Ordering (`src/sync/spinlock.zig`)

### 3.1 `TicketSpinLock` and `IrqSpinLock`

To prevent reader/writer starvation on contended multi-core locks, Tinux uses a FIFO ticket lock (`TicketSpinLock`):

* **Fields:** `next_ticket: std.atomic.Value(u32) = .init(0)`, `now_serving: std.atomic.Value(u32) = .init(0)`, `rank: LockRank = .unordered`.
* **`acquire()`:**
  1. Verify rank ordering via `LockOrderTracker.push(self.rank)` (in freestanding kernel mode or host debug checks).
  2. Atomically fetch-and-add `1` on `next_ticket` (`.acq_rel`).
  3. Spin while `now_serving.load(.acquire) != my_ticket`, issuing `io.cpuRelax()` (`pause` on x86_64; `std.atomic.spinLoopHint()` on host tests) to reduce memory bus contention and SMT pipeline stalls.
* **`release()`:**
  1. `LockOrderTracker.pop(self.rank)`.
  2. `now_serving.store(my_serving +% 1, .release)` (equivalent to advancing serving ticket strictly under `.release` ordering so all critical-section writes become visible before the next waiter observes equality).
* **`IrqSpinLock`:**
  * `acquire()`: saves local `RFLAGS`, executes `cli` (`if (builtin.os.tag == .freestanding)`), then acquires the inner `TicketSpinLock`. Returns `IrqGuard{ .saved_rflags = flags, .lock = self }`.
  * `release(guard)`: releases the inner `TicketSpinLock`, then restores local `IF` (`sti`) ONLY if `(guard.saved_rflags & 0x200) != 0` -- never prematurely enabling interrupts inside an already-`cli` critical section or nested lock!
  * Calling `.acquire()` from an ISR on a lock held by interrupted code on the SAME CPU can deadlock if interrupts were enabled when acquired; `IrqSpinLock` guarantees no single-CPU interrupt-handler self-deadlock on locks acquired in process context.

### 3.2 Canonical Lock Ordering Hierarchy (`LockRank`)

Every kernel spinlock carries a static `LockRank`. Acquiring a lock while holding another lock on the current CPU MUST satisfy `new_rank > current_top_rank` (strictly ascending acquisition):

| Rank Order | `LockRank` Enum | Value | Protected Subsystems |
| :---: | :--- | :---: | :--- |
| 1 | `.task_table` | `10` | `task_slots`, `next_pid`, zombie/dead-thread list |
| 2 | `.mm` | `20` | `AddressSpace` pool, `VmaTable`, fault serialization (`vma.zig`) |
| 3 | `.vfs` | `30` | `VfsTable`, `MountTable`, directory tree (`vfs.zig`) |
| 4 | `.inode` | `40` | Per-node dynamic `rw_data` / metadata |
| 5 | `.ipc_or_sock` | `50` | `pipes`, `epoll`, `sockets`, `futex` wait queue (`pipe.zig`, `futex.zig`) |
| 6 | `.device` | `55` | VirtIO device queues, DMA slot pools, MSI-X block I/O (`virtio_blk.zig`, `dma.zig`) |
| 7 | `.runqueue` | `60` | Per-CPU `RunQueue` arrays (`sched.zig`) |
| 8 | `.mmio` | `62` | PCI MMIO virtual aperture allocator (`vmm.mapMmioRange` in `vmm.zig`) |
| 9 | `.kheap` | `65` | Kernel dynamic heap free list (`heap_lock` in `heap.zig`) |
| 10 | `.pmm` | `70` | PMM `bitmap` & frame `refcounts` (`pmm_lock` in `pmm.zig`) |
| 11 | `.console` | `80` | `COM1` UART serial TX & TTY line buffer (`console_lock`, `tty_lock`) |

* **Why `.device` (`55`) and `.mmio` (`62`) fit here:** VFS/filesystem handlers (`.vfs = 30`, `.inode = 40`) invoke VirtIO device I/O (`.device = 55`) cleanly; `vmm.mapMmioRange()` (`.mmio = 62`) allocates page-table frames from `.pmm (70)`, and device drivers allocate DMA frames (`.device 55 -> .pmm 70`) or wake waiters without inverting `.runqueue (60)` -> `.pmm (70)`.

* **Why `.kheap` (`65`) sits between `.runqueue` (`60`) and `.pmm` (`70`):** Any subsystem (including `.mm`, `.vfs`, `.task_table`, or future scheduler helpers) may allocate/free kernel heap objects via `heap.allocator()`, and `heap.growHeapLocked()` naturally requests physical frames from `pmm.allocZeroedPage()` (`.kheap 65 -> .pmm 70`) without ever inverting locks.
* **Why `.pmm` (`70`) sits below `.mm` (`20`), `.vfs` (`30`), and `.kheap` (`65`):** Page-fault handlers (`Vma` -> `pmm.allocZeroedPage`), `heap.growHeap()`, and `sys_fork` (`vma` -> `pmm`) acquire physical frames inside higher-level subsystems.
* **Why `.console` (`80`) sits lowest:** Any subsystem may print diagnostics (`serial.print`) while holding higher-ranked locks.
* **No Cross-CPU Lock Nesting Across Runqueues:** Scheduler enqueue/steal operations (`sched.zig`) acquire at most ONE `CpuRunQueue.lock` at any instant; never hold `cpu[a].lock` while acquiring `cpu[b].lock`.
* **Panic Bypass Invariant:** `tinuxPanic()` and `#PF`/`#GP` trap dumps MUST invoke lock-free `serial.writeStringRaw()` / `serial.printRaw()` so a fault triggered while holding `.console` never deadlocks crash reporting.

---

## 4. IOAPIC IRQ Routing & Local APIC Timer (`apic.zig`, `timer.zig`)

### 4.1 Higher-Half MMIO Access

All Local APIC (`LAPIC_PHYS_BASE = 0xFEE0_0000`) and I/O APIC (`IOAPIC_PHYS_BASE = 0xFEC0_0000`) MMIO accesses translate through `vmm.physToKernelVirt(...)` (pointing to the uncached `PTE_CACHE_DISABLE` aliases mapped in `vmm.init()`).

### 4.2 IOAPIC Redirection (`IOREDTBL`)

* Register pairs at `reg_index = 0x10 + 2 * irq`: low 32 bits (`vector`, `delivery_mode = 000 Fixed`, `dest_mode = 0 Physical`, `polarity = 0 Active-High`, `trigger = 0 Edge`, `mask = bit 16`), high 32 bits (`destination = apic_id << 24`).
* `encodeIoapicRedir(vector, dest_apic_id, masked, level_triggered, active_low) -> u64` is a pure host-testable helper verified in `src/host_tests.zig`.
* When IOAPIC routing is enabled (`apic.enableIoapicRouting()`, active in `TASK-025`+):
  1. Mask all IOAPIC redirection entries `0 .. ioapic_max_entries - 1`.
  2. Mask legacy 8259A Master (`0x21 = 0xFF`) and Slave (`0xA1 = 0xFF`) PIC lines so external IRQs never double-fire through PIC + IOAPIC.
  3. Route **GSI `4`** (UART COM1 serial IRQ) to IDT **Vector `36`** (`0x24`), target BSP APIC ID `0`, edge-triggered, unmasked.
  4. Set `ioapic_active = true`; subsequent Vector `36` handling (`tty.onIrq4`) issues `apic.sendEoi()` instead of `outb(0x20, 0x20)`.
* Legacy builds (`TASK-006 .. TASK-024`) leave `ioapic_active == false` and retain 8259A PIC routing untouched.

### 4.3 Local APIC Timer Calibration & Periodic `100 Hz` Configuration

1. Configure Local APIC Divide Configuration Register (`LAPIC_REG_TMRDIV = 0x03E0`) = `0x03` (divide by 16).
2. Gate **PIT Channel 2** via Port `0x61`: disable speaker (`clear bit 1`), enable gate (`set bit 0`), program PIT Ch 2 mode 0 one-shot (`0xB0` to port `0x43`) with count `11932` (`1193182 Hz / 100 = 10 ms`, low `0x9C`, high `0x2E` to port `0x42`).
3. Set LAPIC Initial Count (`0x0380`) to `0xFFFF_FFFF` (`LAPIC_REG_LVT_TIMER = 0x0320` masked one-shot during measurement), trigger PIT Ch 2 gate edge (`0x61`), poll `0x61 bit 5 == 1` (`10 ms` elapsed), and read `elapsed_ticks = 0xFFFF_FFFF - lapicRead(0x0390)`.
4. `computeLapicInitialCount(elapsed_10ms, target_hz)` converts the `10 ms` count into `target_hz = 100 Hz` initial count with safety floor/ceiling clamps (`10_000 .. 50_000_000`, falling back cleanly if QEMU virtualization pauses mid-calibration).
5. Arm periodic mode: write `LVT Timer (0x0320) = 0x0002_0000 | 48` (Periodic, unmasked, Vector `48`), write calibrated initial count to `0x0380`, and mark `lapic_timer_active = true`.

---

## 5. Preemptive Scheduling (`TrapFrame` vs `SyscallFrame`)

### 5.1 Hardware Register Safety: Why `iretq` (NOT `sysretq`) Resumes Preempted Tasks

`sysretq` hardware semantics overwrite `%rcx` with `RIP` and `%r11` with `RFLAGS`. For voluntary `SYSCALL` entries, `%rcx` and `%r11` are already defined as clobbered by the System V AMD64 Syscall ABI. For an asynchronous hardware timer interrupt (`Vector 48`) firing mid-computation inside a Ring 3 loop or library routine, **clobbering `%rcx` or `%r11` silently corrupts user computations**!

Therefore Tinux supports **dual resume frames** per `Task`:

```text
                       Task Context Switch: switchToTask(next_idx)
                                         |
            +----------------------------+----------------------------+
            |                                                         |
  next.saved_trap_frame != null                           next.saved_trap_frame == null
  (Task was preempted by Timer Vector 48)                 (Task blocked / yielded in SYSCALL)
            |                                                         |
            v                                                         v
  signal.deliverPendingSignalsToTrap(tf)                  next_f = signal.deliverPendingSignals(sf)
            |                                                         |
            v                                                         v
  resumeTrapFrame(tf)  [isr.S]                            resumeSyscallFrame(next_f)  [syscall_entry.S]
   -> cli; test cs,3; swapgs; pop r15..rax;                -> cli; swapgs; pop r15..rax; pop r11,rcx,rsp;
   -> add $16, rsp; iretq (ALL 15 GPRs intact!)            -> sysretq
```

### 5.2 Exact Vector `48` Handler Sequence (`timer.onLapicTick`)

1. Atomically increment global `ticks`, poll UART RX (`tty.pollSerialRx()` if active) and `virtio_net.pollRx()`, fire `task.checkAlarmTimers(now)` and `task.wakeSleepingTasks(now)`, update `cpu.preempt_ticks += 1`, decrement `cpu.quantum_remaining`.
2. **CRITICAL EOI-BEFORE-SWITCH RULE:** Call `apic.sendEoi()` **before** attempting any task switch! If preemption switches directly via `resumeTrapFrame`/`resumeSyscallFrame` without returning through `idt.isrDispatch`, an unacknowledged Local APIC In-Service Register (ISR) bit 48 would block all equal-or-lower-priority interrupts permanently!
3. **Ring 0 Safety Invariant:** If `(frame.cs & 3) == 0` (the timer interrupted Ring 0 kernel execution), set `cpu.need_resched = 1` when quantum hits `0` and simply return via `iretq` without preempting mid-kernel lock/stack.
4. **Ring 3 Preemption:** If `(frame.cs & 3) == 3` and quantum hits `0`:
   * Reset `cpu.quantum_remaining = PREEMPT_QUANTUM_TICKS` (`2` ticks = `20 ms`).
   * Call `task.reapDeadThreads()`.
   * If `task.scheduleNextReady()` finds another `.READY` task (`next_idx != current_task_idx`):
     * Call `task.preemptCurrentTask(frame)` which sets `cur.saved_trap_frame = frame`, sets `cur.state = .READY`, switches to `next_idx`, and calls `task.switchToTask(next_idx)` (`noreturn`).
     * Wait: because `cur` returns to `.READY` while keeping its Ring 3 `TrapFrame` sitting on `cur`'s own `64 KiB` kernel stack (`cur.saved_trap_frame`), when another task later picks `cur` again, `activateTask(cur_idx)` sets `RSP0` to `cur.kernel_stack_top`, updates `CR3` and `FS_BASE`, and `resumeTrapFrame(tf)` jumps directly to `cur.saved_trap_frame` and `iretq`s cleanly back to exact user `%rip`/`%rsp`/`%rcx`/`%r11`!

### 5.3 Real `SYS_SCHED_YIELD` (`24`)

When a task calls `sched_yield` (`SYS_SCHED_YIELD = 24`), `sys_proc.zig` sets `frame.rax = 0`, saves `cur_task.saved_frame = frame`, marks `cur_task.state = .READY`, picks `next_idx = task.scheduleNextReady()`, and if `next_idx != current_task_idx`, calls `task.switchToTask(next_idx)` (which cleanly switches even to a timer-preempted `TrapFrame` peer!).

---

## 6. `TASK-026` Multi-Core SMP Scheduler, IPIs & Cross-CPU TLB Shootdown

`TASK-026` activates concurrent Ring 3 execution across all booted CPUs (`CPU 0` BSP + `CPU 1..N-1` APs) on top of the per-CPU GDT/TSS/GS and ticket spinlock foundations delivered in `TASK-025`.

### 6.1 Per-CPU Runqueues & Single-Lock Work Stealing (`src/proc/sched.zig`)

Each online CPU (`0 .. MAX_CPUS - 1`) owns a cache-aligned `CpuRunQueue`:

* **Fixed-Capacity Lockless-Readable Metadata:** `enqueued_count: std.atomic.Value(usize)` and `idle: std.atomic.Value(bool)` allow target selection (`selectTargetCpu`) and work-stealing candidate selection (`selectStealVictim`) to compare queue lengths lock-free before acquiring a single `.runqueue` (`LockRank = 60`) `IrqSpinLock`.
* **Circular FIFO `RunQueue` (`RUNQUEUE_CAP = 256`):** Pure host-testable struct providing `pushUnique(task_idx)`, `pop()`, `remove(task_idx)`, and `stealOldest()` (FIFO eviction from the head so cache-cold background tasks migrate before hot active waiters).
* **Zero AB-BA Lock Inversion:** A CPU NEVER acquires two `CpuRunQueue.lock` instances simultaneously. During work stealing or task migration:
  1. `selectStealVictim(my_cpu, &loads, online_mask)` selects at most one busiest peer with `load >= 2` (or `load > my_load` when `my_cpu` is idle).
  2. CPU locks ONLY `victim.lock`, pops one eligible `task_idx` (whose `(cpu_affinity_mask & (@as(u64, 1) << @intCast(my_cpu))) != 0` and whose `on_cpu.load(.acquire) == -1`), and immediately drops `victim.lock`.
* **Load Placement (`selectTargetCpu`):** Filters online CPUs against `task.cpu_affinity_mask`:
  1. Prefer an eligible idle CPU (preferring `preferred_cpu` / `last_cpu` first if idle to preserve L1/L2 + TLB warmth).
  2. Otherwise pick the eligible CPU with minimum `enqueued_count`.

### 6.2 Stack Ownership (`Task.on_cpu`) & Scheduler Stack Trampoline (`switchToSchedStack`)

In multi-core SMP, switching away from a yielding, blocking, or exiting task directly on its own `64 KiB` kernel stack creates a fatal race: as soon as CPU `A` places `cur_idx` onto a runqueue or sets `ZOMBIE`/`DEAD_THREAD`, CPU `B` could dequeue `cur_idx` and overwrite the very kernel stack frames that CPU `A` is still executing on!

To eliminate kernel stack use-after-free and double-execution completely:

* **Atomic CPU Ownership Field (`Task.on_cpu: std.atomic.Value(i32)`):**
  * `-1`: `Task` is off-CPU; neither its `saved_frame` / `saved_trap_frame` nor its kernel stack is in use by any CPU.
  * `0 .. 7`: `Task` currently owns that logical CPU's execution context (kernel stack + live registers).
* **Dedicated Scheduler Trampoline Stack (`CpuLocal.sched_stack_top`, 16 KiB per CPU):**
  * Every CPU (`0..MAX_CPUS-1`) allocates a private 16 KiB scheduler trampoline stack in `sched.zig`, bound to `CpuLocal.sched_stack_top` (`ap_stacks` or static `cpu_sched_stacks`).
  * Exported assembly routine `switchToSchedStack(sched_rsp: usize, entry: *const fn (usize) callconv(.c) noreturn, arg: usize) callconv(.c) noreturn` (in `src/arch/x86_64/isr.S`): executes `cli; movq %rdi, %rsp; xorq %rbp, %rbp; movq %rdx, %rdi; call *%rsi`.
* **`IDLE_TASK_IDX` Sentinel (`std.math.maxInt(usize)`):**
  * When a CPU has no runnable task (`dequeueOrSteal` returns `null`), `percpu.setCurrentTaskIndex(IDLE_TASK_IDX)` marks the CPU idle, switches `CR3` back to `vmm.getKernelPml4Phys()` (so no destroyed user `CR3` remains loaded on an idle CPU during `vma.release` / `pmm.decRef`), sets `cpu_rq[cpu].idle = true`, enables interrupts with `sti; hlt; cli` in `idleLoop(cpu_id)`, and responds immediately to timer ticks or `Vector 49` Reschedule IPIs.
  * **Guard Invariant:** `timer.onLapicTick` and `idt.isrDispatch` MUST tolerate `percpu.currentTaskIndex() == IDLE_TASK_IDX` (if a CPU is interrupted while idle, treat `(cs & 3) == 0`, skip `currentTask()` lookup cleanly, ack EOI, and try dispatching newly runnable tasks via scheduler exit or idle loop wakeup).
* **Clean Handoff Sequence (Blocking / Yield / Preempt / Exit):**
  1. Caller saves `cur.saved_frame` (or `cur.saved_trap_frame`) under `cli` (`IF=0`), updates `cur.state` (`READY`, `WAITING_*`, `ZOMBIE`, or `DEAD_THREAD`), and calls `switchToSchedStack(cpu.sched_stack_top, &schedContinue, cur_idx)`.
  2. Now safely executing off `cur`'s stack on `cpu_sched_stacks[cpu_id]`:
     * If leaving a `.READY` task (`preempt` or `yield`), release `cur.on_cpu.store(-1, .release)` and enqueue `cur_idx` onto `selectTargetCpu(...)` (sending Reschedule IPI if pushed to another CPU).
     * If leaving a `.WAITING_*` / `.ZOMBIE` / `.DEAD_THREAD` task (or deferred `as_idx` release), release `cur.on_cpu.store(-1, .release)` and release any deferred `as_idx` after `CR3` is safely switched away.
  3. On wake (`wakeTask` / `enqueueTask`), any core waiting to enqueue a woken task first transitions state -> `.READY`, then spins cleanly with NO locks held until `target.on_cpu.load(.acquire) == -1` (a bounded ~10-instruction window while the departing CPU reaches `switchToSchedStack`), guaranteeing ZERO concurrent dual-core execution of the same `Task`.

### 6.3 AP1 Boot Barrier & Multi-Core Clock Ownership (`apic.zig`, `timer.zig`)

1. **Startup Barrier (`smp_go`):** During early boot in `main.zig`, AP1 finishes `gdt.initForCpu`, `percpu.initAp`, `idt.loadIdtOnAp`, and `syscall_arch.initForCpu`, reports ready via `MAILBOX_READY`, and spins waiting on `@atomicLoad(bool, &smp_go, .acquire)` while BSP completes single-threaded `vfs`, `virtio`, `tty`, `initramfs`, `procfs`, and `initPid1` initialization.
2. **Release into Scheduler:** Strictly in `TASK-026`+ (or immediately before BSP enters PID 1 userland), BSP publishes `lapic_initial_count`, sets `@atomicStore(bool, &smp_go, true, .release)`, and triggers `enable` on AP1. AP1 arms its own Local APIC periodic timer on Vector `48` (`apic.startApLapicTimer()`) using BSP's calibrated `lapic_initial_count`, and switches onto `cpu_sched_stacks[1]` into `sched.apIdleLoop()`. (`TASK-020..TASK-025` keep AP1 halted in `hlt` to preserve exact legacy/single-core determinism.)
3. **BSP-Only Global Timekeeping:** Inside `timer.onLapicTick(frame)`:
   * **ONLY `percpu.currentCpuId() == 0` (BSP)** increments global `ticks`, polls UART RX (`tty.pollSerialRx`) / `virtio_net.pollRx`, and drives `task.checkAlarmTimers` / `task.wakeSleepingTasks`.
   * **ALL online CPUs** increment local `cpu.preempt_ticks += 1`, decrement local `cpu.quantum_remaining`, call `apic.sendEoi()` **before** switching, and run per-CPU preemption/stealing when `(frame.cs & 3) == 3`.

### 6.4 Inter-Processor Interrupts (`Vector 49` Reschedule & `Vector 50` TLB Shootdown)

* **LAPIC ICR Delivery (`apic.zig`):**
  * `encodeIcrLow(vector: u8, shorthand: DeliveryShorthand) u32` encodes Delivery Mode Fixed (`000`), Level Assert (`1 << 14`), Trigger Edge (`0`), and Destination Shorthand (`00` target APIC ID, `11` All Excluding Self).
  * `sendIpi(dest_apic_id: u32, vector: u8)` and `sendIpiAllExcludingSelf(vector: u8)` wait for Delivery Status bit `12 == 0` (`waitIcrIdle`), write `ICR_HIGH` (when shorthand == 0), then `ICR_LOW`.
* **Vector `49` -- SMP Reschedule IPI:**
  * Sent when a remote CPU needs to wake from `hlt` idle (new task pushed to its `CpuRunQueue`) or preempt a running task whose `cpu_affinity_mask` no longer includes that CPU.
  * Handler in `idt.zig`: sends `apic.sendEoi()` FIRST. If `currentTaskIndex() == IDLE_TASK_IDX`, returns via `iretq` (waking idle `hlt` immediately to pick up the queued task); if `(frame.cs & 3) == 3` and either `(cur.cpu_affinity_mask & my_bit) == 0` or another higher-need condition applies, preempts onto `sched.onReschedIpi(frame)`.
* **Vector `50` -- Deadlock-Free Cross-CPU TLB Shootdown (`src/mm/tlb.zig`):**
  * **Flush Threshold:** `MAX_INVLPG_PAGES = 16`. `shouldFullFlush(start_vaddr, end_vaddr)` selects per-page `invlpg` when page count `<= 16`, or full `CR3` reload (`loadCr3(readCr3())`) for larger ranges.
  * **Shared Shootdown Request State:** Global cache-aligned `TlbShootdownRequest` protected by `shootdown_lock: TicketSpinLock`:
    * `target_pml4: usize`
    * `start_vaddr: usize`
    * `end_vaddr: usize`
    * `pending_mask: std.atomic.Value(u64)` (bit per online CPU excluding initiator)
  * **Deadlock-Free Acquisition Protocol:** If two CPUs enter `tlb.shootdownRange` concurrently (for example two CoW `#PF` faults with `IF=0` on CPU 0 and CPU 1), acquiring `shootdown_lock` MUST NEVER spin blindly while blocking incoming Vector `50`! Instead:
    ```zig
    while (!shootdown_lock.tryAcquire()) {
        servicePendingForCurrentCpu();
        std.atomic.spinLoopHint();
    }
    ```
    And while waiting for `pending_mask.load(.acquire) != 0` after sending `Vector 50` IPIs to all other online CPUs, the initiator also spins until all bits clear! Because every waiter unable to grab `shootdown_lock` actively services any pending shootdown targeted at its own bit inside `servicePendingForCurrentCpu()` (idempotently clearing its `pending_mask` bit before Vector 50 arrives), two simultaneous `#PF` shootdowns NEVER deadlock!
  * **Handler (`tlb.onShootdownIpi`):** Checks if `pending_mask` has current CPU's bit set, reloads/invalidates if `readCr3() == target_pml4` (when `target_pml4 != 0`), clears current CPU bit atomically (`fetchAnd(~my_bit, .release)`), and calls `apic.sendEoi()`.
  * **Ordering Invariant (Zero-Lock Shootdown Before Frame Free):** Callers (`handleMunmap`, `handleMprotect`, `handleMmap` `MAP_FIXED`, `sysBrk` shrink, and `fault.breakCowPage`) MUST release all `IrqSpinLock`s BEFORE calling `tlb.shootdownRange(...)`, and MUST invoke `tlb.shootdownRange(...)` **strictly BEFORE** calling `pmm.decRef(old_phys)` so no peer CPU holds a stale writable TLB entry pointing to a reallocated physical page!

### 6.5 Real Linux Affinity & CPU Syscalls (`sys_proc.zig`)

* `SYS_SCHED_SETAFFINITY (203)`: Validates `pid` (`0` = caller, else `getTaskByPid(pid)` -> `-ESRCH`), validates `cpusetsize >= 8`, reads `mask: u64` via `uaccess.readStruct` (`-EFAULT`), intersects with `online_cpu_mask` -> if intersection is `0` returns `-EINVAL`, stores `target.cpu_affinity_mask = masked`. If `target == current` and current CPU is excluded from `masked`, sets `cpu.need_resched = 1` / migrates cleanly at syscall exit so `sched_getcpu()` immediately reflects the new core! If `target` is running on another excluded CPU, sends Vector `49` to that CPU.
* `SYS_SCHED_GETAFFINITY (204)`: Supports `pid == 0` or existing PID (`-ESRCH`), writes `target.cpu_affinity_mask & online_cpu_mask` (zero-padding remaining `cpusetsize - 8` bytes).
* `SYS_GETCPU (309)`: Returns `percpu.currentCpuId()` (logical SMP CPU `0` or `1`) and NUMA node `0`.

---

## 7. Host Unit Test Strategy (`src/host_tests.zig`)

Architecture-independent Stage B primitives MUST run natively on the host via `zig build test`:

1. **`CpuLocal` Layout Parity:** Verify `@alignOf(CpuLocal) == 64` and exact offsets `self_ptr == 0`, `kernel_rsp == 8`, `user_rsp == 16`, `current_task_idx == 32`.
2. **`TicketSpinLock` FIFO & Multi-Thread Contention:** Spawn `4` host `std.Thread` workers incrementing a shared counter `10_000` times each under a `TicketSpinLock` (`40_000` exact total, zero lost increments) plus FIFO ticket monotonicity checks.
3. **`LockOrderTracker` Validation:** Assert valid strictly ascending push/pop sequences (`.task_table -> .mm -> .vfs -> .inode -> .ipc_or_sock -> .runqueue -> .kheap -> .pmm -> .console`) succeed, while rank inversions (`.pmm -> .kheap`, `.kheap -> .runqueue`, `.pmm -> .mm`) return `error.LockOrderViolation` in host test mode.
4. **IOAPIC & LAPIC Timer / ICR Math:** Assert `encodeIoapicRedir(36, 0, false, false, false)` and `computeLapicInitialCount` conversions, plus `apic.encodeIcrLow` bit fields (`vector`, `Assert` bit 14, destination shorthand bits `18..19`).
5. **SMP `RunQueue`, Placement & Work-Stealing Policy (`sched.zig`):** Verify `RunQueue` FIFO `pushUnique` deduplication, `pop`, `remove`, and `stealOldest`; verify `selectTargetCpu` idle-first selection, affinity filtering, and least-loaded tie-breaking; and verify `selectStealVictim` picks busiest eligible donor while ignoring empty/under-threshold queues.
6. **TLB Shootdown Range Math (`tlb.zig`):** Assert `tlb.shouldFullFlush(addr, addr + 4096 * 16) == false` (`invlpg` path) and `tlb.shouldFullFlush(addr, addr + 4096 * 17) == true` (full `CR3` reload path).
