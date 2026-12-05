# Specification: TASK-037 -- Pseudoterminals (`/dev/ptmx`, `/dev/pts`), ChaCha20 `/dev/urandom` & Minimal `/sys`

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand `docs/architecture/VFS_SPECIFICATION.md` Sections 6.10..6.12 and draft `SPEC_TASK_037.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit PTY lock-free `pollMasterMask`/`pollSlaveMask` (`epoll_lock` safety), deferred `PtyAction` signal/wakeup dispatch outside `pty_lock`, `TIOCGPTN`/`TIOCSPTLCK`/`TIOCSWINSZ`/`TIOCSCTTY`/`OPOST|ONLCR`/`ICANON` semantics, RFC 8439 ChaCha20 fast-key-erasure & `CPUID`-guarded `RDRAND`/`RDSEED`, `/sys` node refresh, and full regressions (`TASK-001`..`TASK-036`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU `TASK-037` runs (including interactive PTY `/bin/sh` child session), and cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware and UAPI `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md`, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, BusyBox, Musl, QEMU, or any external repository.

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

* **Task ID:** `TASK-037`
* **Title:** Pseudoterminals (`/dev/ptmx`, `/dev/pts`), ChaCha20 `/dev/urandom` & Minimal `/sys`
* **Subsystem:** `drivers/pty` / `crypto/chacha20` / `fs/sysfs` / `personality/linux`
* **Target Files to Create/Modify:**
  * `src/proc/signal.zig` (Modify: add `SIGWINCH = 28`)
  * `src/uapi/linux.zig` (Modify: add `TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK`, `FIONREAD`, `OPOST`, `ONLCR`, `GRND_*`)
  * `src/crypto/chacha20.zig` (New: RFC 8439 ChaCha20 block cipher, fast-key-erasure CSPRNG & `CPUID`-guarded hardware seeding)
  * `src/drivers/pty.zig` (New: POSIX PTY master/slave pool, line discipline, lock gate, winsize/termios ioctls, lock-free poll mirrors)
  * `src/fs/sysfs.zig` (New: minimal `/sys` tree for kernel, CPU online topology, net `lo`/`eth0`, block `vda`, `ptmx`/`urandom`)
  * `src/fs/ops.zig` (Modify: add `WaitReason.pty_master_read` and `pty_slave_read`)
  * `src/fs/vfs.zig` (Modify: add `FdKind.PTY_MASTER`, `PTY_SLAVE`, seed `/dev/ptmx`, `/dev/pts`, `/dev/urandom`, `/dev/random`, `/sys` + mounts)
  * `src/proc/task.zig` (Modify: add `TaskState.WAITING_PTY`, `wait_pty_idx`, `ctty_pty_idx`, `wakePtyWaiters`)
  * `src/fs/epoll.zig` (Modify: monitor `.PTY_MASTER` & `.PTY_SLAVE`)
  * `src/personality/linux/sys_proc.zig` (Modify: wire `getrandom(318)` flags validation + ChaCha20 CSPRNG)
  * `src/personality/linux/sys_fs.zig` (Modify: add `PTY_MASTER_OPS`, `PTY_SLAVE_OPS`, `DEV_URANDOM_OPS`, open handlers for `dev/ptmx`, `dev/pts/*`, `dev/tty`, `dev/urandom`, `dev/random`, and `/sys` refresh)
  * `src/main.zig` (Modify: import `pty`/`chacha20`/`sysfs`, add `TaskId.TASK_037`, initialize CSPRNG, PTY, and SysFS at boot)
  * `src/host_tests.zig` (Modify: RFC 8439 ChaCha20 test vector, CSPRNG uniqueness, and PTY line-discipline/lock/hangup host tests)
  * `src/user/pty_rng_sys_test.zig` (New: standalone `-fno-PIE` Ring 3 interactive `/bin/sh` PTY session, `SIGWINCH`/Ctrl-C, CSPRNG, and `/sys` challenger)
  * `scripts/verify_qemu.sh` (Modify: build `/bin/pty_rng_sys_test`, add `case 37)` & serial marker validation)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/VFS_SPECIFICATION.md` (Updated: Sections 6.10..6.12 covering Pseudoterminals `/dev/ptmx`/`/dev/pts`, ChaCha20 `/dev/urandom`, and Minimal `/sys`)
* **Normative Public Specifications:**
  * POSIX.1-2024 General Terminal Interface & Pseudoterminals (`posix_openpt`, `unlockpt`, `ptsname`, `termios`)
  * Linux `ptmx(4)`, `pts(4)`, `tty_ioctl(4)`, `sysfs(5)`, and `getrandom(2)` UAPI contracts
  * IETF RFC 8439 Section 2.3 (ChaCha20 Stream Cipher and Test Vectors)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, BusyBox, Musl, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-037
./scripts/verify_qemu.sh TASK-037 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-037 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `17/17`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-037 45`:
  * Serial output includes `[PTY_S1]`..`[PTY_S4]`, `[TINUX_PTY_TEST] ALL_TESTS_PASS`, `/sys/kernel/osrelease` (`6.6.0-tinux`), `/sys/devices/system/cpu/online` (`0-1`), `/sys/class/net/eth0/address`, `[TINUX_PTY37_DONE]`, and `[TINUX_TEST] PASS: TASK-037`.
