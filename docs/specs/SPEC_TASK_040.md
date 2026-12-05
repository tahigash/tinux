# Implementation Specification: TASK-040 -- AArch64 QEMU virt Port

> **Milestone:** `TASK-040` (Stage F -- Real-World Alpine/musl Parity & AArch64 Multi-Arch HAL)
> **Status:** ACTIVE SPECIFICATION

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms (`callconv(.c)`, `std.debug.FullPanic`, typed asm clobbers `.{ .memory = true }`), pure 7-bit ASCII, LF line endings, and zero prebuilt binaries in the repository.

---

## 1. Zig Idiom Cheat Sheet

All new AArch64 modules (`src/arch/aarch64/*.zig`) follow `docs/architecture/PHASE2_ARCHITECTURE.md` Section 3.2 (Zig `0.17.1`). Guard all ARMv8-A inline assembly and freestanding MMIO accesses with `if (comptime builtin.os.tag == .freestanding and builtin.cpu.arch == .aarch64)` so `zig build test` tests DTB, GICv2, timer, VirtIO-MMIO, and Linux AArch64 ABI structs natively on x86_64 hosts.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-040`
* **Title:** AArch64 QEMU `virt` Port (`EL1 Boot, PL011 UART, GICv2, ARM Generic Timer, VirtIO-MMIO & aarch64-linux-musl`)
* **Subsystem:** `arch/aarch64`, `build`, `user`, `scripts`
* **Target Files to Create/Modify:**
  * `docs/architecture/HAL_AARCH64.md` (Modify: finalize Sections 5 & 6)
  * `docs/specs/SPEC_TASK_040.md` (Create)
  * `linker_aarch64.ld` (Create)
  * `build.zig` (Modify: build `tinux-aarch64` when `-Darch=aarch64`)
  * `src/arch/aarch64/boot.S` (Create)
  * `src/arch/aarch64/vectors.S` (Create)
  * `src/arch/aarch64/pl011.zig` (Create)
  * `src/arch/aarch64/gicv2.zig` (Create)
  * `src/arch/aarch64/timer.zig` (Create)
  * `src/arch/aarch64/dtb.zig` (Create)
  * `src/arch/aarch64/mmu.zig` (Create)
  * `src/arch/aarch64/virtio_mmio.zig` (Create)
  * `src/arch/aarch64/elf_loader.zig` (Create)
  * `src/arch/aarch64/syscall_abi.zig` (Create)
  * `src/arch/aarch64/mod.zig` (Modify)
  * `src/arch/aarch64/kernel_main.zig` (Create)
  * `src/user/aarch64_musl_test.c` (Create: source-only workload compiled at test runtime via `zig cc -target aarch64-linux-musl`)
  * `src/host_tests.zig` (Modify: add `TASK-040` AArch64 unit tests)
  * `scripts/verify_aarch64_qemu.sh` (Create)
  * `scripts/verify_qemu.sh` (Modify: dispatch `TASK-040` to `verify_aarch64_qemu.sh`)
* **Read-Only Reference Files:**
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `src/arch/hal.zig`
  * `tools/cpio_writer.py`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * [docs/architecture/HAL_AARCH64.md](../architecture/HAL_AARCH64.md) (Updated: Section 5 AArch64 QEMU `virt` physical/virtual layout, EL2->EL1 drop, 4-level translation tables, GICv2/Timer/PL011, VirtIO-MMIO, and Section 6 Linux AArch64 `SVC #0` ABI & Semihosting/PSCI exit)
* **Normative Public Specifications:**
  * Arm Architecture Reference Manual for A-profile architecture (ARMv8-A)
  * Arm Generic Interrupt Controller Architecture Specification (GICv2)
  * Arm PrimeCell UART (PL011) Technical Reference Manual
  * Devicetree Specification v0.4 (Flattened Device Tree binary format)
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Section 4.2.2 MMIO Transport)
  * ELF for the Arm 64-bit Architecture (AArch64) & Arm Semihosting Specification v2.0 / PSCI v1.1
  * Linux AArch64 Generic System Call ABI (`asm-generic/unistd.h`) & POSIX.1-2024
  * Zig `0.17.1` Language Reference & Build System Documentation
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig, AArch64 assembly, C, and Bash based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, or any external OS repository.

---

## 3. Linux AArch64 UAPI Contract (`SVC #0`, `x8`)

