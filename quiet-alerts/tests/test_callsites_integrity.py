"""Offline call-site tests for integrity/pft-integrity.sh --notify through the repo's pft-push (inventory rows #4-#6).

pft-integrity needs root, docker and iptables to collect findings, so the test runs only its change-only ntfy block:
the lines from '# ---------- change-only ntfy ----------' to 'exit "$RC"' are cut from the script unchanged and run
after a prelude that sets the collector's outputs (STATUS, NW, NF, NP, FINDINGS). The prelude also defines a
`stat` shell function that reports the fixture env file as root-owned (uid 0), so no root-owned file is needed.
pft-push runs from this repo with a sandboxed state dir; pages/RESOLVED land in NTFY_OUTBOX, digest lines in the spool.
Run: python3 -B -m pytest -q quiet-alerts/tests/test_callsites_integrity.py   (TMPDIR must allow exec)
"""

import os
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
INTEG = REPO / "integrity" / "pft-integrity.sh"
PUSH = REPO / "quiet-alerts" / "pft-push.sh"
BASH = shutil.which("bash")
T0 = 1_800_000_000
START = "# ---------- change-only ntfy ----------"
END = 'exit "$RC"'

FAIL1 = [
    "FAIL\tbin:/usr/local/bin/pft-x\tchanged\tsha256",
    "PASS\tunit:a\tunchanged\t-",
]
FAIL2 = FAIL1 + ["FAIL\tsshd:effective\tchanged\tsha256"]
WARN1 = ["WARN\tunit:pft-new.timer\tadded\t-", "PASS\tunit:a\tunchanged\t-"]
CLEAN = ["PASS\tunit:a\tunchanged\t-"]


def notify_block():
    lines = INTEG.read_text().splitlines()
    i = lines.index(START)
    j = lines.index(END, i)
    return "\n".join(lines[i : j + 1]) + "\n"


def test_block_is_cut_from_the_script():
    blk = notify_block()
    assert blk.count("page --key integrity-fail") == 1
    assert blk.count("page --resolve integrity-fail") == 1
    assert blk.count("digest --source integrity") == 1
    assert "curl" not in blk


