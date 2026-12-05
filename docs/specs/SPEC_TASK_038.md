# Specification: TASK-038 -- Hybrid Unmodified Linux/Alpine musl Workload Suite & Syscall Compatibility Matrix

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand `docs/architecture/PHASE2_ARCHITECTURE.md` Section 5.1 and draft `SPEC_TASK_038.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit ELF/VMA stack growth guard for high-loaded static musl ELFs (`0x0100_0000`), `lookupFollowSymlinks` (`-ELOOP`), blocking `readv`/`writev`, 112-byte `LinuxSysinfo` vs musl padding, 256-byte `LinuxStatx`, `select`/`pselect6`, `sendmsg`/`recvmsg`, `prlimit64`, `tgkill`/`tkill`, `madvise(MADV_DONTNEED)`, `tools/cpio_writer.py --from-tar-gz`, and `verify_alpine_ephemeral.sh` `/tmp/` isolation.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0 (`gen_syscall_matrix.py --check`, license/ASCII/spec gates), Tier 1 host unit tests, 3x Tier 2 QEMU `TASK-038` runs, Tier 3 ephemeral Alpine run, and full cumulative regressions (`TASK-001`..`TASK-037`).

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

* **Task ID:** `TASK-038`
* **Title:** Hybrid Unmodified Linux/Alpine musl Workload Suite & Syscall Compatibility Matrix
* **Subsystem:** `compat/alpine` / `personality/linux` / `fs` / `mm` / `proc` / `tools`
* **Target Files to Create/Modify:**
  * `src/mm/fault.zig` (Modify: guard downward stack vs `brk` check for high-loaded static ELFs)
  * `src/mm/vma.zig` (Modify: raise `MAX_VMAS` to `128`)
  * `src/uapi/linux.zig` (Modify: add `SYS_SELECT`, `SYS_MADVISE`, `SYS_SENDMSG`, `SYS_RECVMSG`, `SYS_FCHDIR`, `SYS_CHMOD`/`FCHMOD`/`FCHMODAT`, `SYS_CHOWN`/`FCHOWN`/`LCHOWN`/`FCHOWNAT`, `SYS_UMASK`, `SYS_SYSINFO`, `SYS_GETSID`, `SYS_SIGALTSTACK`, `SYS_STATFS`/`FSTATFS`, `SYS_TKILL`/`TGKILL`, `SYS_PSELECT6`, constants, and verified `extern struct`s `LinuxRLimit64`, `LinuxSysinfo`, `LinuxStatfs`, `LinuxStatxTimestamp`, `LinuxStatx`, `LinuxMsghdr`, `LinuxSigAltStack`)
  * `src/fs/vfs.zig` (Modify: add `lookupFollowSymlinks`, `chmodNode`)
  * `src/proc/elf.zig` (Modify: `AT_CLKTCK`, `AT_EXECFN`, ChaCha20 `AT_RANDOM`, symlink-following `PT_INTERP`)
  * `src/proc/task.zig` (Modify: `umask`, `sid`, `altstack` per-task state inherited across `fork`/`clone`)
  * `src/personality/linux/sys_mm.zig` (Modify: `madvise` including `MADV_DONTNEED`)
  * `src/personality/linux/sys_proc.zig` (Modify: expanded `execve` arg/env capacity + symlink follow, `prlimit64`, `umask`, `sysinfo`, `getsid`/`setsid`)
  * `src/personality/linux/sys_ipc.zig` (Modify: `tkill`, `tgkill`, `sigaltstack`, `select`, `pselect6`)
  * `src/personality/linux/sys_fs.zig` (Modify: symlink resolution via `lookupFollowSymlinks`, blocking `readv`/`writev`, `fchdir`, `chmod`/`fchmod`/`fchmodat`, `chown`/`fchown`/`lchown`/`fchownat`, `statfs`/`fstatfs`, `statx`)
  * `src/personality/linux/sys_net.zig` (Modify: `sendmsg`, `recvmsg`)
  * `src/personality/linux/mod.zig` (Modify: route all new syscall numbers)
  * `src/syscall/strace.zig` (Modify: add names for all newly routed syscalls)
  * `src/main.zig` (Modify: add `TaskId.TASK_038`, symlink-following init lookup, expanded `PATH`)
  * `tools/cpio_writer.py` (Modify: emit `S_IFLNK` symlinks and add `--from-tar-gz` / `--overlay` / `--trim-alpine`)
  * `tools/gen_syscall_matrix.py` (New: generates and validates `docs/SYSCALL_MATRIX.md`)
  * `docs/SYSCALL_MATRIX.md` (New: generated compatibility matrix synchronized with kernel dispatch)
  * `src/user/musl_cli_suite.c` (New: clean-sheet C workload compiled with `zig cc -target x86_64-linux-musl -static`)
  * `src/user/musl_http_tool.c` (New: clean-sheet C HTTP/1.1 client/server compiled with `zig cc -target x86_64-linux-musl -static`)
  * `src/user/alpine_dyn_lib.c` & `src/user/alpine_dyn_app.c` (New: clean-sheet dynamic ELF + shared library for Tier 3 Alpine verification)
  * `scripts/verify_qemu.sh` (Modify: compile `musl_cli_suite` & `musl_http_tool`, wire HTTP harness & `case 38)` marker audit)
  * `scripts/verify_alpine_ephemeral.sh` (New: opt-in Tier 3 `/tmp/`-only unmodified Alpine minirootfs QEMU verifier)
  * `src/host_tests.zig` (Modify: host unit tests for new UAPI layouts, `VfsTable.lookupFollowSymlinks`, `chmodNode`)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Updated: Section 5.1 Hybrid Unmodified Musl/Alpine Workload Verification & Syscall Matrix Contract)
  * `docs/architecture/SYSCALL_ABI.md` (Referenced: System V AMD64 syscall ABI and `uaccess` TCB contract)
  * `docs/architecture/VFS_SPECIFICATION.md` (Referenced: VFS node, symlink, and filesystem dispatch architecture)
* **Normative Public Specifications:**
  * POSIX.1-2024 (IEEE Std 1003.1) (`select`, `pselect`, `chmod`, `chown`, `umask`, `readv`, `writev`, `sigaltstack`, `pthread`)
  * Linux x86_64 System Call ABI & `man-pages(2)` (`statx`, `statfs`, `sysinfo`, `prlimit64`, `madvise`, `tgkill`, `sendmsg`, `recvmsg`, `symlink(7)`)
  * System V AMD64 ABI & ELF64 Dynamic Linking Specification (`PT_INTERP`, `AT_CLKTCK`, `AT_EXECFN`, `AT_RANDOM`)
  * SVR4 `newc` CPIO Archive Specification (`070701`) and POSIX USTAR Tar Format
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig, C, Python, and Bash based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, BusyBox, Musl, Alpine, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python tools/gen_syscall_matrix.py --check
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
bash scripts/verify_qemu.sh TASK-038 60
TINUX_QEMU_MEM=256M bash scripts/verify_qemu.sh TASK-038 60
bash scripts/verify_alpine_ephemeral.sh
```

### 3.2 Expected Output (Pass Criteria)

* `gen_syscall_matrix.py --check`: `docs/SYSCALL_MATRIX.md` matches kernel dispatch with exit code 0.
* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `18/18`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-038 60`:
  * Serial output includes `[MUSL_CLI_S1]`..`[MUSL_CLI_S5]`, `[TINUX_MUSL_CLI] ALL_TESTS_PASS`, `[MUSL_HTTP_S1]`..`[MUSL_HTTP_S3]`, `[TINUX_MUSL_HTTP] ALL_TESTS_PASS`, `[TINUX_MUSL38_DONE]`, and `[TINUX_TEST] PASS: TASK-038`, plus host `tinux_http_harness` audit pass.
* `verify_alpine_ephemeral.sh`:
  * Boots unmodified Alpine minirootfs `/bin/sh` (`ld-musl-x86_64.so.1` + dynamic BusyBox) and `/bin/alpine_dyn_test` + `/lib/libtinux_dyn.so`, confirms `[TINUX_ALPINE_DYN] ALL_TESTS_PASS` and `[TINUX_ALPINE_TIER3_DONE]`, exits `0`, and leaves zero `/tmp/tinux_alpine_*` artifacts.
