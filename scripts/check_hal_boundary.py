#!/usr/bin/env python3
# Copyright (c) 2026 Tinux Project Developers
# Dual-licensed under MIT or Apache-2.0
# Enforces Framekernel Layer 1 HAL isolation: zero direct arch/* imports and zero raw inline asm
# in kernel source files outside src/arch/ and src/user/.

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "src"

DIRECT_ARCH_RE = re.compile(r'@import\s*\(\s*"[^"]*arch/(?:x86_64|aarch64)/')
RAW_ASM_RE = re.compile(r'\basm\s+(?:volatile\s*)?\(')


def strip_comments(line: str) -> str:
    in_str = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_str:
            escaped = True
            continue
        if ch == '"':
            in_str = not in_str
            continue
        if not in_str and line[idx : idx + 2] == "//":
            return line[:idx]
    return line


def main() -> int:
    violations = []
    scanned = 0

    for path in sorted(SRC_DIR.rglob("*.zig")):
        rel = path.relative_to(ROOT).as_posix()
        if rel.startswith("src/arch/") or rel.startswith("src/user/"):
            continue
        scanned += 1
        text = path.read_text(encoding="utf-8")
        for lineno, raw_line in enumerate(text.splitlines(), start=1):
            code = strip_comments(raw_line)
            if not code.strip():
                continue
            if DIRECT_ARCH_RE.search(code):
                violations.append(f"{rel}:{lineno}: direct arch backend import ({raw_line.strip()})")
            if RAW_ASM_RE.search(code):
                violations.append(f"{rel}:{lineno}: raw inline asm outside src/arch/ ({raw_line.strip()})")

    if violations:
        print(f"[FAIL] HAL boundary check found {len(violations)} violation(s):", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1

    print(f"[PASS] HAL boundary verified: 0 direct arch/* imports and 0 raw inline asm outside src/arch/ ({scanned} files scanned).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
