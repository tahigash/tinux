# Specification: TASK-046 -- Cross-Repo otgx Tinux Raw-PHY Integration (tinux_phy.rs, AfXdpZeroCopy, HardwarePtp & RFC 2889 / BMWG)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/AF_PACKET_XDP_PHC.md` Section 5.1 and draft `SPEC_TASK_046.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit exact ABI parity between Tinux `src/uapi/linux.zig` and `otgx/crates/otgx-dp/src/tinux_phy.rs`, safe runtime probing with standard Linux fallback (`ENOPROTOOPT`/`EINVAL`), `AfXdpZeroCopy` + `HardwarePtp` selection, and real RFC 2889 `errored_frame_filtering` + BMWG bad-FCS execution.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Rust inside `C:\Users\takashi\Documents\otgx` without breaking standard Linux host tests, and verify both `cargo test` in `otgx` and ABI parity against Tinux.

---

## 0. Builder Agent Operating Rules

This milestone operates across the companion `otgx` Rust workspace (`C:\Users\takashi\Documents\otgx`) while preserving 100% standard Linux compatibility. Every constant, magic number, and `#[repr(C)]` struct layout in `tinux_phy.rs` MUST match Tinux's frozen Raw-PHY ABI (`TASK-044` / `TASK-045`) byte-for-byte.

---

## 1. Cross-Repo ABI Parity Rules

* Rust `#[repr(C)]` structs (`TinuxPhyCap`, `TinuxPhyMeta`) MUST include unit tests asserting `size_of == 32` and exact field offsets matching `docs/architecture/AF_PACKET_XDP_PHC.md`.
* Probing `PACKET_TINUX_PHY_CAP (0x7F00)` MUST treat `ENOPROTOOPT` / `EINVAL` / `EOPNOTSUPP` as "standard Linux host" and fall back transparently to standard `AF_XDP` / `TPACKET_V3` / `AF_PACKET` / `SO_TIMESTAMPING` paths.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-046`
* **Title:** Cross-Repo `otgx` Tinux Raw-PHY Integration (`tinux_phy.rs`, `AfXdpZeroCopy`, `HardwarePtp`, RFC 2889 `errored_frame_filtering` & BMWG Bad-FCS)
* **Subsystem:** `otgx-dp`, `otgx-frontend-bmwg`, `otgxd` (cross-repo `C:\Users\takashi\Documents\otgx`)
* **Target Files to Create/Modify (in `otgx`):**
  * `crates/otgx-dp/src/tinux_phy.rs` (Create: frozen ABI constants `0x7F00..0x7F20`, `#[repr(C)]` `TinuxPhyCap` 32B & `TinuxPhyMeta` 32B, `probe_tinux_phy`, `set_tinux_phy_mode`, `set_tinux_link_mode`, `attach_tinux_xdp_native`, UMEM 32B headroom helpers, `cmsg` encode/decode)
  * `crates/otgx-dp/src/lib.rs` (Modify: export `pub mod tinux_phy`)
  * `crates/otgx-dp/src/af_packet.rs` & `tpacket_v3.rs` (Modify: enable `PACKET_TINUX_PHY_MODE` & `SCM_TINUX_PHY_META`/`TX` when `probe_tinux_phy` succeeds; preserve standard Linux fallback)
  * `crates/otgx-dp/src/af_xdp.rs` & `umem.rs` (Modify: support `XDP_TINUX_ATTACH_NATIVE (0x7F20)`, `BackendTier::AfXdpZeroCopy` selection on Tinux, and 32B headroom `TinuxPhyMeta` RX/TX parsing)
  * `crates/otgx-dp/src/clock.rs` (Modify: select `TimestampMode::HardwarePtp` when Tinux PHC `/dev/ptp0` / `CLOCK_TAI` / `TinuxPhyMeta.hw_ts_ns` is available)
  * `crates/otgx-dp/src/worker.rs` & `crates/otgx-frontend-bmwg/src/tests.rs` (Modify: wire real RFC 2889 `errored_frame_filtering` [Bad CRC, Undersize `<64B`, Oversize, Dribble, Alignment] and BMWG bad-FCS generation/verification via `tinux_phy`, keeping simulated/standard Linux fallback)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/AF_PACKET_XDP_PHC.md` (Created: Section 5.1 `otgx-dp/src/tinux_phy.rs` & Frozen Raw-PHY ABI)
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Created: Sections 2..5 `CLOCK_TAI`, `/dev/ptp0`, `veth`/`bridge` DUT error filtering, `SIOCETHTOOL`, `AF_NETLINK`)
* **Normative Public Specifications:**
  * IETF RFC 2544 (Benchmarking Methodology for Network Interconnect Devices)
  * IETF RFC 2889 (Benchmarking Methodology for LAN Switching Devices -- Section 5.8 Errored Frame Filtering)
  * IEEE Std 802.3-2022 (Ethernet FCS, Bad CRC, Undersize `<64B`, Oversize, Alignment/Dribble)
  * Linux x86_64 UAPI (`AF_PACKET`, `AF_XDP`, `SO_TIMESTAMPING`, `SIOCETHTOOL`, `NETLINK_ROUTE`)
* **Original Implementation Attestation:**
  * This cross-repo integration is designed and implemented completely from scratch in Rust based exclusively on the frozen Tinux Raw-PHY ABI specification and the public RFC/IEEE standards above. Zero external GPL or third-party proprietary code is copied.

---

## 3. Cross-Repo Functional Requirements

1. **`tinux_phy.rs` ABI Parity:**
   * `TinuxPhyCap`: `magic = 0x544E5850` (`'TNXP'`), `version = 1`, `caps` bits `0..9`, `max_speed_mbps = 800_000`, `phc_clock_id = 0` (`32` bytes).
   * `TinuxPhyMeta`: `magic = 0x544E584D` (`'TNXM'`), `flags`, `fcs_wire`, `fcs_computed`, `wire_bit_len`, `reserved`, `hw_ts_ns` (`32` bytes).
   * Options: `PACKET_TINUX_PHY_CAP = 0x7F00`, `PACKET_TINUX_PHY_MODE = 0x7F01`, `PACKET_TINUX_LINK_MODE = 0x7F02`, `SCM_TINUX_PHY_META = 0x7F10`, `SCM_TINUX_PHY_TX = 0x7F11`, `XDP_TINUX_ATTACH_NATIVE = 0x7F20`.
2. **Real RFC 2889 Errored Frame Filtering:**
   * Generates genuine Bad CRC, Undersize (`<64B`), Oversize (`>MTU+18B`), Dribble, and Alignment frames over `raw_phy_wire` / `ieee8023_dut` and verifies DUT port drops every errored frame while passing valid control/test frames.
3. **Zero Regression on Standard Linux:**
   * All existing `otgx` unit and integration tests continue passing on non-Tinux Linux hosts where `PACKET_TINUX_PHY_CAP` returns `ENOPROTOOPT`.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
cargo test --manifest-path C:/Users/takashi/Documents/otgx/Cargo.toml --workspace
```

* `otgx` workspace tests pass (`tinux_phy` ABI layout tests, fallback tests, `AfXdpZeroCopy` headroom tests, `HardwarePtp` tests, RFC 2889 errored frame filtering, and BMWG bad-FCS tests).
* `tinux` Tier 0 governance checks remain green.
