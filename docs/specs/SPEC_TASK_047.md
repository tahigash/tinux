# Specification: TASK-047 -- Live Static x86_64-musl otgxd Execution & Full E2E Verification in Tinux QEMU

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/AF_PACKET_XDP_PHC.md` Section 5.2 and draft `SPEC_TASK_047.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit zero-binary-artifact git compliance (`scripts/check_license_guardrails.py`), runtime `x86_64-unknown-linux-musl` static build of `otgxd` into `.cache/` or `/tmp/`, QEMU multi-NIC + `veth0<->veth1` + `br0` DUT topology, and automated E2E coverage across OTG, BMWG, MCP, RFC 2889, Layer-1 `ethtool`, and HW-PTP.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Wire the QEMU E2E harness, run live static `otgxd` inside Tinux QEMU, and pass all Phase 1, Phase 2, and Phase 3 regression gates.

---

## 0. Builder Agent Operating Rules

Do NOT commit any compiled `otgxd` binary or `.img`/`.cpio`/`.tar` archive to git (`scripts/check_license_guardrails.py` MUST exit `0`). Compile `otgxd` (`x86_64-unknown-linux-musl`) strictly at test runtime into `.cache/` or `/tmp/`.

---

## 1. Environment & Runtime Constraints

* Guest memory: configure QEMU with sufficient RAM (e.g. `TINUX_QEMU_MEM=512M` or `1024M`) to host the ~25-35 MiB static `otgxd` ELF, Tokio worker threads, UMEM slabs, and kernel VMA/heap tables.
* Mount or stage `otgxd` via `virtio-fs` or runtime-generated `ext2` disk image under `.cache/` / `/tmp/`.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-047`
* **Title:** Live Static `x86_64-musl` `otgxd` Execution Inside Tinux QEMU with Full OTG / BMWG / MCP / RFC 2889 / L1 / HW-PTP E2E Verification
* **Subsystem:** `scripts`, `user`, `net`, `otgxd` E2E
* **Target Files to Create/Modify:**
  * `scripts/verify_otgxd_qemu.sh` (Create: builds static `x86_64-unknown-linux-musl` `otgxd` into `.cache/`, prepares runtime `ext2`/`virtiofs` root, boots Tinux QEMU with multi-NIC VirtIO-Net, executes full E2E matrix, and audits markers)
  * `scripts/verify_qemu.sh` (Modify: dispatch `TASK-047` to `verify_otgxd_qemu.sh`)
  * `src/main.zig` (Modify: add `TaskId.TASK_047` boot profile if needed)
  * `PROGRESS.md` & `REGRESSION_REPORT.md` (Modify: record Phase 3 completion after all checks pass)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Created: multi-NIC VirtIO-Net, `veth0<->veth1`, `br0` DUT, `/dev/ptp0` `CLOCK_TAI`, `SIOCETHTOOL`, `AF_NETLINK`)
  * `docs/architecture/AF_PACKET_XDP_PHC.md` (Created: Section 5.2 Live Static `x86_64-musl` `otgxd` Inside Tinux QEMU)
  * `docs/architecture/PHASE2_ARCHITECTURE.md` (Referenced: zero-binary-artifact Tier 2 verification rules)
* **Normative Public Specifications:**
  * Open Traffic Generator (OTG) API Specification (REST / gRPC / YAML flow & port metrics)
  * IETF RFC 2544 & RFC 2889 (BMWG Throughput, Latency, Frame Loss, Errored Frame Filtering)
  * Model Context Protocol (MCP) JSON-RPC Transport Specification
  * Linux x86_64 Static musl ELF ABI & POSIX.1-2024
* **Original Implementation Attestation:**
  * All Tinux kernel subsystems and QEMU verification harnesses are implemented from scratch based exclusively on public specifications. All test binaries (`otgxd`) are compiled strictly at test runtime into `.cache/` or `/tmp/` with zero prebuilt artifacts committed to git.

---

## 3. End-to-End Verification Matrix Inside Live Tinux QEMU

1. **Runtime Boot & Discovery:**
   * Static `x86_64-unknown-linux-musl` `otgxd` starts inside Tinux QEMU, initializes Tokio multi-thread runtime (`prctl`, `epoll`, `futex` bitsets, `eventfd`, `timerfd`), and reads `/proc/tinux_phy` + `PACKET_TINUX_PHY_CAP (0x7F00)`.
2. **Backend Tier & Clock Selection:**
   * `otgxd` reports `AfXdpZeroCopy` (`XDP_TINUX_ATTACH_NATIVE = 0x7F20` + 32B UMEM headroom `TinuxPhyMeta`) and `HardwarePtp` (`/dev/ptp0` + `CLOCK_TAI` + `hw_ts_ns`).
3. **Layer-1 & Netlink Control:**
   * `otgxd` configures `veth0 <-> veth1` via `AF_NETLINK` (`IFF_UP`, `IFF_PROMISC`, `MTU`) and `SIOCETHTOOL` (`400G`/`800G`, `PAM4`, `RS-FEC-KP4`, Pause/PFC), reflected in `/sys/class/net/*` and `/proc/tinux_phy`.
4. **OTG / BMWG / RFC 2889 / MCP Execution:**
   * Runs OTG traffic generation & capture across `veth0 <-> veth1` (`raw_phy_wire`).
   * Runs BMWG RFC 2544 throughput/latency and bad-FCS verification.
   * Runs RFC 2889 `errored_frame_filtering` (Bad CRC, `<64B` Undersize, Oversize, Dribble, Alignment) against `ieee8023_dut` / `br0` verifying zero leaked errored frames and accurate `rx_*_errors` counters.
   * Exercises `otgxd` MCP/control-plane endpoint inside the guest or over VirtIO-Net.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
python scripts/check_hal_boundary.py
bash scripts/check_specs.sh
zig build test --summary all
bash scripts/verify_qemu.sh TASK-047 120
```

* All Tier 0 guardrails and Tier 1 `zig build test` pass with exit `0`.
* Live QEMU `otgxd` E2E run prints `[OTGX_E2E] ALL_TESTS_PASS` and `[TINUX_TEST] PASS: TASK-047` with zero `#PF`/`#GP`/panics, and cumulative Phase 1/2/3 regressions remain green.
