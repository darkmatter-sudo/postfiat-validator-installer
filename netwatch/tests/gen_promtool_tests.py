#!/usr/bin/env python3
"""Generate ../../alerts/netwatch.tests.yml (promtool unit tests for alerts/netwatch.rules.yml).

Input series follow the collector's real cadence: pft-netwatch writes every five minutes and Prometheus scrapes the
file every minute, so each counter holds its value for five samples and moves at minutes divisible by 5 (stepped()).
Every case has a host namespace and a container namespace side by side, so each positive case also proves the alert
names only the namespace that misbehaved (host-versus-container). Evaluation times and expected labels are written by
hand below; exp_annotations are rendered from the rules file ({{ $labels.x }}, {{ if $labels.container }}..{{ end }},
{{ $value }}, {{ $value | humanizePercentage }}, {{ $value | printf "%.0f" }}), so a wording change needs no hand edit.
Usage: python3 netwatch/tests/gen_promtool_tests.py > alerts/netwatch.tests.yml
       (cd alerts && promtool test rules netwatch.tests.yml)
"""

import os
import re
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
RULES = os.path.join(HERE, "..", "..", "alerts", "netwatch.rules.yml")
J = 'job="postfiat", instance="node:9877"'
N = 120  # minutes of input per case
V, S = "validator", "sentry"
CV, CS = "postfiatd", "postfiatd-sentry"
ALL = ("PFTNetListenOverflow", "PFTNetRetransHigh", "PFTNetOrphanOrMemPressure", "PFTNetwatchStale")


def rules():
    with open(RULES) as fh:
        doc = yaml.safe_load(fh)
    out = {}
    for g in doc["groups"]:
        for r in g["rules"]:
            out.setdefault(r["alert"], []).append(r)
    return out


def gofmt(v):
    """text/template's default float64 output for the values used here (no exponents)."""
    return str(int(v)) if float(v).is_integer() else repr(float(v))


def render(text, labels, value):
    def cond(m):
        return m.group(2) if labels.get(m.group(1)) else ""

    text = re.sub(r"\{\{ if \$labels\.(\w+) \}\}(.*?)\{\{ end \}\}", cond, text)

    def one(m):
        expr = m.group(1).strip()
        if expr.startswith("$labels."):
            return labels.get(expr[len("$labels.") :], "")
        if expr == "$value":
            return gofmt(value)
        if expr == "$value | humanizePercentage":
            return f"{value * 100:.4g}%"
        if expr == '$value | printf "%.0f"':
            return f"{value:.0f}"
        raise ValueError(f"unhandled template {expr!r}")

    return re.sub(r"\{\{(.*?)\}\}", one, text)


def alert(name, labels, value=None):
    """One expected alert of rule NAME (each alert name has exactly one rule)."""
    named = rules()[name]
    assert len(named) == 1, f"{name}: {len(named)} rules share the name"
    r = named[0]
    lab = {k: v for k, v in labels.items() if v}
    ann = {k: render(v, lab, value) for k, v in r["annotations"].items()}
    return {"exp_labels": dict(lab, **r["labels"]), "exp_annotations": ann}


def stepped(steps, start=0, n=N):
    """Counter written every 5 min: steps = {minute: increment} applied at those minutes (divisible by 5) or a
    callable minute -> increment; the value at minute m is start + every increment at minutes <= m."""
    vals, cur = [], start
    for m in range(n + 1):
        if m and m % 5 == 0:
            cur += steps(m) if callable(steps) else steps.get(m, 0)
        vals.append(cur)
    return " ".join(str(v) for v in vals)


def restarted(inc, start, at=60):
    """Counter of a container re-created after minute AT: START + INC per 5 min, then from 0 again."""
    return stepped(lambda m: inc, start, at) + " " + stepped(lambda m: inc, 0, N - at - 1)


def gauge(fn, n=N):
    return " ".join(str(fn(m)) for m in range(n + 1))


def lab(host, container="", **extra):
    out = f'host="{host}", netns="{"container" if container else "host"}"'
    if container:
        out += f', container="{container}"'
    return out + "".join(f', {k}="{v}"' for k, v in extra.items())


