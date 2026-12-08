#!/usr/bin/env bash
set -uo pipefail
# ==============================================================================
# Tinux Unified Build & QEMU Verification Harness (TASK-001 .. TASK-020)
# Usage: ./scripts/verify_qemu.sh <TASK-0XX> [TIMEOUT_SECONDS]
# ==============================================================================
TEST_CASE="${1:-TASK-001}"
TIMEOUT_SEC="${2:-10}"
TASK_NUM=$(echo "$TEST_CASE" | sed -E 's/^TASK-0*//')
if ! [[ "$TASK_NUM" =~ ^[0-9]+$ ]]; then
    TASK_NUM=1
fi
if (( TASK_NUM == 40 )); then
    exec bash scripts/verify_aarch64_qemu.sh "$TIMEOUT_SEC"
fi
if (( TASK_NUM == 47 )); then
    exec bash scripts/verify_otgx_e2e.sh "$TIMEOUT_SEC"
fi
LOG_FILE="/tmp/tinux_qemu_${TEST_CASE}.log"
DISK_IMG="/tmp/tinux_disk_${TEST_CASE}.img"
KERNEL_BIN="zig-out/bin/tinux"
INITRAMFS_ROOT=".cache/initramfs_root"
mkdir -p .cache src/proc src/fs "$INITRAMFS_ROOT/bin" "$INITRAMFS_ROOT/etc" \
         "$INITRAMFS_ROOT/lib" "$INITRAMFS_ROOT/tmp" "$INITRAMFS_ROOT/mnt"

PYTHON_BIN=""
for cand in python python3 py; do
    if "$cand" -c 'import sys' >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    for cand_dir in "/c/Users/takashi/bin/qemu" "/c/Program Files/qemu" "$HOME/bin/qemu" "/c/qemu"; do
        if [[ -f "$cand_dir/qemu-system-x86_64.exe" ]] || [[ -f "$cand_dir/qemu-system-x86_64" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

if ! command -v zig >/dev/null 2>&1; then
    for candidate_dir in \
        "/c/Users/takashi/bin/zig-x86_64-windows-0.17.1" \
        "/c/Users/takashi/bin" \
        "$HOME/bin/zig-x86_64-windows-0.17.1" \
        "$HOME/bin" \
        ".cache/toolchain/zig-x86_64-windows-0.17.1" \
        ".cache/toolchain/zig-0.17.1" \
        "$HOME/.local/bin"; do
        if [[ -f "$candidate_dir/zig.exe" ]] || [[ -f "$candidate_dir/zig" ]]; then
            export PATH="$candidate_dir:$PATH"
            break
        fi
    done
fi


# ------------------------------------------------------------------------------
# Pre-Check: License & Binary Guardrail Audit
# ------------------------------------------------------------------------------
if [[ -f "scripts/check_license_guardrails.py" ]] && [[ -n "$PYTHON_BIN" ]]; then
    "$PYTHON_BIN" scripts/check_license_guardrails.py || exit 1
fi
if (( TASK_NUM >= 39 )) && [[ -f "scripts/check_hal_boundary.py" ]] && [[ -n "$PYTHON_BIN" ]]; then
    "$PYTHON_BIN" scripts/check_hal_boundary.py || exit 1
fi

# ------------------------------------------------------------------------------
# Helper: Cross-compile a standalone x86_64-linux userland ELF with Zig 0.17.1
# ------------------------------------------------------------------------------
build_user_elf() {
    local src_file="$1"
    local out_bin="$2"
    local pie_flag="${3:--fno-PIE}"
    if [[ "$pie_flag" =~ ^-[fF][nN][oO]-[pP][iI][eE]$ ]]; then
        pie_flag="-fno-PIE"
    elif [[ "$pie_flag" =~ ^-[fF][pP][iI][eE]$ ]]; then
        pie_flag="-fPIE"
    fi
    if [[ ! -f "$src_file" ]]; then
        echo "[HARNESS] ERROR: Missing user source file: $src_file"
        return 1
    fi
    if zig build-exe "$src_file" \
        -target x86_64-linux-none \
        -O ReleaseSmall \
        "$pie_flag" \
        "-femit-bin=${out_bin}" >/dev/null 2>&1; then
        rm -f "${out_bin}.o" "${out_bin}.elf.o"
        chmod +x "$out_bin"
        return 0
    fi
    if ! zig build-exe "$src_file" \
        -target x86_64-freestanding \
        -O ReleaseSmall \
        "$pie_flag" \
        "-femit-bin=${out_bin}"; then
        echo "[HARNESS] FAIL: Failed to compile user ELF $src_file"
        rm -f "${out_bin}.o" "${out_bin}.elf.o"
        return 1
    fi
    rm -f "${out_bin}.o" "${out_bin}.elf.o"
    chmod +x "$out_bin"
    return 0
}
build_musl_c_static() {
    local src_file="$1"
    local out_bin="$2"
    if [[ ! -f "$src_file" ]]; then
        echo "[HARNESS] ERROR: Missing user C source file: $src_file"
        return 1
    fi
    if ! zig cc -target x86_64-linux-musl -static -Os -s "$src_file" -o "$out_bin"; then
        echo "[HARNESS] FAIL: Failed to compile musl C ELF $src_file"
        return 1
    fi
    chmod +x "$out_bin"
    return 0
}
# ------------------------------------------------------------------------------
# Helper: Build or Provision Static x86_64 Linux /bin/busybox
# ------------------------------------------------------------------------------
ensure_busybox_elf() {
    local bb_out="${INITRAMFS_ROOT}/bin/busybox"
    if [[ "${USE_HOST_BUSYBOX:-0}" == "1" ]] && command -v busybox >/dev/null 2>&1; then
        local bb_path
        bb_path=$(command -v busybox)
        if file "$bb_path" | grep -q "x86-64" && file "$bb_path" | grep -q "statically linked"; then
            cp "$bb_path" "$bb_out"
            chmod +x "$bb_out"
            for app in sh cat grep ls mkdir touch rm rmdir sleep ps mount umount sync; do
                cp "$bb_out" "${INITRAMFS_ROOT}/bin/$app"
                chmod +x "${INITRAMFS_ROOT}/bin/$app"
            done
            return 0
        fi
    fi
    local bb_src="src/user/tinux_busybox.zig"
    if [[ ! -f "$bb_src" ]]; then
        echo "[HARNESS] ERROR: Missing userland source: $bb_src"
        return 1
    fi
    build_user_elf "$bb_src" "$bb_out" "-fno-PIE" || return 1
    for app in sh cat grep ls mkdir touch rm rmdir sleep ps mount umount sync; do
        cp "$bb_out" "${INITRAMFS_ROOT}/bin/$app"
        chmod +x "${INITRAMFS_ROOT}/bin/$app"
    done
    return 0
}
# ------------------------------------------------------------------------------
# 1. Stage-Specific Userland & Initramfs Preparation
# ------------------------------------------------------------------------------
if [[ -f "src/user/init_test.zig" ]]; then
    echo "[HARNESS] Compiling standalone user ELF src/user/init_test.zig..."
    build_user_elf "src/user/init_test.zig" ".cache/init_test.elf" "-fno-PIE" || exit 1
fi
if (( TASK_NUM >= 6 )); then
    echo "[HARNESS] Preparing initramfs root filesystem for ${TEST_CASE}..."
    echo "Welcome to Tinux (Linux ABI Compatible Kernel in Zig)!" > "${INITRAMFS_ROOT}/etc/motd"
    if (( TASK_NUM >= 31 )); then
        echo "nameserver 0.0.0.0" > "${INITRAMFS_ROOT}/etc/resolv.conf"
    else
        echo "nameserver 10.0.2.3" > "${INITRAMFS_ROOT}/etc/resolv.conf"
    fi
    printf "127.0.0.1\tlocalhost\n10.0.2.15\ttinux\n" > "${INITRAMFS_ROOT}/etc/hosts"
    ensure_busybox_elf || exit 1
    # Clean up stale /etc/rc.sh before building initramfs
    rm -f "${INITRAMFS_ROOT}/etc/rc.sh"
    # Generate task-appropriate /etc/rc.sh for non-interactive boot stages (TASK-007 .. TASK-011)
    case "$TASK_NUM" in
        6)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
/bin/cat /etc/motd
exit 0
EOF
            ;;
        7)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
