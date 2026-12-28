#!/usr/bin/env python3
"""Offline tests for pft-netwatch (netwatch.py) against fixture folders; no root, no real /proc.

fixtures/validator and fixtures/sentry are redacted live captures (tests/capture_fixture.py) of both hosts, kernel
5.15: the host namespace (pid 1) and the postfiatd / postfiatd-sentry container namespace (fake pid 4242). Each test
copies one to a temp dir and changes one input. NOW is fixed.
Run: TMPDIR=$HOME/.cache python3 -m pytest -q -p no:cacheprovider netwatch/tests
"""

import hashlib
import json
import os
import re
import shutil
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
sys.path.insert(0, PKG)
import netwatch

FIX = os.path.join(HERE, "fixtures")
NOW = 1798003600
CONT = {"validator": "postfiatd", "sentry": "postfiatd-sentry"}


@pytest.fixture(autouse=True)
def clean_env(monkeypatch, tmp_path):
    # never read the host's /etc/pft-netwatch.env or inherit its settings; main() copies conf keys into os.environ
    monkeypatch.setenv("PFT_NETWATCH_CONF", str(tmp_path / "no-such.env"))
    for k in netwatch.CONF_KEYS:
        monkeypatch.delenv(k, raising=False)


def copy(tmp_path, host="validator"):
    d = tmp_path / host
    shutil.copytree(os.path.join(FIX, host), d)
    return d


def edit_json(d, name, fn):
    p = d / (name + ".json")
    doc = json.loads(p.read_text())
    fn(doc)
    p.write_text(json.dumps(doc))


def run(d, tmp_path, host="validator", containers=None, *extra):
    """-> (rc, textfile text or None)"""
    tf = tmp_path / "out" / f"pft_netwatch_{host}.prom"
    tf.parent.mkdir(exist_ok=True)
    c = CONT[host] if containers is None else containers
    args = ["collect", "--fixture", str(d), "--host", host, "--containers", c, "--now", str(NOW), "--textfile", str(tf)]
    rc = netwatch.main(args + list(extra))
    return rc, tf.read_text() if tf.exists() else None


def samples(text, metric):
    """{labels string: value} for one metric name."""
    out = {}
    for line in text.splitlines():
        if line.startswith(metric + "{"):
            lab, val = line[len(metric) + 1 :].rsplit("} ", 1)
            out[lab] = float(val)
    return out


def raw(d, sub, name):
    return (d / sub / name).read_text()


# --- live captures of both hosts


@pytest.mark.parametrize("host", ["validator", "sentry"])
def test_live_capture_collects_both_namespaces(tmp_path, host):
    d = copy(tmp_path, host)
    rc, tf = run(d, tmp_path, host)
    assert rc == 0
    up = samples(tf, "pft_netwatch_netns_up")
    assert up == {
        f'host="{host}",netns="host",container="",reason="ok"': 1,
        f'host="{host}",netns="container",container="{CONT[host]}",reason="ok"': 1,
    }
    assert samples(tf, "pft_netwatch_up") == {f'host="{host}"': 1}
    assert samples(tf, "pft_netwatch_collect_timestamp_seconds") == {f'host="{host}"': NOW}
    tcp = samples(tf, "pft_netwatch_tcp_total")
    ext = samples(tf, "pft_netwatch_tcpext_total")
    assert len(tcp) == 2 * len(netwatch.TCP) and len(ext) == 2 * len(netwatch.TCPEXT)
    # every value equals the captured file's field for that namespace (host from host/, container from 4242/)
    for sub, lab in (("host", 'netns="host",container=""'), ("4242", f'netns="container",container="{CONT[host]}"')):
        snmp = netwatch.parse_pairs(raw(d, sub, "snmp"), "Tcp", "t")
        nst = netwatch.parse_pairs(raw(d, sub, "netstat"), "TcpExt", "t")
        for k in netwatch.TCP:
            assert tcp[f'host="{host}",{lab},counter="{k}"'] == snmp[k]
        for k in netwatch.TCPEXT:
            assert ext[f'host="{host}",{lab},counter="{k}"'] == nst[k]
        st = netwatch.parse_sockstat(raw(d, sub, "sockstat"))["TCP"]
        for k in netwatch.SOCKSTAT_TCP:
            assert samples(tf, "pft_netwatch_sockstat_tcp")[f'host="{host}",{lab},state="{k}"'] == st[k]
    # the two namespaces really differ (not the host's files read twice)
    assert raw(d, "host", "snmp") != raw(d, "4242", "snmp")


