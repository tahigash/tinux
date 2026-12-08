# Specification: TASK-042 -- Multi-NIC VirtIO-Net, Virtual PHY (400G/800G, PAM4, FEC), NetDev, veth & L2 Bridge DUT

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/OTGX_PHY_NETDEV.md` Sections 3..5.1 and draft `SPEC_TASK_042.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit IEEE 802.3 CRC-32 (`0xEDB88320`), 32B `PhyFrameMeta` layout, `NetDev` lock ordering (`net_lock` / `netdev_lock`), `eth0` singleton backward compatibility for `TASK-017`..`TASK-040`, no-pad undersize TX, `veth0<->veth1` `raw_phy_wire` vs `ieee8023_dut` bridge modes, and dynamic `/sys/class/net` + `/proc/tinux_phy`.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 `zig build test`, and Tier 2 QEMU `TASK-042` + cumulative regressions.

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms, pure 7-bit ASCII, LF line endings, HAL boundaries (`scripts/check_hal_boundary.py`), and lock-ordering rules. Preserve all existing `virtio_net` singleton functions for `eth0` so `TASK-017`..`TASK-040` remain unbroken.

---

## 1. Zig Idiom Cheat Sheet (Zig 0.17.1)

* `extern struct` with `comptime` `@sizeOf`/`@offsetOf` checks for all wire/ABI headers (`PhyFrameMeta` == 32B).
* `std.ArrayListUnmanaged`, labeled `sw: switch`, `@branchHint`, `callconv(.c)`.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-042`
* **Title:** IEEE 802.3 CRC-32, Virtual PHY (`400G/800G`, PAM4, FEC), Multi-NIC VirtIO-Net (`eth0..3`), `NetDev` Table, `veth0<->veth1`, L2 Bridge DUT & `/sys/class/net` + `/proc/tinux_phy`
* **Subsystem:** `net/crc32`, `net/phy`, `net/netdev`, `net/veth`, `net/bridge`, `drivers/virtio_net`, `fs/{sysfs,procfs}`
* **Target Files to Create/Modify:**
  * `src/net/crc32.zig` (Create: IEEE 802.3 CRC-32 `0xEDB88320`, `computeFcs`, `verifyFcs`)
  * `src/net/phy.zig` (Create: `PhyConfig`, `PhyFrameMeta` 32B, `PhyStats`, `HwtstampConfig`, L1 speed/signaling/FEC/Pause/PFC, `validateRxFrame`, `checkLinkCompatibility`)
  * `src/net/netdev.zig` (Create: `MAX_NETDEVS = 16` registry, `lo`, `eth0..3`, `veth*`, `br0`, raw L2 RX taps, `transmitRawL2`, `deliverRxL2`)
  * `src/net/veth.zig` (Create: default `veth0<->veth1`, `createVethPair`, `deleteVeth`, `raw_phy_wire` vs `ieee8023_dut` dispatch)
  * `src/net/bridge.zig` (Create: L2 FDB learning bridge & RFC 2889 IEEE 802.3 errored-frame DUT filter)
  * `src/drivers/pci.zig` (Modify: multi-device VirtIO-Net PCI scan up to 4 NICs)
  * `src/drivers/virtio_net.zig` (Modify: multi-NIC `eth0..3` instances, `clock.nowPhcNs()` RX stamping, skip zero-pad when undersize/raw TX, preserve `eth0` singleton exports)
  * `src/net/netstack.zig` (Modify: initialize `netdev` & `veth` and bridge/route through `NetDev` `ifindex`)
  * `src/fs/sysfs.zig` (Modify: dynamic `/sys/class/net/<dev>/*` and `statistics/*` for all registered `NetDev`s)
  * `src/fs/procfs.zig` (Modify: `/proc/net/dev` for all `NetDev`s, add `/proc/tinux_phy`)
  * `src/host_tests.zig` (Modify: CRC-32 IEEE test vectors, `PhyFrameMeta` 32B layout, `validateRxFrame` undersize/oversize/bad-CRC/dribble/alignment, `veth` + `bridge` unit tests)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Created: Sections 3..5.1 covering IEEE 802.3 CRC-32, Virtual PHY, Multi-NIC VirtIO-Net, `NetDev`, `veth`, L2 Bridge DUT, `/sys/class/net`, and `/proc/tinux_phy`)
  * `docs/architecture/NETWORK_TCP_STACK.md` (Referenced: VirtIO-Net PCI transport & `net_lock` release-before-dispatch invariant)
* **Normative Public Specifications:**
  * IEEE Std 802.3-2022 (Ethernet MAC frame format, 32-bit CRC FCS polynomial `0x04C11DB7` / `0xEDB88320`, 64B min frame, Clause 74/91/108/119 FEC, 400GBASE/800GBASE PAM4 PMDs, Clause 31B Pause)
  * IEEE Std 802.1Qbb (Priority-based Flow Control) & IEEE Std 802.1Q (MAC Bridge Learning & Forwarding)
  * IETF RFC 2889 (Benchmarking Methodology for LAN Switching Devices -- Errored Frame Filtering)
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Section 5.1 Network Device)
  * Linux `sysfs(5)` (`/sys/class/net`) & `proc(5)` (`/proc/net/dev`) behavioral contracts
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, DPDK, Open vSwitch, or any external repository.

---

## 3. Exact Data Structures & Functional Contracts

### 3.1 `src/net/crc32.zig`

* `pub fn computeFcs(data: []const u8) u32`
* `pub fn verifyFcs(frame_with_fcs: []const u8) bool`
* Known vector: IEEE 802.3 CRC-32 of `"123456789"` equals `0xCBF43926`; a valid 60-byte payload + 4-byte LE FCS passes `verifyFcs`.

### 3.2 `src/net/phy.zig` & `src/net/netdev.zig`

* `PhyFrameMeta` (`extern struct`, exact 32 bytes, `magic = 0x544E584D`, `flags` bits `0..7`: `HAS_FCS`, `BAD_CRC`, `UNDERSIZE`, `OVERSIZE`, `DRIBBLE`, `ALIGNMENT`, `TX_RAW_FCS`, `HW_TIMESTAMP`, `fcs_wire`, `fcs_computed`, `wire_bit_len`, `reserved`, `hw_ts_ns`).
* `PhyConfig` supports speeds `10..800000` Mbps, duplex, media (`tp`, `mii`, `fibre`), `autoneg`, signaling (`auto`, `nrz`, `pam4_53g`, `pam4_106g`), FEC (`auto`, `no_fec`, `baser_fec`, `rs_fec`, `rs_fec_kp4`, `llrs_fec`), Pause RX/TX, PFC 8-bit priority mask, and `HwtstampConfig`.
* `NetDev` (`MAX_NETDEVS = 16`, 1-based `ifindex`): `lo` (`ifindex=1`), `eth0..eth3`, `veth0`/`veth1`, `br0`.
* `LinkMode`: `ieee8023_mac_filter (0)`, `raw_phy_wire (1)`, `ieee8023_dut (2)`.

### 3.3 `veth0 <-> veth1` & `bridge.zig` Filtering Rules

* `raw_phy_wire`: transfers frame bytes + `PhyFrameMeta` verbatim from sender to peer RX taps (preserving bad CRC, `<64B` undersize, oversize, nibble dribble, and alignment errors).
* `ieee8023_dut` / `bridge.zig`: validates every ingress frame with `phy.validateRxFrame`; drops errored frames while incrementing `rx_errors` and specific `rx_crc_errors` / `rx_length_errors` / `rx_frame_errors` / `rx_over_errors` counters, and forwards valid frames via FDB lookup.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_hal_boundary.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build
zig build test --summary all
bash scripts/verify_qemu.sh TASK-042 60
```

* `zig build test` passes CRC-32, `PhyFrameMeta` layout, L1 validation, `NetDev`, `veth`, and `bridge` tests with zero leaks.
* QEMU `TASK-042` verifies multi-NIC `eth*`, `veth0<->veth1`, `/sys/class/net/veth0/statistics/*`, `/proc/net/dev`, `/proc/tinux_phy`, and `[TINUX_TEST] PASS: TASK-042`.
