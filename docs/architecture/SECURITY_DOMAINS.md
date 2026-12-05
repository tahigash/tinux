# Tinux Security Hardening & Domain Isolation Architecture

> **Document Status:** ACTIVE DESIGN SPECIFICATION (`TASK-034`, Forward Sections for `TASK-035`)
> **Target Milestone:** Stage E (`TASK-034` Hardware Hardening; `TASK-035` Security Domains)
> **License:** Dual-licensed under `MIT OR Apache-2.0`

---

## 1. Normative & Architectural Overview

Stage E establishes defense-in-depth across CPU hardware boundaries (`TASK-034`) and logical task/syscall domain boundaries (`TASK-035`). Every primitive is implemented completely from scratch in Zig `0.17.1` and x86_64 assembly from public specifications:
* Intel 64 and IA-32 Architectures Software Developer's Manual (SDM) Vol. 3A: Control Registers (`CR0.WP`, `CR4.SMEP`, `CR4.SMAP`), `IA32_EFER.NXE`, `RFLAGS.AC`, `CPUID`, Paging (`XD`/NX bit 63), Double Fault IST, and Page-Fault Error Codes.
* System V AMD64 ABI & POSIX.1-2024 memory protection and signal trampoline contracts.

---

## 2. CPU Hardware Protection Enforcements (`TASK-034`)

### 2.1 Dynamic CPUID Probing & Uniform BSP/AP Initialization

Hardware protection features are probed dynamically per CPU via `CPUID` and activated uniformly on BSP (`vmm.init` + `cpu_sec.enableHardwareProtectionsForCpu`) and every AP (`apMain` in `apic.zig`, plus 32-bit `NXE` enablement in `boot.S` and `ap_trampoline.S`):

| Control Bit | Register | CPUID Feature Bit | Purpose |
| :--- | :--- | :--- | :--- |
| `CR0.WP` (`1 << 16`) | `CR0` | Always present (x86_64) | Prevents Ring 0 writes to read-only pages (`.text`, `.rodata`, `R--` PTEs) |
| `EFER.NXE` (`1 << 11`) | `IA32_EFER` (`0xC0000080`) | `CPUID 0x80000001 : EDX[20]` | Enables PTE bit 63 (`PTE_NO_EXECUTE`) without triggering `PF_RSVD` |
| `CR4.SMEP` (`1 << 20`) | `CR4` | `CPUID 0x7.0 : EBX[7]` | Blocks Ring 0 instruction fetch from any page with `PTE_USER = 1` |
| `CR4.SMAP` (`1 << 21`) | `CR4` | `CPUID 0x7.0 : EBX[20]` | Blocks Ring 0 data R/W to `PTE_USER = 1` pages unless `RFLAGS.AC = 1` |

* **Early `EFER.NXE` Critical Rule:** Both `src/arch/x86_64/boot.S` and `src/arch/x86_64/ap_trampoline.S` check `CPUID 0x80000001:EDX[20]` in 32-bit protected mode before setting `CR0.PG`. Because APs load `kernel_pml4_phys` (which already contains `PTE_NO_EXECUTE` on HHDM, `.rodata`, `.data`, `.bss`, and AP stacks), `IA32_EFER.NXE` MUST be enabled before `CR0.PG` on AP1.

### 2.2 `RFLAGS.AC` Hygiene & Audited `stac`/`clac` Brackets

* `MSR_FMASK` (`src/arch/x86_64/syscall.zig`) includes bit 18 (`RFLAGS_AC = 0x40000`), automatically clearing `AC` on every `SYSCALL` entry from Ring 3.
* `isr_common_stub` (`src/arch/x86_64/isr.S`) clears `RFLAGS.AC` via `pushfq; andq $~0x40000, (%rsp); popfq` before invoking `isrDispatch`, ensuring interrupts inside `uaccessCopyRaw` never leak `AC = 1` into general kernel code.
* `stac` and `clac` are emitted solely inside `src/arch/x86_64/uaccess_asm.S` (`uaccessCopyRaw` and `uaccessProbeUserByte`) when `cpu_sec.isSmapEnabled()` is true, and always cleared before returning (including `.tinux_extable` fault paths).

---

## 3. Kernel & User `W^X` / `NX` Enforcement (`TASK-034`)

### 3.1 Linker Sections & Page Permissions

`linker.ld` aligns section boundaries on 4 KiB pages (`__text_start..__text_end`, `__rodata_start..__rodata_end`, `__data_start..__kernel_end`). `vmm.init()` enforces strict `W^X` across all supervisor mappings:
* `.text` (`[__text_start, __text_end)`) and AP trampoline (`0x8000`): `R-X` (`PTE_PRESENT`).
* `.rodata`, `.eh_frame_hdr`, `.eh_frame`, `.tinux_extable`: `R--` (`PTE_PRESENT | PTE_NO_EXECUTE`).
* `.data`, `.bss`, HHDM (`0xFFFF_8880_0000_0000`), kernel heap, PCI MMIO aperture, and guarded kernel stacks: `RW-` (`PTE_PRESENT | PTE_WRITABLE | PTE_NO_EXECUTE`).

