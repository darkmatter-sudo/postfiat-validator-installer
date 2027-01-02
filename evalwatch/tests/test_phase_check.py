"""Offline tests for evalwatch/phase_check.py (baseline maxima vs a finer sampling)."""

import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, HERE)

from test_evalwatch import matrix, write_set

SCRIPT = os.path.join(ROOT, "phase_check.py")


def run(*args):
    return subprocess.run([sys.executable, "-I", SCRIPT, *args], check=False, capture_output=True, text=True)


def mk(tmp_path, name, **over):
    d = tmp_path / name
    d.mkdir()
    return write_set(str(d), **over)


def test_pass_when_baseline_holds_every_fine_max(tmp_path):
    base = mk(tmp_path, "base")
    fine = mk(tmp_path, "fine")  # identical data: every max equal
    p = run(base, fine)
    assert p.returncode == 0 and p.stdout.rstrip().endswith("RESULT PASS fails=0")
    assert "CHECK ok   job postfiat duration: baseline max 0.7 >= fine max 0.7" in p.stdout


def test_fail_names_the_series_a_fine_spike_exceeds(tmp_path):
    base = mk(tmp_path, "base")
    spike = matrix([({"job": "postfiat", "instance": "x"}, [(0, 0.5), (60, 3.27)])])
    fine = mk(tmp_path, "fine", scrape_duration=spike)
    p = run(base, fine)
    assert p.returncode == 1
    assert "CHECK FAIL job postfiat duration: baseline max 0.7 >= fine max 3.27" in p.stdout
    assert "CHECK FAIL baseline max >= fine max for all 6 series (1 below)" in p.stdout


def test_fail_when_fine_window_is_outside(tmp_path):
    base = mk(tmp_path, "base")
    late = matrix([({"job": "postfiat", "instance": "x"}, [(600, 0.5)])])
    fine = mk(tmp_path, "fine", scrape_duration=late)
    p = run(base, fine)
    assert p.returncode == 1 and "CHECK FAIL fine window" in p.stdout


def test_fail_when_series_differ(tmp_path):
    base = mk(tmp_path, "base")
    other = matrix(
        [({"job": "other", "instance": "y"}, [(0, 0.1)]), ({"job": "postfiat", "instance": "x"}, [(0, 0.5)])]
    )
    fine = mk(tmp_path, "fine", scrape_duration=other)
    p = run(base, fine)
    assert p.returncode == 1 and "CHECK FAIL same series in both" in p.stdout


def test_instant_shortfall_is_observed_not_graded(tmp_path):
    base = mk(tmp_path, "base")
    spike = matrix([({"job": "postfiat", "instance": "x"}, [(0, 0.5), (60, 0.7)])])
    fine = mk(tmp_path, "fine", scrape_duration=spike)
    low = matrix([({"job": "postfiat", "instance": "x"}, [(0, 0.5)])])
    inst = mk(tmp_path, "inst", scrape_duration=low)
    p = run(base, fine, inst)
    assert p.returncode == 0
    assert "OBSERVED   job postfiat duration: instant max 0.5 < fine max 0.7" in p.stdout


def test_usage_and_unreadable(tmp_path):
    assert run().returncode == 2
    assert run(str(tmp_path)).returncode == 2
    p = run(str(tmp_path / "a"), str(tmp_path / "b"))
    assert p.returncode == 2 and p.stderr.startswith("phase_check: ")
