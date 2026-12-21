"""journalcap_audit: grading rules (one red control per rule, boundaries), exit codes, parsers, collectors."""

import copy
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "journalcap_audit.py"
FX = HERE / "fixtures"
sys.path.insert(0, str(HERE.parent))
import journalcap_audit as jc

G = 1 << 30
H = 3600 * 10**6
RULES = [
    "storage_persistent",
    "seal_on",
    "system_cap_explicit",
    "node_share_system",
    "sec_local_days",
    "sec_peer_days",
    "node_local_days",
    "node_peer_days",
    "node_ns_cap_explicit",
    "fs_use_at_caps",
]


def load(name):
    return json.loads((FX / name).read_text())


def run(tmp_path, facts, *extra):
    p = tmp_path / "facts.json"
    p.write_text(facts if isinstance(facts, str) else json.dumps(facts))
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "grade", *extra, str(p)], capture_output=True, text=True, check=False
    )


def fails(facts):
    return sorted(r["rule"] for r in jc.grade(facts)["rules"] if r["result"] == "FAIL")


@pytest.fixture
def good():
    return load("after-synthetic.json")


def test_green_fixture_passes_every_rule(good, tmp_path):
    rep = jc.grade(good)
    assert [r["rule"] for r in rep["rules"]] == RULES
    assert rep["result"] == "PASS" and rep["fails"] == 0
    p = run(tmp_path, good)
    assert p.returncode == 0, p.stdout + p.stderr
    assert p.stdout.rstrip().endswith("RESULT: PASS fails=0")


def test_red_fixture_real_before_capture_fails_the_expected_rules(tmp_path):
    before = load("before-validator.json")
    assert fails(before) == sorted(
        ["system_cap_explicit", "node_share_system", "sec_local_days", "sec_peer_days", "node_peer_days"]
    )
    rep = jc.grade(before)
    m = {r["rule"]: r["measured"] for r in rep["rules"]}
    assert m["node_share_system"] == "68.3%" and m["sec_local_days"] == "2.1 d"
    p = run(tmp_path, before)
    assert p.returncode == 1 and "RESULT: FAIL fails=5" in p.stdout


# each mutation must fail exactly its own rule and nothing else
REDS = {
    "storage_persistent": lambda f: f["journald"].update(Storage="auto"),
    "seal_on": lambda f: f["journald"].update(Seal="no"),
    "system_cap_explicit": lambda f: f["journald"].update(system_cap_explicit=False),
    "node_share_system": lambda f: f["classes_last_hour"]["node"].update(bytes=10**8),
    "sec_local_days": lambda f: f["archives"].update(local={"present": False, "keep_days": 35, "cap_bytes": G}),
    "sec_peer_days": lambda f: f["archives"].update(peer={"present": False, "keep_days": 16, "cap_bytes": G}),
    "node_local_days": lambda f: f["journals"]["node"].update(cap_bytes=G),
    "node_peer_days": lambda f: f["journals"]["peer_node"].update(cap_bytes=G),
    "node_ns_cap_explicit": lambda f: f["journald"].update(node_ns_cap_explicit=False),
    "fs_use_at_caps": lambda f: f["fs"].update(avail_bytes=f["fs"]["avail_bytes"] - 10 * G),
}


@pytest.mark.parametrize("rule", RULES)
def test_red_control_fails_only_its_rule(good, rule, tmp_path):
    f = copy.deepcopy(good)
    REDS[rule](f)
    assert fails(f) == [rule]
    assert run(tmp_path, f).returncode == 1


def test_node_ns_rule_only_when_namespace_in_use(good):
    f = copy.deepcopy(good)
    f["journals"]["node"] = {"present": False, "cap_bytes": None}
    f["journald"]["node_ns_cap_explicit"] = False
    rules = [r["rule"] for r in jc.grade(f)["rules"]]
    assert "node_ns_cap_explicit" not in rules
    # without the namespace, node logs live in the system journal: its projection is the node figure
    m = {r["rule"]: r["measured"] for r in jc.grade(f)["rules"]}
    assert m["node_local_days"] == "5.0 d"


