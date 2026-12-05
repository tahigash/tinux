# Specification: TASK-036 -- `io_uring` Core Rings, Stack Unwinder & Per-CPU Syscall Profiler

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Author `docs/architecture/ASYNC_IO_OBSERVABILITY.md` and draft `SPEC_TASK_036.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit `LockRank.uring = 25` ordering, lock-free `epoll` polling (`uring.pollMask`), `MAP_SHARED` PMM refcount symmetry (`io_uring` + `munmap` + `close`), `IOSQE_IO_LINK` `-ECANCELED` propagation, stack unwinder bounds/translation safety, cache-line aligned per-CPU profiler isolation, and full regressions (`TASK-001`..`TASK-035`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU `TASK-036` runs, and cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, and ring `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md`, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, QEMU, liburing, gVisor, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated) | Required (Modern Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| Bit cast | `@bitCast(DestType, val)` | `@as(DestType, @bitCast(val))` |
| Alignment cast | `@alignCast(4096, ptr)` | `@as(*align(N) T, @alignCast(ptr))` |
| Enum to integer | `@enumToInt(e)` | `@intFromEnum(e)` |
| Integer to enum | `@intToEnum(MyEnum, i)` | `@as(MyEnum, @enumFromInt(i))` |
| C / Wire struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` |
| Memory search | `std.mem.indexOf*` | `std.mem.find*` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-036`
* **Title:** `io_uring` Core Rings (`setup`/`enter`/`register`), Stack Unwinder & Per-CPU Syscall Profiler
* **Subsystem:** `io` / `debug` / `syscall` / `personality/linux` / `mm` / `fs/procfs`
* **Target Files to Create/Modify:**
  * `build.zig` (Modify: `.omit_frame_pointer = false` on kernel module)
  * `linker.ld` (Modify: export `__eh_frame_hdr_*` and `__eh_frame_*` symbols)
  * `src/uapi/errno.zig` (Modify: add `ECANCELED = 125`)
  * `src/uapi/linux.zig` (Modify: add `SYS_IO_URING_SETUP`/`ENTER`/`REGISTER`, `IORING_*`/`IOSQE_*` constants, `IoSqringOffsets`/`IoCqringOffsets`/`IoUringParams`/`IoUringSqe`/`IoUringCqe`)
  * `src/sync/spinlock.zig` (Modify: add `LockRank.uring = 25`)
  * `src/io/uring.zig` (New: refcounted `io_uring` ring pool, SQ/CQ lock-free poll & pop/push, fixed buffers/files, `/proc/uring` formatter)
  * `src/debug/unwind.zig` (New: bounded `%rbp` stack walker, System V AMD64 `.eh_frame` CIE/FDE scanner, raw panic backtrace, boot self-test & `/proc/unwind`)
  * `src/syscall/profiler.zig` (Modify: cache-line aligned per-CPU buckets + `/proc/syscalls_cpu` reporter)
  * `src/syscall/strace.zig` (Modify: add syscall names for 125/126/157/161/170/171/272/317 and 425/426/427)
  * `src/personality/linux/sys_uring.zig` (New: `io_uring_setup`, `io_uring_enter`, `io_uring_register`, async R/W/`POLL_ADD`/`IOSQE_IO_LINK`)
  * `src/fs/vfs.zig` (Modify: add `FdKind.IO_URING`)
  * `src/proc/task.zig` (Modify: add `uring_submitted_accum` field)
  * `src/personality/linux/sys_fs.zig` (Modify: add `URING_OPS` & scope `/proc/uring`/`unwind`/`syscalls_cpu` refresh)
  * `src/personality/linux/sys_mm.zig` (Modify: `MAP_SHARED` `mmap` for `IO_URING` SQ/CQ/SQE PMM pages)
  * `src/mm/fault.zig` (Modify: shared write fault preservation)
  * `src/personality/linux/mod.zig` (Modify: route `SYS_IO_URING_*` to `sys_uring`)
  * `src/fs/procfs.zig` (Modify: expose `/proc/uring`, `/proc/unwind`, `/proc/syscalls_cpu`)
  * `src/arch/x86_64/idt.zig` (Modify: print raw backtrace before fatal halt)
  * `src/main.zig` (Modify: import new subsystems, `TaskId.TASK_036`, panic backtrace, `uring.init()`, boot unwind self-test)
  * `src/host_tests.zig` (Modify: host unit tests for `io_uring` ABI/rings, stack unwinder, `.eh_frame`, and per-CPU profiler)
  * `src/user/io_uring_obs_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger for `io_uring`, per-CPU profiler, and unwinder)
  * `scripts/verify_qemu.sh` (Modify: compile `/bin/io_uring_obs_test`, add `case 36)` & serial marker checks)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/ASYNC_IO_OBSERVABILITY.md` (Created: `io_uring` Core Rings, Stack Unwinder & Per-CPU Syscall Profiler Architecture)
* **Normative Public Specifications:**
  * Linux `io_uring(7)`, `io_uring_setup(2)`, `io_uring_enter(2)`, and `io_uring_register(2)` UAPI & syscall contracts (`425`, `426`, `427` on x86_64)
  * System V AMD64 ABI calling convention & DWARF/Exception Handling `.eh_frame` record format
  * Intel 64 SDM Vol. 3 (`RDTSC` timestamp counter and cache-line alignment semantics)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, liburing, gVisor, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-036
./scripts/verify_qemu.sh TASK-036 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-036 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `16/16`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-036 45`:
  * Serial output includes `[TINUX_UNWIND] Stack unwinder active`, `[URING_S1]`..`[URING_S4]`, `[TINUX_URING_TEST] ALL_TESTS_PASS`, `/proc/unwind` (`selftest_passed: 1`), `/proc/uring` (`total_completed:`), `/proc/syscalls_cpu` (`cpu0:`, `cpu1:`), `[TINUX_OBS36_DONE]`, and `[TINUX_TEST] PASS: TASK-036`.
