#!/usr/bin/env python3
"""Offline tests for pft-fswatch (fswatch.py) against fixture folders; no root, no real mounts.

fixtures/base has the shape of a real host: ext4 root with a /tmp bind of the same device, a vfat ESP (statvfs
reports 0 inodes), a loop ext4 at a mountpoint with an escaped space, plus proc and overlay mounts that must be
ignored. Each test copies it to a temp dir and changes one input. btime = 1798000000, NOW = btime + 1 h.
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider fswatch/tests
"""

import json
import os
import re
import shutil
import stat
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
import fswatch

BASE = os.path.join(HERE, "fixtures", "base")
BTIME = 1798000000
NOW = BTIME + 3600


@pytest.fixture(autouse=True)
def clean_env(monkeypatch, tmp_path):
    # never read the host's /etc/pft-fswatch.env or inherit its settings; main() may copy conf keys into os.environ
    monkeypatch.setenv("PFT_FSWATCH_CONF", str(tmp_path / "no-such.env"))
    for k in fswatch.CONF_KEYS:
        monkeypatch.delenv(k, raising=False)


@pytest.fixture
def fx(tmp_path):
    d = tmp_path / "fx"
    shutil.copytree(BASE, d)
    return d


def edit_json(d, name, fn):
    p = d / (name + ".json")
    doc = json.loads(p.read_text())
    fn(doc)
    p.write_text(json.dumps(doc))


def edit_mountinfo(d, old, new):
    p = d / "mountinfo"
    s = p.read_text()
    assert s.count(old) == 1, old
    p.write_text(s.replace(old, new))


def run(d, tmp_path, *extra):
    """-> (rc, stdout, stderr, textfile text or None)"""
    tf = tmp_path / "out" / "pft_fswatch_validator.prom"
    tf.parent.mkdir(exist_ok=True)
    if tf.exists():
        tf.unlink()
    rc = fswatch.main(["check", "--fixture", str(d), "--now", str(NOW), "--textfile", str(tf), *extra])
    return rc, tf.read_text() if tf.exists() else None


def metric(text, name, **labels):
    """Value of the one sample of NAME whose labels include LABELS."""
    hits = []
    for line in text.splitlines():
        m = re.fullmatch(r"(\w+)\{(.*)\} (\S+)", line)
        if not m or m.group(1) != name:
            continue
        got = dict(re.findall(r'(\w+)="((?:[^"\\]|\\.)*)"', m.group(2)))
        if all(got.get(k) == v for k, v in labels.items()):
            hits.append(float(m.group(3)))
    assert len(hits) == 1, (name, labels, hits)
    return hits[0]


def names(text, name):
    return [line for line in text.splitlines() if line.startswith(name + "{")]


# --- healthy host ---------------------------------------------------------------------------------------------


def test_base_is_clean(fx, tmp_path, capsys):
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == 0
    assert "RESULT: 3 filesystem(s), 0 with findings, 0 read error(s) -> exit 0" in out
    assert metric(tf, "pft_fswatch_up") == 1
    assert metric(tf, "pft_fswatch_read_errors") == 0
    assert metric(tf, "pft_fswatch_collect_timestamp_seconds") == NOW
    assert metric(tf, "pft_fswatch_inodes_used_ratio", device="sda1") == pytest.approx(0.069375)
    assert metric(tf, "pft_fswatch_inodes_used_ratio", device="loop6") == pytest.approx(0.05)
    assert all(line.endswith(" 0") for line in names(tf, "pft_fswatch_readonly"))
    assert all(line.endswith(" 0") for line in names(tf, "pft_fswatch_error_readonly"))


