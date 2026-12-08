# Tinux OTGX Physical Layer, Calibrated Clocks, Multi-NIC & NetDev Architecture

> **Status:** ACTIVE ARCHITECTURE SPECIFICATION
> **Phase:** Phase 3 (`TASK-041`, `TASK-042`, `TASK-043`, `TASK-046`, `TASK-047`)
> **Primary Language:** Freestanding Zig `0.17.1` (`x86_64`, host-testable Layer 2 core)
> **Originality Guarantee:** Written completely from scratch in Zig exclusively from Intel 64 SDM, IEEE 802.3 Ethernet, IEEE 1588 PTP, POSIX.1-2024, OASIS VirtIO 1.2, and Linux x86_64 UAPI behavioral contracts.

---

## 1. Architectural Purpose & Framekernel Boundaries

Standard Linux kernels strip the Ethernet Frame Check Sequence (FCS) in NIC hardware or MAC drivers, pad undersize frames to 64 bytes, and silently drop bad-CRC or alignment-errored frames before user space can observe them. Open Traffic Generator (`otgxd`) and BMWG RFC 2544 / RFC 2889 test suites require deterministic nanosecond `CLOCK_TAI` / PHC timestamps, multi-NIC Layer-1 emulation (`10M..800G`, NRZ/PAM4, FEC, Pause/PFC), `veth` raw-wire vs DUT-filtering modes, `SIOCETHTOOL` / `AF_NETLINK` control planes, and scaled Tokio/musl runtime limits.

Following Tinux's three-layer Framekernel design ([PHASE2_ARCHITECTURE.md](PHASE2_ARCHITECTURE.md)):

| Layer | Modules | Responsibilities | Host Testability |
| :--- | :--- | :--- | :--- |
| **Layer 1 (Audited TCB)** | `src/arch/x86_64/io.zig`, `src/drivers/clock.zig`, `src/drivers/pci.zig`, `src/drivers/virtio_net.zig` | CPUID `0x15`/`0x16` + PIT ch2 RDTSC calibration, CMOS RTC `0x70`/`0x71`, multi-NIC VirtIO-Net (`eth0..eth3`) DMA rings, PHC timestamping, no-pad raw TX | ABI layout checks + pure math helpers |
| **Layer 2 (Pure Core)** | `src/net/crc32.zig`, `src/net/phy.zig`, `src/net/netdev.zig`, `src/net/veth.zig`, `src/net/bridge.zig`, `src/net/netlink.zig`, `src/net/ethtool.zig`, `src/proc/futex.zig` | IEEE 802.3 CRC-32, `PhyConfig`/`PhyFrameMeta`/`PhyStats`, `NetDev` registry, `veth0<->veth1`, L2 bridge MAC learning & DUT error filter, Netlink TLV codec, ethtool L1 mapping, futex bitset/deadline math | 100% host-testable via `zig build test` |
| **Layer 3 (Linux ABI & Proc/Sys)** | `src/personality/linux/{sys_time,sys_net,sys_ipc,sys_proc,sys_mm}.zig`, `src/fs/{vfs,sysfs,procfs}.zig` | `clock_gettime`/`clock_nanosleep`, `/dev/ptp0`, `FUTEX_WAIT_BITSET`, `prctl`/`prlimit64`, `SOCKET_OPS.ioctl`, `AF_NETLINK`, `/sys/class/net/*`, `/proc/tinux_phy` | Integrated via QEMU & static `otgxd` suites |

---

## 2. Nanosecond Clocks, `/dev/ptp0` PHC & Tokio/Musl Runtime Scaling (`TASK-041`)

### 2.1 Calibrated RDTSC / CMOS Boot Clock (`src/drivers/clock.zig`)

1. **HAL Compliance (`scripts/check_hal_boundary.py`):**
   * All x86_64 port I/O (`outb`/`inb`), `CPUID`, and `RDTSC` instructions stay strictly inside Layer 1 (`hal.io_port` / `arch/x86_64/io.zig`), keeping Layer 2/3 free of raw `asm`.
