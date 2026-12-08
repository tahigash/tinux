#!/usr/bin/env bash
set -euo pipefail
export PATH="$PATH:/sbin:/usr/sbin"

# ==============================================================================
# Tinux TASK-047 Live Static x86_64-musl otgxd E2E Verification Harness
# Usage: ./scripts/verify_otgx_e2e.sh [TIMEOUT_SECONDS]
# ==============================================================================

TIMEOUT_SEC="${1:-180}"
OTGX_BIN=".cache/otgxd"
DISK_IMG=".cache/otgx_disk.img"
DISK_STAGE=".cache/otgx_disk_stage"
INITRAMFS_ROOT=".cache/initramfs_e2e"
INITRAMFS_CPIO=".cache/initramfs_e2e.cpio"
KERNEL_BIN="zig-out/bin/tinux"
LOG_FILE="/tmp/tinux_qemu_TASK-047.log"

PYTHON_BIN=""
for cand in python python3 py; do
    if "$cand" -c 'import sys' >/dev/null 2>&1; then
        PYTHON_BIN="$cand"
        break
    fi
done
if [[ -z "$PYTHON_BIN" ]]; then
    echo "[OTGX_E2E] FAIL: python interpreter not found." >&2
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
    for cand_dir in "/c/Users/takashi/bin/zig-x86_64-windows-0.17.1" "/c/Users/takashi/bin" "$HOME/bin/zig-x86_64-windows-0.17.1"; do
        if [[ -f "$cand_dir/zig.exe" ]] || [[ -f "$cand_dir/zig" ]]; then
            export PATH="$cand_dir:$PATH"
            break
        fi
    done
fi

"$PYTHON_BIN" scripts/check_license_guardrails.py
"$PYTHON_BIN" scripts/check_hal_boundary.py

if [[ ! -f "$OTGX_BIN" ]]; then
    echo "[OTGX_E2E] FAIL: Missing static x86_64-musl binary at ${OTGX_BIN}." >&2
    exit 1
fi

echo "[OTGX_E2E] Packing ${OTGX_BIN} into ext2 disk image ${DISK_IMG}..."
rm -rf "$DISK_STAGE" "$DISK_IMG"
mkdir -p "$DISK_STAGE"
cp "$OTGX_BIN" "${DISK_STAGE}/otgxd"
chmod +x "${DISK_STAGE}/otgxd"

truncate -s 96M "$DISK_IMG"
if command -v wsl >/dev/null 2>&1; then
    WIN_REPO=$(cygpath -m "$PWD")
    WSL_REPO=$(MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- wslpath -a "$WIN_REPO" | tr -d '\r\n')
    WSL_STAGE="${WSL_REPO}/${DISK_STAGE}"
    WSL_IMG="${WSL_REPO}/${DISK_IMG}"
    MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- mke2fs -t ext2 -b 4096 -I 128 -O filetype,sparse_super -m 0 -F -d "$WSL_STAGE" "$WSL_IMG"
    MSYS_NO_PATHCONV=1 wsl -d Ubuntu-24.04 -- e2fsck -fn "$WSL_IMG"
elif command -v mke2fs >/dev/null 2>&1; then
    mke2fs -t ext2 -b 4096 -I 128 -O filetype,sparse_super -m 0 -F -d "$DISK_STAGE" "$DISK_IMG"
    e2fsck -fn "$DISK_IMG"
else
    echo "[OTGX_E2E] FAIL: Neither wsl nor host mke2fs available to pack ext2 image." >&2
    exit 1
fi

echo "[OTGX_E2E] Building initramfs (${INITRAMFS_CPIO})..."
rm -rf "$INITRAMFS_ROOT"
mkdir -p "$INITRAMFS_ROOT/bin" "$INITRAMFS_ROOT/etc" "$INITRAMFS_ROOT/lib" "$INITRAMFS_ROOT/tmp" "$INITRAMFS_ROOT/mnt"
echo "Welcome to Tinux E2E!" > "$INITRAMFS_ROOT/etc/motd"
echo "nameserver 0.0.0.0" > "$INITRAMFS_ROOT/etc/resolv.conf"
printf "127.0.0.1\tlocalhost\n10.0.3.20\ttinux\n" > "$INITRAMFS_ROOT/etc/hosts"

