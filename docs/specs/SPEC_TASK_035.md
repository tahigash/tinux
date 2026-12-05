# Specification: TASK-035 -- Security Domains, Capability Bitsets, UTS/PID/Mount Namespaces & Syscall Policy Filter

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand Section 6 of `docs/architecture/SECURITY_DOMAINS.md` and draft `SPEC_TASK_035.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit capability monotonic drop rules (`capget`/`capset`/`prctl`), namespace refcounting & lock ordering (`LockRank.security = 15`), PID namespace `unshare(CLONE_NEWPID)` `pid_ns_for_children` & `kill`/`wait4` isolation, mount namespace `tmpfs`/`MS_BIND`/`MS_RDONLY` & `chroot` path clamping, monotonic chained `seccomp`/`TinuxSyscallPolicy` evaluation before `mod.zig` dispatch, and full regressions (`TASK-001`..`TASK-034`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU isolated domain runs (`TASK-035`), and cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, capability, and policy `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, Ginux, gVisor, Docker, QEMU, or any external repository.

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

* **Task ID:** `TASK-035`
* **Title:** Security Domains, Capability Bitsets, UTS/PID/Mount Namespaces & Syscall Policy Filter
* **Subsystem:** `security` / `proc` / `personality/linux` / `fs/procfs` / `uapi`
* **Target Files to Create/Modify:**
  * `src/uapi/linux.zig` (Modify: add `SYS_CAPGET`, `SYS_CAPSET`, `SYS_PRCTL`, `SYS_CHROOT`, `SYS_SETHOSTNAME`, `SYS_SETDOMAINNAME`, `SYS_UNSHARE`, `SYS_SECCOMP`, `CLONE_NEW*`, `MS_*`, `PR_*`, `SECCOMP_*`, `CapUserHeader`, `CapUserData`, `PolicyRule`, `TinuxSyscallPolicy`)
  * `src/proc/signal.zig` (Modify: add `SIGSYS = 31`)
  * `src/sync/spinlock.zig` (Modify: add `LockRank.security = 15`)
  * `src/security/domain.zig` (New: `TaskCred`, capability bitsets, monotonic drop/bounding/no_new_privs rules)
  * `src/security/ns.zig` (New: refcounted UTS, PID, Mount namespace pools & `applyChrootPrefix`)
  * `src/security/policy.zig` (New: refcounted chained strict/filter syscall policy evaluation & counters)
  * `src/proc/task.zig` (Modify: per-task credentials, namespace & policy refs, `vpid`/`vparent_pid`, `root_prefix`, PID-ns `wait4`/`getTaskByVisiblePid`)
  * `src/personality/linux/sys_sec.zig` (New: `capget`, `capset`, `prctl`, `seccomp`, `sethostname`, `setdomainname`, `unshare` handlers)
  * `src/personality/linux/mod.zig` (Modify: pre-route syscall policy filter hook + `sys_sec`/`SYS_CHROOT` routing)
  * `src/personality/linux/sys_proc.zig` (Modify: UTS `uname`, visible `getpid`/`getppid`/`gettid`/`fork`/`clone`/`wait4`, `chroot` `execve`)
  * `src/personality/linux/sys_ipc.zig` (Modify: PID-ns scoped `kill`)
  * `src/personality/linux/sys_fs.zig` (Modify: `CAP_SYS_ADMIN`/`CAP_SYS_CHROOT` gates, `chroot`, private `tmpfs`/`MS_BIND`/`MS_RDONLY` mounts, `-EROFS` enforcement)
  * `src/personality/linux/sys_net.zig` (Modify: `CAP_NET_BIND_SERVICE` & `CAP_NET_RAW` capability checks)
  * `src/fs/procfs.zig` (Modify: add `/proc/domain` dynamic node)
  * `src/main.zig` (Modify: import `domain`/`ns`/`policy`/`sys_sec` and add `TaskId.TASK_035`)
  * `src/host_tests.zig` (Modify: host unit tests for capabilities, UTS/PID/Mount namespaces, `chroot` clamping, and chained syscall policy evaluation)
  * `src/user/security_domain_test.zig` (New: standalone `-fno-PIE` Ring 3 domain & namespace isolation challenger)
  * `scripts/verify_qemu.sh` (Modify: compile `/bin/security_domain_test`, add `case 35)` & serial audit)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SECURITY_DOMAINS.md` (Updated: Section 6 Security Domains, Capability Bitsets, UTS/PID/Mount Namespaces, Syscall Policy Filter & `/proc/domain`)
* **Normative Public Specifications:**
  * Linux x86_64 UAPI & Man-Pages (`capabilities(7)`, `capget(2)`, `capset(2)`, `prctl(2)`, `unshare(2)`, `namespaces(7)`, `pid_namespaces(7)`, `mount_namespaces(7)`, `uts_namespaces(7)`, `chroot(2)`, `seccomp(2)`)
  * POSIX.1-2024 (IEEE Std 1003.1) Signals (`SIGSYS`) and Process/Path Resolution Semantics
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, Ginux, gVisor, Docker, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-035
./scripts/verify_qemu.sh TASK-035 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-035 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `15/15`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-035 45`:
  * Serial output includes all 5 isolated domain suites passing, `[TINUX_DOMAIN_TEST] ALL_TESTS_PASS`, `/proc/domain` fields (`domain_id:`, `cap_eff:`), `[TINUX_DOM35_DONE]`, and `[TINUX_TEST] PASS: TASK-035`.