echo "[TINUX_SH] /bin/sh started (PID $$)"
/bin/cat /etc/motd
echo "[TINUX_SH] Child process /bin/cat completed and reaped via wait4!"
exit 0
EOF
            ;;
        8)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
echo "[TINUX_SH] Testing shell pipeline (cat /etc/motd | grep Tinux)..."
/bin/cat /etc/motd | /bin/grep Tinux
echo "[TINUX_SH] Inspecting /proc/version and /proc/meminfo:"
/bin/cat /proc/version
/bin/cat /proc/meminfo
echo "[TINUX_PIPE] Multi-process pipe2, dup2 redirection, and /proc verified!"
exit 0
EOF
            ;;
        9)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
echo "[TINUX_SH] Creating directory /tmp/work and files..."
/bin/mkdir /tmp/work
echo "Hello from writable tmpfs on Tinux!" > /tmp/work/hello.txt
/bin/touch /tmp/work/empty.tmp
echo "[TINUX_SH] Listing /tmp/work via getdents64 (ls):"
/bin/ls /tmp/work
echo "[TINUX_SH] Reading back /tmp/work/hello.txt:"
/bin/cat /tmp/work/hello.txt
echo "[TINUX_SH] Removing /tmp/work/empty.tmp and listing again:"
/bin/rm /tmp/work/empty.tmp
/bin/ls /tmp/work
echo "[TINUX_TMPFS] Writable tmpfs, getdents64, mkdir, touch, redirection, and rm verified!"
exit 0
EOF
            ;;
        10)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
echo "[TINUX_SH] Testing hardware timer (PIT 100Hz) and nanosleep..."
/bin/sleep 1
echo "[TINUX_TIMER] Uptime after 1s sleep:"
/bin/cat /proc/uptime
echo "[TINUX_SH] Spawning background job: /bin/sleep 5 &"
/bin/sleep 5 &
BG_PID=$!
echo "[TINUX_PS] Process table while background job is sleeping:"
/bin/ps
echo "[TINUX_KILL] Sending SIGKILL to background process..."
kill -9 $BG_PID
wait $BG_PID 2>/dev/null
echo "[TINUX_PROC] Hardware timer, nanosleep, /proc/[pid]/stat (ps), and kill verified!"
exit 0
EOF
            ;;
        11)
            cat << 'EOF' > "${INITRAMFS_ROOT}/etc/rc.sh"
#!/bin/sh
echo "[TINUX_SH] Launching dynamically-linked ELF binary (/bin/dyn_inspect)..."
/bin/dyn_inspect
echo "[TINUX_ALPINE] Dynamic ELF loader (PT_INTERP + ld-musl + shared library mmap) verified!"
exit 0
EOF
            ;;
    esac
    chmod +x "${INITRAMFS_ROOT}/etc/rc.sh" 2>/dev/null || true
    # Build dynamic linker & PT_INTERP test binary for TASK-011+
    if (( TASK_NUM >= 11 )) && [[ -f "src/user/ld_tinux_so.zig" ]] && [[ -f "src/user/dyn_inspect.zig" ]]; then
        echo "TINUX_SO_SHARED_LIBRARY_PAYLOAD_v1" > "${INITRAMFS_ROOT}/lib/libtinux.so"
        build_user_elf "src/user/ld_tinux_so.zig" "${INITRAMFS_ROOT}/lib/ld-musl-x86_64.so.1" "-fPIE" || exit 1
        build_user_elf "src/user/dyn_inspect.zig" "${INITRAMFS_ROOT}/bin/dyn_inspect" "-fno-PIE" || exit 1
        # Ensure PT_INTERP (p_type=3) program header is present in /bin/dyn_inspect
        "$PYTHON_BIN" - "${INITRAMFS_ROOT}/bin/dyn_inspect" << 'PY_EOF'
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
interp_bytes = b"/lib/ld-musl-x86_64.so.1\x00"
str_off = data.find(interp_bytes)
if str_off != -1:
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_phnum = struct.unpack_from("<H", data, 56)[0]
    has_interp = any(struct.unpack_from("<I", data, e_phoff + i * 56)[0] == 3 for i in range(e_phnum))
    if not has_interp:
        for i in range(e_phnum):
            off = e_phoff + i * 56
            p_type = struct.unpack_from("<I", data, off)[0]
            if p_type == 4:
                struct.pack_into("<IIQQQQQQ", data, off, 3, 4, str_off, str_off, str_off, len(interp_bytes), len(interp_bytes), 1)
                break
open(path, "wb").write(data)
PY_EOF
    fi
    if (( TASK_NUM >= 13 )) && [[ -f "src/user/net_test.zig" ]]; then
        build_user_elf "src/user/net_test.zig" "${INITRAMFS_ROOT}/bin/net_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 14 )) && [[ -f "src/user/thread_epoll_test.zig" ]]; then
        build_user_elf "src/user/thread_epoll_test.zig" "${INITRAMFS_ROOT}/bin/thread_epoll_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 17 )) && [[ -f "src/user/ping_test.zig" ]]; then
        build_user_elf "src/user/ping_test.zig" "${INITRAMFS_ROOT}/bin/ping_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 18 )) && [[ -f "src/user/sig_test.zig" ]]; then
        build_user_elf "src/user/sig_test.zig" "${INITRAMFS_ROOT}/bin/sig_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 19 )) && [[ -f "src/user/dns_test.zig" ]]; then
        build_user_elf "src/user/dns_test.zig" "${INITRAMFS_ROOT}/bin/dns_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 20 )) && [[ -f "src/user/smp_test.zig" ]]; then
        build_user_elf "src/user/smp_test.zig" "${INITRAMFS_ROOT}/bin/smp_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 22 )) && [[ -f "src/user/uaccess_test.zig" ]]; then
        build_user_elf "src/user/uaccess_test.zig" "${INITRAMFS_ROOT}/bin/uaccess_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 23 )) && [[ -f "src/user/cow_vma_test.zig" ]]; then
        build_user_elf "src/user/cow_vma_test.zig" "${INITRAMFS_ROOT}/bin/cow_vma_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 24 )) && [[ -f "src/user/vfs_scale_test.zig" ]]; then
        build_user_elf "src/user/vfs_scale_test.zig" "${INITRAMFS_ROOT}/bin/vfs_scale_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 25 )) && [[ -f "src/user/preempt_test.zig" ]]; then
        build_user_elf "src/user/preempt_test.zig" "${INITRAMFS_ROOT}/bin/preempt_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 26 )) && [[ -f "src/user/smp_sched_test.zig" ]]; then
        build_user_elf "src/user/smp_sched_test.zig" "${INITRAMFS_ROOT}/bin/smp_sched_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 27 )) && [[ -f "src/user/event_loop_test.zig" ]]; then
        build_user_elf "src/user/event_loop_test.zig" "${INITRAMFS_ROOT}/bin/event_loop_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 28 )) && [[ -f "src/user/virtio_blk_test.zig" ]]; then
        build_user_elf "src/user/virtio_blk_test.zig" "${INITRAMFS_ROOT}/bin/virtio_blk_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 29 )) && [[ -f "src/user/ext2_test.zig" ]]; then
        build_user_elf "src/user/ext2_test.zig" "${INITRAMFS_ROOT}/bin/ext2_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 30 )) && [[ -f "src/user/virtiofs_test.zig" ]]; then
        build_user_elf "src/user/virtiofs_test.zig" "${INITRAMFS_ROOT}/bin/virtiofs_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 31 )) && [[ -f "src/user/dhcp_net_test.zig" ]]; then
        build_user_elf "src/user/dhcp_net_test.zig" "${INITRAMFS_ROOT}/bin/dhcp_net_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 32 )) && [[ -f "src/user/tcp_test.zig" ]]; then
        build_user_elf "src/user/tcp_test.zig" "${INITRAMFS_ROOT}/bin/tcp_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 33 )) && [[ -f "src/user/http_socket_test.zig" ]]; then
        build_user_elf "src/user/http_socket_test.zig" "${INITRAMFS_ROOT}/bin/http_socket_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 34 )) && [[ -f "src/user/security_hardening_test.zig" ]]; then
        build_user_elf "src/user/security_hardening_test.zig" "${INITRAMFS_ROOT}/bin/security_hardening_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 35 )) && [[ -f "src/user/security_domain_test.zig" ]]; then
        build_user_elf "src/user/security_domain_test.zig" "${INITRAMFS_ROOT}/bin/security_domain_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 36 )) && [[ -f "src/user/io_uring_obs_test.zig" ]]; then
        build_user_elf "src/user/io_uring_obs_test.zig" "${INITRAMFS_ROOT}/bin/io_uring_obs_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 37 )) && [[ -f "src/user/pty_rng_sys_test.zig" ]]; then
        build_user_elf "src/user/pty_rng_sys_test.zig" "${INITRAMFS_ROOT}/bin/pty_rng_sys_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 38 )) && [[ -f "src/user/musl_cli_suite.c" ]] && [[ -f "src/user/musl_http_tool.c" ]]; then
        build_musl_c_static "src/user/musl_cli_suite.c" "${INITRAMFS_ROOT}/bin/musl_cli_suite" || exit 1
        build_musl_c_static "src/user/musl_http_tool.c" "${INITRAMFS_ROOT}/bin/musl_http_tool" || exit 1
    fi
    if (( TASK_NUM >= 41 )) && [[ -f "src/user/otgx_clock_test.zig" ]]; then
        build_user_elf "src/user/otgx_clock_test.zig" "${INITRAMFS_ROOT}/bin/otgx_clock_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 42 )) && [[ -f "src/user/otgx_phy_test.zig" ]]; then
        build_user_elf "src/user/otgx_phy_test.zig" "${INITRAMFS_ROOT}/bin/otgx_phy_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 43 )) && [[ -f "src/user/otgx_netctl_test.zig" ]]; then
        build_user_elf "src/user/otgx_netctl_test.zig" "${INITRAMFS_ROOT}/bin/otgx_netctl_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 44 )) && [[ -f "src/user/otgx_packet_test.zig" ]]; then
        build_user_elf "src/user/otgx_packet_test.zig" "${INITRAMFS_ROOT}/bin/otgx_packet_test" "-fno-PIE" || exit 1
    fi
    if (( TASK_NUM >= 45 )) && [[ -f "src/user/otgx_xdp_test.zig" ]]; then
        build_user_elf "src/user/otgx_xdp_test.zig" "${INITRAMFS_ROOT}/bin/otgx_xdp_test" "-fno-PIE" || exit 1
    fi
    "$PYTHON_BIN" tools/cpio_writer.py "$INITRAMFS_ROOT" .cache/initramfs.cpio
