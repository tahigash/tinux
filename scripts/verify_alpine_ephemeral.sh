#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Tinux Tier 3 Ephemeral Unmodified Alpine Linux Minirootfs Harness (TASK-038)
# Downloads official Alpine minirootfs strictly into /tmp/tinux_alpine_XXXXXX,
# overlays clean-sheet dynamic musl ELF + DSO compiled via zig cc, boots Tinux
# against unmodified /lib/ld-musl-x86_64.so.1 + dynamic BusyBox in QEMU, and
# wipes all temporary /tmp/ artifacts on EXIT.
# ==============================================================================

ALPINE_TARBALL=""
TIMEOUT_SEC=60

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tarball)
            ALPINE_TARBALL="$2"
            shift 2
            ;;
        --timeout)
            TIMEOUT_SEC="$2"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--tarball <path/to/alpine-minirootfs.tar.gz>] [--timeout <sec>]" >&2
            exit 1
            ;;
    esac
done

PYTHON_BIN=""
for cand in python python3 py; do
    if "$cand" -c 'import sys' >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done
if [[ -z "$PYTHON_BIN" ]]; then
    echo "[TIER3_ALPINE] ERROR: python interpreter not found." >&2
    exit 1
fi

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    for cand_dir in "/c/Users/takashi/bin/qemu" "/c/Program Files/qemu" "$HOME/bin/qemu" "/c/qemu"; do
        if [[ -f "$cand_dir/qemu-system-x86_64.exe" ]] || [[ -f "$cand_dir/qemu-system-x86_64" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

if ! command -v zig >/dev/null 2>&1; then
    for cand_dir in \
        "/c/Users/takashi/bin/zig-x86_64-windows-0.17.1" \
        "/c/Users/takashi/bin" \
        "$HOME/bin/zig-x86_64-windows-0.17.1"; do
        if [[ -f "$cand_dir/zig.exe" ]] || [[ -f "$cand_dir/zig" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

WORK_DIR=$(mktemp -d /tmp/tinux_alpine_XXXXXX)
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

TARBALL_PATH="$WORK_DIR/alpine-minirootfs.tar.gz"
if [[ -n "$ALPINE_TARBALL" ]]; then
    cp "$ALPINE_TARBALL" "$TARBALL_PATH"
else
    META_URL="https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/x86_64/latest-releases.yaml"
    echo "[TIER3_ALPINE] Querying latest Alpine x86_64 minirootfs metadata..."
    META_FILE="$WORK_DIR/latest-releases.yaml"
    if ! curl -fsSL --max-time 20 "$META_URL" -o "$META_FILE"; then
        echo "[TIER3_ALPINE] FAIL: Could not reach Alpine CDN ($META_URL)." >&2
        exit 1
    fi
    MINI_FILE=$("$PYTHON_BIN" - "$META_FILE" << 'PY_EOF'
import re, sys
txt = open(sys.argv[1], "r", encoding="utf-8", errors="ignore").read()
m = re.findall(r"alpine-minirootfs-[0-9.]+-x86_64\.tar\.gz", txt)
print(m[0] if m else "")
PY_EOF
)
    if [[ -z "$MINI_FILE" ]]; then
        echo "[TIER3_ALPINE] FAIL: Could not find alpine-minirootfs tarball in metadata." >&2
        exit 1
    fi
    DL_URL="https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/x86_64/${MINI_FILE}"
    echo "[TIER3_ALPINE] Downloading ${MINI_FILE} strictly into ${WORK_DIR}..."
    curl -fsSL --max-time 60 "$DL_URL" -o "$TARBALL_PATH"
fi

echo "[TIER3_ALPINE] Compiling clean-sheet dynamic musl ELF + DSO overlay via zig cc..."
mkdir -p "$WORK_DIR/overlay/bin" "$WORK_DIR/overlay/lib" "$WORK_DIR/overlay/etc"
zig cc -target x86_64-linux-musl -shared -fPIC -Os -s \
    "src/user/alpine_dyn_lib.c" \
    -o "$WORK_DIR/overlay/lib/libtinux_dyn.so"
zig cc -target x86_64-linux-musl -fPIE -pie -Os -s \
    "src/user/alpine_dyn_app.c" \
    -L"$WORK_DIR/overlay/lib" -ltinux_dyn -Wl,-rpath,/lib \
    -o "$WORK_DIR/overlay/bin/alpine_dyn_test"
printf "nameserver 10.0.3.3\n" > "$WORK_DIR/overlay/etc/resolv.conf"
printf "127.0.0.1\tlocalhost\n10.0.3.20\ttinux\n" > "$WORK_DIR/overlay/etc/hosts"

echo "[TIER3_ALPINE] Packing ephemeral CPIO initramfs (without host NTFS symlinks)..."
"$PYTHON_BIN" tools/cpio_writer.py --from-tar-gz "$TARBALL_PATH" \
    --overlay "$WORK_DIR/overlay" \
    --trim-alpine \
    "$WORK_DIR/alpine_initramfs.cpio"

if [[ -f "src/user/init_test.zig" ]]; then
    zig build-exe src/user/init_test.zig -target x86_64-linux-none -O ReleaseSmall -fno-PIE \
        "-femit-bin=${WORK_DIR}/init_test.elf" >/dev/null 2>&1 || true
fi

BUILD_ARGS=(-Dtask=TASK-038 "-Dinitramfs=$WORK_DIR/alpine_initramfs.cpio")
if [[ -f "$WORK_DIR/init_test.elf" ]]; then
    BUILD_ARGS+=("-Dinit_test=$WORK_DIR/init_test.elf")
fi

echo "[TIER3_ALPINE] Building Tinux kernel with ephemeral Alpine rootfs..."
zig build "${BUILD_ARGS[@]}"

DISK_IMG="$WORK_DIR/alpine_disk.img"
"$PYTHON_BIN" tools/ext2_image.py create "$DISK_IMG" --size-mb 8 --block-size 4096
QEMU_DISK_IMG="$DISK_IMG"
if command -v cygpath >/dev/null 2>&1; then
    QEMU_DISK_IMG=$(cygpath -m "$DISK_IMG")
fi

QEMU_LOG="$WORK_DIR/alpine_qemu.log"
echo "[TIER3_ALPINE] Booting QEMU against unmodified Alpine /bin/sh + ld-musl-x86_64.so.1..."
set +e
(
    sleep 2.5
    "$PYTHON_BIN" - << 'EOF'
import os, sys, time
time.sleep(2.5)
commands = [
    "uname -a\n",
    "/bin/busybox --help | head -n 1\n",
    "ls -la /lib/ld-musl-x86_64.so.1 /bin/sh /etc/alpine-release\n",
    "cat /etc/alpine-release\n",
    "echo \"alpine musl pipe ok\" | grep -o musl | wc -c\n",
    "awk 'BEGIN { printf(\"awk_sum=%d\\n\", 19+23) }'\n",
    "echo \"hello world\" | sed 's/world/tinux/'\n",
    "cat /sys/kernel/osrelease\n",
    "/bin/alpine_dyn_test\n",
    "echo \"[TINUX_ALPINE_TIER3_DONE]\"\n",
    "exit 0\n",
]
for idx, cmd in enumerate(commands):
    try:
        for ch in cmd:
            sys.stdout.write(ch)
            sys.stdout.flush()
            time.sleep(0.002)
        time.sleep(2.5 if idx == 8 else 0.45)
    except (BrokenPipeError, OSError):
        os._exit(0)
os._exit(0)
EOF
    sleep 3
) | timeout "$TIMEOUT_SEC" qemu-system-x86_64 \
    -kernel zig-out/bin/tinux \
    -m 256M \
    -smp 2 \
    -cpu qemu64,+smep,+smap \
    -nographic \
    -no-reboot \
    -serial stdio \
    -monitor none \
    -device isa-debug-exit,iobase=0xf4,iosize=0x04 \
    -drive "file=${QEMU_DISK_IMG},format=raw,if=none,id=drv0" \
    -device "virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off" \
    -netdev "user,id=net0,net=10.0.3.0/24,dhcpstart=10.0.3.20,host=10.0.3.2,dns=10.0.3.3" \
    -device "virtio-net-pci,netdev=net0,disable-legacy=on,disable-modern=off" \
    > "$QEMU_LOG" 2>&1
QEMU_EXIT=$?
set -e

cat "$QEMU_LOG"
if [ "$QEMU_EXIT" -ne 33 ]; then
    echo "[TIER3_ALPINE] FAIL: Unexpected QEMU exit code $QEMU_EXIT (expected 33)." >&2
    exit 1
fi

for marker in \
    "BusyBox" \
    "6\.6\.0-tinux" \
    "awk_sum=42" \
    "hello tinux" \
    "\[ALPINE_DYN\] dyn_sum=42 tag=tinux-alpine-musl-dso-v1" \
    "\[TINUX_ALPINE_DYN\] ALL_TESTS_PASS" \
    "\[TINUX_ALPINE_TIER3_DONE\]" \
    "\[TINUX_TEST\] PASS: TASK-038"; do
    if ! grep -qE "$marker" "$QEMU_LOG"; then
        echo "[TIER3_ALPINE] FAIL: Missing expected marker '$marker' in serial log." >&2
        exit 1
    fi
done

"$PYTHON_BIN" scripts/check_license_guardrails.py
echo "[TIER3_ALPINE] SUCCESS: Unmodified Alpine Linux minirootfs & dynamic musl DSO verified cleanly!"
exit 0
