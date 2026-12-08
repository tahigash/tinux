# Specification: TASK-044 -- AF_PACKET SOCK_RAW, TPACKET_V3 RX / TPACKET_V2 TX mmap Rings & Tinux Raw-PHY ABI

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/AF_PACKET_XDP_PHC.md` Sections 2..3 and draft `SPEC_TASK_044.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit `SockAddrLl` (20B), `TpacketReq3` (28B), `TpacketBlockDesc` (48B), `Tpacket3Hdr` (48B), `Tpacket2Hdr` (32B), `TinuxPhyCap` (32B `0x544E5850`), `TinuxPhyMeta` (32B `0x544E584D`), `SOL_PACKET (263)` options `0x7F00..0x7F11`, VMA `mmap` page sharing & cleanup, and Raw-PHY L1/L2 error injection/capture.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 `zig build test`, and Tier 2 QEMU `TASK-044` + cumulative regressions.

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms, pure 7-bit ASCII, LF line endings, `uaccess` TCB boundaries, and `comptime` `@sizeOf`/`@offsetOf` assertions on all UAPI structs.

---

## 1. Zig Idiom Cheat Sheet (Zig 0.17.1)

* Use `extern struct` with `comptime` checks for `SockAddrLl`, `PacketMreq`, `TpacketStats`, `TpacketReq`, `TpacketReq3`, `TpacketBlockDesc`, `Tpacket3Hdr`, `Tpacket2Hdr`, `TinuxPhyCap`, and `TinuxPhyMeta`.
* Ring page shared memory uses kernel-allocated physical frames mapped into user VMAs with proper `pmm.incRef`/`decRef` lifecycle on `munmap` / `close`.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-044`
* **Title:** `AF_PACKET` (`SOCK_RAW` / `SOCK_DGRAM`), `TPACKET_V3` RX / `TPACKET_V2` TX `mmap` Rings & Frozen Tinux Raw-PHY ABI
* **Subsystem:** `net/packet`, `net/phy`, `mm/vma`, `uapi/linux`, `personality/linux`
* **Target Files to Create/Modify:**
  * `src/uapi/linux.zig` (Modify: add `AF_PACKET=17`, `SOL_PACKET=263`, `PACKET_*` standard options, `PACKET_TINUX_PHY_CAP=0x7F00`, `PACKET_TINUX_PHY_MODE=0x7F01`, `PACKET_TINUX_LINK_MODE=0x7F02`, `SCM_TINUX_PHY_META=0x7F10`, `SCM_TINUX_PHY_TX=0x7F11`, `TinuxPhyCap`, `TinuxPhyMeta`, `SockAddrLl`, `Tpacket*` structs)
  * `src/net/packet.zig` (Create: `AF_PACKET` socket state, `TPACKET_V3` RX block ring producer, `TPACKET_V2` TX ring consumer, fallback packet queue, `TinuxPhyCap`/`MODE`/`LINK_MODE` handling, `NetDev` tap callback)
  * `src/net/socket.zig` (Modify: integrate `AF_PACKET` domain and `pollMask` readiness for `TPACKET` rings)
  * `src/personality/linux/sys_net.zig` (Modify: `AF_PACKET` `bind`/`sendto`/`recvfrom`/`sendmsg`/`recvmsg`/`setsockopt`/`getsockopt` with `SCM_TINUX_PHY_META`/`TX`)
  * `src/personality/linux/sys_mm.zig` + `src/mm/vma.zig` (Modify: `mmap` backing for `AF_PACKET` `FdKind.SOCKET` RX/TX ring pages)
  * `src/host_tests.zig` (Modify: `TinuxPhyCap` 32B / `TinuxPhyMeta` 32B / `Tpacket*` ABI assertions, `TPACKET_V3` RX & `TPACKET_V2` TX ring wraparound tests, Raw-PHY error flag propagation tests)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/AF_PACKET_XDP_PHC.md` (Created: Sections 2..3 Frozen Tinux Raw-PHY ABI, `AF_PACKET` & `TPACKET_V3`/`V2` `mmap` rings)
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Referenced: `PhyFrameMeta`, IEEE 802.3 CRC-32, `NetDev` raw L2 taps & `veth` modes)
* **Normative Public Specifications:**
  * Linux x86_64 UAPI (`packet(7)`, `linux/if_packet.h`, `TPACKET_V2` / `TPACKET_V3` memory-mapped packet ring specification)
  * POSIX.1-2024 (`socket`, `bind`, `mmap`, `sendmsg`, `recvmsg`, `poll`)
  * IEEE Std 802.3-2022 (Ethernet FCS, minimum 64-byte frame, alignment/dribble octets)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, libpcap, DPDK, musl, or any external repository.

