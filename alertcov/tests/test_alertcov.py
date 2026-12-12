"""pytest suite for alertcov/check_alertcov.py.

Synthetic repos (tmp_path) exercise a passing and a failing case of each check C1-C5 and the allowlist rules;
mutation tests delete one firing, quiet or hold eval from a copy of a real tests file and expect exactly that
finding. A fake router stands in for amtool except in the tests marked `amtool` (real pinned container)."""

import os
import shutil
import subprocess
import sys

import pytest
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ALERTCOV = os.path.dirname(HERE)
REPO = os.path.dirname(ALERTCOV)
sys.path.insert(0, ALERTCOV)

import check_alertcov as ac  # noqa: E402

INTENT = os.path.join(ALERTCOV, "intent.tsv")

AM = """route:
  receiver: fallback
  routes:
    - matchers: ['pipeline="alertpath"']
      receiver: alertpath
    - matchers: ['page="yes"']
      receiver: page
    - matchers: ['notify="digest"']
      receiver: digest
    - matchers: ['severity=~"critical|warning|info"']
      receiver: digest
receivers:
  - name: fallback
  - name: page
  - name: digest
  - name: alertpath
"""

RULES = """groups:
  - name: g
    rules:
      - alert: HeldAlert
        expr: x == 0
        for: 5m
        labels: {severity: warning}
        annotations: {summary: "s", description: "d"}
      - alert: InstantAlert
        expr: y > 1
        labels: {severity: critical, page: "yes"}
        annotations: {summary: "s", description: "d"}
"""


def make_tests_doc():
    fire_h = [{"exp_labels": {"severity": "warning"}}]
    fire_i = [{"exp_labels": {"severity": "critical", "page": "yes"}}]
    return {
        "rule_files": ["demo.rules.yml"],
        "evaluation_interval": "1m",
        "tests": [
            {
                "interval": "1m",
                "input_series": [{"series": "x", "values": "0x10"}],
                "alert_rule_test": [
                    {"eval_time": "4m", "alertname": "HeldAlert", "exp_alerts": []},
                    {"eval_time": "5m", "alertname": "HeldAlert", "exp_alerts": fire_h},
                ],
            },
            {
                "interval": "1m",
                "input_series": [{"series": "x", "values": "1x10"}, {"series": "y", "values": "0x10"}],
                "alert_rule_test": [
                    {"eval_time": "10m", "alertname": "HeldAlert", "exp_alerts": []},
                    {"eval_time": "1m", "alertname": "InstantAlert", "exp_alerts": []},
                ],
            },
            {
                "interval": "1m",
                "input_series": [{"series": "y", "values": "5x3"}],
                "alert_rule_test": [{"eval_time": "1m", "alertname": "InstantAlert", "exp_alerts": fire_i}],
            },
        ],
    }


def fake_router(intent_override=None):
    """Mimics AM above: first matching child route, else the root receiver."""

    def route(root, am_rel, sets):
        out = []
        for s in sets:
            if intent_override and s.get("alertname") in intent_override:
                out.append(intent_override[s["alertname"]])
            elif s.get("pipeline") == "alertpath":
                out.append("alertpath")
            elif s.get("page") == "yes":
                out.append("page")
            elif s.get("notify") == "digest" or s.get("severity") in ("critical", "warning", "info"):
                out.append("digest")
            else:
                out.append("fallback")
        return out

    return route


def write_repo(root, rules=RULES, tests=None, am=AM, extra=None):
    d = root / "alerts"
    d.mkdir(parents=True, exist_ok=True)
    (d / "demo.rules.yml").write_text(rules)
    (d / "demo.tests.yml").write_text(yaml.safe_dump(tests if tests is not None else make_tests_doc(), sort_keys=False))
    (d / "alertmanager.yml").write_text(am)
    for name, text in (extra or {}).items():
        (d / name).write_text(text)
    return str(root)


def run(root, allow=None, router=None):
    res = ac.audit(root, INTENT, allow, router=router or fake_router())
    return res, {(f.check, f.subject) for f in res.findings if not f.allowed}


@pytest.fixture
def repo(tmp_path):
    return write_repo(tmp_path)


