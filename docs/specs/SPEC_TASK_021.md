# Tinux Implementation Specification: TASK-021

> **Document Status:** APPROVED FOR BUILDER EXECUTION
> * **Architect (Structure & Harness):** AI System Architect
> * **Auditor (Low-Level & ABI Contract):** AI Code Auditor
> * **Target Builder:** Autonomous AI Builder Agent
> * **Prerequisite:** `TASK-020` Passed (`./scripts/verify_qemu.sh TASK-020 10` == Exit Code 0)

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Implement the requirements adhering strictly to these rules:

1. **No Architectural Improvisation:**
   Migrate the Tinux toolchain, `build.zig`, kernel sources, userland test tools, host boundary suites, CI workflow, and regression baseline strictly to **Zig `0.17.1`** without changing Phase 1 runtime behavior or Linux x86_64 ABI semantics.
2. **Configurer / Maker Purity in `build.zig`:**
   Do not perform filesystem mutations (such as creating or deleting `.cache/` files) inside `build.zig`'s configure phase (`pub fn build`). Use `b.createModule(...)`, `b.addOptions()`, and `b.addWriteFiles()` lazy paths so Zig `0.17.1` configurer/maker caching works cleanly.
3. **Strict Zig `0.17.1` Freestanding Idioms:**
   Follow Section 1 ("Zig Idiom Cheat Sheet") exclusively. Zero `callconv(.C)` / `callconv(.Naked)`, zero string clobbers (`::: "memory"`), and zero legacy `pub fn panic(...)` declarations may remain.
4. **3-Strike Escalation Protocol (Halt on 3rd Failure):**
   * If compilation, `zig build test`, or `./scripts/verify_qemu.sh` fails **3 consecutive times**, halt speculative fixes.
   * Run `./scripts/triage_crash.py --out ESCALATION_REPORT.md` and complete the Section 7 escalation report template.
