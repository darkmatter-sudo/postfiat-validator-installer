#!/usr/bin/env python3
"""Cut the test fixtures out of a saved pft-memtrend query_range export (KEY-START.json files).

Redaction: the only labels kept are __name__, container, item, alertname and alertstate; job/instance are replaced
by job="postfiat", instance="node:9877". Values and timestamps are unchanged (real samples).
  restart-1124/  anon + uptime (300 s step) and memory.max, both containers, 2026-11-23T12:00Z..11-25T18:00Z
                 (validator restarts 11-24 10:00..16:10Z, sentry 08:25..16:07Z)
  oldrule-1120/  validator anon, current, max, up, uptime (60 s) + ALERTS, 2026-11-20T06:00Z..20:00Z
                 (PFTMemoryGrowthToLimit fired 09:44Z and 18:44Z on memory.current)
With DATA_DIR, also writes the whole export (anon, current, max, up, uptime, alerts; both containers, 60 s) as one
gzip file per key (KEY-START.json.gz, gzip mtime 0 so reruns are byte-identical) for the offline backtest.
Usage: make_fixtures.py EXPORT_DIR OUT_DIR [DATA_DIR]
"""

import glob
import gzip
import json
import os
import sys

KEEP = ("__name__", "container", "item", "alertname", "alertstate")


def cut(src, out, keys, a, b, containers, step, gz=False):
    os.makedirs(out, exist_ok=True)
    for k in keys:
        res = {}
        for f in sorted(glob.glob(os.path.join(src, f"{k}-*.json"))):
            with open(f) as fh:
                doc = json.load(fh)
            for s in doc["data"]["result"]:
                m = s["metric"]
                if m.get("container") not in containers:
                    continue
                lab = {x: m[x] for x in KEEP if x in m}
                lab.update(job="postfiat", instance="node:9877")
                key = json.dumps(lab, sort_keys=True)
                vals = res.setdefault(key, {})
                for t, v in s["values"]:
                    t = int(float(t))
                    if a <= t <= b and t % step == 0:
                        vals[t] = v
        doc = {
            "status": "success",
            "data": {
                "resultType": "matrix",
                "result": [
                    {"metric": json.loads(key), "values": [[t, v[t]] for t in sorted(v)]}
                    for key, v in sorted(res.items())
                    if v
                ],
            },
        }
        text = json.dumps(doc, separators=(",", ":")) + "\n"
        if gz:
            with open(os.path.join(out, f"{k}-{a}.json.gz"), "wb") as fh:
                fh.write(gzip.compress(text.encode(), mtime=0))
        else:
            with open(os.path.join(out, f"{k}-{a}.json"), "w") as fh:
                fh.write(text)


def main():
    src, out = sys.argv[1], sys.argv[2]
    both = ("postfiatd", "postfiatd-sentry")
    a, b = 1795435200, 1795629600  # 2026-11-23T12:00Z .. 2026-11-25T18:00Z
    cut(src, os.path.join(out, "restart-1124"), ("anon", "uptime", "max"), a, b, both, 300)
    a, b = 1795154400, 1795204800  # 2026-11-20T06:00Z .. 2026-11-20T20:00Z
    cut(
        src,
        os.path.join(out, "oldrule-1120"),
        ("anon", "current", "max", "up", "uptime", "alerts"),
        a,
        b,
        ("postfiatd",),
        60,
    )
    if len(sys.argv) > 3:
        a, b = 1794769200, 1796094540  # 2026-11-15T19:00Z .. 2026-12-01T03:09Z (whole export)
        cut(src, sys.argv[3], ("anon", "current", "max", "up", "uptime", "alerts"), a, b, both, 60, gz=True)


if __name__ == "__main__":
    main()
