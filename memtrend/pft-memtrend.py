#!/usr/bin/env python3
"""pft-memtrend: per-container anon-memory trend and hours-to-limit forecast (Python 3 stdlib only).

Why: PFTMemoryGrowthToLimit (../alerts/resources.rules.yml) fits memory.current over 1 h. memory.current includes
page cache, which grows and shrinks with ledger I/O, so a busy hour projects to the limit and the alert flaps
(pending/firing on the validator on 11-19, 11-20, 11-29, 11-30 and 12-01). The kernel OOM-kills on charged memory
that cannot be reclaimed; for postfiatd that is anon memory. pft-memtrend fits anon memory over a day instead.

Method (same code for `run`, `report` and `backtest`):
  1. Read pft_resources_memory_stat_bytes{item="anon"}, pft_resources_memory_max_bytes and
     pft_statewatch_node_uptime_seconds per container from the loopback Prometheus API (query_range, STEP s,
     start aligned to a multiple of STEP).
  2. Split the samples into uptime epochs: a new epoch starts where the uptime gauge decreases (a restart; a stale
     gauge repeats its value but never decreases) or where boot = t - uptime moves later by more than EPOCH_TOL s
     (a restart hidden in a gap of the uptime series). Samples without an uptime value are not used.
  3. Keep the samples of the CURRENT epoch inside the last WINDOW s. If they span less than MIN_SPAN s (or are
     fewer than MIN_SAMPLES), state is "insufficient" and no forecast is made: a restarted node is not judged on
     its warm-up.
  4. Theil-Sen slope = median of all pairwise slopes (robust to a few cache-flush outliers); intercept = median of
     (anon - slope * t). hours_to_limit = (limit - fitted anon now) / slope / 3600; +Inf when slope <= 0; 0 when
     the fitted value is already at the limit.

States (pft_memtrend_state{container,state} is 1 for exactly one state per container):
  ok            forecast made
  insufficient  current epoch shorter than MIN_SPAN in the window (warm-up after a restart)
  stale         newest anon sample older than STALE_S
  nolimit       no memory.max (0 or missing): nothing to forecast against
  error         no anon samples for the container at all

Metrics (textfile, label container="NAME"):
  pft_memtrend_up                                 1 when every Prometheus query succeeded, else 0
  pft_memtrend_write_timestamp_seconds            unix time of this write
  pft_memtrend_state{container,state}             one-hot state
  pft_memtrend_anon_bytes                         newest anon sample
  pft_memtrend_limit_bytes                        memory.max
  pft_memtrend_anon_slope_bytes_per_second        Theil-Sen slope (state ok only)
  pft_memtrend_hours_to_limit                     forecast (state ok only; +Inf if not growing)
  pft_memtrend_fit_span_seconds                   time covered by the fitted samples
  pft_memtrend_fit_samples                        number of fitted samples
  pft_memtrend_epoch_start_seconds                boot time of the current epoch (t - uptime)

Usage:
  pft-memtrend.py run [--prom URL] [--textfile F] [--containers a,b]   write the textfile (exit 1 if a query failed;
                                                                        the textfile then says up 0)
  pft-memtrend.py report [--prom URL | --history DIR [--at EPOCH]]     two-container Markdown report
  pft-memtrend.py backtest --history DIR [--start EPOCH] [--end EPOCH] [--json]
      replay the old PFTMemoryGrowthToLimit rule and the new rules over a saved query_range export
      (files KEY-START.json or .json.gz, KEY in anon|current|max|up|uptime|alerts) and print firing counts and durations
  pft-memtrend.py version
  Only loopback Prometheus URLs are accepted (127.0.0.1, ::1, localhost). Exit codes: 0 ok, 1 query failed,
  2 usage, 3 bad history directory.
"""

import argparse
import bisect
import glob
import gzip
import json
import math
import os
import re
import sys
import tempfile
import time
import urllib.parse
import urllib.request

