#!/usr/bin/env python3
"""Mutation controls for pft-roundwatch: each mutant breaks one piece of interval math, histogram bucketing, stall
detection, counter monotonicity / restart safety, gap accounting, maintenance or quantile logic in roundwatch.py, the
endpoint policy in wsclient.py / pft-roundwatch.sh, or install.sh idempotency; the pytest suite (tests/) must fail on
every one. The unmutated copy must pass first (baseline), from the same scratch layout as the mutants (roundwatch/ +
alerts/roundwatch.*). No test reaches the network, mutated or not (fake loopback node, pure URL checks, stubs).

Usage: python3 -I tests/mutate.py [-j N]   (scratch under $TEST_TMPDIR or ~/.cache; exit 0 only if all CAUGHT)
"""

import argparse
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
PKG = HERE.parent
REPO = PKG.parent
TIMEOUT = 300

MUTANTS = [
    # interval math
    ("M01", "interval: reversed difference", "dt = m - self.prev_m", "dt = self.prev_m - m"),
    (
        "M02",
        "interval: measured across a one-ledger skip",
        "if self.last_li and li > self.last_li + 1:",
        "if self.last_li and li > self.last_li + 2:",
    ),
    ("M03", "interval: stamp not advanced", "self.prev_m = m\n        self.last_new_m = m", "self.last_new_m = m"),
    # histogram buckets
    ("M04", "buckets: le exclusive", "if dt <= ub:", "if dt < ub:"),
    ("M05", "buckets: not cumulative", "self.hist[i] += 1", "self.hist[i] += 1\n                break"),
    ("M06", "buckets: +Inf from last finite bucket", 'le="+Inf"}} {self.count}', 'le="+Inf"}} {self.hist[-1]}'),
    ("M07", "slow round: threshold exclusive", "if dt >= self.slow_s:", "if dt > self.slow_s:"),
    # stall detection
    ("M08", "stall: never detected", "if time.monotonic() - last > self.a.stall_s:", "if False:"),
    ("M09", "stall: counter not incremented", 'self.c["stalls"] += 1', "pass"),
    (
        "M10",
        "stall: measured from connect only",
        "last = self.conn_m if self.tr.last_new_m is None else max(self.tr.last_new_m, self.conn_m)",
        "last = self.conn_m",
    ),
    (
        "M11",
        "stall gauge: since process start",
        "since = now_m - (self.last_new_m if self.last_new_m is not None else start_m)",
        "since = now_m - start_m",
    ),
    # counter monotonicity / restart safety
    ("M12", "restart: saved state ignored", "return Tracker(json.load(fh))", "return Tracker()"),
    ("M13", "restart: state never written", "atomic_write(self.state_path, ", "(lambda *_: None)(self.state_path, "),
    (
        "M14",
        "state: inconsistent histogram accepted",
        "if min(vals) < 0 or self.hist != sorted(self.hist) or",
        "if min(vals) < 0 or",
    ),
    ("M15", "state: unreadable file not counted", 't.c["state_resets"] += 1', "pass"),
    ("M16", "reconnects: first connection counted", "if self.conn > 1:", "if self.conn >= 1:"),
    # gaps and duplicates
    (
        "M17",
        "duplicates: equal index accepted",
        "if self.last_li and li <= self.last_li:",
        "if self.last_li and li < self.last_li:",
    ),
    ("M18", "gap: off by one", "self.gaps[reason] += li - self.last_li - 1", "self.gaps[reason] += li - self.last_li"),
    (
        "M19",
        "gap: restart reason never used",
        "elif self.conn == 1 and self.last_li == self.restored_li:",
        "elif False:",
    ),
    # maintenance flag and quantile estimate
    ("M20", "maint: TTL limit off", 'and j["expiry"] - j["start"] <= MAINT_MAX_TTL\n', "\n"),
    ("M21", "maint: expiry ignored", 'and now < j["expiry"]\n', "\n"),
    ("M22", "quantile: no interpolation inside the bucket", "lo, prev = ub, n", "prev = n"),
    # endpoint policy (public WebSocket port on loopback only)
    ("M23", "wsclient: non-loopback host accepted", "if not loopback:", "if False:", "wsclient.py"),
    (
        "M24",
        "wrapper: admin ports accepted",
        'case "${URL##*:}" in 5005/|6006/|50051/)',
        'case "${URL##*:}" in none)',
        "pft-roundwatch.sh",
    ),
    ("M25", "default URL: admin port", 'default="wss://127.0.0.1:6005/"', 'default="ws://127.0.0.1:6006/"'),
    # install.sh: idempotent install / uninstall
    ("M26", "install: files always rewritten", 'if [ -f "$dst" ] && cmp -s', "if false && cmp -s", "install.sh"),
    (
        "M27",
        "install: restart although unchanged",
        'if [ "$changed" = 1 ]; then "$SYSTEMCTL" restart',
        'if true; then "$SYSTEMCTL" restart',
        "install.sh",
    ),
    ("M28", "install: rulecheck lines without a subscribed textfile", "$ok || {", "true || {", "install.sh"),
    ("M29", "install: conf overwritten", 'if [ ! -e "$CONF" ]; then', "if true; then", "install.sh"),
    ("M30", "uninstall: shared files removed while in use", 'if [ "$left" = 0 ]; then', "if true; then", "install.sh"),
]


