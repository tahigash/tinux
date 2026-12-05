# Specification: TASK-032 -- Original RFC 9293 TCP/IPv4 State Machine (Handshake, Sliding Window, Retransmission & Congestion Control)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand Section 6 of `docs/architecture/NETWORK_TCP_STACK.md` and draft `SPEC_TASK_032.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit `TcpHdr` (20B `extern struct`), RFC 9293 IPv4 pseudo-header checksum, 11-state TCP FSM, modulo-2^32 sequence wrapping, RFC 6298 RTT/RTO & Karn's algorithm, RFC 5681 Reno congestion control, pull-based `kernelFlushTx()` lock hierarchy (`tcp_lock = 50` released before `net_lock = 55` and `task_table_lock = 10`), and full loopback compatibility (`TASK-013`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` & Python 3 stdlib from scratch and pass Tier 0, Tier 1 host simulator tests, 3x Tier 2 QEMU TCP/loss runs (`TASK-032`), and cumulative regressions.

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
   * Stop immediately after the 3rd failure, generate `ESCALATION_REPORT.md` following Section 7, and halt for architectural review.
5. **Design-Doc-First & Original Implementation Gate:**
   * Implement strictly from scratch using only the normative public specifications listed in Section 2.1. Zero source code, comments, or headers may be copied or adapted from Linux, lwIP, smoltcp, BSD, QEMU, or any external repository.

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

* **Task ID:** `TASK-032`
* **Title:** Original RFC 9293 TCP/IPv4 State Machine (Handshake, Sliding Window, Retransmission & Congestion Control)
* **Subsystem:** `net/tcp` / `net/netstack` / `net/socket` / `drivers/timer` / `personality/linux` / `fs/procfs`
* **Target Files to Create/Modify:**
  * `src/net/tcp.zig` (New: Layer 2 pure host-testable RFC 9293/6298/5681 TCP/IPv4 `TcpStack` + `IrqSpinLock` kernel adapter)
  * `src/net/netstack.zig` (Modify: `IPPROTO_TCP = 6` RX dispatch, non-blocking `lookupArp()`, `ensureArpForDest()`, `sendTcpSegment()`)
  * `src/drivers/timer.zig` (Modify: invoke `tcp.kernelOnTimerTick(now)` from PIT/LAPIC timer ticks)
  * `src/net/socket.zig` (Modify: add `tcp_conn_idx: ?usize` field and trigger `tcp.kernelClose()` on final `close()`)
  * `src/personality/linux/sys_net.zig` (Modify: external `AF_INET`/`SOCK_STREAM` `connect`, `sendto`, `recvfrom`, `shutdown`, `getpeername`/`getsockname`, `setsockopt` loss injection)
  * `src/personality/linux/sys_fs.zig` (Modify: support `tcp_conn_idx` in `socketReadFn`, `socketWriteFn`, `socketPollFn`; dynamic `getLocalIp()`)
  * `src/fs/procfs.zig` (Modify: append external TCP connections to `/proc/net/tcp` and publish `/proc/net/tcp_stats`)
  * `src/main.zig` (Modify: import `tcp`, `refAllDecls(tcp)`, add `TaskId.TASK_032`)
  * `src/host_tests.zig` (Modify: add `TcpHdr` ABI, checksum, MSS, wraparound, and `SimNet` handshake/64K/loss-retransmit/FIN/RST unit tests)
  * `tools/tinux_tcp_echo.py` (New: clean-sheet Python 3 stdlib TCP echo, 64 KiB bulk & loss-recovery host test server)
  * `src/user/tcp_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger verifying external TCP handshake, bulk stream, closed-port RST & live packet-loss recovery)
  * `scripts/verify_qemu.sh` (Modify: compile `/bin/tcp_test`, launch `tinux_tcp_echo.py` for `TASK-032`, validate guest serial output and host JSON metrics)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/NETWORK_TCP_STACK.md` (Updated: Section 6 RFC 9293 TCP/IPv4 FSM, 20B `TcpHdr`, pseudo-header checksum, 16 KiB TX/RX sliding windows, RFC 6298 RTT/RTO, RFC 5681 Reno congestion control, pull-based `kernelFlushTx()` & lock-rank invariants)
* **Normative Public Specifications:**
  * IETF RFC 9293 (Transmission Control Protocol (TCP) Specification)
  * IETF RFC 6298 (Computing TCP's Retransmission Timer)
  * IETF RFC 5681 (TCP Congestion Control: Slow Start, Congestion Avoidance, Fast Retransmit & Fast Recovery)
  * IETF RFC 791 (Internet Protocol v4)
  * POSIX.1-2024 BSD Socket Semantics (`connect`, `sendto`, `recvfrom`, `shutdown`, `getsockname`, `getpeername`, `setsockopt`)
* **Original Implementation Attestation:**
  * This task is designed and implemented completely from scratch in Zig and Python 3 stdlib based exclusively on the normative public specifications above. Zero source code, comments, or headers are copied or adapted from Linux, lwIP, smoltcp, BSD, QEMU, or any external repository.

---

## 3. Verification Harness & Pass Criteria

### 3.1 Verification Commands

```bash
python scripts/check_license_guardrails.py
python scripts/check_ascii_integrity.py
bash scripts/check_specs.sh
zig build test --summary all
zig build -Dtask=TASK-032
./scripts/verify_qemu.sh TASK-032 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-032 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `12/12`.
* `zig build test --summary all`: zero failures, zero allocator leaks (`SimNet` 64 KiB, packet-loss RTO & Fast Retransmit, FIN/RST tests pass).
* `verify_qemu.sh TASK-032 45`:
  * Serial output includes `[TINUX_TCP] RFC 9293 TCP/IPv4 handshake, 64 KiB sliding window, packet-loss retransmission & congestion control verified!`, `/proc/net/tcp_stats` (`bad_checksums: 0`, `retransmits >= 2`), and `[TINUX_TEST] PASS: TASK-032`.
  * Host `tinux_tcp_echo.py` JSON stats report `echo_ok == true`, `bulk_ok == true`, `bulk_bytes_rx == 65536`, `loss_ok == true`, `loss_bytes_rx == 16384`.