VERSION = 1
PROM = "http://127.0.0.1:9090"
TEXTFILE = "/var/lib/pft-exporter/textfile/pft_memtrend.prom"
CONTAINERS = ("postfiatd", "postfiatd-sentry")
STEP = 300
WINDOW = 24 * 3600
MIN_SPAN = 6 * 3600
MIN_SAMPLES = 12
EPOCH_TOL = 600
STALE_S = 1800
STATES = ("ok", "insufficient", "stale", "nolimit", "error")
Q_ANON = 'pft_resources_memory_stat_bytes{item="anon"}'
Q_MAX = "pft_resources_memory_max_bytes"
Q_UPTIME = "pft_statewatch_node_uptime_seconds"
LOOPBACK = ("127.0.0.1", "::1", "localhost")

# new rules, mirrored from ../alerts/memtrend.rules.yml for the backtest (tests check that the two agree)
RULE_TO_LIMIT_H, RULE_TO_LIMIT_FOR = 48.0, 3600
RULE_SOON_H, RULE_SOON_FOR = 12.0, 900
EVAL_EVERY = 900  # timer cadence
# PFTMemoryGrowthToLimit (../alerts/resources.rules.yml): before 2026-12-01 on memory.current, retuned to anon
OLD_RANGE, OLD_AHEAD, OLD_FRAC, OLD_FOR = 3600, 6 * 3600, 0.50, 1800


# ---------------------------------------------------------------- pure functions


def median(xs):
    s = sorted(xs)
    n = len(s)
    if n == 0:
        raise ValueError("median of nothing")
    m = n // 2
    return s[m] if n % 2 else (s[m - 1] + s[m]) / 2.0


def theil_sen(pts):
    """pts = [(t, y), ...] sorted by t; returns (slope per second, intercept at t=0)."""
    slopes = []
    for i in range(len(pts)):
        ti, yi = pts[i]
        for j in range(i + 1, len(pts)):
            tj, yj = pts[j]
            if tj != ti:
                slopes.append((yj - yi) / (tj - ti))
    if not slopes:
        raise ValueError("need two distinct times")
    slope = median(slopes)
    return slope, median([y - slope * t for t, y in pts])


def epochs(anon, uptime, tol=EPOCH_TOL):
    """Split anon samples [(t, v)] into epochs using uptime {t: seconds}. Returns [[(t, v, boot), ...], ...]."""
    out, cur, last_boot, last_u = [], [], None, None
    for t, v in anon:
        u = uptime.get(t)
        if u is None:
            continue
        boot = t - u
        # restart = the uptime gauge went DOWN (a stale gauge repeats its last value, it never decreases), or boot
        # moved later by more than tol (a restart inside a gap in the uptime series; a stale gauge moves boot
        # forward by a few scrapes only)
        if last_boot is not None and (u < last_u or boot - last_boot > tol):
            out.append(cur)
            cur = []
        cur.append((t, v, boot))
        last_boot, last_u = boot, u
    if cur:
        out.append(cur)
    return out


def forecast(
    anon,
    uptime,
    limit,
    now,
    window=WINDOW,
    min_span=MIN_SPAN,
    min_samples=MIN_SAMPLES,
    tol=EPOCH_TOL,
):
    """anon [(t, v)] sorted, uptime {t: s}, limit bytes or None. Returns a dict with state and the numbers."""
    r = {
        "state": "error",
        "anon": None,
        "limit": limit,
        "slope": None,
        "hours": None,
        "span": 0,
        "n": 0,
        "boot": None,
    }
    anon = [(t, v) for t, v in anon if now - window <= t <= now]
    if not anon:
        return r
    r["anon"] = anon[-1][1]
    if now - anon[-1][0] > STALE_S:
        r["state"] = "stale"
        return r
    if not limit or limit <= 0:
        r["state"] = "nolimit"
        return r
    eps = epochs(anon, uptime, tol)
    cur = eps[-1] if eps else []
    if cur:
        r["boot"] = min(b for _, _, b in cur)
        r["n"], r["span"] = len(cur), cur[-1][0] - cur[0][0]
    if not cur or r["span"] < min_span or r["n"] < min_samples:
        r["state"] = "insufficient"
        return r
    pts = [(t - now, v) for t, v, _ in cur]  # times relative to now keep the floats small
    slope, icpt = theil_sen(pts)
    r["slope"] = slope
    if slope <= 0:
        r["hours"] = math.inf
    else:
        r["hours"] = max(0.0, (limit - icpt) / slope / 3600.0)
    r["state"] = "ok"
    return r


