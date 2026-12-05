## Description

<!-- Provide a concise description of the changes made and the motivation behind them. -->

---

## Licensing & Provenance Checklist

Please confirm that your changes strictly adhere to Tinux licensing and originality standards:

- [ ] **No External Code Copying / Zero GPL Contamination:** This pull request contains NO source code, comments, or adaptations copied from the Linux kernel, GNU tools, BusyBox, any GPL-licensed project, or any external OS repository. All code is written completely from scratch in Zig from normative public specifications.
- [ ] **Design-Doc-First Gate:** For every new feature or architectural change, the corresponding design document in `docs/architecture/*.md` has been created or updated and referenced in `docs/specs/SPEC_TASK_0XX.md` (`### 2.1 Design Document & Originality Provenance`).
- [ ] **No Compiled Binary Blobs:** No binary artifacts (`.elf`, `.bin`, `.so`, `.o`, `.cpio`, `.tar`, `.exe`) are committed or tracked in git.
- [ ] **Signed-off-by (DCO):** All commits include a Developer Certificate of Origin sign-off (`git commit -s`).
- [ ] **Dual Licensing:** I agree that this contribution is submitted under the project's dual license (**MIT OR Apache-2.0**).

---

## Quality & Verification Checklist

- [ ] `python scripts/check_license_guardrails.py` passed with 0 violations.
- [ ] `python scripts/check_ascii_integrity.py` passed cleanly.
- [ ] `bash scripts/check_specs.sh` passed with all specifications READY (including Design-Doc-First & Originality checks).
- [ ] `zig build` (and `zig build test` in Phase 2+) passed with zero errors and zero warnings.
- [ ] Relevant QEMU tests (`scripts/verify_qemu.sh <TASK>`) passed with exit code 0.
- [ ] All code and documentation conforms strictly to 7-bit ASCII (`ord <= 127`).
