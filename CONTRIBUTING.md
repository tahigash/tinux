# Contributing to Tinux

Thank you for your interest in contributing to **Tinux**!

Tinux is an independent, from-scratch, Linux ABI-compatible x86_64 operating system kernel written in Zig. Because of our from-scratch design and hybrid permissive licensing, all contributors must strictly adhere to the following principles.

---

## 1. Original Implementation & Licensing Principles

Tinux is distributed under a permissive dual license (**MIT OR Apache-2.0**). To protect the project, users, and contributors from intellectual property and copyright contamination:

1. **Zero External Code Reuse or Copying:**
   - **DO NOT** copy, paste, adapt, or transcribe source code, header definitions, or comments from the Linux kernel, GNU tools, BusyBox, any GPL/AGPL-licensed project, or **any external OS or kernel repository** (regardless of license).
   - Architectural inspiration from modern kernels or runtimes must be documented conceptually in design docs and implemented completely from scratch in Zig based solely on public specifications (such as POSIX standards, Linux man-pages, IETF RFCs, OSDev/hardware datasheets, Intel SDM, ARM ARM, OASIS VirtIO, Ext2 disk format, and FUSE wire protocol).

2. **No Proprietary Decompilations:**
   - Do not submit code derived from reverse engineering proprietary operating systems or copyrighted disassembly.

3. **No Compiled Binary Blobs:**
   - The repository tracks zero binary executables, object files, or pre-built archives. All test binaries and filesystem images must be built dynamically from source.
   - Any pull request introducing binary files (`.elf`, `.bin`, `.o`, `.so`, `.cpio`, `.tar`, `.exe`) will be automatically rejected by our CI guardrails.

4. **Mandatory Design-Doc-First Policy:**
   - Before adding any new feature, driver, syscall family, or subsystem, contributors MUST create a new design document under `docs/architecture/` or update the relevant existing `docs/architecture/*.md` specification.
   - Every Phase 2+ task specification (`docs/specs/SPEC_TASK_0XX.md`, `TASK-021`+) MUST reference its corresponding `docs/architecture/*.md` design document(s) and normative public specifications under `### 2.1 Design Document & Originality Provenance`.

---

## 2. Developer Certificate of Origin (DCO)

To certify that your contribution is your original work and conforms to these licensing principles, we require all commits to include a **Signed-off-by** line.

Use the `-s` or `--signoff` flag when committing:

```bash
git commit -s -m "feat(subsystem): descriptive summary of changes"
```

This adds a sign-off footer to your commit message:

```text
Signed-off-by: Your Name <your.email@example.com>
```

By signing off, you certify under the [Developer Certificate of Origin 1.1](https://developercertificate.org/) that you have the right to submit the work under Tinux's dual license (MIT OR Apache-2.0).

---

## 3. Coding and Quality Standards

1. **Target Toolchain:**
   - Phase 1 baseline (`TASK-001`..`TASK-020`): Zig `0.13.0` (`-target x86_64-freestanding-none`).
   - Phase 2 target (`TASK-021`+): Zig `0.17.1` (migrated in `TASK-021`, targeting `x86_64-freestanding-none` and `aarch64-freestanding-none` in `TASK-039`..`TASK-040`).

2. **Pure 7-Bit ASCII Standard:**
   - All source code, specifications, and documentation must contain strictly 7-bit ASCII characters (`ord <= 127`).
   - Do not use non-ASCII punctuation, smart quotes, or non-English docstrings.

3. **Linux ABI Verification:**
   - All structs exchanged with Linux userland must include compile-time layout and size assertions (`@sizeOf` and `@offsetOf`).

---

## 4. Local Verification Workflow

Before submitting a Pull Request, run the local quality, design-doc, and license checks:

```bash
# 1. License and binary guardrail verification
python scripts/check_license_guardrails.py

# 2. Pure 7-bit ASCII integrity check
python scripts/check_ascii_integrity.py

# 3. Specification, Design-Doc-First & Originality provenance check
bash scripts/check_specs.sh

# 4. Compile kernel across configurations (and host unit tests in Phase 2+)
zig build
zig build -Dtask=TASK-012
zig build -Dtask=TASK-020

# 5. Run automated QEMU verification
bash scripts/verify_qemu.sh TASK-012 10
bash scripts/verify_qemu.sh TASK-016 10
```

Confirm that all checks report `PASS` with exit code `0`.

---

## 5. Pull Request Guidelines

1. **Target Branch:** All pull requests should target the `main` branch.
2. **Atomic Commits:** Keep commits focused, well-documented, and signed off (`-s`).
3. **PR Description:** Complete the checklist in `.github/pull_request_template.md`.
4. **CI Passing:** All status checks in GitHub Actions must pass before a pull request can be merged.