2. **TSC Frequency Calibration (`calibrateTscHz`):**
   * Probe `CPUID` leaf `0x15` (Time Stamp Counter / Core Crystal Clock): if `EBX != 0` and `EAX != 0`, compute `tsc_hz = (crystal_hz * EBX) / EAX` (using default QEMU/Intel crystal frequency when `ECX == 0`).
   * Fallback to `CPUID` leaf `0x16` (`EAX` base MHz * `1_000_000`) when leaf `0x15` omits crystal rate.
   * Final fallback: gate 8254 PIT Channel 2 (`0x61` / `0x42` / `0x43`) over a deterministic 10 ms interval and measure `RDTSC` delta (`tsc_hz = delta * 100`).
3. **CMOS RTC Boot Epoch & `CLOCK_TAI` (`+37s`):**
   * Read CMOS RTC registers (`0x70`/`0x71`, Status Register B BCD/24h flags, seconds..year + century) during `clock.init()`, converting calendar UTC to Unix epoch nanoseconds (`boot_realtime_ns`).
   * Maintain `TAI_UTC_OFFSET_NS: i64 = 37 * 1_000_000_000` (`CLOCK_TAI = 11`).
   * Public kernel API:
     * `init() void`
     * `nowMonotonicNs() u64` -- monotonic ns since boot (`mulDiv128(tsc - boot_tsc, 1_000_000_000, tsc_hz)`)
     * `nowRealtimeNs() u64` -- `boot_realtime_ns + nowMonotonicNs()`
     * `nowTaiNs() u64` -- `nowRealtimeNs() + TAI_UTC_OFFSET_NS` (monotonic with respect to boot TSC)
     * `nowPhcNs() u64` -- virtual NIC PTP Hardware Clock (defaults to synchronized `nowTaiNs()`, adjustable via PHC phase/freq offset)
     * `realtimeToTaiOffsetNs() i64` -- returns `+37_000_000_000`

### 2.2 Linux Time Syscalls & `/dev/ptp0` Character Device

* **`sys_time.zig`:**
  * `clock_gettime(228)` & `clock_getres(229)`:
    * `CLOCK_REALTIME (0)` -> `nowRealtimeNs()`, res `1 ns`
    * `CLOCK_MONOTONIC (1)` -> `nowMonotonicNs()`, res `1 ns`
    * `CLOCK_REALTIME_COARSE (5)` -> coarse tick-derived realtime, res `10_000_000 ns`
    * `CLOCK_MONOTONIC_COARSE (6)` -> coarse tick-derived monotonic, res `10_000_000 ns`
    * `CLOCK_BOOTTIME (7)` -> `nowMonotonicNs()`, res `1 ns`
    * `CLOCK_TAI (11)` -> `nowTaiNs()`, res `1 ns`
    * Invalid `clock_id` -> `-EINVAL`
  * `gettimeofday(96)` -> uses `nowRealtimeNs()` for microsecond precision (`tv_sec`, `tv_usec`).
  * `clock_nanosleep(230)`: supports `TIMER_ABSTIME (1)` against `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_BOOTTIME`, and `CLOCK_TAI`, writes remaining time back to `rmtp` on relative sleep, sleeps coarsely on the 100 Hz timer queue, and finishes `< 10 ms` sub-tick tails via calibrated `clock.nowMonotonicNs()` spin/yield (`cpuRelax`).
* **`/dev/ptp0` (`FdKind.PTP_DEV` / `PTP_OPS`):**
  * Registered in `vfs.init()` (mode `S_IFCHR | 0o660`, major/minor `250:0`).
  * `PTP_CLOCK_GETCAPS` (`_IOR('=', 1, PtpClockCaps)` = `0x80503d01`): returns 80-byte `PtpClockCaps` (`max_adj = 500_000_000`, `n_alarm = 0`, `n_ext_ts = 0`, `n_per_out = 0`, `pps = 0`, `n_pins = 0`, `cross_timestamping = 1`).
  * `PTP_SYS_OFFSET` (`_IOW('=', 5, PtpSysOffset)` = `0x43403d05`): samples interleaved `[sys_realtime_ns, phc_ns, ..., sys_realtime_ns]` pairs (`n_samples <= 25`) using `clock.nowRealtimeNs()` and `clock.nowPhcNs()`.
  * `PTP_SYS_OFFSET_EXTENDED` (`0xc4c03d09`) / `PTP_SYS_OFFSET_PRECISE` (`0xc0403d08`): supported cleanly for modern chrony/ptp4l/otgxd probes.

### 2.3 Futex Timeouts, Bitsets & Tokio/Musl Scaling Limits