def test_only_listed_fstypes_and_escaped_mountpoint(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    mps = sorted(re.findall(r'mountpoint="([^"]*)"', "\n".join(names(tf, "pft_fswatch_readonly"))))
    # proc and overlay are not in FSTYPES; \040 in mountinfo is a space
    assert mps == ["/", "/boot/efi", "/mnt/pft data", "/tmp"]


def test_one_filesystem_series_per_device(fx, tmp_path):
    # the /tmp bind of sda1 has no statvfs entry: the collector must statvfs each device once (first mountpoint)
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert len(names(tf, "pft_fswatch_inodes")) == 3
    assert len(names(tf, "pft_fswatch_ext4_errors")) == 2  # vfat has no ext4 counters


def test_zero_inode_filesystem_has_no_ratio(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    assert metric(tf, "pft_fswatch_inodes", device="sda15") == 0
    assert not [line for line in names(tf, "pft_fswatch_inodes_used_ratio") if 'device="sda15"' in line]


def test_json_output(fx, tmp_path, capsys):
    rc = fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--format", "json"])
    doc = json.loads(capsys.readouterr().out)
    assert rc == 0 and doc["exit"] == 0 and doc["errors"] == []
    assert [fs["device"] for fs in doc["filesystems"]] == ["sda1", "sda15", "loop6"]


# --- read-only ------------------------------------------------------------------------------------------------


def test_superblock_readonly_is_a_finding(fx, tmp_path, capsys):
    edit_mountinfo(fx, "- ext4 /dev/loop6 rw,errors=remount-ro", "- ext4 /dev/loop6 ro,errors=remount-ro")
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == 1
    assert re.search(r"^loop6 .* READONLY ", out, re.MULTILINE)
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/mnt/pft data", expected="no") == 1
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/") == 0


def test_per_mount_readonly_is_a_finding(fx, tmp_path, capsys):
    # a ro bind (mount options only, superblock rw) of the root device
    edit_mountinfo(fx, "107 30 8:1 /tmp /tmp rw,", "107 30 8:1 /tmp /tmp ro,")
    rc, tf = run(fx, tmp_path)
    assert rc == 1
    assert re.search(r"^sda1 .* READONLY ", capsys.readouterr().out, re.MULTILINE)
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/tmp") == 1
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/") == 0


def test_expected_readonly_is_labelled_not_a_finding(fx, tmp_path):
    edit_mountinfo(fx, "- ext4 /dev/loop6 rw,errors=remount-ro", "- ext4 /dev/loop6 ro,errors=remount-ro")
    rc, tf = run(fx, tmp_path, "--expected-ro", "/mnt/pft data")
    assert rc == 0
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/mnt/pft data", expected="yes") == 1


def test_expected_readonly_is_a_full_match(fx, tmp_path):
    edit_mountinfo(fx, "- ext4 /dev/loop6 rw,errors=remount-ro", "- ext4 /dev/loop6 ro,errors=remount-ro")
    rc, tf = run(fx, tmp_path, "--expected-ro", "/mnt")
    assert rc == 1
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/mnt/pft data", expected="no") == 1


# --- inodes ---------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("ffree,finding", [(100, True), (101, False), (0, True)])
def test_inode_threshold_is_inclusive(fx, tmp_path, capsys, ffree, finding):
    edit_json(fx, "statvfs", lambda d: d["/mnt/pft data"].update(ffree=ffree))
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == (1 if finding else 0)
    assert bool(re.search(r"^loop6 .* INODES ", out, re.MULTILINE)) is finding
    assert metric(tf, "pft_fswatch_inodes_used_ratio", device="loop6") == pytest.approx((1000 - ffree) / 1000)


def test_inode_threshold_flag(fx, tmp_path):
    edit_json(fx, "statvfs", lambda d: d["/mnt/pft data"].update(ffree=200))
    assert run(fx, tmp_path)[0] == 0
    assert run(fx, tmp_path, "--inode-threshold", "0.8")[0] == 1


# --- ext4 errors ----------------------------------------------------------------------------------------------


def test_error_before_boot_counts_but_is_not_error_readonly(fx, tmp_path, capsys):
    edit_json(
        fx, "ext4", lambda d: d["loop6"].update(errors_count=3, first_error_time=BTIME - 900, last_error_time=BTIME - 1)
    )
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == 1
    assert re.search(r"^loop6 .* EXT4_ERRORS ", out, re.MULTILINE)
    assert "ERROR_READONLY" not in out
    assert metric(tf, "pft_fswatch_ext4_errors", device="loop6") == 3
    assert metric(tf, "pft_fswatch_ext4_first_error_time_seconds", device="loop6") == BTIME - 900
    assert metric(tf, "pft_fswatch_ext4_last_error_time_seconds", device="loop6") == BTIME - 1
    assert metric(tf, "pft_fswatch_error_readonly", device="loop6") == 0


def test_error_since_boot_with_remount_ro_is_error_readonly(fx, tmp_path, capsys):
    # mountinfo still says rw (kernels that no longer set SB_RDONLY after an error): the counters must catch it
    edit_json(fx, "ext4", lambda d: d["loop6"].update(errors_count=1, first_error_time=BTIME, last_error_time=BTIME))
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == 1
    assert re.search(r"^loop6 .* ERROR_READONLY,EXT4_ERRORS ", out, re.MULTILINE)
    assert metric(tf, "pft_fswatch_error_readonly", device="loop6") == 1
    assert metric(tf, "pft_fswatch_error_readonly", device="sda1") == 0
    assert metric(tf, "pft_fswatch_readonly", mountpoint="/mnt/pft data") == 0


def test_error_since_boot_without_remount_ro_is_not_error_readonly(fx, tmp_path, capsys):
    edit_mountinfo(fx, "- ext4 /dev/loop6 rw,errors=remount-ro", "- ext4 /dev/loop6 rw,errors=continue")
    edit_json(fx, "ext4", lambda d: d["loop6"].update(errors_count=1, first_error_time=NOW, last_error_time=NOW))
    rc, tf = run(fx, tmp_path)
    assert rc == 1
    assert metric(tf, "pft_fswatch_error_readonly", device="loop6") == 0
    assert "ERROR_READONLY" not in capsys.readouterr().out


# --- fail closed ----------------------------------------------------------------------------------------------


def assert_down(rc, tf, errors):
    assert rc == 2
    assert metric(tf, "pft_fswatch_up") == 0
    assert metric(tf, "pft_fswatch_read_errors") == errors


def test_statvfs_error_fails_closed_but_reports_the_rest(fx, tmp_path, capsys):
    edit_json(fx, "statvfs", lambda d: d.update({"/mnt/pft data": "error"}))
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, 1)
    assert "/mnt/pft data: statvfs" in capsys.readouterr().err
    assert metric(tf, "pft_fswatch_inodes", device="sda1") == 6400000
    assert not [line for line in names(tf, "pft_fswatch_inodes") if 'device="loop6"' in line]


def test_unreadable_ext4_counters_fail_closed(fx, tmp_path):
    edit_json(fx, "ext4", lambda d: d.update(loop6="error"))
    assert_down(*run(fx, tmp_path), 1)


def test_missing_ext4_folder_fails_closed(fx, tmp_path, capsys):
    edit_json(fx, "ext4", lambda d: d.pop("loop6"))
    assert_down(*run(fx, tmp_path), 1)
    assert "loop6: ext4 sysfs folder missing" in capsys.readouterr().err


def test_unknown_device_fails_closed(fx, tmp_path):
    edit_json(fx, "devices", lambda d: d.pop("7:6"))
    assert_down(*run(fx, tmp_path), 1)


def test_missing_btime_fails_closed(fx, tmp_path, capsys):
    (fx / "stat").write_text("cpu  1 2 3 4\n")
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, 1)
    assert "no btime" in capsys.readouterr().err
    assert not names(tf, "pft_fswatch_readonly")


