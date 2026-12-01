"""Tests for pft-memtrend.py: slope, epochs, forecast states, textfile, CLI, real-sample fixtures.

No test reaches the network: the live path is exercised against a stub Prometheus on 127.0.0.1 (port 0) or a closed
loopback port. Fixtures are real samples cut from the 2026-11-15..12-01 export by make_fixtures.py.
"""

import importlib.util
import json
import math
import os
import re
import socket
import subprocess
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "..", "pft-memtrend.py")
ALERTS = os.path.join(HERE, "..", "..", "alerts")
FIX = os.path.join(HERE, "fixtures")
spec = importlib.util.spec_from_file_location("memtrend", TOOL)
mt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mt)

MiB = 2**20
H = 3600


def line(t0, n, step, y0, slope):
    return [(t0 + i * step, y0 + slope * i * step) for i in range(n)]


def up_from(anon, boot):
    return {t: float(t - boot) for t, _ in anon}


# ---------------------------------------------------------------- Theil-Sen


def test_median_odd_even():
    assert mt.median([3, 1, 2]) == 2
    assert mt.median([4, 1, 3, 2]) == 2.5
    with pytest.raises(ValueError):
        mt.median([])


def test_theil_sen_exact_on_a_line():
    s, b = mt.theil_sen(line(0, 50, 300, 1000.0, 2.0))
    assert s == pytest.approx(2.0) and b == pytest.approx(1000.0)


def test_theil_sen_ignores_cache_flush_outliers_least_squares_does_not():
    pts = line(0, 100, 300, 1e9, 1000.0)
    for i in (85, 92, 99):  # three samples 500 MiB low (a flush) near the end, where least squares has leverage
        pts[i] = (pts[i][0], pts[i][1] - 500 * MiB)
    s, _ = mt.theil_sen(pts)
    assert s == pytest.approx(1000.0)
    # control: the least-squares fit is pulled away by the same outliers
    t0 = pts[-1][0]
    ols = mt.ols_predict(pts, t0 + 1) - mt.ols_predict(pts, t0)
    assert abs(ols - 1000.0) > 100


def test_theil_sen_needs_two_times():
    with pytest.raises(ValueError):
        mt.theil_sen([(5, 1.0), (5, 2.0)])


# ---------------------------------------------------------------- epochs


def test_epochs_split_where_uptime_decreases():
    a = line(0, 10, 300, 1e9, 0)
    up = {t: float(t + 5000) for t, _ in a[:5]}
    up.update({t: float(t - a[5][0] + 30) for t, _ in a[5:]})  # restart 30 s before sample 5
    ep = mt.epochs(a, up)
    assert [len(e) for e in ep] == [5, 5]


def test_epochs_stale_gauge_repeating_its_value_does_not_split():
    a = line(0, 10, 60, 1e9, 0)
    up = {t: float(t + 5000) for t, _ in a}
    for t, _ in a[3:6]:
        up[t] = up[a[3][0]]  # gauge stuck for 3 samples: boot moves later by up to 120 s
    assert len(mt.epochs(a, up)) == 1


def test_epochs_split_on_boot_jump_hidden_in_a_gap():
    a = [(0, 1.0), (300, 1.0), (7500, 1.0), (7800, 1.0)]
    up = {0: 1000.0, 300: 1300.0, 7500: 5000.0, 7800: 5300.0}  # restart during a 2 h gap; uptime still went up
    ep = mt.epochs(a, up)
    assert [len(e) for e in ep] == [2, 2]
    # control: the same gap without a restart is one epoch
    up2 = {t: t + 1000.0 for t in up}
    assert len(mt.epochs(a, up2)) == 1