def s(metric, labels, values):
    return {"series": f"{metric}{{{J}, {labels}}}", "values": values}


def ns(host, container="", out=6000, retrans=60, overflows=None, mempress=None, abortmem=None, orphan=0, start=10**6):
    """One namespace's counters. out/retrans: increment per 5 min (int or callable); overflows/mempress/abortmem:
    {minute: increment} (default: flat at 0, as both hosts read since boot); orphan: gauge value or callable."""
    L = lab(host, container)
    seg = [
        s("pft_netwatch_tcp_total", L + ', counter="OutSegs"', stepped(out if callable(out) else lambda m: out, start)),
        s(
            "pft_netwatch_tcp_total",
            L + ', counter="RetransSegs"',
            stepped(retrans if callable(retrans) else lambda m: retrans, start // 100),
        ),
        s("pft_netwatch_tcpext_total", L + ', counter="ListenOverflows"', stepped(overflows or {})),
        s("pft_netwatch_tcpext_total", L + ', counter="TCPMemoryPressures"', stepped(mempress or {})),
        s("pft_netwatch_tcpext_total", L + ', counter="TCPAbortOnMemory"', stepped(abortmem or {})),
        s("pft_netwatch_sockstat_tcp", L + ', state="orphan"', gauge(orphan if callable(orphan) else lambda m: orphan)),
        s("pft_netwatch_netns_up", L + ', reason="ok"', f"1x{N}"),
    ]
    return seg


def collector(host, pages=40, pressure=124756):
    L = lab(host)
    return [
        s("pft_netwatch_up", f'host="{host}"', f"1x{N}"),
        s("pft_netwatch_collect_timestamp_seconds", f'host="{host}"', gauge(lambda m: m // 5 * 300)),
        s("pft_netwatch_tcp_mem_pages", L, gauge(pages if callable(pages) else lambda m: pages)),
        s("pft_netwatch_tcp_mem_limit_pages", L + ', level="pressure"', f"{pressure}x{N}"),
        s("pft_netwatch_tcp_mem_limit_pages", L + ', level="high"', f"{pressure * 3 // 2}x{N}"),
    ]


def pair(host, container, **container_kw):
    """A healthy host namespace + the container namespace with CONTAINER_KW applied."""
    return collector(host) + ns(host) + ns(host, container, **container_kw)


def none(t, *names):
    return [{"eval_time": t, "alertname": n, "exp_alerts": []} for n in names]


def at(t, name, *alerts):
    return [{"eval_time": t, "alertname": name, "exp_alerts": list(alerts)}]


def k(host, container=""):
    return {"host": host, "netns": "container" if container else "host", "container": container}


BAD_RT = 300  # 5 % of 6000 segments per 5 min (20 segments/s)

TESTS = [
    {
        "name": "two healthy hosts (host + container namespace, 1 % retransmits, 0 overflows) for 2h fire nothing",
        "series": pair(V, CV) + pair(S, CS),
        "checks": [c for t in ("10m", "60m", "119m") for c in none(t, *ALL)],
    },
    # --- PFTNetListenOverflow
    {
        "name": "30 ListenOverflows in the validator container at 60m: digest alert for that namespace only, 65m-68m",
        # increase over (t-10m, t] sees the step (samples 59 and 60) for t in 60..68 (first sample 0: no
        # extrapolation -> 30); active 60m, firing 65m (for 5m), gone at 69m. Host namespace and sentry stay at 0.
        "series": pair(V, CV, overflows={60: 30}) + pair(S, CS),
        "checks": none("59m", *ALL)
        + none("64m", "PFTNetListenOverflow")
        + at("65m", "PFTNetListenOverflow", alert("PFTNetListenOverflow", k(V, CV), 30))
        + at("68m", "PFTNetListenOverflow", alert("PFTNetListenOverflow", k(V, CV), 30))
        + none("69m", *ALL),
    },
    {
        "name": "ListenOverflows in the sentry HOST namespace alert as netns=host; its container stays quiet",
        "series": collector(S) + ns(S, overflows={30: 4}) + ns(S, CS) + pair(V, CV),
        "checks": none("34m", "PFTNetListenOverflow")
        + at("35m", "PFTNetListenOverflow", alert("PFTNetListenOverflow", k(S), 4))
        + none("40m", "PFTNetListenOverflow"),
    },
    {
        "name": "container re-created (ListenOverflows 7 -> 0, other counters restart) fires nothing",
        "series": collector(V)
        + ns(V)
        + [
            s("pft_netwatch_tcpext_total", lab(V, CV) + ', counter="ListenOverflows"', f"7x60 0x{N - 61}"),
            s("pft_netwatch_tcp_total", lab(V, CV) + ', counter="OutSegs"', restarted(6000, 10**6)),
            s("pft_netwatch_tcp_total", lab(V, CV) + ', counter="RetransSegs"', restarted(60, 10**4)),
        ],
        "checks": [c for t in ("61m", "62m", "65m", "70m", "90m", "119m") for c in none(t, *ALL)],
    },
    # --- PFTNetRetransHigh
    {
        "name": "5 % retransmits in the sentry container from 60m: digest after 30m hold, host namespace quiet",
        # (t-30m, t] holds 5 or 6 five-minute steps; ratio = (b*300 + (n-b)*60) / (n*6000) > 0.02 needs b >= 2 bad
        # steps -> active 65m (steps 60, 65), firing 95m; at 95m all 6 steps are bad -> 0.05
        "series": pair(S, CS, retrans=lambda m: BAD_RT if m >= 60 else 60) + pair(V, CV),
        "checks": none("64m", *ALL)
        + none("94m", "PFTNetRetransHigh")
        + at("95m", "PFTNetRetransHigh", alert("PFTNetRetransHigh", k(S, CS), 0.05))
        + at("119m", "PFTNetRetransHigh", alert("PFTNetRetransHigh", k(S, CS), 0.05)),
    },
    {
        "name": "5 % retransmits in the validator HOST namespace alert as netns=host only",
        "series": collector(V) + ns(V, retrans=lambda m: BAD_RT if m >= 30 else 60) + ns(V, CV),
        "checks": none("64m", "PFTNetRetransHigh")
        + at("65m", "PFTNetRetransHigh", alert("PFTNetRetransHigh", k(V), 0.05)),
    },
    {
        "name": "threshold edge: 1.9 % never alerts, 2.1 % does (both at 20 segments/s)",
        "series": collector(V) + ns(V, retrans=114) + ns(V, CV, retrans=126),
        # constant ratios from minute 0: the 2.1 % namespace is active from 5m (two samples) and fires from 35m
        "checks": none("34m", "PFTNetRetransHigh")
        + at("35m", "PFTNetRetransHigh", alert("PFTNetRetransHigh", k(V, CV), 126 / 6000))
        + at("119m", "PFTNetRetransHigh", alert("PFTNetRetransHigh", k(V, CV), 126 / 6000)),
    },
    {
        "name": "minimum-traffic guard: 50 % retransmits at 0.5 segments/s never alert",
        "series": collector(V) + ns(V, out=150, retrans=75) + ns(V, CV, out=150, retrans=75),
        "checks": [c for t in ("60m", "119m") for c in none(t, *ALL)],
    },
    # --- PFTNetOrphanOrMemPressure
    {
        "name": "100 orphaned sockets in the validator container from 30m: digest after 10 min; 64 on the host is not",
        "series": collector(V) + ns(V, orphan=64) + ns(V, CV, orphan=lambda m: 100 if m >= 30 else 3),
        "checks": none("39m", "PFTNetOrphanOrMemPressure")
        + at("40m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(V, CV), 100))
        + none("40m", "PFTNetListenOverflow", "PFTNetRetransHigh", "PFTNetwatchStale"),
    },
    {
        "name": "one TCPMemoryPressures step on the sentry host at 60m: digest 70m-73m, container quiet",
        # increase over (t-15m, t] sees the step (samples 59 and 60) for t in 60..73 -> active 60m, firing 70m,
        # gone 74m
        "series": collector(S) + ns(S, mempress={60: 1}) + ns(S, CS),
        "checks": none("69m", "PFTNetOrphanOrMemPressure")
        + at("70m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(S), 1))
        + at("73m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(S), 1))
        + none("74m", "PFTNetOrphanOrMemPressure"),
    },
    {
        "name": "TCPAbortOnMemory in the validator container alerts for the container only",
        "series": pair(V, CV, abortmem={40: 2}),
        "checks": at("50m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(V, CV), 2))
        + none("55m", "PFTNetOrphanOrMemPressure"),
    },
    {
        "name": "kernel TCP memory at 85 % of tcp_mem pressure from 20m alerts (host only); 79 % does not",
        "series": collector(V, pages=lambda m: 850 if m >= 20 else 40, pressure=1000)
        + ns(V)
        + ns(V, CV)
        + collector(S, pages=790, pressure=1000)
        + ns(S)
        + ns(S, CS),
        "checks": none("29m", "PFTNetOrphanOrMemPressure")
        + at("30m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(V), 0.85))
        + at("119m", "PFTNetOrphanOrMemPressure", alert("PFTNetOrphanOrMemPressure", k(V), 0.85)),
    },
    # --- PFTNetwatchStale
    {
        "name": "sentry reports stop at 30m (pull timer dead): stale after 900 s + 15 min hold",
        # last timestamp 1800; time() - 1800 > 900 from 46m -> active 46m, firing 61m
        "series": [
            s("pft_netwatch_up", f'host="{S}"', f"1x{N}"),
            s("pft_netwatch_collect_timestamp_seconds", f'host="{S}"', gauge(lambda m: min(m, 30) // 5 * 300)),
        ]
        + collector(V),
        "checks": none("60m", "PFTNetwatchStale")
        + at("61m", "PFTNetwatchStale", alert("PFTNetwatchStale", {"host": S})),
    },
    {
        "name": "host namespace unreadable (up 0) for 15 min is stale even with fresh reports",
        "series": [
            s("pft_netwatch_up", f'host="{V}"', "1x10 0x30 1x79"),
            s("pft_netwatch_collect_timestamp_seconds", f'host="{V}"', gauge(lambda m: m // 5 * 300)),
        ],
        # up 0 at minutes 11..41 -> active 11m, firing 26m, resolved 42m
        "checks": none("25m", "PFTNetwatchStale")
        + at("26m", "PFTNetwatchStale", alert("PFTNetwatchStale", {"host": V}))
        + at("41m", "PFTNetwatchStale", alert("PFTNetwatchStale", {"host": V}))
        + none("42m", "PFTNetwatchStale"),
    },
    {
        "name": "sentry container stopped (netns_up 0 reason=stopped) from 20m: stale names the container and reason",
        "series": collector(S)
        + ns(S)
        + [
            s("pft_netwatch_netns_up", lab(S, CS, reason="ok"), f"1x19 {' '.join(['_'] * (N - 19))}"),
            s("pft_netwatch_netns_up", lab(S, CS, reason="stopped"), f"{' '.join(['_'] * 20)} 0x{N - 20}"),
        ]
        + pair(V, CV),
        "checks": none("34m", "PFTNetwatchStale")
        + at(
            "35m",
            "PFTNetwatchStale",
            alert("PFTNetwatchStale", dict(k(S, CS), reason="stopped")),
        )
        + none("35m", "PFTNetListenOverflow", "PFTNetRetransHigh", "PFTNetOrphanOrMemPressure"),
    },
]


def main():
    out = {
        "rule_files": ["netwatch.rules.yml"],
        "evaluation_interval": "1m",
        "tests": [
            {"name": t["name"], "interval": "1m", "input_series": t["series"], "alert_rule_test": t["checks"]}
            for t in TESTS
        ],
    }
    sys.stdout.write(
        "# promtool unit tests for netwatch.rules.yml, generated by ../netwatch/tests/gen_promtool_tests.py (do not\n"
        "# edit by hand). Run: promtool test rules netwatch.tests.yml\n"
    )
    yaml.safe_dump(out, sys.stdout, sort_keys=False, width=200, allow_unicode=True)


if __name__ == "__main__":
    main()
