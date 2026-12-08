# Tinux AF_PACKET, AF_XDP Zero-Copy, Tinux Raw-PHY ABI & PHC Architecture

> **Status:** ACTIVE ARCHITECTURE SPECIFICATION
> **Phase:** Phase 3 (`TASK-043`, `TASK-044`, `TASK-045`, `TASK-046`, `TASK-047`)
> **Primary Language:** Freestanding Zig `0.17.1` (`x86_64`) + Rust (`otgx-dp` integration)
> **Originality Guarantee:** Written completely from scratch exclusively from POSIX.1-2024, Linux x86_64 UAPI socket/packet/xdp/bpf ABI contracts, IEEE 802.3, IEEE 1588, and IETF RFC 2544 / RFC 2889.

---

## 1. Purpose & High-Speed Dataplane Overview

High-precision Open Traffic Generator (`otgxd`) and BMWG RFC 2544 / RFC 2889 benchmarking require two complementary capabilities beyond standard `AF_INET` sockets:

1. **Zero-Copy Ring & Syscall Packet Transport:** `AF_PACKET` (`TPACKET_V3` RX / `TPACKET_V2` TX mmap rings) and `AF_XDP` (4-ring UMEM shared memory + `XSKMAP` redirect) mapped directly into user-space VMAs.
2. **Deterministic Raw-PHY Wire Fidelity (Frozen Tinux Raw-PHY ABI):** The ability to transmit and observe intact 4-byte IEEE 802.3 FCS, corrupted CRC-32 frames, sub-64B undersize/runt frames, oversize/jabber frames, nibble dribble/alignment errors (`wire_bit_len`), and nanosecond PHC timestamps (`hw_ts_ns`) without MAC stripping or padding.

```text
  User Space (otgxd / static x86_64-linux-musl)
   +-------------------------+      +----------------------------------+
   |  AF_PACKET / TPACKET    |      |  AF_XDP UMEM + 4 Rings           |
   |  (RX V3 / TX V2 + cmsg) |      |  ([32B TinuxPhyMeta | Frame])    |
   +-------------------------+      +----------------------------------+
                 ^                                   ^
                 | mmap + poll/sendto/recvmsg        | mmap + XSK rings + SYS_BPF
                 v                                   v
   +-------------------------------------------------------------------+
   | Kernel NetDev Raw-PHY Tap & Native Split-Path XDP (TASK-044/045)  |
   |  - XDP_TINUX_ATTACH_NATIVE (0x7F20) -> XDP_REDIRECT / PASS / DROP |
   |  - TinuxPhyCap (0x7F00), TinuxPhyMode (0x7F01), LinkMode (0x7F02) |
   +-------------------------------------------------------------------+
                 ^                                   ^
                 v                                   v
         VirtIO-Net (eth0..3)               veth0 <-> veth1 / br0 DUT
          + clock.nowPhcNs()                + crc32 / phy.validateRxFrame
```

---

## 2. Frozen Tinux Raw-PHY ABI Specification

All ABI values, magic numbers, struct sizes, and bitmasks below are frozen for `TASK-044`..`TASK-047` and `otgx-dp/src/tinux_phy.rs`:

### 2.1 `SOL_PACKET` (`263`) & `SOL_XDP` (`283`) Option Numbers

| Level | Constant | Value | Direction / Payload |
| :---: | :--- | :---: | :--- |
| `SOL_PACKET` (`263`) | `PACKET_TINUX_PHY_CAP` | `0x7F00` | `getsockopt`: returns 32B `TinuxPhyCap` |
| `SOL_PACKET` (`263`) | `PACKET_TINUX_PHY_MODE` | `0x7F01` | `setsockopt`/`getsockopt`: `u32` mode bitmask |
| `SOL_PACKET` (`263`) | `PACKET_TINUX_LINK_MODE` | `0x7F02` | `setsockopt`/`getsockopt`: `u32` link mode (`0=mac_filter`, `1=raw_phy_wire`, `2=ieee8023_dut`) |
| `SOL_PACKET` (`263`) | `SCM_TINUX_PHY_META` | `0x7F10` | `recvmsg` `cmsg`: 32B `TinuxPhyMeta` RX metadata |
| `SOL_PACKET` (`263`) | `SCM_TINUX_PHY_TX` | `0x7F11` | `sendmsg` `cmsg`: 32B `TinuxPhyMeta` TX injection directive |
| `SOL_XDP` (`283`) | `XDP_TINUX_ATTACH_NATIVE` | `0x7F20` | `setsockopt`: attach native split-path XDP classifier to `AF_XDP` socket |