zig build-exe src/user/tinux_busybox.zig -target x86_64-linux-none -O ReleaseSmall -fno-PIE "-femit-bin=${INITRAMFS_ROOT}/bin/busybox"
rm -f "${INITRAMFS_ROOT}/bin/busybox.o"
chmod +x "${INITRAMFS_ROOT}/bin/busybox"
for app in sh cat grep ls mkdir touch rm rmdir sleep ps mount umount sync kill; do
    cp "${INITRAMFS_ROOT}/bin/busybox" "${INITRAMFS_ROOT}/bin/$app"
    chmod +x "${INITRAMFS_ROOT}/bin/$app"
done

zig build-exe src/user/otgx_launch_test.zig -target x86_64-linux-none -O ReleaseSmall -fno-PIE "-femit-bin=${INITRAMFS_ROOT}/bin/otgx_launch_test"
rm -f "${INITRAMFS_ROOT}/bin/otgx_launch_test.o"
chmod +x "${INITRAMFS_ROOT}/bin/otgx_launch_test"

"$PYTHON_BIN" tools/cpio_writer.py "$INITRAMFS_ROOT" "$INITRAMFS_CPIO"

echo "[OTGX_E2E] Building Tinux kernel (-Dtask=TASK-047)..."
zig build -Dtask=TASK-047 "-Dinitramfs=$INITRAMFS_CPIO"

QEMU_DISK_IMG="$DISK_IMG"
if command -v cygpath >/dev/null 2>&1; then
    QEMU_DISK_IMG=$(cygpath -m "$DISK_IMG")
fi

echo "[OTGX_E2E] Booting Tinux QEMU (-m 512M -smp 2) and running live otgxd E2E suite..."
"$PYTHON_BIN" - "$KERNEL_BIN" "$QEMU_DISK_IMG" "$LOG_FILE" "$TIMEOUT_SEC" << 'PY_EOF'
import base64
import json
import os
import queue
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

kernel_bin, disk_img, log_path, timeout_s = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])

cmd = [
    "qemu-system-x86_64",
    "-kernel", kernel_bin,
    "-m", "512M",
    "-smp", "2",
    "-cpu", "qemu64,+smep,+smap",
    "-nographic",
    "-no-reboot",
    "-serial", "stdio",
    "-monitor", "none",
    "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
    "-drive", f"file={disk_img},format=raw,if=none,id=drv0",
    "-device", "virtio-blk-pci,drive=drv0,disable-legacy=on,disable-modern=off",
    "-netdev", "user,id=net0,net=10.0.3.0/24,dhcpstart=10.0.3.20,host=10.0.3.2,dns=10.0.3.3,hostfwd=tcp:127.0.0.1:18080-10.0.3.20:8080,hostfwd=tcp:127.0.0.1:18443-10.0.3.20:8443",
    "-device", "virtio-net-pci,netdev=net0,disable-legacy=on,disable-modern=off",
]