---

## 3. Frozen Tinux Raw-PHY ABI & Ring Contracts

### 3.1 `SOL_PACKET` (`263`) Options

* `PACKET_TINUX_PHY_CAP (0x7F00)`: `getsockopt` writes 32-byte `TinuxPhyCap` (`magic = 0x544E5850`, `version = 1`, `caps = 0x3FF` bits `0..9`, `max_speed_mbps = 800000`, `phc_clock_id = 0`, `reserved = .{0, 0}`).
* `PACKET_TINUX_PHY_MODE (0x7F01)`: `u32` bitmask:
  * `RX_ERRORED = 1 << 0`
  * `RX_FCS = 1 << 1`
  * `TX_RAW_FCS = 1 << 2`
  * `TX_ALLOW_UNDERSIZE = 1 << 3`
* `PACKET_TINUX_LINK_MODE (0x7F02)`: `u32` (`0 = ieee8023_mac_filter`, `1 = raw_phy_wire`, `2 = ieee8023_dut`) updating the bound `NetDev` link mode.
* `SCM_TINUX_PHY_META (0x7F10)` / `SCM_TINUX_PHY_TX (0x7F11)`: `cmsg` level `SOL_PACKET (263)` carrying 32-byte `TinuxPhyMeta` (`magic = 0x544E584D`, `flags`, `fcs_wire`, `fcs_computed`, `wire_bit_len`, `reserved`, `hw_ts_ns`).

### 3.2 `TPACKET_V3` RX & `TPACKET_V2` TX Ring Formats

* `TpacketBlockDesc` (`48B`), `Tpacket3Hdr` (`48B`), `Tpacket2Hdr` (`32B`, `TPACKET2_HDRLEN_ALIGNED = 32`), `TpacketReq` (`16B`), `TpacketReq3` (`28B`).
* `TP_STATUS_KERNEL = 0`, `TP_STATUS_USER = 1 << 0`, `TP_STATUS_SEND_REQUEST = 1 << 0`, `TP_STATUS_SENDING = 1 << 1`, `TP_STATUS_TS_RAW_HARDWARE = 1 << 31`.
* Both `TPACKET_V3` RX and `recvmsg(SCM_TINUX_PHY_META)` deliver Bad CRC, Undersize (`<64B`), Oversize, Dribble, Alignment, and raw FCS frames unmodified when `raw_phy_wire` and `PACKET_TINUX_PHY_MODE` flags are active.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build
zig build test --summary all
bash scripts/verify_qemu.sh TASK-044 60
```

* `zig build test` verifies all `TPACKET`/`TinuxPhy*` struct sizes/offsets and ring wraparound invariants with zero leaks.
* QEMU `TASK-044` exercises `PACKET_TINUX_PHY_CAP` (`0x7F00`), `TPACKET_V2` TX -> `veth0<->veth1` (`raw_phy_wire`) -> `TPACKET_V3` RX + `SCM_TINUX_PHY_META`/`SCM_TINUX_PHY_TX` for Bad CRC, 40B Undersize, Oversize, Dribble (`wire_bit_len % 8 != 0`), Alignment, and raw 4B FCS round-trip, printing `[TINUX_TEST] PASS: TASK-044`.