### 2.2 `TinuxPhyCap` (32 Bytes)

```zig
pub const TINUX_PHY_CAP_MAGIC: u32 = 0x544E5850; // "TNXP"
pub const TINUX_PHY_CAP_VERSION: u32 = 1;

pub const TINUX_CAP_RX_ERRORED: u64 = 1 << 0;
pub const TINUX_CAP_RX_FCS: u64 = 1 << 1;
pub const TINUX_CAP_TX_RAW_FCS: u64 = 1 << 2;
pub const TINUX_CAP_TX_UNDERSIZE: u64 = 1 << 3;
pub const TINUX_CAP_TX_OVERSIZE: u64 = 1 << 4;
pub const TINUX_CAP_TX_DRIBBLE_ALIGN: u64 = 1 << 5;
pub const TINUX_CAP_HW_TIMESTAMP: u64 = 1 << 6;
pub const TINUX_CAP_TXTIME: u64 = 1 << 7;
pub const TINUX_CAP_AF_XDP_ZC: u64 = 1 << 8;
pub const TINUX_CAP_VIRTUAL_PHY_L1: u64 = 1 << 9;

pub const TinuxPhyCap = extern struct {
    magic: u32 = TINUX_PHY_CAP_MAGIC,
    version: u32 = TINUX_PHY_CAP_VERSION,
    caps: u64 = 0x3FF, // bits 0..9
    max_speed_mbps: u32 = 800_000,
    phc_clock_id: i32 = 0,
    reserved: [2]u32 = .{ 0, 0 },

    comptime {
        std.debug.assert(@sizeOf(TinuxPhyCap) == 32);
        std.debug.assert(@offsetOf(TinuxPhyCap, "version") == 4);
        std.debug.assert(@offsetOf(TinuxPhyCap, "caps") == 8);
        std.debug.assert(@offsetOf(TinuxPhyCap, "max_speed_mbps") == 16);
        std.debug.assert(@offsetOf(TinuxPhyCap, "phc_clock_id") == 20);
    }
};
```

### 2.3 `PACKET_TINUX_PHY_MODE` (`0x7F01`) Bitmask

| Bit | Name | Value | Behavior |
| :---: | :--- | :---: | :--- |
| 0 | `TINUX_PHY_MODE_RX_ERRORED` | `1 << 0` | Deliver bad-CRC, undersize, oversize, dribble, and alignment frames to this socket |
| 1 | `TINUX_PHY_MODE_RX_FCS` | `1 << 1` | Keep trailing 4-byte IEEE 802.3 FCS in received frame buffer |
| 2 | `TINUX_PHY_MODE_TX_RAW_FCS` | `1 << 2` | Preserve caller-supplied 4-byte trailing FCS verbatim instead of recomputing |
| 3 | `TINUX_PHY_MODE_TX_ALLOW_UNDERSIZE` | `1 << 3` | Transmit `< 60B` (excl. FCS) / `< 64B` (incl. FCS) frames without zero-padding |

### 2.4 `TinuxPhyMeta` (32 Bytes)

Shared identically across `phy.PhyFrameMeta`, `SCM_TINUX_PHY_META (0x7F10)`, `SCM_TINUX_PHY_TX (0x7F11)`, and `AF_XDP` 32-byte UMEM headroom (`desc.addr - 32`):