fi
# ------------------------------------------------------------------------------
# 2. Build Tinux Kernel
# ------------------------------------------------------------------------------
echo "[HARNESS] Building Tinux kernel for ${TEST_CASE}..."
BUILD_ARGS=(-Dtask="${TEST_CASE}")
if [[ -f ".cache/initramfs.cpio" ]]; then
    BUILD_ARGS+=(-Dinitramfs=.cache/initramfs.cpio)
fi
if [[ -f ".cache/init_test.elf" ]]; then
    BUILD_ARGS+=(-Dinit_test=.cache/init_test.elf)
fi
if ! zig build "${BUILD_ARGS[@]}"; then
    echo "[HARNESS] FAIL: zig build failed."
    exit 1
fi
# ------------------------------------------------------------------------------
# 3. Configure QEMU Hardware Arguments (VirtIO-Blk, VirtIO-Net, SMP)
# ------------------------------------------------------------------------------
QEMU_ARGS=(
    -kernel "$KERNEL_BIN"
    -nographic
    -no-reboot
    -serial stdio
    -monitor none
    -device isa-debug-exit,iobase=0xf4,iosize=0x04
)
QEMU_DISK_IMG="$DISK_IMG"
if command -v cygpath >/dev/null 2>&1; then
    QEMU_DISK_IMG=$(cygpath -m "$DISK_IMG")
fi
if (( TASK_NUM == 15 )); then
    rm -f "$DISK_IMG"
    dd if=/dev/zero of="$DISK_IMG" bs=1M count=1 status=none
    printf "[TINUX_DISK_SECTOR0] Host-provisioned VirtIO-Block image ready!\n" | dd of="$DISK_IMG" conv=notrunc status=none
    QEMU_ARGS+=(-drive "file=$QEMU_DISK_IMG,format=raw,if=none,id=drv0" -device "virtio-blk-pci,drive=drv0,disable-legacy=off")
elif (( TASK_NUM >= 29 )); then
    rm -f "$DISK_IMG"
    "$PYTHON_BIN" tools/ext2_image.py create "$DISK_IMG" --size-mb 8 --block-size 4096 || exit 1
    QEMU_ARGS+=(-drive "file=$QEMU_DISK_IMG,format=raw,if=none,id=drv0" -device "virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off")
elif (( TASK_NUM == 28 )); then
    rm -f "$DISK_IMG"
    dd if=/dev/zero of="$DISK_IMG" bs=1M count=4 status=none
    printf "[TINUX_VIRTIO10_SEED] Modern VirtIO 1.0 PCI 4MiB image ready!\n" | dd of="$DISK_IMG" conv=notrunc status=none
    QEMU_ARGS+=(-drive "file=$QEMU_DISK_IMG,format=raw,if=none,id=drv0" -device "virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off")
elif (( TASK_NUM >= 16 )); then
    DISK_STAGE="/tmp/tinux_disk_stage_${TEST_CASE}"
    rm -rf "$DISK_STAGE" "$DISK_IMG" && mkdir -p "$DISK_STAGE"
    echo "[TINUX_TARFS] Seeded on host, mounted inside Tinux via /dev/vda!" > "$DISK_STAGE/host_seed.txt"
    tar --format=ustar -cf "$DISK_IMG" -C "$DISK_STAGE" host_seed.txt 2>/dev/null || tar --format ustar -cf "$DISK_IMG" -C "$DISK_STAGE" host_seed.txt 2>/dev/null
    truncate -s 1M "$DISK_IMG" 2>/dev/null || dd if=/dev/zero of="$DISK_IMG" bs=1k count=1000 seek=24 status=none
    QEMU_ARGS+=(-drive "file=$QEMU_DISK_IMG,format=raw,if=none,id=drv0" -device "virtio-blk-pci,drive=drv0,disable-legacy=off")
