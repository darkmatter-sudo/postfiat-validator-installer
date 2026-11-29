#!/usr/bin/env python3
"""pft-roundwatch: ledger-close cadence monitor for one Post Fiat node (Python 3 stdlib only).

Subscribes to the `ledger` stream of the node's PUBLIC WebSocket port on loopback (wss, 6005; one
`subscribe` request per connection, reconnects no faster than RECONNECT_S, so far below one request per second) and stamps
every `ledgerClosed` frame with this process's monotonic clock. The interval between two
consecutive ledgers (index N and N+1, same connection) is one round; it goes into a cumulative
histogram. Every WRITE_S seconds a fixed set of series is written atomically to a Prometheus
textfile (bounded size: no per-ledger or per-event series).

Counters are restart-safe: they are kept in STATE_DIR/state.json (written atomically with every
textfile) and continue after a restart, so they only go up; a ledger index jump across a collector
restart is counted as gap_ledgers_total{reason="restart"}.

Metrics (label container="NAME"):
  pft_roundwatch_up                               1 while connected and subscribed, else 0
  pft_roundwatch_write_timestamp_seconds          unix time of this write
  pft_roundwatch_start_time_seconds               unix time this process started
  pft_roundwatch_seconds_since_last_ledger        monotonic seconds since the last new ledger (since
                                                  start if none yet)
  pft_roundwatch_last_ledger_index                newest ledger index seen (0 before the first)
  pft_roundwatch_maintenance                      1 while a valid pft-maint window is active
  pft_roundwatch_interval_seconds_bucket/_sum/_count   round interval histogram (counter)
  pft_roundwatch_ledgers_total                    new ledgers received
  pft_roundwatch_slow_rounds_total                rounds with interval >= SLOW_S
  pft_roundwatch_gap_ledgers_total{reason}        ledgers never delivered: stream_skip | reconnect | restart
  pft_roundwatch_duplicates_total                 ledgerClosed frames at or below the newest index
  pft_roundwatch_stalls_total                     times no new ledger arrived for STALL_S (-> reconnect)
  pft_roundwatch_reconnects_total                 connections after the first one of this process
  pft_roundwatch_state_resets_total               unreadable state.json files replaced by zeros

Usage:
  roundwatch.py run [--url wss://127.0.0.1:6005/] [--container NAME] [--textfile F] [--state-dir D]
  roundwatch.py render [--state-dir D] [--container NAME]   print the textfile from saved state
  roundwatch.py status TEXTFILE                             human summary (quantiles estimated from the buckets)
  Exit codes: run 0 on SIGTERM/SIGINT, 3 after --max-failures failed connects in a row (systemd restarts it);
  status 1 if the textfile cannot be read; 2 usage.
"""

import argparse
import json
import math
import os
import select
import signal
import socket
import stat
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # python3 -I drops the script dir
from wsclient import WsClient

VERSION = 1
BUCKETS = (1.0, 2.0, 2.5, 3.0, 3.25, 3.5, 4.0, 4.5, 5.0, 6.0, 8.0, 10.0, 15.0, 30.0, 60.0)
GAP_REASONS = ("stream_skip", "reconnect", "restart")
COUNTERS = ("ledgers", "slow_rounds", "duplicates", "stalls", "reconnects", "state_resets")
SLOW_S = 4.5
STALL_S = 60.0
WRITE_S = 15.0
RECONNECT_S = 5.0
MIN_GAP_S = 1.0
MAINT_FLAG = "/var/lib/pft-maint/flag.json"
MAINT_MAX_TTL = 14400
_stop = None


def fmt(v):
    if isinstance(v, int):
        return str(v)
    if math.isinf(v):
        return "+Inf"
    return repr(round(float(v), 6))


