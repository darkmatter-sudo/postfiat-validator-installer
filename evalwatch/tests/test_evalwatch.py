"""Offline tests for evalwatch/baseline_summary.py and fetch-baseline.sh usage (no Prometheus needed)."""

import json
import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)

import baseline_summary as bs

G1 = "/etc/pft-alerts/a.rules.yml;a"
G2 = "/etc/pft-alerts/b.rules.yml;b"


def matrix(series):
    return {
        "status": "success",
        "data": {
            "resultType": "matrix",
            "result": [{"metric": m, "values": [[t, str(v)] for t, v in pts]} for m, pts in series],
        },
    }


def write_set(d, **over):
    base = {
        "rule_duration": matrix(
            [({"rule_group": G1}, [(0, 0.1), (60, 0.2), (120, 0.3)]), ({"rule_group": G2}, [(0, 1.0), (60, 2.0)])]
        ),
        "rule_interval": matrix([({"rule_group": G1}, [(0, 15), (60, 15)]), ({"rule_group": G2}, [(0, 60)])]),
        "rule_missed": matrix(
            [({"rule_group": G1}, [(0, 0), (60, 2), (120, 0), (180, 1)]), ({"rule_group": G2}, [(0, 5)])]
        ),
        "rule_age": matrix([({"rule_group": G1}, [(0, 3), (60, 20)]), ({"rule_group": G2}, [(0, 50)])]),
        "scrape_duration": matrix([({"job": "postfiat", "instance": "x"}, [(0, 0.5), (60, 0.7)])]),
        "scrape_samples": matrix([({"job": "postfiat", "instance": "x"}, [(0, 6600), (60, 6641)])]),
    }
    base.update(over)
    for name, doc in base.items():
        with open(os.path.join(d, name + ".json"), "w") as f:
            json.dump(doc, f)
    return d


@pytest.mark.parametrize("p,exp", [(50, 2), (99, 4), (100, 4), (25, 1), (30, 2), (1, 1)])
def test_nearest_rank_boundaries(p, exp):
    assert bs.nearest_rank([1, 2, 3, 4], p) == exp


@pytest.mark.parametrize("p", [0, -1, 100.1])
def test_nearest_rank_rejects_out_of_range(p):
    with pytest.raises(bs.BaselineError):
        bs.nearest_rank([1], p)


def test_nearest_rank_rejects_empty():
    with pytest.raises(bs.BaselineError):
        bs.nearest_rank([], 50)


def test_missed_counts_positive_steps_and_ignores_reset():
    assert bs.missed([(0, 0), (60, 2), (120, 0), (180, 1)]) == 3
    assert bs.missed([(0, 5)]) == 0
    assert bs.missed([]) == 0


def test_summarize_values(tmp_path):
    s = bs.summarize(write_set(str(tmp_path)))
    g1, g2 = s["groups"]
    assert g1["group"] == G1 and g1["interval"] == 15
    assert g1["dur"] == {"n": 3, "p50": 0.2, "p99": 0.3, "max": 0.3}
    assert g1["ratio_max"] == pytest.approx(0.3 / 15)
    assert g1["missed"] == 3 and g2["missed"] == 0
    assert g2["age"]["max"] == 50
    assert s["jobs"][0]["samples"]["max"] == 6641
    assert (s["start"], s["end"], s["points"]) == (0, 180, 4)


def test_render_is_deterministic_and_complete(tmp_path):
    d = write_set(str(tmp_path))
    a = bs.render(bs.summarize(d))
    b = bs.render(bs.summarize(d))
    assert a == b
    assert f"| `{G1}` | 15 | 0.2000 | 0.3000 | 0.3000 | 0.0200 | 3 | 20.0 | 20.0 |" in a
    assert "| `postfiat` | 0.5000 | 0.7000 | 0.7000 | 6600 | 6641 | 6641 |" in a
    assert "- missed iterations, all groups: 3" in a
    assert "- largest max / interval: 0.0333" in a


def test_group_without_interval_or_age_renders_dashes(tmp_path):
    d = write_set(
        str(tmp_path),
        rule_interval=matrix([({"rule_group": G1}, [(0, 15)])]),
        rule_age=matrix([({"rule_group": G1}, [(0, 3)])]),
    )
    out = bs.render(bs.summarize(d))
    assert f"| `{G2}` | - | 1.0000 | 2.0000 | 2.0000 | - | 0 | - | - |" in out


@pytest.mark.parametrize(
    "doc,msg",
    [
        ({"status": "error"}, "not a successful matrix"),
        ({"status": "success", "data": {"resultType": "vector", "result": []}}, "not a successful matrix"),
        (matrix([({"job": "x"}, [(0, 1)])]), "without label rule_group"),
        (matrix([({"rule_group": G1}, [(0, "NaN")])]), "non-finite"),
        (matrix([({"rule_group": G1}, [(0, "+Inf")])]), "non-finite"),
    ],
)
def test_load_rejects_bad_input(tmp_path, doc, msg):
    d = write_set(str(tmp_path), rule_duration=doc)
    with pytest.raises(bs.BaselineError, match=msg):
        bs.summarize(d)


def test_no_samples_is_an_error(tmp_path):
    empty = matrix([])
    d = write_set(str(tmp_path), **{k: empty for k in bs.FILES})
    with pytest.raises(bs.BaselineError, match="no samples"):
        bs.summarize(d)


def run(*args):
    return subprocess.run(
        [sys.executable, "-I", os.path.join(ROOT, "baseline_summary.py"), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def test_cli_exit_codes(tmp_path):
    assert run().returncode == 2
    assert run(str(tmp_path)).returncode == 1  # no files
    assert "rule_duration.json" in run(str(tmp_path)).stderr
    d = write_set(str(tmp_path))
    r = run(d)
    assert r.returncode == 0 and r.stdout.startswith("# evalwatch baseline summary")


def test_fetch_usage_exit_2():
    r = subprocess.run(
        ["bash", os.path.join(ROOT, "fetch-baseline.sh"), "1", "2"], capture_output=True, text=True, check=False
    )
    assert r.returncode == 2 and "usage" in r.stderr


@pytest.mark.parametrize(
    "env,step,msg",
    [
        ({}, "60", "STEP must be a Prometheus duration"),
        ({}, "0s", "STEP must be a Prometheus duration"),
        ({}, "1m30s", "STEP must be a Prometheus duration"),
        ({"FETCH_MODE": "raw"}, "60s", "FETCH_MODE must be max or instant"),
    ],
)
def test_fetch_refuses_bad_step_and_mode(tmp_path, env, step, msg):
    r = subprocess.run(
        ["bash", os.path.join(ROOT, "fetch-baseline.sh"), "1", "2", step, str(tmp_path / "out")],
        capture_output=True,
        text=True,
        check=False,
        env={**os.environ, **env},
    )
    assert r.returncode == 2 and msg in r.stderr and not (tmp_path / "out").exists()