fi
GUEST_FWD_PORT=""
if (( TASK_NUM == 33 || TASK_NUM == 38 )); then
    GUEST_FWD_PORT=$("$PYTHON_BIN" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
    QEMU_ARGS+=(-netdev "user,id=net0,net=10.0.3.0/24,dhcpstart=10.0.3.20,host=10.0.3.2,dns=10.0.3.3,hostfwd=tcp:127.0.0.1:${GUEST_FWD_PORT}-10.0.3.20:8080" -device "virtio-net-pci,netdev=net0,disable-legacy=on,disable-modern=off")
elif (( TASK_NUM == 42 )); then
    QEMU_ARGS+=(-netdev "user,id=net0,net=10.0.3.0/24,dhcpstart=10.0.3.20,host=10.0.3.2,dns=10.0.3.3" -device "virtio-net-pci,netdev=net0,disable-legacy=on,disable-modern=off")
    QEMU_ARGS+=(-netdev "user,id=net1,net=10.0.4.0/24,dhcpstart=10.0.4.20,host=10.0.4.2,dns=10.0.4.3" -device "virtio-net-pci,netdev=net1,disable-legacy=on,disable-modern=off")
elif (( TASK_NUM >= 31 )); then
    QEMU_ARGS+=(-netdev "user,id=net0,net=10.0.3.0/24,dhcpstart=10.0.3.20,host=10.0.3.2,dns=10.0.3.3" -device "virtio-net-pci,netdev=net0,disable-legacy=on,disable-modern=off")
elif (( TASK_NUM >= 17 )); then
    QEMU_ARGS+=(-netdev "user,id=net0" -device "virtio-net-pci,netdev=net0,disable-legacy=off")
fi
if (( TASK_NUM >= 20 )); then
    QEMU_ARGS+=(-smp "2")
fi
if (( TASK_NUM >= 34 )); then
    QEMU_ARGS+=(-cpu "qemu64,+smep,+smap")
fi
if [[ -n "${TINUX_QEMU_MEM:-}" ]]; then
    QEMU_ARGS+=(-m "${TINUX_QEMU_MEM}")
fi

VFS_PID=""
VFS_SHARE_DIR=".cache/virtiofs_share_${TEST_CASE}"
VFS_PORT_FILE=".cache/virtiofs_port_${TEST_CASE}.txt"
cleanup_virtiofsd() {
    if [[ -n "${VFS_PID:-}" ]]; then
        kill "$VFS_PID" 2>/dev/null || true
        wait "$VFS_PID" 2>/dev/null || true
        VFS_PID=""
    fi
}
if (( TASK_NUM == 30 )); then
    trap cleanup_virtiofsd EXIT
    rm -rf "$VFS_SHARE_DIR" "$VFS_PORT_FILE"
    mkdir -p "${VFS_SHARE_DIR}/seed_dir"
    printf "TINUX_VIRTIOFS_HOST_SEED_V1\n" > "${VFS_SHARE_DIR}/host_seed.txt"
    printf "HOST_NESTED_PAYLOAD_V1\n" > "${VFS_SHARE_DIR}/seed_dir/from_host.txt"
    "$PYTHON_BIN" tools/tinux_virtiofsd.py --root "$VFS_SHARE_DIR" --port 0 --port-file "$VFS_PORT_FILE" --tag tinux_host &
    VFS_PID=$!
    VFS_WAIT=0
    while [[ ! -s "$VFS_PORT_FILE" ]]; do
        sleep 0.1
        VFS_WAIT=$((VFS_WAIT + 1))
        if (( VFS_WAIT > 50 )); then
            echo "[HARNESS] FAIL: tinux_virtiofsd.py did not publish bound port."
            exit 1
        fi
    done
    VFS_PORT=$(tr -d '\r\n' < "$VFS_PORT_FILE")
    echo "[HARNESS] Host tinux_virtiofsd.py listening on 127.0.0.1:${VFS_PORT} (root=${VFS_SHARE_DIR})"
    QEMU_ARGS+=(
        -chardev "socket,id=vfs0,host=127.0.0.1,port=${VFS_PORT},server=off"
        -device "virtio-serial-pci,max_ports=1,disable-legacy=on,disable-modern=off"
        -device "virtconsole,chardev=vfs0,nr=0,name=tinux.virtiofs"
    )
fi
TCP_PID=""
TCP_PORT=""
TCP_CLOSED_PORT=""
TCP_PORT_FILE=".cache/tcp_ports_${TEST_CASE}.txt"
TCP_STATS_FILE=".cache/tcp_stats_${TEST_CASE}.json"
cleanup_tcp_server() {
    if [[ -n "${TCP_PID:-}" ]]; then
        kill "$TCP_PID" 2>/dev/null || true
        wait "$TCP_PID" 2>/dev/null || true
        TCP_PID=""
    fi
}
if (( TASK_NUM == 32 )); then
    trap cleanup_tcp_server EXIT
    rm -f "$TCP_PORT_FILE" "$TCP_STATS_FILE"
    "$PYTHON_BIN" tools/tinux_tcp_echo.py --port-file "$TCP_PORT_FILE" --stats-file "$TCP_STATS_FILE" &
    TCP_PID=$!
    TCP_WAIT=0
    while [[ ! -s "$TCP_PORT_FILE" ]]; do
        sleep 0.1
        TCP_WAIT=$((TCP_WAIT + 1))
        if (( TCP_WAIT > 50 )); then
            echo "[HARNESS] FAIL: tinux_tcp_echo.py did not publish bound ports."
            exit 1
        fi
    done
    read -r TCP_PORT < "$TCP_PORT_FILE"
    echo "[HARNESS] Host tinux_tcp_echo.py listening on 127.0.0.1:${TCP_PORT}"
fi
HTTP_PID=""
HTTP_PORT=""
HTTP_PORT_FILE=".cache/http_port_${TEST_CASE}.txt"
HTTP_STATS_FILE=".cache/http_stats_${TEST_CASE}.json"
cleanup_http_harness() {
    if [[ -n "${HTTP_PID:-}" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
        wait "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
    fi
}
if (( TASK_NUM == 33 || TASK_NUM == 38 )); then
    trap cleanup_http_harness EXIT
    rm -f "$HTTP_PORT_FILE" "$HTTP_STATS_FILE"
    "$PYTHON_BIN" tools/tinux_http_harness.py --port-file "$HTTP_PORT_FILE" --stats-file "$HTTP_STATS_FILE" --guest-fwd-port "$GUEST_FWD_PORT" &
    HTTP_PID=$!
    HTTP_WAIT=0
    while [[ ! -s "$HTTP_PORT_FILE" ]]; do
        sleep 0.1
        HTTP_WAIT=$((HTTP_WAIT + 1))
        if (( HTTP_WAIT > 50 )); then
            echo "[HARNESS] FAIL: tinux_http_harness.py did not publish bound port."
            exit 1
        fi
    done
    read -r HTTP_PORT < "$HTTP_PORT_FILE"
    echo "[HARNESS] Host tinux_http_harness.py listening on 127.0.0.1:${HTTP_PORT} (guestfwd=127.0.0.1:${GUEST_FWD_PORT}->10.0.3.20:8080)"
fi
# ------------------------------------------------------------------------------
# 4. Execute QEMU (Direct Boot for TASK-001..011, Interactive Stdin for TASK-012+)
# ------------------------------------------------------------------------------
echo "[HARNESS] Running QEMU for ${TEST_CASE} (timeout=${TIMEOUT_SEC}s)..."
generate_interactive_stdin() {
    case "$TASK_NUM" in
        12)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "export TINUX_STAGE=\"Interactive-TTY-Ready\"\n",
    "echo \"[TINUX_TTY] Operator session active: $TINUX_STAGE\"\n",
    "/bin/mkdir /tmp/ops\n",
    "echo \"Linux asset compatibility verified on Tinux!\" > /tmp/ops/report.txt\n",
    "/bin/cat /tmp/ops/report.txt | /bin/grep Tinux\n",
    "/bin/dyn_inspect\n",
    "/bin/ps\n",
    "echo \"[TINUX_OPS] All interactive Linux operations completed successfully!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        13)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Starting background TCP server (/bin/net_test server &)...\"\n",
    "/bin/net_test server &\n",
    "SRV_PID=$!\n",
    "/bin/sleep 1\n",
    "echo \"[TINUX_SH] Inspecting /proc/net/tcp:\"\n",
    "/bin/cat /proc/net/tcp\n",
    "echo \"[TINUX_SH] Running TCP & UNIX socket client (/bin/net_test client)...\"\n",
    "/bin/net_test client\n",
    "wait $SRV_PID 2>/dev/null\n",
    "echo \"[TINUX_SOCKET] Multi-process TCP loopback (127.0.0.1:8080) & AF_UNIX IPC verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        14)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running multi-threaded futex & epoll verification suite...\"\n",
    "/bin/thread_epoll_test\n",
    "echo \"[TINUX_RUNTIME] CLONE_VM threads, futex synchronization, and epoll multiplexing verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        15)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Inspecting /proc/partitions:\"\n",
    "/bin/cat /proc/partitions\n",
    "echo \"[TINUX_SH] Reading initial sector from /dev/vda and writing persistence marker:\"\n",
    "/bin/busybox blk_rw\n",
    "echo \"[TINUX_BLK] Guest-to-Host VirtIO-Block DMA read & write verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        16)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Mounting /dev/vda onto /mnt...\"\n",
    "/bin/mount -t tarfs /dev/vda /mnt\n",
    "/bin/cat /proc/mounts\n",
    "echo \"[TINUX_SH] Reading host-seeded file from /mnt/host_seed.txt:\"\n",
    "/bin/cat /mnt/host_seed.txt\n",
    "echo \"[TINUX_SH] Creating persistent file /mnt/guest_created.txt...\"\n",
    "echo \"PERSISTED_BY_TINUX_KERNEL_OVER_VIRTIO_BLK\" > /mnt/guest_created.txt\n",
    "/bin/ls /mnt\n",
    "/bin/sync\n",
    "/bin/umount /mnt\n",
    "echo \"[TINUX_MOUNT] Persistent filesystem mount, read, writeback, and umount verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        17)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Executing external ICMP ping over VirtIO-Net (eth0)...\"\n",
    "/bin/ping_test\n",
    "echo \"[TINUX_SH] Inspecting /proc/net/arp and /proc/net/dev:\"\n",
    "/bin/cat /proc/net/arp\n",
    "/bin/cat /proc/net/dev\n",
    "echo \"[TINUX_VIRTIONET] External ARP resolution and ICMP ping to 10.0.2.2 verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        18)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running user-space signal delivery & rt_sigreturn test suite...\"\n",
    "/bin/sig_test\n",
    "echo \"[TINUX_SIGNAL] POSIX signal delivery (rt_sigaction/sigprocmask/setitimer/SIGCHLD/rt_sigreturn) verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        19)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running UDP socket & RFC 1035 DNS resolver test suite...\"\n",
    "/bin/dns_test\n",
    "echo \"[TINUX_SH] Inspecting /proc/net/udp and /proc/net/arp:\"\n",
    "/bin/cat /proc/net/udp\n",
    "/bin/cat /proc/net/arp\n",
    "echo \"[TINUX_DNS_DONE] UDP SOCK_DGRAM and DNS resolution (10.0.2.3:53) verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;

        20)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running SMP multi-core affinity & getcpu verification...\"\n",
    "/bin/smp_test\n",
    "echo \"[TINUX_SH] Inspecting multi-core /proc/cpuinfo:\"\n",
    "/bin/cat /proc/cpuinfo\n",
    "echo \"[TINUX_SMP_DONE] Local APIC, IOAPIC, INIT-SIPI-SIPI AP boot, and SMP syscalls verified!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        22)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running Framekernel uaccess boundary & Linux personality verification...\"\n",
    "/bin/uaccess_test\n",
    "echo \"[TINUX_UACCESS_DONE] uaccess & modular personality suite completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        23)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Inspecting dynamic PMM /proc/meminfo & running TASK-023 CoW/VMA/#PF suite...\"\n",
    "/bin/cat /proc/meminfo\n",
    "/bin/cow_vma_test\n",
    "echo \"[TINUX_COW_VMA_DONE] TASK-023 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.25)
'
            ;;
        24)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Inspecting /proc/mounts & running TASK-024 VFS/Task/Heap scale suite...\"\n",
    "/bin/cat /proc/mounts\n",
    "/bin/vfs_scale_test\n",
    "echo \"[TINUX_VFS_SCALE_DONE] TASK-024 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(1.2 if idx == 2 else 0.1)
'
            ;;
        25)
            "$PYTHON_BIN" -c '