class Tracker:
    """Pure cadence bookkeeping: no I/O, clocks passed in."""

    def __init__(self, state=None, slow_s=SLOW_S, buckets=BUCKETS):
        self.slow_s, self.buckets = slow_s, tuple(buckets)
        self.c = {k: 0 for k in COUNTERS}
        self.gaps = {r: 0 for r in GAP_REASONS}
        self.hist = [0] * len(self.buckets)  # cumulative per upper bound; +Inf == count
        self.count, self.sum = 0, 0.0
        self.last_li = 0
        if state:
            self.load(state)
        self.restored_li = self.last_li  # last index from before this process (0 = none)
        self.conn = 0
        self.conn_seen = False  # a ledger arrived on the current connection
        self.prev_m = None  # monotonic stamp of last_li on the current connection
        self.last_new_m = None

    # ---- state
    def load(self, st):
        if st.get("v") != VERSION or tuple(st.get("buckets", ())) != self.buckets:
            raise ValueError("state version/buckets differ")
        for k in COUNTERS:
            self.c[k] = int(st["c"][k])
        for r in GAP_REASONS:
            self.gaps[r] = int(st["gaps"][r])
        self.hist = [int(x) for x in st["hist"]]
        if len(self.hist) != len(self.buckets):
            raise ValueError("state histogram length differs")
        self.count, self.sum = int(st["count"]), float(st["sum"])
        self.last_li = int(st["last_li"])
        vals = list(self.c.values()) + list(self.gaps.values()) + self.hist + [self.count, self.sum, self.last_li]
        if min(vals) < 0 or self.hist != sorted(self.hist) or (self.hist and self.hist[-1] > self.count):
            raise ValueError("state values inconsistent")

    def dump(self):
        return {
            "v": VERSION,
            "buckets": list(self.buckets),
            "c": dict(self.c),
            "gaps": dict(self.gaps),
            "hist": list(self.hist),
            "count": self.count,
            "sum": round(self.sum, 6),
            "last_li": self.last_li,
        }

    # ---- events
    def on_connect(self):
        self.conn += 1
        if self.conn > 1:
            self.c["reconnects"] += 1
        self.conn_seen = False
        self.prev_m = None

    def observe(self, dt):
        self.count += 1
        self.sum += dt
        for i, ub in enumerate(self.buckets):
            if dt <= ub:
                self.hist[i] += 1
        if dt >= self.slow_s:
            self.c["slow_rounds"] += 1

    def on_ledger(self, li, m):
        """One ledgerClosed frame read at monotonic time m. Returns the measured interval or None."""
        if self.last_li and li <= self.last_li:
            self.c["duplicates"] += 1
            return None
        dt = None
        if self.last_li and li > self.last_li + 1:
            if self.conn_seen:
                reason = "stream_skip"
            elif self.conn == 1 and self.last_li == self.restored_li:
                reason = "restart"
            else:
                reason = "reconnect"
            self.gaps[reason] += li - self.last_li - 1
        elif self.last_li and li == self.last_li + 1 and self.conn_seen and self.prev_m is not None:
            dt = m - self.prev_m
            if dt >= 0:
                self.observe(dt)
            else:  # cannot happen with a monotonic clock; never record a negative round
                dt = None
        self.c["ledgers"] += 1
        self.last_li = li
        self.conn_seen = True
        self.prev_m = m
        self.last_new_m = m
        return dt

    def on_stall(self):
        self.c["stalls"] += 1

    # ---- exposition
    def render(self, container, up, now_t, start_t, now_m, start_m, maint):
        lab = f'container="{container}"'
        since = now_m - (self.last_new_m if self.last_new_m is not None else start_m)
        out = []

        def g(name, help_, typ, rows):
            out.append(f"# HELP pft_roundwatch_{name} {help_}")
            out.append(f"# TYPE pft_roundwatch_{name} {typ}")
            for extra, v in rows:
                labels = lab + (("," + extra) if extra else "")
                out.append(f"pft_roundwatch_{name}{{{labels}}} {fmt(v)}")

        g("up", "1 while connected and subscribed to the ledger stream", "gauge", [("", int(up))])
        g("write_timestamp_seconds", "Unix time of this textfile write", "gauge", [("", round(now_t, 3))])
        g("start_time_seconds", "Unix time this collector process started", "gauge", [("", round(start_t, 3))])
        g(
            "seconds_since_last_ledger",
            "Monotonic seconds since the last new ledger (since process start if none yet)",
            "gauge",
            [("", round(max(0.0, since), 3))],
        )
        g("last_ledger_index", "Newest ledger index seen", "gauge", [("", self.last_li)])
        g("maintenance", "1 while a valid pft-maint window is active on this host", "gauge", [("", int(maint))])
        out.append("# HELP pft_roundwatch_interval_seconds Interval between consecutive ledgers on one connection")
        out.append("# TYPE pft_roundwatch_interval_seconds histogram")
        for ub, n in zip(self.buckets, self.hist):
            out.append(f'pft_roundwatch_interval_seconds_bucket{{{lab},le="{fmt(ub)}"}} {n}')
        out.append(f'pft_roundwatch_interval_seconds_bucket{{{lab},le="+Inf"}} {self.count}')
        out.append(f"pft_roundwatch_interval_seconds_sum{{{lab}}} {fmt(self.sum)}")
        out.append(f"pft_roundwatch_interval_seconds_count{{{lab}}} {self.count}")
        g("ledgers_total", "New ledgers received", "counter", [("", self.c["ledgers"])])
        g(
            "slow_rounds_total",
            f"Rounds with interval >= {fmt(self.slow_s)} s",
            "counter",
            [("", self.c["slow_rounds"])],
        )
        g(
            "gap_ledgers_total",
            "Ledgers the stream never delivered",
            "counter",
            [(f'reason="{r}"', self.gaps[r]) for r in GAP_REASONS],
        )
        g(
            "duplicates_total",
            "ledgerClosed frames at or below the newest index",
            "counter",
            [("", self.c["duplicates"])],
        )
        g("stalls_total", "Times no new ledger arrived for the stall limit", "counter", [("", self.c["stalls"])])
        g(
            "reconnects_total",
            "Connections after the first one of this process",
            "counter",
            [("", self.c["reconnects"])],
        )
        g("state_resets_total", "Unreadable state files replaced by zeros", "counter", [("", self.c["state_resets"])])
        return "\n".join(out) + "\n"


