# Specification: TASK-031 -- IRQ-Driven VirtIO-Net RX/TX, Packet Pool, IPv4 Routing & DHCPv4 Client

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Author `docs/architecture/NETWORK_TCP_STACK.md`, update `docs/architecture/INTERRUPT_MAP.md` (Vector `52` bound to `virtio_net.onIrq()`), and draft `SPEC_TASK_031.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit VirtIO 1.2 net header ABI (`VirtioNetHdrLegacy` 10B vs `VirtioNetHdrModern` 12B), RFC 2131 `DhcpHeader` (236B), strict `net_lock` release-before-dispatch IRQ invariant, longest-prefix IPv4 routing, and backward compatibility with `TASK-017..030`.
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU SLIRP DHCPv4 + MSI-X Vector `52` runs (`TASK-031`), and full cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware and network wire `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
4. **3-Strike Escalation Protocol:**
   * If `zig build`, `zig build test`, or the QEMU harness fails **3 consecutive times**, do not attempt a 4th ungrounded patch.
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md`, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, lwIP, smoltcp, Unikraft, QEMU, or any external repository.

---

## 1. Zig Idiom Cheat Sheet (Kernel Freestanding Rules -- Zig 0.17.1)

| Operation | Prohibited (Deprecated) | Required (Modern Zig 0.17.1) |
| :--- | :--- | :--- |
| Pointer to integer | `@ptrToInt(ptr)` | `@intFromPtr(ptr)` |
| Integer to pointer | `@intToPtr(*T, addr)` | `@as(*T, @ptrFromInt(addr))` |
| Bit cast | `@bitCast(DestType, val)` | `@as(DestType, @bitCast(val))` |
| Alignment cast | `@alignCast(4096, ptr)` | `@as(*align(N) T, @alignCast(ptr))` |
| Enum to integer | `@enumToInt(e)` | `@intFromEnum(e)` |
| Integer to enum | `@intToEnum(MyEnum, i)` | `@as(MyEnum, @enumFromInt(i))` |
| C / Wire struct | `struct { ... }` | `extern struct { ... }` |
| Calling conventions | `callconv(.C)` / `callconv(.Naked)` | `callconv(.c)` / `callconv(.naked)` |
| Branch hints & dispatch | `@setCold(true)` / `while (true) switch` | `@branchHint(.cold)` / `.likely` and labeled `sw: switch (s)` |
| Array repetition | `[_]T{v} ** N` | `@splat(v)` or `@as([N]T, @splat(v))` |
| Dynamic collections | Managed `std.ArrayList(T)` | `std.ArrayListUnmanaged(T)` |
| Memory search | `std.mem.indexOf*` | `std.mem.find*` |

---

## 2. Task Metadata & Scope

* **Task ID:** `TASK-031`
* **Title:** IRQ-Driven VirtIO-Net RX/TX, Packet Pool, IPv4 Routing & DHCPv4 Client
* **Subsystem:** `drivers/virtio_net` / `net/pktbuf` / `net/route` / `net/dhcp` / `net/netstack` / `fs/procfs`
* **Target Files to Create/Modify:**
  * `src/net/pktbuf.zig` (New: Layer 2 DMA/slab zero-copy 64x2048B refcounted packet buffer pool)
  * `src/net/route.zig` (New: Layer 2 IPv4 CIDR longest-prefix routing table + `/proc/net/route` formatter)
  * `src/net/dhcp.zig` (New: Layer 2 RFC 2131/2132 DHCPv4 wire codec & `init/selecting/requesting/bound` FSM)
  * `src/drivers/virtio_net.zig` (Modify: dual-mode Modern VirtIO 1.0 PCI `0x1041`/`0x1000` MSI-X Vector `52` + legacy I/O fallback, unified `dma.allocCoherent` rings & `pktbuf.PacketPool`, lock-safe `onIrq()`)
  * `src/arch/x86_64/idt.zig` (Modify: route `apic.VIRTIO_NET_VECTOR` Vector `52` to `virtio_net.onIrq()`)
  * `src/drivers/timer.zig` (Modify: poll `virtio_net.pollRx()` only in polling mode)
  * `src/net/netstack.zig` (Modify: integrate `RouteTable`, `DhcpClient`, dynamic IP/mask/gateway/DNS config, UDP port `68` RX dispatch, IRQ wakeup waits, and `/etc/resolv.conf` refresh)
  * `src/personality/linux/sys_net.zig` (Modify: use dynamic `netstack.getLocalIp()` and `virtio_net.waitForRxActivity`)
  * `src/fs/procfs.zig` (Modify: expose `/proc/virtio_net`, `/proc/net/route`, and `/proc/net/dhcp`)
  * `src/main.zig` (Modify: add `TaskId.TASK_031` and run `netstack.runDhcpClient()` on boot for `TASK-031+`)
  * `src/host_tests.zig` (Modify: add host tests for `pktbuf`, `route`, `dhcp`, and `VirtioNetHdr` ABI layouts)
  * `src/user/dhcp_net_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger verifying MSI-X Vector `52`, packet pool, routing table, dynamic DHCPv4 lease, ICMP ping, and DNS over leased config)
  * `scripts/verify_qemu.sh` (Modify: compile `/bin/dhcp_net_test`, boot `TASK-031+` with Modern `virtio-net-pci` & custom SLIRP DHCP `10.0.3.20/24` subnet, verify markers)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/NETWORK_TCP_STACK.md` (Created: Stage D master design document covering Framekernel boundaries, dual-mode Modern VirtIO 1.0 `virtio-net` Vector `52` architecture, `VirtioNetHdrModern` 12B vs `VirtioNetHdrLegacy` 10B ABI, lock-rank-safe IRQ dispatch, `PacketPool`, IPv4 longest-prefix routing, and RFC 2131 DHCPv4 client)
  * `docs/architecture/INTERRUPT_MAP.md` (Updated: Vector `52` bound actively to `virtio_net.onIrq()`)
* **Normative Public Specifications:**
  * OASIS Virtual I/O Device (VirtIO) Specification v1.2 (Sections 2.7 Split Virtqueues, 4.1 VirtIO Over PCI Bus, 5.1 Network Device, 5.1.6 Device Operation)
  * IETF RFC 791 (Internet Protocol v4), RFC 768 (User Datagram Protocol), RFC 792 (ICMP), RFC 826 (ARP)
  * IETF RFC 2131 (Dynamic Host Configuration Protocol) & RFC 2132 (DHCP Options and BOOTP Vendor Extensions)
  * POSIX.1-2024 BSD Socket Semantics
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, lwIP, smoltcp, Unikraft, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-031
./scripts/verify_qemu.sh TASK-031 30
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-031 30
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `11/11`.
* `zig build test --summary all`: zero failures, zero allocator leaks (`PacketPool`, `RouteTable`, `DhcpClient`, and `VirtioNetHdr` tests pass).
* `verify_qemu.sh TASK-031 30`:
  * Serial output includes `[TINUX_NET]`, `[TINUX_DHCP] Bound eth0:`, `/proc/virtio_net` showing `transport: virtio-1.0-modern`, `pci_device_id: 0x1041`, `irq_mode: msix-vec52`, `pkt_pool_drops: 0`, `/proc/net/dhcp` showing `state: BOUND` with `10.0.3.20` / `255.255.255.0` / `10.0.3.2` / `10.0.3.3`, `/proc/net/route`, `[TINUX_DHCP_NET]`, and `[TINUX_TEST] PASS: TASK-031`.