```zig
pub const TINUX_PHY_META_MAGIC: u32 = 0x544E584D; // "TNXM"

// flags bits 0..7
pub const TINUX_META_HAS_FCS: u32 = 1 << 0;
pub const TINUX_META_BAD_CRC: u32 = 1 << 1;
pub const TINUX_META_UNDERSIZE: u32 = 1 << 2;
pub const TINUX_META_OVERSIZE: u32 = 1 << 3;
pub const TINUX_META_DRIBBLE: u32 = 1 << 4;
pub const TINUX_META_ALIGNMENT: u32 = 1 << 5;
pub const TINUX_META_TX_RAW_FCS: u32 = 1 << 6;
pub const TINUX_META_HW_TIMESTAMP: u32 = 1 << 7;

pub const TinuxPhyMeta = extern struct {
    magic: u32 = TINUX_PHY_META_MAGIC,
    flags: u32 = 0,
    fcs_wire: u32 = 0,
    fcs_computed: u32 = 0,
    wire_bit_len: u32 = 0,
    reserved: u32 = 0,
    hw_ts_ns: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(TinuxPhyMeta) == 32);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "flags") == 4);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "fcs_wire") == 8);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "fcs_computed") == 12);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "wire_bit_len") == 16);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "reserved") == 20);
        std.debug.assert(@offsetOf(TinuxPhyMeta, "hw_ts_ns") == 24);
    }
};
```

---

## 3. `AF_PACKET` (`SOCK_RAW` / `TPACKET_V3` RX / `TPACKET_V2` TX) (`TASK-044`)

### 3.1 Socket Lifecycle & `sockaddr_ll` (20 Bytes)

* `socket(AF_PACKET=17, SOCK_RAW=3 | SOCK_DGRAM=2, htons(proto))` allocates a packet socket in `src/net/packet.zig`.
* `bind(fd, *SockAddrLl, 20)` binds to `sll_ifindex` (or `0` for all interfaces) and `sll_protocol`, registering a raw L2 RX tap in `netdev.zig`.
* Standard `SOL_PACKET` (`263`) options:
  * `PACKET_ADD_MEMBERSHIP (1)` / `PACKET_DROP_MEMBERSHIP (2)` (`packet_mreq` 16B: `PACKET_MR_PROMISC = 1`, toggling `IFF_PROMISC` on bound `NetDev`).
  * `PACKET_RX_RING (5)` (`TpacketReq3` 28B for `TPACKET_V3`).
  * `PACKET_TX_RING (13)` (`TpacketReq` 16B for `TPACKET_V2`).
  * `PACKET_STATISTICS (6)` (`TpacketStats` 8B: `tp_packets`, `tp_drops`).
  * `PACKET_VERSION (10)` (`0 = TPACKET_V1`, `1 = TPACKET_V2`, `2 = TPACKET_V3`).
  * `PACKET_TIMESTAMP (17)` (requests `TP_STATUS_TS_RAW_HARDWARE` PHC timestamps in ring headers).
  * `PACKET_LOSS (14)`, `PACKET_FANOUT (18)`, `PACKET_TX_HAS_OFF (19)`.

### 3.2 `mmap` Ring Memory Model (`sys_mm.zig` + `packet.zig`)

* Calling `mmap(NULL, total_ring_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, pkt_fd, 0)` maps the contiguous kernel-allocated physical pages of `[RX Ring | TX Ring]` into the user process's VMA and PML4 (`PTE_USER | PTE_WRITABLE`) so kernel producer updates and user consumer reads share identical physical frames with zero syscall copies.
* **`TPACKET_V3` RX Blocks:**
  * Each block starts with `TpacketBlockDesc` (`48B`: `version`, `offset_to_priv`, `TpacketHdrV1` with `block_status`, `num_pkts`, `offset_to_first_pkt`, `blk_len`, `seq_num`, `ts_first_pkt`, `ts_last_pkt`).
  * Each packet inside a block starts with `Tpacket3Hdr` (`48B`: `tp_next_offset`, `tp_sec`, `tp_nsec`, `tp_snaplen`, `tp_len`, `tp_status` with `TP_STATUS_USER | TP_STATUS_TS_RAW_HARDWARE`, `tp_mac`, `tp_net`, `TpacketHv1`), followed at `tp_mac` by the Ethernet frame (including 4B FCS when `TINUX_PHY_MODE_RX_FCS` is set).
  * On block seal or flush timeout (`retire_blk_tov`), the kernel sets `block_status = TP_STATUS_USER` (`1`) with release ordering and wakes `poll`/`epoll` (`EPOLLIN`).
