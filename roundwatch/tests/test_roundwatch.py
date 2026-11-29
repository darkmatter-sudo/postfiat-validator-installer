"""Tests for roundwatch.py: interval math, histogram buckets, gaps, stalls, counter monotonicity,
state round-trip, maintenance flag rules, and an end-to-end run against a fake ledger stream."""

import base64
import hashlib
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
import roundwatch as rw

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def series(text):
    """{'name{labels}': float} for every sample line."""
    out = {}
    for ln in text.splitlines():
        if ln and not ln.startswith("#"):
            k, v = ln.rsplit(" ", 1)
            out[k] = float(v.replace("+Inf", "inf"))
    return out


def render(tr, **kw):
    args = {
        "container": "c1",
        "up": True,
        "now_t": 1000.0,
        "start_t": 900.0,
        "now_m": 50.0,
        "start_m": 0.0,
        "maint": False,
    }
    args.update(kw)
    return series(tr.render(**args))


L = 'container="c1"'


# ---- interval math
def test_interval_is_monotonic_difference_of_consecutive_ledgers():
    tr = rw.Tracker()
    tr.on_connect()
    assert tr.on_ledger(100, 10.0) is None  # first ledger: no interval
    assert tr.on_ledger(101, 13.25) == pytest.approx(3.25)
    assert tr.on_ledger(102, 16.0) == pytest.approx(2.75)
    assert tr.count == 2
    assert tr.sum == pytest.approx(6.0)


def test_no_interval_across_a_gap_or_a_reconnect():
    tr = rw.Tracker()
    tr.on_connect()
    tr.on_ledger(100, 0.0)
    assert tr.on_ledger(103, 9.0) is None  # skipped 101-102
    assert tr.gaps["stream_skip"] == 2
    tr.on_connect()
    assert tr.on_ledger(104, 12.0) is None  # first ledger after reconnect
    assert tr.gaps["reconnect"] == 0
    assert tr.on_ledger(105, 15.0) == pytest.approx(3.0)
    assert tr.count == 1
    assert tr.on_ledger(107, 21.0) is None  # a single skipped ledger (106) is a gap too, not a 6 s round
    assert tr.gaps["stream_skip"] == 3
    assert tr.count == 1


def test_reconnect_gap_and_restart_gap_reasons():
    tr = rw.Tracker()
    tr.on_connect()
    tr.on_ledger(10, 0.0)
    tr.on_connect()
    tr.on_ledger(15, 30.0)
    assert tr.gaps == {"stream_skip": 0, "reconnect": 4, "restart": 0}
    tr2 = rw.Tracker(tr.dump())
    tr2.on_connect()
    tr2.on_ledger(20, 1.0)
    assert tr2.gaps == {"stream_skip": 0, "reconnect": 4, "restart": 4}


def test_restart_gap_only_on_first_connection_of_new_process():
    tr = rw.Tracker({**rw.Tracker().dump(), "last_li": 50})
    tr.on_connect()
    tr.on_connect()  # first connection failed before any ledger
    tr.on_ledger(53, 0.0)
    assert tr.gaps["reconnect"] == 2
    assert tr.gaps["restart"] == 0


def test_duplicates_and_out_of_order_are_ignored_and_counted():
    tr = rw.Tracker()
    tr.on_connect()
    tr.on_ledger(100, 0.0)
    tr.on_ledger(101, 3.0)
    assert tr.on_ledger(101, 3.5) is None
    assert tr.on_ledger(99, 4.0) is None
    assert tr.c["duplicates"] == 2
    assert tr.c["ledgers"] == 2
    assert tr.on_ledger(102, 6.0) == pytest.approx(3.0)  # measured from 101's first arrival


def test_negative_interval_never_recorded():
    tr = rw.Tracker()
    tr.on_connect()
    tr.on_ledger(1, 5.0)
    assert tr.on_ledger(2, 4.0) is None
    assert tr.count == 0


