"""Positive and negative tests for every class of redact_ntfyaudit, plus redact() and the filter CLI.

All values are dummies: documentation IP ranges, invented host/user names, and secrets built at run time so no
literal token or seed shape is committed.
"""

import json
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import redact_ntfyaudit as rd

SCRIPT = HERE.parent / "redact_ntfyaudit.py"
CTX = {"hostnames": ["box-a", "box-a.example.net"], "usernames": ["alice"], "secrets": ["topic-q7x2"]}
TK = "tk_" + "a1" * 15
SEED = "s" + "2" * 28
HEX64 = "0123456789abcdef" * 4

POSITIVE = [
    ("ipv4-public", "peer 203.0.113.7 dropped", "203.0.113.7"),
    ("ipv4-public", "from 198.51.100.20:2559", "198.51.100.20"),
    ("ipv6-public", "peer 2001:db8::5 dropped", "2001:db8::5"),
    ("ipv6-public", "[2001:db8:0:1::20]:2559", "2001:db8:0:1::20"),
    ("hostname", "box-a.example.net is up", "box-a.example.net"),
    ("hostname", "on BOX-A: full", "BOX-A"),
    ("username", "user alice logged in", "alice"),
    ("home-path", "log /home/x1/work/run.log", "/home/x1/work/run.log"),  # pubscan:allow=home-path (synthetic fixture)
    ("home-path", "key in /root/.ssh/id", "/root/.ssh/id"),
    ("version-advisory", "USN-7001-1: linux 5.15.0-204-generic", "5.15.0-204-generic"),
    ("version-advisory", "openssl 3.0.2-0ubuntu1.18 (CVE-2024-1234)", "3.0.2-0ubuntu1.18"),
    ("version-advisory", "bind9 1:9.18.30-0ubuntu0.22.04.2 CVE-2025-40778", "1:9.18.30-0ubuntu0.22.04.2"),
    ("container-id", f"container {HEX64} restarted", HEX64),
    ("token", f"Authorization: Bearer {TK}", TK),
    ("token", "NTFY_TOKEN=abcdef123456", "abcdef123456"),
    ("token", "api_key: zzzz99999", "zzzz99999"),
    ("token", f"wallet seed {SEED}", SEED),
    ("token", "https://ntfy.sh/topic-q7x2", "topic-q7x2"),  # pubscan:allow=ntfy (synthetic topic)
]

NEGATIVE = [
    ("ipv4-public", "bridge 172.18.0.2 lan 192.168.1.4 local 127.0.0.1 10.1.2.3 cgnat 100.64.0.9"),
    ("ipv4-public", "postfiatd 1.0.9, prometheus v3.5.0, ledger 9.049.806"),
    ("ipv6-public", "loopback ::1 link fe80::1 ula fd00::5 at 12:30:45 or 2026-12-19T20:37:15Z"),
    ("ipv6-public", "mac aa:bb:cc:dd:ee:ff"),
    ("hostname", "mybox-a and box-ab and box.a"),
    ("username", "malice and alicex"),
    ("username", "Alice in capitals is not the login name"),
    ("home-path", "/var/lib/pft-push and /rootfs and /opt/home/x"),
    ("version-advisory", "postfiatd 1.0.9 is current; no advisory here"),
    ("version-advisory", "CVE-2024-1234 fixed; version far away " + "x" * 80 + " 1.2.3"),
    ("container-id", "ledger " + "AB" * 32 + " short abcdef012345"),
    ("container-id", "65 hex " + "a" * 65),
    ("token", "token bucket full; seed the cache; password rotation due"),
    ("token", "secret=abc"),
]


@pytest.mark.parametrize("cls,text,match", POSITIVE, ids=[f"pos-{i}-{p[0]}" for i, p in enumerate(POSITIVE)])
def test_positive(cls, text, match):
    hits = [(c, text[a:b]) for c, a, b in rd.detect(text, CTX)]
    assert (cls, match) in hits, hits
    red = rd.redact(text, CTX)
    assert match not in red
    assert f"<redacted:{cls}>" in red


@pytest.mark.parametrize("cls,text", NEGATIVE, ids=[f"neg-{i}-{n[0]}" for i, n in enumerate(NEGATIVE)])
def test_negative(cls, text):
    hits = [(c, text[a:b]) for c, a, b in rd.detect(text, CTX)]
    assert [h for h in hits if h[0] == cls] == []