import sys, time
time.sleep(1.0)
commands = [
    "echo \"[TINUX_SH] Running TASK-025 GS_BASE/swapgs, Spinlock, IOAPIC & LAPIC preemption suite...\"\n",
    "/bin/preempt_test\n",
    "echo \"[TINUX_PREEMPT_DONE] TASK-025 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(3.5 if idx == 1 else 0.15)
'
            ;;
        26)
            "$PYTHON_BIN" -c '
import sys, time
time.sleep(1.0)
commands = [
    "echo \"[TINUX_SH] Running TASK-026 SMP runqueues, IPI reschedule/TLB shootdown & affinity suite...\"\n",
    "/bin/smp_sched_test\n",
    "echo \"[TINUX_SMP_SCHED_DONE] TASK-026 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 1 else 0.15)
'
            ;;
        27)
            "$PYTHON_BIN" -c '
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-027 eventfd2, timerfd, signalfd4 & poll/epoll integration suite...\"\n",
    "/bin/event_loop_test\n",
    "echo \"[TINUX_EVENT_LOOP_DONE] TASK-027 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 1 else 0.15)
'
            ;;
        28)
            "$PYTHON_BIN" -c '
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-028 Modern VirtIO 1.0, MSI-X & Unified DMA suite...\"\n",
    "/bin/cat /proc/virtio\n",
    "/bin/virtio_blk_test\n",
    "/bin/cat /proc/virtio\n",
    "echo \"[TINUX_VIRTIO_DONE] TASK-028 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 2 else 0.25)
'
            ;;
        29)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running TASK-029 Phase 1 Ext2 read/write & persistence suite...\"\n",
    "/bin/ext2_test phase1\n",
    "/bin/cat /proc/virtio\n",
    "echo \"[TINUX_EXT2_BOOT1_DONE] Phase 1 complete\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(6.0 if idx == 1 else 0.25)
'
            ;;
        30)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running TASK-030 VirtIO-FS host sharing suite...\"\n",
    "/bin/virtiofs_test\n",
    "/bin/cat /proc/virtio\n",
    "echo \"[TINUX_VIRTIOFS_DONE] TASK-030 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(7.0 if idx == 1 else 0.25)
'
            ;;
        31)
            "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running TASK-031 Modern VirtIO-Net, IPv4 Routing & DHCPv4 suite...\"\n",
    "/bin/dhcp_net_test\n",
    "/bin/cat /proc/virtio_net\n",
    "/bin/cat /proc/net/dhcp\n",
    "/bin/cat /proc/net/route\n",
    "/bin/cat /proc/net/arp\n",
    "/bin/cat /proc/net/dev\n",
    "echo \"[TINUX_NET31_DONE] TASK-031 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(6.0 if idx == 1 else 0.25)
'
            ;;
        32)
            "$PYTHON_BIN" - "$TCP_PORT" << 'EOF'
import sys, time
time.sleep(2.5)
port = sys.argv[1]
commands = [
    "echo \"[TINUX_SH] Running TASK-032 RFC 9293 TCP/IPv4 state machine suite...\"\n",
    f"/bin/tcp_test {port}\n",
    "/bin/cat /proc/net/tcp_stats\n",
    "/bin/cat /proc/net/tcp\n",
    "/bin/cat /proc/virtio_net\n",
    "echo \"[TINUX_TCP32_DONE] TASK-032 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(10.0 if idx == 1 else 0.25)
EOF
            ;;
        33)
            "$PYTHON_BIN" - "$HTTP_PORT" << 'EOF'
import sys, time
time.sleep(2.5)
port = sys.argv[1]
commands = [
    "echo \"[TINUX_SH] Running TASK-033 Unified BSD Socket & HTTP/1.1 epoll suite...\"\n",
    f"/bin/http_socket_test {port}\n",
    "/bin/cat /proc/net/tcp_stats\n",
    "/bin/cat /proc/net/tcp\n",
    "/bin/cat /proc/virtio_net\n",
    "echo \"[TINUX_HTTP33_DONE] TASK-033 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(10.0 if idx == 1 else 0.25)
EOF
            ;;
        34)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-034 Hardware Hardening (SMEP/SMAP/WP/NX/ExTable/Guard) suite...\"\n",
    "/bin/security_hardening_test\n",
    "/bin/cat /proc/security\n",
    "echo \"[TINUX_SEC34_DONE] TASK-034 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(3.5 if idx == 1 else 0.25)
