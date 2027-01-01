"""Offline tests for evalwatch/derive_thresholds.py (threshold arithmetic, rule rendering, --check)."""

import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, HERE)

import baseline_summary as bs
import derive_thresholds as dt
from test_evalwatch import G1, G2, matrix, write_set

SCRIPT = os.path.join(ROOT, "derive_thresholds.py")


def derived(tmp_path, **over):
    return dt.derive(bs.summarize(write_set(str(tmp_path), **over)))


def run(*args):
    return subprocess.run([sys.executable, "-I", SCRIPT, *args], check=False, capture_output=True, text=True)


def test_fixture_by_hand(tmp_path):
    # fixture: G1 duration max 0.3 / 15 = 0.02, G2 2.0 / 60 = 0.0333...; x20 = 0.667 -> capped at 0.5
    # missed G1 0->2->0->1 = 3, G2 one sample = 0; window 0..180 s = 0.05 h -> 60/h
    # age G1 20 / 15 = 1.333, G2 50 / 60; x2 = 2.667 -> ceil 3 (= floor 3)
    # postfiat duration max 0.7 -> 1.4 s; samples max 6641 x 1.5 = 9961.5 -> 9962
    t = derived(tmp_path)
    assert t["ratio_max"] == pytest.approx(2 / 60)
    assert t["slow"] == 0.5
    assert t["missed_total"] == 3 and t["missed_per_hour"] == pytest.approx(60) and t["missed"] == 60
    assert t["age_ratio_max"] == pytest.approx(20 / 15) and t["stale"] == 3
    assert t["jobs"] == [{"job": "postfiat", "dur_max": 0.7, "dur": 1.4, "samples_max": 6641, "samples": 9962}]
    assert t["dur_default"] == 1.4 and t["samples_default"] == 9962


def test_slow_floor_and_rounding(tmp_path):
    tiny = matrix([({"rule_group": G1}, [(0, 0.0001), (60, 0.0002)]), ({"rule_group": G2}, [(0, 0.03)])])
    assert derived(tmp_path, rule_duration=tiny)["slow"] == 0.05  # 20 x 0.0005 = 0.01 -> floor
    mid = matrix([({"rule_group": G1}, [(0, 0.2)]), ({"rule_group": G2}, [(0, 0.3)])])
    # G1 0.2 / 15 = 0.01333 -> x20 = 0.2667 -> up to 0.27
    assert derived(tmp_path, rule_duration=mid)["slow"] == 0.27


def test_stale_above_floor(tmp_path):
    age = matrix([({"rule_group": G1}, [(0, 3), (60, 40)]), ({"rule_group": G2}, [(0, 50)])])
    assert derived(tmp_path, rule_age=age)["stale"] == 6  # 40 / 15 = 2.667 x2 = 5.333 -> 6


def test_missed_zero_gives_zero(tmp_path):
    flat = matrix([({"rule_group": G1}, [(0, 4), (60, 4), (120, 4)]), ({"rule_group": G2}, [(0, 0)])])
    t = derived(tmp_path, rule_missed=flat)
    assert t["missed_total"] == 0 and t["missed"] == 0


def test_scrape_cap_and_float_noise(tmp_path):
    dur = matrix([({"job": "postfiat"}, [(0, 5.0)]), ({"job": "pft-prometheus"}, [(0, 0.15)])])
    sam = matrix([({"job": "postfiat"}, [(0, 100)]), ({"job": "pft-prometheus"}, [(0, 10)])])
    t = derived(tmp_path, scrape_duration=dur, scrape_samples=sam)
    by = {j["job"]: j for j in t["jobs"]}
    assert by["postfiat"]["dur"] == 8.0  # 2 x 5 = 10 -> cap 8
    assert by["pft-prometheus"]["dur"] == 0.3  # 2 x 0.15 = 0.30000000000000004 must not become 0.31
    assert by["pft-prometheus"]["samples"] == 15 and t["samples_default"] == 150


def test_job_without_samples_is_refused(tmp_path):
    with pytest.raises(bs.BaselineError, match="no scrape_samples_scraped"):
        derived(tmp_path, scrape_samples=matrix([({"job": "other"}, [(0, 1)])]))


def test_no_rule_groups_is_refused(tmp_path):
    with pytest.raises(bs.BaselineError):
        derived(tmp_path, rule_duration=matrix([]), rule_interval=matrix([]))


def test_re2_escape():
    assert dt.re2_escape("a.b-c|d(e)") == r"a\.b-c\|d\(e\)"
    assert dt.re2_escape("postfiat") == "postfiat"


def test_rules_carry_every_threshold(tmp_path):
    t = derived(tmp_path)
    r = dt.render_rules(t)
    assert r.count("notify: digest") == 5 and "notify: page" not in r
    for name in (
        "PFTRuleGroupSlow",
        "PFTRuleGroupMissedIterations",
        "PFTRuleGroupStale",
        "PFTScrapeSlow",
        "PFTScrapeSamplesHigh",
    ):
        assert f"- alert: {name}\n" in r
    assert '/ prometheus_rule_group_interval_seconds{job="pft-prometheus"} > 0.5\n' in r
    assert "[1h]) > 60\n" in r
    assert 'scrape_duration_seconds{job="postfiat"} > 1.4\n' in r
    assert 'scrape_samples_scraped{job!~"postfiat"} > 9962\n' in r


def test_cli_table_rules_check(tmp_path):
    (tmp_path / "b").mkdir()
    d = write_set(str(tmp_path / "b"))
    p = run(d)
    assert p.returncode == 0 and "| PFTRuleGroupSlow |" in p.stdout and p.stdout.endswith("|\n")
    rules = run("--rules", d)
    assert rules.returncode == 0
    good = tmp_path / "good.yml"
    good.write_text(rules.stdout)
    ok = run("--check", d, str(good))
    assert ok.returncode == 0 and ok.stdout.startswith("OK ")
    bad = tmp_path / "bad.yml"
    bad.write_text(rules.stdout.replace("> 60\n", "> 61\n"))
    assert run("--check", d, str(bad)).returncode == 1
    assert run("--check", d, str(tmp_path / "missing.yml")).returncode == 2


@pytest.mark.parametrize("args", [[], ["--rules"], ["--check", "x"], ["a", "b"]])
def test_cli_usage(args):
    p = run(*args)
    assert p.returncode == 2 and "derive_thresholds.py" in p.stderr


def test_cli_bad_baseline(tmp_path):
    p = run(str(tmp_path))
    assert p.returncode == 1 and p.stderr.startswith("derive_thresholds: ")
