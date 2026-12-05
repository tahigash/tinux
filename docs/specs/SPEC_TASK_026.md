# Tinux Implementation Specification: TASK-026

> **Stage:** Phase 2 Stage B -- True SMP Multi-Core Scheduling & Cross-CPU IPIs (`TASK-026`)
> **Status:** `[READY]` (Design-Doc-First & Originality Gate Satisfied)
> **Predecessor:** `TASK-025` (Per-CPU `GS_BASE`/`swapgs`, FIFO `TicketSpinLock`, IOAPIC GSI 4, `100 Hz` LAPIC Preemption)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify module paths specified in Section 4.
2. **Strict Zig Version Idioms:**
   Target **Zig `0.17.1`** cleanly. Never use deprecated 0.13-era built-ins (`callconv(.C)`, `@ptrToInt`, `@intToPtr`, `::: "memory"`, `std.ArrayList`). Follow Section 1's cheat sheet exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware or ABI struct (`CpuLocal`, `SyscallFrame`, `TrapFrame`) MUST verify `@sizeOf` / `@offsetOf` at `comptime`.
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or QEMU verification fails **3 consecutive times**, stop immediately, generate `ESCALATION_REPORT.md` following Section 7, and halt for review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Design requirements live in [SMP_SCHEDULER.md](../architecture/SMP_SCHEDULER.md) and [INTERRUPT_MAP.md](../architecture/INTERRUPT_MAP.md).
   * Implement 100% from scratch in original Zig `0.17.1` and x86_64 assembly from normative public specifications only.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig `0.17.1`)