def test_interfaces_per_namespace(tmp_path):
    d = copy(tmp_path)
    _, tf = run(d, tmp_path)
    ifs = samples(tf, "pft_netwatch_iface_total")
    host_if = {re.search(r'iface="([^"]+)"', k).group(1) for k in ifs if 'netns="host"' in k}
    cont_if = {re.search(r'iface="([^"]+)"', k).group(1) for k in ifs if 'netns="container"' in k}
    assert host_if == set(netwatch.parse_dev(raw(d, "host", "dev")))
    assert cont_if == set(netwatch.parse_dev(raw(d, "4242", "dev"))) == {"lo", "eth0"}
    assert "docker0" in host_if
    assert len(ifs) == (len(host_if) + len(cont_if)) * 2 * len(netwatch.IFACE)
    dev = netwatch.parse_dev(raw(d, "4242", "dev"))
    k = 'host="validator",netns="container",container="postfiatd",iface="eth0",dir="tx",counter="drop"'
    assert ifs[k] == dev["eth0"]["tx"]["drop"]


def test_tcp_mem_is_written_once_for_the_host_namespace(tmp_path):
    d = copy(tmp_path)
    (d / "tcp_mem").write_text("100\t200\t300\n")
    _, tf = run(d, tmp_path)
    assert samples(tf, "pft_netwatch_tcp_mem_limit_pages") == {
        'host="validator",netns="host",container="",level="low"': 100,
        'host="validator",netns="host",container="",level="pressure"': 200,
        'host="validator",netns="host",container="",level="high"': 300,
    }
    mem = netwatch.parse_sockstat(raw(d, "host", "sockstat"))["TCP"]["mem"]
    assert samples(tf, "pft_netwatch_tcp_mem_pages") == {'host="validator",netns="host",container=""': mem}


def test_host_only_when_no_containers_configured(tmp_path):
    d = copy(tmp_path)
    rc, tf = run(d, tmp_path, containers="")
    assert rc == 0
    assert list(samples(tf, "pft_netwatch_netns_up")) == ['host="validator",netns="host",container="",reason="ok"']
    assert 'netns="container"' not in tf


# --- a configured container that cannot be read: status metric, other namespaces still written, exit 1


def container_down(tf, reason, host="validator"):
    up = samples(tf, "pft_netwatch_netns_up")
    assert up[f'host="{host}",netns="host",container="",reason="ok"'] == 1
    assert up[f'host="{host}",netns="container",container="{CONT[host]}",reason="{reason}"'] == 0
    assert len(up) == 2
    assert 'netns="container",container="' + CONT[host] + '",counter=' not in tf
    assert samples(tf, "pft_netwatch_up") == {f'host="{host}"': 1}
    assert samples(tf, "pft_netwatch_tcp_total")[f'host="{host}",netns="host",container="",counter="OutSegs"'] > 0


def test_missing_container(tmp_path):
    d = copy(tmp_path)
    edit_json(d, "containers", lambda doc: doc.clear())
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "missing")


def test_stopped_container(tmp_path):
    d = copy(tmp_path, "sentry")
    edit_json(d, "containers", lambda doc: doc[0].update(running=False, pid=0))
    rc, tf = run(d, tmp_path, "sentry")
    assert rc == 1
    container_down(tf, "stopped", "sentry")


def test_container_sharing_the_host_netns_is_refused(tmp_path):
    d = copy(tmp_path)
    edit_json(d, "netns", lambda doc: doc.update({"4242": doc["1"]}))
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "host_netns")


def test_pid_of_another_container_is_refused(tmp_path):
    d = copy(tmp_path)
    edit_json(d, "cgroup", lambda doc: doc.update({"4242": "0::/system.slice/docker-" + "a" * 64 + ".scope\n"}))
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "pid_mismatch")


def test_pid_gone(tmp_path):
    d = copy(tmp_path)
    edit_json(d, "netns", lambda doc: doc.pop("4242"))
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "pid_gone")


def test_two_running_containers_with_one_name_are_ambiguous(tmp_path):
    d = copy(tmp_path)
    edit_json(d, "containers", lambda doc: doc.append(dict(doc[0], id="b" * 64, pid=4243)))
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "ambiguous")


def test_unreadable_container_files(tmp_path):
    d = copy(tmp_path)
    (d / "4242" / "netstat").unlink()
    rc, tf = run(d, tmp_path)
    assert rc == 1
    container_down(tf, "unreadable")


def test_one_bad_container_does_not_hide_another(tmp_path):
    d = copy(tmp_path)
    rc, tf = run(d, tmp_path, "validator", "postfiatd,no-such-node")
    assert rc == 1
    up = samples(tf, "pft_netwatch_netns_up")
    assert up['host="validator",netns="container",container="postfiatd",reason="ok"'] == 1
    assert up['host="validator",netns="container",container="no-such-node",reason="missing"'] == 0


# --- fail closed on the host namespace: exit 2, textfile with up 0 and nothing else