| Syscall | Number (`x8`) | Behavior |
| :--- | :---: | :--- |
| `ioctl` | 29 | Console `TCGETS` / `TIOCGWINSZ` stubs (`-ENOTTY` for non-TTY FDs) |
| `openat` | 56 | Opens `/proc/hal`, `/dev/null`, `/dev/zero`, `/dev/vda`, CPIO files, or writable `/tmp/*` (`O_CREAT`/`O_TRUNC`) |
| `close` / `lseek` | 57 / 62 | FD lifecycle & `SEEK_SET`/`SEEK_CUR`/`SEEK_END` |
| `read` / `write` | 63 / 64 | Console stdio (`fd=0,1,2`), CPIO, `/tmp/*`, `/dev/vda` raw block sector I/O |
| `readv` / `writev` | 65 / 66 | Scatter-gather `iovec` user I/O used by musl `stdio` |
| `newfstatat` / `fstat` / `statx` | 79 / 80 / 291 | `LinuxStatAArch64` (128B: `st_mode@16`, `st_size@48`) & `LinuxStatx` (256B) |
| `exit` / `exit_group` | 93 / 94 | Exits EL0 workload cleanly, logs `[TINUX_TEST] PASS: TASK-040`, invokes `aarch64SemihostingExit(0)` |
| `set_tid_address` / `getpid`..`gettid` | 96 / 172..178 | Thread ID & credential inspection (`pid=1`, `tid=1`, `uid=0`) |
| `nanosleep` / `clock_gettime` | 101 / 113 | ARM Generic Timer `CNTVCT_EL0` / `CNTFRQ_EL0` monotonic nanoseconds & sleep |
| `uname` | 160 | 390-byte `utsname`: `sysname="Linux"`, `release="6.6.0-tinux"`, `machine="aarch64"` |
| `brk` / `munmap` / `mmap` / `mprotect` | 214 / 215 / 222 / 226 | User anonymous page allocation & W^X protection updates inside `TTBR0_EL1` |
| `getrandom` | 278 | Mixes `CNTVCT_EL0` + xorshift state into validated user buffer |

---

## 4. Exact Data Structures & Memory Layout Invariants

```zig
pub const LinuxStatAArch64 = extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_mode: u32 = 0,
    st_nlink: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    st_rdev: u64 = 0,
    __pad1: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i32 = 0,
    __pad2: i32 = 0,
    st_blocks: i64 = 0,
    st_atime_sec: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime_sec: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime_sec: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [2]u32 = .{ 0, 0 },

    comptime {
        std.debug.assert(@sizeOf(LinuxStatAArch64) == 128);
        std.debug.assert(@offsetOf(LinuxStatAArch64, "st_mode") == 16);
        std.debug.assert(@offsetOf(LinuxStatAArch64, "st_size") == 48);
    }
};
```

---

## 5. Verification Gates & Acceptance Criteria

1. **Tier 0 Guardrails:** `check_hal_boundary.py`, `check_specs.sh` (Phase 1 `20/20`, Phase 2 `20/20`), `check_ascii_integrity.py`, `check_license_guardrails.py`, `gen_syscall_matrix.py --check`.
2. **Tier 1 Host Tests:** `zig build test --summary all` passes (`51/51` tests passed, 0 leaks).
3. **Tier 2 AArch64 QEMU `virt` (`bash scripts/verify_qemu.sh TASK-040 60`):**
   * Compiles `src/user/aarch64_musl_test.c` via `zig cc -target aarch64-linux-musl -static -Os -s` at test runtime.
   * Builds `zig-out/bin/tinux-aarch64` (`-Darch=aarch64`) and boots `qemu-system-aarch64 -machine virt,gic-version=2 -cpu cortex-a57`.
   * Verifies EL1 boot, DTB RAM discovery, 4-level MMU, GICv2 + Generic Timer ticks, VirtIO-MMIO block R/W (`/dev/vda` Sector 0 marker `TINUX_AARCH64_VIRTIO_MMIO_OK`), `/proc/hal` (`arch: aarch64`, `irq_controller: gicv2`), `aarch64-linux-musl` `[AARCH64_S1]`..`[AARCH64_S5]`, `[AARCH64_MUSL] ALL_TESTS_PASS`, and `[TINUX_TEST] PASS: TASK-040` with exit code `0`.
4. **x86_64 Regression Check:** Confirm existing `x86_64` milestones remain 100% intact.
