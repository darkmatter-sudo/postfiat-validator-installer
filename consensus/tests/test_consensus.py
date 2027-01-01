"""Consensus participation gauges (../../exporter/pft_exporter.py) and the baseline sampler (../sampler.py).

Run: python3 -m pytest consensus/tests -v
"""

import json
import os
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "exporter"))
sys.path.insert(0, os.path.join(HERE, ".."))
import baseline_margin
import pft_exporter as e
import sampler

UNSET = 4294967295


def metrics(lines):
    """name -> value for the sample lines (comments dropped)."""
    return {ln.split()[0]: ln.split()[1] for ln in lines if not ln.startswith("#")}


def info(proposers=25, quorum=17, drop=()):
    i = {
        "server_state": "full",
        "last_close": {"converge_time_s": 2.0, "proposers": proposers},
        "validation_quorum": quorum,
        "validated_ledger": {"seq": 100, "age": 1},
    }
    for k in drop:
        if k == "proposers":
            del i["last_close"]["proposers"]
        else:
            del i[k]
    return i


# --- exporter: valid, missing, null, non-numeric -------------------------------------------------------------------


def test_valid_values_exported():
    m = metrics(e.consensus_lines(info()))
    assert m == {"pft_last_close_proposers": "25", "pft_validation_quorum": "17"}


def test_zero_is_valid():
    m = metrics(e.consensus_lines(info(proposers=0, quorum=0)))
    assert m == {"pft_last_close_proposers": "0", "pft_validation_quorum": "0"}


@pytest.mark.parametrize("drop", [("proposers",), ("last_close",), ("validation_quorum",)])
def test_missing_field_omits_only_that_series(drop):
    m = metrics(e.consensus_lines(info(drop=drop)))
    if "validation_quorum" in drop:
        assert m == {"pft_last_close_proposers": "25"}
    else:
        assert m == {"pft_validation_quorum": "17"}


def test_null_values_omitted():
    assert e.consensus_lines(info(proposers=None, quorum=None)) == []
    assert e.consensus_lines({"last_close": None, "validation_quorum": None}) == []


@pytest.mark.parametrize("bad", ["25", "", "abc", 25.5, float("nan"), float("inf"), True, False, -1, [25], {"n": 25}])
def test_non_numeric_or_invalid_omitted(bad):
    assert e.consensus_lines(info(proposers=bad, quorum=bad)) == []


def test_last_close_not_a_dict():
    assert metrics(e.consensus_lines({"last_close": "x", "validation_quorum": 17})) == {"pft_validation_quorum": "17"}


def test_quorum_unset_sentinel_omitted_and_boundary_kept():
    assert "pft_validation_quorum" not in metrics(e.consensus_lines(info(quorum=UNSET)))
    assert metrics(e.consensus_lines(info(quorum=UNSET - 1)))["pft_validation_quorum"] == str(UNSET - 1)


def test_help_and_type_precede_each_sample():
    lines = e.consensus_lines(info())
    for name in ("pft_last_close_proposers", "pft_validation_quorum"):
        i = next(n for n, ln in enumerate(lines) if ln.startswith(name + " "))
        assert lines[i - 2].startswith("# HELP " + name + " ")
        assert lines[i - 1] == "# TYPE " + name + " gauge"


def test_render_includes_series_and_every_line_is_valid_exposition(monkeypatch, tmp_path):
    monkeypatch.setattr(e, "fetch_info", lambda: info())
    monkeypatch.setattr(e, "TEXTFILE_DIR", str(tmp_path / "none"))
    monkeypatch.setattr(e, "MAINT_FLAG", str(tmp_path / "noflag"))
    body = e.render()
    assert "\npft_last_close_proposers 25\n" in body
    assert "\npft_validation_quorum 17\n" in body
    assert all(ln.startswith("#") or e.SAMPLE_RE.match(ln) for ln in body.splitlines() if ln)