| Operation | Prohibited (Deprecated) | Required (Modern Zig `0.17.1`) |
| :--- | :--- | :--- |
| Pointer <-> Int | `@ptrToInt` / `@intToPtr` | `@intFromPtr` / `@as(*T, @ptrFromInt(addr))` |
| Bit Cast | `@bitCast(T, val)` | `@as(T, @bitCast(val))` |
| Enum Cast | `@enumToInt` / `@intToEnum` | `@intFromEnum` / `@as(E, @enumFromInt(i))` |
| C ABI Struct | `struct { ... }` | `extern struct { ... }` / `packed struct(u64) { ... }` |
| Calling Conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Atomic Ordering / Ops | `std.atomic.Atomic(T)` | `std.atomic.Value(T)` (`load`/`store`/`fetchAdd`/`fetchAnd`/`cmpxchgStrong`) |
| Clobbers | `::: "memory"` | `::: .{ .memory = true }` |
| Array Repetition | `[_]T{v} ** N` | `@splat(v)` |
| Containers | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` |
| Branch Hints | `@setCold(true)` | `@branchHint(.cold)` / `.likely` |
| Overflow-Safe Casts | Implicit narrowing inside mul | Cast `@min(...)` / slice lengths to `usize`/`u64` before multiply |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-026`
* **Title:** `Preemptive Multi-Core SMP Scheduler, IPI Reschedule, Cross-CPU TLB Shootdown & Real sched_setaffinity`
* **Subsystem:** `proc/sched`, `mm/tlb`, `arch/x86_64/apic`, `sync`, `personality/linux`
* **Target Files to Create/Modify:**
  * `src/proc/sched.zig` (Create: cache-aligned per-CPU `RunQueue` arrays, idle/load-balanced placement, single-lock work stealing, `IDLE_TASK_IDX` dispatch, scheduler trampoline entry `schedContinue` & `apIdleLoop`)
  * `src/mm/tlb.zig` (Create: deadlock-free cross-CPU TLB shootdown coordinator `shootdownRange`, `servicePendingForCurrentCpu`, `onShootdownIpi`, host-testable `shouldFullFlush`)
  * `src/sync/spinlock.zig` (Modify: add `LockRank.kheap = 65` between `.runqueue = 60` and `.pmm = 70`)
  * `src/arch/x86_64/percpu.zig` (Modify: add `sched_stack_top`, `resched_ipi_count`, `tlb_shootdown_count`, `idle_ticks` within 128-byte `CpuLocal`)
  * `src/arch/x86_64/isr.S` (Modify: export `switchToSchedStack`)
  * `src/arch/x86_64/idt.zig` (Modify: dispatch Vector `49` -> APIC EOI + `sched.onReschedIpi` / idle wakeup, Vector `50` -> `tlb.onShootdownIpi`, and guard `IDLE_TASK_IDX`)
  * `src/arch/x86_64/apic.zig` (Modify: `DeliveryShorthand`, `encodeIcrLow`, `sendIpi`, `sendIpiAllExcludingSelf`, `releaseAps`, `startApLapicTimer`, `apMain` SMP barrier & idle entry)
  * `src/drivers/timer.zig` (Modify: restrict global `ticks`/UART/Net/alarms/sleepers to `cpu_id == 0`; support per-CPU `IDLE_TASK_IDX` & per-CPU Ring 3 preemption/stealing on Vector `48`)
  * `src/drivers/tty.zig` (Modify: protect `rx_buf`/`termios`/`fg_pgid` state under `tty_lock` `.console = 80`)
  * `src/mm/heap.zig` (Modify: update `heap_lock` rank from `.mm` to `.kheap = 65`)
  * `src/mm/vma.zig` (Modify: protect `spaces` & `AddressSpace` operations under `vma_lock` `.mm = 20`)
  * `src/mm/fault.zig` (Modify: synchronize `resolveUserPageInSpace` + perform zero-lock `tlb.shootdownRange` before `pmm.decRef` on CoW copy-break)
  * `src/fs/vfs.zig` (Modify: add `vfs_lock` `.vfs = 30` protecting `VfsTable` and `MountTable`)
  * `src/fs/pipe.zig` (Modify: add `pipe_lock` `.ipc_or_sock = 50` cleanly outside task wakes)
  * `src/proc/futex.zig` (Modify: add `futex_lock` `.ipc_or_sock = 50` and race-free waiter list eliminating `FUTEX_WAIT`/`FUTEX_WAKE` lost wakeups)
  * `src/proc/task.zig` (Modify: add `on_cpu: std.atomic.Value(i32)`, `cpu_affinity_mask: u64`, `last_cpu: u32`; integrate `sched` runqueues, `switchToSchedStack` off-stack handoff, affinity-respecting migration & wait lock)
  * `src/proc/signal.zig` (Modify: wake target task via `task.wakeTaskByIndex` so cross-CPU runqueue + Vector `49` wakeup fires safely)
  * `src/syscall/profiler.zig` (Modify: make `recordSample` counters atomic / SMP-safe)
  * `src/personality/linux/mod.zig` (Modify: `.block_task` and `.finalize` migration via `sched` & `on_cpu` handoff)
  * `src/personality/linux/sys_proc.zig` (Modify: real `SYS_SCHED_SETAFFINITY (203)`, `SYS_SCHED_GETAFFINITY (204)` with target PID & self-migration, `SYS_GETCPU (309)`, wait4 wakeup race guard)
  * `src/personality/linux/sys_mm.zig` (Modify: serialize `AddressSpace` mutations safely, drop lock BEFORE `tlb.shootdownRange` and BEFORE `pmm.decRef` in `handleMmap` `MAP_FIXED`, `handleMprotect`, `handleMunmap`, and `sysBrk` shrink)
  * `src/personality/linux/sys_ipc.zig` (Modify: race-free `FUTEX_WAIT`/`FUTEX_WAKE` integration and safe `sched.blockAndSwitch` transition)
  * `src/personality/linux/sys_time.zig` (Modify: `sched.blockAndSwitch` transition in `handleNanosleep`)
  * `src/main.zig` (Modify: add `TASK_026`, `std.testing.refAllDecls` for `sched` & `tlb`, release AP1 into SMP scheduler cleanly for `TASK-026`+)
  * `src/host_tests.zig` (Modify: add SMP `RunQueue`, placement, work stealing, `encodeIcrLow`, `tlb.shouldFullFlush`, and `.kheap` lock rank tests)
  * `src/user/smp_sched_test.zig` (Create: Ring 3 4-suite multi-core SMP challenger)
  * `scripts/verify_qemu.sh` (Modify: build & execute `TASK-026` `/bin/smp_sched_test`)
