# Tinux Implementation Specification Template (Architect-Builder Pattern)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Fill out the blueprint draft based on kernel architecture and subsystem boundaries.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit Linux ABI compatibility, memory layouts, lock ordering, and register contracts.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Ingest the audited specification, implement the code, and run the automated QEMU verification loop.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (e.g. 0.10..0.13 era built-ins in Phase 2+). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every struct exchanged with Linux user space must include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build` or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded speculative patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt execution for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Before implementing any Phase 2+ feature (`TASK-021`+), verify that the corresponding architecture design document(s) listed in Section 2.1 under `docs/architecture/` have been created or updated.
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero code, comments, or headers may be copied or adapted from Linux, GNU, BusyBox, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1 for Phase 2+)

Use only modern Zig `0.17.1` syntax for Phase 2+ (`TASK-021`+; Phase 1 `TASK-001..020` targeted Zig `0.13.0`):

| Operation | Prohibited (Deprecated) | Required (Modern Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| Bit cast | `@bitCast(DestType, val)` | `@as(DestType, @bitCast(val))` (audit array/vector casts) |
| Alignment cast | `@alignCast(4096, ptr)` | `@as(*align(4096) T, @alignCast(ptr))` |
| Enum to integer | `@enumToInt(e)` | `@intFromEnum(e)` |
| Integer to enum | `@intToEnum(MyEnum, i)` | `@as(MyEnum, @enumFromInt(i))` |
| C ABI struct | `struct { ... }` (undefined layout) | `extern struct { ... }` |
| Packed struct | Manual bit shifts | `packed struct(u64) { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Custom panic handler | `pub fn panic(msg, trace, ret) noreturn` | `pub const panic = std.debug.FullPanic(panicFn);` |
| Inline assembly clobbers | `::: "memory"` / `::: "rcx", "r11"` | `::: .{ .memory = true }` / `::: .{ .rcx = true, .r11 = true }` |
| Build executable module | `b.addExecutable(.{ .root_source_file = ... })` | `b.addExecutable(.{ .root_module = b.createModule(...) })` |
| Custom allocator vtable | `ptr_align: u8` without `remap` | `ptr_align: std.mem.Alignment` + `.remap` in `Allocator.VTable` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` / `std.AutoHashMapUnmanaged` |
| Branch hints & state dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s) { continue :sw next; }` |
| Buffered streaming I/O | Legacy `std.io.GenericWriter` | Explicit caller-buffered `std.Io.Writer` / `std.Io.Reader` patterns |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Type & enum reflection | `std.meta.fields` / `.ErrorSet` | `@typeInfo(E).@"enum"` (`field_names`, `field_values`) / `.error_set` |
| Memory search & print | `std.mem.indexOf*` / `std.fmt.bufPrintZ` / `std.rand` | `std.mem.find*` / `std.mem.printSentinel(..., 0)` / `std.Random` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-[ID]` (e.g. `TASK-022`)
* **Title:** `[Task Title]` (e.g. `sys_mmap Anonymous Private Mapping Implementation`)
* **Subsystem:** `[mm / vfs / proc / syscall / arch / net / security]`
* **Target Files to Create/Modify:**
  * `src/mm/vmm.zig` (Modify)
  * `src/personality/linux/sys_mm.zig` (Modify)
