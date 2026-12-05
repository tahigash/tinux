# Tinux Network Stack, VirtIO-Net Driver & TCP/IPv4 Architecture (Stage D: TASK-031 .. TASK-033)

> **Status:** ACTIVE ARCHITECTURE SPECIFICATION
> **Phase:** Phase 2 Stage D (`TASK-031`, `TASK-032`, `TASK-033`)
> **Primary Language:** Freestanding Zig `0.17.1` (`x86_64`, host-testable Layer 2 logic)
> **Originality Guarantee:** Written completely from scratch in Zig from OASIS VirtIO 1.2, IEEE 802.3 Ethernet, RFC 826 (ARP), RFC 791 (IPv4), RFC 792 (ICMP), RFC 768 (UDP), RFC 2131/2132 (DHCPv4), RFC 9293 (TCP), and POSIX.1-2024 BSD sockets.

---

## 1. Architectural Overview & Framekernel Boundaries

Stage D transitions Tinux networking from static loopback/polling prototypes (`TASK-013`, `TASK-017`, `TASK-019`) to an IRQ-driven, dynamically configured TCP/IPv4 networking subsystem capable of operating against real external hosts and QEMU SLIRP networks.

### 1.1 Three-Layer Framekernel Organization

| Layer | Modules | Responsibilities | Host Testability |
| :--- | :--- | :--- | :--- |
| **Layer 1 (TCB Driver)** | `src/drivers/virtio_net.zig` | PCI discovery (`0x1041` Modern / `0x1000` Transitional), VirtIO 1.0 capabilities + legacy PCI I/O fallback, MSI-X / IOAPIC Vector `52` (`apic.VIRTIO_NET_VECTOR`), DMA descriptor rings, TX/RX interrupt service & wakeups | ABI layout assertions on `VirtioNetHdrLegacy` (10B) & `VirtioNetHdrModern` (12B) |
| **Layer 2 (Pure Core)** | `src/net/pktbuf.zig`, `src/net/route.zig`, `src/net/dhcp.zig`, (`TASK-032`: TCP FSM) | Fixed-slab DMA/heap packet pool refcounting, IPv4 CIDR longest-prefix routing table, RFC 2131/2132 DHCPv4 wire codec & client FSM | 100% host-testable (`zig build test`) with zero hardware or kernel singletons |
| **Layer 3 (Kernel Glue & Proc)** | `src/net/netstack.zig`, `src/net/socket.zig`, `src/personality/linux/sys_net.zig`, `src/fs/procfs.zig` | Ethernet/ARP/ICMP/UDP/DHCP packet dispatch, socket wakeup delivery, dynamic `/etc/resolv.conf` refresh, `/proc/virtio_net`, `/proc/net/route`, `/proc/net/dhcp` | Integrated via QEMU external SLIRP/TCP suites |

---

## 2. VirtIO-Net Driver Upgrade (`TASK-031`, `src/drivers/virtio_net.zig`)

### 2.1 Dual-Mode PCI Transport & Net Header Contract (OASIS VirtIO 1.2 Sec 5.1)

1. **PCI Device Discovery:**
   * Probe `VIRTIO_VENDOR_ID (0x1AF4)` matching `VIRTIO_PCI_NET_MODERN (0x1041)` first, then `VIRTIO_PCI_NET_TRANSITIONAL (0x1000)` via `pci.findMatchingDeviceAndEnableDma` and `virtio_pci.VirtioPciDevice.probe`.
   * If Modern PCI capabilities (`VIRTIO_PCI_CAP_COMMON_CFG` + `VIRTIO_PCI_CAP_NOTIFY_CFG`) are present, initialize VirtIO 1.0 mode negotiating `VIRTIO_F_VERSION_1` plus `VIRTIO_NET_F_MAC` and `VIRTIO_NET_F_STATUS`.
   * Otherwise fall back to legacy PCI I/O BAR0 (`disable-legacy=off` compatibility for `TASK-017`..`TASK-024`) operating Queue 0 (RX) and Queue 1 (TX) in polling mode.

2. **Mandatory `virtio_net_hdr` ABI Sizing (VirtIO 1.2 Sec 5.1.6.1):**
   * **Modern VirtIO 1.0 (`VIRTIO_F_VERSION_1` negotiated):** `VirtioNetHdrModern` is ALWAYS **12 bytes** (`flags`, `gso_type`, `hdr_len`, `gso_size`, `csum_start`, `csum_offset`, `num_buffers: u16`), even when `VIRTIO_NET_F_MRG_RXBUF` is not negotiated.
   * **Legacy VirtIO (pre-1.0 without `VIRTIO_F_VERSION_1` or `MRG_RXBUF`):** `VirtioNetHdrLegacy` is **10 bytes** (no `num_buffers` field).
   * The driver records `hdr_len: usize = if (vdev.transport == .modern_pci) 12 else 10` at initialization and enforces `@sizeOf` / `@offsetOf` assertions at compile time.