* **`src/proc/futex.zig` & `src/personality/linux/sys_ipc.zig`:**
  * Support `FUTEX_WAIT (0)`, `FUTEX_WAKE (1)`, `FUTEX_REQUEUE (3)`, `FUTEX_CMP_REQUEUE (4)`, `FUTEX_WAIT_BITSET (9)`, `FUTEX_WAKE_BITSET (10)`, plus `FUTEX_PRIVATE_FLAG (0x80)` and `FUTEX_CLOCK_REALTIME (0x100)`.
  * `FUTEX_WAIT`: `timeout` (`r10`) is **relative** `LinuxTimespec`; converted to absolute monotonic deadline `clock.nowMonotonicNs() + rel_ns`.
  * `FUTEX_WAIT_BITSET`: `timeout` (`r10`) is **absolute** `LinuxTimespec` (evaluated against `nowRealtimeNs()` when `FUTEX_CLOCK_REALTIME` is set, else `nowMonotonicNs()`); `val3 == 0` -> `-EINVAL`.
  * `timer.zig` checks blocked futex waiter deadlines on tick/wakeup and wakes expired tasks with `-ETIMEDOUT (-110)`.
  * `FUTEX_WAKE_BITSET`: wakes only waiters whose `(waiter.bitset & val3) != 0`.
* **Runtime Scaling Limits (Static `x86_64-linux-musl` `otgxd` Readiness):**
  * `vfs.MAX_OPEN_FILES`: `64 -> 128`
  * `vfs.MAX_FILE_SIZE`: `16 MiB -> 64 MiB` (`64 * 1024 * 1024`)
  * `vma.MAX_VMAS`: `128 -> 512` (allocated per `AddressSpace` on kernel heap rather than giant `.bss` arrays)
  * `sys_mm.MAX_BRK_GROWTH`: `16 MiB -> 128 MiB` (`128 * 1024 * 1024`)
  * `epoll.MAX_EPOLL_INSTANCES`: `32 -> 64`; `epoll.MAX_EPOLL_ITEMS`: `64 -> 256` (heap-backed pool)
  * `futex.MAX_FUTEX_WAITERS`: `64 -> 128`
  * `elf.zig`: streams `PT_LOAD` segments directly into user pages/VMAs from `ext2` / `virtiofs` / `rootfs` without small fixed stack/buffer caps so 25-35 MiB static musl ELFs load reliably.
  * `sys_proc.zig`: `prctl(PR_SET_NAME = 15, PR_GET_NAME = 16)` stores/reads 16-byte thread `comm`, `prlimit64` reports `RLIMIT_NOFILE = 128` and `RLIMIT_MEMLOCK = 64 MiB` (or `RLIM_INFINITY` for `otgxd` UMEM pinning), and `fcntl(F_DUPFD_CLOEXEC = 1030)` works cleanly.

---

## 3. IEEE 802.3 CRC-32 & Virtual Layer-1 PHY (`TASK-042`)

### 3.1 IEEE 802.3 CRC-32 (`src/net/crc32.zig`)

* Implements standard IEEE 802.3 32-bit FCS using the reflected polynomial `0xEDB88320` (non-reflected `0x04C11DB7`), initial seed `0xFFFFFFFF`, and final bitwise inversion (`^ 0xFFFFFFFF`).
* Public pure functions:
  * `computeFcs(data: []const u8) u32` -- returns the 4-byte FCS in little-endian wire integer order (matching standard Ethernet trailer transmission order).
  * `verifyFcs(frame_with_fcs: []const u8) bool` -- requires `frame_with_fcs.len >= 4`, compares trailing 4 bytes against `computeFcs(frame_with_fcs[0 .. len - 4])`.

### 3.2 Virtual PHY Model & Frame Metadata (`src/net/phy.zig`)

`src/net/phy.zig` defines both Layer-1 link state and per-frame physical-layer metadata:

