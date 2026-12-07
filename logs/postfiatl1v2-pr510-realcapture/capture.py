#!/usr/bin/env python3
"""Capture read_only_public RPC answers from a postfiat-node rpc-serve endpoint.

Writes a postfiat.rpc-upgrade-capture.v1 file for PR #510's scripts/rpc-upgrade-audit.
Stdlib only. One TCP connection per probe (newline-delimited JSON, the wire shape of
python/postfiat_rpc/client.py _send). The request id is the probe name.

Usage: capture.py --endpoint HOST:PORT --inventory rpc-method-inventory.json
                  --probes probes.json --release LABEL --out capture.json
probes.json: {"<method>": {"<probe-id>": {<params>}}, ...}; every read_only_public
method in the inventory must have at least one probe (refuses otherwise).
"""
import argparse
import json
import socket
import sys

RPC_VERSION = "postfiat-local-rpc-v1"
SCHEMA = "postfiat.rpc-upgrade-capture.v1"
CAP = 8 * 1024 * 1024


def call(host, port, method, probe_id, params, timeout):
    wire = json.dumps({"version": RPC_VERSION, "id": probe_id, "method": method,
                       "params": params}, separators=(",", ":")).encode() + b"\n"
    with socket.create_connection((host, port), timeout=timeout) as s:
        s.settimeout(timeout)
        s.sendall(wire)
        s.shutdown(socket.SHUT_WR)
        buf = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > CAP:
                raise RuntimeError(f"{method}/{probe_id}: reply over {CAP} bytes")
    line = buf.split(b"\n", 1)[0]
    return json.loads(line.decode("utf-8"))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--endpoint", required=True)
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--probes", required=True)
    ap.add_argument("--release", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--timeout", type=float, default=60.0)
    a = ap.parse_args()
    host, port = a.endpoint.rsplit(":", 1)
    with open(a.inventory, encoding="utf-8") as f:
        inv = json.load(f)
    allowed = sorted(r["method"] for r in inv["methods"] if r["posture"] == "read_only_public")
    with open(a.probes, encoding="utf-8") as f:
        probes = json.load(f)
    missing = [m for m in allowed if not probes.get(m)]
    extra = sorted(set(probes) - set(allowed))
    if missing or extra:
        print(f"capture: probes file does not match the inventory: missing={missing} not-read-only={extra}",
              file=sys.stderr)
        return 2
    methods, ok, err = {}, 0, 0
    for method in allowed:
        methods[method] = {}
        for probe_id, params in sorted(probes[method].items()):
            for attempt in (1, 2):
                try:
                    r = call(host, int(port), method, probe_id, params, a.timeout)
                    break
                except (TimeoutError, ConnectionError) as e:
                    # no answer at all: re-send once (read-only probe), say so
                    print(f"RETRY {method}/{probe_id} attempt={attempt} {type(e).__name__}", flush=True)
                    if attempt == 2:
                        raise
            methods[method][probe_id] = {"params": params, "response": r}
            if r.get("ok") is True:
                ok += 1
            else:
                err += 1
            code = "-" if r.get("ok") else (r.get("error") or {}).get("code", "?")
            print(f"PROBE {method}/{probe_id} ok={str(r.get('ok')).lower()} code={code}", flush=True)
    doc = {"schema": SCHEMA, "release": a.release, "methods": methods}
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
        f.write("\n")
    print(f"capture: release={a.release} methods={len(methods)} probes={ok + err} ok={ok} error={err} -> {a.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
