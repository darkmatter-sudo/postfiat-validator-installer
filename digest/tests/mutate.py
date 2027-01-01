#!/usr/bin/env python3
"""Mutants for pft_digest.py: each changes one exact text match in a scratch copy and runs test_digest.py on it.

CAUGHT = the suite fails; SURVIVED / NOT APPLIED (old text not found exactly once) fail the harness (exit 1).
Usage (repo root, exec-capable TMPDIR): TMPDIR=$HOME/.cache python3 -B -u digest/tests/mutate.py
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(os.path.dirname(HERE), "pft_digest.py")
TESTS = os.path.join(HERE, "test_digest.py")
MUTANTS = [
    ("D01", "day stamp ignored (sends twice a day)", "if fh.read().strip() == day:", "if False:"),
    ("D02", "local day instead of UTC", "time.gmtime(now)", "time.localtime(now)"),
    ("D03", "heartbeat not excluded", 'alertname!="{HEARTBEAT}"', 'alertname!=""'),
    ("D04", "page alerts listed as digest-only", 'labels.get("page") == "yes"', 'labels.get("page") == "no"'),
    ("D05", "dry run sends", "    if dry:\n        print(title)", "    if False:\n        print(title)"),
    (
        "D06",
        "stamp written before the send",
        "    try:\n        send(push, env_path, title, body)\n",
        "    open(stamp, 'w').write(day)\n    try:\n        send(push, env_path, title, body)\n",
    ),
    (
        "D07",
        "owner check skipped",
        "    if st.st_uid != os.getuid():\n        raise ConfigError",
        "    if False:\n        raise ConfigError",
    ),
    (
        "D08",
        "Prometheus failure aborts the digest",
        "        ok = False\n        rows = None\n",
        "        raise SystemExit(1)\n",
    ),
    ("D09", "status not checked", 'doc.get("status") != "success"', "False"),
    (
        "D10",
        "sub-digest exit code ignored",
        '    if p.returncode != 0:\n        return [f"{name}: UNAVAILABLE (exit',
        '    if False:\n        return [f"{name}: UNAVAILABLE (exit',
    ),
    ("D11", "sub-digest timeout leaves the grandchild", "        os.killpg(p.pid, signal.SIGKILL)", "        p.kill()"),
    ("D12", "sub-digest run without --dry-run", '[cmd, "digest", "--dry-run"]', '[cmd, "digest"]'),
    ("D13", "no cap", "    return cap(lines, max_bytes), ok", "    return lines, ok"),
    (
        "D14",
        "quiet day sends nothing",
        '        lines.append(\n            "Nothing to report:',
        '        0 and lines.append(\n            "Nothing to report:',
    ),
    ("D15", "ntfy env (server, topic, token) not passed to pft-push", '"--env", env_path', '"--env", "/nonexistent"'),
    ("D16", "whole-window alert counts 0 episodes", 'if r["episodes"] == 0 and r["minutes"] > 0:', "if False:"),
    ("D17", "partial failure exits 0", "    return 0 if ok else 1\n\n\ndef main", "    return 0\n\n\ndef main"),
    ("D18", "priority not low", '"--priority", "low"', '"--priority", "default"'),
    (
        "D19",
        "sorted by name, not by minutes",
        'key=lambda k: (-rows[k]["minutes"], k[1], k[2])',
        "key=lambda k: (k[1], k[2])",
    ),
    # acknowledgements (ack.tsv)
    ("A01", "page-set alertname accepted in ack.tsv", "        elif name in page:", "        elif False:"),
    ("A02", "invalid ack file still applied (fail-closed)", "return ([] if errors else entries)", "return entries"),
    ("A03", "ack still active at its expiry time", 'if e["expires"] <= now:', 'if e["expires"] < now:'),
    ("A04", "no 30-day expiry horizon", "elif exp > now + max_days * 86400:", "elif False:"),
    (
        "A05",
        "alert that started again stays hidden",
        '        elif r["started"]:\n            continue',
        "        elif False:\n            continue",
    ),
    ("A06", "duplicate acks accepted", "if not bad and (name, host) in seen:", "if False:"),
    (
        "A07",
        "wildcard host accepted",
        'ACK_HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]*',
        'ACK_HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:*-]*',
    ),
    ("A08", "ack file mode not checked", "        if st.st_mode & 0o022:", "        if False:"),
    ("A09", "invalid ack file not announced", "    if errors:\n        more =", "    if False:\n        more ="),
    (
        "A10",
        "ack sections placed before the new alerts (cut last)",
        "    hidden, tail = ack_sections(rows, entries, now, soon)\n",
        "    hidden, tail = ack_sections(rows, entries, now, soon)\n    lines += tail\n    tail = []\n",
    ),
    (
        "A11",
        "metric says valid for a rejected file",
        "pft_digest_ack_file_valid {0 if errors else 1}",
        "pft_digest_ack_file_valid {1}",
    ),
    ("A12", "ack check exits 0 on an invalid file", "        return 1\n    act =", "        return 0\n    act ="),
    (
        "A13",
        "ack matched on alertname only",
        "r = rows.get(key)",
        "r = next((v for k2, v in rows.items() if k2[:2] == key[:2]), None)",
    ),
    ("A14", "EXPIRES SOON never shown", "if left <= soon_days else", "if False else"),
    ("A15", "stale acks not reported", "            stale.append(", "            0 and stale.append("),
]


def run_suite(script):
    env = dict(os.environ, DIGEST_SCRIPT=script)
    return subprocess.run(
        [sys.executable, "-B", "-m", "unittest", "test_digest"],
        cwd=HERE,
        env=env,
        capture_output=True,
        text=True,
        timeout=300,
        stdin=subprocess.DEVNULL,
        check=False,
    )


def main():
    with open(SRC, encoding="utf-8") as f:
        src = f.read()
    bad = 0
    d = tempfile.mkdtemp(prefix="pft-digest-mut-")
    try:
        ctl = os.path.join(d, "control.py")
        shutil.copy(SRC, ctl)
        r = run_suite(ctl)
        print(f"control (unmutated copy): {'PASS' if r.returncode == 0 else 'FAIL'} ({last_summary(r.stderr)})")
        if r.returncode != 0:
            print(r.stderr[-3000:])
            return 1
        for mid, desc, old, new in MUTANTS:
            n = src.count(old)
            if n != 1:
                print(f"{mid} NOT APPLIED ({n} matches)  {desc}")
                bad += 1
                continue
            m = os.path.join(d, f"{mid}.py")
            with open(m, "w", encoding="utf-8") as f:
                f.write(src.replace(old, new))
            r = run_suite(m)
            fails = re.findall(r"^(?:FAIL|ERROR): (\w+)", r.stderr, re.MULTILINE)
            if r.returncode != 0 and fails:
                print(f"{mid} CAUGHT    {desc}  ({last_summary(r.stderr)}; first: {', '.join(fails[:3])})")
            else:
                print(f"{mid} SURVIVED  {desc}  (exit {r.returncode}, {last_summary(r.stderr)})")
                bad += 1
    finally:
        shutil.rmtree(d)
    print(f"RESULT: {len(MUTANTS) - bad}/{len(MUTANTS)} caught" + ("" if bad == 0 else f", {bad} not caught"))
    return 1 if bad else 0


def last_summary(err):
    lines = [ln for ln in err.splitlines() if ln.startswith(("Ran ", "OK", "FAILED"))]
    return " ".join(lines[-2:]) if lines else "no unittest summary"


if __name__ == "__main__":
    sys.exit(main())
