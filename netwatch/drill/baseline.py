#!/usr/bin/env python3
"""24-hour two-host baseline of pft-netwatch, and the alert thresholds checked against it.

  python3 -u netwatch/drill/baseline.py fetch --prom URL --start EPOCH --hours 24 --out DATA.json
      read-only: one query_range per metric below from the live Prometheus (raw counters/gauges, step 300 s = one
      sample per collector run) for every host/netns/container, saved verbatim (the "data" of each response)
  python3 -u netwatch/drill/baseline.py report DATA.json [--json OUT.json]
      offline, from the saved file only: per namespace the 5-min and 30-min retransmit ratio (min / median / p99 /
      max, 30-min windows only at the rule's >= 1 segment/s guard), ListenOverflows / ListenDrops increase,
      TCPMemoryPressures / TCPAbortOnMemory increase, orphan and TIME-WAIT sockets (median / max), interface drops
      and errors (increase, rx/tx, all interfaces), kernel TCP memory against tcp_mem's pressure level, sample
      coverage; then each alert threshold of ../../alerts/netwatch.rules.yml against the observed maximum.
Counter increases skip a negative step (a counter reset: container re-created) the way increase() does.
Exit: 0 report written and every threshold has >= 2x headroom over the 24 h maximum (or the observed value is 0),
1 a threshold is within 2x of (or below) what was observed, 2 bad input.
"""

import argparse
import itertools
import json
import sys
import urllib.parse
import urllib.request

STEP = 300
QUERIES = {
    "tcp": 'pft_netwatch_tcp_total{counter=~"RetransSegs|OutSegs"}',
    "tcpext": 'pft_netwatch_tcpext_total{counter=~"ListenOverflows|ListenDrops|TCPMemoryPressures|TCPAbortOnMemory"}',
    "sockstat": 'pft_netwatch_sockstat_tcp{state=~"orphan|tw|inuse"}',
    "iface": 'pft_netwatch_iface_total{counter=~"drop|errs"}',
    "mem": "pft_netwatch_tcp_mem_pages",
    "memlimit": 'pft_netwatch_tcp_mem_limit_pages{level="pressure"}',
    "netns_up": "pft_netwatch_netns_up",
    "ts": "pft_netwatch_collect_timestamp_seconds",
}
# thresholds of ../../alerts/netwatch.rules.yml (the report checks them against the data; the rules are the source)
THRESH = {
    "PFTNetListenOverflow": ("ListenOverflows increase in 10 min", 0),
    "PFTNetRetransHigh": ("30-min retransmit ratio at >= 1 segment/s", 0.02),
    "PFTNetOrphanOrMemPressure/orphan": ("orphaned TCP sockets", 64),
    "PFTNetOrphanOrMemPressure/events": ("TCPMemoryPressures + TCPAbortOnMemory increase in 15 min", 0),
    "PFTNetOrphanOrMemPressure/tcp_mem": ("TCP memory / tcp_mem pressure level", 0.8),
}


def fetch(prom, start, hours, out):
    end = start + int(hours * 3600)
    doc = {"prom_query_step": STEP, "start": start, "end": end, "queries": QUERIES, "data": {}}
    for k, q in QUERIES.items():
        qs = urllib.parse.urlencode({"query": q, "start": start, "end": end, "step": STEP})
        with urllib.request.urlopen(f"{prom}/api/v1/query_range?{qs}", timeout=60) as r:
            body = json.load(r)
        if body.get("status") != "success":
            print(f"query {k} failed: {body.get('error')}", file=sys.stderr)
            return 2
        doc["data"][k] = body["data"]["result"]
        print(f"fetched {k}: {len(body['data']['result'])} series")
    with open(out, "w") as fh:
        json.dump(doc, fh, sort_keys=True, separators=(",", ":"))
        fh.write("\n")
    print(f"wrote {out} ({start} .. {end}, step {STEP} s)")
    return 0


def key(m):
    return (m.get("host", ""), m.get("netns", ""), m.get("container", ""))


def pts(series):
    return [(int(float(t)), float(v)) for t, v in series["values"]]


def steps(p):
    """[(t, delta)] for consecutive samples; a negative delta (reset) counts as the new value, like increase()."""
    return [(t1, (v1 - v0) if v1 >= v0 else v1) for (_, v0), (t1, v1) in itertools.pairwise(p)]


def pct(xs, q):
    if not xs:
        return None
    s = sorted(xs)
    return s[min(len(s) - 1, max(0, round(q * len(s) + 0.5) - 1))]


def summary(xs):
    return {"n": len(xs), "min": pct(xs, 0), "median": pct(xs, 0.5), "p99": pct(xs, 0.99), "max": pct(xs, 1)}


