"""Tests for inventory_ntfyaudit: shell word splitting, wrapper/call detection, transport anchors, exit codes."""

import json
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import inventory_ntfyaudit as inv

SCRIPT = HERE.parent / "inventory_ntfyaudit.py"
REPO = HERE.parent.parent


def test_words_keep_nested_substitutions():
    s = 'x "$(jq -r .a <<<"$j") | b" "two words" 2>&1 | tail'
    assert inv.words_after(s, 2) == ['"$(jq -r .a <<<"$j") | b"', '"two words"']


def test_words_stop_at_control_operators():
    assert inv.words_after("a b && c", 0) == ["a", "b"]
    assert inv.words_after("a 'b;c' ; d", 0) == ["a", "'b;c'"]
    assert inv.words_after("a b >&2", 0) == ["a", "b"]


def test_numeric_option_values_are_words():
    words = inv.words_after('page --key k --hold 0 "T" "M" >&2', 0)
    assert inv.parse_args(words) == ("page", "k", ['"T"', '"M"'])


def test_parse_resolve_and_digest():
    assert inv.parse_args(["page", "--resolve", "k", "--priority", "low", "T", "M"]) == ("resolve", "k", ["T", "M"])
    assert inv.parse_args(["digest", "--source", "s", "T", "M"]) == ("digest", "s", ["T", "M"])
    assert inv.parse_args(["version"]) is None


SAMPLE = """#!/bin/bash
PFT_PUSH_BIN="${PFT_PUSH_BIN:-/usr/local/bin/pft-push}"
push() { # wrapper
  "$PFT_PUSH_BIN" "$@" >&2
}
fixed() { # fixed mode
  "${PFT_PUSH_BIN:-/usr/local/bin/pft-push}" digest --source demo "$1" "$2" >&2 || return 1
}
push page --key k1 --hold 60 "T1" \\
  "M1 $(date)"
# push page --key commented "no" "no"
fixed "T2" "M2"
"$PFT_PUSH_BIN" deliver "T3" "M3"
"""


def test_scan_sample_finds_wrappers_calls_refs():
    wrappers, calls, refs = inv.scan_file(SAMPLE, "x/demo.sh")
    assert [(w["name"], w["fixed_mode"], w["fixed_ident"]) for w in wrappers] == [
        ("push", None, None),
        ("fixed", "digest", "demo"),
    ]
    got = [(c["line"], c["mode"], c["ident"], c["title"], c["message"]) for c in calls]
    assert got == [
        (13, "deliver", "", '"T3"', '"M3"'),
        (9, "page", "k1", '"T1"', '"M1 $(date)"'),
        (12, "digest", "demo", '"T2"', '"M2"'),
    ]
    assert [r["line"] for r in refs] == [2]


def test_repo_inventory_matches_known_shape():
    recs = inv.inventory(REPO)
    kinds = [r["kind"] for r in recs]
    assert kinds.count("transport") == 2
    assert {r["file"] for r in recs if r["kind"] == "transport"} == {
        "quiet-alerts/pft-push.sh",
        "alerts/ntfy_bridge.py",
    }
    calls = [r for r in recs if r["kind"] == "call"]
    assert calls, "no pft-push calls found"
    assert all(c["title"] for c in calls), [c for c in calls if not c["title"]]


def test_missing_transport_exits_2(tmp_path):
    (tmp_path / "quiet-alerts").mkdir()
    (tmp_path / "quiet-alerts" / "pft-push.sh").write_text("# no send line\n")
    p = subprocess.run([sys.executable, "-I", str(SCRIPT), str(tmp_path)], capture_output=True, text=True)
    assert p.returncode == 2
    assert "transport" in p.stderr


def test_usage_error_exits_2():
    p = subprocess.run([sys.executable, "-I", str(SCRIPT), "--bogus"], capture_output=True, text=True)
    assert p.returncode == 2


@pytest.mark.parametrize("flag", ["", "--json"])
def test_cli_runs_on_repo(flag):
    p = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), *([flag] if flag else []), str(REPO)], capture_output=True, text=True
    )
    assert p.returncode == 0, p.stderr
    if flag:
        assert isinstance(json.loads(p.stdout), list)
    else:
        assert p.stdout.splitlines()[-1].startswith("RESULT: transports=2 ")
