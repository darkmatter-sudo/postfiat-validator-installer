#!/usr/bin/env python3
"""Generate alerts/roundwatch.tests.yml: per-minute series built from hand-written phases, annotation text taken
from the rules with the labels filled in, so every case asserts the exact labels and annotations.
Run from the repo root: python3 roundwatch/tests/gen_rule_tests.py > alerts/roundwatch.tests.yml

Histogram phases (rounds per minute, cumulative per bucket, 20 rounds = one every 3 s):
  normal: le 3 -> 9, 3.25 -> 18, 3.5 -> 19, >= 4 -> 20. Hand-computed p95: rank 0.95 * 20 = 19 falls exactly on
          the 3.5 bucket (19) -> 3.25 + (19 - 18) / (19 - 18) * 0.25 = 3.5 s  (baseline p95 3.5 s).
  slow:   le 3 -> 2, 3.25 -> 5, 3.5 -> 8, 4 -> 12, 4.5 -> 16, 5 -> 18, >= 6 -> 20. p95: rank 19 lies between the
          5 bucket (18) and the 6 bucket (20) -> 5 + (19 - 18) / (20 - 18) * 1 = 5.5 s > 4.5.
  sparse: the slow shape scaled to 5 rounds per minute (75 per 15 min < the 100-round floor).
"""

import os

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
with open(os.path.join(ROOT, "alerts", "roundwatch.rules.yml"), encoding="utf-8") as f:
    R = {r["alert"]: r for r in yaml.safe_load(f)["groups"][0]["rules"]}
BASE = {"job": "postfiat", "instance": "node:9100"}
C = "postfiatd"
LE = ("1", "2", "2.5", "3", "3.25", "3.5", "4", "4.5", "5", "6", "8", "10", "15", "30", "60", "+Inf")
SHAPES = {
    "normal": (0, 0, 0, 9, 18, 19, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20),
    "slow": (0, 0, 0, 2, 5, 8, 12, 16, 18, 20, 20, 20, 20, 20, 20, 20),
    "sparse": (0, 0, 0, 0, 1, 2, 3, 4, 4, 5, 5, 5, 5, 5, 5, 5),
}
MEAN = {"normal": 3.0, "slow": 4.2, "sparse": 4.2}
N = 121  # samples at 0..120 m


def ann(alert, **lab):
    out = {}
    for k, v in R[alert]["annotations"].items():
        for lk, lv in lab.items():
            v = v.replace("{{ $labels." + lk + " }}", lv)
        out[k] = v
    return out


def S(metric, values, **lab):
    labels = dict(BASE, container=C, **lab)
    vals = " ".join("_" if v is None else (str(int(v)) if float(v).is_integer() else str(v)) for v in values)
    return {"series": metric + "{" + ", ".join(f'{k}="{v}"' for k, v in labels.items()) + "}", "values": vals}


def exp(alert, **lab):
    labels = dict(container=C, **lab)  # every rule aggregates by container: job/instance are dropped
    labels.update({k: v for k, v in R[alert]["labels"].items()})
    return {"exp_labels": labels, "exp_annotations": ann(alert, container=C)}


def phases(spec):
    """spec: [(start_minute, shape)], each until the next start; minute m's shape is added at sample m."""
    out = []
    for m in range(N):
        shape = None
        for start, s in spec:
            if m >= start:
                shape = s
        out.append(shape)
    return out


def histogram(spec, reset_at=None, gap=()):
    """Counter series for one histogram: per-minute shapes accumulated; reset_at = minute where the counters
    restart from zero (state reset); gap = minutes with no sample (collector restart)."""
    per = phases(spec)
    acc = [0] * len(LE)
    s = c = 0.0
    rows = {le: [] for le in LE}
    sums, counts = [], []
    for m, shape in enumerate(per):
        if reset_at is not None and m == reset_at:
            acc = [0] * len(LE)
            s = c = 0.0
        if m > 0:
            acc = [a + b for a, b in zip(acc, SHAPES[shape])]
            s += MEAN[shape] * SHAPES[shape][-1]
            c += SHAPES[shape][-1]
        hole = m in gap
        for i, le in enumerate(LE):
            rows[le].append(None if hole else acc[i])
        sums.append(None if hole else round(s, 3))
        counts.append(None if hole else c)
    out = [S("pft_roundwatch_interval_seconds_bucket", rows[le], le=le) for le in LE]
    out.append(S("pft_roundwatch_interval_seconds_sum", sums))
    out.append(S("pft_roundwatch_interval_seconds_count", counts))
    return out


def gauge(fn, gap=()):
    return [None if m in gap else fn(m) for m in range(N)]


def maint(lo=None, hi=None):
    return S("pft_roundwatch_maintenance", gauge(lambda m: 1 if lo is not None and lo <= m < hi else 0))


def health(up=lambda m: 1, ts=lambda m: 60 * m, since=lambda m: 2, gap=()):
    return [
        S("pft_roundwatch_up", gauge(up, gap)),
        S("pft_roundwatch_write_timestamp_seconds", gauge(ts, gap)),
        S("pft_roundwatch_seconds_since_last_ledger", gauge(since, gap)),
    ]


def case(alert, t, *alerts):
    return {"eval_time": f"{t}m", "alertname": alert, "exp_alerts": list(alerts)}