### 3.2 User Space `W^X` & Signal Trampoline (`SIGTRAMP_VADDR`)

* User mappings map `PROT_EXEC` pages strictly without `PTE_NO_EXECUTE` and non-`PROT_EXEC` pages (stack, heap `brk`, `RW` ELF data/bss, `RW` anonymous/file `mmap`) with `PTE_NO_EXECUTE`.
* Because the user stack is non-executable (`NX`), `src/proc/signal.zig` routes handlers without `SA_RESTORER` to a kernel-mapped read-only executable page at `SIGTRAMP_VADDR = 0x0000_7FFF_FFFF_E000` (`R-X`: `PTE_PRESENT | PTE_USER`) containing `movq $15, %rax; syscall`.
* `fault.zig` checks `is_exec` (`PF_INSTR`) before resolving present or demand pages so instruction fetches from `NX` or non-`PROT_EXEC` VMAs immediately yield `.sigsegv`.

---

## 4. Exception-Table `uaccess` Recovery & Guarded Kernel Stacks (`TASK-034`)

### 4.1 `.tinux_extable` Recovery

`src/arch/x86_64/uaccess_asm.S` emits `ExTableEntry { fault_rip: u64, fixup_rip: u64 }` records into `.tinux_extable` for audited faulting instructions (`uaccessCopyRaw`, `uaccessProbeUserByte`, `uaccessProbeRawNoStac`, `kernelWriteRoProbe`). When `isrDispatch` handles Vector 14 (`#PF`) from Ring 0 (`(frame.cs & 3) == 0`), it checks:
1. Per-CPU `smep_probe_fixup` (`PF_INSTR` & `cr2 < USER_ADDR_MAX`) for controlled SMEP self-tests.
2. `extable.lookupKernelFixup(frame.rip)` to redirect `frame.rip` to the recovery label and increment `extable.extable_recoveries`.
3. `kstack.isGuardAddress(cr2)` diagnostic reporting before halting via `qemuExit(.failure)` on genuine kernel bugs.

### 4.2 Guarded Kernel Stack Arena (`src/mm/kstack.zig`)

Per-task kernel stacks move off the shared kernel heap into `KERNEL_STACK_BASE = 0xFFFF_8B00_0000_0000` (`PML4[278]`, pre-allocated shared PDPT):
* `512` slots, `128 KiB` stride (`SLOT_STRIDE_PAGES = 32`): 1 bottom unmapped 4 KiB guard page + 16 usable `RW-` (`NX`) pages (`64 KiB`) + 15 unmapped top guard pages.
* `kstack.free()` unmaps pages under `kstack_lock` (`LockRank.kstack = 63`), drops the lock before invoking `tlb.shootdownRange()` and `pmm.decRef()`, and clears the slot bit.

---

## 5. Self-Tests & `/proc/security` Telemetry (`TASK-034`)

For `TASK_034`+ boots after SMP initialization, `cpu_sec.runKernelSecuritySelfTests()` executes five live Ring 0 negative probes against hardware faults (`wp_ro_blocked`, `kstack_guard_blocked`, `uaccess_efault_recovered`, `smap_blocked`, `smep_blocked`) and audits `vmm.auditKernelWx() == 0`. Live status is exported via `/proc/security`.

---

## 6. Security Domains, Capability Bitsets, Namespaces & Syscall Policy Filter (`TASK-035`)

Building on the hardware protections of Section 2..5, `TASK-035` adds per-task logical security domains, reference-counted kernel namespaces, POSIX capability bitsets, and monotonic syscall policy filters under `LockRank.security = 15` (strictly ordered between `task_table = 10` and `mm = 20`).

### 6.1 Capability Bitsets (`src/security/domain.zig`)