def maint_active(path=MAINT_FLAG, now=None):
    """Same acceptance rules as `pft-maint active`: root-owned regular file, not group/other
    writable, <= 4 KiB, v 1 JSON with string id/reason/host, start <= now + 60 < expiry, TTL <= 4 h."""
    now = time.time() if now is None else now
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o022 or st.st_size > 4096:
        return False
    try:
        with open(path) as fh:
            j = json.load(fh)
        ok = (
            j.get("v") == 1
            and all(isinstance(j.get(k), str) for k in ("id", "reason", "host"))
            and all(isinstance(j.get(k), (int, float)) and not isinstance(j.get(k), bool) for k in ("start", "expiry"))
        )
        return bool(
            ok
            and j["expiry"] > j["start"]
            and j["expiry"] - j["start"] <= MAINT_MAX_TTL
            and j["start"] <= now + 60
            and now < j["expiry"]
        )
    except (OSError, ValueError, TypeError, AttributeError):
        return False


def atomic_write(path, text, mode=0o644):
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def load_state(path, log):
    """Tracker from path; a missing file starts at zero, an unreadable one too (+1 state_resets)."""
    if not os.path.exists(path):
        return Tracker()
    try:
        with open(path) as fh:
            return Tracker(json.load(fh))
    except (OSError, ValueError, KeyError, TypeError) as e:
        log(f"state unreadable ({str(e)[:120]}): starting from zero")
        t = Tracker()
        t.c["state_resets"] += 1
        return t