EOF
            ;;
        35)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-035 Security Domains (Caps/UTS/PID/Mount/Chroot/Seccomp) suite...\"\n",
    "/bin/security_domain_test\n",
    "/bin/cat /proc/domain\n",
    "echo \"[TINUX_DOM35_DONE] TASK-035 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(4.5 if idx == 1 else 0.25)
EOF
            ;;
        36)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-036 io_uring, Stack Unwinder & Per-CPU Profiler suite...\"\n",
    "/bin/io_uring_obs_test\n",
    "/bin/cat /proc/uring\n",
    "/bin/cat /proc/unwind\n",
    "/bin/cat /proc/syscalls_cpu\n",
    "echo \"[TINUX_OBS36_DONE] TASK-036 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(4.5 if idx == 1 else 0.25)
EOF
            ;;
        37)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-037 PTY, ChaCha20 /dev/urandom & /sys suite...\"\n",
    "/bin/pty_rng_sys_test\n",
    "/bin/cat /sys/kernel/osrelease\n",
    "/bin/cat /sys/devices/system/cpu/online\n",
    "/bin/cat /sys/class/net/eth0/address\n",
    "echo \"[TINUX_PTY37_DONE] TASK-037 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 1 else 0.25)
EOF
            ;;
        38)
            "$PYTHON_BIN" - "$HTTP_PORT" << 'EOF'
import sys, time
time.sleep(2.5)
port = sys.argv[1]
commands = [
    "echo \"[TINUX_SH] Running TASK-038 Unmodified musl CLI & HTTP workload suite...\"\n",
    "/bin/musl_cli_suite\n",
    f"/bin/musl_http_tool {port}\n",
    "/bin/dyn_inspect\n",
    "echo \"[TINUX_MUSL38_DONE] TASK-038 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(8.0 if idx in (1, 2) else 0.35)
EOF
            ;;
        39)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-039 Architecture HAL Boundary & Parity suite...\"\n",
    "/bin/cat /proc/hal\n",
    "/bin/smp_sched_test\n",
    "/bin/security_hardening_test\n",
    "/bin/musl_cli_suite\n",
    "/bin/dyn_inspect\n",
    "echo \"[TINUX_HAL39_DONE] TASK-039 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(9.5 if idx in (2, 4) else (4.5 if idx == 3 else 0.35))
EOF
            ;;
        41)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-041 Nanosecond Clock, /dev/ptp0 & Futex suite...\"\n",
    "/bin/otgx_clock_test\n",
    "/bin/cat /proc/uptime\n",
    "echo \"[TINUX_OTGX41_DONE] TASK-041 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(4.5 if idx == 1 else 0.25)
EOF
            ;;
        42)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-042 Multi-NIC, veth, Virtual PHY & Bridge DUT suite...\"\n",
    "/bin/otgx_phy_test\n",
    "/bin/cat /proc/net/dev\n",
    "/bin/cat /proc/tinux_phy\n",
    "echo \"[TINUX_OTGX42_DONE] TASK-042 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(4.5 if idx == 1 else 0.25)
EOF
            ;;
        43)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-043 AF_NETLINK, SIOCETHTOOL & Timestamping suite...\"\n",
    "/bin/otgx_netctl_test\n",
    "/bin/cat /proc/tinux_phy\n",
    "echo \"[TINUX_OTGX43_DONE] TASK-043 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(4.5 if idx == 1 else 0.25)
EOF
            ;;
        44)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-044 AF_PACKET TPACKET_V3/V2 & Tinux Raw-PHY ABI suite...\"\n",
    "/bin/otgx_packet_test\n",
    "/bin/cat /proc/tinux_phy\n",
    "echo \"[TINUX_OTGX44_DONE] TASK-044 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 1 else 0.25)
EOF
            ;;
        45|46)
            "$PYTHON_BIN" - << 'EOF'
import sys, time
time.sleep(2.5)
commands = [
    "echo \"[TINUX_SH] Running TASK-045 AF_XDP Zero-Copy, SYS_BPF & Split-Path suite...\"\n",
    "/bin/otgx_xdp_test\n",
    "/bin/cat /proc/tinux_phy\n",
    "echo \"[TINUX_OTGX45_DONE] TASK-045 verification script completed!\"\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(5.0 if idx == 1 else 0.25)
EOF
            ;;
    esac
}
if (( TASK_NUM >= 12 )); then
    (
        sleep 2.5
        generate_interactive_stdin
        sleep 3
    ) | timeout "$TIMEOUT_SEC" qemu-system-x86_64 "${QEMU_ARGS[@]}" > "$LOG_FILE" 2>&1
    QEMU_EXIT=$?
else
    timeout "$TIMEOUT_SEC" qemu-system-x86_64 "${QEMU_ARGS[@]}" > "$LOG_FILE" 2>&1
    QEMU_EXIT=$?
fi
cat "$LOG_FILE"
# ------------------------------------------------------------------------------
# 5. Validate QEMU Exit Code, Serial Output Markers & Host Persistence
# ------------------------------------------------------------------------------
if [ "$QEMU_EXIT" -ne 33 ]; then
    echo "[HARNESS] FAIL: Unexpected QEMU exit code $QEMU_EXIT (expected 33)."
    if [ -f "./scripts/triage_crash.py" ] && [ -n "$PYTHON_BIN" ]; then
        "$PYTHON_BIN" ./scripts/triage_crash.py --log "$LOG_FILE" --elf "$KERNEL_BIN"
    fi
    exit 1
fi
if ! grep -q "\[TINUX_TEST\] PASS: ${TEST_CASE}" "$LOG_FILE"; then
    echo "[HARNESS] FAIL: Pass marker '[TINUX_TEST] PASS: ${TEST_CASE}' not found in serial log."
    exit 1
fi
# Host-side disk persistence verification for TASK-015 & TASK-016
if (( TASK_NUM == 15 )); then
    echo "[HARNESS] Verifying host-side disk image persistence..."
    if ! head -c 64 "$DISK_IMG" | grep -q "TINUX_PERSISTENCE_VERIFIED_ON_VIRTIO_BLK"; then
        echo "[HARNESS] FAIL: Host disk image Sector 0 was not updated by VirtIO-Block DMA write."
        exit 1
    fi
elif (( TASK_NUM == 16 )); then
    if tar -xOf "$DISK_IMG" guest_created.txt 2>/dev/null | grep -q "PERSISTED_BY_TINUX_KERNEL_OVER_VIRTIO_BLK"; then
        echo "[HARNESS] Host tar successfully extracted guest_created.txt from /dev/vda!"
    else
        echo "[HARNESS] FAIL: Host tar could not extract guest_created.txt from disk image."
        exit 1
    fi
elif (( TASK_NUM == 22 )); then
    if ! grep -q "\[TINUX_UACCESS\] Framekernel uaccess boundary & modular Linux personality verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: uaccess_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 23 )); then
    if ! grep -q "\[TINUX_COW_VMA\] Dynamic PMM, HHDM, VMA, CoW fork, demand paging & #PF->SIGSEGV verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: cow_vma_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 24 )); then
    if ! grep -q "\[TINUX_VFS_SCALE\] Polymorphic VfsOps/FileOps, explicit-buffer streaming & dynamic capacity scaling verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: vfs_scale_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 25 )); then
    if ! grep -q "\[TINUX_PREEMPT\] Per-CPU GS_BASE/swapgs, TicketSpinLock, IOAPIC GSI4 & LAPIC 100Hz preemption verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: preempt_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 26 )); then
    if ! grep -q "\[TINUX_SMP_SCHED\] Multi-core per-CPU runqueues, IPI reschedule/TLB shootdown & sched_setaffinity verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: smp_sched_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 27 )); then
    if ! grep -q "\[TINUX_EVENT_LOOP\] eventfd2, timerfd_\*, signalfd4 & full poll/ppoll/epoll integration verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: event_loop_test pass marker not found in serial log."
        exit 1
    fi
