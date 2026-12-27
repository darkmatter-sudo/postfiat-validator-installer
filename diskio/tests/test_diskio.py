#!/usr/bin/env python3
"""Offline tests for pft-diskio (diskio.py) against fixture folders; no root, no real devices.

fixtures/base has the shape of a real host (kernel 5.15, 17 diskstats fields): the nodestore on sda1 of disk sda,
two small partitions, a dm-0 (name pft-diskio-drill) on loop5, plus loop0 and sr0 that DEVICES must skip.
Each test copies it to a temp dir and changes one input. NOW is fixed.
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider diskio/tests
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
import diskio

BASE = os.path.join(HERE, "fixtures", "base")
NOW = 1798003600
NS = diskio.NODESTORE


@pytest.fixture(autouse=True)
def clean_env(monkeypatch, tmp_path):
    # never read the host's /etc/pft-diskio.env or inherit its settings; main() may copy conf keys into os.environ
    monkeypatch.setenv("PFT_DISKIO_CONF", str(tmp_path / "no-such.env"))
    for k in diskio.CONF_KEYS:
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


def edit_lines(d, fn):
    """fn(list of field lists) -> list of field lists, written back to diskstats."""
    p = d / "diskstats"
    rows = fn([line.split() for line in p.read_text().splitlines() if line.strip()])
    p.write_text("".join(" ".join(r) + "\n" for r in rows))


def run(d, tmp_path, *extra):
    """-> (rc, textfile text or None)"""
    tf = tmp_path / "out" / "pft_diskio_validator.prom"
    tf.parent.mkdir(exist_ok=True)
    if tf.exists():
        tf.unlink()
    rc = diskio.main(["check", "--fixture", str(d), "--now", str(NOW), "--textfile", str(tf), *extra])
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


def devices(text):
    return sorted(re.findall(r'^pft_diskio_device_info\{[^}]*device="([^"]*)"', text, re.MULTILINE))


def assert_down(rc, tf, reason, err):
    assert rc == 2
    assert reason in err
    assert metric(tf, "pft_diskio_up") == 0
    assert metric(tf, "pft_diskio_read_errors") == 1
    assert not names(tf, "pft_diskio_device_info")
    assert not names(tf, "pft_diskio_writes_completed_total")


# --- healthy host ---------------------------------------------------------------------------------------------


def test_base_is_clean(fx, tmp_path, capsys):
    rc, tf = run(fx, tmp_path)
    out = capsys.readouterr().out
    assert rc == 0
    assert "RESULT: 5 device(s), 17 diskstats fields, counters only -> exit 0" in out
    assert metric(tf, "pft_diskio_up") == 1
    assert metric(tf, "pft_diskio_read_errors") == 0
    assert metric(tf, "pft_diskio_collect_timestamp_seconds") == NOW
    assert metric(tf, "pft_diskio_kernel_fields") == 17


def test_devices_regex_skips_loop_and_optical(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    assert devices(tf) == ["dm-0", "sda", "sda1", "sda14", "sda15"]


def test_nodestore_role_covers_partition_and_parent_disk(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    roles = dict(re.findall(r'device="([^"]*)",majmin="[^"]*",kind="[^"]*",role="([^"]*)"', tf))
    assert roles == {"dm-0": "other", "sda": "nodestore", "sda1": "nodestore", "sda14": "other", "sda15": "other"}
    assert metric(tf, "pft_diskio_device_info", device="sda1", kind="partition", majmin="8:1") == 1
    assert metric(tf, "pft_diskio_device_info", device="sda", kind="disk", majmin="8:0") == 1
    assert metric(tf, "pft_diskio_device_info", device="dm-0", dm_name="pft-diskio-drill") == 1


def test_nodestore_on_dm_marks_its_slaves_even_outside_devices(fx, tmp_path):
    # a dm/md nodestore: the slaves carry the I/O; loop5 does not match DEVICES but must still be watched
    _rc, tf = run(fx, tmp_path, "--nodestore", "/srv/drill")
    assert devices(tf) == ["dm-0", "loop5", "sda", "sda1", "sda14", "sda15"]
    assert metric(tf, "pft_diskio_device_info", device="dm-0", role="nodestore") == 1
    assert metric(tf, "pft_diskio_device_info", device="loop5", role="nodestore") == 1
    assert metric(tf, "pft_diskio_device_info", device="sda1", role="other") == 1
    assert not [x for x in names(tf, "pft_diskio_device_info") if 'device="loop0"' in x]


def test_counters_are_scaled_to_seconds_and_bytes(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    s = {"device": "sda"}
    assert metric(tf, "pft_diskio_reads_completed_total", **s) == 4835514
    assert metric(tf, "pft_diskio_reads_merged_total", **s) == 663721
    assert metric(tf, "pft_diskio_read_bytes_total", **s) == 198315750 * 512
    assert metric(tf, "pft_diskio_read_time_seconds_total", **s) == pytest.approx(11023.821)
    assert metric(tf, "pft_diskio_writes_completed_total", **s) == 43689337
    assert metric(tf, "pft_diskio_writes_merged_total", **s) == 26064649
    assert metric(tf, "pft_diskio_written_bytes_total", **s) == 935814844 * 512
    assert metric(tf, "pft_diskio_write_time_seconds_total", **s) == pytest.approx(261308.411)
    assert metric(tf, "pft_diskio_io_in_progress", device="dm-0") == 2
    assert metric(tf, "pft_diskio_io_time_seconds_total", **s) == pytest.approx(39853.656)
    assert metric(tf, "pft_diskio_io_weighted_time_seconds_total", **s) == pytest.approx(287466.962)
    assert metric(tf, "pft_diskio_discards_completed_total", **s) == 2055274
    assert metric(tf, "pft_diskio_discarded_bytes_total", **s) == 1748123824 * 512
    assert metric(tf, "pft_diskio_discard_time_seconds_total", **s) == pytest.approx(7563.469)
    assert metric(tf, "pft_diskio_flushes_completed_total", **s) == 4193055
    assert metric(tf, "pft_diskio_flush_time_seconds_total", **s) == pytest.approx(7571.260)


def test_counter_lines_are_exact(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    lab = 'host="validator",device="sda",majmin="8:0",kind="disk",role="nodestore"'
    assert f"pft_diskio_write_time_seconds_total{{{lab}}} 261308.411" in tf.splitlines()
    assert f"pft_diskio_writes_completed_total{{{lab}}} 43689337" in tf.splitlines()


# --- kernel field counts --------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    "nf,present,absent",
    [
        (11, ["io_weighted_time_seconds_total"], ["discards_completed_total", "flushes_completed_total"]),
        (15, ["discard_time_seconds_total"], ["flushes_completed_total", "flush_time_seconds_total"]),
        (17, ["discards_completed_total", "flush_time_seconds_total"], []),
    ],
)
def test_kernel_field_counts(fx, tmp_path, nf, present, absent):
    edit_lines(fx, lambda rows: [r[: 3 + nf] for r in rows])
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert metric(tf, "pft_diskio_kernel_fields") == nf
    for m in present:
        assert len(names(tf, f"pft_diskio_{m}")) == 5, m
        assert f"# TYPE pft_diskio_{m} counter" in tf
    for m in absent:
        assert not names(tf, f"pft_diskio_{m}") and f"pft_diskio_{m} " not in tf, m


@pytest.mark.parametrize("nf", [10, 12, 14, 16, 18])
def test_unknown_field_count_fails_closed(fx, tmp_path, capsys, nf):
    edit_lines(fx, lambda rows: [(r + ["0"] * 5)[: 3 + nf] for r in rows])
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, f"line 1: {nf} fields after the name", capsys.readouterr().err)


def test_mixed_field_counts_fail_closed(fx, tmp_path, capsys):
    edit_lines(fx, lambda rows: [r[:14] if r[2] == "sda15" else r for r in rows])
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "line 6: 11 fields, earlier lines have 17", capsys.readouterr().err)


@pytest.mark.parametrize("bad", ["-1", "1.5", "x", "0x10"])
def test_non_integer_field_fails_closed(fx, tmp_path, capsys, bad):
    edit_lines(fx, lambda rows: [r[:10] + [bad] + r[11:] if r[2] == "sda" else r for r in rows])
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "line 3: a number field is not a non-negative integer", capsys.readouterr().err)


def test_duplicate_device_fails_closed(fx, tmp_path, capsys):
    edit_lines(fx, lambda rows: rows + [rows[2]])
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "line 9: device sda listed twice", capsys.readouterr().err)


def test_empty_or_missing_diskstats_fails_closed(fx, tmp_path, capsys):
    (fx / "diskstats").write_text("\n")
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "diskstats: no device lines", capsys.readouterr().err)
    os.unlink(fx / "diskstats")
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "diskstats: FileNotFoundError", capsys.readouterr().err)


# --- nodestore resolution, partitions, renames ------------------------------------------------------------------


def test_unreadable_nodestore_fails_closed(fx, tmp_path, capsys):
    edit_json(fx, "nodestore", lambda d: d.update({NS: "error"}))
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, f"nodestore {NS}: FileNotFoundError", capsys.readouterr().err)


def test_nodestore_device_not_in_diskstats_fails_closed(fx, tmp_path, capsys):
    # e.g. the volume moved to overlay/tmpfs (anonymous 0:N device): there is no disk to watch, say so
    edit_json(fx, "nodestore", lambda d: d.update({NS: "0:45"}))
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "is on device 0:45, which is not in /proc/diskstats", capsys.readouterr().err)


def test_parent_disk_missing_from_diskstats_fails_closed(fx, tmp_path, capsys):
    edit_lines(fx, lambda rows: [r for r in rows if r[2] != "sda"])
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "nodestore chain: device sda is not in /proc/diskstats", capsys.readouterr().err)


def test_sysfs_error_on_a_watched_device_fails_closed(fx, tmp_path, capsys):
    edit_json(fx, "sysfs", lambda d: d.update({"sda14": "error"}))
    rc, tf = run(fx, tmp_path)
    assert_down(rc, tf, "device sda14: sysfs: sysfs sda14: error", capsys.readouterr().err)


def test_sysfs_error_on_a_skipped_device_is_ignored(fx, tmp_path):
    edit_json(fx, "sysfs", lambda d: d.update({"sr0": "error", "loop0": "error"}))
    rc, tf = run(fx, tmp_path)
    assert rc == 0 and metric(tf, "pft_diskio_up") == 1


def test_partition_kind_comes_from_sysfs_not_the_name(fx, tmp_path):
    # nvme0n1 ends in a digit and is a disk; nvme0n1p2 is its partition
    edit_lines(
        fx,
        lambda rows: (
            [["259", "0", "nvme0n1"] + rows[2][3:], ["259", "2", "nvme0n1p2"] + rows[3][3:]]
            + [r for r in rows if not r[2].startswith("sda")]
        ),
    )
    edit_json(
        fx,
        "sysfs",
        lambda d: d.update(
            {
                "nvme0n1": {"partition": False, "parent": None, "dm_name": "", "slaves": []},
                "nvme0n1p2": {"partition": True, "parent": "nvme0n1", "dm_name": "", "slaves": []},
            }
        ),
    )
    edit_json(fx, "nodestore", lambda d: d.update({NS: "259:2"}))
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert metric(tf, "pft_diskio_device_info", device="nvme0n1", kind="disk", role="nodestore") == 1
    assert metric(tf, "pft_diskio_device_info", device="nvme0n1p2", kind="partition", role="nodestore") == 1


def test_renamed_disk_follows_major_minor(fx, tmp_path):
    # after a reboot the same disk can enumerate as sdb: the nodestore role follows st_dev (8:17), not the name
    def rename(rows):
        out = []
        for r in rows:
            if r[2].startswith("sda"):
                r = [r[0], str(int(r[1]) + 16), "sdb" + r[2][3:]] + r[3:]
            out.append(r)
        return out

    edit_lines(fx, rename)
    edit_json(fx, "sysfs", lambda d: d.update({k.replace("sda", "sdb"): d.pop(k) for k in list(d) if "sda" in k}))
    edit_json(fx, "sysfs", lambda d: [v.update(parent="sdb") for v in d.values() if v["parent"] == "sda"])
    edit_json(fx, "nodestore", lambda d: d.update({NS: "8:17"}))
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert devices(tf) == ["dm-0", "sdb", "sdb1", "sdb14", "sdb15"]
    assert metric(tf, "pft_diskio_device_info", device="sdb1", majmin="8:17", role="nodestore") == 1
    assert metric(tf, "pft_diskio_device_info", device="sdb", majmin="8:16", role="nodestore") == 1


def test_devices_flag_and_bad_regex(fx, tmp_path, capsys):
    rc, tf = run(fx, tmp_path, "--devices", "sda1[45]")
    assert rc == 0
    # the nodestore chain is always watched
    assert devices(tf) == ["sda", "sda1", "sda14", "sda15"]
    rc, tf = run(fx, tmp_path, "--devices", "sda(")
    assert rc == 2 and metric(tf, "pft_diskio_up") == 0


# --- textfile -------------------------------------------------------------------------------------------------


def test_unwritable_textfile_is_exit_2(fx, tmp_path):
    ro = tmp_path / "ro"
    ro.mkdir()
    ro.chmod(0o555)
    try:
        if os.access(ro, os.W_OK):
            pytest.skip("running as root: directory permissions are not enforced")
        rc = diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--textfile", str(ro / "x.prom")])
        assert rc == 2
    finally:
        ro.chmod(0o755)


def test_textfile_is_atomic_and_world_readable(fx, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    (out / "pft_diskio_validator.prom").write_text("old\n")
    rc, tf = run(fx, tmp_path)
    assert rc == 0 and tf.startswith("# HELP pft_diskio_up")
    assert sorted(os.listdir(out)) == ["pft_diskio_validator.prom"]  # no .diskio.* temp file left
    assert stat.S_IMODE(os.stat(out / "pft_diskio_validator.prom").st_mode) == 0o644


def test_label_values_are_escaped(fx, tmp_path):
    edit_json(fx, "sysfs", lambda d: d["dm-0"].update(dm_name='a"b\\c'))
    rc, tf = run(fx, tmp_path)
    assert rc == 0
    assert 'dm_name="a\\"b\\\\c"' in tf


def test_host_label(fx, tmp_path):
    _rc, tf = run(fx, tmp_path, "--host", "sentry")
    assert metric(tf, "pft_diskio_up", host="sentry") == 1
    assert 'host="validator"' not in tf


def test_every_sample_has_help_and_type(fx, tmp_path):
    _rc, tf = run(fx, tmp_path)
    helped = set(re.findall(r"^# HELP (\w+) ", tf, re.MULTILINE))
    typed = set(re.findall(r"^# TYPE (\w+) (?:gauge|counter)$", tf, re.MULTILINE))
    sampled = set(re.findall(r"^(\w+)\{", tf, re.MULTILINE))
    assert sampled == helped == typed
    assert len(sampled) == 5 + len(diskio.FIELDS)
    # Prometheus counters end in _total; the one non-counter field is the in-flight gauge
    assert re.findall(r"^# TYPE (\w+) gauge$", tf, re.MULTILINE) == [
        "pft_diskio_up",
        "pft_diskio_collect_timestamp_seconds",
        "pft_diskio_read_errors",
        "pft_diskio_kernel_fields",
        "pft_diskio_device_info",
        "pft_diskio_io_in_progress",
    ]


def test_json_output(fx, tmp_path, capsys):
    rc = diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--format", "json"])
    doc = json.loads(capsys.readouterr().out)
    assert rc == 0 and doc["exit"] == 0 and doc["kernel_fields"] == 17 and doc["rates"] is None
    assert [d["device"] for d in doc["devices"]] == ["dm-0", "sda", "sda1", "sda14", "sda15"]


# --- --interval rates (iostat-style table) ----------------------------------------------------------------------


def dev(name, fields, majmin="8:0", role="nodestore"):
    return {"device": name, "majmin": majmin, "kind": "disk", "role": role, "dm_name": "", "fields": fields}


def f17(r=0, rt=0, w=0, wt=0, inflight=0, io=0, wio=0):
    return [r, 0, 0, rt, w, 0, 0, wt, inflight, io, wio] + [0] * 6


def test_rates_match_iostat_math():
    a = [dev("sda", f17())]
    b = [dev("sda", f17(r=20, rt=100, w=50, wt=10000, inflight=3, io=9500, wio=30000))]
    (r,) = diskio.rates(a, b, 10.0)
    assert r["r_s"] == 2.0 and r["w_s"] == 5.0
    assert r["r_await"] == pytest.approx(0.005) and r["w_await"] == pytest.approx(0.2)
    assert r["util"] == pytest.approx(0.95) and r["aqu"] == pytest.approx(3.0)
    assert diskio.findings(r, 0.1, 0.5, 0.9) == ["WRITE_LATENCY", "SATURATED"]


@pytest.mark.parametrize(
    "w,wt,expect",
    [
        (4, 4000, []),  # 1000 ms await but 0.4 ops/s < min-ops 0.5: ignored
        (5, 5000, ["WRITE_LATENCY"]),  # 0.5 ops/s is enough (inclusive)
        (5, 500, []),  # await 100 ms is not above 100 ms
        (5, 505, ["WRITE_LATENCY"]),
    ],
)
def test_min_ops_guard_and_threshold_edges(w, wt, expect):
    (r,) = diskio.rates([dev("sda", f17())], [dev("sda", f17(w=w, wt=wt))], 10.0)
    assert diskio.findings(r, 0.1, 0.5, 0.9) == expect


def test_rates_flag_a_counter_reset_and_skip_new_or_renumbered_devices():
    a = [dev("sda", f17(w=100, wt=100)), dev("sdb", f17(), majmin="8:16")]
    b = [dev("sda", f17(w=5, wt=5)), dev("sdb", f17(), majmin="8:32"), dev("sdc", f17(), majmin="8:48")]
    rows = diskio.rates(a, b, 1.0)
    assert [(r["device"], r["reset"]) for r in rows] == [("sda", True)]
    text, rc = diskio.table([], 17, rows)
    assert "counters went backwards" in text and rc == 0


def test_rates_table_exit_1_on_a_finding():
    rows = diskio.rates([dev("sda", f17())], [dev("sda", f17(r=10, rt=5000))], 1.0)
    text, rc = diskio.table([], 17, rows)
    assert rc == 1
    assert re.search(r"^sda .* READ_LATENCY$", text, re.MULTILINE)
    assert text.endswith("-> exit 1")


def test_interval_needs_live_inputs(fx):
    with pytest.raises(SystemExit):
        diskio.main(["check", "--fixture", str(fx), "--interval", "1"])
    with pytest.raises(SystemExit):
        diskio.main(["check", "--interval", "0"])


# --- pull / validate (the validator copies the sentry's textfile) ------------------------------------------------


@pytest.fixture
def peer(fx, tmp_path):
    """A 'remote' dir holding a real sentry textfile, a local textfile dir, and an env whose PULL_SSH is `env`
    (so `env cat -- REMOTE/pft_diskio_sentry.prom` reads it locally)."""
    remote, local = tmp_path / "remote", tmp_path / "local"
    remote.mkdir()
    local.mkdir()
    assert diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--host", "sentry",
                        "--textfile", str(remote / "pft_diskio_sentry.prom")]) == 0  # fmt: skip
    env = {"PULL_SSH": "env", "REMOTE_DIR": str(remote), "TEXTFILE_DIR": str(local), "HOST_LABEL": "validator"}
    return remote, local, env


def test_pull_copies_a_valid_textfile(peer, capsys):
    remote, local, env = peer
    assert diskio.pull("sentry", env) == 0
    assert (local / "pft_diskio_sentry.prom").read_bytes() == (remote / "pft_diskio_sentry.prom").read_bytes()
    assert stat.S_IMODE(os.stat(local / "pft_diskio_sentry.prom").st_mode) == 0o644
    assert "valid" in capsys.readouterr().out


@pytest.mark.parametrize(
    "edit,reason",
    [
        (lambda t: t.replace('host="sentry"', 'host="validator"'), 'first label is not host="sentry"'),
        (lambda t: t + 'node_load1{host="sentry"} 1\n', "not a pft_diskio_ sample"),
        (lambda t: t + 'pft_diskio_up{host="sentry"} one\n', "not a pft_diskio_ sample"),
        (lambda t: re.sub(r"(?m)^pft_diskio_up\{.*\n", "", t), "no pft_diskio_up sample"),
        (
            lambda t: re.sub(r"(?m)^pft_diskio_collect_timestamp_seconds\{.*\n", "", t),
            "no pft_diskio_collect_timestamp_seconds sample",
        ),
    ],
)
def test_pull_refuses_an_invalid_textfile_and_keeps_the_old_one(peer, capsys, edit, reason):
    remote, local, env = peer
    (local / "pft_diskio_sentry.prom").write_text("old\n")
    f = remote / "pft_diskio_sentry.prom"
    f.write_text(edit(f.read_text()))
    assert diskio.pull("sentry", env) == 2
    assert reason in capsys.readouterr().err
    assert (local / "pft_diskio_sentry.prom").read_text() == "old\n"
    assert os.listdir(local) == ["pft_diskio_sentry.prom"]  # no temp file left


def test_pull_size_cap_is_exact(peer, capsys):
    remote, local, env = peer
    size = os.path.getsize(remote / "pft_diskio_sentry.prom")
    assert diskio.pull("sentry", {**env, "MAX_BYTES": str(size - 1)}) == 2
    assert f"too big ({size} bytes)" in capsys.readouterr().err
    assert os.listdir(local) == []
    assert diskio.pull("sentry", {**env, "MAX_BYTES": str(size)}) == 0


def test_pull_fetch_failure_is_exit_1(peer, capsys):
    remote, local, env = peer
    os.unlink(remote / "pft_diskio_sentry.prom")
    assert diskio.pull("sentry", env) == 1
    assert "fetch of pft_diskio_sentry.prom failed: rc 1" in capsys.readouterr().err
    assert os.listdir(local) == []


def test_pull_timeout_is_exit_1(peer, capsys):
    _remote, _local, env = peer
    assert diskio.pull("sentry", {**env, "PULL_SSH": "sh -c 'sleep 5' x", "PULL_TIMEOUT": "1"}) == 1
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
    assert diskio.pull(name, {**env, **extra}) == 3
    assert os.listdir(local) == []


def test_validate_cli(peer, capsys):
    remote, _local, _env = peer
    f = str(remote / "pft_diskio_sentry.prom")
    assert diskio.main(["validate", f, "sentry"]) == 0
    assert diskio.main(["validate", f, "validator"]) == 2
    assert 'first label is not host="validator"' in capsys.readouterr().out
    assert diskio.main(["validate", f + ".missing", "sentry"]) == 2
    assert diskio.main(["validate", f]) == 3


def test_down_textfile_is_valid_for_pull(fx, tmp_path):
    # the fail-closed textfile (up 0, no devices) must still pass validation, or the peer's outage would hide as stale
    os.unlink(fx / "diskstats")
    tf = tmp_path / "down.prom"
    assert (
        diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--host", "sentry", "--textfile", str(tf)]) == 2
    )
    assert diskio.validate(tf.read_text(), "sentry") is None
    assert 'pft_diskio_up{host="sentry"} 0' in tf.read_text()


# --- conf file and --write --------------------------------------------------------------------------------------


def test_conf_sets_defaults_and_environment_wins(fx, tmp_path, monkeypatch):
    conf = tmp_path / "diskio.env"
    conf.write_text(f'# comment\nHOST_LABEL=sentry\nNODESTORE_PATH="/srv/drill"\nTEXTFILE_DIR={tmp_path}\n')
    monkeypatch.setenv("PFT_DISKIO_CONF", str(conf))
    monkeypatch.setenv("PFT_DISKIO_TEST", "1")  # the temp conf is not root-owned
    assert diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--write"]) == 0
    text = (tmp_path / "pft_diskio_sentry.prom").read_text()
    assert 'pft_diskio_up{host="sentry"} 1' in text
    assert metric(text, "pft_diskio_device_info", device="dm-0", role="nodestore") == 1
    monkeypatch.setenv("HOST_LABEL", "validator")
    assert diskio.main(["check", "--fixture", str(fx), "--now", str(NOW), "--write"]) == 0
    assert (tmp_path / "pft_diskio_validator.prom").exists()


@pytest.mark.parametrize("body", ["BOGUS=1\n", "HOST_LABEL\n"])
def test_conf_unknown_or_malformed_line_is_exit_3(fx, tmp_path, monkeypatch, capsys, body):
    conf = tmp_path / "diskio.env"
    conf.write_text(body)
    monkeypatch.setenv("PFT_DISKIO_CONF", str(conf))
    monkeypatch.setenv("PFT_DISKIO_TEST", "1")
    assert diskio.main(["check", "--fixture", str(fx), "--now", str(NOW)]) == 3
    assert "line 1: unknown setting" in capsys.readouterr().err


def test_conf_not_owned_by_root_is_refused(fx, tmp_path, monkeypatch, capsys):
    if os.geteuid() == 0:
        pytest.skip("owner check needs a non-root test user")
    conf = tmp_path / "diskio.env"
    conf.write_text("HOST_LABEL=sentry\n")
    monkeypatch.setenv("PFT_DISKIO_CONF", str(conf))
    assert diskio.main(["check", "--fixture", str(fx), "--now", str(NOW)]) == 3
    assert "is not owned by root" in capsys.readouterr().err


def test_write_rejects_textfile_and_bad_host(fx, tmp_path):
    with pytest.raises(SystemExit):
        diskio.main(["check", "--fixture", str(fx), "--write", "--textfile", str(tmp_path / "x.prom")])
    with pytest.raises(SystemExit):
        diskio.main(["check", "--fixture", str(fx), "--write", "--host", "Bad Host"])