* **`TPACKET_V2` TX Ring:**
  * Fixed `tp_frame_size` slots starting with `Tpacket2Hdr` (`32B`). User writes frame data at `slot + TPACKET2_HDRLEN_ALIGNED` (`32`), sets `tp_len`, sets `tp_status = TP_STATUS_SEND_REQUEST (1)`, and calls `sendto(pkt_fd, NULL, 0, ...)`.
  * Kernel walks queued `TP_STATUS_SEND_REQUEST` slots, transmits via `netdev.transmitRawL2()` (applying `PACKET_TINUX_PHY_MODE` flags for raw FCS / undersize), clears `tp_status = TP_STATUS_KERNEL (0)`, and wakes `EPOLLOUT`.

### 3.3 `recvmsg` / `sendmsg` Ancillary Raw-PHY Injection & Capture

* **`sendmsg` with `SCM_TINUX_PHY_TX` (`0x7F11`):** User provides a 32-byte `TinuxPhyMeta` struct (specifying `TINUX_META_BAD_CRC`, `TINUX_META_UNDERSIZE`, `TINUX_META_OVERSIZE`, `TINUX_META_DRIBBLE`, `TINUX_META_ALIGNMENT`, `TINUX_META_TX_RAW_FCS`, `fcs_wire`, and `wire_bit_len`). The kernel forwards the frame and `PhyFrameMeta` directly across `veth` / `NetDev` without auto-recomputing FCS or padding.
* **`recvmsg` with `SCM_TINUX_PHY_META` (`0x7F10`) & `SCM_TIMESTAMPING` (`37`):** Kernel attaches the 32-byte `TinuxPhyMeta` (`fcs_wire`, `fcs_computed`, `wire_bit_len`, `hw_ts_ns`, error flags) and optional `[3]LinuxTimespec` PHC timestamp to `msg_control`.

---

## 4. `AF_XDP` Zero-Copy, UMEM Headroom & `SYS_BPF` (`TASK-045`)

### 4.1 `AF_XDP` (`44`) & 4-Ring UMEM Architecture (`src/net/xdp.zig`)

* **UMEM Registration (`XDP_UMEM_REG = 4`):** Accepts `XdpUmemReg` (`addr`, `len`, `chunk_size`, `headroom`, `flags`) = `32B`. Pins the user's UMEM virtual pages (`vmm` -> physical frame list stored in kernel `XdpUmem`) and validates `chunk_size >= 2048` (typically `4096`), `headroom >= 32` (typically `256` in `otgx-dp`).
* **Four Lock-Free Shared Rings:**
  * `XDP_UMEM_FILL_RING (5)` (`u64` chunk addrs, user -> kernel) at `mmap` offset `XDP_UMEM_PGOFF_FILL_RING (0x100000000)`.
  * `XDP_UMEM_COMPLETION_RING (6)` (`u64` chunk addrs, kernel -> user) at `mmap` offset `XDP_UMEM_PGOFF_COMPLETION_RING (0x180000000)`.
  * `XDP_RX_RING (2)` (`XdpDesc` 16B descriptors: `addr`, `len`, `options`, kernel -> user) at `mmap` offset `XDP_PGOFF_RX_RING (0)`.
  * `XDP_TX_RING (3)` (`XdpDesc` 16B descriptors, user -> kernel) at `mmap` offset `XDP_PGOFF_TX_RING (0x80000000)`.
  * `XDP_MMAP_OFFSETS (1)` returns exact 128-byte `XdpMmapOffsets` (`4 * XdpRingOffset` of 32B each).
  * `XDP_OPTIONS (8)` reports `XDP_OPTIONS_ZEROCOPY (1 << 0)` when bound with `XDP_ZEROCOPY`.
* **32-Byte UMEM Headroom `TinuxPhyMeta` Placement:**
  * When `PACKET_TINUX_PHY_MODE` / native Raw-PHY mode is active on an `AF_XDP` socket with `headroom >= 32`:
    * **RX:** Kernel pops a chunk `addr` from Fill Ring, writes the frame bytes at `chunk_base + headroom` (`desc.addr = offset + headroom`), writes the 32-byte `TinuxPhyMeta` immediately preceding the frame at `desc.addr - 32`, and pushes `XdpDesc` onto the RX Ring.
    * **TX:** On `sendto` / `poll` TX wakeup, kernel inspects `[desc.addr - 32 .. desc.addr]` inside UMEM; if `magic == 0x544E584D` (`'TNXM'`), it applies `TinuxPhyMeta` (`TX_RAW_FCS`, `UNDERSIZE`, `BAD_CRC`, `DRIBBLE`, `ALIGNMENT`, `wire_bit_len`) directly to `netdev.transmitRawL2()`, then pushes `desc.addr` onto the Completion Ring.

