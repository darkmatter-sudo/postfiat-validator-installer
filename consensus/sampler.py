#!/usr/bin/env python3
"""Consensus participation baseline sampler (stdlib only, read-only).

Polls `server_info` on a node's JSON-RPC and writes one JSON object per sample to a JSONL file:
  {"ts": "2027-01-01T12:00:00Z", "host": LABEL, "ok": true, "state": "full", "seq": N,
   "proposers": N|null, "quorum": N|null, "converge_s": F|null}
Fields that are absent, null, non-numeric or out of range are written as null (never guessed).
The only RPC method sent is `server_info`.

  sample    --url URL --host LABEL --out FILE [--interval S] [--duration S]
  summarize FILE [FILE ...] [--json]      min/p50/p90/p99/max per host, over distinct validated ledgers
"""

import argparse
import calendar
import json
import math
import sys
import time
import urllib.request

QUORUM_UNSET = 4294967295  # postfiatd reports UINT32 max while the UNL is not loaded yet
FIELDS = ("proposers", "quorum", "converge_s")


def num(v, lo=0, hi=None, integer=True):
    """Return v as int/float when it is a finite number in [lo, hi], else None (bool is not a number)."""
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    if not math.isfinite(v) or v < lo or (hi is not None and v > hi):
        return None
    if integer:
        return int(v) if float(v).is_integer() else None
    return float(v)


def parse(info):
    lc = info.get("last_close") if isinstance(info.get("last_close"), dict) else {}
    vl = info.get("validated_ledger") if isinstance(info.get("validated_ledger"), dict) else {}
    return {
        "state": info.get("server_state") if isinstance(info.get("server_state"), str) else None,
        "seq": num(vl.get("seq")),
        "proposers": num(lc.get("proposers")),
        "quorum": num(info.get("validation_quorum"), hi=QUORUM_UNSET - 1),
        "converge_s": num(lc.get("converge_time_s"), integer=False),
    }


def fetch(url, timeout=5):
    body = json.dumps({"method": "server_info", "params": [{}]}).encode()
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)["result"]["info"]


def sample(a):
    end = time.time() + a.duration
    n = 0
    with open(a.out, "a") as f:
        while time.time() < end:
            t0 = time.time()
            rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t0)), "host": a.host}
            try:
                rec.update(ok=True, **parse(fetch(a.url)))
            except (OSError, ValueError, KeyError, TypeError) as e:  # keep sampling; record the failure class only
                rec.update(ok=False, err=type(e).__name__)
            f.write(json.dumps(rec, sort_keys=True) + "\n")
            f.flush()
            n += 1
            time.sleep(max(0.0, a.interval - (time.time() - t0)))
    print(f"samples={n} out={a.out}")
    return 0


def pct(sorted_vals, p):
    """Nearest-rank percentile (p in 0..100) of a non-empty sorted list."""
    k = max(1, math.ceil(p / 100.0 * len(sorted_vals)))
    return sorted_vals[k - 1]


def summarize(paths):
    hosts = {}
    for p in paths:
        with open(p) as f:
            for line in f:
                r = json.loads(line)
                h = hosts.setdefault(
                    r["host"], {"samples": 0, "failed": 0, "first": r["ts"], "last": r["ts"], "ledgers": {}}
                )
                h["samples"] += 1
                h["first"], h["last"] = min(h["first"], r["ts"]), max(h["last"], r["ts"])
                if not r.get("ok"):
                    h["failed"] += 1
                    continue
                if r.get("seq") is not None:
                    h["ledgers"].setdefault(r["seq"], r)  # first sample seen for each validated ledger
    out = {}
    for name, h in sorted(hosts.items()):
        t0 = calendar.timegm(time.strptime(h["first"], "%Y-%m-%dT%H:%M:%SZ"))
        t1 = calendar.timegm(time.strptime(h["last"], "%Y-%m-%dT%H:%M:%SZ"))
        s = {
            "samples": h["samples"],
            "failed": h["failed"],
            "first": h["first"],
            "last": h["last"],
            "hours": round((t1 - t0) / 3600.0, 3),
            "distinct_ledgers": len(h["ledgers"]),
        }
        for k in FIELDS:
            vals = sorted(r[k] for r in h["ledgers"].values() if r.get(k) is not None)
            s[k] = (
                {
                    "n": len(vals),
                    "min": vals[0],
                    "p50": pct(vals, 50),
                    "p90": pct(vals, 90),
                    "p99": pct(vals, 99),
                    "max": vals[-1],
                }
                if vals
                else {"n": 0}
            )
        out[name] = s
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("sample")
    s.add_argument("--url", required=True)
    s.add_argument("--host", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--interval", type=float, default=10.0)
    s.add_argument("--duration", type=float, default=7200.0)
    m = sub.add_parser("summarize")
    m.add_argument("files", nargs="+")
    m.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    if a.cmd == "sample":
        return sample(a)
    res = summarize(a.files)
    if a.json:
        print(json.dumps(res, indent=2, sort_keys=True))
        return 0
    for name, s in res.items():
        print(
            f"host={name} samples={s['samples']} failed={s['failed']} first={s['first']} last={s['last']}"
            f" hours={s['hours']:.3f} distinct_ledgers={s['distinct_ledgers']}"
        )
        for k in FIELDS:
            v = s[k]
            if v["n"]:
                print(
                    f"  {k:<10} n={v['n']} min={v['min']} p50={v['p50']} p90={v['p90']} p99={v['p99']} max={v['max']}"
                )
            else:
                print(f"  {k:<10} n=0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