def test_epochs_split_on_restarts_closer_than_tol():
    a = line(0, 12, 60, 1.0, 0)  # a restart loop: new boots 4 min apart (boot moves by 240 s < EPOCH_TOL)
    up = {t: float(t - (i // 4) * 240 + 5) for i, (t, _) in enumerate(a)}
    assert [len(e) for e in mt.epochs(a, up)] == [4, 4, 4]


def test_epochs_skip_samples_without_uptime():
    a = line(0, 6, 300, 1.0, 0)
    up = {t: t + 100.0 for t, _ in a if t != 600}
    ep = mt.epochs(a, up)
    assert len(ep) == 1 and [t for t, _, _ in ep[0]] == [0, 300, 900, 1200, 1500]


# ---------------------------------------------------------------- forecast states


def mk(hours=24, slope_mib_h=10.0, y0=1000 * MiB, step=300, boot=None):
    n = int(hours * H / step) + 1
    a = line(0, n, step, y0, slope_mib_h * MiB / H)
    now = a[-1][0]
    return a, up_from(a, -1000 if boot is None else boot), now


def test_forecast_ok_hours_to_limit():
    a, up, now = mk(slope_mib_h=10.0)
    lim = a[-1][1] + 480 * MiB
    r = mt.forecast(a, up, lim, now)
    assert r["state"] == "ok" and r["n"] == 289 and r["span"] == 24 * H
    assert r["slope"] == pytest.approx(10 * MiB / H)
    assert r["hours"] == pytest.approx(48.0)


def test_forecast_not_growing_is_inf_and_shrinking_too():
    a, up, now = mk(slope_mib_h=0.0)
    assert mt.forecast(a, up, 4096 * MiB, now)["hours"] == math.inf
    a, up, now = mk(slope_mib_h=-5.0)
    assert mt.forecast(a, up, 4096 * MiB, now)["hours"] == math.inf


def test_forecast_at_or_over_limit_is_zero():
    a, up, now = mk(slope_mib_h=10.0)
    assert mt.forecast(a, up, a[-1][1] - MiB, now)["hours"] == 0.0


def test_forecast_uses_only_the_window():
    a, up, now = mk(hours=48, slope_mib_h=10.0)
    a = [(t, v if t > 24 * H else v * 3) for t, v in a]  # older day: different level and slope
    r = mt.forecast(a, up, a[-1][1] + 240 * MiB, now)
    assert r["n"] == 289 and r["hours"] == pytest.approx(24.0)


def test_forecast_insufficient_after_restart_ignores_previous_epoch():
    a1 = line(0, 200, 300, 1500 * MiB, 50 * MiB / H)  # steep pre-restart growth
    a2 = line(a1[-1][0] + 300, 60, 300, 400 * MiB, 1 * MiB / H)  # 5 h of new epoch
    a = a1 + a2
    up = {**up_from(a1, -1000), **up_from(a2, a2[0][0] - 10)}
    now = a[-1][0]
    r = mt.forecast(a, up, 2304 * MiB, now)
    assert r["state"] == "insufficient" and r["hours"] is None and r["n"] == 60
    assert r["boot"] == a2[0][0] - 10
    # 7 h later the new epoch alone is fitted: slope 1 MiB/h, not 50
    a3 = line(a2[-1][0] + 300, 84, 300, a2[-1][1] + MiB / 12, 1 * MiB / H)
    up.update(up_from(a3, a2[0][0] - 10))
    r = mt.forecast(a + a3, up, 2304 * MiB, a3[-1][0])
    assert r["state"] == "ok" and r["slope"] == pytest.approx(MiB / H)


def test_forecast_insufficient_by_sample_count():
    a = [(0, 1.0), (7 * H, 2.0)]
    r = mt.forecast(a, up_from(a, -10), 10.0, 7 * H)
    assert r["state"] == "insufficient" and r["span"] == 7 * H and r["n"] == 2


def test_forecast_stale_nolimit_error():
    a, up, now = mk()
    assert mt.forecast(a, up, 4096 * MiB, now + mt.STALE_S + 1)["state"] == "stale"
    assert mt.forecast(a, up, 4096 * MiB, now + mt.STALE_S)["state"] == "ok"
    assert mt.forecast(a, up, None, now)["state"] == "nolimit"
    assert mt.forecast(a, up, 0.0, now)["state"] == "nolimit"
    r = mt.forecast([], {}, 4096 * MiB, now)
    assert r["state"] == "error" and r["anon"] is None


# ---------------------------------------------------------------- textfile


def parse_prom(text):
    out = {}
    for ln in text.splitlines():
        if ln and not ln.startswith("#"):
            k, v = ln.rsplit(" ", 1)
            out[k] = v
    return out


def test_render_one_hot_and_forecast_only_when_ok():
    a, up, now = mk()
    res = {"x": mt.forecast(a, up, a[-1][1] + 480 * MiB, now), "y": mt.forecast(a[:10], up, 4096 * MiB, a[9][0])}
    m = parse_prom(mt.render(res, True, 1234))
    assert m["pft_memtrend_up"] == "1" and m["pft_memtrend_write_timestamp_seconds"] == "1234"
    for c, want in (("x", "ok"), ("y", "insufficient")):
        hot = [s for s in mt.STATES if m[f'pft_memtrend_state{{container="{c}",state="{s}"}}'] == "1"]
        assert hot == [want]
    assert float(m['pft_memtrend_hours_to_limit{container="x"}']) == pytest.approx(48.0)
    assert 'pft_memtrend_hours_to_limit{container="y"}' not in m
    assert 'pft_memtrend_anon_slope_bytes_per_second{container="y"}' not in m
    assert 'pft_memtrend_fit_samples{container="y"}' in m


def test_render_inf_and_up0():
    a, up, now = mk(slope_mib_h=0)
    m = parse_prom(mt.render({"z": mt.forecast(a, up, 4096 * MiB, now)}, False, 1))
    assert m['pft_memtrend_hours_to_limit{container="z"}'] == "+Inf" and m["pft_memtrend_up"] == "0"


# ---------------------------------------------------------------- real-sample fixtures


def test_fixture_restart_1124_current_epoch_and_warmup():
    h = mt.load_history(os.path.join(FIX, "restart-1124"))
    for c, last_restart_after, last_restart_before in (
        ("postfiatd", 1795478400 + 16 * H, 1795478400 + 16 * H + 600),  # 11-24 16:08..16:10Z
        ("postfiatd-sentry", 1795478400 + 16 * H, 1795478400 + 16 * H + 420),  # 11-24 16:05..16:07Z
    ):
        anon = sorted(h["anon"][c].items())
        mx = h["max"][c]
        ep = mt.epochs(anon, h["uptime"][c])
        assert len(ep) >= 3, c  # several restarts on 11-24 in both containers
        assert last_restart_after - 300 <= ep[-1][0][2] <= last_restart_before, c
        t_warm = 1795478400 + 20 * H  # 11-24T20:00Z: ~4 h into the epoch
        r = mt.forecast([x for x in anon if x[0] <= t_warm], h["uptime"][c], mx[t_warm], t_warm)
        assert r["state"] == "insufficient", c
        t_ok = 1795478400 + 23 * H  # 11-24T23:00Z: ~7 h
        r = mt.forecast([x for x in anon if x[0] <= t_ok], h["uptime"][c], mx[t_ok], t_ok)
        assert r["state"] == "ok" and r["span"] < 8 * H and r["hours"] > 48, (c, r)


def test_fixture_oldrule_1120_replay_matches_recorded_alerts():
    h = mt.load_history(os.path.join(FIX, "oldrule-1120"))
    res = mt.backtest(h, 1795158000, 1795204800, ("postfiatd",))["postfiatd"]
    assert res["old_recorded"]["count"] == 2
    assert res["old_replayed"]["intervals"] == res["old_recorded"]["intervals"]
    assert res["old_retuned"]["count"] == 0
    assert res["new_to_limit"]["count"] == 0 and res["new_soon"]["count"] == 0


def test_old_rule_needs_the_50_percent_floor_and_up():
    # 100 MB + 3 MB/min with a 1000 MB limit predicts past the limit within 6 h from the first hour on, but stays
    # below 50% until minute 134 (the startup-ramp control in ../alerts/resources.tests.yml)
    cur = [(t, 100e6 + 3e6 * t / 60) for t in range(0, 180 * 60, 60)]
    mx = {t: 1000e6 for t, _ in cur}
    times = [t for t, _ in cur if t >= 3600]
    rs = mt.old_rule_runs(cur, mx, {t: 1.0 for t in mx}, times, 60)
    assert len(rs) == 1 and rs[0][0] == 134 * 60
    assert mt.old_rule_runs(cur, mx, {t: 0.0 for t in mx}, times, 60) == []


def test_firings_for_semantics():
    assert mt.firings([(0, 1800), (100, 2000)], 1800) == [(1900, 2000)]
    assert mt.runs([0, 60, 120, 180], [True, True, False, True], 60) == [(0, 120), (180, 240)]


# ---------------------------------------------------------------- rule files agree with the backtest constants


def test_backtest_constants_match_rule_files():
    with open(os.path.join(ALERTS, "memtrend.rules.yml")) as f:
        y = f.read()

    def rule(name):
        m = re.search(rf"- alert: {name}\n\s+expr: (.*?)\n\s+for: (\w+)", y, re.DOTALL)
        return m.group(1).strip(), m.group(2)

    assert rule("PFTMemoryAnonToLimit") == (f"pft_memtrend_hours_to_limit < {mt.RULE_TO_LIMIT_H:.0f}", "1h")
    assert mt.RULE_TO_LIMIT_FOR == 3600
    assert rule("PFTMemoryAnonToLimitSoon") == (f"pft_memtrend_hours_to_limit < {mt.RULE_SOON_H:.0f}", "15m")
    assert mt.RULE_SOON_FOR == 900
    with open(os.path.join(ALERTS, "resources.rules.yml")) as f:
        r = f.read()
    blk = r[r.index("- alert: PFTMemoryGrowthToLimit") : r.index("- alert: PFTContainerOOMKill")]
    assert 'predict_linear(pft_resources_memory_stat_bytes{item="anon"}[1h], 6 * 3600)' in blk
    assert "> 0.50" in blk and "for: 30m" in blk and "memory_current" not in blk
    assert (mt.OLD_RANGE, mt.OLD_AHEAD, mt.OLD_FRAC, mt.OLD_FOR) == (3600, 6 * 3600, 0.50, 1800)


# ---------------------------------------------------------------- live path against a loopback stub


@pytest.mark.parametrize(
    "url", ["http://10.0.0.1:9090", "https://127.0.0.1:9090", "http://example.com:9090", "http://127.0.0.2:9090"]
)
def test_refuses_non_loopback_prometheus(url, tmp_path):
    with pytest.raises(SystemExit) as e:
        mt.main(["run", "--prom", url, "--textfile", str(tmp_path / "x.prom")])
    assert "refusing non-loopback" in str(e.value)
    assert not (tmp_path / "x.prom").exists()


def stub_server(h):
    """Serve query_range / query from a loaded history (only the three queries pft-memtrend sends)."""
    names = {mt.Q_ANON: "anon", mt.Q_UPTIME: "uptime", mt.Q_MAX: "max"}
    seen = []

    class S(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            u = urllib.parse.urlsplit(self.path)
            q = dict(urllib.parse.parse_qsl(u.query))
            seen.append((u.path, q["query"]))
            data = h[names[q["query"]]]
            res = []
            for c, d in data.items():
                if u.path == "/api/v1/query_range":
                    a, b, st = int(q["start"]), int(q["end"]), int(q["step"])
                    vals = [[t, str(v)] for t, v in sorted(d.items()) if a <= t <= b and (t - a) % st == 0]
                    res.append({"metric": {"container": c}, "values": vals})
                else:
                    t = int(q["time"])
                    res.append({"metric": {"container": c}, "value": [t, str(d[t])]})
            body = json.dumps({"status": "success", "data": {"resultType": "matrix", "result": res}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)

    srv = HTTPServer(("127.0.0.1", 0), S)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, seen


def test_run_against_stub_prometheus_writes_ok_textfile(tmp_path, monkeypatch, capsys):
    h = mt.load_history(os.path.join(FIX, "restart-1124"))
    srv, seen = stub_server(h)
    now = 1795629600  # 11-25T18:00Z, last fixture sample: both epochs ~26 h old
    monkeypatch.setattr(mt.time, "time", lambda: now + 17)
    tf = tmp_path / "pft_memtrend.prom"
    try:
        rc = mt.main(["run", "--prom", f"http://127.0.0.1:{srv.server_port}", "--textfile", str(tf)])
    finally:
        srv.shutdown()
    assert rc == 0
    m = parse_prom(tf.read_text())
    assert m["pft_memtrend_up"] == "1"
    for c in ("postfiatd", "postfiatd-sentry"):
        assert m[f'pft_memtrend_state{{container="{c}",state="ok"}}'] == "1"
        assert 0 < float(m[f'pft_memtrend_hours_to_limit{{container="{c}"}}']) < math.inf
        assert m[f'pft_memtrend_fit_samples{{container="{c}"}}'] == "289"
    assert sorted(seen) == sorted(
        [("/api/v1/query_range", mt.Q_ANON), ("/api/v1/query_range", mt.Q_UPTIME), ("/api/v1/query", mt.Q_MAX)]
    )
    assert "state=ok" in capsys.readouterr().out


def test_run_with_prometheus_unreachable_writes_up0_and_exits_1(tmp_path):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()  # nothing listens there now
    tf = tmp_path / "pft_memtrend.prom"
    assert mt.main(["run", "--prom", f"http://127.0.0.1:{port}", "--textfile", str(tf)]) == 1
    m = parse_prom(tf.read_text())
    assert m["pft_memtrend_up"] == "0" and not any(k.startswith("pft_memtrend_state") for k in m)


def test_history_errors_exit_3(tmp_path):
    with pytest.raises(SystemExit) as e:
        mt.load_history(str(tmp_path / "missing"))
    assert e.value.code == 3
    (tmp_path / "anon-1.json").write_text(json.dumps({"status": "error", "data": {}}))
    with pytest.raises(SystemExit) as e:
        mt.load_history(str(tmp_path))
    assert e.value.code == 3
    empty = tmp_path / "e"
    empty.mkdir()
    with pytest.raises(SystemExit) as e:
        mt.load_history(str(empty))
    assert e.value.code == 3


def test_history_loads_gzip_export_same_as_plain_json(tmp_path):
    import gzip

    src = os.path.join(FIX, "oldrule-1120")
    for f in os.listdir(src):
        with open(os.path.join(src, f), "rb") as fh:
            (tmp_path / (f + ".gz")).write_bytes(gzip.compress(fh.read(), mtime=0))
    (tmp_path / "notes-1.json.gz").write_bytes(gzip.compress(b"{}"))  # unknown key: ignored
    assert mt.load_history(str(tmp_path)) == mt.load_history(src)


def test_cli_isolated_mode_version_and_offline_backtest():
    r = subprocess.run(
        [sys.executable, "-I", TOOL, "version"], check=False, capture_output=True, text=True, stdin=subprocess.DEVNULL
    )
    assert r.returncode == 0 and r.stdout.strip() == f"pft-memtrend {mt.VERSION}"
    r = subprocess.run(
        [sys.executable, "-I", TOOL, "backtest", "--history", os.path.join(FIX, "oldrule-1120"), "--containers",
         "postfiatd", "--start", "1795158000", "--json"],
        check=False, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120,
    )  # fmt: skip
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout)["postfiatd"]["old_replayed"]["count"] == 2