def every(t, *names):
    return [case(a, t) for a in (names or R)]


class NoAlias(yaml.SafeDumper):  # expected-alert dicts are reused; write them out in full
    def ignore_aliases(self, data):
        return True


SLOW, STALL, DOWN = exp("PFTRoundSlow"), exp("PFTLedgerStreamStall"), exp("PFTRoundwatchDown")
tests = [
    {
        "name": "baseline: 2h of normal 3 s rounds fires nothing",
        "series": histogram([(0, "normal")]) + health() + [maint()],
        "cases": every(30) + every(60) + every(120),
    },
    {
        "name": "RoundSlow fires after slow rounds from 30m (>5 % over 4.5 s for 15m) and resolves after 75m",
        "series": histogram([(0, "normal"), (30, "slow"), (75, "normal")]) + health() + [maint()],
        "cases": [case("PFTRoundSlow", 40), case("PFTRoundSlow", 55, SLOW), case("PFTRoundSlow", 70, SLOW)]
        + every(100)
        + [case("PFTLedgerStreamStall", 55), case("PFTRoundwatchDown", 55)],
    },
    {
        "name": "RoundSlow needs >= 100 rounds in 15m: 5 slow rounds/min never fire",
        "series": histogram([(0, "normal"), (30, "sparse")]) + health() + [maint()],
        "cases": every(60) + every(120),
    },
    {
        "name": "RoundSlow is held during a maintenance window 25-60m and 10m after it, then fires",
        "series": histogram([(0, "normal"), (30, "slow")]) + health() + [maint(25, 60)],
        "cases": [case("PFTRoundSlow", 55), case("PFTRoundSlow", 68), case("PFTRoundSlow", 90, SLOW)],
    },
    {
        "name": "collector restart: 1-minute sample hole + counters reset to zero fire nothing",
        "series": histogram([(0, "normal")], reset_at=61, gap=(60,))
        + health(up=lambda m: 0 if m == 61 else 1, since=lambda m: 1 if m == 61 else 2, gap=(60,))
        + [maint()],
        "cases": every(62) + every(70) + every(80) + every(120),
    },
    {
        "name": "LedgerStreamStall fires when no new ledger arrives from 30m and resolves when ledgers resume at 50m",
        "series": histogram([(0, "normal")]) + health(since=lambda m: 60 * (m - 30) if 30 <= m < 50 else 2) + [maint()],
        "cases": [case("PFTLedgerStreamStall", 32)]
        # for-hold (alertcov C3): still pending one minute before the 2m hold ends, fires at 34m
        + [case("PFTLedgerStreamStall", 33), case("PFTLedgerStreamStall", 34, STALL)]
        + [case("PFTLedgerStreamStall", 36, STALL)]
        + [case("PFTLedgerStreamStall", 49, STALL), case("PFTLedgerStreamStall", 52)]
        + [case("PFTRoundwatchDown", 40)],
    },
    {
        "name": "LedgerStreamStall is held during maintenance 25-60m and 10m after it, then fires",
        "series": histogram([(0, "normal")])
        + health(since=lambda m: 60 * (m - 30) if 30 <= m < 90 else 2)
        + [maint(25, 60)],
        "cases": [case("PFTLedgerStreamStall", 45), case("PFTLedgerStreamStall", 66)]
        + [case("PFTLedgerStreamStall", 75, STALL), case("PFTLedgerStreamStall", 95)],
    },
    {
        "name": "RoundwatchDown fires when the collector is unsubscribed 30-50m and resolves",
        "series": histogram([(0, "normal")]) + health(up=lambda m: 0 if 30 <= m < 50 else 1) + [maint()],
        "cases": [case("PFTRoundwatchDown", 33), case("PFTRoundwatchDown", 37, DOWN)]
        + [case("PFTRoundwatchDown", 49, DOWN), case("PFTRoundwatchDown", 52)],
    },
    {
        "name": "RoundwatchDown fires when the textfile stops updating at 30m (stale write timestamp)",
        "series": histogram([(0, "normal")]) + health(ts=lambda m: 60 * min(m, 30)) + [maint()],
        "cases": [case("PFTRoundwatchDown", 36), case("PFTRoundwatchDown", 41, DOWN)],
    },
    {
        "name": "RoundwatchDown is held during maintenance 25-60m (collector down 30-55m)",
        "series": histogram([(0, "normal")]) + health(up=lambda m: 0 if 30 <= m < 55 else 1) + [maint(25, 60)],
        "cases": [case("PFTRoundwatchDown", 45), case("PFTRoundwatchDown", 58), case("PFTRoundwatchDown", 80)],
    },
]

doc = {
    "rule_files": ["roundwatch.rules.yml"],
    "evaluation_interval": "1m",
    "tests": [
        {"name": t["name"], "interval": "1m", "input_series": t["series"], "alert_rule_test": t["cases"]} for t in tests
    ],
}
print(
    "# promtool unit tests for roundwatch.rules.yml, generated by ../roundwatch/tests/gen_rule_tests.py (do not edit)."
)
print("# Run: promtool test rules roundwatch.tests.yml")
print(yaml.dump(doc, Dumper=NoAlias, sort_keys=False, width=200), end="")
