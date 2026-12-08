# Specification: TASK-041 -- Calibrated Nanosecond Clocks, /dev/ptp0 PHC, Futex Timeouts & Musl/Tokio Runtime Scaling

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/OTGX_PHY_NETDEV.md` Section 2 and draft `SPEC_TASK_041.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit HAL boundary compliance (`scripts/check_hal_boundary.py`), CPUID `0x15`/`0x16` + PIT ch2 TSC calibration, CMOS RTC UTC + `+37s` `CLOCK_TAI`, `/dev/ptp0` `PTP_CLOCK_GETCAPS`/`PTP_SYS_OFFSET`, `FUTEX_WAIT_BITSET` (`FUTEX_CLOCK_REALTIME`), and heap-backed VFS/VMA/epoll/brk/ELF scaling limits without `.bss` bloat.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 `zig build test`, and Tier 2 QEMU `TASK-041` + cumulative regressions.

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms (`callconv(.c)`, `std.debug.FullPanic`, `std.ArrayListUnmanaged`, typed inline asm clobbers `.{ .memory = true }`), pure 7-bit ASCII, LF line endings, Framekernel `uaccess` TCB boundaries, and HAL boundary rules (`scripts/check_hal_boundary.py`). Never copy code from external repositories.

---

## 1. Zig Idiom Cheat Sheet (Zig 0.17.1)