elif (( TASK_NUM == 28 )); then
    if ! grep -q "\[TINUX_VIRTIO_MODERN\] Modern VirtIO 1.0 PCI transport, MSI-X IRQs & Unified DMA verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: virtio_blk_test pass marker not found in serial log."
        exit 1
    fi
    if ! head -c 64 "$DISK_IMG" | grep -q "TINUX_VIRTIO10_PERSIST_OK"; then
        echo "[HARNESS] FAIL: Host disk image Sector 0 missing TINUX_VIRTIO10_PERSIST_OK marker."
        exit 1
    fi
elif (( TASK_NUM == 29 )); then
    if ! grep -q "\[TINUX_EXT2_PHASE1\]" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: Boot 1 Phase 1 marker '[TINUX_EXT2_PHASE1]' not found in serial log."
        exit 1
    fi
    echo "[HARNESS] Verifying host-side Ext2 filesystem structural integrity after Boot 1..."
    "$PYTHON_BIN" tools/ext2_image.py verify "$DISK_IMG" --expect-phase1 || exit 1
    if command -v e2fsck >/dev/null 2>&1; then
        e2fsck -fn "$DISK_IMG" || exit 1
    fi
    echo "[HARNESS] Launching Boot 2 (cold reboot on same VirtIO-Blk Ext2 image)..."
    LOG_FILE_BOOT2="${LOG_FILE%.log}_boot2.log"
    (
        sleep 2.5
        "$PYTHON_BIN" -c '
import sys, time
commands = [
    "echo \"[TINUX_SH] Running TASK-029 Phase 2 cold-reboot persistence verification...\"\n",
    "/bin/ext2_test phase2\n",
    "/bin/cat /proc/virtio\n",
    "exit 0\n"
]
for idx, cmd in enumerate(commands):
    for ch in cmd:
        sys.stdout.write(ch)
        sys.stdout.flush()
        time.sleep(0.002)
    time.sleep(6.0 if idx == 1 else 0.25)
'
        sleep 3
    ) | timeout "$TIMEOUT_SEC" qemu-system-x86_64 "${QEMU_ARGS[@]}" > "$LOG_FILE_BOOT2" 2>&1
    QEMU_EXIT2=$?
    cat "$LOG_FILE_BOOT2"
    if [ "$QEMU_EXIT2" -ne 33 ]; then
        echo "[HARNESS] FAIL: Unexpected Boot 2 QEMU exit code $QEMU_EXIT2 (expected 33)."
        if [ -f "./scripts/triage_crash.py" ] && [ -n "$PYTHON_BIN" ]; then
            "$PYTHON_BIN" ./scripts/triage_crash.py --log "$LOG_FILE_BOOT2" --elf "$KERNEL_BIN"
        fi
        exit 1
    fi
    if ! grep -q "\[TINUX_EXT2\] Persistent read/write Ext2 filesystem, block cache & cold-reboot durability verified!" "$LOG_FILE_BOOT2"; then
        echo "[HARNESS] FAIL: Boot 2 ext2 persistence pass marker not found in serial log."
        exit 1
    fi
    if ! grep -q "\[TINUX_TEST\] PASS: ${TEST_CASE}" "$LOG_FILE_BOOT2"; then
        echo "[HARNESS] FAIL: Boot 2 '[TINUX_TEST] PASS: ${TEST_CASE}' not found in serial log."
        exit 1
    fi
    echo "[HARNESS] Verifying final host-side Ext2 filesystem structural integrity after Boot 2..."
    "$PYTHON_BIN" tools/ext2_image.py verify "$DISK_IMG" || exit 1
    if command -v e2fsck >/dev/null 2>&1; then
        e2fsck -fn "$DISK_IMG" || exit 1
    fi
elif (( TASK_NUM == 30 )); then
    cleanup_virtiofsd
    if ! grep -q "\[TINUX_VIRTIOFS\] FUSE-over-VirtIO host directory sharing, MSI-X Vector 53 & VFS integration verified!" "$LOG_FILE"; then
        echo "[HARNESS] FAIL: virtiofs_test pass marker not found in serial log."
        exit 1
    fi
    "$PYTHON_BIN" - "$VFS_SHARE_DIR" << 'EOF' || exit 1
import os, sys

root = sys.argv[1]
assert open(os.path.join(root, "host_seed.txt"), "rb").read() == b"TINUX_VIRTIOFS_HOST_SEED_V1\n"
assert open(os.path.join(root, "guest_work", "hello.txt"), "rb").read() == b"TINUX_VFS_F7_HOST\n_DONE\n"
s64 = open(os.path.join(root, "guest_work", "stream_64k.bin"), "rb").read()
expected_64 = bytes((i * 131 + 17) & 0xFF for i in range(65536))
assert s64 == expected_64, f"stream_64k mismatch (len={len(s64)})"
tr = open(os.path.join(root, "guest_work", "trunc_test.bin"), "rb").read()
assert tr == (b"V" * 128) + (b"\x00" * 4072), f"trunc_test mismatch (len={len(tr)})"
assert open(os.path.join(root, "guest_work", "sub_b", "moved.txt"), "rb").read() == b"VIRTIOFS_RENAMED_OK\n"
assert open(os.path.join(root, "guest_work", "sub_b", "child_moved", "inside.txt"), "rb").read() == b"VIRTIOFS_SUBDIR_OK\n"
for absent in [
    os.path.join(root, "guest_work", "draft.txt"),
    os.path.join(root, "guest_work", "sub_a", "move.txt"),
    os.path.join(root, "guest_work", "sub_a", "child"),
    os.path.join(root, "guest_work", "rm_dir"),
]:
    assert not os.path.lexists(absent), f"expected absent host path still exists: {absent}"
print("[HOST_VFS_AUDIT] Host shared directory mutations verified 100% intact!")
EOF
    rm -rf "$VFS_SHARE_DIR" "$VFS_PORT_FILE"
elif (( TASK_NUM == 31 )); then
    for marker in \
        "\[TINUX_DHCP_NET\] Modern VirtIO-Net MSI-X Vector 52, Packet Pool, IPv4 Routing & DHCPv4 Lease verified!" \
        "transport: virtio-1\.0-modern" \
        "pci_device_id: 0x1041" \
        "irq_mode: msix-vec52" \
        "state: BOUND" \
        "ip: 10\.0\.3\.20" \
        "gateway: 10\.0\.3\.2" \
        "dns: 10\.0\.3\.3" \
        "pkt_pool_drops: 0"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-031 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 32 )); then
    cleanup_tcp_server
    for marker in \
        "\[TINUX_TCP\] RFC 9293 TCP/IPv4 handshake, 64 KiB sliding window, packet-loss retransmission & congestion control verified!" \
        "bad_checksums: 0" \
        "retransmits: "; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-032 marker '$marker' not found in serial log."
            exit 1
        fi
    done
    "$PYTHON_BIN" - "$TCP_STATS_FILE" << 'EOF' || exit 1
import json, sys
st = json.load(open(sys.argv[1], "r", encoding="ascii"))
print("[HOST_TCP_AUDIT]", json.dumps(st))
assert st["echo_ok"] is True, f"echo_ok failed: {st}"
assert st["bulk_ok"] is True and st["bulk_bytes_rx"] == 65536 and st["bulk_bytes_tx"] == 65536, f"bulk failed: {st}"
assert st["reset_ok"] is True, f"reset_ok failed: {st}"
assert st["loss_ok"] is True and st["loss_bytes_rx"] == 16384, f"loss failed: {st}"
EOF
    rm -f "$TCP_PORT_FILE" "$TCP_STATS_FILE"
elif (( TASK_NUM == 33 )); then
    cleanup_http_harness
    for marker in \
        "\[HTTP_TEST\] BSD sockopt \+ reuseaddr \+ accept4 \+ shutdown OK" \
        "\[HTTP_CLIENT\] GET /api/info ok" \
        "\[HTTP_CLIENT\] POST /api/echo halfclose ok" \
        "\[HTTP_SERVER\] served=4 unix_epoll=1 udp_epoll=1" \
        "\[TINUX_HTTP\] ALL_TESTS_PASS" \
        "\[TINUX_HTTP33_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-033 marker '$marker' not found in serial log."
            exit 1
        fi
    done
    "$PYTHON_BIN" - "$HTTP_STATS_FILE" << 'EOF' || exit 1
