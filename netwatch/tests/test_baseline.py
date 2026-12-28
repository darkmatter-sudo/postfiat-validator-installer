#!/usr/bin/env python3
"""Offline tests for drill/baseline.py report on a synthetic query_range document (no Prometheus).
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider netwatch/tests
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "drill"))
import baseline

T0 = 1798000200  # multiple of 300
N = 13  # samples: 12 five-minute steps = one hour


def ser(metric, vals):
    return {"metric": metric, "values": [[T0 + i * 300, str(v)] for i, v in enumerate(vals)]}


def lab(netns, container="", **kw):
    return {"host": "validator", "netns": netns, "container": container, **kw}


def doc(out_step=3000, retrans_step=30, overflow_at=None, reset_at=None, orphan=0, mem_pages=50):
    data = {k: [] for k in baseline.QUERIES}
    for ns, c in (("host", ""), ("container", "postfiatd")):
        out = [i * out_step for i in range(N)]
        rt = [i * retrans_step for i in range(N)]
        if ns == "container" and reset_at is not None:  # container re-created: counters restart near 0
            out = out[:reset_at] + [i * out_step for i in range(N - reset_at)]
            rt = rt[:reset_at] + [i * retrans_step for i in range(N - reset_at)]
        data["tcp"] += [ser(lab(ns, c, counter="OutSegs"), out), ser(lab(ns, c, counter="RetransSegs"), rt)]
        ovf = [0] * N
        if ns == "container" and overflow_at is not None:
            ovf = [0] * overflow_at + [7] * (N - overflow_at)
        data["tcpext"] += [ser(lab(ns, c, counter="ListenOverflows"), ovf)]
        for k in ("ListenDrops", "TCPMemoryPressures", "TCPAbortOnMemory"):
            data["tcpext"].append(ser(lab(ns, c, counter=k), [0] * N))
        data["sockstat"] += [
            ser(lab(ns, c, state="orphan"), [orphan] * N),
            ser(lab(ns, c, state="tw"), list(range(N))),
            ser(lab(ns, c, state="inuse"), [10] * N),
        ]
        data["iface"] += [
            ser(lab(ns, c, iface="eth0", dir="rx", counter="drop"), [i // 4 for i in range(N)]),
            ser(lab(ns, c, iface="eth0", dir="tx", counter="drop"), [0] * N),
        ]
        data["netns_up"].append(ser(lab(ns, c, reason="ok"), [1] * N))
    data["mem"] = [ser(lab("host"), [mem_pages] * N)]
    data["memlimit"] = [ser(lab("host", level="pressure"), [1000] * N)]
    data["ts"] = [ser({"host": "validator"}, [T0 + i * 300 for i in range(N)])]
    return {"start": T0, "end": T0 + (N - 1) * 300, "prom_query_step": 300, "queries": baseline.QUERIES, "data": data}


def run(tmp_path, d, capsys):
    p = tmp_path / "data.json"
    p.write_text(json.dumps(d))
    j = tmp_path / "out.json"
    rc = baseline.report(str(p), str(j))
    return rc, capsys.readouterr().out, json.loads(j.read_text())


def ns(out, netns):
    return next(r for r in out["namespaces"] if r["netns"] == netns)


def test_quiet_baseline_passes_with_headroom(tmp_path, capsys):
    rc, text, out = run(tmp_path, doc(), capsys)
    assert rc == 0
    h = ns(out, "host")
    # 30 retransmits per 3000 segments = 1 %; 3000 per 300 s = 10 seg/s, so every full 30-min window counts
    assert h["retrans_ratio_5m"]["max"] == 0.01 and h["retrans_ratio_30m_guarded"]["n"] == 7
    assert h["iface"]["rx drop"] == 3 and h["tw"]["max"] == 12
    assert "RESULT: 2 namespaces, 5 thresholds, 0 tight -> exit 0" in text
    assert "validator 13/13" in text


def test_retransmit_ratio_within_2x_is_tight(tmp_path, capsys):
    rc, _, out = run(tmp_path, doc(retrans_step=45), capsys)  # 1.5 % > half of 2 %
    assert rc == 1
    assert [t["rule"] for t in out["thresholds"] if t["verdict"] == "TIGHT"] == ["PFTNetRetransHigh"]


def test_guard_drops_low_traffic_windows(tmp_path, capsys):
    # 300 segments per 5 min = 1 seg/s exactly over 30 min (1800): kept; 299 -> below the guard, dropped
    _, _, out = run(tmp_path, doc(out_step=300, retrans_step=3), capsys)
    assert ns(out, "host")["retrans_ratio_30m_guarded"]["n"] == 7
    _, _, out = run(tmp_path, doc(out_step=299, retrans_step=3), capsys)
    assert ns(out, "host")["retrans_ratio_30m_guarded"]["n"] == 0
    assert ns(out, "host")["retrans_ratio_30m"]["n"] == 7


def test_any_overflow_is_tight(tmp_path, capsys):
    rc, _, out = run(tmp_path, doc(overflow_at=6), capsys)
    assert rc == 1
    assert ns(out, "container")["increase"]["ListenOverflows"] == 7
    assert ns(out, "host")["increase"]["ListenOverflows"] == 0


def test_counter_reset_is_not_a_negative_or_huge_step(tmp_path, capsys):
    _, _, out = run(tmp_path, doc(reset_at=6), capsys)
    c = ns(out, "container")
    assert c["retrans_ratio_5m"]["min"] == 0.01 and c["retrans_ratio_5m"]["max"] == 0.01
    assert c["retrans_ratio_5m"]["n"] == 11  # the reset step has OutSegs delta 0 (new value 0): skipped


def test_orphans_and_tcp_mem(tmp_path, capsys):
    rc, _, out = run(tmp_path, doc(orphan=40, mem_pages=500), capsys)  # 40 > 64/2, 0.5 > 0.8/2
    assert rc == 1
    tight = {t["rule"] for t in out["thresholds"] if t["verdict"] == "TIGHT"}
    assert tight == {"PFTNetOrphanOrMemPressure/orphan", "PFTNetOrphanOrMemPressure/tcp_mem"}


def test_bad_input(tmp_path, capsys):
    p = tmp_path / "bad.json"
    p.write_text("{}")
    assert baseline.report(str(p), None) == 2