@pytest.mark.parametrize(
    "breakit",
    [
        lambda d: (d / "host" / "snmp").unlink(),
        lambda d: (d / "host" / "snmp").write_text(raw(d, "host", "snmp").replace("Tcp: 1 ", "Tcp: x ")),
        lambda d: (d / "host" / "netstat").write_text(raw(d, "host", "netstat").replace("ListenOverflows", "LO")),
        lambda d: (d / "host" / "sockstat").write_text("sockets: used 5\n"),
        lambda d: (d / "host" / "dev").write_text("h1\nh2\n eth0: 1 2 3\n"),
        lambda d: (d / "tcp_mem").write_text("1 2\n"),
        lambda d: edit_json(d, "netns", lambda doc: doc.pop("1")),
    ],
    ids=[
        "snmp_missing",
        "snmp_not_int",
        "tcpext_field_missing",
        "sockstat_tcp_missing",
        "dev_short",
        "tcp_mem_bad",
        "host_netns_unreadable",
    ],
)
def test_host_namespace_fails_closed(tmp_path, breakit, capsys):
    d = copy(tmp_path)
    breakit(d)
    rc, tf = run(d, tmp_path)
    assert rc == 2
    assert samples(tf, "pft_netwatch_up") == {'host="validator"': 0}
    assert samples(tf, "pft_netwatch_read_errors") == {'host="validator"': 1}
    assert "pft_netwatch_netns_up" not in tf and "pft_netwatch_tcp_total" not in tf
    assert capsys.readouterr().err.startswith("ERROR: ")


def test_snmp_header_value_mismatch():
    with pytest.raises(netwatch.InputError, match="header has 3 fields, values 2"):
        netwatch.parse_pairs("Tcp: A B C\nTcp: 1 2\n", "Tcp", "snmp")
    with pytest.raises(netwatch.InputError, match="1 'Tcp:' lines"):
        netwatch.parse_pairs("Tcp: A B C\n", "Tcp", "snmp")
    # a second header/value pair (two files concatenated, a kernel change) is refused, not silently half-read
    with pytest.raises(netwatch.InputError, match="4 'Tcp:' lines"):
        netwatch.parse_pairs("Tcp: A B\nTcp: 1 2\nTcp: A B\nTcp: 3 4\n", "Tcp", "snmp")


def test_textfile_write_is_atomic_and_leaves_no_temp(tmp_path):
    d = copy(tmp_path)
    run(d, tmp_path)
    assert sorted(os.listdir(tmp_path / "out")) == ["pft_netwatch_validator.prom"]
    assert oct((tmp_path / "out" / "pft_netwatch_validator.prom").stat().st_mode & 0o777) == "0o644"


def test_status_table_and_json(tmp_path, capsys):
    d = copy(tmp_path)
    assert netwatch.main(["status", "--fixture", str(d), "--containers", "postfiatd"]) == 0
    out = capsys.readouterr().out
    assert re.search(r"^container +postfiatd +ok ", out, re.MULTILINE)
    assert "RESULT: 2 namespace(s), 0 not readable" in out
    assert netwatch.main(["status", "--fixture", str(d), "--containers", "postfiatd", "--format", "json"]) == 0
    doc = json.loads(capsys.readouterr().out)
    assert [s["netns"] for s in doc["namespaces"]] == ["host", "container"] and doc["exit"] == 0


@pytest.mark.parametrize("bad", ["postfiatd,postfiatd", "bad name", "-x"])
def test_container_names_validated(tmp_path, bad):
    with pytest.raises(SystemExit):
        netwatch.main(["status", "--fixture", str(copy(tmp_path)), "--containers", bad])


def test_textfile_only_with_collect(tmp_path):
    with pytest.raises(SystemExit):
        netwatch.main(["status", "--fixture", str(copy(tmp_path)), "--textfile", str(tmp_path / "x")])


# --- validate and pull


def own_textfile(tmp_path, host):
    _, tf = run(copy(tmp_path, host), tmp_path, host)
    return tf


def test_validate_accepts_own_file_only(tmp_path):
    tf = own_textfile(tmp_path, "sentry")
    assert netwatch.validate(tf, "sentry") is None
    assert netwatch.validate(tf, "validator").startswith('line 3: first label is not host="validator"')
    assert netwatch.validate(tf + "evil_metric 1\n", "sentry").endswith("not a pft_netwatch_ sample")
    no_up = "\n".join(x for x in tf.splitlines() if not x.startswith("pft_netwatch_up{"))
    assert netwatch.validate(no_up, "sentry") == "no pft_netwatch_up sample"


def pull_env(tmp_path, remote, **kw):
    dest = tmp_path / "textfile"
    dest.mkdir(exist_ok=True)
    env = {"PULL_SSH": "env", "REMOTE_DIR": str(remote), "TEXTFILE_DIR": str(dest), "HOST_LABEL": "validator"}
    env.update(kw)
    return env, dest


