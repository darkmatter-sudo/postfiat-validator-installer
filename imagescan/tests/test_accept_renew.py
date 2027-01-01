"""Tests for accept_renew.py and `pft-imagescan accept` (run: cd imagescan && python3 -m pytest -q tests).

Every guard has a passing case and a refusing case on the same fixture; the fixture IDs are made up.
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT))
import accept_renew as A

SCRIPT = ROOT / "pft-imagescan.sh"
NOW = 1798761600 + 12 * 3600  # 2027-01-01T12:00:00Z
IMG = "sha256:" + "ab" * 32
IMG2 = "sha256:" + "cd" * 32
PFX = "ab" * 8
SECRET = b"0123456789abcdef0123456789abcdef"

ACCEPT = (
    "# header comment, kept byte for byte\n"
    f"{PFX} USN-1111-1 2027-01-05 upstream image; reason one\n"
    "\n"
    f"{PFX} USN-2222-1 2027-03-01 upstream image; not due\n"
    "# trailing comment\n"
)


def scan_doc(now=NOW, in_use=True, findings=None, images=None):
    findings = findings if findings is not None else [
        {"id": "USN-1111-1", "severity": "high", "source": "ubuntu", "packages": []},
        {"id": "USN-2222-1", "severity": "medium", "source": "ubuntu", "packages": []},
    ]
    ims = images if images is not None else [{"ref": "up/img:tag", "image_id": IMG, "in_use": in_use,
                                               "findings": findings}]
    return {"generated_at": now - 3600, "images": ims}


def upstream_doc(now=NOW, state="current", image_id=IMG, as_list=False):
    rel = {"ref": "up/img:tag", "image_id": image_id, "digest_state": state}
    return {"generated_epoch": now - 600, "release": [rel] if as_list else rel}


@pytest.fixture
def env(tmp_path):
    d = {"dir": tmp_path, "accept": tmp_path / "pft-imagescan.accept", "scan": tmp_path / "last-scan.json",
         "up": tmp_path / "last-report.json", "state": tmp_path / "state", "key": tmp_path / "machine-id"}
    d["accept"].write_text(ACCEPT)
    d["accept"].chmod(0o640)
    d["scan"].write_text(json.dumps(scan_doc()))
    d["up"].write_text(json.dumps(upstream_doc()))
    d["key"].write_bytes(SECRET + b"\n")
    return d


def run(env, *args, now=NOW, capsys=None):
    argv = [args[0], "--accept", str(env["accept"]), "--scan", str(env["scan"]), "--upstream", str(env["up"]),
            "--state", str(env["state"]), "--keyfile", str(env["key"]), "--host", "validator", "--now", str(now),
            *args[1:]]
    rc = A.main(argv)
    out = capsys.readouterr() if capsys else None
    return rc, out


def decisions(env):
    p = env["state"] / "accept-decisions.jsonl"
    return [json.loads(x) for x in p.read_text().splitlines()] if p.exists() else []


# ------------------------------------------------------------------ happy path and file handling
def test_renews_due_line_only_and_keeps_every_other_byte(env, capsys):
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 0, out
    new = env["accept"].read_text()
    assert new == ACCEPT.replace("USN-1111-1 2027-01-05", "USN-1111-1 2027-01-31")
    assert "RESULT: 1 due, 1 renewed, 0 refused, backup kept -> exit 0" in out.out
    backups = list((env["state"] / "accept-backups").iterdir())
    assert len(backups) == 1 and backups[0].read_text() == ACCEPT
    assert oct(backups[0].stat().st_mode & 0o777) == "0o600"
    assert oct(env["accept"].stat().st_mode & 0o777) == "0o640"
    rec = decisions(env)
    assert [(r["line"], r["decision"], r["new_until"], r["dry_run"]) for r in rec] == [(2, "renew", "2027-01-31",
                                                                                        False)]
    assert all(g["ok"] for g in rec[0]["guards"].values()) and list(rec[0]["guards"]) == sorted(A.GUARDS)
    last = json.loads((env["state"] / "accept-renew-last.json").read_text())
    assert last == {"renewed": 1, "refused": 0, "last_run_timestamp_seconds": NOW}
    assert not [p for p in env["dir"].iterdir() if p.name.startswith(".pft-imagescan.accept.")]


def test_second_run_is_not_due(env, capsys):
    run(env, "renew", capsys=capsys)
    once = env["accept"].read_text()
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 0 and env["accept"].read_text() == once
    assert "RESULT: 0 due, 0 renewed, 0 refused -> exit 0" in out.out


def test_crlf_and_indented_lines_keep_their_bytes(env, capsys):
    text = f"# c\r\n  {PFX}\tUSN-1111-1   2027-01-05   reason\twith tab\r\n"
    env["accept"].write_bytes(text.encode())
    rc, _ = run(env, "renew", capsys=capsys)
    assert rc == 0
    assert env["accept"].read_bytes() == text.replace("2027-01-05", "2027-01-31").encode()


def test_lapsed_line_is_due(env, capsys):
    env["accept"].write_text(f"{PFX} USN-1111-1 2026-12-22 lapsed\n")
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 0 and "2027-01-31" in env["accept"].read_text()
    assert "days_left -9.5 renew" in out.out


def test_window_boundary(env, capsys):
    # 2027-01-05 ends 2027-01-06T00:00Z = 4.5 days after NOW
    rc, out = run(env, "renew", "--window-days", "4", capsys=capsys)
    assert rc == 0 and env["accept"].read_text() == ACCEPT and "0 due" in out.out
    rc, out = run(env, "renew", "--window-days", "4", now=NOW + 12 * 3600, capsys=capsys)   # exactly 4.0 left
    assert rc == 0 and "1 due, 1 renewed" in out.out


def test_days_cap_and_ranges(env, capsys):
    for bad in (["--days", "91"], ["--days", "0"], ["--window-days", "31"], ["--window-days", "-1"]):
        rc, _ = run(env, "renew", *bad, capsys=capsys)
        assert rc == 2 and env["accept"].read_text() == ACCEPT
    rc, _ = run(env, "renew", "--days", "90", capsys=capsys)
    assert rc == 0 and "USN-1111-1 2027-04-01" in env["accept"].read_text()
    A.L.load_accept(str(env["accept"]), NOW)          # still inside the scanner's own 90-day rule


def test_never_shortens(env, capsys):
    rc, out = run(env, "renew", "--days", "3", capsys=capsys)
    assert rc == 0 and env["accept"].read_text() == ACCEPT and "no_extension" in out.out
    assert not (env["state"] / "accept-backups").exists()


def test_dry_run_writes_nothing_but_records(env, capsys):
    rc, out = run(env, "renew", "--dry-run", capsys=capsys)
    assert rc == 0 and env["accept"].read_text() == ACCEPT
    assert "1 would renew, 0 refused (dry run, file unchanged)" in out.out
    assert not (env["state"] / "accept-backups").exists()
    assert not (env["state"] / "accept-renew-last.json").exists()
    assert [r["dry_run"] for r in decisions(env)] == [True]


def test_malformed_or_too_far_file_is_refused_untouched(env, capsys):
    for text in (f"{PFX} USN-1111-1 2027-1-05 bad date\n", "abc USN-1 2027-01-05 short prefix\n",
                 f"{PFX} USN-1111-1 2027-06-01 more than 90 days\n"):
        env["accept"].write_text(text)
        rc, out = run(env, "renew", capsys=capsys)
        assert rc == 2 and env["accept"].read_text() == text and "accept_renew: renew:" in out.err


def test_failed_replace_keeps_original_and_no_temp(env, capsys, monkeypatch):
    def boom(a, b):
        raise OSError(5, "simulated rename failure")
    monkeypatch.setattr(A.os, "replace", boom)
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 2 and "simulated rename failure" in out.err
    assert env["accept"].read_text() == ACCEPT
    assert not [p for p in env["dir"].iterdir() if p.name.startswith(".pft-imagescan.accept.")]


def test_rewrite_rechecks_the_result(env, capsys, monkeypatch):
    real = A.parse_accept
    calls = []

    def lying(path, now):
        raw, ents = real(path, now)
        calls.append(path)
        if len(calls) > 1:              # the re-parse of the temp file: pretend a line vanished
            ents = ents[1:]
        return raw, ents
    monkeypatch.setattr(A, "parse_accept", lying)
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 2 and "changed the set of accepted findings" in out.err
    assert env["accept"].read_text() == ACCEPT


def test_lock_busy(env, capsys):
    import fcntl
    env["state"].mkdir()
    with open(env["state"] / "accept-renew.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        rc, out = run(env, "renew", capsys=capsys)
    assert rc == 2 and "holds the lock" in out.err and env["accept"].read_text() == ACCEPT


def test_keyfile_required(env, capsys):
    env["key"].write_text("short\n")
    rc, out = run(env, "status", capsys=capsys)
    assert rc == 2 and "fewer than 16 bytes" in out.err
    env["key"].unlink()
    rc, out = run(env, "status", capsys=capsys)
    assert rc == 2 and "keyfile" in out.err


# ------------------------------------------------------------------ guards: each one refuses on its own
def refused_guards(env, capsys):
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 1, out
    assert env["accept"].read_text() == ACCEPT
    assert not (env["state"] / "accept-backups").exists()
    assert "RESULT: 1 due, 0 renewed, 1 refused -> exit 1" in out.out
    rec = decisions(env)[-1]
    assert rec["decision"] == "refused"
    assert json.loads((env["state"] / "accept-renew-last.json").read_text())["refused"] == 1
    return sorted(g for g, v in rec["guards"].items() if not v["ok"])


def test_g1_stale_scan(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(now=NOW - 26 * 3600 + 3600 - 1)))   # one second past 26 h
    assert refused_guards(env, capsys) == ["scan_fresh"]


def test_g1_fresh_at_limit(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(now=NOW - 26 * 3600 + 3600)))       # exactly 26 h
    assert run(env, "renew", capsys=capsys)[0] == 0


def test_g1_future_scan(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(now=NOW + 3600 + 301)))
    assert refused_guards(env, capsys) == ["scan_fresh"]


def test_g1_missing_scan_fails_closed(env, capsys):
    env["scan"].unlink()
    assert refused_guards(env, capsys) == ["finding_present", "image_in_use", "not_critical", "scan_fresh",
                                           "tag_current"]


def test_g1_unreadable_scan_fails_closed(env, capsys):
    env["scan"].write_text("{not json")
    assert "scan_fresh" in refused_guards(env, capsys)


def test_g2_image_not_in_use(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(in_use=False)))
    assert refused_guards(env, capsys) == ["image_in_use"]


def test_g2_ambiguous_prefix(env, capsys):
    f = scan_doc()["images"][0]["findings"]
    other = "sha256:" + PFX + "ef" * 24
    ims = [{"ref": "a", "image_id": IMG, "in_use": True, "findings": f},
           {"ref": "b", "image_id": other, "in_use": True, "findings": f}]
    env["scan"].write_text(json.dumps(scan_doc(images=ims)))
    assert refused_guards(env, capsys) == ["finding_present", "image_in_use", "not_critical", "tag_current"]


def test_g2_image_gone(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(images=[{"ref": "x", "image_id": IMG2, "in_use": True,
                                                        "findings": []}])))
    assert "image_in_use" in refused_guards(env, capsys)


def test_g3_finding_gone(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(findings=[{"id": "USN-2222-1", "severity": "medium"}])))
    assert refused_guards(env, capsys) == ["finding_present", "not_critical"]


def test_g4_critical(env, capsys):
    env["scan"].write_text(json.dumps(scan_doc(findings=[{"id": "USN-1111-1", "severity": "high"},
                                                         {"id": "USN-1111-1", "severity": "critical"}])))
    assert refused_guards(env, capsys) == ["not_critical"]


def test_g5_newer_tag(env, capsys):
    env["up"].write_text(json.dumps(upstream_doc(state="newer_available")))
    assert refused_guards(env, capsys) == ["tag_current"]


def test_g5_list_form_and_mixed_states(env, capsys):
    env["up"].write_text(json.dumps(upstream_doc(as_list=True)))
    assert run(env, "renew", "--dry-run", capsys=capsys)[0] == 0
    doc = upstream_doc(as_list=True)
    doc["release"].append({"image_id": IMG, "digest_state": "unknown"})
    env["up"].write_text(json.dumps(doc))
    assert refused_guards(env, capsys) == ["tag_current"]


def test_g5_other_image(env, capsys):
    env["up"].write_text(json.dumps(upstream_doc(image_id=IMG2)))
    assert refused_guards(env, capsys) == ["tag_current"]


def test_g5_stale_report(env, capsys):
    doc = upstream_doc()
    doc["generated_epoch"] = NOW - 26 * 3600 - 1
    env["up"].write_text(json.dumps(doc))
    assert refused_guards(env, capsys) == ["tag_current"]


def test_g5_missing_report(env, capsys):
    env["up"].unlink()
    assert refused_guards(env, capsys) == ["tag_current"]


def test_mixed_one_renewed_one_refused(env, capsys):
    env["accept"].write_text(f"{PFX} USN-1111-1 2027-01-05 a\n{PFX} USN-2222-1 2027-01-03 b\n")
    env["scan"].write_text(json.dumps(scan_doc(findings=[{"id": "USN-1111-1", "severity": "high"},
                                                         {"id": "USN-2222-1", "severity": "critical"}])))
    rc, out = run(env, "renew", capsys=capsys)
    assert rc == 1
    assert env["accept"].read_text() == f"{PFX} USN-1111-1 2027-01-31 a\n{PFX} USN-2222-1 2027-01-03 b\n"
    assert "RESULT: 2 due, 1 renewed, 1 refused, backup kept -> exit 1" in out.out


# ------------------------------------------------------------------ status, public redaction, metrics
def test_status_is_read_only(env, capsys):
    rc, out = run(env, "status", capsys=capsys)
    assert rc == 0 and env["accept"].read_text() == ACCEPT and not env["state"].exists()
    assert "due_renewable" in out.out and "RESULT: 2 line(s), 1 due (window 7 d) -> exit 0" in out.out


def test_public_output_records_and_metrics_carry_no_ids(env, capsys):
    key = A.line_key(SECRET, PFX, "USN-1111-1")
    for cmd in (["status", "--public"], ["renew", "--public"]):
        rc, out = run(env, *cmd, capsys=capsys)
        assert rc == 0
        assert "USN-" not in out.out and PFX[:12] not in out.out and "ab" * 6 not in out.out
        assert f"key={key}" in out.out
    rc, out = run(env, "metrics", capsys=capsys)
    blob = out.out + (env["state"] / "accept-decisions.jsonl").read_text()
    assert "USN-" not in blob and "ab" * 6 not in blob
    rc, out = run(env, "status", capsys=capsys)
    assert "USN-1111-1" in out.out                    # non-public status names the line for the operator


def test_key_depends_on_secret():
    assert A.line_key(SECRET, PFX, "X") != A.line_key(SECRET + b"x", PFX, "X")
    assert A.line_key(SECRET, PFX, "X") != A.line_key(SECRET, PFX, "Y")


def test_metrics(env, capsys):
    rc, out = run(env, "metrics", capsys=capsys)
    assert rc == 0
    lines = out.out.splitlines()
    assert 'pft_imagescan_accept_min_days_left{host="validator"} 4.5' in lines
    assert 'pft_imagescan_accept_lines{host="validator"} 2' in lines
    assert sum(x.startswith("pft_imagescan_accept_days_left{") for x in lines) == 2
    assert not [x for x in lines if "renew_" in x]    # no renew run yet
    run(env, "renew", capsys=capsys)
    rc, out = run(env, "metrics", capsys=capsys)
    lines = out.out.splitlines()
    assert 'pft_imagescan_accept_renew_renewed{host="validator"} 1' in lines
    assert 'pft_imagescan_accept_renew_refused{host="validator"} 0' in lines
    assert f'pft_imagescan_accept_renew_last_run_timestamp_seconds{{host="validator"}} {NOW}' in lines
    assert 'pft_imagescan_accept_min_days_left{host="validator"} 30.5' in lines


def test_no_accept_file(env, capsys):
    env["accept"].unlink()
    rc, out = run(env, "metrics", capsys=capsys)
    assert rc == 0 and 'pft_imagescan_accept_lines{host="validator"} 0' in out.out
    assert "min_days_left" not in out.out
    assert run(env, "renew", capsys=capsys)[0] == 0


# ------------------------------------------------------------------ shell: pft-imagescan accept
@pytest.fixture
def push(env):
    """Digest stub (never the real pft-push): records its argv. /tmp is noexec on the hardened hosts, so the stub
    goes under TEST_TMPDIR (~/.cache)."""
    import shutil
    import tempfile
    base = os.environ.get("TEST_TMPDIR", os.path.expanduser("~/.cache"))
    os.makedirs(base, exist_ok=True)
    d = Path(tempfile.mkdtemp(prefix="imagescan-renew-stub-", dir=base))
    stub, calls = d / "pft-push", d / "calls"
    stub.write_text(f'#!/bin/sh\nprintf "%s|" "$@" >> "{calls}"\necho >> "{calls}"\n')
    stub.chmod(0o755)
    env["push"], env["calls"] = stub, calls
    yield calls
    shutil.rmtree(d)


def pushed(env):
    return env["calls"].read_text().splitlines() if env["calls"].exists() else []


def sh(env, *args, conf_extra=""):
    tf = env["dir"] / "textfile"
    tf.mkdir(exist_ok=True)
    conf = env["dir"] / "imagescan.env"
    conf.write_text(f"HOST_LABEL=validator\nACCEPT_FILE={env['accept']}\nCACHE_DIR={env['dir']}\n"
                    f"TEXTFILE_DIR={tf}\nACCEPT_STATE_DIR={env['state']}\nUPSTREAM_REPORT={env['up']}\n"
                    f"KEYFILE={env['key']}\nDIGEST_PUSH={env['push']}\n{conf_extra}")
    e = dict(os.environ, PFT_IS_CONF=str(conf), PFT_IS_LIB=str(ROOT / "imagescan_lib.py"), PFT_IS_NOW=str(NOW))
    return subprocess.run(["bash", str(SCRIPT), "accept", *args], env=e, capture_output=True, text=True), tf


BASE_PROM = ('pft_imagescan_up{host="validator"} 1\npft_imagescan_last_run_timestamp_seconds{host="validator"} 1\n'
             'pft_imagescan_accept_expired{host="validator"} 0\n'
             'pft_imagescan_accept_days_left{host="validator",key="stale"} 1\n')


def test_sh_renew_splices_series_and_keeps_others(env, push):
    (env["dir"] / "last-scan.json").write_text(json.dumps(scan_doc()))   # CACHE_DIR/last-scan.json
    (env["dir"] / "textfile").mkdir()
    (env["dir"] / "textfile" / "pft_imagescan_validator.prom").write_text(BASE_PROM)
    p, tf = sh(env, "renew")
    assert p.returncode == 0, p.stdout + p.stderr
    prom = (tf / "pft_imagescan_validator.prom").read_text()
    assert 'pft_imagescan_up{host="validator"} 1' in prom and 'pft_imagescan_accept_expired{host="validator"} 0' in prom
    assert 'key="stale"' not in prom and 'pft_imagescan_accept_renew_renewed{host="validator"} 1' in prom
    assert re.search(r'^pft_imagescan_accept_min_days_left\{host="validator"\} 30\.5$', prom, re.MULTILINE)
    assert not [x for x in tf.iterdir() if x.name.startswith(".")]
    line = ("digest|--source|imagescan|imagescan accept renew (validator)|1 renewed, 0 refused (to today + 30 d; "
            "sudo pft-imagescan accept status)|")
    assert pushed(env) == [line]
    p, _ = sh(env, "renew")                                              # nothing due: no digest line
    assert p.returncode == 0 and len(pushed(env)) == 1


def test_sh_refusal_exit_1_and_config_days(env, push):
    (env["dir"] / "last-scan.json").write_text(json.dumps(scan_doc(in_use=False)))
    p, _ = sh(env, "renew")
    assert p.returncode == 1 and "1 refused" in p.stdout
    assert len(pushed(env)) == 1 and "|0 renewed, 1 refused (" in pushed(env)[0] and "USN-" not in pushed(env)[0]
    (env["dir"] / "last-scan.json").write_text(json.dumps(scan_doc()))
    p, _ = sh(env, "renew", "--dry-run", conf_extra="RENEW_DAYS=45\n")
    assert p.returncode == 0 and "-> 2027-02-15" in p.stdout and env["accept"].read_text() == ACCEPT
    assert len(pushed(env)) == 1                                          # a dry run adds no digest line
    p, _ = sh(env, "renew", conf_extra="DIGEST_PUSH=\n")                 # empty: no digest line, still renews
    assert p.returncode == 0 and len(pushed(env)) == 1 and "2027-01-31" in env["accept"].read_text()


def test_sh_usage_and_bad_config(env, push):
    for args, extra in ((["renew", "--force"], ""), (["status", "--dry-run"], ""), (["bogus"], ""),
                        (["renew"], "RENEW_DAYS=0\n"), (["renew"], "RENEW_WINDOW_DAYS=x\n")):
        p, _ = sh(env, *args, conf_extra=extra)
        assert p.returncode == 2, (args, extra, p.stdout)
    assert env["accept"].read_text() == ACCEPT


def test_sh_status_public(env, push):
    (env["dir"] / "last-scan.json").write_text(json.dumps(scan_doc()))
    p, _ = sh(env, "status", "--public")
    assert p.returncode == 0 and "USN-" not in p.stdout and "key=" in p.stdout