### 2.2 Interrupt Routing (Vector `52`) & Queue Allocation

* When APIC/IOAPIC is active in Modern VirtIO 1.0 mode, `resetAndInitModern(..., apic.VIRTIO_NET_VECTOR, true)` programs MSI-X Entry `0` -> IDT Vector `52` (or falls back to IOAPIC INTx mapped to Vector `52`).
* Both RXQ (`queue 0`) and TXQ (`queue 1`) are configured via `setupModernQueue(..., 64, msix_vec)` using `dma.allocCoherent(...)` descriptor/avail/used rings.
* `idt.zig` routes `frame.vector == apic.VIRTIO_NET_VECTOR` (`52`) to `virtio_net.onIrq(); apic.sendEoi(); return;`.
* `timer.zig` invokes `virtio_net.pollRx()` ONLY when `virtio_net.isPollingMode()` is true, ensuring timer ticks never race against MSI-X Vector `52` in Modern IRQ mode.

### 2.3 Strict Lock-Ordering Invariant (`net_lock` Release-Before-Dispatch)

* Hardware rings and `PacketPool` metadata are guarded by `net_lock: IrqSpinLock = .init(.device)` (`LockRank.device = 55`).
* Delivering an RX packet into `netstack.onReceiveFrame()` can:
  1. Wake a blocked socket reader (`socket.deliverUdpDatagram` -> `task.wakeSocketReadWaiters` -> `task_table_lock` `LockRank.task_table = 10 < 55`), or
  2. Immediately transmit a reply packet (ARP Reply / ICMP Echo Reply -> `virtio_net.transmitFrame()` -> acquires `net_lock`).
* **Mandatory Invariant:** `onIrq()` / `pollRx()` MUST acquire `net_lock`, reclaim TX completions, pop a bounded batch of up to 16 completed RX buffers, refill RXQ with fresh `PacketPool` buffers, **release `net_lock`**, and ONLY THEN dispatch `netstack.onReceiveFrame()` on each popped packet before briefly re-acquiring `net_lock` to release the consumed pool buffer back to the free list (and refill RXQ if depleted). This guarantees zero lock-rank inversion (`55 -> 10`) and zero self-deadlock on reply TX.

### 2.4 IRQ Sleep Helper (`waitForRxActivity`)

* Callers awaiting ARP replies, DHCP offers/ACKs, or ICMP/UDP responses observe `seq = virtio_net.rxSeq()` and wait via `virtio_net.waitForRxActivity(seq, timeout_ticks)`.
* In polling mode, it polls `pollRx()` cleanly; in IRQ mode (`vdev.irq_mode != .polling`), when `percpu.current().lock_rank_top == 0` on `irq_dest_cpu`, it checks `rxSeq() != seq`, executes `sti; hlt; cli` (waking on MSI-X Vector `52` or LAPIC Vector `48` timeout), and restores entry `RFLAGS.IF` on return.

---

## 3. Zero-Copy Packet Buffer Pool (`TASK-031`, `src/net/pktbuf.zig`)

* Pre-allocates one contiguous DMA-coherent slab (`PKT_SLAB_BYTES = PKT_POOL_CAP * PKT_BUF_SIZE = 64 * 2048 = 128 KiB`) on kernel boot (or caller-backed buffer in host unit tests).
* Each descriptor slot (`0..63`) tracks `in_use`, `ref_count`, `headroom` (`10` or `12` bytes of `virtio_net_hdr`), `data_len` (Ethernet frame payload length), and intrusive `next_free` index (`u16`, `FREE_NONE = 0xFFFF`).
* Tracks live telemetry (`capacity`, `alloc_count`, `free_count`, `in_use`, `peak_in_use`, `exhausted_drops`) published in `/proc/virtio_net`.
* Refcounting (`retain` / `release`) ensures buffers are recycled without extra full-frame `memcpy` inside the RX/TX ring path.

---

## 4. IPv4 Longest-Prefix Routing Table (`TASK-031`, `src/net/route.zig`)