def stage(scratch: Path, target: str, src_text: str):
    """Private copy: scratch/roundwatch (with the mutated target file) and scratch/alerts/roundwatch.*"""
    shutil.copytree(PKG, scratch / "roundwatch", ignore=shutil.ignore_patterns("__pycache__", ".ruff_cache", "logs"))
    (scratch / "alerts").mkdir()
    for f in ("roundwatch.rules.yml", "roundwatch.tests.yml"):
        shutil.copy(REPO / "alerts" / f, scratch / "alerts" / f)
    (scratch / "roundwatch" / target).write_text(src_text)
    (scratch / "tmp").mkdir()


def run(scratch: Path):
    env = {**os.environ, "TMPDIR": str(scratch / "tmp"), "PYTHONDONTWRITEBYTECODE": "1"}
    cmd = [
        sys.executable,
        "-m",
        "pytest",
        "-q",
        "-x",
        "-p",
        "no:cacheprovider",
        "--basetemp",
        str(scratch / "pt"),
        str(scratch / "roundwatch" / "tests"),
    ]
    p = subprocess.Popen(
        cmd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        text=True,
        cwd=str(scratch),
    )
    try:
        out, _ = p.communicate(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, _ = p.communicate()
        return None, out
    return p.returncode, out


def reason(out: str) -> str:
    for line in out.splitlines():
        if line.startswith("FAILED "):
            return line[7:].split(" - ")[0].split("::", 1)[-1].split("[")[0]  # no parameter ids
    return "?"


def one(root: Path, m):
    mid, desc, old, new = m[:4]
    target = m[4] if len(m) > 4 else "roundwatch.py"
    src = (PKG / target).read_text()
    n = src.count(old)
    if n != 1:
        return f"FAIL {mid} NOT APPLIED ({n} matches) - {desc}", False
    scratch = root / mid
    scratch.mkdir()
    stage(scratch, target, src.replace(old, new))
    rc, out = run(scratch)
    if rc is None:
        return f"FAIL {mid} TIMEOUT - {desc}", False
    if rc == 1 and "FAILED " in out:
        return f"CAUGHT {mid} - {desc} - killed by {reason(out)}", True
    return f"FAIL {mid} SURVIVED rc={rc} - {desc}", False


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=4, help="parallel mutants (each in its own scratch copy)")
    a = ap.parse_args()
    base = Path(os.environ.get("TEST_TMPDIR", Path.home() / ".cache"))
    base.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="rwmut.", dir=base))
    try:
        scratch = root / "base"
        scratch.mkdir()
        stage(scratch, "roundwatch.py", (PKG / "roundwatch.py").read_text())
        rc, out = run(scratch)
        tail = out.strip().splitlines()[-1] if out.strip() else ""
        print(f"BASELINE rc={rc} {tail}", flush=True)
        if rc != 0:
            print("FAIL baseline does not pass; mutants not run")
            return 1
        with ThreadPoolExecutor(max_workers=max(1, a.j)) as ex:
            results = list(ex.map(lambda m: one(root, m), MUTANTS))
        for line, _ok in results:
            print(line)
        failures = sum(1 for _, ok in results if not ok)
        caught = len(MUTANTS) - failures
        print(f"RESULT: {'PASS' if failures == 0 else 'FAIL'} - mutants caught {caught}/{len(MUTANTS)}")
        return 0 if failures == 0 else 1
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