class Box:
    def __init__(self, root):
        self.root = root
        self.state = root / "state"
        self.state.mkdir()
        self.outbox = root / "outbox.tsv"
        self.push_state = root / "push"
        self.env = root / "integrity.env"
        self.env.write_text(
            "NTFY_SERVER=https://ntfy.invalid\nNTFY_TOPIC=test-only\nNODE_LABEL=node-a\n"
        )
        self.env.chmod(0o600)  # the block also refuses group/other-writable files
        self.maint = root / "no-maint"
        self.script = root / "block.sh"

    def run(self, findings, now, push=PUSH, env_uid=0, maint_active=False):
        nw = sum(f.startswith("WARN") for f in findings)
        nf = sum(f.startswith("FAIL") for f in findings)
        np_ = sum(f.startswith("PASS") for f in findings)
        rc = 2 if nf else 1 if nw else 0
        status = {0: "PASS", 1: "WARN", 2: "FAIL"}[rc]
        if maint_active:
            self.maint = self.root / "maint"
            self.maint.write_text(
                '#!/bin/sh\n[ "$1" = active ] && exit 0\necho "$*" >> "$(dirname "$0")/suppressed"\n'
            )
            self.maint.chmod(0o755)
        else:
            self.maint = self.root / "no-maint"
        arr = " ".join(shlex.quote(f) for f in findings)
        prelude = (
            "set -uo pipefail\n"
            f'stat() {{ if [ "$2" = %u ]; then echo {env_uid}; else command stat "$@"; fi; }}\n'
            f"NOTIFY=1 STATUS={status} NW={nw} NF={nf} NP={np_} RC={rc}\n"
            f"FINDINGS=({arr})\n"
            f"LAST_NOTIFY={shlex.quote(str(self.state / 'last-notify'))}\n"
            f"PFT_MAINT_BIN={shlex.quote(str(self.maint))}\n"
            f"PFT_PUSH_BIN={shlex.quote(str(push))}\n"
        )
        self.script.write_text(prelude + notify_block())
        env = {
            "PATH": os.environ["PATH"],
            "NTFY_ENV": str(self.env),
            "PFT_PUSH_STATE": str(self.push_state),
            "PFT_PUSH_NOW": str(now),
            "NTFY_OUTBOX": str(self.outbox),
        }
        r = subprocess.run(
            [BASH, str(self.script)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )
        assert r.returncode == rc, r.stderr
        return r

    def sent(self):
        if not self.outbox.exists():
            return []
        return [ln.split("\t")[:2] for ln in self.outbox.read_text().splitlines()]

    def spool(self):
        f = self.push_state / "spool.tsv"
        return (
            [ln.split("\t") for ln in f.read_text().splitlines()] if f.exists() else []
        )

    def last(self):
        f = self.state / "last-notify"
        return f.read_text().split()[0] if f.exists() else None


@pytest.fixture
def box(tmp_path):
    return Box(tmp_path)


FAILT = "pft-integrity node-a: FAIL (0 warn, 1 fail)"


def test_4_fail_pages_at_once_and_once_per_incident(box):
    r = box.run(FAIL1, T0)
    assert box.sent() == [["high", FAILT]], r.stderr
    assert "handed to pft-push" in r.stderr and box.last() == "FAIL"
    r = box.run(FAIL1, T0 + 300)
    assert "unchanged since last run" in r.stderr and len(box.sent()) == 1
    box.run(FAIL2, T0 + 600)  # new FAIL finding in the same incident
    assert len(box.sent()) == 1, "one page per incident"
    assert [s[2] for s in box.spool()] == ["integrity", "integrity"]
    assert "sshd:effective" in box.spool()[1][4]


def test_5_warn_goes_to_the_digest_not_the_phone(box):
    box.run(CLEAN, T0)
    r = box.run(WARN1, T0 + 300)
    assert box.sent() == [], r.stderr
    (line,) = box.spool()
    assert (
        line[2] == "integrity"
        and line[3] == "pft-integrity node-a: WARN (1 warn, 0 fail)"
    )
    assert "unit:pft-new.timer added" in line[4]


def test_6_pass_after_a_paged_fail_sends_resolved(box):
    box.run(FAIL1, T0)
    box.run(CLEAN, T0 + 600)
    assert box.sent() == [
        ["high", FAILT],
        ["default", "pft-integrity node-a: PASS (0 warn, 0 fail)"],
    ]
    assert box.last() == "PASS"


def test_6_pass_after_warn_only_sends_nothing(box):
    box.run(CLEAN, T0)
    box.run(WARN1, T0 + 300)
    r = box.run(CLEAN, T0 + 600)
    assert box.sent() == [] and len(box.spool()) == 1, r.stderr


def test_first_clean_run_records_state_and_sends_nothing(box):
    r = box.run(CLEAN, T0)
    assert "first run and clean" in r.stderr
    assert box.sent() == [] and box.spool() == [] and box.last() == "PASS"


def test_maint_window_suppresses_and_does_not_record(box):
    r = box.run(FAIL1, T0, maint_active=True)
    assert "suppressed (maintenance window active)" in r.stderr
    assert box.sent() == [] and box.last() is None
    assert (box.root / "suppressed").read_text().startswith("suppressed integrity FAIL")
    box.run(FAIL1, T0 + 600)  # first run after the window acts on it
    assert box.sent() == [["high", FAILT]]


def test_missing_pft_push_keeps_state_for_retry(box):
    r = box.run(FAIL1, T0, push=box.root / "no-push")
    assert "pft-push failed (rc 127)" in r.stderr and box.last() is None
    box.run(FAIL1, T0 + 300)
    assert box.sent() == [["high", FAILT]]


def test_env_not_root_owned_is_refused(box):
    r = box.run(FAIL1, T0, env_uid=1000)
    assert "must be root-owned" in r.stderr
    assert box.sent() == [] and box.last() is None