* Stores up to `MAX_ROUTES = 16` CIDR IPv4 entries (`network`, `netmask`, `gateway`, `metric`, `flags` with `RTF_UP = 0x0001` / `RTF_GATEWAY = 0x0002`, validated contiguous `prefix_len: 0..32`, `mtu`).
* **Netmask Validation (`netmaskToPrefixLen`):** Accepts strictly contiguous high-bit masks (`255.255.255.0` -> `24`, `0.0.0.0` -> `0`) and rejects non-contiguous masks (`255.0.255.0`).
* **Lookup Semantics:** Scans valid routes matching `(dst_ip & mask) == (network & mask)`, selects highest `prefix_len`, and breaks ties by lowest `metric`. When `gateway == 0.0.0.0` (`direct = true`), returns `next_hop = dst_ip`; otherwise returns `next_hop = gateway`.
* **Procfs Exposure:** `formatProcRoute` renders Linux-compatible `/proc/net/route` rows using little-endian 8-hex-digit IPv4 words (`10.0.3.0` -> `0003000A`, `255.255.255.0` -> `00FFFFFF`, `10.0.3.2` -> `0203000A`).

---

## 5. RFC 2131 / 2132 DHCPv4 Client (`TASK-031`, `src/net/dhcp.zig` & `src/net/netstack.zig`)

* Fixed BOOTP/DHCP header (`DhcpHeader`, `236` bytes) + 4-byte magic cookie `[99, 130, 83, 99]` + TLV option encoder/decoder (`>240` bytes padded to `>=300` bytes minimum DHCP UDP payload).
* Supported options:
  * `1` (Subnet Mask), `3` (Router / Default Gateway), `6` (DNS Server), `50` (Requested IP), `51` (IP Address Lease Time), `53` (DHCP Message Type: `1=DISCOVER`, `2=OFFER`, `3=REQUEST`, `5=ACK`, `6=NAK`), `54` (Server Identifier), `55` (Parameter Request List: `1, 3, 6, 51`).
* **State Machine (`DhcpClient`):**
  * Transitions cleanly across `init -> selecting -> requesting -> bound` (and resets to `init` on `NAK`).
  * `parseReply` enforces strict validation (`op == 2`, `htype == 1`, `hlen == 6`, matching `xid`, matching `chaddr[0..6]`, exact magic cookie, bounds-checked TLV parsing).
* **Kernel Integration (`netstack.runDhcpClient()`):**
  * Resets interface IPv4 to `0.0.0.0` before acquisition and transmits broadcast `255.255.255.255:67` UDP frames from port `68` (`sendDhcpBroadcast`).
  * Processes `UDP dst_port == 68` RX replies directly inside `netstack.onReceiveFrame()` and waits cleanly via `virtio_net.waitForRxActivity()`.
  * On `DHCPACK` (`BOUND`), installs:
    1. Dynamic interface `NetConfig` (`ip`, `netmask`, `gateway`, `dns_server`, `dhcp_server`, `lease_secs`, `dhcp_bound = true`),
    2. IPv4 routing table entries (direct subnet `/prefix` metric 0 + default route `0.0.0.0/0` via leased `gateway` metric 100),
    3. Refreshes VFS `/etc/resolv.conf` (`nameserver <dns_server>\n`) dynamically so userland DNS queries automatically discover the DHCP-provided resolver.
* **Backward Compatibility:** `netstack.init()` seeds Phase 1 defaults (`10.0.2.15/24`, gw `10.0.2.2`, dns `10.0.2.3`) so pre-`TASK-031` regression stages (`TASK-017..030`) continue functioning identically, while `TASK-031+` boots execute `netstack.runDhcpClient()` when `virtio_net.isReady()`.

---

## 6. RFC 9293 TCP/IPv4 Protocol Engine (`TASK-032`, `src/net/tcp.zig`)

### 6.1 Pure Layer 2 Architecture & Header Wire Contract

`src/net/tcp.zig` implements an independent, clean-sheet RFC 9293 / RFC 6298 / RFC 5681 TCP/IPv4 engine split into a 100% host-testable Layer 2 core (`TcpStack`) and a thin Layer 3 kernel adapter synchronized under `tcp_lock`:

1. **Header & Checksum:**
   * `TcpHdr` (`extern struct`, exact 20 bytes) with `comptime` checks on `@sizeOf == 20` and field offsets (`seq_num=4`, `ack_num=8`, `flags=13`, `window=14`, `checksum=16`).
   * Active `SYN` and `SYN|ACK` frames advertise `MSS = 1460` (`Kind=2, Len=4`, 24-byte header). Incoming options parse `OPT_END (0)`, `OPT_NOP (1)`, and `OPT_MSS (2)` with strict bounds checking (`default = 536` when omitted).
   * `tcpChecksum(src_ip, dst_ip, tcp_segment)` computes the RFC 9293 IPv4 pseudo-header + TCP segment ones-complement checksum on every outgoing and incoming segment; corrupted incoming segments are dropped and counted in `bad_checksums`.
   * Modulo-2^32 wrapping sequence comparisons (`seqLt`, `seqLe`, `seqGt`, `seqGe`, `seqDiff`) operate using signed 32-bit difference semantics.

2. **Complete 11-State RFC 9293 FSM & `/proc/net/tcp` Codes:**
   * `ESTABLISHED` (`01`), `SYN_SENT` (`02`), `SYN_RECV` (`03`), `FIN_WAIT1` (`04`), `FIN_WAIT2` (`05`), `TIME_WAIT` (`06`), `CLOSE` / `CLOSED` (`07`), `CLOSE_WAIT` (`08`), `LAST_ACK` (`09`), `LISTEN` (`0A`), `CLOSING` (`0B`).
   * Up to `MAX_TCP_CONNS = 16` concurrent TCBs (`TcpConn`), each with `TCP_TX_BUF_SIZE = 16384` and `TCP_RX_BUF_SIZE = 16384` circular ring buffers (`16 KiB` advertised receive window).

3. **Sliding Window, Flow Control & Loss Recovery (RFC 6298 & RFC 5681):**
   * **Flow Control & Segmentation:** Unacknowledged in-flight window `snd_nxt - snd_una <= min(snd_wnd, cwnd, tx_len)`. Out-of-order segments (`seq > rcv_nxt`) trigger immediate duplicate ACKs; partially overlapping retransmissions (`seq < rcv_nxt < seq + payload.len`) trim already-received prefix bytes cleanly.
   * **RFC 6298 RTT/RTO:** 100 Hz tick granularity with Karn's rule (do not sample RTT on retransmitted segments). Initial `rto_ticks = 20` (200 ms), bounds `[10, 500]` ticks, exponential backoff up to `MAX_RETRANSMITS = 8`. Expiry clears `retrans_pending`, halves `ssthresh = max(flight / 2, 2 * mss)`, resets `cwnd = mss`, and triggers retransmission of `snd_una`.
   * **RFC 5681 Reno Congestion Control:** Initial `cwnd = 2 * mss`, `ssthresh = 65535`; exponential Slow Start (`cwnd += acked` when `cwnd < ssthresh`), linear Congestion Avoidance (`cwnd += mss` per RTT when `cwnd >= ssthresh`), and Fast Retransmit + Fast Recovery on `dup_ack_count == 3`.
   * **Test Injection Hook:** `drop_next_tx_data` counter (settable via `IPPROTO_TCP` sockopt `0x7F01`) suppresses emission of the next `N` non-retransmit data segments to exercise genuine wire loss & RTO/Fast-Retransmit recovery under QEMU.

### 6.2 Pull-Based TX & Strict Lock-Order Invariant

* `tcp_lock: IrqSpinLock = .init(.ipc_or_sock)` (`LockRank.ipc_or_sock = 50`) guards `TcpStack` state.
* Outgoing wire emission uses pull-based single-segment polling: `kernelFlushTx()` acquires `tcp_lock`, calls `stack.pollTransmit()` for at most one `TcpOutSegment`, **releases `tcp_lock`**, and THEN transmits via `netstack.sendTcpSegment(&seg, allow_arp_wait)` (`net_lock` `LockRank.device = 55`).
* When called from `netstack.onReceiveFrame()` or `timer.onLapicTick()`, `allow_arp_wait` is `false` (non-blocking `lookupArp()` only) so interrupt handlers NEVER sleep waiting for ARP, and `task.wakeSocketReadWaiters()` / `task.wakeEpollWaiters()` (`LockRank.task_table = 10`) are NEVER invoked while `tcp_lock` is held.

---

## 7. Unified BSD Socket Layer (`TASK-033`, `src/net/socket.zig`, `src/personality/linux/sys_net.zig`)

### 7.1 Unified Readiness Model (`socket.pollMask`) & `epoll` Integration

Both `epoll.queryFdMask(.SOCKET)` and `sys_fs.socketPollFn()` delegate exclusively to `socket.pollMask(s_idx)` so `poll`/`ppoll`/`epoll_wait` and `SOCKET_OPS.poll` observe identical readiness transitions across external TCP, loopback TCP, UDP, and `AF_UNIX`:

