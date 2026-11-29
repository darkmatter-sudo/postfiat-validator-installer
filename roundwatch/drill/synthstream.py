#!/usr/bin/env python3
"""Synthetic ledger stream + textfile server for the roundwatch alert drill (Python 3 stdlib only, loopback only).

synthstream.py node --port P --plan normal:120,slowmix:1500,normal:1200 [--start-index N]
    ws:// server on 127.0.0.1:P that answers `subscribe` like a node and then sends `ledgerClosed` frames to every
    subscribed connection on a timeline: normal = one ledger every 3.0 s; slowmix = every 5th round 5.5 s, the
    others 3.0 s (20 % slow, p95 in the 5-6 s bucket); silent = connections stay open, no ledger. The last phase
    lasts until SIGTERM. One line per phase change on stdout.
synthstream.py serve --dir D --port P
    HTTP on 127.0.0.1:P: GET /metrics returns every D/*.prom concatenated (text format 0.0.4), for a drill
    Prometheus. Nothing else is served.
"""

import argparse
import base64
import glob
import hashlib
import http.server
import json
import os
import signal
import socket
import struct
import sys
import threading
import time

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MODES = ("normal", "slowmix", "silent")


def parse_plan(text):
    plan = []
    for part in text.split(","):
        mode, _, sec = part.partition(":")
        if mode not in MODES or not sec.isdigit() or int(sec) <= 0:
            raise ValueError(f"bad plan part {part!r} (MODE:SECONDS, MODE in {MODES})")
        plan.append((mode, int(sec)))
    return plan


def phase_at(plan, t):
    """(index, mode) of the phase at t seconds after start; the last phase never ends."""
    acc = 0
    for i, (mode, sec) in enumerate(plan):
        acc += sec
        if t < acc:
            return i, mode
    return len(plan) - 1, plan[-1][0]


def interval(mode, n):
    """Seconds before round n (n counts rounds in the current phase from 1)."""
    if mode == "slowmix":
        return 5.5 if n % 5 == 0 else 3.0
    return 3.0


def log(msg):
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {msg}", flush=True)


class Node:
    def __init__(self, port, plan, start_index):
        self.plan, self.li = plan, start_index
        self.clients, self.lock = [], threading.Lock()
        self.srv = socket.create_server(("127.0.0.1", port))
        self.requests = 0

    @staticmethod
    def frame(conn, text):
        b = text.encode()
        n = len(b)
        hdr = bytes([0x81]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack("!H", n))
        conn.sendall(hdr + b)

    def handshake(self, conn):
        f = conn.makefile("rb")
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            c = f.read(1)
            if not c or len(head) > 8192:
                raise ConnectionError("bad handshake")
            head += c
        key = next(
            ln.split(":", 1)[1].strip()
            for ln in head.decode("latin-1").split("\r\n")
            if ln.lower().startswith("sec-websocket-key")
        )
        acc = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
        conn.sendall(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {acc}\r\n\r\n".encode()
        )
        _b0, b1 = f.read(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", f.read(2))[0]
        mask = f.read(4)
        req = json.loads(bytes(x ^ mask[i % 4] for i, x in enumerate(f.read(n))))
        self.requests += 1
        with self.lock:
            li = self.li
        self.frame(
            conn,
            json.dumps({"id": req.get("id"), "status": "success", "type": "response", "result": {"ledger_index": li}}),
        )
        return f

    def accept_loop(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            try:
                conn.settimeout(10)
                f = self.handshake(conn)
                conn.settimeout(None)
                with self.lock:
                    self.clients.append((conn, f))
                log(f"subscribe #{self.requests} ({len(self.clients)} connection(s))")
            except (OSError, ValueError, StopIteration, ConnectionError):
                conn.close()

    def broadcast(self, li):
        msg = json.dumps({"type": "ledgerClosed", "ledger_index": li, "ledger_hash": f"{li:064X}", "ledger_time": li})
        with self.lock:
            keep = []
            for conn, f in self.clients:
                try:
                    self.frame(conn, msg)
                    keep.append((conn, f))
                except OSError:
                    conn.close()
            self.clients = keep

    def run(self):
        threading.Thread(target=self.accept_loop, daemon=True).start()
        start = time.monotonic()
        cur, n, nxt = None, 0, start
        while True:
            now = time.monotonic()
            i, mode = phase_at(self.plan, now - start)
            if i != cur:
                cur, n = i, 0
                log(f"phase {i + 1}/{len(self.plan)} {mode} for {self.plan[i][1]} s (last phase: until stopped)")
                nxt = now if mode != "silent" else nxt
            if mode == "silent":
                time.sleep(0.2)
                continue
            if now >= nxt:
                with self.lock:
                    self.li += 1
                    li = self.li
                self.broadcast(li)
                n += 1
                nxt += interval(mode, n + 1)
                if nxt < now:  # never burst to catch up
                    nxt = now + interval(mode, n + 1)
            time.sleep(min(0.05, max(0.0, nxt - time.monotonic())))


class TextHandler(http.server.BaseHTTPRequestHandler):
    directory = "."

    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        body = b""
        for p in sorted(glob.glob(os.path.join(self.directory, "*.prom"))):
            with open(p, "rb") as fh:
                body += fh.read()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_a):
        pass


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    n = sub.add_parser("node")
    n.add_argument("--port", type=int, required=True)
    n.add_argument("--plan", required=True)
    n.add_argument("--start-index", type=int, default=9000000)
    s = sub.add_parser("serve")
    s.add_argument("--dir", required=True)
    s.add_argument("--port", type=int, required=True)
    a = p.parse_args(argv)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    if a.cmd == "node":
        try:
            plan = parse_plan(a.plan)
        except ValueError as e:
            p.error(str(e))
        log(f"node 127.0.0.1:{a.port} plan {a.plan}")
        Node(a.port, plan, a.start_index).run()
    else:
        TextHandler.directory = a.dir
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", a.port), TextHandler)
        log(f"serving {a.dir}/*.prom on 127.0.0.1:{a.port}/metrics")
        srv.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