* Pointer/Int casts: `@intFromPtr(ptr)`, `@as(*T, @ptrFromInt(addr))`, `@as(Dest, @bitCast(val))`, `@intFromEnum(e)`, `@as(E, @enumFromInt(i))`.
* ABI structs: `extern struct` with `comptime` `@sizeOf` / `@offsetOf` assertions.
* Raw x86_64 `RDTSC`, `CPUID`, and `inb`/`outb` MUST reside in `src/arch/x86_64/io.zig` / `src/arch/hal.zig`, never directly inside Layer 2/3 or `sys_*.zig`.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-041`
* **Title:** Calibrated RDTSC/CMOS Nanosecond `CLOCK_TAI`, `/dev/ptp0` PHC, Futex Timeouts/Bitsets & Tokio/Musl Scaling
* **Subsystem:** `drivers/clock`, `proc/futex`, `mm`, `fs`, `personality/linux`
* **Target Files to Create/Modify:**
  * `src/drivers/clock.zig` (Create: calibrated RDTSC/CMOS clock, `nowMonotonicNs`, `nowRealtimeNs`, `nowTaiNs`, `nowPhcNs`, `realtimeToTaiOffsetNs`, `/dev/ptp0` `FileOps`)
  * `src/drivers/timer.zig` (Modify: check futex deadline expirations and wake timed-out tasks)
  * `src/personality/linux/sys_time.zig` (Modify: per-clockid `clock_gettime`, `clock_getres`, `gettimeofday`, `clock_nanosleep` with `TIMER_ABSTIME`, `rmtp`, and `< 10 ms` fine wait)
  * `src/proc/futex.zig` (Modify: `MAX_FUTEX_WAITERS = 128`, deadline ns, `FUTEX_WAIT` relative timeout, `FUTEX_WAIT_BITSET` absolute timeout + `FUTEX_CLOCK_REALTIME`, `FUTEX_WAKE_BITSET` mask matching)
  * `src/proc/task.zig` (Modify: per-task `comm: [16]u8`, futex timeout status `-ETIMEDOUT` delivery)
  * `src/mm/vma.zig` (Modify: `MAX_VMAS = 512`, heap-backed where appropriate to avoid `.bss` bloat)
  * `src/personality/linux/sys_mm.zig` (Modify: `MAX_BRK_GROWTH = 128 * 1024 * 1024`)
  * `src/fs/vfs.zig` (Modify: `MAX_OPEN_FILES = 128`, `MAX_FILE_SIZE = 64 * 1024 * 1024`, register `/dev/ptp0`)
  * `src/fs/epoll.zig` (Modify: `MAX_EPOLL_INSTANCES = 64`, `MAX_EPOLL_ITEMS = 256` heap-backed)
  * `src/personality/linux/sys_ipc.zig` (Modify: `sys_futex` timeout/bitset argument decoding)
  * `src/personality/linux/sys_proc.zig` (Modify: `prctl(PR_SET_NAME=15, PR_GET_NAME=16)`, `prlimit64` reporting `RLIMIT_NOFILE = 128` / `RLIMIT_MEMLOCK = 64 MiB`)
  * `src/proc/elf.zig` (Modify: verify and stream large 25-35 MiB static musl ELFs without small buffer caps)
  * `src/main.zig` (Modify: call `clock.init()`, add `TaskId.TASK_041`)
  * `src/host_tests.zig` (Modify: clock math, PTP ABI layout, futex bitset/deadline tests)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Created: Section 2 Nanosecond Clocks, `/dev/ptp0` PHC & Tokio/Musl Runtime Scaling)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Referenced: Framekernel TCB & HAL boundary rules)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures SDM Vol. 2A (`CPUID` Leaves `0x15` and `0x16`) and Vol. 3 (`RDTSC`, 8254 PIT, MC146818 CMOS RTC `0x70`/`0x71`)
  * POSIX.1-2024 (`clock_gettime`, `clock_getres`, `clock_nanosleep`, `gettimeofday`, `prlimit`)
  * Linux x86_64 UAPI (`CLOCK_REALTIME=0`, `CLOCK_MONOTONIC=1`, `CLOCK_REALTIME_COARSE=5`, `CLOCK_MONOTONIC_COARSE=6`, `CLOCK_BOOTTIME=7`, `CLOCK_TAI=11`, `futex(2)`, `ptp_clock(4)`, `prctl(2)`)
  * IEEE Std 1588-2019 (Precision Time Protocol TAI/UTC `+37s` epoch relationship)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, musl, or any external OS repository.

---

## 3. Linux ABI & Data Structure Contracts

### 3.1 `src/drivers/clock.zig` Public API

```zig
pub fn init() void
pub fn nowMonotonicNs() u64
pub fn nowRealtimeNs() u64
pub fn nowTaiNs() u64
pub fn nowPhcNs() u64
pub fn realtimeToTaiOffsetNs() i64
```

### 3.2 `/dev/ptp0` Ioctl Contracts

* `PTP_CLOCK_GETCAPS = 0x80503d01`: writes 80-byte `PtpClockCaps` (`@sizeOf == 80`, `max_adj = 500_000_000`, `cross_timestamping = 1`) via `uaccess.writeStruct`.
* `PTP_SYS_OFFSET = 0x43403d05`: reads `n_samples` (capped at `25`), fills interleaved `[realtime_ns, phc_ns, ..., realtime_ns]` `PtpClockTime` pairs (`16B` per sample, `tv_sec: i64`, `tv_nsec: u32`, `reserved: u32`).

### 3.3 `futex` Constants & Deadline Semantics

* `FUTEX_WAIT = 0`, `FUTEX_WAKE = 1`, `FUTEX_WAIT_BITSET = 9`, `FUTEX_WAKE_BITSET = 10`, `FUTEX_PRIVATE_FLAG = 0x80`, `FUTEX_CLOCK_REALTIME = 0x100`.
* `FUTEX_WAIT` interprets `timeout` (`r10`) as relative; `FUTEX_WAIT_BITSET` interprets `timeout` as absolute (`nowRealtimeNs()` if `FUTEX_CLOCK_REALTIME`, else `nowMonotonicNs()`).
* Expired deadlines wake the waiting task with return value `-ETIMEDOUT (-110)` and clean up its `FutexWaiter` slot.

### 3.4 Scaling Constants

| Module | Constant | Phase 2 Value | Phase 3 (`TASK-041`) Value |
| :--- | :--- | :---: | :---: |
| `src/fs/vfs.zig` | `MAX_OPEN_FILES` | `64` | `128` |
| `src/fs/vfs.zig` | `MAX_FILE_SIZE` | `16 MiB` | `64 MiB` (`64 * 1024 * 1024`) |
| `src/mm/vma.zig` | `MAX_VMAS` | `128` | `512` (heap-backed `AddressSpace` allocation) |
| `src/personality/linux/sys_mm.zig` | `MAX_BRK_GROWTH` | `16 MiB` | `128 MiB` (`128 * 1024 * 1024`) |
| `src/fs/epoll.zig` | `MAX_EPOLL_INSTANCES` / `ITEMS` | `32` / `64` | `64` / `256` (heap-backed) |
| `src/proc/futex.zig` | `MAX_FUTEX_WAITERS` | `64` | `128` |

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_hal_boundary.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build
zig build test --summary all
bash scripts/verify_qemu.sh TASK-041 60
```

* `zig build` and `zig build test` pass with zero errors and zero allocator leaks.
* QEMU `TASK-041` verifies monotonic/realtime/`CLOCK_TAI` (+37s delta) nanosecond progression, sub-10ms `clock_nanosleep`, `/dev/ptp0` `PTP_CLOCK_GETCAPS` + `PTP_SYS_OFFSET`, `FUTEX_WAIT_BITSET` timeout returning `-ETIMEDOUT`, `prctl(PR_SET_NAME/PR_GET_NAME)`, `prlimit64`, and `[TINUX_TEST] PASS: TASK-041`.
