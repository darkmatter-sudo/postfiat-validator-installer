"""classify_ntfyaudit: JSON shape, exit codes 0/1/2, masking, errors win over findings."""

import json
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "classify_ntfyaudit.py"
CTX = {"hostnames": ["box-a"], "usernames": ["alice"], "secrets": []}


def rec(title, message, sender="demo", source="x/demo.sh:1", host="validator"):
    return json.dumps(
        {"sender": sender, "source": source, "host": host, "fields": {"title": title, "message": message}}
    )


def run(tmp_path, *captures, ctx=CTX, extra=()):
    c = tmp_path / "ctx.json"
    c.write_text(json.dumps(ctx))
    paths = []
    for i, lines in enumerate(captures):
        p = tmp_path / f"cap{i}.jsonl"
        p.write_text("\n".join(lines) + "\n")
        paths.append(str(p))
    p = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--context", str(c), *extra, *paths],
        capture_output=True,
        text=True,
        env={"PATH": "/usr/bin:/bin"},
    )
    return p, (json.loads(p.stdout) if p.stdout.strip() else None)


def test_clean_exit_0(tmp_path):
    p, out = run(tmp_path, [rec("[FIRING] PFTNodeNotFull", "validator: not full for 30m")])
    assert p.returncode == 0, p.stderr
    assert set(out) == {"status", "counts", "findings", "errors"}
    assert out["status"] == "clean"
    assert out["counts"]["payloads"] == 1
    assert out["findings"] == [] and out["errors"] == []
    assert "RESULT: clean payloads=1 findings=0 errors=0" in p.stderr


def test_findings_exit_1_with_full_records(tmp_path):
    p, out = run(tmp_path, [rec("on box-a", "peer 203.0.113.7", sender="pft-x", source="x/pft-x.sh:9", host="sentry")])
    assert p.returncode == 1, p.stderr
    assert out["status"] == "findings"
    got = sorted((f["class"], f["field"], f["sender"], f["host"], f["source"]) for f in out["findings"])
    assert got == [
        ("hostname", "title", "pft-x", "sentry", "x/pft-x.sh:9"),
        ("ipv4-public", "message", "pft-x", "sentry", "x/pft-x.sh:9"),
    ]
    assert out["counts"]["by_class"]["hostname"] == 1
    assert out["counts"]["by_class"]["ipv4-public"] == 1


def test_matches_are_masked(tmp_path):
    p, out = run(tmp_path, [rec("t", "peer 203.0.113.7")])
    assert p.returncode == 1
    assert out["findings"][0]["match"] == "2" + "*" * 9 + "7"  # 11 chars: first + 9 masked + last
    assert "203.0.113.7" not in p.stdout


def test_every_class_counted_even_when_zero(tmp_path):
    _, out = run(tmp_path, [rec("t", "m")])
    assert set(out["counts"]["by_class"]) == {
        "ipv4-public",
        "ipv6-public",
        "hostname",
        "username",
        "home-path",
        "version-advisory",
        "container-id",
        "token",
    }


def test_bad_line_exit_2_even_with_findings(tmp_path):
    p, out = run(tmp_path, [rec("box-a", "m"), "{not json", json.dumps({"no": "fields"})])
    assert p.returncode == 2
    assert out["status"] == "error"
    assert [e["line"] for e in out["errors"]] == [2, 3]
    assert out["counts"]["findings"] == 1


def test_missing_file_exit_2(tmp_path):
    c = tmp_path / "ctx.json"
    c.write_text(json.dumps(CTX))
    p = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--context", str(c), str(tmp_path / "absent.jsonl")],
        capture_output=True,
        text=True,
    )
    assert p.returncode == 2
    assert json.loads(p.stdout)["errors"][0]["error"].startswith("FileNotFoundError")


def test_bad_context_exit_2(tmp_path):
    c = tmp_path / "ctx.json"
    c.write_text("{bad")
    cap = tmp_path / "cap.jsonl"
    cap.write_text(rec("t", "m") + "\n")
    p = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--context", str(c), str(cap)], capture_output=True, text=True
    )
    assert p.returncode == 2
    assert json.loads(p.stdout)["status"] == "error"


@pytest.mark.parametrize("args", [[], ["--bogus"]], ids=["no-args", "bad-flag"])
def test_usage_exit_2(args):
    p = subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True)
    assert p.returncode == 2


def test_empty_capture_is_clean_zero_payloads(tmp_path):
    p, out = run(tmp_path, [""])
    assert p.returncode == 0
    assert out["counts"]["payloads"] == 0
