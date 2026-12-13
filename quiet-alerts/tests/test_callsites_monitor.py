"""Offline call-site tests for monitor/postfiat-monitor.sh through the repo's pft-push (inventory rows #1-#3).

The health check is a stub script, pft-maint is absent (no window), pft-push runs from this repo with a sandboxed
state dir, its clock moved with PFT_PUSH_NOW; pages/RESOLVED land in NTFY_OUTBOX, digest lines in the spool.
Run: python3 -B -m pytest -q quiet-alerts/tests/test_callsites_monitor.py   (TMPDIR must allow exec)
"""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
MON = REPO / "monitor" / "postfiat-monitor.sh"
PUSH = REPO / "quiet-alerts" / "pft-push.sh"
BASH = shutil.which("bash")
T0 = 1_800_000_000
GOOD = '#!/bin/sh\necho "  [PASS] RPC responding (server_state: full)"\nexit 0\n'
BAD = '#!/bin/sh\necho "  [FAIL] RPC not responding on localhost:5005"\nexit 1\n'


class Box:
    def __init__(self, root):
        self.root = root
        self.health = root / "health"
        self.outbox = root / "outbox.tsv"
        self.push_state = root / "push"
        self.log = root / "monitor.log"

    def run(self, healthy, now, push=PUSH, **extra):
        self.health.write_text(GOOD if healthy else BAD)
        self.health.chmod(0o755)
        env = {
            "PATH": os.environ["PATH"],
            "POSTFIAT_MONITOR_ENV": "/dev/null",
            "HEALTH_CMD": str(self.health),
            "STATE_DIR": str(self.root / "state"),
            "LOG_FILE": str(self.log),
            "PFT_MAINT_BIN": str(self.root / "no-maint"),
            "PFT_PUSH_BIN": str(push),
            "PFT_PUSH_STATE": str(self.push_state),
            "PFT_PUSH_NOW": str(now),
            "NTFY_OUTBOX": str(self.outbox),
        }
        env.update({k: str(v) for k, v in extra.items()})
        return subprocess.run(
            [BASH, str(MON)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )

    def sent(self):
        if not self.outbox.exists():
            return []
        return [ln.split("\t")[:2] for ln in self.outbox.read_text().splitlines()]

    def spool(self):
        f = self.push_state / "spool.tsv"
        return (
            [ln.split("\t") for ln in f.read_text().splitlines()] if f.exists() else []
        )


@pytest.fixture
def box(tmp_path):
    return Box(tmp_path)


DOWN = "[postfiat-node] Post Fiat node UNHEALTHY"
UP = "[postfiat-node] Post Fiat node RECOVERED"


def test_1_unhealthy_pages_once_after_30_min(box):
    rcs = [box.run(False, T0 + dt).returncode for dt in (0, 300, 900, 1500, 1799)]
    assert rcs == [1] * 5 and box.sent() == []
    assert "held (1799 s of 1800 s)" in box.log.read_text()
    box.run(False, T0 + 1800)
    assert box.sent() == [["high", DOWN]]
    box.run(False, T0 + 2100)
    box.run(False, T0 + 7200)
    assert box.sent() == [["high", DOWN]], "one page per incident"
    assert "Unhealthy for more than 30 min" in box.outbox.read_text()


def test_blip_shorter_than_30_min_sends_nothing(box):
    box.run(False, T0)
    box.run(False, T0 + 600)
    r = box.run(True, T0 + 900)
    assert r.returncode == 0 and box.sent() == [] and box.spool() == []
    assert "without a page (blip), nothing sent" in box.log.read_text()


def test_3_recovered_only_after_a_page(box):
    box.run(False, T0)
    box.run(False, T0 + 1800)
    box.run(True, T0 + 2400)
    assert box.sent() == [["high", DOWN], ["default", UP]]
    box.run(True, T0 + 2700)
    assert len(box.sent()) == 2


def test_2_reminder_goes_to_the_digest_not_the_phone(box):
    box.run(False, T0, REMIND_MINUTES=1)
    (box.root / "state" / "last_alert").write_text("0\n")  # reminder due
    box.run(False, T0 + 300, REMIND_MINUTES=1)
    assert box.sent() == []
    (line,) = box.spool()
    assert (
        line[2] == "monitor"
        and line[3] == "[postfiat-node] Post Fiat node STILL UNHEALTHY"
    )
    assert "health check failed" in line[4]


def test_custom_hold(box):
    box.run(False, T0, PAGE_HOLD_SEC=0)
    assert box.sent() == [["high", DOWN]]


def test_missing_pft_push_is_logged_and_state_kept(box):
    r = box.run(False, T0, push=box.root / "no-push")
    assert r.returncode == 1 and box.sent() == []
    assert "pft-push rc=127" in box.log.read_text()
    assert (box.root / "state" / "state").read_text().strip() == "fail"


def test_monitor_never_calls_curl_itself(box, tmp_path):
    """Control for the lint: with curl removed from PATH the page still goes out (pft-push writes the outbox)."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for t in (
        "bash",
        "sh",
        "cat",
        "date",
        "sed",
        "grep",
        "head",
        "paste",
        "tee",
        "mkdir",
        "touch",
        "rm",
        "printf",
    ):
        p = shutil.which(t)
        if p:
            (bindir / t).symlink_to(p)
    # pft-push's own preflight needs curl: give it a curl that fails loudly if anything calls it
    (bindir / "curl").write_text("#!/bin/sh\necho CURL-CALLED >&2\nexit 99\n")
    (bindir / "curl").chmod(0o755)
    for t in ("flock", "mktemp", "tr", "awk", "tail", "cut", "wc", "mv"):
        (bindir / t).symlink_to(shutil.which(t))
    r = box.run(False, T0, PAGE_HOLD_SEC=0, PATH=str(bindir))
    assert (
        box.sent() == [["high", DOWN]]
        and "CURL-CALLED" not in r.stderr + box.log.read_text()
    )
