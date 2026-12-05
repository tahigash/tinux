#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Tinux Specification Readiness & Design-Doc-First Gate (Phase 1 & Phase 2+)
# Validates:
#   1. Phase 1 specs (TASK-001 .. TASK-020): existence, >30 lines, no
#      STATUS: PLACEHOLDER, no stray clipboard markers, pure 7-bit ASCII.
#   2. Phase 2 master docs: docs/ROADMAP_PHASE2.md and
#      docs/architecture/PHASE2_ARCHITECTURE.md.
#   3. Phase 2+ specs (TASK-021+): all standard checks PLUS mandatory
#      Section 2.1 Design Document & Originality Provenance, existing
#      docs/architecture/*.md design doc links, normative public specs, and
#      original implementation attestation.
# ==============================================================================

PYTHON_BIN=""
for cand in python python3 py; do
    if "$cand" -c 'import sys' >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done

is_pure_ascii() {
    local file="$1"
    if [ -n "$PYTHON_BIN" ]; then
        "$PYTHON_BIN" -c '
import sys
with open(sys.argv[1], "rb") as f:
    data = f.read()
sys.exit(1 if any(b > 127 for b in data) else 0)
' "$file" >/dev/null 2>&1
        return $?
    else
        local non_ascii_count
        non_ascii_count=$(LC_ALL=C tr -d '\000-\177' < "$file" | wc -c | tr -d ' ')
        [ "$non_ascii_count" -eq 0 ]
        return $?
    fi
}

check_common_doc() {
    local file="$1"
    if [ ! -f "$file" ]; then
        echo "  [PENDING] $file (file missing)"
        return 1
    fi

    local line_count
    line_count=$(wc -l < "$file" | tr -d ' ')
    if [ "$line_count" -le 30 ]; then
        echo "  [PENDING] $file (fewer than 30 lines: $line_count lines)"
        return 1
    fi

    if grep -q "STATUS: PLACEHOLDER" "$file"; then
        echo "  [PENDING] $file (contains STATUS: PLACEHOLDER)"
        return 1
    fi

    if grep -qE "^[0-9]+[[:space:]]+---" "$file"; then
        echo "  [PENDING] $file (contains clipboard marker '^[0-9]+ ---')"
        return 1
    fi

    if ! is_pure_ascii "$file"; then
        echo "  [PENDING] $file (contains non-ASCII or non-7-bit characters)"
        return 1
    fi

    return 0
}

echo "Checking Tinux Phase 1 specification readiness (TASK-001 .. TASK-020)..."
PHASE1_READY=0
PHASE1_TOTAL=20

for num in $(seq -f "%03g" 1 "$PHASE1_TOTAL"); do
    FILE="docs/specs/SPEC_TASK_${num}.md"
    if check_common_doc "$FILE"; then
        echo "  [READY]   $FILE"
        PHASE1_READY=$((PHASE1_READY + 1))
    fi
done

echo "Phase 1 Summary: ${PHASE1_READY}/${PHASE1_TOTAL} specifications ready."
echo ""
echo "Checking Tinux Phase 2 governance & Design-Doc-First gate (TASK-021+)..."

PHASE2_FAIL=0

for GOV_DOC in "docs/ROADMAP_PHASE2.md" "docs/architecture/PHASE2_ARCHITECTURE.md"; do
    if check_common_doc "$GOV_DOC"; then
        echo "  [READY]   $GOV_DOC"
    else
        PHASE2_FAIL=1
    fi
done

if [ ! -f "docs/specs/SPEC_TASK_021.md" ]; then
    echo "  [PENDING] docs/specs/SPEC_TASK_021.md (required starter Phase 2 spec missing)"
    PHASE2_FAIL=1
fi

PHASE2_READY=0
PHASE2_TOTAL=0

for FILE in docs/specs/SPEC_TASK_*.md; do
    [ -e "$FILE" ] || continue
    BASE=$(basename "$FILE")
    TASK_NUM=$(echo "$BASE" | sed -nE 's/^SPEC_TASK_0*([0-9]+)\.md$/\1/p')
    if [ -z "$TASK_NUM" ] || [ "$TASK_NUM" -lt 21 ]; then
        continue
    fi

    PHASE2_TOTAL=$((PHASE2_TOTAL + 1))

    if ! check_common_doc "$FILE"; then
        PHASE2_FAIL=1
        continue
    fi

    if ! grep -q "2\.1 Design Document & Originality Provenance" "$FILE"; then
        echo "  [PENDING] $FILE (missing Section '2.1 Design Document & Originality Provenance')"
        PHASE2_FAIL=1
        continue
    fi

    SEC21_BODY=$(awk '/^### 2\.1 Design Document & Originality Provenance/{flag=1; next} /^(---|## )/{flag=0} flag{print}' "$FILE")

    if ! printf '%s\n' "$SEC21_BODY" | grep -q "Normative Public Specifications:"; then
        echo "  [PENDING] $FILE (Section 2.1 missing 'Normative Public Specifications:')"
        PHASE2_FAIL=1
        continue
    fi

    if ! printf '%s\n' "$SEC21_BODY" | grep -q "Original Implementation Attestation:"; then
        echo "  [PENDING] $FILE (Section 2.1 missing 'Original Implementation Attestation:')"
        PHASE2_FAIL=1
        continue
    fi

    ARCH_REFS=$(printf '%s\n' "$SEC21_BODY" | grep -oE 'docs/architecture/[A-Za-z0-9_.-]+\.md' | sort -u || true)
    if [ -z "$ARCH_REFS" ]; then
        echo "  [PENDING] $FILE (Section 2.1 must reference at least one docs/architecture/*.md design doc)"
        PHASE2_FAIL=1
        continue
    fi

    REF_FAIL=0
    for ARCH_DOC in $ARCH_REFS; do
        if [ ! -f "$ARCH_DOC" ]; then
            echo "  [PENDING] $FILE (referenced design doc '$ARCH_DOC' does not exist)"
            REF_FAIL=1
        elif ! check_common_doc "$ARCH_DOC" >/dev/null; then
            echo "  [PENDING] $FILE (referenced design doc '$ARCH_DOC' failed doc quality/ASCII check)"
            REF_FAIL=1
        fi
    done

    if [ "$REF_FAIL" -ne 0 ]; then
        PHASE2_FAIL=1
        continue
    fi

    echo "  [READY]   $FILE (Design-Doc-First & Originality gate passed)"
    PHASE2_READY=$((PHASE2_READY + 1))
done

echo "Phase 2 Summary: ${PHASE2_READY}/${PHASE2_TOTAL} specifications ready."

if [ "$PHASE1_READY" -eq "$PHASE1_TOTAL" ] && [ "$PHASE2_FAIL" -eq 0 ] && [ "$PHASE2_TOTAL" -ge 1 ]; then
    exit 0
else
    exit 1
fi