def test_malformed_mountinfo_fails_closed(fx, tmp_path):
    (fx / "mountinfo").write_text("30 1 8:1 / / rw,relatime shared:1 ext4 /dev/sda1 rw\n")
    assert_down(*run(fx, tmp_path), 1)


def test_no_watched_mount_fails_closed(fx, tmp_path):
    rc, tf = run(fx, tmp_path, "--fstypes", "xfs")
    assert_down(rc, tf, 1)


def test_missing_mountinfo_fails_closed(fx, tmp_path):
    (fx / "mountinfo").unlink()
    assert_down(*run(fx, tmp_path), 1)


def test_unwritable_textfile_is_exit_2_not_a_finding(fx, tmp_path):
    ro = tmp_path / "ro"
    ro.mkdir()
    ro.chmod(0o555)
    try:
        if os.access(ro, os.W_OK):
            pytest.skip("running as root: directory permissions are not enforced")
        rc = fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--textfile", str(ro / "x.prom")])
        assert rc == 2
    finally:
        ro.chmod(0o755)


# --- textfile -------------------------------------------------------------------------------------------------


def test_textfile_is_atomic_and_world_readable(fx, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    (out / "pft_fswatch_validator.prom").write_text("old\n")
    rc, tf = run(fx, tmp_path)
    assert rc == 0 and tf.startswith("# HELP pft_fswatch_up")
    assert sorted(os.listdir(out)) == ["pft_fswatch_validator.prom"]  # no .fswatch.* temp file left
    assert stat.S_IMODE(os.stat(out / "pft_fswatch_validator.prom").st_mode) == 0o644


def test_label_values_are_escaped(fx, tmp_path):
    edit_mountinfo(fx, r"/mnt/pft\040data", r'/mnt/a"b\134c')
    edit_json(fx, "statvfs", lambda d: d.update({'/mnt/a"b\\c': d.pop("/mnt/pft data")}))
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert 'mountpoint="/mnt/a\\"b\\\\c"' in tf


def test_host_label(fx, tmp_path):
    _rc, tf = run(fx, tmp_path, "--host", "sentry")
    assert metric(tf, "pft_fswatch_up", host="sentry") == 1
    assert 'host="validator"' not in tf


def test_every_sample_has_help_and_type(fx, tmp_path):
    edit_json(fx, "ext4", lambda d: d["loop6"].update(errors_count=1, first_error_time=BTIME, last_error_time=BTIME))
    _rc, tf = run(fx, tmp_path)
    helped = set(re.findall(r"^# HELP (\w+) ", tf, re.MULTILINE))
    typed = set(re.findall(r"^# TYPE (\w+) gauge$", tf, re.MULTILINE))
    sampled = set(re.findall(r"^(\w+)\{", tf, re.MULTILINE))
    assert sampled == helped == typed
    assert len(sampled) == 11


# --- pull / validate (the validator copies the sentry's textfile) ------------------------------------------------


@pytest.fixture
def peer(fx, tmp_path):
    """A 'remote' dir holding a real sentry textfile, a local textfile dir, and an env whose PULL_SSH is `env`
    (so `env cat -- REMOTE/pft_fswatch_sentry.prom` reads it locally)."""
    remote, local = tmp_path / "remote", tmp_path / "local"
    remote.mkdir()
    local.mkdir()
    assert fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--host", "sentry",
                         "--textfile", str(remote / "pft_fswatch_sentry.prom")]) == 0  # fmt: skip
    env = {"PULL_SSH": "env", "REMOTE_DIR": str(remote), "TEXTFILE_DIR": str(local), "HOST_LABEL": "validator"}
    return remote, local, env