def test_boundaries_exact_target_passes_just_below_fails(good):
    f = copy.deepcopy(good)
    n = f["journals"]["node"]
    n.update(window_bytes=G, window_span_s=86400.0, cap_bytes=2 * G)  # exactly 2.0 d
    assert "node_local_days" not in fails(f)
    n.update(cap_bytes=2 * G - (1 << 20))
    assert fails(f) == ["node_local_days"]
    f = copy.deepcopy(good)
    tot = sum(c["bytes"] for k, c in f["classes_last_hour"].items() if k != "node")
    f["classes_last_hour"]["node"]["bytes"] = tot * 5 // 95  # exactly 5 %
    assert "node_share_system" not in fails(f)
    f["classes_last_hour"]["node"]["bytes"] += 2000
    assert fails(f) == ["node_share_system"]


def test_archive_stale_counts_as_stopped(good):
    f = copy.deepcopy(good)
    f["archives"]["local"]["newest_usec"] = f["now_usec"] - int(2.01 * H)
    assert fails(f) == ["sec_local_days"]
    f["archives"]["local"]["newest_usec"] = f["now_usec"] - int(1.99 * H)
    assert fails(f) == []


def test_archive_cap_too_small_projects_cap_over_rate(good):
    f = copy.deepcopy(good)
    a = f["archives"]["local"]
    a["cap_bytes"] = a["window_bytes"] * 20  # 20 days at the measured rate < 30 d target
    rep = jc.grade(f)
    assert rep["stores"]["archive_local"]["days"] == pytest.approx(20.0)
    assert fails(f) == ["sec_local_days"]


def test_live_journal_alone_can_meet_security_target(good):
    f = copy.deepcopy(good)
    f["archives"]["local"] = {"present": False, "keep_days": 35, "cap_bytes": G}
    f["journals"]["system"].update(cap_bytes=40 * G, disk_bytes=40 * G)
    f["fs"]["size_bytes"] *= 2
    assert "sec_local_days" not in fails(f)


def test_less_than_one_hour_of_data_is_not_a_projection(good):
    f = copy.deepcopy(good)
    n = f["journals"]["node"]
    n.update(window_span_s=1800.0, oldest_usec=f["now_usec"] - H // 2, newest_usec=f["now_usec"])
    assert jc.journal_days(n) is None
    assert fails(f) == ["node_local_days"]


def test_uncapped_peer_store_is_not_a_projection(good):
    f = copy.deepcopy(good)
    f["journals"]["peer_node"]["cap_bytes"] = None
    assert fails(f) == ["node_peer_days"]


def test_json_output_shape(good, tmp_path):
    p = run(tmp_path, good, "--json")
    rep = json.loads(p.stdout)
    assert p.returncode == 0
    assert set(rep) == {"captured_utc", "result", "fails", "rules", "stores", "node_share_pct"}
    assert rep["stores"]["archive_peer"]["days"] == 16.0


@pytest.mark.parametrize(
    "facts",
    ["{not json", json.dumps({"schema": 99}), json.dumps({"schema": 1, "journals": {}})],
    ids=["malformed", "schema", "missing-keys"],
)
def test_unreadable_facts_exit_2(facts, tmp_path):
    p = run(tmp_path, facts)
    assert p.returncode == 2 and "cannot grade" in p.stderr and p.stdout == ""


@pytest.mark.parametrize("argv", [[], ["nope"], ["grade"], ["grade", "--bogus", "x"], ["audit", "--window-hours"]])
def test_usage_errors_exit_2(argv):
    p = subprocess.run([sys.executable, "-I", str(SCRIPT), *argv], capture_output=True, text=True, check=False)
    assert p.returncode == 2


def test_missing_facts_file_exit_2(tmp_path):
    p = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "grade", str(tmp_path / "absent.json")],
        capture_output=True,
        text=True,
        check=False,
    )
    assert p.returncode == 2


def test_audit_without_journalctl_exit_2(tmp_path):
    env = {**os.environ, "PATH": str(tmp_path)}
    p = subprocess.run([sys.executable, "-I", str(SCRIPT), "audit"], capture_output=True, text=True, env=env)
    assert p.returncode == 2 and "missing tool journalctl" in p.stderr


