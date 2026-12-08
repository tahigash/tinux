# Specification: TASK-045 -- AF_XDP Zero-Copy (UMEM/4-Ring + 32B Headroom), SYS_BPF (321) & XDP_TINUX_ATTACH_NATIVE

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/AF_PACKET_XDP_PHC.md` Section 4 and draft `SPEC_TASK_045.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit `AF_XDP (44)` UMEM page pinning, `XdpMmapOffsets` (128B), `XdpDesc` (16B), 32-byte `TinuxPhyMeta` UMEM headroom (`desc.addr - 32`), `SYS_BPF (321)` map/prog FD lifecycle, `XSKMAP` redirect, and `SOL_XDP (283)` `XDP_TINUX_ATTACH_NATIVE (0x7F20)` split-path classifier.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 `zig build test`, and Tier 2 QEMU `TASK-045` + cumulative regressions.

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms, pure 7-bit ASCII, LF line endings, Framekernel `uaccess` boundaries, and lock-ordering invariants (never hold `xdp_lock` while waking `poll`/`epoll` waiters or calling `netdev.transmitRawL2`).

---

## 1. Zig Idiom Cheat Sheet (Zig 0.17.1)

* `extern struct` with `comptime` `@sizeOf`/`@offsetOf` assertions for `SockAddrXdp` (16B), `XdpUmemReg` (32B), `XdpRingOffset` (32B), `XdpMmapOffsets` (128B), `XdpDesc` (16B), `XdpStatistics` (24B), and `BpfAttr`.
* Atomic ring index reads/writes use `@atomicLoad` / `@atomicStore` with `.acquire` / `.release` ordering so user and kernel shared UMEM rings never tear.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-045`
* **Title:** `AF_XDP` Zero-Copy (`UMEM` + 4-Ring + 32B Headroom `TinuxPhyMeta`), `SYS_BPF` (`321`) Minimal Maps/XDP & `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) Split-Path Classifier
* **Subsystem:** `net/xdp`, `bpf`, `mm/vma`, `uapi/linux`, `personality/linux`
* **Target Files to Create/Modify:**
  * `src/uapi/linux.zig` (Modify: add `SYS_BPF=321`, `AF_XDP=44`, `SOL_XDP=283`, `XDP_*` socket options, `XDP_TINUX_ATTACH_NATIVE=0x7F20`, `XDP_*_PGOFF_*` mmap offsets, `SockAddrXdp`, `XdpUmemReg`, `XdpMmapOffsets`, `XdpDesc`, `XdpStatistics`, `BPF_*` constants & `BpfAttr`)
  * `src/net/xdp.zig` (Create: `XdpUmem`, 4 lock-free UMEM rings `RX`/`TX`/`FILL`/`COMPLETION`, 32B `TinuxPhyMeta` headroom read/write at `desc.addr - 32`, `XSK` socket lifecycle, native split-path classifier)
  * `src/bpf/mod.zig` (Create: minimal `SYS_BPF` `HASH`/`ARRAY`/`PERCPU_ARRAY`/`XSKMAP` maps, `BPF_PROG_TYPE_XDP` program objects, `FdKind.BPF_MAP`/`BPF_PROG` `FileOps`)
  * `src/fs/vfs.zig` (Modify: add `FdKind.BPF_MAP`, `FdKind.BPF_PROG`)
  * `src/net/socket.zig` + `src/net/netdev.zig` (Modify: `AF_XDP` readiness in `pollMask`, XDP hook dispatch before `netstack.onReceiveFrame`)
  * `src/personality/linux/sys_net.zig` + `sys_mm.zig` + `mod.zig` (Modify: `AF_XDP` `bind`/`setsockopt`/`getsockopt`/`sendto`/`mmap` offsets, route `SYS_BPF=321`)
  * `src/syscall/strace.zig` (Modify: add `"bpf"` entry for syscall `321`)
  * `src/host_tests.zig` (Modify: `XdpMmapOffsets` 128B / `XdpDesc` 16B layout tests, 4-ring producer/consumer + 32B headroom `TinuxPhyMeta` round-trip, `XSKMAP` + split-path classifier unit tests)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/AF_PACKET_XDP_PHC.md` (Created: Section 4 `AF_XDP` Zero-Copy, 32B UMEM Headroom `TinuxPhyMeta`, `SYS_BPF` & `XDP_TINUX_ATTACH_NATIVE`)
  * `docs/architecture/RAW_PHY_NETDEV.md` (Referenced: `NetDev` raw L2 taps & `PhyFrameMeta`)
* **Normative Public Specifications:**
  * Linux x86_64 UAPI (`linux/if_xdp.h`, `AF_XDP` zero-copy UMEM & 4-ring specification, `bpf(2)` syscall `321` UAPI)
  * POSIX.1-2024 (`socket`, `bind`, `mmap`, `sendto`, `poll`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, libxdp, libbpf, DPDK, or any external repository.

---

## 3. Exact ABI & Ring Contracts

### 3.1 `SOL_XDP` (`283`) Options & `mmap` Page Offsets

* Options: `XDP_MMAP_OFFSETS (1)`, `XDP_RX_RING (2)`, `XDP_TX_RING (3)`, `XDP_UMEM_REG (4)`, `XDP_UMEM_FILL_RING (5)`, `XDP_UMEM_COMPLETION_RING (6)`, `XDP_STATISTICS (7)`, `XDP_OPTIONS (8)` (`XDP_OPTIONS_ZEROCOPY = 1`), and `XDP_TINUX_ATTACH_NATIVE (0x7F20)`.
* `mmap` offsets:
  * `XDP_PGOFF_RX_RING = 0x0000_0000`
  * `XDP_PGOFF_TX_RING = 0x8000_0000`
  * `XDP_UMEM_PGOFF_FILL_RING = 0x1_0000_0000`
  * `XDP_UMEM_PGOFF_COMPLETION_RING = 0x1_8000_0000`

### 3.2 32-Byte UMEM Headroom & Split-Path Classifier

* **RX:** Pop `chunk_addr` from Fill Ring; write frame payload at `chunk_addr + headroom`; write 32B `TinuxPhyMeta` at `chunk_addr + headroom - 32`; push `XdpDesc{ .addr = chunk_addr + headroom, .len = frame_len, .options = 0 }` to RX Ring.
* **TX:** Pop `XdpDesc` from TX Ring; inspect `[desc.addr - 32 .. desc.addr]`; if `magic == 0x544E584D`, apply `TinuxPhyMeta` flags (`TX_RAW_FCS`, `UNDERSIZE`, `BAD_CRC`, `DRIBBLE`, `ALIGNMENT`, `wire_bit_len`) to `netdev.transmitRawL2()`; push `desc.addr` to Completion Ring.
* **Split-Path Classifier (`XDP_TINUX_ATTACH_NATIVE = 0x7F20`):** Matches configured dataplane streams and L1/L2 errored frames -> `XDP_REDIRECT` into `XSKMAP` (`queue_id` -> XSK RX Ring), while returning `XDP_PASS` for ARP/BGP/OSPF/DHCP/TCP control-plane traffic.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build
zig build test --summary all
bash scripts/verify_qemu.sh TASK-045 60
```

* `zig build test` passes `Xdp*` ABI layout, 4-ring lock-free UMEM, 32B headroom `TinuxPhyMeta`, `BPF` `XSKMAP`, and split-path classifier tests with zero leaks.
* QEMU `TASK-045` boots an `AF_XDP` zero-copy user test over `veth0<->veth1`, tests `XDP_TINUX_ATTACH_NATIVE` (`0x7F20`) + `SYS_BPF` `XSKMAP` redirect + 32B headroom `TinuxPhyMeta` TX/RX, and prints `[TINUX_TEST] PASS: TASK-045`.
