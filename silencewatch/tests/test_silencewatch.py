"""Known-answer tests for silencewatch.py. Run from the repo root: python3 -m pytest -q -p no:cacheprovider silencewatch/tests
SILENCEWATCH_PY selects the module under test (tests/mutants.py points it at a mutated copy)."""

import importlib.util
import json
import os
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.environ.get("SILENCEWATCH_PY", os.path.join(HERE, "..", "silencewatch.py"))
spec = importlib.util.spec_from_file_location("silencewatch", SRC)
sw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sw)

NOW = 1798300000.0  # 2026-12-26T19:46:40Z
H = 3600


def iso(t):
    return sw.datetime.utcfromtimestamp(t).strftime("%Y-%m-%dT%H:%M:%S.123Z")


def m(name, value, regex=False, equal=True):
    return {"name": name, "value": value, "isRegex": regex, "isEqual": equal}


def sil(sid, matchers, start=-600, dur=1800, comment="task_x planned restart of the node", state="active"):
    return {
        "id": sid,
        "matchers": matchers,
        "startsAt": iso(NOW + start),
        "endsAt": iso(NOW + start + dur),
        "createdBy": "test",
        "comment": comment,
        "status": {"state": state},
    }


def alert(labels, silenced_by=(), state=None):
    st = state or ("suppressed" if silenced_by else "active")
    return {"labels": labels, "status": {"state": st, "silencedBy": list(silenced_by), "inhibitedBy": []}}


def rule(name, **labels):
    return {"type": "alerting", "name": name, "labels": labels}


RULES = {
    "status": "success",
    "data": {
        "groups": [
            {
                "name": "g",
                "rules": [
                    rule("PFTNodeNotFull", severity="critical", page="yes"),
                    rule("PFTDiskSpaceCritical", severity="critical", page="yes"),
                    rule("PFTJobFailed", severity="warning"),
                    rule("PFTJobStale", severity="warning"),
                    rule("PFTKernelWarning", severity="warning"),
                    rule("PFTAlertPipelineWatchdog", severity="none", pipeline="alertpath"),
                    {"type": "recording", "name": "job:up:sum"},
                ],
            }
        ]
    },
}
WATCHDOG = alert({"alertname": "PFTAlertPipelineWatchdog", "pipeline": "alertpath", "severity": "none"})


def run(silences, alerts=(WATCHDOG,), max_duration=24 * H, min_comment=10, broad_rules=5):
    return sw.analyze(silences, list(alerts), sw.load_rules(RULES), NOW, max_duration, min_comment, broad_rules)


def findings(silence, **kw):
    out = run([silence], **kw)
    assert len(out) == 1
    return out[0]["findings"]


# --- matcher semantics (=, !=, =~, !~; anchored; absent label = "") ---------------------------------------------
def test_equal_and_not_equal():
    lab = {"alertname": "PFTJobFailed"}
    assert sw.Matcher(m("alertname", "PFTJobFailed")).matches(lab)
    assert not sw.Matcher(m("alertname", "PFTJob")).matches(lab)
    assert not sw.Matcher(m("alertname", "PFTJobFailed", equal=False)).matches(lab)
    assert sw.Matcher(m("alertname", "PFTJob", equal=False)).matches(lab)


def test_regex_anchored_both_ends():
    lab = {"alertname": "PFTJobFailed"}
    assert not sw.Matcher(m("alertname", "PFTJob", regex=True)).matches(lab)
    assert not sw.Matcher(m("alertname", "JobFailed", regex=True)).matches(lab)
    assert sw.Matcher(m("alertname", "PFTJob.*", regex=True)).matches(lab)
    assert sw.Matcher(m("alertname", "PFTJobStale|PFTJobFailed", regex=True)).matches(lab)


def test_not_regex():
    lab = {"alertname": "PFTJobFailed"}
    assert not sw.Matcher(m("alertname", "PFTJob.*", regex=True, equal=False)).matches(lab)
    assert sw.Matcher(m("alertname", "PFTJob", regex=True, equal=False)).matches(lab)


def test_absent_label_is_empty_string():
    lab = {"alertname": "A"}
    assert sw.Matcher(m("host", "x", equal=False)).matches(lab)
    assert sw.Matcher(m("host", ".*", regex=True)).matches(lab)
    assert not sw.Matcher(m("host", ".+", regex=True)).matches(lab)
    assert sw.Matcher(m("host", "")).matches(lab)


def test_isequal_absent_means_true():
    mm = sw.Matcher({"name": "alertname", "value": "A", "isRegex": False})
    assert mm.op() == "=" and mm.matches({"alertname": "A"}) and not mm.matches({"alertname": "B"})


def test_matcher_text():
    assert [str(sw.Matcher(m("a", "1", r, e))) for r in (False, True) for e in (True, False)] == [
        'a="1"',
        'a!="1"',
        'a=~"1"',
        'a!~"1"',
    ]


