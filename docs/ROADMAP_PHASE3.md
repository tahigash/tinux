# Tinux Phase 3 Development Roadmap (TASK-041 .. TASK-047)

> **Document Status:** ACTIVE ROADMAP
> **Baseline:** Phase 2 Complete (`TASK-001` .. `TASK-040`, Zig `0.17.1`)
> **Target Architecture:** `x86_64` (primary QEMU / `otgxd` static musl target)
> **License:** Dual-licensed under `MIT OR Apache-2.0`

---

## 1. Executive Vision

Phase 2 (`TASK-021` .. `TASK-040`) transformed Tinux into a practical Linux ABI-compatible microVM kernel with preemptive SMP, CoW virtual memory, persistent `ext2` and `virtio-fs`, external RFC 9293 TCP/IPv4, `io_uring`, PTYs, and AArch64 HAL support.

Phase 3 (`TASK-041` .. `TASK-047`) elevates Tinux into a **wire-accurate, hardware-grade Open Traffic Generator (OTG) and BMWG RFC 2544/2889 kernel platform** capable of executing the unmodified static `x86_64-unknown-linux-musl` `otgxd` daemon natively inside QEMU, complete with:

1. **Nanosecond Calibrated Clocks & PHC (`TASK-041`):** CPUID/PIT-calibrated RDTSC monotonic/realtime/TAI clocks (`CLOCK_TAI = 11`), `/dev/ptp0` IEEE 1588 PHC character device, nanosecond-resolution `futex` relative/absolute bitset timeouts, and kernel resource scaling (`MAX_OPEN_FILES = 128`, `MAX_VMAS = 512`, `MAX_BRK_GROWTH = 128 MiB`, 64 MiB files, large static ELF loading) for Tokio/musl runtimes.
2. **Multi-NIC VirtIO-Net, Virtual PHY & L2 DUT Switching (`TASK-042`):** Up to 4 VirtIO-Net NICs (`eth0..eth3`), a unified `NetDev` registry, default `veth0 <-> veth1` wire pair, IEEE 802.3 CRC-32 FCS computation/verification, Virtual PHY Layer-1 emulation (`10M..800G`, NRZ/PAM4, RS-FEC/KP4/BASE-R/LLRS, IEEE 802.3x Pause, 802.1Qbb PFC), L2 bridge DUT error-filtering mode, `/sys/class/net/*`, and `/proc/tinux_phy`.
3. **Full Linux Network Control Plane & Socket Ancillary Data (`TASK-043`):** Heap-backed socket scaling, `SOCKET_OPS.ioctl` (`SIOCGIF*`, `SIOCETHTOOL` 400G/800G/PAM4/FEC, `SIOCSHWTSTAMP`), `AF_NETLINK` (`NETLINK_ROUTE`), `SO_TIMESTAMPING` / `SO_TXTIME` / `SO_NOFCS`, and `sendmsg`/`recvmsg` `cmsg` ancillary transport.
4. **Zero-Copy Packet Rings & Tinux Raw-PHY ABI (`TASK-044`):** `AF_PACKET` (`SOCK_RAW`/`SOCK_DGRAM`) with mmap-backed `TPACKET_V3` RX and `TPACKET_V2` TX rings plus the frozen **Tinux Raw-PHY ABI** (`SOL_PACKET = 263`: `PACKET_TINUX_PHY_CAP = 0x7F00`, `PACKET_TINUX_PHY_MODE = 0x7F01`, `PACKET_TINUX_LINK_MODE = 0x7F02`, `SCM_TINUX_PHY_META = 0x7F10`, `SCM_TINUX_PHY_TX = 0x7F11`) for sub-64B undersize, oversize, bad CRC, nibble dribble, alignment, and raw FCS injection/capture.
5. **AF_XDP Zero-Copy & Native Split-Path XDP (`TASK-045`):** `AF_XDP` (`44`) UMEM + 4-ring (`RX`/`TX`/`FILL`/`COMPLETION`) zero-copy transport with 32-byte UMEM headroom `TinuxPhyMeta`, minimal `SYS_BPF` (`321`) maps/programs (`XSKMAP`, `HASH`, `ARRAY`), and `SOL_XDP` (`283`) `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) split-path classifier.
6. **Cross-Repo `otgx` Integration (`TASK-046`):** `otgx-dp` `tinux_phy.rs` probing and integration (`AfXdpZeroCopy`, `HardwarePtp`, real RFC 2889 `errored_frame_filtering`, BMWG bad-FCS injection/counting) while preserving clean fallback on standard Linux kernels.
7. **Live `otgxd` E2E Verification Inside Tinux QEMU (`TASK-047`):** Source-built static `x86_64-musl` `otgxd` running inside Tinux QEMU with end-to-end verification across OTG, BMWG, MCP, RFC 2889, Layer-1 `ethtool`, and hardware PTP timestamping.

---

## 2. Originality & Governance Statement

> **Originality Boundary Statement:**
> Every Phase 3 kernel subsystem in Tinux is designed and implemented completely from scratch in Zig `0.17.1` exclusively from normative public specifications (POSIX.1-2024, Linux x86_64 UAPI syscall/socket/netlink/ethtool/PTP/AF_XDP ABI contracts, IEEE 802.3 Ethernet, IEEE 1588 PTP, IETF RFC 2544 / RFC 2889, Intel SDM, and OASIS VirtIO 1.2). Zero source code, headers, or comments may be copied or adapted from Linux, DPDK, libbpf, iproute2, or any third-party GPL/external repository.

All Phase 3 specifications strictly obey Tinux Tier 0 guardrails:
* Pure 7-bit ASCII across all `.md`, `.zig`, `.S`, `.py`, and `.sh` files (`scripts/check_ascii_integrity.py`).
* Zero prebuilt binary artifacts committed to git (`scripts/check_license_guardrails.py`).
* Framekernel TCB & HAL boundaries preserved (`scripts/check_hal_boundary.py`).
* Design-Doc-First & Originality provenance gate (`scripts/check_specs.sh`).

---

## 3. Phase 3 Milestone Matrix (`TASK-041` .. `TASK-047`)

| Task ID | Subsystem | Design Document(s) | Core Deliverables | Primary Verification Gate |
| :--- | :--- | :--- | :--- | :--- |
| **`TASK-041`** | `drivers/clock`, `proc/futex`, `mm`, `fs` | `docs/architecture/OTGX_PHY_NETDEV.md` | Calibrated RDTSC/CMOS `CLOCK_TAI` & `/dev/ptp0` PHC, `futex` relative/bitset timeouts, `prctl`/`prlimit64`, heap-scaled VFS/VMA/brk/epoll/ELF for static musl/Tokio (`otgxd`) | `zig build test` + `verify_qemu.sh TASK-041` |
| **`TASK-042`** | `net/phy`, `net/netdev`, `drivers/virtio_net`, `fs/{sysfs,procfs}` | `docs/architecture/OTGX_PHY_NETDEV.md` | IEEE 802.3 CRC-32, Virtual PHY (10M..800G, PAM4, FEC, Pause/PFC), multi-NIC VirtIO-Net (`eth0..eth3`), `NetDev` table, `veth0<->veth1`, L2 bridge DUT, `/sys/class/net`, `/proc/tinux_phy` | `zig build test` + `verify_qemu.sh TASK-042` |
| **`TASK-043`** | `net/socket`, `net/netlink`, `net/ethtool`, `personality/linux` | `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md` | Heap-backed socket scaling, `SOCKET_OPS.ioctl` (`SIOCGIF*`, `SIOCETHTOOL`, `SIOCSHWTSTAMP`), `AF_NETLINK` (`NETLINK_ROUTE`), `SO_TIMESTAMPING` / `SO_TXTIME` / `SO_NOFCS`, `cmsg` ancillary | `zig build test` + `verify_qemu.sh TASK-043` |
| **`TASK-044`** | `net/packet`, `net/phy`, `uapi/linux` | `docs/architecture/AF_PACKET_XDP_PHC.md` | `AF_PACKET` `SOCK_RAW` + `TPACKET_V3` RX / `TPACKET_V2` TX mmap rings + Tinux Raw-PHY ABI (`0x7F00`..`0x7F11`) for Bad CRC, Undersize (`<64B`), Oversize, Dribble, Alignment & raw FCS | `zig build test` + `verify_qemu.sh TASK-044` |
| **`TASK-045`** | `net/xdp`, `bpf`, `uapi/linux` | `docs/architecture/AF_PACKET_XDP_PHC.md` | `AF_XDP` zero-copy (UMEM + 4-ring + 32B headroom `TinuxPhyMeta`), `SYS_BPF` (`321`) maps/XDP + `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) split-path classifier | `zig build test` + `verify_qemu.sh TASK-045` |
| **`TASK-046`** | Cross-repo `otgx` (`otgx-dp`, `otgx-frontend-bmwg`) | `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md` | `otgx-dp/src/tinux_phy.rs`, `AfXdpZeroCopy` + `HardwarePtp` activation, real RFC 2889 `errored_frame_filtering` & BMWG bad-FCS, preserving standard Linux fallback | `cargo test` in `otgx` + Tinux ABI parity suite |
| **`TASK-047`** | `otgxd` E2E in Tinux QEMU | `docs/architecture/OTGX_PHY_NETDEV.md`, `docs/architecture/AF_PACKET_XDP_PHC.md` | Live static `x86_64-musl` `otgxd` boot & full OTG / BMWG / MCP / RFC 2889 / L1 / HW-PTP E2E verification inside Tinux QEMU | `verify_qemu.sh TASK-047` + full regression |