def test_clean_synthetic_repo_has_no_findings(repo):
    res, found = run(repo)
    assert found == set()
    s = ac.summary(res)
    assert (s["alerts"], s["holds"], s["open"], s["rules_files"], s["tests_files"]) == (2, 1, 0, 1, 1)
    assert {r["alert"]: r["C3"] for r in res.rows} == {"HeldAlert": "held", "InstantAlert": "n/a (no for:)"}


def drop(doc, group, alert, t):
    arts = doc["tests"][group]["alert_rule_test"]
    keep = [a for a in arts if not (a["alertname"] == alert and a["eval_time"] == t)]
    assert len(keep) == len(arts) - 1
    doc["tests"][group]["alert_rule_test"] = keep
    return doc


def test_c1_missing_firing(tmp_path):
    _, found = run(write_repo(tmp_path, tests=drop(make_tests_doc(), 2, "InstantAlert", "1m")))
    assert found == {("C1", "InstantAlert")}


def test_c2_missing_quiet(tmp_path):
    _, found = run(write_repo(tmp_path, tests=drop(make_tests_doc(), 1, "InstantAlert", "1m")))
    assert found == {("C2", "InstantAlert")}


def test_c3_quiet_too_early_is_not_a_hold_check(tmp_path):
    doc = make_tests_doc()
    doc["tests"][0]["alert_rule_test"][0]["eval_time"] = "0m"  # 5m before firing: not inside (t, t+5m]? 5m <= 5m
    _, found = run(write_repo(tmp_path, tests=doc))
    assert found == set()  # boundary: t_f == t_q + hold still counts
    doc["tests"][0]["alert_rule_test"][1]["eval_time"] = "6m"  # now 6m after the quiet eval > 5m hold
    _, found = run(write_repo(tmp_path, tests=doc))
    assert found == {("C3", "HeldAlert")}


def test_c3_quiet_and_firing_in_different_groups_do_not_count(tmp_path):
    doc = drop(make_tests_doc(), 0, "HeldAlert", "4m")
    doc["tests"][1]["alert_rule_test"][0]["eval_time"] = "4m"  # quiet at 4m, but on other input series
    _, found = run(write_repo(tmp_path, tests=doc))
    assert found == {("C3", "HeldAlert")}


def test_c4_missing_annotation(tmp_path):
    _, found = run(
        write_repo(
            tmp_path,
            rules=RULES.replace(
                'summary: "s", description: "d"}\n      - alert: Inst', 'summary: "s"}\n      - alert: Inst'
            ),
        )
    )
    assert found == {("C4", "HeldAlert")}


def test_c4_route_to_root_receiver(repo):
    res, found = run(repo, router=fake_router({"InstantAlert": "bridge"}))
    assert found == {("C4", "InstantAlert")}
    assert "routes to bridge not page" in [f for f in res.findings if f.check == "C4"][0].detail


def test_c4_no_intent_for_unknown_severity(tmp_path):
    doc = make_tests_doc()
    doc["tests"][2]["alert_rule_test"][0]["exp_alerts"] = [{"exp_labels": {"severity": "notice"}}]
    rules = RULES.replace('severity: critical, page: "yes"', "severity: notice")
    _, found = run(write_repo(tmp_path, rules=rules, tests=doc))
    assert found == {("C4", "InstantAlert")}


def test_c4_expr_label_from_tests_is_routed(tmp_path):
    """A label the expr adds (seen only in exp_labels) must reach its own intended receiver."""
    doc = make_tests_doc()
    doc["tests"][2]["alert_rule_test"][0]["exp_alerts"] = [{"exp_labels": {"severity": "critical", "notify": "digest"}}]
    rules = RULES.replace(', page: "yes"', "")  # no static page label: the routing intent comes from notify only
    res, found = run(write_repo(tmp_path, rules=rules, tests=doc))
    assert found == set()
    res, found = run(write_repo(tmp_path, rules=rules, tests=doc), router=fake_router({"InstantAlert": "page"}))
    assert found == {("C4", "InstantAlert")}
    assert "notify=digest" in [f for f in res.findings if f.check == "C4"][0].detail


def test_c5_rules_file_not_loaded(tmp_path):
    root = write_repo(
        tmp_path, extra={"orphan.rules.yml": RULES.replace("HeldAlert", "OrphanA").replace("InstantAlert", "OrphanB")}
    )
    _, found = run(root)
    assert ("C5", "alerts/orphan.rules.yml") in found
    assert {c for c, _ in found} == {"C1", "C2", "C3", "C5"}  # its alerts are untested too