def fmt(v):
    if v is None:
        return "NaN"
    if isinstance(v, float) and math.isinf(v):
        return "+Inf" if v > 0 else "-Inf"
    if isinstance(v, float):
        return repr(round(v, 6))
    return str(v)


def render(results, up, now):
    """results {container: forecast dict} -> textfile text."""
    out = []

    def g(name, help_, rows):
        out.append(f"# HELP {name} {help_}")
        out.append(f"# TYPE {name} gauge")
        out.extend(rows)

    g(
        "pft_memtrend_up",
        "1 when every Prometheus query succeeded",
        [f"pft_memtrend_up {1 if up else 0}"],
    )
    g(
        "pft_memtrend_write_timestamp_seconds",
        "unix time of this write",
        [f"pft_memtrend_write_timestamp_seconds {now}"],
    )
    rows = []
    for c, r in results.items():
        for s in STATES:
            rows.append(f'pft_memtrend_state{{container="{c}",state="{s}"}} {1 if r["state"] == s else 0}')
    g("pft_memtrend_state", "one-hot forecast state", rows)
    for name, key, help_ in (  # slope and hours are only set in state ok
        ("anon_bytes", "anon", "newest anon memory sample"),
        ("limit_bytes", "limit", "memory.max"),
        ("anon_slope_bytes_per_second", "slope", "Theil-Sen anon slope over the current epoch in the window"),
        ("hours_to_limit", "hours", "hours until the fitted anon line reaches memory.max (+Inf if not growing)"),
        ("fit_span_seconds", "span", "time covered by the fitted samples"),
        ("fit_samples", "n", "number of fitted samples"),
        ("epoch_start_seconds", "boot", "boot time of the current uptime epoch"),
    ):
        rows = []
        for c, r in results.items():
            if r.get(key) is None:
                continue
            rows.append(f'pft_memtrend_{name}{{container="{c}"}} {fmt(r[key])}')
        if rows:
            g("pft_memtrend_" + name, help_, rows)
    return "\n".join(out) + "\n"


def report_md(results, now, source):
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
    lines = [
        f"# pft-memtrend report {ts}",
        "",
        f"Source: {source}. Window {WINDOW // 3600} h, step {STEP} s, minimum epoch span {MIN_SPAN // 3600} h.",
        "",
        "| container | state | anon MiB | limit MiB | slope MiB/day | hours to limit | fit span h | samples | epoch start |",
        "|---|---|---:|---:|---:|---:|---:|---:|---|",
    ]
    for c, r in results.items():

        def mib(x):
            return "-" if x is None else f"{x / 2**20:.0f}"

        slope = "-" if r["slope"] is None else f"{r['slope'] * 86400 / 2**20:.1f}"
        hours = "-" if r["hours"] is None else ("inf" if math.isinf(r["hours"]) else f"{r['hours']:.1f}")
        boot = "-" if r["boot"] is None else time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(r["boot"]))
        lines.append(
            f"| {c} | {r['state']} | {mib(r['anon'])} | {mib(r['limit'])} | {slope} | {hours} | "
            f"{r['span'] / 3600:.1f} | {r['n']} | {boot} |"
        )
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- backtest


def runs(times, cond, every):
    """times sorted eval times, cond[i] bool; returns [(start, end)] where cond held from start until end."""
    out, start = [], None
    for t, c in zip(times, cond):
        if c and start is None:
            start = t
        elif not c and start is not None:
            out.append((start, t))
            start = None
    if start is not None:
        out.append((start, times[-1] + every))
    return out


def firings(rs, hold):
    """pending runs -> firing intervals with Prometheus `for:` semantics (fires once the run lasted `hold`)."""
    return [(s + hold, e) for s, e in rs if e - s > hold]