# ---- histogram buckets and slow rounds
@pytest.mark.parametrize(
    "dt,le_first",
    [(0.5, "1.0"), (1.0, "1.0"), (3.0, "3.0"), (3.01, "3.25"), (4.5, "4.5"), (4.51, "5.0"), (61.0, "+Inf")],
    ids=["below-first", "on-first", "on-3", "just-above-3", "on-4.5", "above-4.5", "above-last"],
)
def test_bucket_boundaries_are_le_inclusive(dt, le_first):
    tr = rw.Tracker()
    tr.observe(dt)
    s = render(tr)
    for ub in rw.BUCKETS:
        want = 1 if dt <= ub else 0
        assert s[f'pft_roundwatch_interval_seconds_bucket{{{L},le="{rw.fmt(ub)}"}}'] == want, ub
    assert s[f'pft_roundwatch_interval_seconds_bucket{{{L},le="+Inf"}}'] == 1
    firsts = [k for k, v in s.items() if "_bucket" in k and v == 1]
    assert f'le="{le_first}"' in firsts[0]


def test_slow_round_threshold_inclusive():
    tr = rw.Tracker()
    for dt in (3.0, 4.49, 4.5, 5.4, 12.0):
        tr.observe(dt)
    assert tr.c["slow_rounds"] == 3


def test_histogram_from_recorded_stream_matches_hand_counts():
    # tests/fixtures/stream-sentry-200.ndjson: 200 consecutive ledgerClosed arrivals recorded on the sentry
    # (roundtime window 2026-11-29, fields li + monotonic m only).
    with open(os.path.join(HERE, "fixtures", "stream-sentry-200.ndjson")) as fh:
        rows = [json.loads(x) for x in fh]
    tr = rw.Tracker()
    tr.on_connect()
    dts = []
    for r in rows:
        d = tr.on_ledger(r["li"], r["m"])
        if d is not None:
            dts.append(d)
    assert tr.count == len(rows) - 1 == len(dts)
    for ub, n in zip(rw.BUCKETS, tr.hist):
        assert n == sum(1 for d in dts if d <= ub)
    assert tr.sum == pytest.approx(rows[-1]["m"] - rows[0]["m"])
    assert tr.c["slow_rounds"] == sum(1 for d in dts if d >= 4.5)
    # hand counts (awk over the fixture's m column, independent of this code): 199 rounds, one slow
    # round (ledger 8464501, 5.428 s = the slowest sentry round in roundtime/REPORT.md), sum 601.455535 s
    assert tr.hist == [1, 1, 3, 66, 190, 195, 198, 198, 198, 199, 199, 199, 199, 199, 199]
    assert (tr.count, tr.c["slow_rounds"], round(tr.sum, 6)) == (199, 1, 601.455535)


# ---- counters, state, monotonicity
def test_counters_survive_restart_and_never_decrease():
    tr = rw.Tracker()
    tr.on_connect()
    for i, m in enumerate((0, 3, 6, 9.5, 16)):
        tr.on_ledger(100 + i, m)
    tr.on_stall()
    before = render(tr)
    tr2 = rw.Tracker(json.loads(json.dumps(tr.dump())))
    tr2.on_connect()
    tr2.on_ledger(106, 0.0)
    after = render(tr2)
    for k, v in before.items():
        if k.endswith("_total" + "{" + L + "}") or "_total{" in k or "_bucket" in k or "_count" in k or "_sum" in k:
            assert after[k] >= v, k
    assert after[f'pft_roundwatch_gap_ledgers_total{{{L},reason="restart"}}'] == 1
    assert after[f"pft_roundwatch_stalls_total{{{L}}}"] == 1


@pytest.mark.parametrize(
    "mutate",
    [
        lambda d: d.update(v=2),
        lambda d: d.update(buckets=[1.0]),
        lambda d: d["c"].update(ledgers=-1),
        lambda d: d.update(hist=d["hist"][:-1]),
        lambda d: d.update(hist=[5] + d["hist"][1:]),
        lambda d: d.update(count=-3),
    ],
    ids=["version", "buckets", "negative-counter", "short-hist", "non-cumulative", "negative-count"],
)
def test_bad_state_is_refused(mutate):
    tr = rw.Tracker()
    tr.observe(3.0)
    tr.observe(3.0)
    d = tr.dump()
    mutate(d)
    with pytest.raises(ValueError):
        rw.Tracker(d)


def test_unreadable_state_file_restarts_from_zero_and_counts_reset(tmp_path):
    p = tmp_path / "state.json"
    p.write_text("{not json")
    msgs = []
    tr = rw.load_state(str(p), msgs.append)
    assert tr.c["state_resets"] == 1 and tr.count == 0
    assert msgs and "unreadable" in msgs[0]
    assert rw.load_state(str(tmp_path / "missing.json"), msgs.append).c["state_resets"] == 0