def window_max(st, n):
    """max over sliding windows of n consecutive steps of the summed delta"""
    best = 0.0
    for i in range(len(st)):
        best = max(best, sum(d for _, d in st[max(0, i - n + 1) : i + 1]))
    return best


def analyse(doc):
    d = doc["data"]
    spaces = {}

    def sp(m):
        return spaces.setdefault(key(m), {"counters": {}, "sock": {}, "iface": {}})

    for s in d["tcp"] + d["tcpext"]:
        sp(s["metric"])["counters"][s["metric"]["counter"]] = pts(s)
    for s in d["sockstat"]:
        sp(s["metric"])["sock"][s["metric"]["state"]] = [v for _, v in pts(s)]
    for s in d["iface"]:
        m = s["metric"]
        sp(m)["iface"].setdefault(f"{m['dir']} {m['counter']}", 0.0)
        sp(m)["iface"][f"{m['dir']} {m['counter']}"] += sum(x for _, x in steps(pts(s)))
    rows = []
    for k in sorted(spaces):
        c = spaces[k]["counters"]
        if "RetransSegs" not in c or "OutSegs" not in c:
            continue
        rt, ot = dict(steps(c["RetransSegs"])), dict(steps(c["OutSegs"]))
        ts = sorted(set(rt) & set(ot))
        r5 = [rt[t] / ot[t] for t in ts if ot[t] > 0]
        r30, guarded = [], []
        for i in range(5, len(ts)):
            w = ts[i - 5 : i + 1]
            if w[-1] - w[0] != 5 * STEP:
                continue  # a gap: not a full 30-min window
            o = sum(ot[t] for t in w)
            if o > 0:
                r30.append(sum(rt[t] for t in w) / o)
                if o / 1800 >= 1:
                    guarded.append(sum(rt[t] for t in w) / o)
        inc = {n: sum(x for _, x in steps(c[n])) for n in c if n not in ("RetransSegs", "OutSegs")}
        ev15 = 0.0
        if "TCPMemoryPressures" in c and "TCPAbortOnMemory" in c:
            ev15 = window_max(steps(c["TCPMemoryPressures"]), 3) + window_max(steps(c["TCPAbortOnMemory"]), 3)
        sock = spaces[k]["sock"]
        rows.append(
            {
                "host": k[0],
                "netns": k[1],
                "container": k[2],
                "samples": len(c["OutSegs"]),
                "out_segs_per_s": sum(ot.values()) / max(1, ts[-1] - ts[0]) if ts else 0,
                "retrans_ratio_5m": summary(r5),
                "retrans_ratio_30m": summary(r30),
                "retrans_ratio_30m_guarded": summary(guarded),
                "retrans_ratio_window": (sum(rt.values()) / sum(ot.values())) if sum(ot.values()) else None,
                "increase": inc,
                "overflows_max_10m": window_max(steps(c["ListenOverflows"]), 2) if "ListenOverflows" in c else None,
                "mem_events_max_15m": ev15,
                "orphan": summary(sock.get("orphan", [])),
                "tw": summary(sock.get("tw", [])),
                "inuse": summary(sock.get("inuse", [])),
                "iface": spaces[k]["iface"],
            }
        )
    mem = {key(s["metric"]): pts(s) for s in d["mem"]}
    lim = {key(s["metric"]): pts(s) for s in d["memlimit"]}
    memr = {}
    for k, p in mem.items():
        lv = dict(lim.get(k, []))
        xs = [v / lv[t] for t, v in p if lv.get(t)]
        memr[k[0]] = {
            "pages": summary([v for _, v in p]),
            "ratio": summary(xs),
            "pressure_pages": max(lv.values(), default=None),
        }
    down = [
        {
            "host": key(s["metric"])[0],
            "netns": key(s["metric"])[1],
            "container": key(s["metric"])[2],
            "reason": s["metric"].get("reason"),
            "samples_0": sum(1 for _, v in pts(s) if v == 0),
        }
        for s in d["netns_up"]
        if any(v == 0 for _, v in pts(s))
    ]
    ts_n = {s["metric"].get("host"): len(s["values"]) for s in d["ts"]}
    expected = (doc["end"] - doc["start"]) // STEP + 1
    return rows, memr, down, ts_n, expected


def fmt(x, nd=5):
    if x is None:
        return "-"
    if isinstance(x, float) and not x.is_integer():
        return f"{x:.{nd}f}"
    return str(int(x))