def test_pull_copies_a_valid_peer_file(tmp_path):
    remote = tmp_path / "remote"
    remote.mkdir()
    text = own_textfile(tmp_path, "sentry")
    (remote / "pft_netwatch_sentry.prom").write_text(text)
    env, dest = pull_env(tmp_path, remote)
    assert netwatch.pull("sentry", env) == 0
    assert (dest / "pft_netwatch_sentry.prom").read_text() == text


@pytest.mark.parametrize(
    "content,kw,rc",
    [
        ("validator", {}, 2),  # the validator's own file under the sentry's name: wrong host label
        ("garbage", {}, 2),
        ("sentry", {"MAX_BYTES": "100"}, 2),
        (None, {}, 1),  # remote file missing: cat fails
        ("sentry", {"PULL_SSH": "false"}, 1),
        ("sentry", {"PULL_SSH": ""}, 3),
        ("sentry", {"PULL_TIMEOUT": "0"}, 3),
    ],
)
def test_pull_refuses(tmp_path, content, kw, rc):
    remote = tmp_path / "remote"
    remote.mkdir()
    if content == "garbage":
        (remote / "pft_netwatch_sentry.prom").write_text("rm -rf /\n")
    elif content:
        (remote / "pft_netwatch_sentry.prom").write_text(own_textfile(tmp_path, content))
    env, dest = pull_env(tmp_path, remote, **kw)
    assert netwatch.pull("sentry", env) == rc
    assert not (dest / "pft_netwatch_sentry.prom").exists()


def test_pull_never_overwrites_own_file(tmp_path):
    env, _ = pull_env(tmp_path, tmp_path)
    assert netwatch.pull("validator", env) == 3
    assert netwatch.pull("Bad Name", env) == 3


# --- settings file


def test_conf_unknown_key_is_refused(tmp_path, monkeypatch, capsys):
    conf = tmp_path / "netwatch.env"
    conf.write_text("HOST_LABEL=sentry\nNTFY_TOPIC=x\n")
    monkeypatch.setenv("PFT_NETWATCH_CONF", str(conf))
    monkeypatch.setenv("PFT_NETWATCH_TEST", "1")
    assert netwatch.main(["status", "--fixture", str(copy(tmp_path))]) == 3
    assert "unknown setting 'NTFY_TOPIC'" in capsys.readouterr().err


def test_version_and_validate_need_no_conf(tmp_path, monkeypatch, capsys):
    # the installed conf is root-only (0600): an unprivileged `pft-netwatch version` / `validate` must still work,
    # while every command that uses settings still fails closed on an unreadable conf
    conf = tmp_path / "netwatch.env"
    conf.write_text("HOST_LABEL=sentry\n")
    conf.chmod(0)
    monkeypatch.setenv("PFT_NETWATCH_CONF", str(conf))
    monkeypatch.setattr(netwatch, "load_conf", lambda *a, **k: (_ for _ in ()).throw(PermissionError(13, "denied")))
    assert netwatch.main(["version"]) == 0
    tf = tmp_path / "s.prom"
    tf.write_text('pft_netwatch_up{host="sentry"} 1\npft_netwatch_collect_timestamp_seconds{host="sentry"} 1\n')
    assert netwatch.main(["validate", str(tf), "sentry"]) == 0
    assert netwatch.main(["pull", "--host", "sentry"]) == 3
    assert netwatch.main(["status", "--fixture", str(copy(tmp_path))]) == 3
    assert capsys.readouterr().err.count("pft-netwatch: [Errno 13] denied") == 2


def test_conf_must_be_root_owned(tmp_path):
    conf = tmp_path / "netwatch.env"
    conf.write_text("HOST_LABEL=sentry\n")
    if os.geteuid() == 0:
        pytest.skip("running as root")
    with pytest.raises(netwatch.InputError, match="not owned by root"):
        netwatch.load_conf(str(conf), {})


def test_conf_values_fill_only_unset_keys(tmp_path):
    conf = tmp_path / "netwatch.env"
    conf.write_text("# c\nHOST_LABEL='sentry'\nCONTAINERS=postfiatd-sentry\n")
    env = {"CONTAINERS": "other"}
    netwatch.load_conf(str(conf), env, require_root=False)
    assert env == {"HOST_LABEL": "sentry", "CONTAINERS": "other"}


# --- redaction of the committed captures


def test_fixtures_hold_no_addresses_or_real_ids():
    for root, _, files in os.walk(FIX):
        for f in files:
            with open(os.path.join(root, f)) as fh:
                text = fh.read()
            assert not re.search(r"\b(\d{1,3}\.){3}\d{1,3}\b", text), f
            for cid in re.findall(r"[0-9a-f]{64}", text):
                assert cid in {hashlib.sha256(f"netwatch-fixture-{n}".encode()).hexdigest() for n in CONT.values()}, f