```zig
pub const PHY_META_MAGIC: u32 = 0x544E584D; // "TNXM"
pub const PHY_META_FLAG_HAS_FCS: u32 = 1 << 0;
pub const PHY_META_FLAG_BAD_CRC: u32 = 1 << 1;
pub const PHY_META_FLAG_UNDERSIZE: u32 = 1 << 2;
pub const PHY_META_FLAG_OVERSIZE: u32 = 1 << 3;
pub const PHY_META_FLAG_DRIBBLE: u32 = 1 << 4;
pub const PHY_META_FLAG_ALIGNMENT: u32 = 1 << 5;
pub const PHY_META_FLAG_TX_RAW_FCS: u32 = 1 << 6;
pub const PHY_META_FLAG_HW_TIMESTAMP: u32 = 1 << 7;

pub const PhyFrameMeta = extern struct {
    magic: u32 = PHY_META_MAGIC,
    flags: u32 = 0,
    fcs_wire: u32 = 0,
    fcs_computed: u32 = 0,
    wire_bit_len: u32 = 0,
    reserved: u32 = 0,
    hw_ts_ns: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(PhyFrameMeta) == 32);
        std.debug.assert(@offsetOf(PhyFrameMeta, "flags") == 4);
        std.debug.assert(@offsetOf(PhyFrameMeta, "fcs_wire") == 8);
        std.debug.assert(@offsetOf(PhyFrameMeta, "fcs_computed") == 12);
        std.debug.assert(@offsetOf(PhyFrameMeta, "wire_bit_len") == 16);
        std.debug.assert(@offsetOf(PhyFrameMeta, "hw_ts_ns") == 24);
    }
};
```

#### Layer-1 Attributes (`PhyConfig`)

* **Speed (`speed_mbps: u32`):** `10`, `100`, `1000`, `2500`, `5000`, `10000`, `25000`, `40000`, `50000`, `100000`, `200000`, `400000` (400G), `800000` (800G).
* **Duplex & Media:** `duplex` (`half`, `full`), `media` (`tp`, `mii`, `fibre`), `autoneg` (`bool`).
* **Signaling & FEC:**
  * `Signaling`: `auto`, `nrz`, `pam4_53g`, `pam4_106g`.
  * `FecMode`: `auto`, `no_fec`, `baser_fec` (Clause 74), `rs_fec` (Clause 91/108), `rs_fec_kp4` (Clause 119 / 544,514), `llrs_fec`.
* **Flow Control:** IEEE 802.3x symmetric/asymmetric `pause_rx` / `pause_tx` and IEEE 802.1Qbb `pfc_priorities: u8` (8-bit priority mask).
* **Hardware Timestamping (`HwtstampConfig`):** `flags: i32`, `tx_type: i32` (`OFF`, `ON`, `ONESTEP_SYNC`), `rx_filter: i32` (`NONE`, `ALL`, `PTP_V2_EVENT`).
* **RX Validation & Link Partner Compatibility:**
  * `validateRxFrame(frame, mtu, meta_in)` checks:
    1. Undersize: total wire frame including 4B FCS `< 64` bytes -> sets `PHY_META_FLAG_UNDERSIZE`.
    2. Oversize: total wire frame `> mtu + 18` bytes (14B Eth header + 4B FCS, or `+4` when 802.1Q tagged) -> sets `PHY_META_FLAG_OVERSIZE`.
    3. Alignment / Dribble: `(wire_bit_len % 8) != 0` sets `PHY_META_FLAG_DRIBBLE`; if `(wire_bit_len % 8) != 0` and CRC fails, sets `PHY_META_FLAG_ALIGNMENT`.
    4. CRC-32: compares `fcs_wire` against `crc32.computeFcs(payload)`; mismatch sets `PHY_META_FLAG_BAD_CRC`.
  * `checkLinkCompatibility(local: PhyConfig, peer: PhyConfig) bool` verifies compatible speed/duplex/signaling/FEC across `veth` link partners when strict L1 link checking is active.

#### Counters (`PhyStats`)

Tracks `rx_packets`, `tx_packets`, `rx_bytes`, `tx_bytes`, `rx_errors`, `rx_dropped`, `rx_crc_errors`, `rx_length_errors`, `rx_frame_errors`, `rx_over_errors`, and `tx_errored_frames` (exported to `/sys/class/net/<dev>/statistics/*`, `/proc/net/dev`, and `IFLA_STATS64`).

---

## 4. Unified `NetDev` Table, Multi-NIC VirtIO-Net, `veth` & L2 Bridge (`TASK-042`)

### 4.1 `NetDev` Registry (`src/net/netdev.zig`)