def test_pull_copies_a_valid_textfile(peer, capsys):
    remote, local, env = peer
    assert fswatch.pull("sentry", env) == 0
    assert (local / "pft_fswatch_sentry.prom").read_bytes() == (remote / "pft_fswatch_sentry.prom").read_bytes()
    assert stat.S_IMODE(os.stat(local / "pft_fswatch_sentry.prom").st_mode) == 0o644
    assert "valid" in capsys.readouterr().out


@pytest.mark.parametrize(
    "edit,reason",
    [
        (lambda t: t.replace('host="sentry"', 'host="validator"'), 'first label is not host="sentry"'),
        (lambda t: t + 'node_load1{host="sentry"} 1\n', "not a pft_fswatch_ sample"),
        (lambda t: t + 'pft_fswatch_up{host="sentry"} one\n', "not a pft_fswatch_ sample"),
        (lambda t: re.sub(r"(?m)^pft_fswatch_up\{.*\n", "", t), "no pft_fswatch_up sample"),
        (
            lambda t: re.sub(r"(?m)^pft_fswatch_collect_timestamp_seconds\{.*\n", "", t),
            "no pft_fswatch_collect_timestamp_seconds sample",
        ),
    ],
)
def test_pull_refuses_an_invalid_textfile_and_keeps_the_old_one(peer, capsys, edit, reason):
    remote, local, env = peer
    (local / "pft_fswatch_sentry.prom").write_text("old\n")
    f = remote / "pft_fswatch_sentry.prom"
    f.write_text(edit(f.read_text()))
    assert fswatch.pull("sentry", env) == 2
    assert reason in capsys.readouterr().err
    assert (local / "pft_fswatch_sentry.prom").read_text() == "old\n"
    assert os.listdir(local) == ["pft_fswatch_sentry.prom"]  # no temp file left


def test_pull_size_cap_is_exact(peer, capsys):
    remote, local, env = peer
    size = os.path.getsize(remote / "pft_fswatch_sentry.prom")
    assert fswatch.pull("sentry", {**env, "MAX_BYTES": str(size - 1)}) == 2
    assert f"too big ({size} bytes)" in capsys.readouterr().err
    assert os.listdir(local) == []
    assert fswatch.pull("sentry", {**env, "MAX_BYTES": str(size)}) == 0


def test_pull_fetch_failure_is_exit_1(peer, capsys):
    remote, local, env = peer
    os.unlink(remote / "pft_fswatch_sentry.prom")
    assert fswatch.pull("sentry", env) == 1
    assert "fetch of pft_fswatch_sentry.prom failed: rc 1" in capsys.readouterr().err
    assert os.listdir(local) == []