def test_c5_missing_rule_file_reference(tmp_path):
    doc = make_tests_doc()
    doc["rule_files"].append("gone.rules.yml")
    _, found = run(write_repo(tmp_path, tests=doc))
    assert found == {("C5", "alerts/demo.tests.yml")}


def write_allow(tmp_path, *rows):
    p = tmp_path / "allow.tsv"
    p.write_text("# header\n" + "".join("\t".join(r) + "\n" for r in rows))
    return str(p)


def test_allow_suppresses_and_stale_counts_open(tmp_path):
    root = write_repo(tmp_path / "r", tests=drop(make_tests_doc(), 1, "InstantAlert", "1m"))
    allow = write_allow(tmp_path, ("InstantAlert", "C2", "an instant alert with a reason long enough"))
    res, found = run(root, allow)
    assert found == set() and ac.summary(res)["allowed"] == 1 and ac.summary(res)["open"] == 0
    allow = write_allow(tmp_path, ("HeldAlert", "C2", "nothing to allow here so this row is stale"))
    res, _ = run(root, allow)
    assert len(res.stale) == 1 and ac.summary(res)["open"] == 2  # the real C2 finding + the stale row


@pytest.mark.parametrize(
    "row,msg",
    [
        (("*", "C2", "blanket wildcard is never acceptable here"), "blanket"),
        (("PFT.*", "C1", "a regex is a blanket too, refuse it"), "blanket"),
        (("all", "C1", "all is a blanket and is refused"), "blanket"),
        (("InstantAlert", "C9", "unknown check id is refused here"), "check must be"),
        (("InstantAlert", "C2", "too short"), "reason"),
        (("InstantAlert", "C2"), "need alert"),
    ],
)
def test_allow_rejects_blankets_and_vague_rows(repo, tmp_path, row, msg):
    with pytest.raises(ac.UsageError, match=msg):
        run(repo, write_allow(tmp_path, row))


def test_exit_codes(monkeypatch, tmp_path, repo):
    monkeypatch.setattr(ac, "amtool_routes", fake_router())
    empty = write_allow(tmp_path)
    assert ac.main(["--root", repo, "--allow", empty]) == 0
    bad = write_repo(tmp_path / "bad", tests=drop(make_tests_doc(), 2, "InstantAlert", "1m"))
    assert ac.main(["--root", bad, "--allow", empty]) == 1
    assert ac.main(["--root", repo, "--allow", str(tmp_path / "missing.tsv")]) == 2


def test_tsv_and_md_reports(monkeypatch, tmp_path, repo):
    monkeypatch.setattr(ac, "amtool_routes", fake_router())
    tsv, md = tmp_path / "r.tsv", tmp_path / "r.md"
    assert ac.main(["--root", repo, "--no-allow", "--tsv", str(tsv), "--md", str(md)]) == 0
    lines = tsv.read_text().splitlines()
    assert lines[0].split("\t") == ["alert", "file", "line", "for_s", "C1", "C2", "C3", "C4", "C5"]
    assert lines[1].startswith("HeldAlert\talerts/demo.rules.yml\t4\t300\t1 firing\t2 quiet\theld\t")
    assert "| InstantAlert | alerts/demo.rules.yml:9 |" in md.read_text()


@pytest.mark.parametrize("text,sec", [("0s", 0), ("90s", 90), ("1h30m", 5400), ("2h", 7200), ("1d", 86400), (15, 15)])
def test_duration(text, sec):
    assert ac.duration(text) == sec


def test_duration_rejects_garbage():
    with pytest.raises(ac.UsageError):
        ac.duration("5 minutes")


# ---- mutation tests on copies of real repo files ----

REAL = ["postfiat.rules.yml", "tests.yml", "fleet.rules.yml", "fleet.tests.yml", "alertmanager.yml"]


def real_copy(tmp_path):
    (tmp_path / "alerts").mkdir()
    for f in REAL:
        shutil.copy(os.path.join(REPO, "alerts", f), tmp_path / "alerts" / f)
    return str(tmp_path)


