#!/usr/bin/env python3
"""Loopback-only misbehaving peers for the postfiatl1v2 PR #406 review (stdlib only).

Usage: pr406_servers.py MODE PORT [options]
  trickle-transport  read the request line, send one space every --gap-ms for
                     --hold-s seconds, then a valid transport catch-up answer
                     (tip read from --tip-file at answer time)
  trickle-rpc        read the request line, forward it to the real rpc-serve at
                     --upstream PORT, then send one space every --gap-ms for
                     --hold-s seconds before its real answer
  never-answer       read the request line, send nothing for --hold-s, close
  never-read         never read a byte (receive buffer shrunk to the minimum),
                     hold the connection --hold-s, close
  never-accept       listen(0) with the accept queue filled by one own dial and
                     never accept: a further dial gets no SYN-ACK
  fast-transport     answer the transport request at once (control)
  fast-rpc           forward to --upstream and return its answer at once (control)
Binds 127.0.0.1 only. Every connection gets its own thread; every event is one
line on stderr with seconds since start. Prints READY when listening.
"""
import argparse
import json
import socket
import sys
import threading
import time

T0 = time.monotonic()


def log(msg):
    print(f"SRV +{time.monotonic() - T0:7.3f}s {msg}", file=sys.stderr, flush=True)


def read_line(conn):
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = conn.recv(65536)
        if not chunk:
            break
        buf += chunk
    return buf


def transport_answer(request_line, tip_file):
    request = json.loads(request_line)
    with open(tip_file, encoding="utf-8") as f:
        tip = json.load(f)
    answer = {
        "schema": "postfiat-transport-catch-up-read-response-v1",
        "topology_id": request["topology_id"],
        "from": "validator-1",
        "request_message_id": request["frame"]["message_id"],
        "result": tip,
    }
    return (json.dumps(answer) + "\n").encode()


def upstream_answer(request_line, port):
    with socket.create_connection(("127.0.0.1", port), timeout=30) as up:
        up.sendall(request_line)
        return read_line(up)


def trickle(conn, gap_ms, hold_s):
    sent = 0
    end = time.monotonic() + hold_s
    while time.monotonic() < end:
        conn.sendall(b" ")
        sent += 1
        time.sleep(gap_ms / 1000)
    return sent


def handle(conn, n, args):
    try:
        if args.mode == "never-read":
            log(f"conn {n} accepted; not reading, holding {args.hold_s}s")
            time.sleep(args.hold_s)
            return
        request_line = read_line(conn)
        log(f"conn {n} request {len(request_line)} bytes")
        if args.mode == "never-answer":
            time.sleep(args.hold_s)
            return
        if args.mode in ("trickle-transport", "fast-transport"):
            make = lambda: transport_answer(request_line, args.tip_file)
        else:
            answer = upstream_answer(request_line, args.upstream)
            log(f"conn {n} upstream answer {len(answer)} bytes")
            make = lambda: answer
        if args.mode.startswith("trickle"):
            sent = trickle(conn, args.gap_ms, args.hold_s)
            log(f"conn {n} trickled {sent} spaces")
        conn.sendall(make())
        log(f"conn {n} answer sent")
        time.sleep(0.5)
    except OSError as error:
        log(f"conn {n} {type(error).__name__}: {error}")
    finally:
        conn.close()
        log(f"conn {n} closed")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("mode", choices=["trickle-transport", "trickle-rpc", "never-answer",
                                    "never-read", "never-accept", "fast-transport", "fast-rpc"])
    p.add_argument("port", type=int)
    p.add_argument("--gap-ms", type=int, default=20)
    p.add_argument("--hold-s", type=float, default=3.0)
    p.add_argument("--tip-file")
    p.add_argument("--upstream", type=int)
    args = p.parse_args()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if args.mode == "never-read":
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1)
    srv.bind(("127.0.0.1", args.port))
    if args.mode == "never-accept":
        srv.listen(0)
        filler = socket.create_connection(("127.0.0.1", args.port), timeout=5)
        log(f"mode=never-accept port={args.port} accept queue filled by {filler.getsockname()}, never accepting")
        print("READY", flush=True)
        while True:
            time.sleep(3600)
    srv.listen(16)
    log(f"mode={args.mode} port={args.port} gap_ms={args.gap_ms} hold_s={args.hold_s} "
        f"rcvbuf={srv.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)}")
    print("READY", flush=True)
    n = 0
    while True:
        conn, _ = srv.accept()
        n += 1
        threading.Thread(target=handle, args=(conn, n, args), daemon=True).start()


if __name__ == "__main__":
    main()