5. **Design-Doc-First & Original Implementation Gate:**
   * Verify `docs/architecture/PHASE2_ARCHITECTURE.md` is present and reviewed before modifying code.
   * Implement strictly from scratch using only the normative public specifications in Section 2.1.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Zig 0.13 Legacy) | Required (Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| C ABI calling convention | `callconv(.C)` | `callconv(.c)` |
| Naked calling convention | `callconv(.Naked)` | `callconv(.naked)` |
| Custom panic handler | `pub fn panic(msg, trace, ret) noreturn` | `pub const panic = std.debug.FullPanic(panicFn);` |
| Inline asm clobbers | `::: "memory"` / `::: "rcx", "r11", "memory"` | `::: .{ .memory = true }` / `::: .{ .rcx = true, .r11 = true, .memory = true }` |
| Build executable root | `b.addExecutable(.{ .root_source_file = ... })` | `b.addExecutable(.{ .root_module = b.createModule(...) })` |
| Build options module | Writing `.cache/*.zig` in `build.zig` | `b.addOptions()` + `mod.addOptions("task_config", opts)` |
| Generated fallback files | `cwd.createFile(...)` in `build.zig` | `b.addWriteFiles()` returning `std.Build.LazyPath` |
| Allocator `VTable` | `@hasField(..., "remap")` bridge | Native `std.mem.Alignment` + `.remap` in `std.mem.Allocator.VTable` |
| Host stdout / buffered I/O | `std.io.getStdOut().writer()` | `std.debug.print` or explicit stack-buffered `std.Io.Writer` (`try out.flush()`) |
| Bit cast | Unchecked `@bitCast` across layouts | Audit all `@bitCast` calls for `0.17.1` array/vector/int rules |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Type & enum reflection | `std.meta.fields` / `.ErrorSet` | `@typeInfo(E).@"enum"` (`field_names`, `field_values`) / `.error_set` |
| Memory search / print / RNG | `std.mem.indexOf*` / `std.fmt.bufPrintZ` / `std.rand` | `std.mem.find*` / `std.mem.printSentinel(..., 0)` / `std.Random` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-021`
* **Title:** `Zig 0.17.1 Toolchain Migration, Configurer/Maker-Safe build.zig Overhaul, Host Unit Test Harness, and Full CI/Regression Refresh`
* **Target Subsystem:** `build`, `arch/x86_64`, `mm`, `drivers`, `fs`, `net`, `proc`, `syscall`, `user`, `tools`, `ci`
* **Roadmap Reference:** `docs/ROADMAP_PHASE2.md` (Stage A)
* **Target Files to Create / Modify:**
  * `build.zig` (Modify: Zig `0.17.1` `root_module` graph, `b.addOptions()`, `b.addWriteFiles()` lazy fallbacks, and new `zig build test` host unit test step)
  * `src/host_tests.zig` (Create: host unit test entry covering ABI structs, VMM math, VFS path resolution, CPIO, netstack checksums, and errno round-trips)
  * `src/main.zig` (Modify: `std.debug.FullPanic`, `@typeInfo(TaskId).@"enum"`, `callconv(.c)`)
  * `src/arch/x86_64/apic.zig`, `idt.zig`, `io.zig`, `syscall.zig`, `gdt.zig` (Modify: `callconv(.c)` and struct-syntax `asm volatile` clobbers)
  * `src/mm/vmm.zig`, `src/mm/heap.zig` (Modify: struct-syntax `asm volatile` clobbers; native `std.mem.Alignment` + `.remap` in `heap.zig`)
  * `src/drivers/serial.zig`, `timer.zig`, `tty.zig`, `virtio_blk.zig`, `virtio_net.zig`, `pci.zig` (Modify: struct-syntax `asm volatile` clobbers and Zig `0.17.1` compatibility)
  * `src/syscall/dispatch.zig` (Modify: `callconv(.c)` and `@bitCast` audit)
  * `src/fs/*.zig`, `src/net/*.zig`, `src/proc/*.zig`, `src/uapi/errno.zig` (Modify as needed for Zig `0.17.1` compilation and inline host `test` blocks)
  * `src/user/*.zig` (Modify: `callconv(.Naked)` -> `callconv(.naked)`, `callconv(.C)` -> `callconv(.c)`, inline asm clobber structs)
  * `tools/*.zig` (Modify: migrate `std.io.getStdOut().writer()` and `@bitCast`/inline asm idioms to Zig `0.17.1`)
  * `scripts/preflight_check.sh`, `scripts/verify_qemu.sh` (Modify: align calling-convention probes cleanly with Zig `0.17.1` `.c`/`.naked`)
  * `.github/workflows/ci.yml` (Modify: upgrade `mlugg/setup-zig` from `0.13.0` to `0.17.1`, add `zig build test` step)
  * `README.md` (Modify: update Zig prerequisite version to `0.17.1`, preserving trademark disclaimer verbatim)
  * `REGRESSION_REPORT.md` (Modify: re-run full 20-milestone regression suite at `TASK-020` baseline under Zig `0.17.1` and record all 20 passing results)
* **Read-Only Reference Files:**
  * `docs/architecture/PHASE2_ARCHITECTURE.md`
  * `docs/ROADMAP_PHASE2.md`
  * `linker.ld`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Created: defines Zig `0.17.1` build graph design, configurer/maker separation, `zig build test` host verification tier, and required freestanding Zig `0.17.1` idioms)
* **Normative Public Specifications:**
  * Zig `0.17.1` Language Reference, Standard Library Reference (`std.Build`, `std.Io`, `std.debug.FullPanic`, `std.mem.Allocator`), and Release Notes (`0.14.0` .. `0.17.1`)
  * System V AMD64 ABI & ELF64 Executable Format Specification
  * Xen PVH Direct Boot Specification (`XEN_ELFNOTE_PHYS32_ENTRY`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, or any external OS repository.

---

## 3. Zig 0.13.0 -> 0.17.1 Migration Contract (AI Audited)

### 3.1 Breaking-Change Audit Matrix

| Area | Zig `0.13.0` Code in Repo | Required Zig `0.17.1` Contract | Affected Files |
| :--- | :--- | :--- | :--- |
| **Build Configurer Purity** | `std.fs.cwd().createFile(".cache/...")` inside `build()` | Zero cwd file writes during configure. Use `b.addOptions()` for `task_config` and `b.addWriteFiles()` (`wf.add(...)`) for fallback `initramfs` / `init_test` modules. | `build.zig` |
| **Build Module Graph** | `b.addExecutable(.{ .root_source_file = ... })` | `b.addExecutable(.{ .name = "tinux", .root_module = kernel_mod, .use_llvm = true, .use_lld = true })` (LLD evaluates GNU `linker.ld` symbols `__kernel_end` and `.note.Xen` in `Debug`). | `build.zig` |
| **Build Artifacts & Entry** | `kernel.addAssemblyFile(...)`, `kernel.entry` | Attach assembly via `kernel_mod.addAssemblyFile(...)` (or `kernel.addAssemblyFile(...)` per Zig 0.17.1 `Compile` API) and preserve `kernel.entry = .{ .symbol_name = "_start32" }` and `kernel.setLinkerScript(b.path("linker.ld"))`. | `build.zig` |
| **Calling Conventions** | `callconv(.C)` and `callconv(.Naked)` | Lowercase `callconv(.c)` and `callconv(.naked)` across all kernel exports, syscalls, ISRs, AP entry, and userland `_start` stubs. | `src/main.zig`, `src/arch/x86_64/*.zig`, `src/syscall/dispatch.zig`, `src/user/*.zig` |
| **Custom Panic Handler** | `pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn` | `pub const panic = std.debug.FullPanic(tinuxPanic);` where `fn tinuxPanic(msg: []const u8, first_trace_addr: ?usize) noreturn`. | `src/main.zig` |
| **Inline Assembly Clobbers** | `::: "memory"` or `: "rcx", "r11", "memory"` | Struct syntax `::: .{ .memory = true }` or `: .{ .rcx = true, .r11 = true, .memory = true }`. Audit every `asm volatile` in kernel and user tests. | `src/arch/x86_64/*.zig`, `src/mm/vmm.zig`, `src/drivers/*.zig`, `src/user/*.zig` |
| **Allocator VTable** | Conditional `@hasField(VTable, "remap")` bridge | Unconditional Zig `0.17.1` `std.mem.Allocator.VTable` using `std.mem.Alignment` and `.remap = remapFn`. | `src/mm/heap.zig` |
| **`@bitCast` & Builtins** | `@bitCast` on syscall args (`usize <-> isize`) & `@import("builtin")` | Verify every `@bitCast` has identical bit width and valid types under `0.17.1`; remove any deprecated `@import("builtin")` usages. | `src/syscall/dispatch.zig`, `src/syscall/strace.zig`, `src/user/*.zig` |
| **Array Repeat & Reflection** | `[_]T{v} ** N`, `std.meta.fields`, `.ErrorSet` | Use `@splat(v)` / `@as([N]T, @splat(v))`, `@typeInfo(E).@"enum"`, and `.error_set`. | `src/**/*.zig`, `tools/*.zig` |
| **Stdlib Renames & I/O** | `std.mem.indexOf*`, `bufPrintZ`, `std.rand`, `std.io.getStdOut().writer()` | Use `std.mem.find*`, `std.mem.printSentinel(..., 0)`, `std.Random`, and `std.debug.print` / explicit buffered `std.Io.Writer`. | `src/**/*.zig`, `tools/*.zig` |
| **Debug Stack Framing** | 32 KiB task / 16 KiB syscall stacks and struct value copies (`PageTable`, `Socket`) | Size `KERNEL_STACK_SIZE = 65536` and `default_syscall_stack = 65536` for unoptimized LLVM 22 `-O Debug` frames; use byte-slice `@memcpy` in `vmm.getOrCreateNextTable` and pointer capture `|*s|` in `net.socket.isDgramReady`. | `src/proc/task.zig`, `src/arch/x86_64/syscall.zig`, `src/mm/vmm.zig`, `src/net/socket.zig` |

### 3.2 Optional Build Parameters Preserved for Harnesses

`scripts/verify_qemu.sh` and `scripts/run_regression.sh` invoke `zig build` and override `.cache/initramfs.cpio` / `.cache/init_test.elf`. `build.zig` MUST continue supporting:
* `-Dtask=TASK-0XX` (default `"TASK-006"`) via `b.option([]const u8, "task", ...)`.
* `-Dinitramfs=<path>` (LazyPath optional override; defaults to `.cache/initramfs.cpio` if present on disk as a build input via `b.path(".cache/initramfs.cpio")` when `-Duse-cache-initramfs=true` or checks via safe `LazyPath`, OR better: let scripts pass `-Dinitramfs=...` / check how `b.addWriteFiles()` avoids configure-time `cwd.createFile`!).
  * Specifically: if `.cache/initramfs.cpio` does not exist, `build.zig` uses `wf.add("initramfs.cpio", empty_cpio)` from `b.addWriteFiles()` instead of writing into `.cache/`; if `-Dinitramfs` is supplied (or `.cache/initramfs.cpio` already exists as a read-only input), `initramfs_mod` embeds the provided `LazyPath`. No file is ever created or deleted in the workspace by `build.zig`.

---

## 4. Exact Data Structures & Signatures

### 4.1 `build.zig` Target Layout (Zig `0.17.1`)

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const optimize = b.standardOptimizeOption(.{});

    const task_str = b.option([]const u8, "task", "Milestone task to run (default: TASK-006)") orelse "TASK-006";
    const task_opts = b.addOptions();
    task_opts.addOption([]const u8, "task", task_str);

    const initramfs_opt = b.option(std.Build.LazyPath, "initramfs", "Optional initramfs.cpio path");
    const init_test_opt = b.option(std.Build.LazyPath, "init_test", "Optional init_test.elf path");

    // Generate fallback artifacts purely inside Zig's build cache via WriteFiles (maker-safe)
    const wf = b.addWriteFiles();
    const empty_cpio =
        "07070100000000000000000000000000000000000000010000000000000000" ++
        "00000000000000000000000000000000000000000000000b00000000TRAILER!!!\x00\x00\x00\x00";
    const dummy_elf = [_]u8{
        0x7F, 'E',  'L',  'F',  2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        2,    0,    62,   0,    1, 0, 0, 0, 0, 0x10, 0x40, 0, 0, 0, 0, 0,
        64,   0,    0,    0,    0, 0, 0, 0, 0, 0,    0,    0, 0, 0, 0, 0,
        0,    0,    0,    0,    64, 0, 56, 0, 0, 0,   0,    0, 0, 0, 0, 0,
    };

    const initramfs_file = initramfs_opt orelse wf.add("initramfs.cpio", empty_cpio);
    const init_test_file = init_test_opt orelse wf.add("init_test.elf", &dummy_elf);
    const initramfs_zig = wf.add("initramfs.zig", "pub const data: []const u8 = @embedFile(\"initramfs_bin\");\n");
    const init_test_zig = wf.add("init_test.zig", "pub const data: []const u8 = @embedFile(\"init_test_bin\");\n");

    const initramfs_mod = b.createModule(.{ .root_source_file = initramfs_zig });
    initramfs_mod.addAnonymousImport("initramfs_bin", .{ .root_source_file = initramfs_file });

    const init_test_mod = b.createModule(.{ .root_source_file = init_test_zig });
    init_test_mod.addAnonymousImport("init_test_bin", .{ .root_source_file = init_test_file });

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = .kernel,
    });
    kernel_mod.addOptions("task_config", task_opts);
    kernel_mod.addImport("initramfs", initramfs_mod);
    kernel_mod.addImport("init_test", init_test_mod);
    kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/boot.S"));
    kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/syscall_entry.S"));
    kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/isr.S"));
    kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/ap_trampoline.S"));

    const kernel = b.addExecutable(.{
        .name = "tinux",
        .root_module = kernel_mod,
        .use_llvm = true,
        .use_lld = true,
    });
    kernel.setLinkerScript(b.path("linker.ld"));
    kernel.entry = .{ .symbol_name = "_start32" };
    b.installArtifact(kernel);

    // Host unit test step (runs arch-independent ABI, VFS, ELF, CPIO, netstack tests on host)
    const test_step = b.step("test", "Run host-side kernel module unit tests");
    // Attach unit test modules for uapi/errno, proc/elf, fs/cpio, net/netstack, etc.
    _ = test_step;
}
```

> Note: Confirm exact `std.Build` method names (`addAssemblyFile` on `Module` vs `Compile`, `b.pathExists` if checking `.cache/` compatibility for `scripts/verify_qemu.sh`) against the installed Zig `0.17.1` standard library during Step 1 of implementation.

### 4.2 `src/main.zig` Panic Handler & `src/mm/heap.zig` VTable

```zig
// src/main.zig
fn tinuxPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    serial.print("\n[TINUX_PANIC] {s}\n", .{msg});
    io.qemuExitFailure();
}

pub const panic = std.debug.FullPanic(tinuxPanic);
```

```zig
// src/mm/heap.zig
fn allocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    return kmallocAligned(len, alignment.toByteUnits());
}

fn resizeFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = buf; _ = alignment; _ = new_len; _ = ret_addr;
    return false;
}

fn remapFn(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = memory; _ = alignment; _ = new_len; _ = ret_addr;
    return null;
}

fn freeFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = alignment; _ = ret_addr;
    kfree(buf.ptr);
}
```

---

## 5. Step-by-Step Implementation Logic & State Transitions

1. **Step 1: Verify & Switch Toolchain to Zig `0.17.1`**
   - Confirm `zig version` outputs `0.17.1`.
   - Update `.github/workflows/ci.yml` (`version: 0.17.1`) and `README.md` prerequisite note (leaving the trademark disclaimer untouched).
2. **Step 2: Overhaul `build.zig` & Add Host Unit Tests**
   - Migrate `build.zig` to `b.createModule`, `b.addOptions`, and `b.addWriteFiles()`.
   - Preserve compatibility with `scripts/verify_qemu.sh` (pass `-Dinitramfs=...` / `-Dinit_test=...` from `verify_qemu.sh` or conditionally read `.cache/` if present without ever writing to `.cache/` during `build.zig`).
   - Wire `zig build test` to run native host unit tests across pure modules (`src/uapi/errno.zig`, `src/proc/elf.zig`, `src/fs/cpio.zig`, `src/net/netstack.zig`, `src/mm/vmm.zig` index math). Guard `comptime` `std.testing.refAllDecls` in `src/main.zig` if needed so freestanding-only symbols do not break host tests.
3. **Step 3: Migrate Kernel & Arch Modules to Zig `0.17.1`**
   - Update `callconv(.C)` -> `callconv(.c)`, `pub const panic = std.debug.FullPanic(...)`, inline assembly clobbers `::: .{ .memory = true }`, and `heap.zig` `Allocator.VTable`.
   - Audit `@bitCast` and `@import("builtin")` usages in `src/syscall/dispatch.zig` and `src/syscall/strace.zig`.
   - Build all milestone variants: `zig build`, `zig build -Dtask=TASK-012`, `zig build -Dtask=TASK-016`, `zig build -Dtask=TASK-020`.
4. **Step 4: Migrate Userland Test Binaries, Host Boundary Tools & Scripts**
   - Update `src/user/*.zig` (`callconv(.naked)`, `callconv(.c)`, `::: .{ .rcx = true, .r11 = true, .memory = true }`).
   - Update `tools/*.zig` (`std.Io` explicit buffered writer with `.flush()`).
   - Update `scripts/preflight_check.sh` and `scripts/verify_qemu.sh` so Zig `0.17.1` syntax is treated as primary (removing legacy `0.13` `.C`/`.Naked` fallback workarounds).
5. **Step 5: Run Full Regression & Refresh `REGRESSION_REPORT.md`**
   - Execute `bash scripts/run_regression.sh` (plus individual `verify_qemu.sh TASK-001` .. `TASK-020` checks) and update `REGRESSION_REPORT.md` to confirm `20/20` Phase 1 milestones pass under Zig `0.17.1`.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig version
zig build
zig build -Dtask=TASK-012
zig build -Dtask=TASK-020
zig build test
bash scripts/verify_qemu.sh TASK-001 15
bash scripts/verify_qemu.sh TASK-006 15
bash scripts/verify_qemu.sh TASK-012 15
bash scripts/verify_qemu.sh TASK-016 15
bash scripts/verify_qemu.sh TASK-020 15
bash scripts/run_regression.sh
```

### 6.2 Expected Output (Pass Criteria)

* `zig version` reports `0.17.1`.
* `check_license_guardrails.py`, `check_ascii_integrity.py`, and `check_specs.sh` all exit `0`.
* `zig build`, `zig build -Dtask=TASK-012`, `zig build -Dtask=TASK-020`, and `zig build test` exit `0` with zero warnings and zero errors.
* All Phase 1 QEMU verifications (`TASK-001` .. `TASK-020`) emit `[TINUX_TEST] PASS: TASK-0XX` and `[HARNESS] SUCCESS: TASK-0XX verified cleanly!` with zero `#PF` / `#GP` / `#DF` exceptions or kernel panics.
* `REGRESSION_REPORT.md` is updated showing `TASK-020` baseline `20/20` PASS under Zig `0.17.1`.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If compilation, `zig build test`, or QEMU verification fails 3 consecutive times, halt immediately, run `./scripts/triage_crash.py --out ESCALATION_REPORT.md`, and record:

```markdown
# Escalation Report: TASK-021

## 1. Failure Summary
* **Failed Stage:** [zig build / zig build test / verify_qemu.sh TASK-0XX / run_regression.sh]
* **Zig Version & Target:** [zig version output]
* **Attempt History:**
  * Attempt 1: [Changes attempted and observed compiler/QEMU output]
  * Attempt 2: [Changes attempted and observed compiler/QEMU output]
  * Attempt 3: [Changes attempted and observed compiler/QEMU output]

## 2. Exact Error / Serial Log Output
```text
[Compiler error output or last 50 lines of QEMU serial log]
```

## 3. Current Code Diff
```diff
[Relevant git diff]
```

## 4. Suspected Root Cause (For AI Architect / Auditor Review)
* [Hypothesis on Zig 0.17.1 API change, inline asm constraint, or build.zig lazy path behavior]
```
