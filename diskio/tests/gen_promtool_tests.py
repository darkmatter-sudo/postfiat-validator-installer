#!/usr/bin/env python3
"""Generate ../../alerts/diskio.tests.yml (promtool unit tests for alerts/diskio.rules.yml).

Input series are built from per-minute increments (ops, seconds of request time) so each case states the load it
models: 300 writes/min at 6 ms is a healthy nodestore (5 writes/s), at 200 ms a slow one. Evaluation times and
expected labels are written by hand below; exp_annotations are rendered from the rules file ({{ $labels.x }},
{{ $value | humanizePercentage }}, {{ $value | printf "%.3f" }}), so a wording change needs no hand edit.
Timing: a 5 min rate at minute t covers the increments of minutes t-3..t (samples t-4..t); a load change at minute
c+1 therefore crosses a 0.1 s average at the 2nd slow increment, and every alert with a for: hold gets a quiet
check one minute before the hold ends.
Usage: python3 diskio/tests/gen_promtool_tests.py > alerts/diskio.tests.yml
       (cd alerts && promtool test rules diskio.tests.yml)
"""

import os
import re
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
RULES = os.path.join(HERE, "..", "..", "alerts", "diskio.rules.yml")
J = 'job="postfiat", instance="node:9877"'
N = 120  # minutes of input per case


def rules():
    with open(RULES) as fh:
        doc = yaml.safe_load(fh)
    out = {}
    for g in doc["groups"]:
        for r in g["rules"]:
            out.setdefault(r["alert"], []).append(r)
    return out


def render(text, labels, value):
    def one(m):
        expr = m.group(1).strip()
        if expr.startswith("$labels."):
            return labels[expr[len("$labels.") :]]
        if expr == "$value | humanizePercentage":
            return f"{value * 100:.4g}%"
        if expr == '$value | printf "%.3f"':
            return f"{value:.3f}"
        raise ValueError(f"unhandled template {expr!r}")

    return re.sub(r"\{\{(.*?)\}\}", one, text)


def alert(name, labels, value=None):
    """One expected alert of rule NAME. Every alert name has exactly one rule, so rule liveness and ignore-rule
    (pft-rulecheck) address each route on its own."""
    named = rules()[name]
    assert len(named) == 1, f"{name}: {len(named)} rules share the name"
    r = named[0]
    lab = dict(labels, **r["labels"])
    ann = {k: render(v, labels, value) for k, v in r["annotations"].items()}
    return {"exp_labels": lab, "exp_annotations": ann}


def counter(segments, start=0):
    """segments: [(minutes, increment per minute) | ("reset", value)] -> promtool values with absolute starts.
    The first point is START at minute 0; each (n, inc) adds n points, each INC above the one before."""
    parts, cur = [str(start)], start
    for seg in segments:
        if seg[0] == "reset":
            cur = seg[1]
            parts.append(str(cur))
            continue
        n, inc = seg
        parts.append(f"{cur + inc}+{inc}x{n - 1}")
        cur += n * inc
    return " ".join(parts)


def s(metric, labels, values):
    return {"series": f"{metric}{{{J}, {labels}}}", "values": values}


def lab(host, device, role, kind="disk", majmin="8:0"):
    return f'host="{host}", device="{device}", majmin="{majmin}", kind="{kind}", role="{role}"'


def disk(labels, writes, w_time, reads=None, r_time=None, io_time=None, weighted=None, start=10**6):
    """One device's counters. Each argument is a segment list for counter(); reads/io default to a quiet disk."""
    reads = reads or [(N, 6)]
    r_time = r_time or [(N, 0.012)]
    io_time = io_time or [(N, 8.0)]
    weighted = weighted or [(N, 2.0)]
    return [
        s("pft_diskio_writes_completed_total", labels, counter(writes, start)),
        s("pft_diskio_write_time_seconds_total", labels, counter(w_time, start)),
        s("pft_diskio_reads_completed_total", labels, counter(reads, start)),
        s("pft_diskio_read_time_seconds_total", labels, counter(r_time, start)),
        s("pft_diskio_io_time_seconds_total", labels, counter(io_time, start)),
        s("pft_diskio_io_weighted_time_seconds_total", labels, counter(weighted, start)),
    ]


def collector(host, n=N):
    return [
        s("pft_diskio_up", f'host="{host}"', f"1x{n}"),
        s("pft_diskio_collect_timestamp_seconds", f'host="{host}"', f"0+60x{n}"),
    ]


