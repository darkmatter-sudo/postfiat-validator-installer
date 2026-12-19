"""capture_push_ntfyaudit: pft-push command lines -> capture records; nothing sent; usage errors exit 2."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
SHIM = HERE.parent / "capture_push_ntfyaudit.py"
REPO = HERE.parent.parent


def run(tmp_path, *args, env_extra=None, capture=True):
    env = {k: v for k, v in os.environ.items() if k not in ("PFT_PUSH_HOST", "HOST_LABEL", "NTFYAUDIT_HOST")}
    if capture:
        env["NTFYAUDIT_CAPTURE"] = str(tmp_path / "cap.jsonl")
    else:
        env.pop("NTFYAUDIT_CAPTURE", None)
    env.update(env_extra or {})
    p = subprocess.run([sys.executable, "-I", str(SHIM), *args], env=env, capture_output=True, text=True, check=False)
    f = tmp_path / "cap.jsonl"
    recs = [json.loads(x) for x in f.read_text().splitlines()] if f.exists() else []
    return p.returncode, recs, p.stderr


@pytest.mark.parametrize(
    ("args", "mode", "sender", "prio"),
    [
        (["page", "--key", "integrity-fail", "--hold", "60", "T", "M"], "page", "integrity-fail", "high"),
        (
            ["page", "--resolve", "watchdog-stale", "--priority", "default", "T", "M"],
            "resolve",
            "watchdog-stale",
            "default",
        ),
        (["digest", "--source", "valwatch", "T", "M"], "digest", "valwatch", "-"),
        (["deliver", "--env", "/etc/x.env", "--tags", "memo", "T", "M"], "deliver", "deliver", "low"),
    ],
    ids=["page", "resolve", "digest", "deliver"],
)
def test_records(tmp_path, args, mode, sender, prio):
    rc, recs, _ = run(tmp_path, *args, env_extra={"PFT_PUSH_HOST": "sentry", "NTFYAUDIT_SOURCE": "a/b.sh:7"})
    assert rc == 0
    assert recs == [
        {
            "sender": sender,
            "mode": mode,
            "source": "a/b.sh:7",
            "host": "sentry",
            "fields": {"title": "T", "message": "M", "priority": prio, "tags": "memo" if mode == "deliver" else ""},
        }
    ]


def test_host_fallbacks(tmp_path):
    run(tmp_path, "digest", "--source", "s", "T", "M", env_extra={"HOST_LABEL": "validator"})
    run(tmp_path, "digest", "--source", "s", "T", "M", env_extra={"NTFYAUDIT_HOST": "v2"})
    rc, recs, _ = run(tmp_path, "digest", "--source", "s", "T", "M")
    assert rc == 0
    assert [r["host"] for r in recs] == ["validator", "v2", "local"]
    assert recs[-1]["source"] == "-"


@pytest.mark.parametrize(
    "args",
    [["spool", "show"], ["spool", "trim", "--until", "5"], ["status"], ["version"]],
    ids=["show", "trim", "status", "version"],
)
def test_noop_commands(tmp_path, args):
    rc, recs, _ = run(tmp_path, *args)
    assert (rc, recs) == (0, [])


@pytest.mark.parametrize(
    "args",
    [
        [],
        ["bogus", "T", "M"],
        ["page", "T", "M"],
        ["page", "--key", "a", "--resolve", "b", "T", "M"],
        ["digest", "T", "M"],
        ["digest", "--source", "s", "T"],
        ["deliver", "--weird", "T", "M"],
        ["page", "--key"],
    ],
    ids=[
        "empty",
        "unknown_cmd",
        "page_no_key",
        "page_two_keys",
        "digest_no_source",
        "one_positional",
        "unknown_opt",
        "opt_no_value",
    ],
)
def test_usage_errors_exit_2_and_record_nothing(tmp_path, args):
    rc, recs, err = run(tmp_path, *args)
    assert (rc, recs) == (2, [])
    assert "capture_push_ntfyaudit:" in err


def test_capture_unset_exits_2(tmp_path):
    rc, recs, err = run(tmp_path, "digest", "--source", "s", "T", "M", capture=False)
    assert (rc, recs) == (2, [])
    assert "NTFYAUDIT_CAPTURE" in err


def test_real_pusher_through_shim(tmp_path):
    """vlwatch's send_ntfy() (real code, sourced in a function-only harness) reaches the shim with its title/body."""
    script = REPO / "vlwatch" / "pft-vlwatch.sh"
    body = script.read_text()
    start = body.index("send_ntfy() {")
    end = body.index("\n}\n", start) + 3
    harness = tmp_path / "h.sh"
    harness.write_text("set -u\n" + body[start:end] + 'send_ntfy "VL title" "VL body"\n')
    env = dict(os.environ, PFT_PUSH_BIN=str(SHIM), NTFYAUDIT_CAPTURE=str(tmp_path / "cap.jsonl"), HOST_LABEL="sentry")
    p = subprocess.run(["bash", str(harness)], env=env, capture_output=True, text=True, check=False)
    assert p.returncode == 0, p.stderr
    recs = [json.loads(x) for x in (tmp_path / "cap.jsonl").read_text().splitlines()]
    assert [(r["sender"], r["mode"], r["fields"]["title"], r["fields"]["message"]) for r in recs] == [
        ("vlwatch", "digest", "VL title", "VL body")
    ]


def run_dry(tmp_path, args, stdin):
    env = {k: v for k, v in os.environ.items() if k not in ("PFT_PUSH_HOST", "HOST_LABEL", "NTFYAUDIT_HOST")}
    env["NTFYAUDIT_CAPTURE"] = str(tmp_path / "cap.jsonl")
    p = subprocess.run(
        [sys.executable, "-I", str(SHIM), "dryrun", *args],
        env=env,
        input=stdin,
        capture_output=True,
        text=True,
        check=False,
    )
    f = tmp_path / "cap.jsonl"
    recs = [json.loads(x) for x in f.read_text().splitlines()] if f.exists() else []
    return p.returncode, recs


def test_dryrun_digest_record(tmp_path):
    rc, recs = run_dry(tmp_path, ["--source", "valwatch", "--mode", "digest"], "Valwatch digest\nline 1\nline 2\n")
    assert rc == 0
    assert recs == [
        {
            "sender": "valwatch",
            "mode": "digest",
            "source": "-",
            "host": "local",
            "fields": {"title": "Valwatch digest", "message": "line 1\nline 2", "priority": "-", "tags": ""},
        }
    ]


def test_dryrun_deliver_record(tmp_path):
    rc, recs = run_dry(tmp_path, ["--source", "digest", "--mode", "deliver"], "Daily digest\nbody\n")
    assert rc == 0
    assert recs[0]["sender"] == "deliver" and recs[0]["mode"] == "deliver"
    assert recs[0]["fields"]["priority"] == "low"


@pytest.mark.parametrize(
    ("args", "stdin"),
    [
        pytest.param(["--source", "x", "--mode", "page"], "t\nm\n", id="mode-page"),
        pytest.param(["--mode", "digest"], "t\nm\n", id="no-source"),
        pytest.param(["--source", "x", "--mode", "digest"], "", id="empty-input"),
        pytest.param(["--source", "x", "--mode", "digest"], "\nm\n", id="blank-title"),
        pytest.param(["--source", "x", "--mode", "digest", "--extra"], "t\n", id="extra-arg"),
    ],
)
def test_dryrun_errors_exit_2(tmp_path, args, stdin):
    rc, recs = run_dry(tmp_path, args, stdin)
    assert rc == 2 and recs == []
