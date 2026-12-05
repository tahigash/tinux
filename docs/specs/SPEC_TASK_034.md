# Specification: TASK-034 -- Hardware Hardening (SMEP, SMAP, CR0.WP, W^X NX, Exception-Table uaccess Fault Recovery & Kernel Stack Guard Pages)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Create `docs/architecture/SECURITY_DOMAINS.md`, update `docs/architecture/PAGE_TABLE_LAYOUT.md`, and draft `SPEC_TASK_034.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit CPUID feature probing (`CR0.WP`, `IA32_EFER.NXE`, `CR4.SMEP`, `CR4.SMAP`) across BSP and AP1 (`boot.S`, `ap_trampoline.S`, `cpu_sec.zig`, `apic.zig`), `RFLAGS.AC` hygiene (`MSR_FMASK`, `isr.S`, `uaccess_asm.S`), kernel/user `W^X` + `SIGTRAMP_VADDR`, `.tinux_extable` fault recovery, and guarded kernel stack lock/TLB shootdown ordering (`kstack.zig`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` & x86_64 assembly from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU hardware hardening runs (`TASK-034`), and full cumulative regressions (`TASK-001`..`TASK-033`).

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, and exception-table `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, Asterinas, gVisor, QEMU, or any external repository.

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

* **Task ID:** `TASK-034`
* **Title:** Hardware Hardening (SMEP, SMAP, CR0.WP, W^X NX, Exception-Table uaccess Fault Recovery & Kernel Stack Guard Pages)
* **Subsystem:** `arch/x86_64` / `mm` / `proc` / `fs/procfs`
* **Target Files to Create/Modify:**
  * `linker.ld` (Modify: export 4 KiB-aligned `__text_start..__text_end`, `__rodata_start..__rodata_end`, `__extable_start..__extable_end`, `__data_start..__kernel_end`)
  * `build.zig` (Modify: add `src/arch/x86_64/uaccess_asm.S` to kernel module)
  * `src/arch/x86_64/boot.S` (Modify: CPUID NX check and `IA32_EFER.NXE` setup in `_start32`)
  * `src/arch/x86_64/ap_trampoline.S` (Modify: CPUID NX check and `IA32_EFER.NXE` setup before AP `CR0.PG`)
  * `src/arch/x86_64/isr.S` (Modify: clear `RFLAGS.AC` in `isr_common_stub`)
  * `src/arch/x86_64/uaccess_asm.S` (New: `.tinux_extable`-backed copy/probe routines with `stac`/`clac`)
  * `src/arch/x86_64/extable.zig` (New: `ExTableEntry`, `.tinux_extable` lookup & recovery counter)
  * `src/arch/x86_64/percpu.zig` (Modify: add `smep_probe_fixup: usize` after offset-locked header fields)
  * `src/arch/x86_64/cpu_sec.zig` (New: CPUID probing, `CR0.WP`/`NXE`/`SMEP`/`SMAP` enforcement, Ring 0 self-tests & `/proc/security` formatter)
  * `src/arch/x86_64/apic.zig` (Modify: invoke `cpu_sec.enableHardwareProtectionsForCpu()` in `apMain`)
  * `src/arch/x86_64/idt.zig` (Modify: Ring 0 `#PF` SMEP probe & `.tinux_extable` fixup recovery + guard-page diagnostics)
  * `src/sync/spinlock.zig` (Modify: add `LockRank.kstack = 63`)
  * `src/mm/kstack.zig` (New: guarded kernel stack allocator in `KERNEL_STACK_BASE = 0xFFFF_8B00_0000_0000`)
  * `src/mm/vmm.zig` (Modify: kernel section `W^X`, `nxFlag()`, `protToUserPteFlags()`, `SIGTRAMP_VADDR`, `KERNEL_STACK_PML4_IDX`, `auditKernelWx()`)
  * `src/mm/heap.zig` (Modify: enforce `NX` on heap pages)
  * `src/mm/fault.zig` (Modify: enforce `PF_INSTR` vs `PTE_NO_EXECUTE`/`PROT_EXEC`, preserve `NX` across CoW)
  * `src/mm/uaccess.zig` (Modify: wire `uaccessCopyRaw` SMAP/extable path into `copyFromUser`/`copyToUser`)
  * `src/proc/task.zig` (Modify: allocate/free per-task kernel stacks via `kstack`)
  * `src/proc/elf.zig` (Modify: apply `W^X` `NX` on non-exec ELF segments & user stack)
  * `src/proc/signal.zig` (Modify: default restorer points to `vmm.SIGTRAMP_VADDR`)
  * `src/personality/linux/sys_mm.zig` (Modify: enforce `protToUserPteFlags` / `NX` on `brk`, `mmap`, `mprotect`)
  * `src/fs/procfs.zig` (Modify: export `/proc/security`)
  * `src/main.zig` (Modify: add `TaskId.TASK_034` & run boot self-tests)
  * `src/host_tests.zig` (Modify: host tests for `ExTableEntry`, `decodeCpuidFeatures`, `kstack`, `protToUserPteFlags`)
  * `src/user/security_hardening_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger)
  * `scripts/verify_qemu.sh` (Modify: `-cpu qemu64,+smep,+smap`, compile & audit `TASK-034`)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/SECURITY_DOMAINS.md` (Created: Stage E CPU hardware protections, `RFLAGS.AC` hygiene, `W^X`/`NX`, `.tinux_extable` fault recovery, guarded kernel stacks, and `/proc/security`)
  * `docs/architecture/PAGE_TABLE_LAYOUT.md` (Updated: active `EFER.NXE`/`W^X`, `KERNEL_STACK_BASE` arena, `SIGTRAMP_VADDR`, and linker section `W^X` boundaries)
* **Normative Public Specifications:**
  * Intel 64 and IA-32 Architectures Software Developer's Manual (SDM) Vol. 3A (`CR0.WP`, `IA32_EFER.NXE`, `CR4.SMEP`, `CR4.SMAP`, `RFLAGS.AC`, `CPUID`, Paging bit 63 `XD`, `#PF`/`#DF`)
  * System V AMD64 ABI (ELF64 `PT_LOAD` `PF_R`/`PF_W`/`PF_X` & signal return conventions)
  * POSIX.1-2024 (IEEE Std 1003.1) (`mmap`, `mprotect`, `SIGSEGV`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and x86_64 assembly based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, Asterinas, gVisor, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-034
./scripts/verify_qemu.sh TASK-034 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-034 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `14/14`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-034 45`:
  * Serial log contains `[TINUX_SEC]`, `[TINUX_SEC_TEST] ALL_TESTS_PASS`, `cr0_wp: 1`, `efer_nxe: 1`, `cr4_smep: 1`, `cr4_smap: 1`, `ap_hardened_cpus: 2`, `kernel_wx_violations: 0`, `selftest_wp_ro_blocked: 1`, `selftest_smap_blocked: 1`, `selftest_smep_blocked: 1`, `selftest_kstack_guard_blocked: 1`, `selftest_uaccess_efault_recovered: 1`, and `[TINUX_TEST] PASS: TASK-034`.