def run_qemu_session(mode, session_fn, deadline):
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        bufsize=0,
    )
    line_q = queue.Queue()
    buf_acc = bytearray()

    def reader():
        while True:
            chunk = proc.stdout.read(256)
            if not chunk:
                break
            log_fp.write(chunk)
            log_fp.flush()
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            buf_acc.extend(chunk)
            while b"\n" in buf_acc:
                idx = buf_acc.index(b"\n")
                line = bytes(buf_acc[:idx]).decode("utf-8", errors="replace")
                del buf_acc[: idx + 1]
                line_q.put(line)

    t = threading.Thread(target=reader, daemon=True)
    t.start()

    def send_line(s):
        for ch in (s + "\n").encode("ascii"):
            proc.stdin.write(bytes([ch]))
            proc.stdin.flush()
            time.sleep(0.005)

    def wait_for_marker(needle, m_deadline):
        while time.time() < m_deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"QEMU exited early (rc={proc.returncode}) before marker: {needle}")
            try:
                line = line_q.get(timeout=0.2)
                if needle in line:
                    return
            except queue.Empty:
                pass
        raise TimeoutError(f"Timed out waiting for marker: {needle}")

    def wait_healthz(h_deadline):
        last_err = None
        while time.time() < h_deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"QEMU exited while waiting for /healthz (rc={proc.returncode})")
            try:
                st, body = http_req("GET", "http://127.0.0.1:18080/healthz", timeout=2.0)
                if st == 200 and isinstance(body, dict) and body.get("status") == "ok":
                    return body
            except Exception as e:
                last_err = e
            time.sleep(0.25)
        raise TimeoutError(f"Timed out waiting for /healthz: {last_err}")

    try:
        wait_for_marker("[TINUX_INIT] Spawning interactive shell PID 1", min(deadline, time.time() + 30))
        time.sleep(0.5)
        print(f"\n[OTGX_E2E] Launching /mnt/otgxd with --backend {mode}...")
        send_line(f"/bin/otgx_launch_test {mode} &")
        wait_for_marker("otgxd ready", min(deadline, time.time() + 25))
        hz = wait_healthz(min(deadline, time.time() + 15))
        session_fn(hz, send_line)
        send_line("echo [OTGX_E2E] SESSION_DONE_" + mode)
        send_line("exit 0")
        rc = proc.wait(timeout=15)
        t.join(timeout=2.0)
        assert rc == 33, f"Expected QEMU exit code 33 for {mode}, got {rc}"
    except Exception:
        if proc.poll() is None:
            print(f"\n[OTGX_E2E] Diagnostic dump on failure ({mode}):")
            send_line("/bin/ps")
            time.sleep(0.5)
            send_line("/bin/cat /proc/net/tcp")
            time.sleep(0.5)
            send_line("/bin/cat /proc/syscalls")
            time.sleep(1.0)
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

log_fp = open(log_path, "wb")

def http_req(method, url, payload=None, timeout=10.0):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json", "Accept": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8")
        return resp.status, json.loads(raw) if raw.strip().startswith("{") or raw.strip().startswith("[") else raw

def mcp_call(req_id, tool_name, arguments):
    payload = {
        "jsonrpc": "2.0",
        "id": req_id,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": arguments},
    }
    st, resp = http_req("POST", "http://127.0.0.1:18080/mcp", payload, timeout=30.0)
    assert st == 200, f"MCP HTTP status {st}: {resp}"
    res = resp.get("result", {})
    assert res.get("isError") is False, f"MCP tool {tool_name} failed: {resp}"
    return res["structuredContent"]

