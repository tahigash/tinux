#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Tinux AArch64 QEMU virt Verification Harness (TASK-040)
# Cross-compiles clean-sheet aarch64-linux-musl test ELF at test runtime,
# builds Tinux with -Darch=aarch64, boots qemu-system-aarch64 -machine virt,
# and verifies serial markers plus VirtIO-MMIO /dev/vda Sector 0 persistence.
# ==============================================================================

TIMEOUT_SEC="${1:-60}"
MEM_ARG="${TINUX_QEMU_MEM:-256M}"
LOG_FILE="/tmp/tinux_qemu_TASK-040.log"
DISK_IMG="/tmp/tinux_disk_TASK-040.img"
CPIO_DIR=".cache/initramfs_aarch64"
CPIO_FILE=".cache/initramfs_aarch64.cpio"
KERNEL_BIN="zig-out/bin/tinux-aarch64"

PYTHON_BIN=""
for cand in python python3 py; do
    if "$cand" -c 'import sys' >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done
if [[ -z "$PYTHON_BIN" ]]; then
    echo "[AARCH64_HARNESS] FAIL: python interpreter not found." >&2
    exit 1
fi

if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
    for cand_dir in "/c/Users/takashi/bin/qemu" "/c/Program Files/qemu" "$HOME/bin/qemu" "/c/qemu"; do
        if [[ -f "$cand_dir/qemu-system-aarch64.exe" ]] || [[ -f "$cand_dir/qemu-system-aarch64" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

if ! command -v zig >/dev/null 2>&1; then
    for cand_dir in "/c/Users/takashi/bin/zig-x86_64-windows-0.17.1" "/c/Users/takashi/bin" "$HOME/bin/zig-x86_64-windows-0.17.1"; do
        if [[ -f "$cand_dir/zig.exe" ]] || [[ -f "$cand_dir/zig" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

"$PYTHON_BIN" scripts/check_license_guardrails.py
"$PYTHON_BIN" scripts/check_hal_boundary.py

rm -rf "$CPIO_DIR"
mkdir -p "$CPIO_DIR/bin" "$CPIO_DIR/etc" "$CPIO_DIR/tmp"
printf "tinux-aarch64\n" > "$CPIO_DIR/etc/hostname"

echo "[AARCH64_HARNESS] Compiling aarch64-linux-musl test ELF via zig cc..."
zig cc -target aarch64-linux-musl -static -Os -s \
    src/user/aarch64_musl_test.c \
    -o "$CPIO_DIR/bin/aarch64_musl_test"

echo "[AARCH64_HARNESS] Packing initramfs_aarch64.cpio..."
"$PYTHON_BIN" tools/cpio_writer.py "$CPIO_DIR" "$CPIO_FILE"

echo "[AARCH64_HARNESS] Building Tinux kernel (-Darch=aarch64 -Dtask=TASK-040)..."
zig build -Darch=aarch64 -Dtask=TASK-040 "-Dinitramfs=$CPIO_FILE"

"$PYTHON_BIN" tools/ext2_image.py create "$DISK_IMG" --size-mb 4 --block-size 4096
QEMU_DISK_IMG="$DISK_IMG"
if command -v cygpath >/dev/null 2>&1; then
    QEMU_DISK_IMG=$(cygpath -m "$DISK_IMG")
fi

echo "[AARCH64_HARNESS] Booting qemu-system-aarch64 (-machine virt,gic-version=2, mem=${MEM_ARG})..."
set +e
timeout "$TIMEOUT_SEC" qemu-system-aarch64 \
    -machine virt,gic-version=2 \
    -cpu cortex-a57 \
    -m "$MEM_ARG" \
    -nographic \
    -no-reboot \
    -serial stdio \
    -monitor none \
    -semihosting-config enable=on,target=native \
    -global virtio-mmio.force-legacy=off \
    -kernel "$KERNEL_BIN" \
    -drive "file=${QEMU_DISK_IMG},format=raw,if=none,id=drv0" \
    -device virtio-blk-device,drive=drv0 \
    > "$LOG_FILE" 2>&1
QEMU_EXIT=$?
set -e

cat "$LOG_FILE"
if [ "$QEMU_EXIT" -ne 0 ]; then
    echo "[AARCH64_HARNESS] FAIL: Unexpected QEMU exit code $QEMU_EXIT (expected 0)." >&2
    exit 1
fi

for marker in \
    "\[TINUX_TEST\] START: TASK-040" \
    "\[TINUX_AARCH64\] Booted QEMU virt EL1h" \
    "\[TINUX_DTB\] Memory @ 0x40000000" \
    "\[TINUX_HAL\] Architecture HAL initialized \(arch=aarch64" \
    "\[TINUX_AARCH64_MMU\] 4-level TTBR0/TTBR1 HHDM active" \
    "\[TINUX_AARCH64_TIMER\] GICv2" \
    "\[TINUX_AARCH64_VIRTIO\] VirtIO-MMIO blk slot=" \
    "\[AARCH64_S1\] uname=Linux/aarch64" \
    "\[AARCH64_S2\] brk malloc & mmap/mprotect/munmap OK" \
    "\[AARCH64_S3\] /proc/hal gicv2 & /tmp/a64_file.txt OK" \
    "\[AARCH64_S4\] clock_gettime monotonic nanosleep & getrandom OK" \
    "\[AARCH64_S5\] /dev/vda VirtIO-MMIO block R/W persistence OK" \
    "\[AARCH64_MUSL\] ALL_TESTS_PASS" \
    "\[TINUX_TEST\] PASS: TASK-040"; do
    if ! grep -qE "$marker" "$LOG_FILE"; then
        echo "[AARCH64_HARNESS] FAIL: Missing expected marker '$marker' in serial log." >&2
        exit 1
    fi
done

if ! head -c 64 "$DISK_IMG" | grep -q "TINUX_AARCH64_VIRTIO_MMIO_OK"; then
    echo "[AARCH64_HARNESS] FAIL: Host disk image Sector 0 missing TINUX_AARCH64_VIRTIO_MMIO_OK marker." >&2
    exit 1
fi

echo "[HARNESS] SUCCESS: TASK-040 (AArch64 QEMU virt + aarch64-linux-musl) verified cleanly!"
exit 0
