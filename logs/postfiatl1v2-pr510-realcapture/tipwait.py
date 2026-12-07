#!/usr/bin/env python3
"""Poll `ledger {"limit": 1}` on an rpc-serve endpoint until the tip block does (tc)
or does not (plain) carry a view-change timeout_certificate. Prints one TIP line per
poll; exit 0 when the wanted kind is the tip, 1 on timeout.
Usage: tipwait.py HOST:PORT tc|plain [TIMEOUT_SECONDS]"""
import json
import socket
import sys
import time

host, port = sys.argv[1].rsplit(":", 1)
want = sys.argv[2]
deadline = time.time() + float(sys.argv[3] if len(sys.argv) > 3 else 300)
n = 0
while time.time() < deadline:
    n += 1
    req = {"version": "postfiat-local-rpc-v1", "id": f"tipwait-{n}", "method": "ledger", "params": {"limit": 1}}
    try:
        with socket.create_connection((host, int(port)), timeout=60) as s:
            s.sendall(json.dumps(req).encode() + b"\n")
            s.shutdown(socket.SHUT_WR)
            buf = b""
            while chunk := s.recv(65536):
                buf += chunk
        blk = json.loads(buf.split(b"\n", 1)[0])["result"]["blocks"][-1]
        commit = blk["header"]["consensus_v2_commit"]
        kind = "tc" if "timeout_certificate" in commit else "plain"
        view = commit.get("proposal", {}).get("round", {}).get("view")
        print(f"TIP height={blk['header']['height']} view={view} kind={kind}", flush=True)
        if kind == want:
            sys.exit(0)
    except (OSError, ValueError, KeyError, IndexError) as e:
        print(f"TIP poll {n} failed: {type(e).__name__}", flush=True)
    time.sleep(2)
print(f"TIP no {want} tip before the deadline", flush=True)
sys.exit(1)