def ols_predict(pts, at):
    """least-squares line through pts [(t, y)] evaluated at `at` (Prometheus predict_linear)."""
    n = len(pts)
    mt = sum(t for t, _ in pts) / n
    my = sum(y for _, y in pts) / n
    sxx = sum((t - mt) ** 2 for t, _ in pts)
    if sxx == 0:
        return None
    b = sum((t - mt) * (y - my) for t, y in pts) / sxx
    return my + b * (at - mt)


def old_rule_runs(cur, mx, up, times, every):
    """replay PFTMemoryGrowthToLimit at each eval time over 60 s samples (an approximation of 15 s evaluation)."""
    ct = [t for t, _ in cur]
    cond = []
    for t in times:
        i, j = bisect.bisect_right(ct, t - OLD_RANGE), bisect.bisect_right(ct, t)
        win = cur[i:j]
        lim = mx.get(t)
        ok = len(win) >= 2 and lim and up.get(t) == 1.0 and win[-1][0] > t - 300
        if ok:
            p = ols_predict([(a - t, b) for a, b in win], OLD_AHEAD)
            ok = p is not None and p > lim and win[-1][1] / lim > OLD_FRAC
        cond.append(bool(ok))
    return runs(times, cond, every)


def new_rule_evals(anon, uptime, mx, times):
    at = [t for t, _ in anon]
    out = []
    for t in times:
        i, j = bisect.bisect_left(at, t - WINDOW), bisect.bisect_right(at, t)
        out.append(forecast(anon[i:j], uptime, mx.get(t), t))
    return out


def recorded_alert_runs(alerts, every=60):
    """ALERTS{alertstate="firing"} samples -> intervals (1 sample = `every` s)."""
    ts = sorted(alerts)
    out = []
    for t in ts:
        if out and t - out[-1][1] <= every:
            out[-1][1] = t + every
        else:
            out.append([t, t + every])
    return [tuple(x) for x in out]


def summarize(intervals):
    total = sum(e - s for s, e in intervals)
    return {
        "count": len(intervals),
        "total_h": round(total / 3600, 2),
        "intervals": intervals,
    }


def backtest(h, start, end, containers):
    res = {}
    for c in containers:
        anon = sorted((t, v) for t, v in h["anon"].get(c, {}).items() if t % STEP == 0 and start - WINDOW <= t <= end)
        cur = sorted(h["current"].get(c, {}).items())
        mx, up, upt = h["max"].get(c, {}), h["up"].get(c, {}), h["uptime"].get(c, {})
        old_times = [t for t, _ in cur if start <= t <= end]
        new_times = list(range(start - start % EVAL_EVERY + EVAL_EVERY, end + 1, EVAL_EVERY))
        old_pending = old_rule_runs(cur, mx, up, old_times, 60)
        anon60 = sorted(h["anon"].get(c, {}).items())
        retuned_pending = old_rule_runs(anon60, mx, up, [t for t, _ in anon60 if start <= t <= end], 60)
        ev = new_rule_evals(anon, upt, mx, new_times)
        hours = [r["hours"] if r["state"] == "ok" else None for r in ev]
        to_lim = runs(
            new_times,
            [x is not None and x < RULE_TO_LIMIT_H for x in hours],
            EVAL_EVERY,
        )
        soon = runs(new_times, [x is not None and x < RULE_SOON_H for x in hours], EVAL_EVERY)
        states = {}
        for r in ev:
            states[r["state"]] = states.get(r["state"], 0) + 1
        finite = [x for x in hours if x is not None and not math.isinf(x)]
        rec = [t for t, v in h["alerts"].get((c, "PFTMemoryGrowthToLimit", "firing"), {}).items() if start <= t <= end]
        res[c] = {
            "old_replayed": summarize(firings(old_pending, OLD_FOR)),
            "old_retuned": summarize(firings(retuned_pending, OLD_FOR)),
            "old_recorded": summarize(recorded_alert_runs(rec)),
            "new_to_limit": summarize(firings(to_lim, RULE_TO_LIMIT_FOR)),
            "new_soon": summarize(firings(soon, RULE_SOON_FOR)),
            "evals": len(ev),
            "states": states,
            "min_hours": round(min(finite), 1) if finite else None,
            "epochs": [
                (e[0][0], e[-1][0]) for e in epochs(sorted(h["anon"].get(c, {}).items()), upt) if e[-1][0] >= start
            ],
        }
    return res