def test_against_rule_yes_no_maybe():
    static = {"alertname": "PFTJobFailed", "severity": "warning"}
    assert sw.Matcher(m("alertname", "PFTJob.*", regex=True)).against_rule(static) == sw.YES
    assert sw.Matcher(m("severity", "critical")).against_rule(static) == sw.NO
    assert sw.Matcher(m("host", "validator")).against_rule(static) == sw.MAYBE


def test_bad_regex_is_input_error():
    with pytest.raises(sw.InputError):
        sw.Matcher(m("alertname", "(", regex=True))


# --- findings: each one, at its boundary, with a negative control ----------------------------------------------------
def test_clean_silence_has_no_finding():
    assert findings(sil("s1", [m("alertname", "PFTJobFailed"), m("host", "sentry")])) == []


def test_long_boundary():
    assert "LONG" not in findings(sil("s1", [m("alertname", "PFTJobFailed")], dur=24 * H))
    assert "LONG" in findings(sil("s1", [m("alertname", "PFTJobFailed")], dur=24 * H + 1))
    assert "LONG" in findings(sil("s1", [m("alertname", "PFTJobFailed")], dur=900), max_duration=600)


def test_no_reason_boundary():
    assert "NO_REASON" in findings(sil("s1", [m("alertname", "PFTJobFailed")], comment="  123456789  "))
    assert "NO_REASON" not in findings(sil("s1", [m("alertname", "PFTJobFailed")], comment="1234567890"))
    assert "NO_REASON" in findings(sil("s1", [m("alertname", "PFTJobFailed")], comment=""))


def test_broad_boundary():
    # PFTJob.* covers 2 rules, severity=warning covers 3, PFTJob|PFTKernel|Disk|Node covers 5
    assert "BROAD" not in findings(sil("s1", [m("severity", "warning")]))
    five = m("alertname", "PFTJob.*|PFTKernel.*|PFTDisk.*|PFTNode.*", regex=True)
    assert "BROAD" in findings(sil("s1", [five]))
    assert "BROAD" not in findings(sil("s1", [five]), broad_rules=6)


def test_host_only_silence_is_broad_and_page_but_not_watchdog():
    # the playbook's maintenance shape: a matcher only on a label no rule sets statically -> may cover every rule;
    # the live watchdog has no host label, so host="validator" cannot match it
    f = findings(sil("s1", [m("host", "validator")]))
    assert f == ["BROAD", "PAGE"]


def test_page_finding_names_the_page_rules():
    out = run([sil("s1", [m("alertname", "PFTNode.*", regex=True)])])[0]
    assert out["findings"] == ["PAGE"] and out["page_rules_covered"] == ["PFTNodeNotFull"]
    assert findings(sil("s1", [m("alertname", "PFTNode.*", regex=True), m("page", "yes", equal=False)])) == []


def test_watchdog_live_labels_decide():
    assert "WATCHDOG" in findings(sil("s1", [m("pipeline", "alertpath")]))
    assert "WATCHDOG" not in findings(sil("s1", [m("alertname", "PFTAlertPipelineWatchdog"), m("host", "x")]))


def test_watchdog_falls_back_to_rule_when_not_live():
    s = sil("s1", [m("alertname", "PFTAlertPipelineWatchdog"), m("host", "x")])
    assert "WATCHDOG" in findings(s, alerts=())


def test_hiding_uses_alertmanager_silenced_by():
    a = alert({"alertname": "PFTJobFailed", "host": "sentry", "severity": "warning"}, silenced_by=["s1"])
    out = run([sil("s1", [m("alertname", "PFTJobFailed")])], alerts=(WATCHDOG, a))[0]
    assert out["findings"] == ["HIDING"] and out["matcher_disagreements"] == 0 and out["hidden_page_alerts"] == 0
    other = alert({"alertname": "PFTJobFailed", "host": "sentry", "severity": "warning"}, silenced_by=["s2"])
    out = run([sil("s1", [m("alertname", "PFTKernelWarning")])], alerts=(WATCHDOG, other))[0]
    assert out["findings"] == [] and out["matcher_disagreements"] == 0


def test_hidden_page_alert_counted():
    a = alert({"alertname": "PFTNodeNotFull", "page": "yes", "severity": "critical"}, silenced_by=["s1"])
    out = run([sil("s1", [m("alertname", "PFTNodeNotFull")])], alerts=(WATCHDOG, a))[0]
    assert out["findings"] == ["PAGE", "HIDING"] and out["hidden_page_alerts"] == 1