* **Read-Only Reference Files:**
  * `src/arch/x86_64/syscall_entry.S`
  * `src/arch/x86_64/boot.S`
  * `src/mm/uaccess.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SMP_SCHEDULER.md` (Updated: adds `.kheap = 65` lock rank, per-CPU `RunQueue` + single-lock work stealing, `CpuLocal` SMP counters/stack, `Task.on_cpu` & `switchToSchedStack` off-stack handoff, `IDLE_TASK_IDX`, AP1 boot barrier + BSP-only global clock ownership, LAPIC `Vector 49`/`50` IPIs, deadlock-free `src/mm/tlb.zig` shootdown protocol, and real `sched_setaffinity` design)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: activates Vectors `48`, `49`, and `50` SMP dispatch, EOI-before-switch guarantees, and deadlock-free TLB shootdown acknowledgment)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Canonical Stage B architecture and lock hierarchy reference)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures Software Developer's Manual, Vol. 3A (Interrupt Command Register `ICR`, Inter-Processor Interrupts `IPI`, `INVLPG`, `CR3` TLB Invalidation, Local APIC Timer, `EOI`)
  * System V AMD64 Application Binary Interface Specification (Calling Conventions, 16-Byte Stack Alignment)
  * Linux x86_64 UAPI (`sched_setaffinity` / `sched_getaffinity` / `getcpu` ABI numbers and `-EINVAL`/`-EFAULT`/`-ESRCH` semantics)
  * POSIX.1-2024 (IEEE Std 1003.1) (`sched_yield`, multi-threaded shared memory & memory ordering visibility)
  * Zig `0.17.1` Language Reference (`std.atomic.Value`, `std.Thread`, `callconv(.c)`, `extern struct`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and x86_64 assembly based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, Asterinas, Ginux, Unikraft, Kerla, gVisor, Starnix, or any external OS repository.

---

## 3. Linux ABI, Hardware Registers & IPI Contract (Audited)

### 3.1 Linux System Calls (`x86_64`)

| Syscall | Number | `rdi` | `rsi` | `rdx` | Return (`rax`) | `TASK-026` Contract & Errors |
| :--- | :---: | :--- | :--- | :--- | :---: | :--- |
| `sys_sched_setaffinity` | `203` | `pid_t pid` | `usize cpusetsize` | `*const u64 mask` | `0` or `-errno` | `-EINVAL` if `cpusetsize < 8` or `(mask & online_mask) == 0`; `-ESRCH` if `pid != 0` unknown; `-EFAULT` on invalid user read. Updates `cpu_affinity_mask`; migrates immediately if running on disallowed CPU |
| `sys_sched_getaffinity` | `204` | `pid_t pid` | `usize cpusetsize` | `*u64 mask` | `8` (`sizeof(u64)`) or `-errno` | `-EINVAL` if `cpusetsize < 8`; `-ESRCH` if `pid != 0` unknown; `-EFAULT` on invalid user write. Writes `cpu_affinity_mask & online_mask` + zero-pads remaining bytes |
| `sys_getcpu` | `309` | `?*u32 cpu` | `?*u32 node` | `usize tcache` | `0` or `-EFAULT` | Writes `percpu.currentCpuId()` to `cpu` (if non-null) and `0` to `node` (if non-null) |

### 3.2 Local APIC ICR & SMP Interrupt Vectors

| Register / Vector | Address / Value | Function in `TASK-026` |
| :--- | :---: | :--- |
| `LAPIC_REG_ICR_LOW` | `0xFEE0_0300` (via HHDM) | Write Fixed Edge Assert ICR low word (bit 12 Delivery Status poll before/after write) |
| `LAPIC_REG_ICR_HIGH` | `0xFEE0_0310` (via HHDM) | Target physical APIC ID in bits `24..31` when shorthand == `no_shorthand` |
| Vector `48` (`0x30`) | `LAPIC_TIMER_VECTOR` | Periodic `100 Hz` tick on BSP and all online APs (`TASK-026`+). BSP-only global `ticks` |
| Vector `49` (`0x31`) | `LAPIC_RESCHED_VECTOR` | SMP Reschedule IPI (`apic.sendEoi()` first; wakes `IDLE_TASK_IDX` or migrates affinity-violating Ring 3 task) |
| Vector `50` (`0x32`) | `LAPIC_TLB_VECTOR` | Cross-CPU TLB Shootdown (`invlpg` or full `CR3` reload + atomic clear in `pending_mask` + `apic.sendEoi()`) |

---

## 4. Exact Data Structures, Assembly Contracts & Signatures

### 4.1 `src/sync/spinlock.zig` & `src/arch/x86_64/percpu.zig` Additions

```zig
// src/sync/spinlock.zig
pub const LockRank = enum(u8) {
    unordered = 0,
    task_table = 10,
    mm = 20,
    vfs = 30,
    inode = 40,
    ipc_or_sock = 50,
    runqueue = 60,
    kheap = 65,
    pmm = 70,
    console = 80,
};

// Added inside CpuLocal (fits cleanly in 128B struct without altering +0..+80 offsets):
//   sched_stack_top: usize = 0,
//   resched_ipi_count: u64 = 0,
//   tlb_shootdown_count: u64 = 0,
//   idle_ticks: u64 = 0,
```

### 4.2 `src/proc/sched.zig` & `src/proc/task.zig`

```zig
// src/proc/sched.zig
const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const percpu = @import("../arch/x86_64/percpu.zig");

pub const MAX_CPUS: usize = percpu.MAX_CPUS;
pub const RUNQUEUE_CAP: usize = 256;
pub const SCHED_STACK_SIZE: usize = 16384;
pub const IDLE_TASK_IDX: usize = std.math.maxInt(usize);

pub const RunQueue = struct {
    items: [RUNQUEUE_CAP]usize = @splat(0),
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    pub fn len(self: *const RunQueue) usize;
    pub fn contains(self: *const RunQueue, task_idx: usize) bool;
    pub fn pushUnique(self: *RunQueue, task_idx: usize) bool;
    pub fn pop(self: *RunQueue) ?usize;
    pub fn stealOldest(self: *RunQueue) ?usize;
    pub fn remove(self: *RunQueue, task_idx: usize) bool;
};

pub fn selectTargetCpu(
    affinity_mask: u64,
    preferred_cpu: usize,
    loads: *const [MAX_CPUS]usize,
    online_mask: u64,
    idle_mask: u64,
) usize;

pub fn selectStealVictim(
    my_cpu: usize,
    loads: *const [MAX_CPUS]usize,
    online_mask: u64,
) ?usize;

pub fn init(enable_smp: bool) void;
pub fn isSmpEnabled() bool;
pub fn onlineCpuMask() u64;
pub fn enqueueTask(task_idx: usize, preferred_cpu: usize) void;
pub fn blockAndSwitch(cur_idx: usize, deferred_as: ?usize) noreturn;
pub fn preemptAndSwitch(cur_idx: usize) noreturn;
pub fn exitAndSwitch(cur_idx: usize, deferred_as: ?usize) noreturn;
pub fn onReschedIpi(frame: *anyopaque) void;
pub fn apIdleLoop() noreturn;
```

```asm
/* src/arch/x86_64/isr.S */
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
```

```zig
// Additional fields on Task in src/proc/task.zig:
//   on_cpu: std.atomic.Value(i32) = .init(-1),
//   cpu_affinity_mask: u64 = 0xFFFF_FFFF_FFFF_FFFF,
//   last_cpu: u32 = 0,
pub fn wakeTaskByIndex(idx: usize) void;
```

### 4.3 `src/mm/tlb.zig` & `src/arch/x86_64/apic.zig`

```zig
// src/mm/tlb.zig
pub const MAX_INVLPG_PAGES: usize = 16;

pub fn shouldFullFlush(start_vaddr: usize, end_vaddr: usize) bool;
pub fn shootdownRange(target_pml4: usize, start_vaddr: usize, end_vaddr: usize) void;
pub fn servicePendingForCurrentCpu() void;
pub fn onShootdownIpi() void;

// src/arch/x86_64/apic.zig
pub const DeliveryShorthand = enum(u2) {
    no_shorthand = 0,
    self = 1,
    all_including_self = 2,
    all_excluding_self = 3,
};

pub fn encodeIcrLow(vector: u8, shorthand: DeliveryShorthand) u32;
pub fn sendIpi(dest_apic_id: u32, vector: u8) void;
pub fn sendIpiAllExcludingSelf(vector: u8) void;
pub fn startApLapicTimer() void;
pub fn releaseApsIntoScheduler(ap_entry_fn: *const fn () callconv(.c) noreturn) void;
```

---

## 5. Step-by-Step Implementation Logic & Invariants

1. **Step 1: Lock Rank Update & SMP Core Foundations (`spinlock.zig`, `percpu.zig`, `heap.zig`, `isr.S`, `apic.zig`)**
   - Add `LockRank.kheap = 65` to `spinlock.zig` and switch `heap_lock` in `heap.zig` from `.mm` to `.kheap` (preserving `.kheap 65 -> .pmm 70`).
   - Add `sched_stack_top`, `resched_ipi_count`, `tlb_shootdown_count`, and `idle_ticks` to `CpuLocal` without disturbing frozen offsets `+0..+80`.
   - Export `switchToSchedStack` in `src/arch/x86_64/isr.S`.
   - Add `DeliveryShorthand`, `encodeIcrLow`, `waitIcrIdle`, `sendIpi`, `sendIpiAllExcludingSelf`, `startApLapicTimer()`, and `releaseApsIntoScheduler` barrier in `apic.zig`.

2. **Step 2: Shared Subsystem Locking (`vma.zig`, `fault.zig`, `vfs.zig`, `pipe.zig`, `tty.zig`, `futex.zig`, `profiler.zig`)**
   - Wrap `VmaTable`/`AddressSpace` operations in `vma.zig` with `vma_lock` (`.mm = 20`) and synchronize `fault.resolveUserPageInSpace` and `sys_mm.zig` against concurrent `CLONE_VM` threads on two cores.
   - Wrap `VfsTable`/`MountTable` ops in `vfs.zig` with `vfs_lock` (`.vfs = 30`). Never invoke `uaccess` inside `vfs_lock`.
   - Wrap `pipes` in `pipe.zig` with `pipe_lock` (`.ipc_or_sock = 50`), issuing `wakePipeWaiters` outside the lock.
   - Wrap `tty.zig` RX/termios ops with `tty_lock` (`.console = 80`).
   - Implement `futex_lock` (`.ipc_or_sock = 50`) + fixed/dynamic waiter tracking in `futex.zig` so `FUTEX_WAIT` validates `*uaddr == val` via HHDM `physToKernelVirt` and inserts the waiter under `futex_lock` before dropping the lock and calling `sched.blockAndSwitch`, preventing any lost wakeup with concurrent `FUTEX_WAKE`.

3. **Step 3: Cross-CPU TLB Shootdown (`src/mm/tlb.zig`, `fault.zig`, `sys_mm.zig`, `idt.zig`)**
   - Implement `src/mm/tlb.zig` with `shouldFullFlush`, `shootdownRange`, `servicePendingForCurrentCpu`, and `onShootdownIpi`.
   - Wire IDT Vector `50` -> `tlb.onShootdownIpi()` in `idt.zig`.
   - Update `fault.breakCowPage`, `handleMunmap`, `handleMprotect`, `handleMmap(MAP_FIXED)`, and `sysBrk` shrink so all PTE changes complete, all `IrqSpinLock`s are released, `tlb.shootdownRange` runs synchronously across online peer CPUs, and `pmm.decRef(old_phys)` executes strictly AFTER `shootdownRange` returns.

4. **Step 4: Per-CPU SMP Scheduler, `on_cpu` Handoff & Per-Core Timer (`src/proc/sched.zig`, `task.zig`, `signal.zig`, `timer.zig`)**
   - Implement `src/proc/sched.zig` with cache-aligned per-CPU `CpuRunQueue`, pure `selectTargetCpu` / `selectStealVictim`, `cpu_sched_stacks`, `IDLE_TASK_IDX` idle loop, single-lock work stealing (`stealOneTask`), and `switchToSchedStack` transitions.
   - Add `on_cpu`, `cpu_affinity_mask`, and `last_cpu` to `Task` in `src/proc/task.zig`; route task wakeups, `forkCurrentTask`, `cloneCurrentTask`, `preemptCurrentTask`, `yieldCurrentTask`, `exitCurrentTask`, and `terminateCurrentTaskBySignal` through `sched` when `sched.isSmpEnabled()` (preserving single-core sequential behavior when `!sched.isSmpEnabled()` for `TASK-006..TASK-025`).
   - Protect `WAIT4` child check vs child exit with wait/task synchronization so concurrent child exit on CPU 1 never drops parent wakeup.
   - Update `timer.onLapicTick` so ONLY `cpu_id == 0` advances global `ticks`/polls/alarms/sleepers, while ALL online CPUs service local preemption and idle wakeup cleanly (tolerating `IDLE_TASK_IDX`).
   - Wire IDT Vector `49` -> `apic.sendEoi()` + `sched.onReschedIpi(frame)`.

5. **Step 5: Linux Affinity Syscalls & SMP Boot Release (`sys_proc.zig`, `mod.zig`, `sys_ipc.zig`, `sys_time.zig`, `main.zig`)**
   - Implement real `SYS_SCHED_SETAFFINITY (203)`, `SYS_SCHED_GETAFFINITY (204)`, and `SYS_GETCPU (309)` in `sys_proc.zig`.
   - Ensure `handleNanosleep`, `handlePause`, `handleFutex`, `handleExit`, `handleExitGroup`, `.block_task`, and `.finalize` in `src/personality/linux/` transition cleanly through `sched`.
   - Add `TaskId.TASK_026` to `src/main.zig`; initialize `sched.init(true)` when `CURRENT_TASK >= .TASK_026`, calibrate LAPIC timer, finish VFS/initramfs/initPid1 setup, and call `apic.releaseApsIntoScheduler(&sched.apIdleLoop)` before `enterUserMode`!

6. **Step 6: Host Unit Tests, Ring 3 Multi-Core Stress Verifier & Regression Suite**
   - Add `TASK-026` host unit tests in `src/host_tests.zig` (`RunQueue` FIFO/dedup/steal, `selectTargetCpu`, `selectStealVictim`, `encodeIcrLow`, `tlb.shouldFullFlush`, `.kheap = 65` lock rank checks).
   - Create `src/user/smp_sched_test.zig` and register `26)` in `scripts/verify_qemu.sh` (with `-smp 2` and safe serial stdin spacing).

### 5.1 Critical Pitfalls & Mandatory Invariants

1. **Zero Kernel Stack Race (`on_cpu` + `switchToSchedStack`):** Never push a `Task` onto any runqueue, steal it, or free its `64 KiB` kernel stack while `on_cpu != -1`, and always switch onto `cpu_sched_stacks[cpu_id]` (`cli`) BEFORE setting `on_cpu = -1` and enqueuing or reaping.
2. **Never Hold Any `IrqSpinLock` Across `tlb.shootdownRange`:** Holding `IF=0` while waiting on `pending_mask` deadlocks if two cores wait on locks held across IPIs. Drop `.mm` lock FIRST, call `tlb.shootdownRange`, and only THEN call `pmm.decRef`.
3. **Never Nest Two `CpuRunQueue` Locks:** Work stealing inspects lock-free `enqueued_count` hints, locks at most ONE victim `CpuRunQueue.lock`, steals one task with `on_cpu == -1` and matching affinity, and unlocks immediately.
4. **BSP-Only Global `ticks`:** Never let AP1 increment `timer.ticks` or `CLOCK_MONOTONIC` advances at 2x speed (200 Hz instead of 100 Hz), corrupting `nanosleep`/`uptime`/`TASK-025` timings!
5. **`IDLE_TASK_IDX` Safety:** Idle CPUs hold `vmm.getKernelPml4Phys()` in `CR3` and `current_task_idx = IDLE_TASK_IDX`. `isrDispatch`, `onLapicTick`, and `onShootdownIpi` MUST check `currentTaskIndex() != IDLE_TASK_IDX` before indexing `task_slots`.
6. **Backward Compatibility (`TASK-020..025`):** Only activate AP1 scheduling when `CURRENT_TASK >= .TASK_026` so all earlier milestones retain exact behavior.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
# Tier 0: Guardrails & spec readiness
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh

# Tier 1: Host unit tests (including RunQueue, placement, work-stealing, ICR & TLB math)
zig build test --summary all

# Tier 2: QEMU SMP stress verification & cumulative regressions
zig build -Dtask=TASK-026
./scripts/verify_qemu.sh TASK-026 25
./scripts/verify_qemu.sh TASK-026 25
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-026 25
./scripts/verify_qemu.sh TASK-025 20
./scripts/verify_qemu.sh TASK-024 20
./scripts/verify_qemu.sh TASK-023 15
./scripts/verify_qemu.sh TASK-022 15
./scripts/run_regression.sh --stage TASK-020 --timeout 25
./scripts/preflight_check.sh
```

### 6.2 Expected Output (Pass Criteria)

* `zig build test --summary all`: all host unit tests pass cleanly with zero leaks.
* `zig build -Dtask=TASK-026`: builds with zero errors and zero warnings.
* QEMU (`-smp 2`) serial log shows AP1 entering SMP idle scheduler and `smp_sched_test` passing all 4 suites with QEMU exit code `33`:
  ```text
  [TINUX_TEST] START: TASK-026
  [SMP_SCHED_TEST] PASS: sched_setaffinity CPU 0 <-> CPU 1 migration & getcpu verified
  [SMP_SCHED_TEST] PASS: Simultaneous dual-core parallel barrier & atomic contention verified
  [SMP_SCHED_TEST] PASS: Cross-CPU TLB shootdown (Vector 50) coherency verified
  [SMP_SCHED_TEST] PASS: Multi-core work-stealing load balance & concurrent fork/CoW verified
  [TINUX_SMP_SCHED] Multi-core per-CPU runqueues, IPI reschedule/TLB shootdown & sched_setaffinity verified!
  [TINUX_TEST] PASS: TASK-026
  ```
* Zero kernel panics, unexpected `#PF`/`#GP`/`#DF`, lock-order violations, use-after-free, or deadlocks across `TASK-026`, `TASK-022..025`, and all `25` checks in `run_regression.sh --stage TASK-020`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If `zig build`, `zig build test`, or QEMU verification fails 3 consecutive times, stop immediately and generate `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: TASK-026

## 1. Failure Summary
* **Failed Stage:** [Host Unit Test / Kernel Build / QEMU SMP Boot / Affinity Migration / Parallel Barrier / TLB Shootdown / Work Stealing]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 60 lines of QEMU serial log / CPU0+CPU1 RIP, RSP, CR3, on_cpu, pending_mask]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on on_cpu handoff, runqueue lock inversion, TLB shootdown IRQ blocking, AP1 CR3 switch, or IPI ICR delivery]
```