* **TCP Listeners (`state == .LISTENING`):** Reports `EPOLLIN` whenever loopback `accept_count > 0` OR `tcp.kernelHasPendingAccept(conn_idx)` is true (`accept_queue` holds child TCBs that completed the 3-way handshake).
* **Non-Blocking Connecting Sockets (`state == .CONNECTING`):** Checks `tcp.kernelConnStatus(conn_idx)`:
  * `.ESTABLISHED` -> promotes `Socket.state = .CONNECTED`, `so_error = 0`, and reports `EPOLLOUT`.
  * `.reset` -> promotes `Socket.state = .CLOSED`, `so_error = 111 (ECONNREFUSED)`, and reports `EPOLLERR | EPOLLHUP`.
  * `.timed_out` -> promotes `Socket.state = .CLOSED`, `so_error = 110 (ETIMEDOUT)`, and reports `EPOLLERR | EPOLLHUP`.
  * Otherwise (`.SYN_SENT`) -> returns `0` until handshake completes.
* **Connected External TCP (`tcp_conn_idx != null`):**
  * `EPOLLIN` when `st.rx_len > 0`, `st.peer_fin`, or `shut_rd`.
  * `EPOLLRDHUP | EPOLLIN` when `st.peer_fin`.
  * `EPOLLHUP | EPOLLERR` when `st.reset` or `st.timed_out`.
  * `EPOLLOUT` when `st.tx_avail > 0` and `(st.state == .ESTABLISHED or st.state == .CLOSE_WAIT)` and `!shut_wr`.
* **UDP (`SOCK_DGRAM`):** `EPOLLIN` when `dgram_ready`, `EPOLLOUT` when `!shut_wr`.
* **Loopback Stream & `AF_UNIX`:** `EPOLLIN` when `rx_count > 0` or `peer_closed` or `shut_rd`; `EPOLLRDHUP | EPOLLHUP` when `peer_closed`; `EPOLLOUT` when connected, `!shut_wr`, `!peer_closed`, and peer RX ring has space.

### 7.2 Passive Open, `accept4`, `SO_REUSEADDR`, `shutdown` & Socket Options

1. **Passive Handshake Isolation:** In `TcpStack.onSegment` (`.LISTEN`), an incoming `SYN` spawns a `.SYN_RECEIVED` child TCB carrying `parent_listen_idx` without enqueuing it yet. Only when the final `ACK` promotes the child to `.ESTABLISHED` is it pushed onto the listener's `accept_queue` and `wakeSocketAcceptWaiters` + `wakeEpollWaiters` signaled.
2. **`accept4` Validation & Flag Isolation:** `accept4(fd, addr, addrlen, flags)` rejects unknown bits (`(flags & ~(SOCK_NONBLOCK | SOCK_CLOEXEC)) != 0`) with `-EINVAL`. Accepted child FDs receive `O_NONBLOCK`/`FD_CLOEXEC` strictly from `accept4` flags rather than inheriting listener flags, and `writePeerSockAddr` populates the peer's real IPv4 address and port.
3. **`SO_REUSEADDR` Bind Conflict Rules:** `bindInet` rejects duplicate active `.LISTENING` or `.BOUND` listeners on the same port with `-EADDRINUSE`. If `so_reuseaddr == 0`, any active/connected socket or TCP `TIME_WAIT` TCB (`tcp.kernelHasActivePortConflict`) also causes `-EADDRINUSE`; setting `SO_REUSEADDR=1` permits re-binding over non-listening/`TIME_WAIT` sockets.
4. **Full Half-Close (`shutdown(fd, how)`):** Enforces `SHUT_RD = 0` (`shut_rd = true`, reads return `0` EOF), `SHUT_WR = 1` (`shut_wr = true`, transmits `FIN`, subsequent writes fail with `-EPIPE`), and `SHUT_RDWR = 2` (returns `-EINVAL` for invalid `how`).
5. **`setsockopt`/`getsockopt` Matrix:**
   * `SOL_SOCKET (1)`: `SO_REUSEADDR (2)`, `SO_TYPE (3)`, `SO_ERROR (4, clear-on-read)`, `SO_SNDBUF (7)`, `SO_RCVBUF (8)`, `SO_KEEPALIVE (9)`, `SO_ACCEPTCONN (30)`.
   * `IPPROTO_TCP (6)`: `TCP_NODELAY (1)`, `TCP_TINUX_DROP_NEXT (0x7F01)`.
   * Unsupported level or optname returns `-ENOPROTOOPT (-92)`.
