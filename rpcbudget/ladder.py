#!/usr/bin/env python3
"""rpcbudget ladder client: one step = one method at one fixed rate for N seconds.

Runs inside a throwaway container on the node's Docker network, so its requests come
from their own address and are charged to their own resource-manager entry: the step
never pushes the shared host-caller entry (the docker-proxy address) towards the
thresholds. Stdlib only.

Each request is logged as one JSON line (t, latency_ms, warning, error, http status).
The step stops early at the first slowDown error, at any connection failure, or when
the state file written by the host-side watcher (ladder-run.sh) says the node is not
`full`. Exit codes: 0 step completed, 3 aborted (slowDown/disconnect/not full),
2 usage error.

usage: ladder.py URL METHOD RATE SECONDS STATEFILE PARAMS_JSON
"""

from __future__ import annotations

import json
import sys
import time
import urllib.error
import urllib.request


def state_ok(path: str) -> tuple[bool, str]:
    try:
        with open(path) as fh:
            st = json.load(fh)
    except (OSError, ValueError):
        return False, "state file unreadable"
    if st.get("server_state") != "full":
        return False, f"server_state={st.get('server_state')}"
    if time.time() - float(st.get("epoch", 0)) > 15:
        return False, "state file stale (>15 s)"
    return True, ""


def one(url: str, body: bytes) -> dict:
    t = time.time()
    rec = {"t": round(t, 6)}
    try:
        with urllib.request.urlopen(urllib.request.Request(
                url, body, {"Content-Type": "application/json"}), timeout=10) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (OSError, urllib.error.URLError) as e:
        rec.update(latency_ms=round((time.time() - t) * 1000, 3), error="disconnect",
                   detail=type(e).__name__, status=None, warning=None)
        return rec
    rec["latency_ms"] = round((time.time() - t) * 1000, 3)
    rec["status"] = status
    try:
        j = json.loads(raw)
    except ValueError:
        rec.update(error="unparsable", warning=None)
        return rec
    res = j.get("result") if isinstance(j.get("result"), dict) else {}
    rec["warning"] = j.get("warning") or res.get("warning")
    rec["error"] = res.get("error") or j.get("error")
    return rec


def main(argv: list[str]) -> int:
    if len(argv) != 7:
        print(__doc__, file=sys.stderr)
        return 2
    url, method, rate, secs, statefile, params = argv[1], argv[2], float(argv[3]), float(argv[4]), argv[5], argv[6]
    if rate <= 0 or secs <= 0:
        print("RATE and SECONDS must be > 0", file=sys.stderr)
        return 2
    body = json.dumps({"method": method, "params": [json.loads(params)]}).encode()
    ok, why = state_ok(statefile)
    if not ok:
        print(json.dumps({"event": "abort", "reason": why, "sent": 0}))
        return 3
    start = time.time()
    sent, i, last_check = 0, 0, 0.0
    while True:
        due = start + i / rate
        if due - start >= secs:
            break
        now = time.time()
        if due > now:
            time.sleep(due - now)
        if time.time() - last_check >= 1:
            last_check = time.time()
            ok, why = state_ok(statefile)
            if not ok:
                print(json.dumps({"event": "abort", "reason": why, "sent": sent}))
                return 3
        rec = one(url, body)
        sent += 1
        i += 1
        print(json.dumps(rec, sort_keys=True), flush=True)
        if rec.get("error") in ("slowDown", "disconnect"):
            print(json.dumps({"event": "abort", "reason": rec["error"], "sent": sent}))
            return 3
    print(json.dumps({"event": "done", "sent": sent, "elapsed_s": round(time.time() - start, 3)}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