* Capacity: `MAX_NETDEVS = 16`, 1-based Linux `ifindex` (`1..16`).
* Boot devices:
  * `lo` (`ifindex = 1`, `IFF_UP | IFF_RUNNING | IFF_LOOPBACK`, MTU `65536`, MAC `00:00:00:00:00:00`).
  * `eth0..eth3`: VirtIO-Net PCI NICs discovered by `pci.zig` + `virtio_net.zig` (up to 4 NICs).
  * `veth0 <-> veth1`: virtual Ethernet peer pair registered at boot by `veth.init()`.
  * Optional `br0`: software L2 bridge device (`bridge.zig`).
* Link Modes (`LinkMode`):
  * `ieee8023_mac_filter (0)`: default Ethernet MAC filtering (drops bad-CRC/undersize/oversize/alignment frames and increments `PhyStats` error counters).
  * `raw_phy_wire (1)`: transparent L1/L2 test wire (delivers all frames with intact 4B FCS and `PhyFrameMeta` directly to raw taps).
  * `ieee8023_dut (2)`: RFC 2889 Device-Under-Test mode (enforces IEEE 802.3 validation, counts specific error classes, and forwards only valid frames across bridge ports).
* Raw L2 RX Tap Hooks:
  * Supports registering/unregistering tap callbacks `(dev_idx, frame, *const PhyFrameMeta)` used by `AF_PACKET`, `TPACKET_V3`, `AF_XDP`, and the XDP split-path classifier.
  * `transmitRawL2(dev_idx, frame, meta)` routes TX frames to VirtIO-Net, `veth`, `lo`, or `bridge` without altering raw FCS or padding undersize frames when `meta` sets `TX_RAW_FCS` / `UNDERSIZE`.
  * `deliverRxL2(dev_idx, frame, meta)` fans incoming frames to registered raw L2 taps (and `netstack` IPv4/ARP/TCP stack when not consumed by XDP).

### 4.2 Multi-NIC VirtIO-Net (`src/drivers/pci.zig`, `src/drivers/virtio_net.zig`)

* Extends PCI enumeration to discover up to `MAX_VIRTIO_NET_NICS = 4` VirtIO-Net devices (`0x1AF4:0x1041` / `0x1000`), creating `eth0..eth3` in `netdev.zig`.
* Preserves all existing `virtio_net` singleton entry points (`isReady`, `transmitFrame`, `mac_addr`, `rx_packets`, etc.) aliased to NIC `0` (`eth0`) so `TASK-017`..`TASK-040` tests remain 100% unchanged.
* Stamps every RX frame with `clock.nowPhcNs()` (`hw_ts_ns`).
* Honors raw TX flags: skips 60-byte zero-padding when `allow_undersize` or `PHY_META_FLAG_UNDERSIZE` / `TX_RAW_FCS` is set.

### 4.3 `veth0 <-> veth1` & L2 Bridge DUT (`src/net/veth.zig`, `src/net/bridge.zig`)

* `veth.init()` creates `veth0` and `veth1` linked as peer ports (`createVethPair(name_a, name_b)` / `deleteVeth(ifindex)` also callable from `AF_NETLINK`).
* In `raw_phy_wire` mode, TX on `veth0` invokes `PhyFrameMeta` computation (computing `fcs_computed`, checking wire length/CRC/dribble/alignment, or preserving caller `fcs_wire` on `TX_RAW_FCS`), stamps `clock.nowPhcNs()`, and delivers the unmodified frame + `PhyFrameMeta` to `veth1` RX taps.
* In `ieee8023_dut` / `bridge.zig` mode, `bridge.zig` maintains a 64-entry `(mac, port_ifindex, age)` FDB table, validates incoming frames against `phy.validateRxFrame`, drops errored frames (incrementing `rx_crc_errors`, `rx_length_errors`, `rx_frame_errors`, `rx_over_errors`), and forwards/floods valid frames cleanly for RFC 2889 forwarding & errored-frame-filtering tests.

---

## 5. SysFS, ProcFS, `ioctl`, `AF_NETLINK` & Socket Ancillary (`TASK-042`, `TASK-043`)

### 5.1 `/sys/class/net` & `/proc/tinux_phy`

* `src/fs/sysfs.zig` dynamically renders `/sys/class/net/<dev>/` for all registered `NetDev` entries:
  * `ifindex`, `operstate`, `mtu`, `address`, `flags`, `type`, `carrier`, `speed`, `duplex`
  * `statistics/{rx_packets,tx_packets,rx_bytes,tx_bytes,rx_errors,rx_dropped,rx_crc_errors,rx_length_errors,rx_frame_errors,rx_over_errors}`