def backtest_md(res, start, end):
    def z(t):
        return time.strftime("%m-%dT%H:%MZ", time.gmtime(t))

    lines = [
        f"# pft-memtrend backtest {z(start)} .. {z(end)} (UTC)",
        "",
        "| container | rule | firings | firing hours | intervals (start..end UTC) |",
        "|---|---|---:|---:|---|",
    ]
    names = (
        ("old_recorded", "PFTMemoryGrowthToLimit (recorded ALERTS)"),
        ("old_replayed", "PFTMemoryGrowthToLimit (replayed, 60 s samples)"),
        (
            "old_retuned",
            "PFTMemoryGrowthToLimit retuned: same fit on anon (replayed, 60 s samples)",
        ),
        (
            "new_to_limit",
            f"PFTMemoryAnonToLimit (< {RULE_TO_LIMIT_H:.0f} h for {RULE_TO_LIMIT_FOR // 60}m)",
        ),
        (
            "new_soon",
            f"PFTMemoryAnonToLimitSoon (< {RULE_SOON_H:.0f} h for {RULE_SOON_FOR // 60}m)",
        ),
    )
    for c, r in res.items():
        for k, label in names:
            s = r[k]
            iv = ", ".join(f"{z(a)}..{z(b)}" for a, b in s["intervals"]) or "-"
            lines.append(f"| {c} | {label} | {s['count']} | {s['total_h']} | {iv} |")
    lines += [
        "",
        "| container | evaluations | states | min hours_to_limit | uptime epochs (first..last sample) |",
    ]
    lines += ["|---|---:|---|---:|---|"]
    for c, r in res.items():
        st = ", ".join(f"{k} {v}" for k, v in sorted(r["states"].items()))
        ep = ", ".join(f"{z(a)}..{z(b)}" for a, b in r["epochs"])
        lines.append(f"| {c} | {r['evals']} | {st} | {r['min_hours']} | {ep} |")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- I/O


def check_prom(url):
    u = urllib.parse.urlsplit(url)
    if u.scheme != "http" or u.hostname not in LOOPBACK:
        raise SystemExit(f"pft-memtrend: refusing non-loopback Prometheus URL {url!r}")
    return url.rstrip("/")


def prom_get(base, path, params, timeout=20):
    url = f"{base}{path}?{urllib.parse.urlencode(params)}"
    with urllib.request.urlopen(url, timeout=timeout) as r:  # loopback http only (check_prom)
        doc = json.load(r)
    if doc.get("status") != "success":
        raise RuntimeError(f"prometheus status {doc.get('status')}")
    return doc["data"]["result"]


def by_container(result):
    out = {}
    for s in result:
        c = s["metric"].get("container")
        if c is None:
            continue
        d = out.setdefault(c, {})
        for t, v in s.get("values", [s["value"]] if "value" in s else []):
            d[int(float(t))] = float(v)
    return out


def live(base, containers, now):
    end = now - now % STEP
    start = end - WINDOW
    rng = {"start": start, "end": end, "step": STEP}
    anon = by_container(prom_get(base, "/api/v1/query_range", {"query": Q_ANON, **rng}))
    upt = by_container(prom_get(base, "/api/v1/query_range", {"query": Q_UPTIME, **rng}))
    mx = by_container(prom_get(base, "/api/v1/query", {"query": Q_MAX, "time": end}))
    out = {}
    for c in containers:
        lim = next(iter(mx.get(c, {}).values()), None)
        out[c] = forecast(sorted(anon.get(c, {}).items()), upt.get(c, {}), lim, end)
    return out, end


KEYS = ("anon", "current", "max", "up", "uptime", "alerts")