def test_render_gauges_and_fixed_series_set():
    tr = rw.Tracker()
    s0 = render(tr, up=False, now_m=7.5, start_m=2.5)
    assert s0[f"pft_roundwatch_up{{{L}}}"] == 0
    assert s0[f"pft_roundwatch_seconds_since_last_ledger{{{L}}}"] == pytest.approx(5.0)
    tr.on_connect()
    for i in range(500):
        tr.on_ledger(10 + i, i * 3.0)
    s = render(tr, now_m=1500.0, maint=True)
    assert set(s) == set(s0)  # bounded: no per-ledger series
    assert s[f"pft_roundwatch_seconds_since_last_ledger{{{L}}}"] == pytest.approx(3.0)
    assert s[f"pft_roundwatch_last_ledger_index{{{L}}}"] == 509
    assert s[f"pft_roundwatch_maintenance{{{L}}}"] == 1
    assert len(tr.render("c1", True, 1, 1, 1, 1, False).encode()) < 8192


# ---- maintenance flag
def _flag(tmp_path, **kw):
    now = 10_000
    d = {"v": 1, "id": "m1", "reason": "r", "host": "h", "start": now - 10, "expiry": now + 600}
    d.update(kw)
    p = tmp_path / "flag.json"
    p.write_text(json.dumps(d))
    os.chmod(p, 0o644)
    return str(p), now


def test_maint_flag_rules(tmp_path, monkeypatch):
    real_lstat = os.lstat

    def as_root(path):
        st = real_lstat(path)
        return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, 0, 0, st.st_size) + tuple(st[7:10]))

    monkeypatch.setattr(rw.os, "lstat", as_root)
    p, now = _flag(tmp_path)
    assert rw.maint_active(p, now)
    assert not rw.maint_active(p, now + 601)  # expired
    assert not rw.maint_active(str(tmp_path / "none"), now)
    p, now = _flag(tmp_path, start=10_000 + 61)
    assert not rw.maint_active(p, now)  # start in the future
    p, now = _flag(tmp_path, expiry=10_000 - 10 + 14401)
    assert not rw.maint_active(p, now)  # TTL over 4 h
    p, now = _flag(tmp_path, v=2)
    assert not rw.maint_active(p, now)
    p, now = _flag(tmp_path)
    os.chmod(p, 0o666)
    assert not rw.maint_active(p, now)  # other-writable
    monkeypatch.setattr(rw.os, "lstat", real_lstat)
    p, now = _flag(tmp_path)
    assert os.getuid() == 0 or not rw.maint_active(p, now)  # not root-owned