def ieee8023_crc32(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (0xEDB88320 ^ (crc >> 1)) if (crc & 1) else (crc >> 1)
    return (~crc) & 0xFFFFFFFF

try:
    end_time = time.time() + timeout_s

    # ------------------------------------------------------------------
    # Phase A: Verify --backend tpacket and --backend af_packet fallback tiers
    # ------------------------------------------------------------------
    for mode, expected_tier in [("tpacket", "TpacketV3Fallback"), ("af_packet", "AfPacketFallback")]:
        def check_fallback(hz, _send, m=mode, exp=expected_tier):
            print(f"[OTGX_E2E] /healthz ({m}):", json.dumps(hz))
            for p in hz["ports"]:
                assert p["tier"] == exp, f"Expected {exp}, got {p['tier']}"
                assert p["timestamp_mode"] == "hardware_ptp", f"Expected hardware_ptp, got {p['timestamp_mode']}"
        run_qemu_session(mode, check_fallback, end_time)

    # ------------------------------------------------------------------
    # Phase B: Launch --backend auto (AfXdpZeroCopy + HardwarePtp) & Full E2E
    # ------------------------------------------------------------------
    def check_auto_e2e(hz_auto, send_line):
        print("[OTGX_E2E] /healthz (auto):", json.dumps(hz_auto))

        # 1) GET /healthz assertions
        assert hz_auto["tinux_phy_capabilities"]["supported"] is True, f"tinux_phy_capabilities not supported: {hz_auto}"
        for p in hz_auto["ports"]:
            assert p["tier"] == "AfXdpZeroCopy", f"Expected AfXdpZeroCopy, got {p['tier']}"
            assert p["timestamp_mode"] == "hardware_ptp", f"Expected hardware_ptp, got {p['timestamp_mode']}"
            assert p["tinux_phy_capabilities"]["supported"] is True
            assert p["tinux_phy_capabilities"]["max_speed_mbps"] == 800000

        # 2) OTG Layer1 400G -> traffic -> /monitor/metrics, then Layer1 800G
        for speed_str, expected_mbps in [("speed_400_gbps", 400000), ("speed_800_gbps", 800000)]:
            otg_cfg = {
                "ports": [
                    {"name": "p1", "location": "iface:veth0"},
                    {"name": "p2", "location": "iface:veth1"},
                ],
                "layer1": [{
                    "name": "l1_otgx",
                    "port_names": ["p1", "p2"],
                    "speed": speed_str,
                    "media": "fiber",
                    "auto_negotiate": True,
                    "signaling": "pam4_106_gbps",
                    "fec_mode": "rs_fec_kp4",
                }],
                "flows": [{
                    "name": "f_p1_p2",
                    "tx_rx": {"choice": "port", "port": {"tx_name": "p1", "rx_names": ["p2"]}},
                    "size": {"choice": "fixed", "fixed": 128},
                    "rate": {"choice": "pps", "pps": "500"},
                    "duration": {"choice": "fixed_packets", "fixed_packets": {"packets": 50, "gap": 12}},
                    "metrics": {"enable": True, "latency": {"enable": True, "mode": "store_forward"}},
                    "packet": [
                        {"choice": "ethernet", "ethernet": {"dst": {"choice": "value", "value": "02:54:4e:56:00:01"}, "src": {"choice": "value", "value": "02:54:4e:56:00:00"}}},
                        {"choice": "ipv4", "ipv4": {"src": {"choice": "value", "value": "10.0.0.1"}, "dst": {"choice": "value", "value": "10.0.0.2"}}},
                        {"choice": "udp", "udp": {"src_port": {"choice": "value", "value": 12000}, "dst_port": {"choice": "value", "value": 4789}}},
                    ],
                }],
            }
            st_cfg, res_cfg = http_req("POST", "http://127.0.0.1:18443/config", otg_cfg)
            assert st_cfg == 200, f"POST /config failed: {res_cfg}"

            _, hz_l1 = http_req("GET", "http://127.0.0.1:18080/healthz", timeout=5.0)
            for p in hz_l1["ports"]:
                l1 = p["layer1_effective"]
                assert l1 is not None and l1["applied"] is True, f"layer1_effective not applied: {p}"
                assert l1["effective_speed_mbps"] == expected_mbps, f"Expected speed {expected_mbps}, got {l1}"
                assert l1["effective_fec"] == "rs_fec", f"Expected effective_fec rs_fec, got {l1}"

            st_tx, _ = http_req("POST", "http://127.0.0.1:18443/control/transmit", {"state": "start"})
            assert st_tx == 200

            metrics_ok = False
            for _ in range(25):
                time.sleep(0.2)
                _, met = http_req("POST", "http://127.0.0.1:18443/monitor/metrics", {"choice": "flow_metrics"})
                fms = met.get("flow_metrics", [])
                if fms and fms[0].get("frames_rx", 0) > 0:
                    lat = fms[0].get("latency", {})
                    assert lat.get("average_ns", 0) >= 0 and "x_otgx_tail_latency_ns" in fms[0], f"Missing latency: {fms[0]}"
                    print(f"[OTGX_E2E] OTG {speed_str} metrics OK: frames_rx={fms[0]['frames_rx']}, avg_ns={lat.get('average_ns')}")
                    metrics_ok = True
                    break
            assert metrics_ok, f"OTG flow {speed_str} did not receive frames"
            _, _ = http_req("POST", "http://127.0.0.1:18443/control/transmit", {"state": "stop"})

        # 3) POST /mcp run_rfc2889_suite (forwarding_rate + errored_frame_filtering)
        rfc2889 = mcp_call(10, "run_rfc2889_suite", {
            "tx_port": "p1",
            "rx_port": "p2",
            "frame_size": 64,
            "tests": ["forwarding_rate", "errored_frame_filtering"],
        })
        print("[OTGX_E2E] RFC2889 result:", json.dumps(rfc2889))
        eff = rfc2889["results"]["errored_frame_filtering"]
        assert eff["status"] == "passed" and eff["passed"] is True, f"errored_frame_filtering failed: {eff}"
        for cls_name in ["bad_crc", "undersize_63b", "oversize_jabber", "alignment_error", "dribble_bit"]:
            assert eff["categories"][cls_name]["passed"] is True, f"Error class {cls_name} failed: {eff['categories']}"

        # 4) BMWG apply_bmwg_yang_config with explicit bad-FCS frame-data
        bad_frame = bytearray([0x55] * 64)
        bad_frame[0:6] = bytes([0x02, 0x54, 0x4E, 0x56, 0x00, 0x01])
        bad_frame[6:12] = bytes([0x02, 0x54, 0x4E, 0x56, 0x00, 0x00])
        bad_frame[12:14] = struct.pack(">H", 0x88B5)
        good_fcs = ieee8023_crc32(bytes(bad_frame[:60]))
        bad_fcs = good_fcs ^ 0xDEADBEEF
        bad_frame[60:64] = struct.pack("<I", bad_fcs)
        frame_b64 = base64.b64encode(bytes(bad_frame)).decode("ascii")

        bmwg_res = mcp_call(11, "apply_bmwg_yang_config", {
            "mode": "replace",
            "yang_json": {
                "ietf-interfaces:interfaces": {
                    "interface": [
                        {
                            "name": "p1",
                            "type": "ianaift:ethernetCsmacd",
                            "ietf-traffic-generator:traffic-generator": {
                                "testframe-type": "ietf-traffic-generator:dynamic",
                                "frame-size": 64,
                                "frame-data": frame_b64,
                                "gap": "12",
                                "total-frames": "5",
                            },
                        },
                        {
                            "name": "p2",
                            "type": "ianaift:ethernetCsmacd",
                            "ietf-traffic-analyzer:traffic-analyzer": {},
                        },
                    ]
                }
            },
        })
        assert bmwg_res["applied"] is True, f"BMWG apply failed: {bmwg_res}"

        bmwg_ok = False
        for _ in range(25):
            time.sleep(0.2)
            snap = mcp_call(12, "get_telemetry_snapshot", {})
            p2_snap = next((p for p in snap["ports"] if p["name"] == "p2"), None)
            if p2_snap and p2_snap.get("rx_errors", 0) >= 5:
                print("[OTGX_E2E] BMWG bad-FCS analyzer detection OK:", json.dumps(p2_snap))
                bmwg_ok = True
                break
        assert bmwg_ok, "BMWG analyzer on p2 did not detect intentional bad-FCS frames"
        send_line("echo [OTGX_E2E] ALL_TESTS_PASS")

    run_qemu_session("auto", check_auto_e2e, end_time)

finally:
    log_fp.close()

log_text = open(log_path, "r", encoding="utf-8", errors="replace").read()
assert "[TINUX_TEST] PASS: TASK-047" in log_text, "Missing [TINUX_TEST] PASS: TASK-047 in QEMU log"
assert "[OTGX_E2E] ALL_TESTS_PASS" in log_text, "Missing [OTGX_E2E] ALL_TESTS_PASS"
print("[OTGX_E2E] SUCCESS: TASK-047 live otgxd-on-Tinux E2E verified cleanly!")
PY_EOF