def test_render_absent_fields_no_series(monkeypatch, tmp_path):
    monkeypatch.setattr(e, "fetch_info", lambda: info(drop=("proposers", "validation_quorum")))
    monkeypatch.setattr(e, "TEXTFILE_DIR", str(tmp_path / "none"))
    monkeypatch.setattr(e, "MAINT_FLAG", str(tmp_path / "noflag"))
    body = e.render()
    assert "pft_last_close_proposers" not in body
    assert "pft_validation_quorum" not in body
    assert "\npft_last_close_converge_seconds 2.0\n" in body


# --- sampler --------------------------------------------------------------------------------------------------------


def test_sampler_parse_valid():
    assert sampler.parse(info()) == {"state": "full", "seq": 100, "proposers": 25, "quorum": 17, "converge_s": 2.0}


@pytest.mark.parametrize("bad", [None, "25", True, -1, 2.5, float("nan")])
def test_sampler_parse_invalid_is_null(bad):
    r = sampler.parse(info(proposers=bad, quorum=bad))
    assert r["proposers"] is None and r["quorum"] is None


def test_sampler_parse_missing_and_sentinel():
    r = sampler.parse({"validation_quorum": UNSET})
    assert r == {"state": None, "seq": None, "proposers": None, "quorum": None, "converge_s": None}


def test_pct_nearest_rank():
    v = list(range(1, 101))
    assert [sampler.pct(v, p) for p in (50, 90, 99, 100)] == [50, 90, 99, 100]
    assert sampler.pct([7], 99) == 7


def test_summarize_dedupes_ledgers_and_counts_failures(tmp_path):
    recs = [
        {
            "ts": "2027-01-01T00:00:00Z",
            "host": "v",
            "ok": True,
            "seq": 1,
            "proposers": 25,
            "quorum": 17,
            "converge_s": 2.0,
        },
        {
            "ts": "2027-01-01T00:00:03Z",
            "host": "v",
            "ok": True,
            "seq": 1,
            "proposers": 1,
            "quorum": 1,
            "converge_s": 9.0,
        },
        {"ts": "2027-01-01T00:00:06Z", "host": "v", "ok": False, "err": "URLError"},
        {
            "ts": "2027-01-01T02:00:00Z",
            "host": "v",
            "ok": True,
            "seq": 2,
            "proposers": 24,
            "quorum": None,
            "converge_s": 3.0,
        },
    ]
    p = tmp_path / "s.jsonl"
    p.write_text("".join(json.dumps(r) + "\n" for r in recs))
    s = sampler.summarize([str(p)])["v"]
    assert (s["samples"], s["failed"], s["distinct_ledgers"], s["hours"]) == (4, 1, 2, 2.0)
    assert s["proposers"] == {"n": 2, "min": 24, "p50": 24, "p90": 25, "p99": 25, "max": 25}
    assert s["quorum"]["n"] == 1
    assert s["converge_s"]["max"] == 3.0


def test_baseline_margin_dedupes_and_counts_slow(tmp_path, capsys):
    p = tmp_path / "b.jsonl"
    rows = [
        {"ok": True, "seq": 1, "proposers": 25, "quorum": 17, "converge_s": 2.0},
        {"ok": True, "seq": 1, "proposers": 20, "quorum": 17, "converge_s": 9.0},  # same ledger: ignored
        {"ok": True, "seq": 2, "proposers": 24, "quorum": 17, "converge_s": 4.0},  # exactly 4 s is not slow
        {"ok": True, "seq": 3, "proposers": None, "quorum": 17, "converge_s": 4.001},
        {"ok": False, "err": "URLError"},
        {"ok": True, "seq": None, "proposers": 1, "quorum": 17, "converge_s": 9.0},
    ]
    p.write_text("".join(json.dumps(r) + "\n" for r in rows))
    m, slow = baseline_margin.margin(str(p))
    assert (m, slow) == ([7, 8], 1)
    assert baseline_margin.main([str(p)]) == 0
    assert capsys.readouterr().out == f"{p}: margin n=2 min=7 max=8 converge_gt_4s=1\n"
    assert baseline_margin.main([]) == 2