def thresholds(rows, memr):
    obs = {
        "PFTNetListenOverflow": max((r["overflows_max_10m"] or 0) for r in rows),
        "PFTNetRetransHigh": max((r["retrans_ratio_30m_guarded"]["max"] or 0) for r in rows),
        "PFTNetOrphanOrMemPressure/orphan": max((r["orphan"]["max"] or 0) for r in rows),
        "PFTNetOrphanOrMemPressure/events": max(r["mem_events_max_15m"] for r in rows),
        "PFTNetOrphanOrMemPressure/tcp_mem": max((m["ratio"]["max"] or 0) for m in memr.values()),
    }
    out = []
    for name, (what, th) in THRESH.items():
        o = obs[name]
        if o == 0:
            verdict = "ok (observed 0)"
        elif th == 0 or o > th / 2:
            verdict = "TIGHT"
        else:
            verdict = f"ok ({th / o:.0f}x headroom)"
        out.append({"rule": name, "what": what, "threshold": th, "observed_max_24h": o, "verdict": verdict})
    return out


def report(path, json_out):
    try:
        with open(path) as fh:
            doc = json.load(fh)
        rows, memr, down, ts_n, expected = analyse(doc)
    except (OSError, ValueError, KeyError) as e:
        print(f"bad input: {e}", file=sys.stderr)
        return 2
    print(
        f"window {doc['start']} .. {doc['end']} ({(doc['end'] - doc['start']) / 3600:.1f} h, step {STEP} s, "
        f"{expected} sample slots)"
    )
    print("collector runs seen per host: " + ", ".join(f"{h} {n}/{expected}" for h, n in sorted(ts_n.items())))
    print("namespace not readable (netns_up 0): " + ("none" if not down else json.dumps(down)))
    print()
    print(
        "| host | netns | container | out seg/s | retrans 5m median / p99 / max | retrans 30m (>= 1 seg/s) median / p99 / max"
        " | 24 h ratio | ListenOverflows | ListenDrops | mem events | orphan max | tw median / max | drops rx / tx | errs rx / tx |"
    )
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        a, b, i, inc = r["retrans_ratio_5m"], r["retrans_ratio_30m_guarded"], r["iface"], r["increase"]
        print(
            f"| {r['host']} | {r['netns']} | {r['container'] or '-'} | {r['out_segs_per_s']:.1f} | "
            f"{fmt(a['median'])} / {fmt(a['p99'])} / {fmt(a['max'])} | "
            f"{fmt(b['median'])} / {fmt(b['p99'])} / {fmt(b['max'])} (n={b['n']}) | {fmt(r['retrans_ratio_window'])} | "
            f"{fmt(inc.get('ListenOverflows'))} | {fmt(inc.get('ListenDrops'))} | "
            f"{fmt(inc.get('TCPMemoryPressures', 0) + inc.get('TCPAbortOnMemory', 0))} | {fmt(r['orphan']['max'])} | "
            f"{fmt(r['tw']['median'])} / {fmt(r['tw']['max'])} | {fmt(i.get('rx drop', 0))} / {fmt(i.get('tx drop', 0))} | "
            f"{fmt(i.get('rx errs', 0))} / {fmt(i.get('tx errs', 0))} |"
        )
    print()
    for h, m in sorted(memr.items()):
        print(
            f"{h}: kernel TCP memory pages median {fmt(m['pages']['median'])} max {fmt(m['pages']['max'])} of pressure "
            f"{fmt(m['pressure_pages'])} -> ratio max {fmt(m['ratio']['max'], 6)}"
        )
    print()
    th = thresholds(rows, memr)
    print("| rule | measure | threshold | observed max (24 h) | verdict |")
    print("|---|---|---|---|---|")
    for t in th:
        print(f"| {t['rule']} | {t['what']} | {t['threshold']} | {fmt(t['observed_max_24h'], 6)} | {t['verdict']} |")
    tight = [t for t in th if t["verdict"] == "TIGHT"]
    print()
    print(f"RESULT: {len(rows)} namespaces, {len(th)} thresholds, {len(tight)} tight -> exit {1 if tight else 0}")
    if json_out:
        with open(json_out, "w") as fh:
            json.dump(
                {
                    "namespaces": rows,
                    "tcp_mem": memr,
                    "netns_down": down,
                    "collector_runs": ts_n,
                    "expected_slots": expected,
                    "thresholds": th,
                },
                fh,
                indent=1,
                sort_keys=True,
            )
            fh.write("\n")
    return 1 if tight else 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("--prom", default="http://127.0.0.1:9090")
    f.add_argument("--start", type=int, required=True)
    f.add_argument("--hours", type=float, default=24)
    f.add_argument("--out", required=True)
    r = sub.add_parser("report")
    r.add_argument("data")
    r.add_argument("--json")
    a = p.parse_args(argv)
    if a.cmd == "fetch":
        return fetch(a.prom.rstrip("/"), a.start - a.start % STEP, a.hours, a.out)
    return report(a.data, a.json)


if __name__ == "__main__":
    sys.exit(main())