def test_disagreement_when_alertmanager_differs():
    # AM says s1 silences an alert our matchers do not match -> counted, never hidden
    a = alert({"alertname": "PFTKernelWarning", "severity": "warning"}, silenced_by=["s1"])
    out = run([sil("s1", [m("alertname", "PFTJobFailed")])], alerts=(WATCHDOG, a))[0]
    assert out["matcher_disagreements"] == 1 and "HIDING" in out["findings"]


def test_only_active_silences():
    assert (
        run(
            [
                sil("p", [m("host", "x")], start=600, state="pending"),
                sil("e", [m("host", "x")], start=-7200, state="expired"),
            ]
        )
        == []
    )


def test_silence_without_matcher_is_error():
    with pytest.raises(sw.InputError):
        run([sil("s1", [])])


def test_time_parsing_offsets_and_fraction():
    ist = "2026-12-26T13:30:00+05:30"  # pubscan:allow=utc-offset
    assert sw.parse_time("2026-12-26T08:00:00Z") == sw.parse_time(ist)
    assert sw.parse_time("2026-12-26T08:00:00.5Z") - sw.parse_time("2026-12-26T08:00:00Z") == 0.5
    with pytest.raises(sw.InputError):
        sw.parse_time("yesterday")


def test_duration_parsing():
    assert [sw.parse_duration(x) for x in ("90s", "15m", "24h", "2d")] == [90, 900, 86400, 172800]


def test_rules_api_must_succeed_and_have_alerting_rules():
    with pytest.raises(sw.InputError):
        sw.load_rules({"status": "error"})
    with pytest.raises(sw.InputError):
        sw.load_rules({"status": "success", "data": {"groups": [{"rules": [{"type": "recording", "name": "r"}]}]}})


# --- CLI: exit codes 0/1/2, table, JSON, textfile -------------------------------------------------------------------
def write_fixture(d, silences, alerts=(WATCHDOG,), rules=RULES):
    for name, doc in (("silences.json", silences), ("alerts.json", list(alerts)), ("rules.json", rules)):
        (d / name).write_text(json.dumps(doc))
    return str(d)


def cli(*args):
    p = subprocess.run(
        [sys.executable, "-I", SRC, "check", "--now", str(NOW), *args], check=False, capture_output=True, text=True
    )
    return p.returncode, p.stdout, p.stderr


def prom(path):
    return {
        ln.rsplit(" ", 1)[0]: ln.rsplit(" ", 1)[1] for ln in open(path).read().splitlines() if not ln.startswith("#")
    }


def test_exit_0_clean(tmp_path):
    fx = write_fixture(tmp_path, [sil("s1", [m("alertname", "PFTJobFailed")])])
    rc, out, _ = cli("--fixture", fx, "--textfile", str(tmp_path / "t.prom"))
    assert rc == 0 and out.splitlines()[-1] == "RESULT: 1 active silence(s), 0 with findings -> exit 0"
    t = prom(tmp_path / "t.prom")
    assert t['pft_silencewatch_up{host="validator"}'] == "1"
    assert t['pft_silencewatch_active_silences{host="validator"}'] == "1"
    assert [t[f'pft_silencewatch_findings{{host="validator",finding="{f}"}}'] for f in sw.FINDINGS] == ["0"] * 6


def test_exit_1_findings_json_and_textfile(tmp_path):
    fx = write_fixture(
        tmp_path, [sil("s1", [m("host", "validator")], comment="x"), sil("s2", [m("alertname", "PFTJobFailed")])]
    )
    rc, out, _ = cli("--fixture", fx, "--format", "json", "--textfile", str(tmp_path / "t.prom"), "--host", "sentry")
    doc = json.loads(out)
    assert (
        rc == 1
        and doc["exit"] == 1
        and [s["findings"] for s in doc["silences"]] == [["NO_REASON", "BROAD", "PAGE"], []]
    )
    t = prom(tmp_path / "t.prom")
    assert t['pft_silencewatch_findings{host="sentry",finding="BROAD"}'] == "1"
    assert t['pft_silencewatch_findings{host="sentry",finding="LONG"}'] == "0"
    assert t['pft_silencewatch_max_remaining_seconds{host="sentry"}'] == "1200"


def test_exit_2_unreadable_writes_up_0(tmp_path):
    fx = write_fixture(tmp_path, [sil("s1", [m("alertname", "(", regex=True)])])
    rc, out, err = cli("--fixture", fx, "--textfile", str(tmp_path / "t.prom"))
    assert rc == 2 and out == "" and err.startswith("ERROR: matcher")
    t = prom(tmp_path / "t.prom")
    assert t == {
        'pft_silencewatch_up{host="validator"}': "0",
        'pft_silencewatch_collect_timestamp_seconds{host="validator"}': str(int(NOW)),
    }


def test_exit_2_api_down(tmp_path):
    rc, _, err = cli("--am", "http://127.0.0.1:9", "--prom", "http://127.0.0.1:9", "--timeout", "2")
    assert rc == 2 and "read failed" in err