def mutate(root, tests_file, alert, t, firing):
    p = os.path.join(root, "alerts", tests_file)
    with open(p) as fh:
        doc = yaml.safe_load(fh)
    hits = 0
    for g in doc["tests"]:
        arts = g.get("alert_rule_test") or []
        keep = [
            a
            for a in arts
            if not (a["alertname"] == alert and a["eval_time"] == t and bool(a.get("exp_alerts")) == firing)
        ]
        hits += len(arts) - len(keep)
        g["alert_rule_test"] = keep
    assert hits == 1, f"{alert}@{t} matched {hits} evals"
    with open(p, "w") as fh:
        yaml.safe_dump(doc, fh, sort_keys=False)


def test_real_copy_is_clean(tmp_path):
    _, found = run(real_copy(tmp_path))
    assert found == set()


@pytest.mark.parametrize(
    "tests_file,alert,t,firing,expect",
    [
        ("tests.yml", "PFTContainerRestarted", "8m", True, "C1"),  # its only firing eval
        ("tests.yml", "PFTContainerRestartLoop", "17m", False, "C2"),  # its only quiet eval
        ("fleet.tests.yml", "PFTFleetCheckStale", "4h10m", False, "C3"),  # the hold eval (4h quiet stays)
        ("fleet.tests.yml", "PFTFleetDriftStale", "24h5m", False, "C3"),
    ],
)
def test_mutation_deleting_one_case_reports_exactly_it(tmp_path, tests_file, alert, t, firing, expect):
    root = real_copy(tmp_path)
    mutate(root, tests_file, alert, t, firing)
    _, found = run(root)
    assert found == {(expect, alert)}


def held_postfiat_alerts():
    with open(os.path.join(REPO, "alerts", "postfiat.rules.yml")) as fh:
        rules = [r for g in yaml.safe_load(fh)["groups"] for r in g["rules"]]
    return [(r["alert"], ac.duration(r["for"])) for r in rules if r.get("for")]


@pytest.mark.parametrize("alert,hold", held_postfiat_alerts())
def test_mutation_every_generated_hold_eval(tmp_path, alert, hold):
    """gen_tests.py puts the hold quiet eval one interval (1m) before the hold ends; removing it opens C3 only."""
    root = real_copy(tmp_path)
    start = 60 if alert == "PFTDiskWillFillIn24h" else 0
    mutate(root, "tests.yml", alert, f"{int((start + hold - 60) // 60)}m", False)
    _, found = run(root)
    assert found == {("C3", alert)}


# ---- real amtool in the pinned throwaway container ----


def docker_ok():
    try:
        return subprocess.run(["docker", "image", "inspect", ac.AM_IMAGE], capture_output=True).returncode == 0
    except OSError:
        return False


amtool = pytest.mark.skipif(not docker_ok(), reason="docker or the pinned Alertmanager image is not available")


@amtool
def test_amtool_routes_repo_config():
    sets = [
        {"alertname": "A", "severity": "critical"},
        {"alertname": "B", "severity": "warning", "notify": "digest"},
        {"alertname": "PFTAlertPipelineWatchdog", "severity": "none", "pipeline": "alertpath"},
        {"alertname": "C"},
        {"alertname": "D", "severity": "info", "note": 'it\'s "quoted" \\ {{ $labels.x }}'},
        {"alertname": "E", "severity": "critical", "page": "yes"},
        {"alertname": "F", "severity": "warning", "page": "no"},
    ]
    # quiet-alerts policy: only page="yes" reaches the pushing receiver; no severity at all -> the silent fallback
    assert ac.amtool_routes(REPO, "alerts/alertmanager.yml", sets) == [
        "digest",
        "digest",
        "alertpath",
        "fallback",
        "digest",
        "page",
        "digest",
    ]


@amtool
def test_amtool_end_to_end_synthetic(repo, tmp_path):
    res = ac.audit(repo, INTENT, None)
    assert ac.summary(res)["open"] == 0
    broken = write_repo(tmp_path / "b", am=AM.replace("critical|warning", "critical"))
    res = ac.audit(broken, INTENT, None)
    assert {(f.check, f.subject) for f in res.findings} == {("C4", "HeldAlert")}
    # risk R3 of the quiet-alerts plan: a typo in the page route must not silently stop paging
    nopage = write_repo(tmp_path / "c", am=AM.replace('page="yes"', 'page="ye"'))
    res = ac.audit(nopage, INTENT, None)
    assert {(f.check, f.subject) for f in res.findings} == {("C4", "InstantAlert")}