def test_every_class_has_positive_and_negative():
    assert {p[0] for p in POSITIVE} == set(rd.CLASSES)
    assert {n[0] for n in NEGATIVE} == set(rd.CLASSES)


def test_redact_keeps_alert_fields():
    title = "[FIRING] PFTNodeNotFull"
    body = "validator: node not full for 30m (severity critical) peer 203.0.113.7 on box-a"
    assert rd.redact(title, CTX) == title
    red = rd.redact(body, CTX)
    assert (
        red == "validator: node not full for 30m (severity critical) peer <redacted:ipv4-public> on <redacted:hostname>"
    )


def test_overlapping_spans_merge():
    text = "path /home/alice/x"  # pubscan:allow=home-path (synthetic fixture)
    assert rd.redact(text, CTX) == "path <redacted:home-path>"


def test_redact_is_idempotent():
    text = "peer 203.0.113.7 on box-a by alice in /home/alice"  # pubscan:allow=home-path (synthetic fixture)
    once = rd.redact(text, CTX)
    assert rd.redact(once, CTX) == once


@pytest.mark.parametrize("cls,text,match", POSITIVE, ids=[f"fix-{i}-{p[0]}" for i, p in enumerate(POSITIVE)])
def test_redacted_output_has_no_findings(cls, text, match):
    # a re-scan of sent payloads must find nothing: '<redacted:token>' after KEY= or Bearer is not a new token
    assert rd.detect(rd.redact(text, CTX), CTX) == []


def test_context_file_and_env_secrets(tmp_path):
    p = tmp_path / "ctx.json"
    p.write_text(json.dumps({"hostnames": ["h1"], "usernames": ["u1"], "secrets": []}))
    ctx = rd.load_context(str(p), env={"NTFYAUDIT_SECRETS": "s-one\n\ns-two"})
    assert ctx == {"hostnames": ["h1"], "usernames": ["u1"], "secrets": ["s-one", "s-two"]}


def test_missing_default_context_is_empty(tmp_path, monkeypatch):
    monkeypatch.setattr(rd, "DEFAULT_CONTEXT", str(tmp_path / "absent.json"))
    assert rd.load_context(None, env={}) == {"hostnames": [], "usernames": [], "secrets": []}


@pytest.mark.parametrize(
    "content,err",
    [("{bad", "JSONDecodeError"), ("[]", "not a JSON object"), ('{"hostnames": "x"}', "list of strings")],
    ids=["bad-json", "not-object", "not-list"],
)
def test_bad_context_raises(tmp_path, content, err):
    p = tmp_path / "ctx.json"
    p.write_text(content)
    with pytest.raises(rd.ContextError, match=err):
        rd.load_context(str(p), env={})


def test_explicit_missing_context_raises(tmp_path):
    with pytest.raises(rd.ContextError, match="not found"):
        rd.load_context(str(tmp_path / "nope.json"), env={})


def run_cli(args, stdin, tmp_path, env_extra=None):
    env = {"PATH": "/usr/bin:/bin", "NTFYAUDIT_CONTEXT": str(tmp_path / "ctx.json")}
    env.update(env_extra or {})
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True, text=True, env=env
    )


def test_cli_filter(tmp_path):
    (tmp_path / "ctx.json").write_text(json.dumps(CTX))
    p = run_cli(["--field", "message"], "peer 203.0.113.7 on box-a", tmp_path, {"NTFYAUDIT_SECRETS": "zz-9"})
    assert p.returncode == 0, p.stderr
    assert p.stdout == "peer <redacted:ipv4-public> on <redacted:hostname>"


@pytest.mark.parametrize("args", [[], ["--field"], ["--bogus", "x"]], ids=["none", "no-value", "unknown"])
def test_cli_usage_errors(tmp_path, args):
    (tmp_path / "ctx.json").write_text(json.dumps(CTX))
    p = run_cli(args, "x", tmp_path)
    assert p.returncode == 2
    assert p.stdout == ""


def test_cli_bad_context_prints_nothing(tmp_path):
    (tmp_path / "ctx.json").write_text("{bad")
    p = run_cli(["--field", "title"], "secret text box-a", tmp_path)
    assert p.returncode == 2
    assert p.stdout == ""