Each `Task` carries a `domain.TaskCred` record with a logical `domain_id: u32`, 64-bit capability sets (`effective`, `permitted`, `inheritable`, `bounding`), and an irreversible `no_new_privs: bool` latch:
* **UAPI ABI (`_LINUX_CAPABILITY_VERSION_3 = 0x20080522`):** `capget(2)` / `capset(2)` serialize across two `CapUserData` (12B) words (covering caps `0..40`, `CAP_ALL_MASK = 0x0000_01FF_FFFF_FFFF`). Version mismatches write `_LINUX_CAPABILITY_VERSION_3` back to `CapUserHeader.version` and return `-EINVAL` per Linux ABI.
* **Monotonic Drop Rules:** `capset` enforces `(new_eff & ~new_prm) == 0`, `(new_prm & ~old.permitted) == 0`, and `(new_inh & ~(old.permitted | old.inheritable)) == 0`, returning `-EPERM` on any escalation attempt. `prctl(PR_CAPBSET_DROP)` permanently clears a bit in `bounding` (gated on `CAP_SETPCAP` or `CAP_SYS_ADMIN`). `prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)` latches `no_new_privs = true` forever (`execve`/`fork`/`clone` inherit).
* **Kernel Privilege Gates:**
  * `CAP_SYS_ADMIN` (21): `sethostname`, `setdomainname`, `unshare(CLONE_NEW*)`, `clone(CLONE_NEW*)`, `mount`, `umount2`, and `seccomp` without `no_new_privs`.
  * `CAP_SYS_CHROOT` (18): `chroot`.
  * `CAP_NET_BIND_SERVICE` (10): `bind` on IPv4 ports `< 1024` (`-EACCES`).
  * `CAP_NET_RAW` (13): `socket(AF_INET, SOCK_RAW, ...)` / ICMP raw sockets (`-EPERM`).

### 6.2 UTS, PID & Mount Namespaces + `chroot` (`src/security/ns.zig`)

All namespace tables (`uts_ns`, `pid_ns`, `mnt_ns`, up to 64 slots each) are reference-counted under `ns_lock` (`LockRank.security`) with slot `0` permanently pinned as the root host namespace:
* **UTS Namespace (`CLONE_NEWUTS = 0x0400_0000`):** Stores per-namespace `nodename` (`"tinux"` default) and `domainname` (`"(none)"` default), mutated by `sethostname(170)` / `setdomainname(171)` and observed by `uname(63)`.
* **PID Namespace (`CLONE_NEWPID = 0x2000_0000`):** Assigns sequential namespace-local virtual PIDs (`vpid`) starting at `1` for the namespace's init child (`vparent_pid = 0`). `unshare(CLONE_NEWPID)` swaps only `task.pid_ns_for_children` so the caller preserves its existing PID while forked children enter the new namespace. `getpid`/`getppid`/`gettid`/`wait4`/`kill` scope strictly to matching `pid_ns_idx`; cross-namespace `kill` fails with `-ESRCH`.
* **Mount Namespace (`CLONE_NEWNS = 0x0002_0000`) & `chroot` (`sys_chroot = 161`):** Stores up to `MAX_PRIV_MOUNTS = 8` namespace-private overlays (`tmpfs` backed by `/tmp/.mntns_<id>_<idx>` and `MS_BIND` with optional `MS_RDONLY` -> `-EROFS`). Longest-prefix overlay resolution executes before global rootfs/ext2/virtiofs lookup. `chroot(path)` validates `CAP_SYS_CHROOT` and directory existence, clamps `..` traversal strictly within `root_prefix` via `ns.applyChrootPrefix()`, and resets `cwd` to `"/"`.

### 6.3 Syscall Policy Filter (`src/security/policy.zig`)

`prctl(PR_SET_SECCOMP)` and `seccomp(317)` attach an immutable reference-counted `PolicySlot` to `cur_task.policy_idx` (`parent_idx` chaining parent filters):
* **Modes:** `SECCOMP_SET_MODE_STRICT` allows only `SYS_READ`, `SYS_WRITE`, `SYS_EXIT`, `SYS_EXIT_GROUP`, `SYS_RT_SIGRETURN` and terminates all others with `SIGSYS` (31). `SECCOMP_SET_MODE_FILTER` accepts a validated `TinuxSyscallPolicy` (`magic = 0x5450_4F4C`) with `ALLOW` (`0`), `ERRNO(e)` (`1`), or `KILL_PROCESS` (`2`) rules, requiring `no_new_privs == true` or `CAP_SYS_ADMIN` (else `-EACCES`).
* **Monotonic Composition & Interception:** `dispatchLinuxSyscall` (`src/personality/linux/mod.zig`) invokes `policy.evaluateChain(policy_idx, num)` before routing to subsystem dispatchers, taking the strictest outcome across the entire parent chain (`kill_sigsys` > `deny_errno` > `allow`) so child filters can never weaken parent restrictions.

### 6.4 Per-Task `/proc/domain` Telemetry

`procfs.refreshDomain()` publishes the caller task's `domain_id`, `uts_ns`, `pid_ns`, `mnt_ns`, capability bitmasks (`cap_eff`, `cap_prm`, `cap_inh`, `cap_bnd`), `no_new_privs`, `chroot`, `seccomp_mode`, `policy_blocked`, and `policy_killed` counters at `/proc/domain`.