@pytest.mark.parametrize(
    "text,expect",
    [
        ("4G", 4 * G),
        ("3.5G", int(3.5 * G)),
        ("512M", 512 << 20),
        ("100K", 102400),
        ("1024", 1024),
        ("2GiB", 2 * G),
        ("", None),
        ("infinity", None),
    ],
)
def test_parse_size(text, expect):
    assert jc.parse_size(text) == expect


def test_parse_size_rejects_garbage():
    with pytest.raises(ValueError):
        jc.parse_size("4 gigs")


@pytest.mark.parametrize(
    "ident,transport,cls",
    [
        ("postfiatd", "stdout", "node"),
        ("pft-logship-dockerlog@x", "journal", "node"),
        ("x", "audit", "security"),
        ("x", "kernel", "security"),
        ("sshd", "syslog", "security"),
        ("sudo", "syslog", "security"),
        ("postfiatd-x", "journal", "other"),
        ("systemd", "journal", "other"),
    ],
)
def test_classify(ident, transport, cls):
    assert jc.classify(ident, transport, {"postfiatd"}) == cls


HEADER = """File path: {a}
File ID: 0
Head realtime timestamp: Sun 2026-12-20 03:35:53 UTC (663079999ca89)
Tail realtime timestamp: Sun 2026-12-20 05:12:41 UTC (66308f3cc4982)
Disk usage: 120.0M

File path: {b}
Head realtime timestamp: Sun 2026-12-20 05:12:41 UTC (66308f3cc4983)
Tail realtime timestamp: Sun 2026-12-20 06:00:00 UTC (6630999999999)
"""


def stub(tmp_path, body):
    b = tmp_path / "bin"
    b.mkdir(exist_ok=True)
    s = b / "journalctl"
    s.write_text("#!/bin/sh\n" + body)
    s.chmod(0o755)
    return {**os.environ, "PATH": f"{b}:{os.environ['PATH']}"}


def test_header_files_parses_times_and_sizes_files(tmp_path, monkeypatch):
    a, b = tmp_path / "a.journal", tmp_path / "b.journal"
    a.write_bytes(b"x" * 8192)
    b.write_bytes(b"")
    (tmp_path / "hdr.txt").write_text(HEADER.format(a=a, b=b))
    monkeypatch.setattr(os, "environ", stub(tmp_path, f'cat "{tmp_path}/hdr.txt"\n'))
    files = jc.header_files(["--directory", str(tmp_path)])
    assert [(f[1], f[2]) for f in files] == [(0x663079999CA89, 0x66308F3CC4982), (0x66308F3CC4983, 0x6630999999999)]
    assert files[0][0] >= 8192 and files[1][0] == 0


def test_journal_facts_window_and_span():
    now = 100 * H
    files = [(G, 10 * H, 40 * H), (G, 80 * H, 90 * H), (G, 90 * H, 100 * H), (5, 0, 0)]
    j = jc.journal_facts(files, 4 * G, now, 24 * 3600)
    assert j["files"] == 3 and j["disk_bytes"] == 3 * G and j["oldest_usec"] == 10 * H
    assert j["window_bytes"] == 2 * G and j["window_span_s"] == 20 * 3600
    assert jc.journal_days(j) == pytest.approx(4 * G / (2 * G / 20 * 24))
    assert jc.journal_facts([], 4 * G, now, 3600) == {"present": False, "cap_bytes": 4 * G}