### 4.2 `SYS_BPF` (`321`) & Native Split-Path Classifier (`XDP_TINUX_ATTACH_NATIVE = 0x7F20`)

* **`SYS_BPF (321)` (`src/bpf/mod.zig`):**
  * Supports `BPF_MAP_CREATE (0)`, `BPF_MAP_LOOKUP_ELEM (1)`, `BPF_MAP_UPDATE_ELEM (2)`, `BPF_MAP_DELETE_ELEM (3)`, `BPF_PROG_LOAD (5)`, `BPF_OBJ_GET_INFO_BY_FD (15)`, and `BPF_LINK_CREATE (28)` via `FdKind.BPF_MAP` / `FdKind.BPF_PROG`.
  * Map types: `BPF_MAP_TYPE_HASH (1)`, `BPF_MAP_TYPE_ARRAY (2)`, `BPF_MAP_TYPE_PERCPU_ARRAY (6)`, `BPF_MAP_TYPE_XSKMAP (17)` (maps `queue_id -> xsk_fd`).
  * Program type: `BPF_PROG_TYPE_XDP (6)`.
* **Native Split-Path Classifier (`SOL_XDP = 283`, `XDP_TINUX_ATTACH_NATIVE = 0x7F20`):**
  * Accepts `PortXdpConfig`-compatible split-path configuration (`xsk_map_fd` or target `xsk_fd`, `enable_redirect`, `match_ethertype` / `udp_port_min..max` / `otg_magic` / `redirect_errored_l1`).
  * Evaluates incoming `NetDev` frames in O(1):
    * OTG/BMWG measurement traffic and errored L1/L2 frames (when `redirect_errored_l1` is set) return `XDP_REDIRECT` directly into the `AF_XDP` Fill/RX ring zero-copy path without entering `netstack.zig`.
    * Control-plane traffic (ARP, BGP TCP 179, OSPFv2 proto 89, DHCP, SSH/NETCONF/gRPC) returns `XDP_PASS` to `netstack.zig` / `socket.zig`.

---

## 5. Cross-Repo `otgx` Integration & Live `otgxd` E2E (`TASK-046`, `TASK-047`)

### 5.1 `otgx-dp/src/tinux_phy.rs` (`TASK-046`)

* Probes `getsockopt(fd, SOL_PACKET, PACKET_TINUX_PHY_CAP=0x7F00, &cap, &len)` at dataplane startup:
  * If supported and `cap.magic == 0x544E5850`, activates Tinux Raw-PHY mode (`AfXdpZeroCopy` tier + `HardwarePtp` via `CLOCK_TAI` / `/dev/ptp0` + `TinuxPhyMeta.hw_ts_ns`).
  * If `ENOPROTOOPT` / `EINVAL` (standard Linux host/container), falls back cleanly with zero behavioral regression.
* Enables `PACKET_TINUX_PHY_MODE` (`RX_ERRORED | RX_FCS | TX_RAW_FCS | TX_ALLOW_UNDERSIZE`) and `XDP_TINUX_ATTACH_NATIVE`.
* Wires real RFC 2889 `errored_frame_filtering` (sending genuine Bad CRC, Undersize `<64B`, Oversize, Dribble, and Alignment frames into `ieee8023_dut` bridge and verifying zero leaks + accurate error counter increments) and BMWG RFC 2544 bad-FCS tests.

### 5.2 Live Static `x86_64-musl` `otgxd` Inside Tinux QEMU (`TASK-047`)

* Built at test time via `cargo build --release --target x86_64-unknown-linux-musl` (never committed to git, preserving `LICENSE_GUARDRAILS.md`).
* Executed inside Tinux QEMU over `ext2` / `virtiofs` with multi-NIC VirtIO-Net (`eth0..eth3`) and `veth0 <-> veth1` / `br0`.
* Verified end-to-end across OTG REST/gRPC/YAML, BMWG RFC 2544/2889, MCP tool server, Layer-1 `ethtool` (`400G/800G` PAM4/FEC), `AF_NETLINK`, `AF_XDP` zero-copy, and `/dev/ptp0` `CLOCK_TAI` hardware timestamps.
