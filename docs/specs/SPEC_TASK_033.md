# Specification: TASK-033 -- Unified BSD Socket Layer over TCP/UDP/UNIX (epoll, SO_REUSEADDR, Non-Blocking connect/accept4, shutdown, getsockopt & Outbound/Inbound HTTP/1.1)

> **Usage Workflow:**
> 1. **[Architect Step 1 - AI System Architect]:** Expand Section 7 of `docs/architecture/NETWORK_TCP_STACK.md` and draft `SPEC_TASK_033.md`.
> 2. **[Architect Step 2 - AI Code Auditor]:** Audit passive handshake gating (`accept_queue` pushed only on `SYN_RECEIVED -> ESTABLISHED`), unified `socket.pollMask()`, non-blocking `connect` (`-EINPROGRESS` / `-EALREADY`), `SO_REUSEADDR` conflict semantics, `accept4` flag isolation, `shutdown(SHUT_RD/SHUT_WR/SHUT_RDWR)`, `SOL_SOCKET`/`IPPROTO_TCP` sockopts, and full regression compatibility (`TASK-013`, `TASK-014`, `TASK-027`, `TASK-031`, `TASK-032`).
> 3. **[Builder Step 3 - Autonomous AI Builder]:** Implement cleanly in Zig `0.17.1` & Python 3 stdlib from scratch and pass Tier 0, Tier 1 host unit tests, 3x Tier 2 QEMU HTTP/1.1 + multiplexed `epoll` runs (`TASK-033`), and cumulative regressions.

---

## 0. Builder Agent Operating Rules (For Autonomous AI Builder)

You are the **Implementation Builder**. Adhere strictly to the following rules:

1. **No Architectural Improvisation:**
   Do not rename structs, change field types, alter function signatures, or modify directory paths defined in this specification.
2. **Strict Zig Version Idioms:**
   Never output deprecated Zig idioms (0.10..0.13 era built-ins). Follow Section 1's "Zig Idiom Cheat Sheet" exclusively.
3. **Compile-Time ABI Verification:**
   Every hardware, UAPI, and network wire `extern struct` MUST include `comptime` assertions (`@sizeOf` and `@offsetOf`).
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

* **Task ID:** `TASK-033`
* **Title:** Unified BSD Socket Layer over TCP/UDP/UNIX (`epoll`, `SO_REUSEADDR`, Non-Blocking `connect`/`accept4`, `shutdown`, `getsockopt` & HTTP/1.1)
* **Subsystem:** `net/socket` / `net/tcp` / `fs/epoll` / `personality/linux` / `uapi/errno`
* **Target Files to Create/Modify:**
  * `src/uapi/errno.zig` (Modify: add `ENOPROTOOPT=92`, `ESHUTDOWN=108`, `EALREADY=114`, `EINPROGRESS=115`)
  * `src/net/tcp.zig` (Modify: passive open `parent_listen_idx` completion gating, `kernelListen`, `kernelHasPendingAccept`, `kernelPopAccepted`, `kernelHasActivePortConflict`)
  * `src/net/socket.zig` (Modify: `SocketState.CONNECTING`, `SO_REUSEADDR` conflict/rebind, `SHUT_RD`/`SHUT_WR` half-close, `SOL_SOCKET`/`IPPROTO_TCP` option state, unified `pollMask()`)
  * `src/fs/epoll.zig` (Modify: delegate `.SOCKET` readiness in `queryFdMask` to `socket.pollMask()`)
  * `src/personality/linux/sys_fs.zig` (Modify: delegate `socketPollFn` to `socket.pollMask()`; enforce `shut_rd`/`shut_wr`/`CONNECTING` in `socketReadFn` & `socketWriteFn`)
  * `src/personality/linux/sys_net.zig` (Modify: non-blocking `connect` `-EINPROGRESS`/`-EALREADY`, external TCP `listen`/`accept4` with `SOCK_NONBLOCK`/`SOCK_CLOEXEC` & flag validation, `shutdown(how)`, full `setsockopt`/`getsockopt`, real external `writePeerSockAddr`)
  * `src/main.zig` (Modify: add `TaskId.TASK_033`)
  * `src/host_tests.zig` (Modify: add host tests for new errnos, passive TCP accept gating, `SO_REUSEADDR`, `shutdown`, and `socket.pollMask()`)
  * `tools/tinux_http_harness.py` (New: clean-sheet Python 3 stdlib HTTP/1.1 host test server & 4-worker concurrent inbound challenger)
  * `src/user/http_socket_test.zig` (New: standalone `-fno-PIE` Ring 3 challenger verifying BSD socket semantics, non-blocking HTTP client, and multiplexed TCP/UDP/UNIX `epoll` HTTP server)
  * `scripts/verify_qemu.sh` (Modify: compile `/bin/http_socket_test`, launch `tinux_http_harness.py`, add SLIRP `hostfwd` on `TASK_NUM == 33`, audit guest & host JSON)

### 2.1 Design Document & Originality Provenance

* **Architecture Design Documents (Created / Updated):**
  * `docs/architecture/NETWORK_TCP_STACK.md` (Updated: Section 7 Unified BSD Socket Layer: unified `socket.pollMask()`, passive open handshake gating, non-blocking `connect`/`accept4`, `SO_REUSEADDR` conflict rules, `shutdown(how)`, and `setsockopt`/`getsockopt` matrix)
* **Normative Public Specifications:**
  * POSIX.1-2024 (IEEE Std 1003.1) Socket Interfaces (`socket`, `bind`, `listen`, `accept`, `connect`, `shutdown`, `getsockopt`, `setsockopt`)
  * Linux ABI / Man-Pages (`socket(7)`, `tcp(7)`, `epoll(7)`, `accept4(2)`, `connect(2)`, `shutdown(2)`, `getsockopt(2)`)
  * IETF RFC 9293 (Transmission Control Protocol (TCP) Specification)
  * IETF RFC 9112 (HTTP/1.1 Message Syntax and Routing)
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
zig build -Dtask=TASK-033
./scripts/verify_qemu.sh TASK-033 45
TINUX_QEMU_MEM=256M ./scripts/verify_qemu.sh TASK-033 45
```

### 3.2 Expected Output (Pass Criteria)

* `check_specs.sh`: Phase 1 `20/20`, Phase 2 `13/13`.
* `zig build test --summary all`: zero failures, zero allocator leaks.
* `verify_qemu.sh TASK-033 45`:
  * Serial output includes `[TINUX_HTTP_SOCKET] Unified BSD Socket Layer (TCP/UDP/UNIX epoll, SO_REUSEADDR, non-blocking connect/accept4, shutdown, getsockopt & HTTP/1.1 client/server) verified!` and `[TINUX_TEST] PASS: TASK-033`.
  * Host `tinux_http_harness.py` JSON stats report `get_ok == true`, `post_halfclose_ok == true`, `inbound_ok_count == 4`.