def test_window_counts_classes_and_redaction(tmp_path, monkeypatch):
    lines = [
        {"SYSLOG_IDENTIFIER": "postfiatd", "_TRANSPORT": "journal", "MESSAGE": "n"},
        {"SYSLOG_IDENTIFIER": "sshd", "_TRANSPORT": "syslog", "MESSAGE": "s"},
        {"_COMM": "my-private-script", "_TRANSPORT": "stdout", "MESSAGE": "o"},
        {"_TRANSPORT": "audit", "MESSAGE": "a"},
    ]
    (tmp_path / "j.json").write_text("\n".join(json.dumps(x) for x in lines) + "\nnot-json\n")
    monkeypatch.setattr(os, "environ", stub(tmp_path, f'cat "{tmp_path}/j.json"\n'))
    ids, classes = jc.window_counts(0, {"postfiatd"})
    assert {r["id"] for r in ids} == {"postfiatd", "sshd", "other"}
    assert "my-private-script" not in json.dumps(ids)
    assert classes["node"]["entries"] == 1 and classes["security"]["entries"] == 2
    assert classes["other"]["entries"] == 1


def test_archive_facts_parts_and_garbage_names(tmp_path):
    d = tmp_path / "local"
    d.mkdir()
    for n in ("20261220T120000Z.export.zst", "20261220T130000Z.export.zst", "junk.export.zst", "x.txt"):
        (d / n).write_bytes(b"z" * 4096)
    now = 1797768000 * 10**6 + 2 * H  # 2026-12-20T14:00Z
    a = jc.archive_facts(d, 35.0, G, now, 86400)
    assert a["parts"] == 2 and a["newest_usec"] == 1797768000 * 10**6 + H
    assert a["window_span_s"] == 3600.0 and a["window_bytes"] == 4096  # oldest part left out of the rate
    assert jc.archive_facts(tmp_path / "absent", 35.0, G, now, 86400)["present"] is False


def test_archive_seed_part_does_not_inflate_the_rate(tmp_path):
    # 2026-12-21 rollout: the apply-time seed (~33 h of security entries, 38 MB) sat in the 24 h window as if it were
    # one hour, so the validator projected 2.2 d instead of the 35 d keep. Hourly parts of ~0.75 MB follow it.
    d = tmp_path / "local"
    d.mkdir()
    base = 1797768000  # 2026-12-20T12:00Z
    (d / "20261220T120000Z.export.zst").write_bytes(b"s" * (38 << 20))
    for h in range(1, 13):
        n = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(base + h * 3600))
        (d / f"{n}.export.zst").write_bytes(b"h" * (768 << 10))
    now = (base + 12 * 3600 + 600) * 10**6
    a = jc.archive_facts(d, 35.0, 2 * G, now, 86400)
    assert a["parts"] == 13 and a["disk_bytes"] >= 38 << 20
    assert a["window_bytes"] < 10 << 20 and a["window_span_s"] == 12 * 3600.0
    assert jc.archive_days(a, now, 2.0) == pytest.approx(35.0)
    one = tmp_path / "one"
    one.mkdir()
    (one / "20261220T120000Z.export.zst").write_bytes(b"s" * 4096)
    t1 = (base + 600) * 10**6
    assert jc.archive_days(jc.archive_facts(one, 35.0, G, t1, 86400), t1, 2.0) is None


# ---------------------------------------------------------------- metrics textfile


def test_metrics_lines_every_rule_and_store():
    f = load("after-synthetic.json")
    text = jc.metrics_text(jc.grade(f), f, "sentry")
    rule_lines = [ln for ln in text.splitlines() if ln.startswith("pft_journalcap_rule_ok{")]
    assert len(rule_lines) == len(jc.grade(f)["rules"])
    assert 'pft_journalcap_up{host="sentry"} 1' in text
    for store in ("system", "node", "peer_system", "peer_node", "archive_local", "archive_peer"):
        assert f'pft_journalcap_store_present{{host="sentry",store="{store}"}}' in text
    # numbers only: no path, no machine id
    assert "/" not in text.replace("cap / measured rate", "")


def test_metrics_failing_rule_reads_zero():
    f = load("before-validator.json")
    text = jc.metrics_text(jc.grade(f), f, "validator")
    assert 'pft_journalcap_rule_ok{host="validator",rule="system_cap_explicit"} 0' in text


@pytest.mark.parametrize("host", ["", "Sentry", "a b", 'x"y', "1abc"])
def test_metrics_refuses_bad_host_label(host):
    f = load("after-synthetic.json")
    with pytest.raises(ValueError):
        jc.metrics_text(jc.grade(f), f, host)