def healthy(host, device="sda", role="nodestore", kind="disk", majmin="8:0"):
    # 300 writes/min at 6 ms, 6 reads/min at 2 ms, 13 % busy, queue 0.03
    return disk(lab(host, device, role, kind, majmin), [(N, 300)], [(N, 1.8)])


def slow_writes(c, w=300, lat=0.2):
    """healthy until minute c, then W writes/min at LAT seconds each."""
    return [(c, 300), (N - c, w)], [(c, 1.8), (N - c, round(w * lat, 6))]


def none(t, *names):
    return [{"eval_time": t, "alertname": n, "exp_alerts": []} for n in names]


def at(t, name, *alerts):
    return [{"eval_time": t, "alertname": name, "exp_alerts": list(alerts)}]


ALL = (
    "PFTDiskWriteLatencyHigh",
    "PFTDiskWriteLatencyHighOther",
    "PFTDiskReadLatencyHigh",
    "PFTDiskSaturated",
    "PFTDiskioStale",
)
V, S = "validator", "sentry"
NS_V = {"host": V, "device": "sda", "role": "nodestore"}
NS_S = {"host": S, "device": "sda", "role": "nodestore"}
DM_S = {"host": S, "device": "dm-0", "role": "other"}

TESTS = [
    {
        "name": "two healthy hosts (disk, partition, idle dm) for 2h fire nothing",
        "series": collector(V)
        + collector(S)
        + healthy(V)
        + healthy(V, "sda1", kind="partition", majmin="8:1")
        + healthy(S)
        + disk(lab(S, "dm-0", "other", majmin="253:0"), [(N, 0)], [(N, 0)], [(N, 0)], [(N, 0)], [(N, 0)], [(N, 0)]),
        "checks": [c for t in ("10m", "60m", "119m") for c in none(t, *ALL)],
    },
    {
        "name": "nodestore write latency 200 ms from minute 11 pages from 17m (pending 12m), resolves after recovery",
        # slow increments at minutes 11..60, healthy again from 61; at 12m the window holds 2 healthy + 2 slow
        # increments: (2*1.8 + 2*60) / 1200 = 0.103 > 0.1 -> active 12m, firing 17m; at 62m 2 slow + 2 healthy
        # (0.103, still firing), at 63m 1 slow + 3 healthy = 0.0545 -> resolved
        "series": collector(V)
        + disk(lab(V, "sda", "nodestore"), [(10, 300), (50, 300), (60, 300)], [(10, 1.8), (50, 60), (60, 1.8)]),
        "checks": none("11m", "PFTDiskWriteLatencyHigh")
        + none("16m", "PFTDiskWriteLatencyHigh")
        + at("17m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2))
        + at("60m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2))
        + at("62m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, (2 * 1.8 + 2 * 60) / 1200))
        + none("63m", *ALL),
    },
    {
        "name": "min-ops guard: 1 s writes at 20/min (0.33/s) never alert, at 36/min (0.6/s) they do",
        "series": collector(S)
        + disk(lab(S, "sda", "nodestore"), *slow_writes(10, w=20, lat=1.0))
        + disk(lab(S, "sdb", "nodestore", majmin="8:16"), *slow_writes(10, w=36, lat=1.0)),
        "checks": at(
            "20m",
            "PFTDiskWriteLatencyHigh",
            alert("PFTDiskWriteLatencyHigh", {"host": S, "device": "sdb", "role": "nodestore"}, 1.0),
        )
        + at(
            "119m",
            "PFTDiskWriteLatencyHigh",
            alert("PFTDiskWriteLatencyHigh", {"host": S, "device": "sdb", "role": "nodestore"}, 1.0),
        ),
    },
    {
        "name": "threshold edge: 99 ms average never alerts, 101 ms does",
        "series": collector(V)
        + disk(lab(V, "sda", "nodestore"), *slow_writes(10, lat=0.099))
        + disk(lab(V, "sdb", "nodestore", majmin="8:16"), *slow_writes(10, lat=0.101)),
        "checks": at(
            "60m",
            "PFTDiskWriteLatencyHigh",
            alert("PFTDiskWriteLatencyHigh", {"host": V, "device": "sdb", "role": "nodestore"}, 0.101),
        ),
    },
    {
        "name": "write latency on a non-nodestore disk (drill dm-0) is digest-only PFTDiskWriteLatencyHighOther",
        "series": collector(S) + healthy(S) + disk(lab(S, "dm-0", "other", majmin="253:0"), *slow_writes(10)),
        "checks": none("16m", "PFTDiskWriteLatencyHighOther")
        + at("17m", "PFTDiskWriteLatencyHighOther", alert("PFTDiskWriteLatencyHighOther", DM_S, 0.2))
        + none("17m", "PFTDiskWriteLatencyHigh", "PFTDiskReadLatencyHigh", "PFTDiskSaturated"),
    },
    {
        "name": "both disk roles slow at once: the nodestore disk pages, the other disk is digest, each under its own name",
        # sda nodestore and sdb other at 200 ms from minute 11 (active 12m, firing 17m); sdc other at 1 s but only
        # 20 writes/min (0.33/s) stays under the digest rule's min-ops guard
        "series": collector(V)
        + disk(lab(V, "sda", "nodestore"), *slow_writes(10))
        + disk(lab(V, "sdb", "other", majmin="8:16"), *slow_writes(10))
        + disk(lab(V, "sdc", "other", majmin="8:32"), *slow_writes(10, w=20, lat=1.0)),
        "checks": none("16m", "PFTDiskWriteLatencyHigh", "PFTDiskWriteLatencyHighOther")
        + at("17m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2))
        + at(
            "17m",
            "PFTDiskWriteLatencyHighOther",
            alert("PFTDiskWriteLatencyHighOther", {"host": V, "device": "sdb", "role": "other"}, 0.2),
        )
        + at("119m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2))
        + at(
            "119m",
            "PFTDiskWriteLatencyHighOther",
            alert("PFTDiskWriteLatencyHighOther", {"host": V, "device": "sdb", "role": "other"}, 0.2),
        ),
    },
    {
        "name": "a slow partition alone never alerts (only kind=disk series do)",
        "series": collector(V)
        + healthy(V)
        + disk(lab(V, "sda1", "nodestore", kind="partition", majmin="8:1"), *slow_writes(10)),
        "checks": [c for t in ("30m", "119m") for c in none(t, *ALL)],
    },
    {
        "name": "nodestore read latency 150 ms at 60 reads/min is digest-only after 10 min",
        "series": collector(V)
        + disk(
            lab(V, "sda", "nodestore"),
            [(N, 300)],
            [(N, 1.8)],
            reads=[(20, 60), (N - 20, 60)],
            r_time=[(20, 0.12), (N - 20, 9.0)],
        ),
        # window at 22m: increments 19,20 at 2 ms (0.12 s/60) and 21,22 at 150 ms: (0.24 + 18) / 240 = 0.076;
        # at 23m: (0.12 + 27) / 240 = 0.113 -> active 23m, firing 33m
        "checks": none("32m", "PFTDiskReadLatencyHigh")
        + at("33m", "PFTDiskReadLatencyHigh", alert("PFTDiskReadLatencyHigh", NS_V, 0.15))
        + none("33m", "PFTDiskWriteLatencyHigh", "PFTDiskSaturated"),
    },
    {
        "name": "saturation (95 % busy, queue 2) is digest-only after 15 min; 95 % busy with queue 0.5 is not",
        "series": collector(S)
        + disk(
            lab(S, "sda", "nodestore"),
            [(N, 300)],
            [(N, 1.8)],
            io_time=[(10, 8), (N - 10, 57)],
            weighted=[(10, 2), (N - 10, 120)],
        )
        + disk(
            lab(S, "sdb", "other", majmin="8:16"),
            [(N, 300)],
            [(N, 1.8)],
            io_time=[(10, 8), (N - 10, 57)],
            weighted=[(10, 2), (N - 10, 30)],
        )
        + disk(
            lab(S, "sdc", "other", majmin="8:32"),
            [(N, 0)],
            [(N, 0)],
            reads=[(N, 0)],
            r_time=[(N, 0)],
            io_time=[(10, 8), (N - 10, 57)],
            weighted=[(10, 2), (N - 10, 120)],
        ),
        # sdc: busy and queued but no completed ops (hung requests): the ops guard keeps it out; the latency alerts
        # cannot see it either - PFTNodeNotFull / the stall alerts cover a hung disk
        # window at 12m: (2*8 + 2*57)/240 = 0.54, at 13m (8 + 3*57)/240 = 0.746, at 14m 0.95 -> active 14m, firing 29m
        "checks": none("28m", "PFTDiskSaturated")
        + at("29m", "PFTDiskSaturated", alert("PFTDiskSaturated", NS_S, 0.95))
        + at("119m", "PFTDiskSaturated", alert("PFTDiskSaturated", NS_S, 0.95)),
    },
    {
        "name": "counter reset (reboot: every counter back to 0) on a healthy disk fires nothing",
        "series": collector(V)
        + disk(
            lab(V, "sda", "nodestore"),
            [(40, 300), ("reset", 0), (79, 300)],
            [(40, 1.8), ("reset", 0), (79, 1.8)],
            reads=[(40, 6), ("reset", 0), (79, 6)],
            r_time=[(40, 0.012), ("reset", 0), (79, 0.012)],
            io_time=[(40, 8), ("reset", 0), (79, 8)],
            weighted=[(40, 2), ("reset", 0), (79, 2)],
        ),
        "checks": [c for t in ("41m", "42m", "45m", "50m", "119m") for c in none(t, *ALL)],
    },
    {
        "name": "counter reset during a slow period keeps alerting (rate() adds the post-reset value)",
        "series": collector(V)
        + disk(
            lab(V, "sda", "nodestore"),
            [(10, 300), (30, 300), ("reset", 0), (79, 300)],
            [(10, 1.8), (30, 60), ("reset", 0), (79, 60)],
        ),
        "checks": at("40m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2))
        + at("45m", "PFTDiskWriteLatencyHigh", alert("PFTDiskWriteLatencyHigh", NS_V, 0.2)),
    },
    {
        "name": "renamed disk (sda -> sdb after a re-enumeration, new absolute counters) fires nothing",
        "series": collector(V)
        + [
            dict(x, values=x["values"] + " " + " ".join(["_"] * 60))
            for x in disk(lab(V, "sda", "nodestore"), [(59, 300)], [(59, 1.8)])
        ]
        + [
            dict(x, values=" ".join(["_"] * 60) + " " + x["values"])
            for x in disk(lab(V, "sdb", "nodestore", majmin="8:16"), [(59, 300)], [(59, 1.8)], start=7 * 10**9)
        ],
        "checks": [c for t in ("59m", "60m", "61m", "62m", "65m", "119m") for c in none(t, *ALL)],
    },
    {
        "name": "11-field kernel (no discard/flush counters): the alerts use only the base counters and still fire",
        "series": collector(S) + disk(lab(S, "vda", "nodestore", majmin="252:0"), *slow_writes(10)),
        "checks": none("16m", "PFTDiskWriteLatencyHigh")
        + at(
            "17m",
            "PFTDiskWriteLatencyHigh",
            alert("PFTDiskWriteLatencyHigh", {"host": S, "device": "vda", "role": "nodestore"}, 0.2),
        ),
    },
    {
        "name": "a report older than 5 min for 10 min is stale (digest)",
        "series": [
            s("pft_diskio_up", f'host="{S}"', "1x60"),
            s("pft_diskio_collect_timestamp_seconds", f'host="{S}"', "0+60x10 600x50"),
        ],
        # last fresh report at 10m (600): older than 300 s from 16m (time() 960 > 900) -> active 16m, firing 26m
        "checks": none("25m", "PFTDiskioStale") + at("26m", "PFTDiskioStale", alert("PFTDiskioStale", {"host": S})),
    },
    {
        "name": "up 0 (an input unreadable) for 10 min is stale (digest) even with fresh reports",
        "series": [
            s("pft_diskio_up", f'host="{V}"', "1x10 0x30 1x20"),
            s("pft_diskio_collect_timestamp_seconds", f'host="{V}"', "0+60x60"),
        ],
        "checks": none("20m", "PFTDiskioStale")
        + at("21m", "PFTDiskioStale", alert("PFTDiskioStale", {"host": V}))
        + none("42m", "PFTDiskioStale"),
    },
]


def main():
    out = {
        "rule_files": ["diskio.rules.yml"],
        "evaluation_interval": "1m",
        "tests": [
            {"name": t["name"], "interval": "1m", "input_series": t["series"], "alert_rule_test": t["checks"]}
            for t in TESTS
        ],
    }
    sys.stdout.write(
        "# promtool unit tests for diskio.rules.yml, generated by ../diskio/tests/gen_promtool_tests.py (do not\n"
        "# edit by hand). Run: promtool test rules diskio.tests.yml\n"
    )
    yaml.safe_dump(out, sys.stdout, sort_keys=False, width=200, allow_unicode=True)


if __name__ == "__main__":
    main()