* `src/fs/procfs.zig` updates `/proc/net/dev` across all active `NetDev`s and adds `/proc/tinux_phy` reporting:
  * Tinux Raw-PHY ABI version (`1`), capability mask (`0x3FF`), max speed (`800000` Mbps), PHC clock (`/dev/ptp0`, `CLOCK_TAI` offset `+37s`), and per-interface link mode (`raw_phy_wire`, `ieee8023_mac_filter`, `ieee8023_dut`), signaling, FEC, and error counters.

### 5.2 Heap-Backed Socket Scaling & Control Plane (`TASK-043`)

* **Socket Pool Scaling (`src/net/socket.zig`):** Replaces the fixed `MAX_SOCKETS = 32` static `.bss` array with heap-backed `*Socket` slots (`MAX_SOCKETS = 128` or dynamic unmanaged pool) so Tokio + `otgxd` multi-port servers never exhaust kernel `.bss` or socket slots.
* **`SOCKET_OPS.ioctl` (`src/personality/linux/sys_net.zig`, `src/net/ethtool.zig`):**
  * `SIOCGIFNAME (0x8910)`, `SIOCGIFFLAGS (0x8913)`, `SIOCSIFFLAGS (0x8914)`, `SIOCGIFADDR (0x8915)`, `SIOCGIFMTU (0x8921)`, `SIOCSIFMTU (0x8922)`, `SIOCGIFHWADDR (0x8927)`, `SIOCGIFINDEX (0x8933)`.
  * `SIOCSHWTSTAMP (0x89B0)` / `SIOCGHWTSTAMP (0x89B1)` using 12-byte `HwtstampConfig`.
  * `SIOCETHTOOL (0x8946)` dispatching `ifreq.ifr_data` subcommands: `ETHTOOL_GSET (0x0001)`, `ETHTOOL_SSET (0x0002)`, `ETHTOOL_GDRVINFO (0x0003)`, `ETHTOOL_GLINK (0x000A)`, `ETHTOOL_GPAUSEPARAM (0x0012)`, `ETHTOOL_SPAUSEPARAM (0x0013)`, `ETHTOOL_GET_TS_INFO (0x0041)`, `ETHTOOL_GLINKSETTINGS (0x004C)`, `ETHTOOL_SLINKSETTINGS (0x004D)`, `ETHTOOL_GFECPARAM (0x0050)`, `ETHTOOL_SFECPARAM (0x0051)`. Supports speeds up to `800000` Mbps, PAM4 link modes, and FEC/Pause configuration on `NetDev.phy`.
* **`AF_NETLINK` (`16`, `NETLINK_ROUTE = 0`, `src/net/netlink.zig`):**
  * Implements aligned `NlMsgHdr` (16B), `IfInfoMsg` (16B), `IfAddrMsg` (8B), and `NlAttr` (4B) codecs.
  * Handles `RTM_GETLINK (18)` (dump all `NetDev`s with `IFLA_IFNAME`, `IFLA_MTU`, `IFLA_ADDRESS`, `IFLA_STATS64`), `RTM_SETLINK (19)` / `RTM_NEWLINK (16)` (up/down `IFF_UP`, `IFF_PROMISC`, `IFLA_MTU`, and `IFLA_LINKINFO` `veth` creation), `RTM_DELLINK (17)`, and `RTM_GETADDR (22)`.
* **`cmsg` Ancillary Data & Timestamp/TX Options (`sys_net.zig`):**
  * `SOL_SOCKET (1)`: `SO_BINDTODEVICE (25)`, `SO_TIMESTAMPING (37)`, `SO_NOFCS (43)`, `SO_TXTIME (61)`.
  * `SOL_IP (0)`: `IP_PKTINFO (8)`.
  * `sendmsg`/`recvmsg` parse and emit `Cmsghdr` (16B aligned) carrying `SCM_TIMESTAMPING (37)` (`[3]LinuxTimespec` = 48B with `ts[2]` = PHC hardware timestamp), `SCM_TXTIME (61)` (`u64` TAI/PHC launch ns), `SCM_TINUX_PHY_META (0x7F10)`, and `SCM_TINUX_PHY_TX (0x7F11)`.