def load_history(d):
    if not os.path.isdir(d):
        raise SystemExit(3)
    h = {k: {} for k in KEYS}
    for f in sorted(glob.glob(os.path.join(d, "*.json")) + glob.glob(os.path.join(d, "*.json.gz"))):
        m = re.fullmatch(r"([a-z]+)-(\d+)\.json(\.gz)?", os.path.basename(f))
        if not m or m.group(1) not in KEYS:
            continue
        with gzip.open(f, "rt") if m.group(3) else open(f) as fh:
            doc = json.load(fh)
        if doc.get("status") != "success":
            print(f"pft-memtrend: {f}: status {doc.get('status')}", file=sys.stderr)
            raise SystemExit(3)
        for s in doc["data"]["result"]:
            met = s["metric"]
            if m.group(1) == "alerts":
                key = (
                    met.get("container"),
                    met.get("alertname"),
                    met.get("alertstate"),
                )
            else:
                key = met.get("container")
            dst = h[m.group(1)].setdefault(key, {})
            for t, v in s["values"]:
                dst[int(float(t))] = float(v)
    if not h["anon"]:
        print(f"pft-memtrend: no anon-*.json in {d}", file=sys.stderr)
        raise SystemExit(3)
    return h


def atomic_write(path, text, mode=0o644):
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(prefix=".pft_memtrend.", dir=d)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--prom", default=PROM)
    r.add_argument("--textfile", default=TEXTFILE)
    r.add_argument("--containers", default=",".join(CONTAINERS))
    rp = sub.add_parser("report")
    rp.add_argument("--prom", default=PROM)
    rp.add_argument("--history")
    rp.add_argument("--at", type=int)
    rp.add_argument("--containers", default=",".join(CONTAINERS))
    b = sub.add_parser("backtest")
    b.add_argument("--history", required=True)
    b.add_argument("--start", type=int)
    b.add_argument("--end", type=int)
    b.add_argument("--containers", default=",".join(CONTAINERS))
    b.add_argument("--json", action="store_true")
    sub.add_parser("version")
    a = p.parse_args(argv)
    if a.cmd == "version":
        print(f"pft-memtrend {VERSION}")
        return 0
    containers = tuple(x for x in a.containers.split(",") if x)
    if a.cmd == "backtest":
        h = load_history(a.history)
        ts = sorted(t for d in h["anon"].values() for t in d)
        start = a.start if a.start is not None else ts[0] + OLD_RANGE  # first full 1 h range of the old rule
        end = a.end if a.end is not None else ts[-1]
        res = backtest(h, start, end, containers)
        print(
            json.dumps(res, sort_keys=True) if a.json else backtest_md(res, start, end),
            end="\n" if a.json else "",
        )
        return 0
    if a.cmd == "report" and a.history:
        h = load_history(a.history)
        at = a.at if a.at is not None else max(t for d in h["anon"].values() for t in d)
        at -= at % STEP
        res = {}
        for c in containers:
            anon = sorted((t, v) for t, v in h["anon"].get(c, {}).items() if t % STEP == 0 and t <= at)
            res[c] = forecast(anon, h["uptime"].get(c, {}), h["max"].get(c, {}).get(at), at)
        print(
            report_md(res, at, f"saved export {os.path.basename(os.path.normpath(a.history))}"),
            end="",
        )
        return 0
    base = check_prom(a.prom)
    now = int(time.time())
    try:
        res, end = live(base, containers, now)
        up = True
    except (OSError, ValueError, RuntimeError, KeyError) as e:
        print(f"pft-memtrend: prometheus query failed: {e}", file=sys.stderr)
        res, end, up = {}, now, False
    if a.cmd == "report":
        if not up:
            return 1
        print(report_md(res, end, "loopback Prometheus"), end="")
        return 0
    atomic_write(a.textfile, render(res, up, now))
    for c, x in res.items():
        print(f"{c}: state={x['state']} hours_to_limit={fmt(x['hours'])} slope={fmt(x['slope'])} n={x['n']}")
    return 0 if up else 1


if __name__ == "__main__":
    sys.exit(main())