* **Read-Only Reference Files:**
  * `src/mm/pmm.zig`
  * `src/uapi/errno.zig`

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/[DOC_NAME].md` (Created / Updated: brief summary of design updates)
* **Normative Public Specifications:**
  * [List only public standards, RFCs, hardware manuals, and ABI specs -- e.g., Intel SDM Vol. 3, POSIX.1-2024, RFC 9293, OASIS VirtIO 1.2]
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, GNU, BusyBox, or any external OS repository.

---

## 3. Linux ABI & UAPI Contract (Audited)

Strict interface contract required for binary compatibility with Linux binaries (musl/glibc).

### 3.1 System Call Numbers & Signatures (x86_64)

| Syscall | Number | Arg 0 (`rdi`) | Arg 1 (`rsi`) | Arg 2 (`rdx`) | Arg 3 (`r10`) | Arg 4 (`r8`) | Arg 5 (`r9`) | Return (`rax`) |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `sys_[name]` | `[num]` | `[type]` | `[type]` | `[type]` | `[type]` | `[type]` | `[type]` | `isize` |

### 3.2 Error Return Values (Negative `Errno`)

Evaluate conditions top-to-bottom and return negative error codes (`-@as(isize, @intFromEnum(Errno.XXX))`):

1. **`-EINVAL` (22):** Arguments are malformed or invalid (e.g. unaligned address or length is zero).
2. **`-ENOMEM` (12):** Virtual address space exhausted or physical frame allocation failed.
3. **`-EFAULT` (14):** User-space pointer references non-user memory above canonical boundary (`0x0000_7fff_ffff_ffff`).

---

## 4. Exact Data Structures & Signatures

Builder must implement the exact signatures below without changing struct layout or field order:

```zig
const std = @import("std");
const uapi = @import("../uapi/linux.zig");
const Errno = @import("../uapi/errno.zig").Errno;

pub const LinuxStructName = extern struct {
    field_a: u64,
    field_b: u32,
    _pad0: u32 = 0,

    comptime {
        // Guarantee 100% alignment and layout parity with Linux x86_64 ABI
        std.debug.assert(@sizeOf(LinuxStructName) == 16);
        std.debug.assert(@offsetOf(LinuxStructName, "field_b") == 8);
    }
};

pub fn targetFunction(
    task: *Task,
    arg1: usize,
    arg2: usize,
) Errno!usize {
    // Builder implements body according to Section 5
}
```

---

## 5. Step-by-Step Implementation Logic & State Transitions

1. **Step 1: Input Validation & Alignment**
   - Validate user pointer bounds and check required alignments.
2. **Step 2: Lock Acquisition (Lock Ordering Rule)**
   - Lock acquisition order: `[Lock A] -> [Lock B]` to prevent deadlocks.
   - Always place `defer lock.release();` immediately after acquisition.
3. **Step 3: Core State Mutation**
   - Update page tables, task descriptors, or virtual filesystem nodes.
4. **Step 4: Rollback on Partial Failure (`errdefer`)**
   - Use `errdefer` to unwind intermediate allocations if any step fails.
5. **Step 5: Return Value Formatting**
   - Return success result or cast negative error code to `isize` in dispatcher.

---

## 6. Verification Harness & Pass Criteria

### 6.1 Verification Command

```bash
zig build test-unit && ./scripts/verify_qemu.sh --test-case=[test_name] --timeout=5
```

### 6.2 Expected Output (Pass Criteria)

* `zig build` finishes with zero warnings and zero errors.
* QEMU serial output contains expected markers and exits with code `0`:
  ```text
  [TINUX_TEST] START: [test_name]
  [TINUX_TEST] PASS: [test_name]
  ```
* Zero Page Faults (`#PF`), General Protection Faults (`#GP`), or Kernel Panics.

---

## 7. Escalation Report Template (On 3rd Consecutive Failure)

If the build or QEMU test fails 3 consecutive times, stop immediately and output `ESCALATION_REPORT.md`:

```markdown
# Escalation Report: [Task ID]

## 1. Failure Summary
* **Failed Stage:** [Compile Error / QEMU Boot Hang / Kernel Panic / Syscall Return Mismatch]
* **Attempt History:**
  * Attempt 1: [Changes made and observed result]
  * Attempt 2: [Changes made and observed result]
  * Attempt 3: [Changes made and observed result]

## 2. Exact Error / Serial Log Output
```text
[Compiler error or last 50 lines of QEMU serial log / register dump (RIP, CR2, RSP)]
```

## 3. Current Code Diff
```diff
[Relevant source code changes or git diff]
```

## 4. Suspected Root Cause (For Architect Review)
* [Hypothesis on specification ambiguity, hardware edge cases, or register clobbers]
```
