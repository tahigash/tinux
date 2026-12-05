#!/usr/bin/env python3
"""Clean-sheet Python 3 stdlib HTTP/1.1 test harness for Tinux TASK-033."""

import argparse
import json
import os
import signal
import socket
import sys
import threading
import time


def write_stats(path, stats, lock):
    with lock:
        data = json.dumps(stats, sort_keys=True)
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="ascii", newline="\n") as f:
            f.write(data + "\n")
        os.replace(tmp, path)


def recv_http_request(conn):
    buf = bytearray()
    header_end = -1
    while len(buf) < 65536:
        chunk = conn.recv(4096)
        if not chunk:
            break
        buf.extend(chunk)
        header_end = buf.find(b"\r\n\r\n")
        if header_end != -1:
            break
    if header_end == -1:
        return None, None, b""

    head_raw = bytes(buf[:header_end]).decode("ascii", errors="replace")
    body_buf = bytearray(buf[header_end + 4 :])
    lines = head_raw.split("\r\n")
    req_line = lines[0].split()
    if len(req_line) < 2:
        return None, None, b""
    method, path = req_line[0], req_line[1]

    content_len = None
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            if k.strip().lower() == "content-length":
                content_len = int(v.strip())

    if content_len is not None:
        while len(body_buf) < content_len:
            chunk = conn.recv(min(4096, content_len - len(body_buf)))
            if not chunk:
                break
            body_buf.extend(chunk)
        body = bytes(body_buf[:content_len])
    elif method in ("POST", "PUT"):
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            body_buf.extend(chunk)
        body = bytes(body_buf)
    else:
        body = bytes(body_buf)

    return method, path, body


def send_http_response(conn, status, ctype, body_bytes):
    hdr = (
        f"HTTP/1.1 {status}\r\n"
        f"Content-Type: {ctype}\r\n"
        f"Content-Length: {len(body_bytes)}\r\n"
        "Connection: close\r\n"
        "\r\n"
    ).encode("ascii")
    conn.sendall(hdr + body_bytes)


def inbound_worker(idx, guest_fwd_port, stats, lock, stats_file):
    expected = f"worker={idx};".encode("ascii")
    req = (
        f"GET /worker/{idx} HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{guest_fwd_port}\r\n"
        "Connection: close\r\n"
        "\r\n"
    ).encode("ascii")

    for _attempt in range(15):
        s = None
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(8.0)
            s.connect(("127.0.0.1", guest_fwd_port))
            s.sendall(req)
            resp = bytearray()
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                resp.extend(chunk)
            raw = bytes(resp)
            if b"HTTP/1.1 200 OK" in raw and expected in raw:
                with lock:
                    stats["inbound_ok_count"] += 1
                    stats["inbound_workers"].append(idx)
                write_stats(stats_file, stats, lock)
                return
        except OSError:
            pass
        finally:
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass
        time.sleep(0.15)


def launch_inbound_burst(guest_fwd_port, stats, lock, stats_file):
    # Give guest a moment to close outbound control socket and enter epoll_wait loop.
    time.sleep(0.08)
    threads = []
    for i in range(4):
        t = threading.Thread(
            target=inbound_worker,
            args=(i, guest_fwd_port, stats, lock, stats_file),
            daemon=True,
        )
        t.start()
        threads.append(t)
    for t in threads:
        t.join(timeout=15.0)
    write_stats(stats_file, stats, lock)


def handle_client(conn, guest_fwd_port, stats, lock, stats_file):
    try:
        conn.settimeout(10.0)
        method, path, body = recv_http_request(conn)
        if method is None:
            return
        if method == "GET" and path == "/api/info":
            payload = b'{"service":"tinux-http-harness","status":"ok","task":"TASK-033"}'
            send_http_response(conn, "200 OK", "application/json", payload)
            with lock:
                stats["get_ok"] = True
            write_stats(stats_file, stats, lock)
        elif method == "POST" and path == "/api/echo":
            reply = b"ECHO:" + body
            send_http_response(conn, "200 OK", "text/plain", reply)
            with lock:
                stats["post_bytes"] = len(body)
                if len(body) > 0:
                    stats["post_halfclose_ok"] = True
            write_stats(stats_file, stats, lock)
        elif method == "GET" and path == "/trigger_inbound":
            send_http_response(conn, "200 OK", "text/plain", b"TRIGGERED")
            with lock:
                stats["trigger_seen"] = True
            write_stats(stats_file, stats, lock)
            if guest_fwd_port > 0:
                threading.Thread(
                    target=launch_inbound_burst,
                    args=(guest_fwd_port, stats, lock, stats_file),
                    daemon=True,
                ).start()
        else:
            send_http_response(conn, "404 Not Found", "text/plain", b"not found")
    except OSError:
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--stats-file", required=True)
    ap.add_argument("--guest-fwd-port", type=int, default=0)
    args = ap.parse_args()

    stats = {
        "get_ok": False,
        "post_halfclose_ok": False,
        "post_bytes": 0,
        "trigger_seen": False,
        "inbound_ok_count": 0,
        "inbound_workers": [],
    }
    lock = threading.Lock()
    write_stats(args.stats_file, stats, lock)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(32)
    srv.settimeout(0.5)
    port = srv.getsockname()[1]

    with open(args.port_file, "w", encoding="ascii", newline="\n") as f:
        f.write(f"{port}\n")

    stop_event = threading.Event()

    def on_sig(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, on_sig)
    signal.signal(signal.SIGINT, on_sig)

    try:
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            t = threading.Thread(
                target=handle_client,
                args=(conn, args.guest_fwd_port, stats, lock, args.stats_file),
                daemon=True,
            )
            t.start()
    finally:
        write_stats(args.stats_file, stats, lock)
        srv.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