---

## 4. Frozen Tinux Raw-PHY ABI Summary

All cross-layer contracts between Tinux (`TASK-041`..`TASK-045`) and `otgx` (`TASK-046`..`TASK-047`) are frozen as follows:

* **`SOL_PACKET` (`263`):**
  * `PACKET_TINUX_PHY_CAP` (`0x7F00`) -> `getsockopt` returns 32-byte `TinuxPhyCap` (`magic = 0x544E5850` `'TNXP'`, `version = 1`, `caps` bits `0..9`, `max_speed_mbps = 800000`, `phc_clock_id = 0`).
  * `PACKET_TINUX_PHY_MODE` (`0x7F01`) -> `setsockopt`/`getsockopt` `u32` bitmask (`RX_ERRORED = 1 << 0`, `RX_FCS = 1 << 1`, `TX_RAW_FCS = 1 << 2`, `TX_ALLOW_UNDERSIZE = 1 << 3`).
  * `PACKET_TINUX_LINK_MODE` (`0x7F02`) -> `setsockopt`/`getsockopt` `u32` (`0 = ieee8023_mac_filter`, `1 = raw_phy_wire`, `2 = ieee8023_dut`).
  * `SCM_TINUX_PHY_META` (`0x7F10`) -> RX `cmsg` ancillary payload carrying 32-byte `TinuxPhyMeta`.
  * `SCM_TINUX_PHY_TX` (`0x7F11`) -> TX `cmsg` ancillary payload carrying 32-byte `TinuxPhyMeta` (`magic = 0x544E584D` `'TNXM'`, `flags`, `fcs_wire`, `fcs_computed`, `wire_bit_len`, `reserved`, `hw_ts_ns`).
* **`SOL_XDP` (`283`):**
  * `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) -> attaches native Tinux split-path XDP classifier / `PortXdpConfig` directly to an `AF_XDP` socket without requiring full eBPF JIT bytecode execution.
* **Procfs Discovery:**
  * `/proc/tinux_phy` exposes kernel Tinux Raw-PHY capabilities, supported L1 speeds/FEC modes, PHC status, and per-interface link modes.
