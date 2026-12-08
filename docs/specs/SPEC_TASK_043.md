# Specification: TASK-043 -- Socket Scaling, SIOCETHTOOL (400G/800G PAM4/FEC), AF_NETLINK, SO_TIMESTAMPING/TXTIME/NOFCS & cmsg

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Define `docs/architecture/OTGX_PHY_NETDEV.md` Section 5.2 and `docs/architecture/AF_PACKET_XDP_PHC.md` Section 2, and draft `SPEC_TASK_043.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit heap-backed `Socket` pool scaling (zero `.bss` inflation), `SOCKET_OPS.ioctl` (`SIOCGIF*`, `SIOCETHTOOL`, `SIOCSHWTSTAMP`), `AF_NETLINK` (`NETLINK_ROUTE` `RTM_*LINK`/`RTM_GETADDR`), `SO_TIMESTAMPING` / `SO_TXTIME` / `SO_NOFCS` / `SO_BINDTODEVICE`, and `sendmsg`/`recvmsg` `cmsghdr` alignment & `uaccess` validation.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 `zig build test`, and Tier 2 QEMU `TASK-043` + cumulative regressions.

---

## 0. Builder Agent Operating Rules

Adhere strictly to Zig `0.17.1` idioms, pure 7-bit ASCII, LF line endings, and `uaccess` TCB boundaries (`src/mm/uaccess.zig`). Never dereference user pointers (`ifreq.ifr_data`, `ethtool_cmd`, `nlmsghdr`, `msghdr`, `cmsghdr`) outside `uaccess`.

---

## 1. Zig Idiom Cheat Sheet (Zig 0.17.1)

* Use `extern struct` with `comptime` `@sizeOf`/`@offsetOf` assertions for `IfReq`, `EthtoolCmd`, `EthtoolLinkSettings`, `EthtoolFecParam`, `EthtoolPauseParam`, `EthtoolTsInfo`, `HwtstampConfig`, `NlMsgHdr`, `IfInfoMsg`, `IfAddrMsg`, `NlAttr`, and `Cmsghdr`.

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-043`
* **Title:** Heap-Backed Socket Scaling, `SOCKET_OPS.ioctl` (`SIOCGIF*`/`SIOCETHTOOL`/`SIOCSHWTSTAMP`), `AF_NETLINK` (`NETLINK_ROUTE`), `SO_TIMESTAMPING`/`SO_TXTIME`/`SO_NOFCS` & `cmsg` Ancillary Data
* **Subsystem:** `net/socket`, `net/ethtool`, `net/netlink`, `uapi/linux`, `personality/linux/sys_net`
* **Target Files to Create/Modify:**
  * `src/uapi/linux.zig` (Modify: add `AF_NETLINK=16`, `NETLINK_ROUTE=0`, `SIOCGIF*`/`SIOCETHTOOL`/`SIOCSHWTSTAMP`, `ETHTOOL_*`, `SO_BINDTODEVICE=25`, `SO_TIMESTAMPING=37`, `SO_NOFCS=43`, `SO_TXTIME=61`, `SOL_IP=0`, `IP_PKTINFO=8`, `Cmsghdr`, `NlMsgHdr`, `IfInfoMsg`, `NlAttr`, `HwtstampConfig`, `Ethtool*` structs)
  * `src/net/ethtool.zig` (Create: `SIOCETHTOOL` subcommand handler mapped to `NetDev.phy` 10M..800G/PAM4/FEC/Pause/TS info)
  * `src/net/netlink.zig` (Create: `NETLINK_ROUTE` `RTM_GETLINK`/`RTM_NEWLINK`/`RTM_DELLINK`/`RTM_SETLINK`/`RTM_GETADDR` request parser and TLV response builder)
  * `src/net/socket.zig` (Modify: heap-backed socket pool `MAX_SOCKETS = 128`, per-socket `bound_ifindex`, `so_timestamping`, `so_txtime`, `so_nofcs`, `AF_NETLINK` RX queue)
  * `src/personality/linux/sys_net.zig` (Modify: `SOCKET_OPS.ioctl`, `AF_NETLINK` socket/bind/sendmsg/recvmsg/sendto/recvfrom, `setsockopt`/`getsockopt` for `SO_*`, `cmsg` `SCM_TIMESTAMPING`/`SCM_TXTIME`/`IP_PKTINFO`)
  * `src/host_tests.zig` (Modify: `ethtool`, `netlink` TLV round-trip, `Cmsghdr` padding, and ABI layout tests)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/OTGX_PHY_NETDEV.md` (Created: Section 5.2 Heap-Backed Socket Scaling, `ioctl`, `AF_NETLINK` & Socket Ancillary)
  * `docs/architecture/AF_PACKET_XDP_PHC.md` (Created: Section 2 Frozen Tinux Raw-PHY ABI `cmsg` constants)
  * `docs/architecture/SYSCALL_ABI.md` (Referenced: `uaccess` TCB boundary & `LinuxMsghdr` contract)
* **Normative Public Specifications:**
  * POSIX.1-2024 (`socket`, `setsockopt`, `getsockopt`, `sendmsg`, `recvmsg`, `CMSG_*` macros)
  * Linux x86_64 UAPI (`netdevice(7)`, `rtnetlink(7)`, `netlink(7)`, `ethtool`, `timestamping.txt` / `SO_TIMESTAMPING`, `SO_TXTIME`, `SO_NOFCS`)
  * IETF RFC 3549 (Linux Netlink as an IP Services Protocol)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, iproute2, ethtool, musl, or any external repository.

---

## 3. Linux ABI & Layout Contracts

### 3.1 `SOCKET_OPS.ioctl` (`src/net/ethtool.zig` & `sys_net.zig`)

| Request | Value | Behavior |
| :--- | :---: | :--- |
| `SIOCGIFNAME` | `0x8910` | Lookup `NetDev` by `ifr_ifindex`, write `ifr_name` |
| `SIOCGIFFLAGS` / `SIOCSIFFLAGS` | `0x8913` / `0x8914` | Read or update `IFF_UP` / `IFF_PROMISC` on `NetDev` |
| `SIOCGIFADDR` | `0x8915` | Return bound IPv4 `SockAddrIn` for interface |
| `SIOCGIFMTU` / `SIOCSIFMTU` | `0x8921` / `0x8922` | Read or update interface MTU (`68..9600`) |
| `SIOCGIFHWADDR` | `0x8927` | Return `ARPHRD_ETHER (1)` + 6-byte MAC |
| `SIOCGIFINDEX` | `0x8933` | Lookup `NetDev` by `ifr_name`, write `ifr_ifindex` |
| `SIOCETHTOOL` | `0x8946` | Dispatch `GSET`/`SSET`/`GDRVINFO`/`GLINK`/`GPAUSEPARAM`/`SPAUSEPARAM`/`GET_TS_INFO`/`GLINKSETTINGS`/`SLINKSETTINGS`/`GFECPARAM`/`SFECPARAM` |
| `SIOCSHWTSTAMP` / `SIOCGHWTSTAMP` | `0x89B0` / `0x89B1` | Configure/query 12B `HwtstampConfig` on `NetDev.phy` |

### 3.2 `AF_NETLINK` (`16`, `NETLINK_ROUTE = 0`)

* `NlMsgHdr` (`16B`: `nlmsg_len`, `nlmsg_type`, `nlmsg_flags`, `nlmsg_seq`, `nlmsg_pid`).
* `IfInfoMsg` (`16B`: `ifi_family`, `__ifi_pad`, `ifi_type`, `ifi_index`, `ifi_flags`, `ifi_change`).
* `IfAddrMsg` (`8B`), `NlAttr` (`4B`: `nla_len`, `nla_type`, padded to 4-byte boundaries via `NLA_ALIGN`).
* Supports `RTM_GETLINK` (`NLM_F_DUMP`), `RTM_SETLINK` (`IFF_UP`, `IFF_PROMISC`, `IFLA_MTU`), `RTM_NEWLINK` (`veth` creation via `IFLA_LINKINFO`), `RTM_DELLINK`, and `RTM_GETADDR`.

### 3.3 `cmsg` Ancillary & Timestamping

* `Cmsghdr` (`16B` on x86_64: `cmsg_len: usize`, `cmsg_level: i32`, `cmsg_type: i32`), 8-byte aligned (`CMSG_ALIGN`).
* `SO_TIMESTAMPING (37)` with `SOF_TIMESTAMPING_RAW_HARDWARE | SOF_TIMESTAMPING_RX_HARDWARE | SOF_TIMESTAMPING_TX_HARDWARE` emits `SCM_TIMESTAMPING (37)` carrying `[3]LinuxTimespec` (`48B`: `ts[0]` software, `ts[2]` raw PHC hardware ns).
* `SO_TXTIME (61)` reads `SCM_TXTIME (61)` (`u64` ns launch timestamp); `SO_NOFCS (43)` suppresses automatic FCS regeneration when supported.

---

## 4. Verification Gates & Pass Criteria

```bash
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build
zig build test --summary all
bash scripts/verify_qemu.sh TASK-043 60
```

* `zig build test` passes ABI layout, Netlink TLV codec, and ethtool 400G/800G PAM4/FEC tests with zero leaks.
* QEMU `TASK-043` verifies `SIOCETHTOOL` 800G/PAM4/RS-FEC-KP4 round-trip, `SIOCSHWTSTAMP`, `AF_NETLINK` `RTM_GETLINK`/`RTM_SETLINK` on `veth0`, `SO_TIMESTAMPING` `SCM_TIMESTAMPING` `ts[2] != 0`, and `[TINUX_TEST] PASS: TASK-043`.
