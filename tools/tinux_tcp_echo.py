#!/usr/bin/env python3
"""Clean-sheet Python 3 stdlib TCP test server for Tinux TASK-032."""

import argparse
import json
import os
import socket
import struct
import sys
import threading


def recv_exact(conn, length):
    chunks = []
    remaining = length
    while remaining > 0:
        data = conn.recv(min(remaining, 16384))
        if not data:
            break
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def recv_line(conn):
    buf = bytearray()
    while len(buf) < 256:
        b = conn.recv(1)
        if not b:
            return None
        if b == b"\n":
            return bytes(buf).decode("ascii", errors="replace")
        buf.extend(b)
    return bytes(buf).decode("ascii", errors="replace")


def handle_client(conn, stats, lock):
    closed = False
    try:
        conn.settimeout(15.0)
        line = recv_line(conn)
        if line is None:
            return

        if line.startswith("ECHO:"):
            turns = 0
            cur = line
            while cur is not None:
                if not cur.startswith("ECHO:"):
                    break
                payload = (cur[5:] + "\n").encode("ascii")
                conn.sendall(payload)
                turns += 1
                cur = recv_line(conn)
            with lock:
                if turns >= 3:
                    stats["echo_ok"] = True
                    stats["echo_turns"] += turns
        elif line.startswith("BULK:"):
            size = int(line.split(":", 1)[1].strip())
            rx = recv_exact(conn, size)
            expected = bytes(((i * 131 + 17) & 0xFF) for i in range(size))
            ok = len(rx) == size and rx == expected
            reply = bytes(((i * 73 + 91) & 0xFF) for i in range(size))
            if ok:
                conn.sendall(reply)
            with lock:
                stats["bulk_bytes_rx"] = len(rx)
                stats["bulk_bytes_tx"] = len(reply) if ok else 0
                stats["bulk_ok"] = ok
        elif line.startswith("RESET"):
            with lock:
                stats["reset_ok"] = True
            linger_fmt = "HH" if os.name == "nt" else "ii"
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack(linger_fmt, 1, 0))
            conn.close()
            closed = True
        elif line.startswith("LOSS:"):
            size = int(line.split(":", 1)[1].strip())
            rx = recv_exact(conn, size)
            expected = bytes(((i * 53 + 29) & 0xFF) for i in range(size))
            ok = len(rx) == size and rx == expected
            if ok:
                conn.sendall(f"LOSS_OK:{size}\n".encode("ascii"))
            with lock:
                stats["loss_bytes_rx"] = len(rx)
                stats["loss_ok"] = ok
    finally:
        if not closed:
            try:
                conn.close()
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--stats-file", required=True)
    args = ap.parse_args()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(16)
    srv.settimeout(0.25)
    active_port = srv.getsockname()[1]

    stats = {
        "active_port": active_port,
        "echo_ok": False,
        "echo_turns": 0,
        "bulk_ok": False,
        "bulk_bytes_rx": 0,
        "bulk_bytes_tx": 0,
        "reset_ok": False,
        "loss_ok": False,
        "loss_bytes_rx": 0,
    }
    lock = threading.Lock()

    os.makedirs(os.path.dirname(os.path.abspath(args.port_file)), exist_ok=True)
    tmp_port = args.port_file + ".tmp"
    with open(tmp_port, "w", encoding="ascii", newline="\n") as f:
        f.write(f"{active_port}\n")
    os.replace(tmp_port, args.port_file)

    threads = []
    try:
        while True:
            with lock:
                if stats["echo_ok"] and stats["bulk_ok"] and stats["reset_ok"] and stats["loss_ok"]:
                    break
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            t = threading.Thread(target=handle_client, args=(conn, stats, lock), daemon=True)
            t.start()
            threads.append(t)
    except KeyboardInterrupt:
        pass
    finally:
        for t in threads:
            t.join(timeout=2.0)
        with lock:
            with open(args.stats_file, "w", encoding="ascii", newline="\n") as f:
                json.dump(stats, f, indent=2)
                f.write("\n")
        srv.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