def test_pull_timeout_is_exit_1(peer, capsys):
    _remote, _local, env = peer
    assert fswatch.pull("sentry", {**env, "PULL_SSH": "sh -c 'sleep 5' x", "PULL_TIMEOUT": "1"}) == 1
    assert "TimeoutExpired" in capsys.readouterr().err


@pytest.mark.parametrize(
    "name,extra",
    [
        ("validator", {}),  # own host label
        ("Sentry", {}),
        ("sentry", {"PULL_SSH": ""}),
        ("sentry", {"PULL_TIMEOUT": "0"}),
        ("sentry", {"MAX_BYTES": "x"}),
    ],
)
def test_pull_usage_errors_are_exit_3(peer, name, extra):
    _remote, local, env = peer
    assert fswatch.pull(name, {**env, **extra}) == 3
    assert os.listdir(local) == []


def test_validate_cli(peer, capsys):
    remote, _local, _env = peer
    f = str(remote / "pft_fswatch_sentry.prom")
    assert fswatch.main(["validate", f, "sentry"]) == 0
    assert fswatch.main(["validate", f, "validator"]) == 2
    assert 'first label is not host="validator"' in capsys.readouterr().out
    assert fswatch.main(["validate", f + ".missing", "sentry"]) == 2
    assert fswatch.main(["validate", f]) == 3


def test_down_textfile_is_valid_for_pull(fx, tmp_path):
    # the fail-closed textfile (up 0, no mounts) must still pass validation, or the peer's outage would hide as stale
    os.unlink(fx / "mountinfo")
    tf = tmp_path / "down.prom"
    assert (
        fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--host", "sentry", "--textfile", str(tf)]) == 2
    )
    assert fswatch.validate(tf.read_text(), "sentry") is None
    assert 'pft_fswatch_up{host="sentry"} 0' in tf.read_text()


# --- conf file and --write --------------------------------------------------------------------------------------


def test_conf_sets_defaults_and_environment_wins(fx, tmp_path, monkeypatch):
    conf = tmp_path / "fswatch.env"
    conf.write_text(f'# comment\nHOST_LABEL=sentry\nEXPECTED_RO="/boot/efi"\nTEXTFILE_DIR={tmp_path}\n')
    monkeypatch.setenv("PFT_FSWATCH_CONF", str(conf))
    monkeypatch.setenv("PFT_FSWATCH_TEST", "1")  # the temp conf is not root-owned
    assert fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--write"]) == 0
    text = (tmp_path / "pft_fswatch_sentry.prom").read_text()
    assert 'pft_fswatch_up{host="sentry"} 1' in text
    monkeypatch.setenv("HOST_LABEL", "validator")
    assert fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW), "--write"]) == 0
    assert (tmp_path / "pft_fswatch_validator.prom").exists()


@pytest.mark.parametrize("body", ["BOGUS=1\n", "HOST_LABEL\n"])
def test_conf_unknown_or_malformed_line_is_exit_3(fx, tmp_path, monkeypatch, capsys, body):
    conf = tmp_path / "fswatch.env"
    conf.write_text(body)
    monkeypatch.setenv("PFT_FSWATCH_CONF", str(conf))
    monkeypatch.setenv("PFT_FSWATCH_TEST", "1")
    assert fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW)]) == 3
    assert "line 1: unknown setting" in capsys.readouterr().err


def test_conf_not_owned_by_root_is_refused(fx, tmp_path, monkeypatch, capsys):
    if os.geteuid() == 0:
        pytest.skip("owner check needs a non-root test user")
    conf = tmp_path / "fswatch.env"
    conf.write_text("HOST_LABEL=sentry\n")
    monkeypatch.setenv("PFT_FSWATCH_CONF", str(conf))
    assert fswatch.main(["check", "--fixture", str(fx), "--now", str(NOW)]) == 3
    assert "is not owned by root" in capsys.readouterr().err


def test_write_rejects_textfile_and_bad_host(fx, tmp_path):
    with pytest.raises(SystemExit):
        fswatch.main(["check", "--fixture", str(fx), "--write", "--textfile", str(tmp_path / "x.prom")])
    with pytest.raises(SystemExit):
        fswatch.main(["check", "--fixture", str(fx), "--write", "--host", "../x"])