# ---- end to end against a fake ledger stream
class FakeNode:
    """ws:// server on 127.0.0.1: answers subscribe, then sends ledgerClosed frames from a plan of
    (delay_s, ledger_index) pairs; ledger_index None closes the connection. When the plan is used up
    the connection stays open and silent until close()."""

    def __init__(self, plan, first=1000):
        self.plan, self.first = plan, first
        self.srv = socket.socket()
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(4)
        self.port = self.srv.getsockname()[1]
        self.requests = []
        self.conns = 0
        threading.Thread(target=self.serve, daemon=True).start()

    def frame(self, conn, text):
        b = text.encode()
        n = len(b)
        hdr = bytes([0x81]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack("!H", n))
        conn.sendall(hdr + b)

    def read_frame(self, f):
        b0, b1 = f.read(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", f.read(2))[0]
        mask = f.read(4)
        data = bytes(x ^ mask[i % 4] for i, x in enumerate(f.read(n)))
        return b0 & 0x0F, data

    def serve(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            self.conns += 1
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()

    def handle(self, conn):
        try:  # a client that went away mid-plan just ends this connection
            f = conn.makefile("rb")
            head = b""
            while not head.endswith(b"\r\n\r\n"):
                head += f.read(1)
            key = next(
                ln.split(":", 1)[1].strip()
                for ln in head.decode().split("\r\n")
                if ln.lower().startswith("sec-websocket-key")
            )
            acc = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
            conn.sendall(
                f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {acc}\r\n\r\n".encode()
            )
            _op, data = self.read_frame(f)
            req = json.loads(data)
            self.requests.append((time.monotonic(), req["command"]))
            self.frame(
                conn,
                json.dumps(
                    {"id": req["id"], "status": "success", "type": "response", "result": {"ledger_index": self.first}}
                ),
            )
            closed = False
            while self.plan:
                delay, li = self.plan.pop(0)
                time.sleep(delay)
                if li is None:
                    closed = True
                    break
                self.frame(
                    conn,
                    json.dumps(
                        {"type": "ledgerClosed", "ledger_index": li, "ledger_hash": "AB" * 32, "ledger_time": 1}
                    ),
                )
            while not closed and not self.plan:  # plan done: keep the connection open, send nothing
                time.sleep(0.2)
                closed = self.srv.fileno() == -1
            conn.shutdown(socket.SHUT_RDWR)  # the makefile() reader would keep the socket open after close()
            f.close()
        except OSError:
            pass
        conn.close()

    def close(self):
        self.srv.close()


def run_daemon(tmp_path, port, seconds, extra=()):
    tf = tmp_path / "out.prom"
    cmd = [
        sys.executable,
        "-I",
        os.path.join(ROOT, "roundwatch.py"),
        "run",
        "--container",
        "c1",
        "--url",
        f"ws://127.0.0.1:{port}/",
        "--textfile",
        str(tf),
        "--state-dir",
        str(tmp_path / "st"),
        "--maint-flag",
        str(tmp_path / "noflag"),
        "--write-s",
        "1",
        *extra,
    ]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, text=True)
    time.sleep(seconds)
    p.terminate()
    out, _ = p.communicate(timeout=10)
    return p.returncode, out, series(tf.read_text())


def test_end_to_end_intervals_gap_and_reconnect(tmp_path):
    plan = [(0.2, 1000), (0.5, 1001), (0.5, 1002), (0.3, 1005), (0.1, None), (0.2, 1006), (0.5, 1007)]
    node = FakeNode(plan)
    try:
        rc, out, s = run_daemon(tmp_path, node.port, 9.0, ["--reconnect-s", "1"])
    finally:
        node.close()
    assert rc == 0, out
    assert s[f"pft_roundwatch_interval_seconds_count{{{L}}}"] == 3  # 1000->1001, 1001->1002, 1006->1007
    assert s[f'pft_roundwatch_gap_ledgers_total{{{L},reason="stream_skip"}}'] == 2
    assert s[f"pft_roundwatch_reconnects_total{{{L}}}"] == 1
    assert s[f"pft_roundwatch_last_ledger_index{{{L}}}"] == 1007
    assert s[f"pft_roundwatch_up{{{L}}}"] == 0  # final write after SIGTERM
    # one request (subscribe) per connection, never faster than one per second
    assert [c for _, c in node.requests] == ["subscribe", "subscribe"]
    assert node.requests[1][0] - node.requests[0][0] >= 1.0
    # restart: the state carries on and the jump is a restart gap
    node2 = FakeNode([(0.2, 1010), (0.4, 1011)])
    try:
        rc, out, s2 = run_daemon(tmp_path, node2.port, 3.0)
    finally:
        node2.close()
    assert s2[f'pft_roundwatch_gap_ledgers_total{{{L},reason="restart"}}'] == 2
    assert s2[f"pft_roundwatch_interval_seconds_count{{{L}}}"] == 4
    assert s2[f"pft_roundwatch_ledgers_total{{{L}}}"] == s[f"pft_roundwatch_ledgers_total{{{L}}}"] + 2


def test_end_to_end_stall_forces_reconnect(tmp_path):
    node = FakeNode([(0.2, 2000), (0.2, 2001), (14.0, 2002)])
    try:
        _rc, out, s = run_daemon(tmp_path, node.port, 13.0, ["--stall-s", "10", "--reconnect-s", "1"])
    finally:
        node.close()
    assert s[f"pft_roundwatch_stalls_total{{{L}}}"] == 1, out
    assert "no new ledger for 10 s" in out
    assert node.conns >= 2


def test_end_to_end_steady_stream_never_stalls(tmp_path):
    # ledgers keep arriving for longer than --stall-s after the connect: the stall clock is the last new ledger
    node = FakeNode([(0.2, 3000)] + [(0.5, 3001 + i) for i in range(27)])
    try:
        rc, out, s = run_daemon(tmp_path, node.port, 14.5, ["--stall-s", "10", "--reconnect-s", "1"])
    finally:
        node.close()
    assert rc == 0, out
    assert s[f"pft_roundwatch_stalls_total{{{L}}}"] == 0, out
    assert s[f"pft_roundwatch_reconnects_total{{{L}}}"] == 0, out
    assert node.conns == 1
    assert s[f"pft_roundwatch_last_ledger_index{{{L}}}"] >= 3025


def test_cli_rejects_bad_arguments(tmp_path):
    base = [sys.executable, "-I", os.path.join(ROOT, "roundwatch.py"), "run", "--state-dir", str(tmp_path)]
    for extra in (["--container", "a b"], ["--write-s", "0.1"], ["--stall-s", "1"]):
        r = subprocess.run(
            base + extra, check=False, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=10
        )
        assert r.returncode == 2, extra


# ---- generated promtool tests stay in sync with the rules
def test_promtool_tests_file_is_generated_from_current_rules():
    repo = os.path.dirname(ROOT)
    gen = subprocess.run(
        [sys.executable, os.path.join(HERE, "gen_rule_tests.py")],
        check=True,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        timeout=60,
    ).stdout
    with open(os.path.join(repo, "alerts", "roundwatch.tests.yml"), encoding="utf-8") as fh:
        assert fh.read() == gen


# ---- quantile estimate (same interpolation as histogram_quantile) and status
B = (1.0, 2.0, 2.5, 3.0, 3.25, 3.5, 4.0, 4.5, 5.0, 6.0, 8.0, 10.0, 15.0, 30.0, 60.0)


def test_hist_quantile_hand_computed():
    normal = [0, 0, 0, 9, 18, 19, 20, 20, 20, 20, 20, 20, 20, 20, 20]  # gen_rule_tests.py "normal" minute
    slow = [0, 0, 0, 2, 5, 8, 12, 16, 18, 20, 20, 20, 20, 20, 20]
    assert rw.hist_quantile(0.95, B, normal, 20) == pytest.approx(3.5)  # rank 19 on the 3.5 bucket
    assert rw.hist_quantile(0.5, B, normal, 20) == pytest.approx(3.0 + 0.25 * (10 - 9) / 9)
    assert rw.hist_quantile(0.95, B, slow, 20) == pytest.approx(5.5)  # 5 + (19 - 18) / 2
    assert rw.hist_quantile(0.5, [1.0, 2.0], [4, 4], 4) == pytest.approx(0.5)  # first bucket from 0
    assert rw.hist_quantile(0.99, [1.0, 2.0], [1, 1], 4) == 2.0  # rank in +Inf -> highest finite bound
    assert rw.hist_quantile(0.5, B, [0] * 15, 0) is None


def test_status_summary_from_rendered_textfile():
    tr = rw.Tracker()
    tr.on_connect()
    for i, m in enumerate((0, 3, 6, 9, 14)):
        tr.on_ledger(500 + i, m)
    text = tr.render("c1", True, 1000.0, 900.0, 16.0, 0.0, False)
    out = rw.status(text, 1010.0)
    assert "up 1  maintenance 0  textfile age 10 s" in out
    assert "last ledger 504, 2.0 s since the last new ledger" in out
    assert "rounds 4  mean 3.500 s" in out
    assert "slow_rounds 1 stalls 0" in out


def test_exits_3_after_failed_connects(tmp_path):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()  # nothing listens: every connect is refused
    cmd = [
        sys.executable,
        "-I",
        os.path.join(ROOT, "roundwatch.py"),
        "run",
        "--container",
        "c1",
        "--url",
        f"ws://127.0.0.1:{port}/",
        "--textfile",
        str(tmp_path / "out.prom"),
        "--state-dir",
        str(tmp_path / "st"),
        "--maint-flag",
        str(tmp_path / "noflag"),
        "--reconnect-s",
        "1",
        "--max-failures",
        "3",
    ]
    r = subprocess.run(cmd, check=False, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30)
    assert r.returncode == 3, r.stdout
    assert r.stdout.count("connect failed") == 3
    assert "exit 3 after 3 failed connects" in r.stdout
    assert series((tmp_path / "out.prom").read_text())[f"pft_roundwatch_up{{{L}}}"] == 0


# ---- wrapper: textfile validation used by the sentry pull
def _validate(path, name):
    env = dict(os.environ, PFT_RW_CONF="/nonexistent")
    return subprocess.run(
        ["bash", os.path.join(ROOT, "pft-roundwatch.sh"), "validate", str(path), name],
        check=False,
        capture_output=True,
        text=True,
        env=env,
        stdin=subprocess.DEVNULL,
        timeout=20,
    )


def test_wrapper_validate_accepts_rendered_and_refuses_bad_files(tmp_path):
    tr = rw.Tracker()
    tr.on_connect()
    tr.on_ledger(1, 0.0)
    tr.on_ledger(2, 3.0)
    good = tmp_path / "good.prom"
    good.write_text(tr.render("postfiatd-sentry", True, 1764400000.5, 1764399000.25, 5.0, 0.0, False))
    assert _validate(good, "postfiatd-sentry").returncode == 0
    cases = {
        "other-name": (good.read_text(), "postfiatd", "first label is not"),
        "bad-value": (good.read_text().replace("} 1\n", "} one\n", 1), "postfiatd-sentry", "malformed sample"),
        "foreign-metric": (good.read_text() + 'node_x{container="postfiatd-sentry"} 1\n', "postfiatd-sentry", "not a"),
        "no-up": (
            "\n".join(x for x in good.read_text().splitlines() if "roundwatch_up{" not in x) + "\n",
            "postfiatd-sentry",
            "no pft_roundwatch_up",
        ),
        "empty": ("", "postfiatd-sentry", "empty"),
        "too-big": (good.read_text() + "#" * 17000 + "\n", "postfiatd-sentry", "larger than"),
    }
    for case_id, (text, name, why) in cases.items():
        p = tmp_path / f"{case_id}.prom"
        p.write_text(text)
        r = _validate(p, name)
        assert r.returncode == 2, case_id
        assert why in r.stdout, (case_id, r.stdout)


# ---- endpoint policy: public WebSocket port on loopback only
def test_wsclient_refuses_non_loopback_hosts_and_other_schemes():
    import wsclient

    # check_url is pure (no DNS, no connect), so this test never reaches the network, even under mutation
    for url in ("ws://192.0.2.1:6005/", "wss://example.org:6005/", "http://127.0.0.1:6005/", "wss://localhost:6005/"):
        with pytest.raises(ValueError):
            wsclient.check_url(url)
    assert wsclient.check_url("wss://127.0.0.1:6005/") == (True, "127.0.0.1", 6005, "/")
    assert wsclient.check_url("ws://127.0.0.1:6006/x") == (False, "127.0.0.1", 6006, "/x")


def test_wrapper_run_refuses_admin_ports_and_non_loopback_urls(tmp_path):
    conf = tmp_path / "rw.env"
    for url, why in (
        ("wss://127.0.0.1:6006/", "admin port"),
        ("ws://127.0.0.1:5005/", "admin port"),
        ("wss://10.0.0.1:6005/", "must be wss://127.0.0.1"),
        ("https://127.0.0.1:6005/", "must be wss://127.0.0.1"),
    ):
        conf.write_text(f"URL={url}\nSTATE_DIR={tmp_path}/st\n")
        conf.chmod(0o644)
        r = subprocess.run(
            ["bash", os.path.join(ROOT, "pft-roundwatch.sh"), "run", "--container", "c1"],
            check=False,
            capture_output=True,
            text=True,
            env=dict(os.environ, PFT_RW_CONF=str(conf), PFT_RW_TEST="1", PFT_RW_DOCKER="/bin/false"),
            stdin=subprocess.DEVNULL,
            timeout=20,
        )
        assert r.returncode == 3, (url, r.stderr)
        assert why in r.stderr, (url, r.stderr)
    assert not (tmp_path / "st").exists()  # refused before touching anything


def test_default_url_is_the_public_websocket_port():
    with open(os.path.join(ROOT, "pft-roundwatch.sh"), encoding="utf-8") as fh:
        assert "\nURL=wss://127.0.0.1:6005/\n" in fh.read()
    with open(os.path.join(ROOT, "roundwatch.py"), encoding="utf-8") as fh:
        assert 'default="wss://127.0.0.1:6005/"' in fh.read()
