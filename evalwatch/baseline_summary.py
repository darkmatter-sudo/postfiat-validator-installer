#!/usr/bin/env python3
"""Offline summary of the evalwatch baseline: per-rule-group and per-scrape-job p50 / p99 / max.

Reads the raw Prometheus query_range JSON files written by fetch-baseline.sh (one file per query) and prints a
deterministic Markdown summary, so a fresh clone reproduces it byte-identically from the committed JSON.
  python3 -I evalwatch/baseline_summary.py DIR > SUMMARY.md

Files read from DIR (all required):
  rule_duration.json   prometheus_rule_group_last_duration_seconds                      key: rule_group
  rule_interval.json   prometheus_rule_group_interval_seconds                           key: rule_group
  rule_missed.json     prometheus_rule_group_iterations_missed_total (raw counter)      key: rule_group
  rule_age.json        time() - prometheus_rule_group_last_evaluation_timestamp_seconds key: rule_group
  scrape_duration.json scrape_duration_seconds                                          key: job
  scrape_samples.json  scrape_samples_scraped                                           key: job
Percentiles are nearest-rank over every sample of the series (no interpolation). Missed iterations are counted as
the sum of positive counter steps (a counter reset, i.e. a Prometheus restart, restarts the count and adds nothing).
"""

import itertools
import json
import math
import os
import sys

FILES = {
    "rule_duration": "rule_group",
    "rule_interval": "rule_group",
    "rule_missed": "rule_group",
    "rule_age": "rule_group",
    "scrape_duration": "job",
    "scrape_samples": "job",
}


class BaselineError(Exception):
    pass


def nearest_rank(sorted_vals, p):
    """Nearest-rank percentile (p in (0, 100]) of an ascending, non-empty list."""
    if not sorted_vals:
        raise BaselineError("percentile of an empty series")
    if not 0 < p <= 100:
        raise BaselineError(f"percentile out of range: {p}")
    return sorted_vals[max(1, math.ceil(p / 100 * len(sorted_vals))) - 1]


def load(path, key):
    """{key value: [(t, v), ...] sorted by t} from one query_range response; refuses anything but a matrix."""
    try:
        with open(path) as f:
            doc = json.load(f)
    except (OSError, ValueError) as e:
        raise BaselineError(f"{os.path.basename(path)}: {e}") from None
    if doc.get("status") != "success" or (doc.get("data") or {}).get("resultType") != "matrix":
        raise BaselineError(f"{os.path.basename(path)}: not a successful matrix response")
    out = {}
    for s in doc["data"]["result"]:
        k = (s.get("metric") or {}).get(key)
        if not k:
            raise BaselineError(f"{os.path.basename(path)}: series without label {key}")
        pts = out.setdefault(k, [])
        for t, v in s.get("values") or []:
            x = float(v)
            if math.isnan(x) or math.isinf(x):
                raise BaselineError(f"{os.path.basename(path)}: non-finite value for {key}={k}")
            pts.append((float(t), x))
    for pts in out.values():
        pts.sort()
    return out


def stats(vals):
    s = sorted(vals)
    return {"n": len(s), "p50": nearest_rank(s, 50), "p99": nearest_rank(s, 99), "max": s[-1]}


def missed(points):
    """Sum of positive steps of a counter series; a drop (reset) contributes nothing."""
    return sum(b - a for (_, a), (_, b) in itertools.pairwise(points) if b > a)


def summarize(d):
    data = {name: load(os.path.join(d, name + ".json"), key) for name, key in FILES.items()}
    times = sorted({t for ser in data.values() for pts in ser.values() for t, _ in pts})
    if not times:
        raise BaselineError("no samples")
    groups = sorted(data["rule_duration"])
    rows = []
    for g in groups:
        dur = stats([v for _, v in data["rule_duration"][g]])
        iv = sorted({v for _, v in data["rule_interval"].get(g, [])})
        age = data["rule_age"].get(g)
        rows.append(
            {
                "group": g,
                "interval": iv[-1] if iv else None,
                "dur": dur,
                "ratio_max": dur["max"] / iv[-1] if iv and iv[-1] > 0 else None,
                "missed": missed(data["rule_missed"].get(g, [])),
                "age": stats([v for _, v in age]) if age else None,
            }
        )
    jobs = []
    for j in sorted(data["scrape_duration"]):
        sam = data["scrape_samples"].get(j)
        jobs.append(
            {
                "job": j,
                "dur": stats([v for _, v in data["scrape_duration"][j]]),
                "samples": stats([v for _, v in sam]) if sam else None,
            }
        )
    return {"start": times[0], "end": times[-1], "points": len(times), "groups": rows, "jobs": jobs}


def f(x, nd=4):
    return "-" if x is None else f"{x:.{nd}f}"


def iso(t):
    import time

    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def render(s):
    hours = (s["end"] - s["start"]) / 3600
    L = [
        "# evalwatch baseline summary",
        "",
        (
            f"Window {iso(s['start'])} .. {iso(s['end'])} ({hours:.2f} h, {s['points']} distinct timestamps). "
            "Nearest-rank percentiles over every sample of each series."
        ),
        "",
        "## Rule groups",
        "",
        (
            "| rule_group | interval s | dur p50 s | dur p99 s | dur max s | max / interval | missed iterations "
            "| eval age p99 s | eval age max s |"
        ),
        "|---|---|---|---|---|---|---|---|---|",
    ]
    for r in s["groups"]:
        a = r["age"] or {}
        L.append(
            f"| `{r['group']}` | {f(r['interval'], 0)} | {f(r['dur']['p50'])} | {f(r['dur']['p99'])} "
            f"| {f(r['dur']['max'])} | {f(r['ratio_max'])} | {f(r['missed'], 0)} | {f(a.get('p99'), 1)} "
            f"| {f(a.get('max'), 1)} |"
        )
    L += [
        "",
        "## Scrape jobs",
        "",
        "| job | duration p50 s | p99 s | max s | samples p50 | p99 | max |",
        "|---|---|---|---|---|---|---|",
    ]
    for j in s["jobs"]:
        sm = j["samples"] or {}
        L.append(
            f"| `{j['job']}` | {f(j['dur']['p50'])} | {f(j['dur']['p99'])} | {f(j['dur']['max'])} "
            f"| {f(sm.get('p50'), 0)} | {f(sm.get('p99'), 0)} | {f(sm.get('max'), 0)} |"
        )
    g = s["groups"]
    L += [
        "",
        "## Fleet-wide",
        "",
        f"- rule groups: {len(g)}; scrape jobs: {len(s['jobs'])}",
        f"- largest max / interval: {f(max((r['ratio_max'] or 0) for r in g) if g else None)}",
        f"- missed iterations, all groups: {f(sum(r['missed'] for r in g), 0)}",
        f"- largest eval age: {f(max((r['age'] or {}).get('max', 0) for r in g) if g else None, 1)} s",
        "",
    ]
    return "\n".join(L)


def main(argv):
    if len(argv) != 1:
        print(__doc__.strip().splitlines()[3].strip(), file=sys.stderr)
        return 2
    try:
        sys.stdout.write(render(summarize(argv[0])))
    except BaselineError as e:
        print(f"baseline_summary: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