class Daemon:
    def __init__(self, a, log=None):
        self.a = a
        self.logf = log or (lambda m: print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {m}", flush=True))
        self.state_path = os.path.join(a.state_dir, "state.json")
        self.tr = load_state(self.state_path, self.logf)
        self.start_t, self.start_m = time.time(), time.monotonic()
        self.up = False
        self.ws = None
        self.next_write = 0.0
        self.last_send = None

    def write(self, force=False):
        now_m = time.monotonic()
        if not force and now_m < self.next_write:
            return
        self.next_write = now_m + self.a.write_s
        text = self.tr.render(
            self.a.container, self.up, time.time(), self.start_t, now_m, self.start_m, maint_active(self.a.maint_flag)
        )
        atomic_write(self.state_path, json.dumps(self.tr.dump(), sort_keys=True) + "\n", 0o600)
        atomic_write(self.a.textfile, text)

    def connect(self):
        if self.last_send is not None:
            wait = self.last_send + MIN_GAP_S - time.monotonic()
            if wait > 0:
                time.sleep(wait)
        self.ws = WsClient(self.a.url, timeout=10)
        self.last_send = time.monotonic()
        self.ws.send(json.dumps({"id": 1, "command": "subscribe", "streams": ["ledger"]}))
        deadline = time.monotonic() + 20
        while True:
            msg = self.recv(deadline - time.monotonic())
            if msg is None:
                raise ConnectionError("no answer to subscribe in 20 s")
            if msg[0].get("id") == 1:
                if msg[0].get("status") != "success":
                    raise ConnectionError(f"subscribe: {msg[0].get('error', msg[0].get('status'))}")
                break
        self.tr.on_connect()
        self.up = True
        self.logf(f"connected #{self.tr.conn} ledger_index={msg[0].get('result', {}).get('ledger_index')}")

    def recv(self, timeout):
        if not self.ws.pending():
            r, _, _ = select.select([self.ws.sock], [], [], max(0.0, timeout))
            if not r:
                return None
        raw = self.ws.recv()
        return json.loads(raw), time.monotonic()

    def loop_once(self):
        got = self.recv(1.0)
        if got and got[0].get("type") == "ledgerClosed":
            self.tr.on_ledger(int(got[0]["ledger_index"]), got[1])
        last = self.conn_m if self.tr.last_new_m is None else max(self.tr.last_new_m, self.conn_m)
        if time.monotonic() - last > self.a.stall_s:
            self.tr.on_stall()
            raise ConnectionError(f"no new ledger for {self.a.stall_s:.0f} s")

    def close(self):
        self.up = False
        try:
            if self.ws:
                self.ws.close()
        except OSError:
            pass
        self.ws = None

    def run(self):
        self.logf(f"start container={self.a.container} url={self.a.url} last_li={self.tr.last_li} v={VERSION}")
        self.write(force=True)
        fails = 0
        while not _stop:
            try:
                connected = False
                self.connect()
                connected, fails = True, 0
                self.conn_m = time.monotonic()
                while not _stop:
                    self.loop_once()
                    self.write()
            except (OSError, ConnectionError, ValueError, KeyError) as e:
                self.logf(f"{'disconnected' if connected else 'connect failed'}: {str(e)[:200]}")
                self.close()
                self.write(force=True)
                fails += 0 if connected else 1
                if fails >= self.a.max_failures:
                    # e.g. the container was re-created: this process sits in its old network namespace, so
                    # exit and let systemd start the wrapper again (it enters the new container's namespace)
                    self.logf(f"exit 3 after {fails} failed connects")
                    return 3
                end = time.monotonic() + self.a.reconnect_s
                while not _stop and time.monotonic() < end:
                    time.sleep(0.2)
                    self.write()
        self.close()
        self.write(force=True)
        self.logf(f"stop: {_stop}")
        return 0


def hist_quantile(q, bounds, cum, count):
    """Prometheus histogram_quantile over one cumulative histogram (linear inside the bucket, first bucket from 0)."""
    if count <= 0:
        return None
    rank = q * count
    lo, prev = 0.0, 0
    for ub, n in zip(bounds, cum):
        if n >= rank:
            return lo + (ub - lo) * ((rank - prev) / (n - prev) if n > prev else 1.0)
        lo, prev = ub, n
    return bounds[-1]  # rank in the +Inf bucket: the highest finite bound, as Prometheus does


def parse_textfile(text):
    vals, buckets = {}, []
    for ln in text.splitlines():
        if not ln or ln.startswith("#"):
            continue
        key, v = ln.rsplit(" ", 1)
        name, _, labels = key.partition("{")
        v = float(v)
        if name == "pft_roundwatch_interval_seconds_bucket":
            le = labels.split('le="', 1)[1].split('"', 1)[0]
            if le != "+Inf":
                buckets.append((float(le), int(v)))
        elif name == "pft_roundwatch_gap_ledgers_total":
            vals["gap_" + labels.split('reason="', 1)[1].split('"', 1)[0]] = int(v)
        else:
            vals[name.replace("pft_roundwatch_", "")] = v
    buckets.sort()
    return vals, buckets


def status(text, now):
    v, b = parse_textfile(text)
    n = int(v["interval_seconds_count"])
    bounds, cum = [x for x, _ in b], [y for _, y in b]
    qs = []
    for q in (0.5, 0.9, 0.95, 0.99):
        x = hist_quantile(q, bounds, cum, n)
        qs.append(f"p{round(q * 100)}={'-' if x is None else round(x, 3)}")
    mean = v["interval_seconds_sum"] / n if n else 0.0
    counters = " ".join(
        f"{k} {int(v[k + '_total'])}" for k in ("slow_rounds", "stalls", "reconnects", "duplicates", "state_resets")
    )
    gaps = " ".join(f"{r} {v['gap_' + r]}" for r in GAP_REASONS)
    lines = [
        f"up {int(v['up'])}  maintenance {int(v['maintenance'])}  textfile age {now - v['write_timestamp_seconds']:.0f} s",
        f"last ledger {int(v['last_ledger_index'])}, {v['seconds_since_last_ledger']:.1f} s since the last new ledger",
        f"rounds {n}  mean {mean:.3f} s  {' '.join(qs)}  (bucket estimate since the state was created)",
        f"{counters}  gap ledgers: {gaps}",
    ]
    return "\n".join(lines)


def _sig(signum, _frame):
    global _stop
    _stop = signal.Signals(signum).name


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("run", "render"):
        s = sub.add_parser(name)
        s.add_argument("--container", default="postfiatd")
        s.add_argument("--state-dir", default="/var/lib/pft-roundwatch")
        s.add_argument("--maint-flag", default=MAINT_FLAG)
    r = sub.choices["run"]
    r.add_argument("--url", default="wss://127.0.0.1:6005/", help="the node's PUBLIC WebSocket port")
    r.add_argument("--textfile", default=None, help="default /var/lib/pft-exporter/textfile/pft_roundwatch_NAME.prom")
    r.add_argument("--write-s", type=float, default=WRITE_S)
    r.add_argument("--stall-s", type=float, default=STALL_S)
    r.add_argument("--reconnect-s", type=float, default=RECONNECT_S)
    r.add_argument("--max-failures", type=int, default=3, help="exit 3 after this many failed connects in a row")
    st = sub.add_parser("status", help="human summary of a roundwatch textfile")
    st.add_argument("textfile")
    a = p.parse_args(argv)
    if a.cmd != "status" and not a.container.replace("-", "").replace("_", "").replace(".", "").isalnum():
        p.error("bad container name")
    if a.cmd == "status":
        try:
            with open(a.textfile) as fh:
                print(status(fh.read(), time.time()))
        except (OSError, ValueError, KeyError) as e:
            print(f"cannot read {a.textfile}: {e}", file=sys.stderr)
            return 1
        return 0
    if a.cmd == "render":
        tr = load_state(os.path.join(a.state_dir, "state.json"), lambda m: print(m, file=sys.stderr))
        now_t, now_m = time.time(), time.monotonic()
        sys.stdout.write(tr.render(a.container, False, now_t, now_t, now_m, now_m, maint_active(a.maint_flag)))
        return 0
    if a.write_s < 1 or a.stall_s < 10 or a.reconnect_s < MIN_GAP_S or a.max_failures < 1:
        p.error("--write-s >= 1, --stall-s >= 10, --reconnect-s >= 1, --max-failures >= 1")
    if a.textfile is None:
        a.textfile = f"/var/lib/pft-exporter/textfile/pft_roundwatch_{a.container}.prom"
    os.makedirs(a.state_dir, exist_ok=True)
    signal.signal(signal.SIGTERM, _sig)
    signal.signal(signal.SIGINT, _sig)
    socket.setdefaulttimeout(30)
    return Daemon(a).run()


if __name__ == "__main__":
    sys.exit(main())