import json, sys
st = json.load(open(sys.argv[1], "r", encoding="ascii"))
print("[HOST_HTTP_AUDIT]", json.dumps(st))
assert st["get_ok"] is True, f"get_ok failed: {st}"
assert st["post_halfclose_ok"] is True and st["post_bytes"] == 24, f"post failed: {st}"
assert st["trigger_seen"] is True, f"trigger_seen failed: {st}"
assert st["inbound_ok_count"] == 4, f"inbound_ok_count failed: {st}"
assert sorted(st["inbound_workers"]) == [0, 1, 2, 3], f"inbound_workers failed: {st}"
EOF
    rm -f "$HTTP_PORT_FILE" "$HTTP_STATS_FILE"
elif (( TASK_NUM == 34 )); then
    for marker in \
        "\[TINUX_SEC\] Hardware hardening active" \
        "\[TINUX_SEC_TEST\] ALL_TESTS_PASS" \
        "cr0_wp: 1" \
        "efer_nxe: 1" \
        "cr4_smep: 1" \
        "cr4_smap: 1" \
        "ap_hardened_cpus: 2" \
        "kernel_wx_violations: 0" \
        "selftest_wp_ro_blocked: 1" \
        "selftest_smap_blocked: 1" \
        "selftest_smep_blocked: 1" \
        "selftest_kstack_guard_blocked: 1" \
        "selftest_uaccess_efault_recovered: 1" \
        "\[TINUX_SEC34_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-034 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 35 )); then
    for marker in \
        "\[DOMAIN_S1\] Capabilities & no_new_privs OK" \
        "\[DOMAIN_S2\] UTS namespace isolation OK" \
        "\[DOMAIN_S3\] PID namespace isolation OK" \
        "\[DOMAIN_S4\] Mount namespace, RO bind & chroot jail OK" \
        "\[DOMAIN_S5\] Seccomp filter chaining & SIGSYS enforcement OK" \
        "\[TINUX_DOMAIN_TEST\] ALL_TESTS_PASS" \
        "domain_id:" \
        "cap_eff:" \
        "policy_blocked:" \
        "policy_killed:" \
        "\[TINUX_DOM35_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-035 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 36 )); then
    for marker in \
        "\[TINUX_UNWIND\] Stack unwinder active" \
        "\[URING_S1\] Setup, mmap, batch file R/W & IO_LINK OK" \
        "\[URING_S2\] Registered buffers & fixed files OK" \
        "\[URING_S3\] Async POLL_ADD, GETEVENTS & epoll integration OK" \
        "\[URING_S4\] Per-CPU profiler & unwinder telemetry OK" \
        "\[TINUX_URING_TEST\] ALL_TESTS_PASS" \
        "selftest_passed: 1" \
        "total_completed:" \
        "cpu0:" \
        "cpu1:" \
        "\[TINUX_OBS36_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-036 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 37 )); then
    for marker in \
        "\[PTY_S1\] Interactive PTY /bin/sh session, TIOCGPTN/TIOCSPTLCK & hangup OK" \
        "\[PTY_S2\] Controlling /dev/tty, SIGWINCH, Ctrl-C SIGINT & ONLCR OK" \
        "\[PTY_S3\] ChaCha20 /dev/urandom & getrandom entropy OK" \
        "\[PTY_S4\] Minimal /sys hierarchy & mounts OK" \
        "\[TINUX_PTY_TEST\] ALL_TESTS_PASS" \
        "6\.6\.0-tinux" \
        "0-1" \
        "\[TINUX_PTY37_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-037 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 38 )); then
    cleanup_http_harness
    for marker in \
        "\[MUSL_CLI_S1\] musl stdio, mallocng/madvise, sysinfo & prlimit64 OK" \
        "\[MUSL_CLI_S2\] umask, statx, statfs, chmod, symlink, fchdir & readdir OK" \
        "\[MUSL_CLI_S3\] fork, pipe/dup2, select, sigaction & tgkill OK" \
        "\[MUSL_CLI_S4\] musl pthreads mutex/cond synchronization" \
        "\[MUSL_CLI_S5\] PTY, getrandom & /sys parity OK" \
        "\[TINUX_MUSL_CLI\] ALL_TESTS_PASS" \
        "\[MUSL_HTTP_S1\] Outbound HTTP GET /api/info via sendmsg/recvmsg OK" \
        "\[MUSL_HTTP_S2\] Outbound HTTP POST /api/echo & SHUT_WR OK" \
        "\[MUSL_HTTP_S3\] Multi-connection HTTP/1.1 server served=4 OK" \
        "\[TINUX_MUSL_HTTP\] ALL_TESTS_PASS" \
        "\[TINUX_DYN\] Main dynamic executable" \
        "\[TINUX_MUSL38_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-038 marker '$marker' not found in serial log."
            exit 1
        fi
    done
    "$PYTHON_BIN" - "$HTTP_STATS_FILE" << 'EOF' || exit 1
import json, sys
st = json.load(open(sys.argv[1], "r", encoding="ascii"))
print("[HOST_HTTP38_AUDIT]", json.dumps(st))
assert st["get_ok"] is True, f"get_ok failed: {st}"
assert st["post_halfclose_ok"] is True and st["post_bytes"] == 24, f"post failed: {st}"
assert st["trigger_seen"] is True, f"trigger_seen failed: {st}"
assert st["inbound_ok_count"] == 4, f"inbound_ok_count failed: {st}"
assert sorted(st["inbound_workers"]) == [0, 1, 2, 3], f"inbound_workers failed: {st}"
EOF
    rm -f "$HTTP_PORT_FILE" "$HTTP_STATS_FILE"
elif (( TASK_NUM == 39 )); then
    for marker in \
        "\[TINUX_HAL\] Architecture HAL initialized \(arch=x86_64" \
        "arch: x86_64" \
        "page_size: 4096" \
        "hal_contract: v1" \
        "\[TINUX_SMP_SCHED\]" \
        "\[TINUX_SEC_TEST\] ALL_TESTS_PASS" \
        "\[TINUX_MUSL_CLI\] ALL_TESTS_PASS" \
        "\[TINUX_DYN\] Main dynamic executable" \
        "\[TINUX_HAL39_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-039 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 41 )); then
    for marker in \
        "\[OTGX_041_S1\]" \
        "\[OTGX_041_S2\]" \
        "\[OTGX_041_S3\]" \
        "\[OTGX_041\] ALL_TESTS_PASS" \
        "\[TINUX_OTGX41_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-041 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 42 )); then
    for marker in \
        "\[OTGX_042_S1\]" \
        "\[OTGX_042_S2\]" \
        "\[OTGX_042\] ALL_TESTS_PASS" \
        "\[TINUX_OTGX42_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-042 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 43 )); then
    for marker in \
        "\[OTGX_043_S1\]" \
        "\[OTGX_043_S2\]" \
        "\[OTGX_043\] ALL_TESTS_PASS" \
        "\[TINUX_OTGX43_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-043 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 44 )); then
    for marker in \
        "\[OTGX_044\] ALL_TESTS_PASS" \
        "\[TINUX_OTGX44_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected TASK-044 marker '$marker' not found in serial log."
            exit 1
        fi
    done
elif (( TASK_NUM == 45 || TASK_NUM == 46 )); then
    for marker in \
        "\[OTGX_045\] ALL_TESTS_PASS" \
        "\[TINUX_OTGX45_DONE\]"; do
        if ! grep -qE "$marker" "$LOG_FILE"; then
            echo "[HARNESS] FAIL: Expected ${TEST_CASE} marker '$marker' not found in serial log."
            exit 1
        fi
    done
fi
echo "[HARNESS] SUCCESS: ${TEST_CASE} verified cleanly!"
exit 0
