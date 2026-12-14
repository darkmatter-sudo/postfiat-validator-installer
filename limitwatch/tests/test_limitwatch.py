"""Tests for limitwatch_lib.py and pft-limitwatch.sh.

Inputs are the redacted real `iptables-save -c -t filter` captures of both hosts (tests/fixtures) and edits of them:
an absent rule, a duplicated rule, a re-ordered layer, a plain `ufw allow` without the limit, an unrelated rule
inserted above the limits (shape match, not position), negated shapes, a counter reset, an unreadable family, an
oversized output and missing tools. The shell tests run the real script with stub iptables-save/ip6tables-save on
PATH; every error path asserts what was (not) written.
"""

import json
import os
import re
import shutil
import stat
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FIX = os.path.join(HERE, "fixtures")
LIB = os.path.join(ROOT, "limitwatch_lib.py")
SCRIPT = os.path.join(ROOT, "pft-limitwatch.sh")
NOW = 1800000000
SAMPLE = re.compile(r"^(pft_limitwatch_[a-z_]+)\{([^}]*)\} ([0-9]+)$")
DU = "docker_user"


def fix(name):
    with open(os.path.join(FIX, name), encoding="utf-8") as fh:
        return fh.read()


def write(tmp, name, text):
    p = os.path.join(str(tmp), name)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(text)
    return p


def lib(*args):
    return subprocess.run(["python3", "-I", LIB, *args], capture_output=True, text=True, check=False)


def samples(text):
    out = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        m = SAMPLE.match(line)
        assert m, f"malformed sample line: {line!r}"
        labels = dict(kv.split("=", 1) for kv in m.group(2).split(","))
        key = (m.group(1), tuple(sorted((k, v.strip('"')) for k, v in labels.items() if k != "host")))
        assert key not in out, f"duplicate series {key}"
        out[key] = int(m.group(3))
    return out


def val(s, name, **labels):
    want = tuple(sorted(labels.items()))
    for (n, lab), v in s.items():
        if n == f"pft_limitwatch_{name}" and all(item in lab for item in want):
            return v
    return None


def render(tmp, v4, v6, host="validator", state=None, now=NOW):
    p4 = write(tmp, "v4", v4) if v4 is not None else "-"
    p6 = write(tmp, "v6", v6) if v6 is not None else "-"
    st = state or os.path.join(str(tmp), "state.json")
    r = lib("render", host, p4, p6, st, str(now))
    return r, samples(r.stdout) if r.returncode in (0, 1) else {}


def drop_line(text, needle):
    lines = text.splitlines()
    hit = [i for i, line in enumerate(lines) if needle in line]
    assert len(hit) == 1, f"{needle!r} must match exactly one line, got {len(hit)}"
    del lines[hit[0]]
    return "\n".join(lines) + "\n"


def dup_line(text, needle):
    lines = text.splitlines()
    hit = [i for i, line in enumerate(lines) if needle in line]
    assert len(hit) == 1
    lines.insert(hit[0] + 1, lines[hit[0]])
    return "\n".join(lines) + "\n"


V4 = fix("validator-v4.save")
V6 = fix("validator-v6.save")
S4 = fix("sentry-v4.save")
S6 = fix("sentry-v6.save")
CONNLIMIT = "--connlimit-above 50"
NEWDROP = "--state NEW -j DROP"
UFW_UPDATE = "--update --seconds 30"


# ---------- library: real captures ----------
@pytest.mark.parametrize("v4,v6,v6ufw", [(V4, V6, 1), (S4, S6, 0)], ids=["validator", "sentry"])
def test_real_captures_all_expected_present(tmp_path, v4, v6, v6ufw):
    r, s = render(tmp_path, v4, v6)
    assert r.returncode == 0, r.stderr
    assert val(s, "up", family="v4") == 1 and val(s, "up", family="v6") == 1
    assert val(s, "last_run_timestamp_seconds") == NOW
    assert val(s, "layer_expected", family="v4", layer=DU) == 1
    assert val(s, "layer_expected", family="v4", layer="ufw") == 1
    assert val(s, "layer_expected", family="v6", layer=DU) == 0  # no DOCKER ACCEPT for 2559 on v6
    assert val(s, "layer_expected", family="v6", layer="ufw") == v6ufw
    for layer, rules in (("docker_user", 4), ("ufw", 3)):
        assert val(s, "layer_ok", family="v4", layer=layer) == 1
        n = sum(
            1
            for (k, lab) in s
            if k == "pft_limitwatch_rule_matches" and ("family", "v4") in lab and ("layer", layer) in lab
        )
        assert n == rules


def test_counters_equal_capture(tmp_path):
    _, s = render(tmp_path, S4, S6)
    # the [pkts:bytes] of the fixture lines, read independently of the library
    for needle, rule, layer in (
        ("RELATED,ESTABLISHED", "established", DU),
        (CONNLIMIT, "connlimit_drop", DU),
        ("--limit 100/sec", "new_accept", DU),
        (NEWDROP, "new_drop", DU),
        ("--set --name", "recent_set", "ufw"),
        (UFW_UPDATE, "recent_limit", "ufw"),
        ("-j ufw-user-limit-accept", "limit_accept", "ufw"),
    ):
        line = [x for x in S4.splitlines() if needle in x and "2559" in x]
        assert len(line) == 1
        pk, by = map(int, line[0][1 : line[0].index("]")].split(":"))
        assert val(s, "rule_packets_total", family="v4", layer=layer, rule=rule) == pk
        assert val(s, "rule_bytes_total", family="v4", layer=layer, rule=rule) == by


def test_action_labels_and_no_address_labels(tmp_path):
    r, s = render(tmp_path, S4, S6)
    drops = {dict(lab)["rule"] for (n, lab) in s if n == "pft_limitwatch_rule_matches" and ("action", "drop") in lab}
    assert drops == {"connlimit_drop", "new_drop", "recent_limit"}
    allowed = {"family", "layer", "rule", "action"}
    for _, lab in s:
        assert {k for k, _ in lab} <= allowed
    assert not re.search(r"\d+\.\d+\.\d+\.\d+|br-|DEFAULT|2001:", r.stdout)
    assert len(r.stdout.encode()) < 65536


# ---------- absent / duplicate / order / shape ----------
@pytest.mark.parametrize(
    "needle,layer,rule",
    [
        ("RELATED,ESTABLISHED", DU, "established"),
        (CONNLIMIT, DU, "connlimit_drop"),
        ("--limit 100/sec", DU, "new_accept"),
        (NEWDROP, DU, "new_drop"),
        ("--set --name", "ufw", "recent_set"),
        (UFW_UPDATE, "ufw", "recent_limit"),
        ("--dport 2559 -j ufw-user-limit-accept", "ufw", "limit_accept"),
    ],
)
def test_absent_rule(tmp_path, needle, layer, rule):
    r, s = render(tmp_path, drop_line(V4, needle), V6)
    assert r.returncode == 1
    assert val(s, "rule_matches", family="v4", layer=layer, rule=rule) == 0
    assert val(s, "rule_packets_total", family="v4", layer=layer, rule=rule) is None
    assert val(s, "layer_ok", family="v4", layer=layer) == 0
    assert val(s, "layer_expected", family="v4", layer=layer) == 1
    other = "ufw" if layer == DU else DU
    assert val(s, "layer_ok", family="v4", layer=other) == 1


def test_duplicate_rule_sums_and_fails(tmp_path):
    r, s = render(tmp_path, dup_line(V4, NEWDROP), V6)
    assert r.returncode == 1
    assert val(s, "rule_matches", family="v4", layer=DU, rule="new_drop") == 2
    assert val(s, "layer_ok", family="v4", layer=DU) == 0


def test_reordered_layer_fails(tmp_path):
    lines = V4.splitlines()
    i = next(k for k, x in enumerate(lines) if NEWDROP in x)
    j = next(k for k, x in enumerate(lines) if "--limit 100/sec" in x)
    lines[i], lines[j] = lines[j], lines[i]  # the NEW DROP now sits above the NEW limit ACCEPT
    r, s = render(tmp_path, "\n".join(lines) + "\n", V6)
    assert r.returncode == 1
    assert val(s, "rule_matches", family="v4", layer=DU, rule="new_drop") == 1
    assert val(s, "layer_ok", family="v4", layer=DU) == 0


def test_inserted_rule_above_does_not_shift_counters(tmp_path):
    extra = "[777:888] -A DOCKER-USER -p tcp -m tcp --dport 2559 -m comment --comment other -j RETURN"
    lines = V4.splitlines()
    i = next(k for k, x in enumerate(lines) if "RELATED,ESTABLISHED" in x)
    lines.insert(i, extra)
    r, s = render(tmp_path, "\n".join(lines) + "\n", V6)
    assert r.returncode == 0
    _, base = render(tmp_path, V4, V6, state=os.path.join(str(tmp_path), "s2.json"))
    for k, v in base.items():
        if k[0] != "pft_limitwatch_counter_resets_total":
            assert s[k] == v


def test_plain_ufw_allow_without_limit_is_missing(tmp_path):
    t = drop_line(drop_line(V4, "--set --name"), UFW_UPDATE)
    t = t.replace("--dport 2559 -j ufw-user-limit-accept", "--dport 2559 -j ACCEPT")
    r, s = render(tmp_path, t, V6)
    assert r.returncode == 1
    assert val(s, "layer_expected", family="v4", layer="ufw") == 1
    assert val(s, "layer_ok", family="v4", layer="ufw") == 0
    assert val(s, "rule_matches", family="v4", layer="ufw", rule="limit_accept") == 0


def test_ufw_without_2559_not_expected(tmp_path):
    t = "\n".join(x for x in V6.splitlines() if "--dport 2559" not in x) + "\n"
    r, s = render(tmp_path, V4, t)
    assert r.returncode == 0
    assert val(s, "layer_expected", family="v6", layer="ufw") == 0


def test_docker_dnat_without_limits_is_missing(tmp_path):
    t = "\n".join(x for x in V4.splitlines() if "-A DOCKER-USER" not in x) + "\n"
    r, s = render(tmp_path, t, V6)
    assert r.returncode == 1
    assert val(s, "layer_expected", family="v4", layer=DU) == 1
    assert val(s, "layer_ok", family="v4", layer=DU) == 0


@pytest.mark.parametrize(
    "old,new",
    [
        ("--dport 2559 -m state --state NEW -j DROP", "--dport 25590 -m state --state NEW -j DROP"),
        (
            "-p tcp -m tcp --dport 2559 -m state --state NEW -j DROP",
            "-p tcp -m tcp ! --dport 2559 -m state --state NEW -j DROP",
        ),
        ("--state NEW -j DROP", "--state NEW -j ACCEPT"),
        ("--state NEW -j DROP", "--state NEW -m limit --limit 1/sec -j DROP"),
        (
            "-p tcp -m tcp --dport 2559 -m state --state NEW -j DROP",
            "-p udp -m udp --dport 2559 -m state --state NEW -j DROP",
        ),
    ],
    ids=["other-port", "negated-port", "accept-target", "limited-drop", "udp"],
)
def test_wrong_shape_does_not_count(tmp_path, old, new):
    assert V4.count(old) == 1
    r, s = render(tmp_path, V4.replace(old, new), V6)
    assert r.returncode == 1
    assert val(s, "rule_matches", family="v4", layer=DU, rule="new_drop") == 0


@pytest.mark.parametrize(
    "old,new,rule",
    [
        ("--connlimit-saddr -j DROP", "--connlimit-saddr -j ACCEPT", "connlimit_drop"),
        ("--state NEW -m limit --limit 100/sec --limit-burst 50 -j ACCEPT", "--state NEW -j ACCEPT", "new_accept"),
    ],
    ids=["connlimit-accept", "new-accept-unlimited"],
)
def test_wrong_shape_other_rules(tmp_path, old, new, rule):
    assert V4.count(old) == 1
    r, s = render(tmp_path, V4.replace(old, new), V6)
    assert r.returncode == 1
    assert val(s, "rule_matches", family="v4", layer=DU, rule=rule) == 0


def test_lib_negated_state_not_new(tmp_path):
    t = V4.replace("-m state --state NEW -j DROP", "-m state ! --state NEW -j DROP")
    r, s = render(tmp_path, t, V6)
    assert r.returncode == 1 and val(s, "rule_matches", family="v4", layer=DU, rule="new_drop") == 0


# ---------- reset tracking ----------
def test_counter_reset_counted_once_per_decrease(tmp_path):
    st = os.path.join(str(tmp_path), "state.json")
    _, s1 = render(tmp_path, V4, V6, state=st)
    assert val(s1, "counter_resets_total", family="v4", layer=DU, rule="new_accept") == 0
    lower = V4.replace("[39317:2416420]", "[5:300]")
    assert lower != V4
    _, s2 = render(tmp_path, lower, V6, state=st, now=NOW + 300)
    assert val(s2, "counter_resets_total", family="v4", layer=DU, rule="new_accept") == 1
    assert val(s2, "rule_packets_total", family="v4", layer=DU, rule="new_accept") == 5
    assert val(s2, "counter_resets_total", family="v4", layer=DU, rule="established") == 0
    higher = V4.replace("[39317:2416420]", "[9:540]")
    _, s3 = render(tmp_path, higher, V6, state=st, now=NOW + 600)
    assert val(s3, "counter_resets_total", family="v4", layer=DU, rule="new_accept") == 1  # rising again: no reset


def test_reset_survives_absent_then_readded(tmp_path):
    st = os.path.join(str(tmp_path), "state.json")
    render(tmp_path, V4, V6, state=st)
    lower = V4.replace("[39317:2416420]", "[5:300]")
    render(tmp_path, lower, V6, state=st)
    _, s = render(tmp_path, drop_line(V4, "--limit 100/sec"), V6, state=st)
    assert val(s, "counter_resets_total", family="v4", layer=DU, rule="new_accept") == 1
    _, s = render(tmp_path, V4.replace("[39317:2416420]", "[1:60]"), V6, state=st)
    # re-added after being absent: starting from 0 is not a second reset
    assert val(s, "counter_resets_total", family="v4", layer=DU, rule="new_accept") == 1


def test_corrupt_state_starts_fresh(tmp_path):
    st = write(tmp_path, "state.json", "{not json")
    r, s = render(tmp_path, V4, V6, state=st)
    assert r.returncode == 0 and val(s, "counter_resets_total", family="v4", layer=DU, rule="new_drop") == 0
    with open(st, encoding="utf-8") as fh:
        assert "v4/docker_user/new_drop" in json.load(fh)["rules"]


# ---------- unreadable input / usage ----------
def test_unreadable_family(tmp_path):
    r, s = render(tmp_path, V4, None)
    assert r.returncode == 1
    assert val(s, "up", family="v6") == 0 and val(s, "up", family="v4") == 1
    assert not any(("family", "v6") in lab for (n, lab) in s if n != "pft_limitwatch_up")


def test_save_without_counters_is_unreadable(tmp_path):
    t = re.sub(r"^\[\d+:\d+\] ", "", V4, flags=re.MULTILINE)
    r, s = render(tmp_path, t, V6)
    assert r.returncode == 1 and val(s, "up", family="v4") == 0


def test_no_filter_table_is_unreadable(tmp_path):
    r, s = render(tmp_path, V4.replace("*filter", "*nat"), V6)
    assert r.returncode == 1 and val(s, "up", family="v4") == 0


@pytest.mark.parametrize(
    "args",
    [["render", "BAD HOST", "-", "-", "/dev/null", "1"], ["render", "v", "-", "-", "/dev/null", "x"], ["nope"], []],
)
def test_usage_errors_exit_2(args):
    assert lib(*args).returncode == 2


def test_output_over_64k_refused(tmp_path, monkeypatch):
    import importlib.util

    spec = importlib.util.spec_from_file_location("lw", LIB)
    lw = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(lw)
    monkeypatch.setattr(lw, "MAX_BYTES", 500)
    p4, p6 = write(tmp_path, "a", V4), write(tmp_path, "b", V6)
    st = os.path.join(str(tmp_path), "st.json")
    assert lw.main(["render", "validator", p4, p6, st, str(NOW)]) == 2
    assert not os.path.exists(st)


# ---------- shell wrapper ----------
def stubs(tmp, v4=V4, v6=V6, rc4=0, rc6=0, omit=()):
    d = os.path.join(str(tmp), "bin")
    os.makedirs(d, exist_ok=True)
    for name, text, rc in (("iptables-save", v4, rc4), ("ip6tables-save", v6, rc6)):
        if name in omit:
            continue
        data = write(tmp, f"{name}.out", text)
        p = os.path.join(d, name)
        with open(p, "w", encoding="utf-8") as fh:
            fh.write(f'#!/bin/sh\n[ "$*" = "-c -t filter" ] || exit 9\ncat "{data}"\nexit {rc}\n')
        os.chmod(p, 0o755)
    for tool in (
        "python3",
        "timeout",
        "mktemp",
        "awk",
        "cat",
        "sed",
        "head",
        "chmod",
        "mv",
        "rm",
        "stat",
        "date",
        "mkdir",
        "id",
        "dirname",
    ):
        if tool in omit:
            continue
        src = shutil.which(tool)
        if src and not os.path.exists(os.path.join(d, tool)):
            os.symlink(src, os.path.join(d, tool))
    return d


def sh(tmp, *args, path=None, **extra):
    tdir = os.path.join(str(tmp), "textfile")
    os.makedirs(tdir, exist_ok=True)
    env = {
        "PATH": path or stubs(tmp),
        "PFT_LW_CONF": os.path.join(str(tmp), "no-such.env"),
        "PFT_LW_TEST": "1",
        "PFT_LW_LIB": LIB,
        "PFT_LW_NOW": str(NOW),
        "TEXTFILE_DIR": tdir,
        "STATE_DIR": os.path.join(str(tmp), "state"),
        "HOST_LABEL": "validator",
    }
    env.update(extra)
    bash = shutil.which("bash")
    return subprocess.run([bash, SCRIPT, *args], capture_output=True, text=True, env=env, check=False), tdir


def test_sh_collect_textfile(tmp_path):
    r, tdir = sh(tmp_path, "collect", "--textfile")
    assert r.returncode == 0, r.stderr
    f = os.path.join(tdir, "pft_limitwatch_validator.prom")
    assert stat.S_IMODE(os.stat(f).st_mode) == 0o644
    with open(f, encoding="utf-8") as fh:
        body = fh.read()
    assert body == render(tmp_path, V4, V6, state=os.path.join(str(tmp_path), "x.json"))[0].stdout
    assert [x for x in os.listdir(tdir) if x.startswith(".")] == []
    v, _ = sh(tmp_path, "validate", f, "validator")
    assert v.returncode == 0 and v.stdout.strip() == "OK"


def test_sh_collect_stdout_absent_rule_exit_1(tmp_path):
    r, tdir = sh(tmp_path, "collect", path=stubs(tmp_path, v4=drop_line(V4, CONNLIMIT)))
    assert r.returncode == 1
    assert 'rule="connlimit_drop",action="drop"} 0' in r.stdout
    assert os.listdir(tdir) == []


def test_sh_family_command_fails(tmp_path):
    r, tdir = sh(tmp_path, "collect", "--textfile", path=stubs(tmp_path, rc6=1))
    assert r.returncode == 1
    assert "ip6tables-save failed" in r.stderr
    with open(os.path.join(tdir, "pft_limitwatch_validator.prom"), encoding="utf-8") as fh:
        body = fh.read()
    assert 'pft_limitwatch_up{host="validator",family="v6"} 0' in body


@pytest.mark.parametrize("tool", ["iptables-save", "ip6tables-save", "python3", "timeout"])
def test_sh_missing_tool_exit_2(tmp_path, tool):
    prev = write(tmp_path, "prev", "old\n")
    tdir = os.path.join(str(tmp_path), "textfile")
    os.makedirs(tdir, exist_ok=True)
    shutil.copy(prev, os.path.join(tdir, "pft_limitwatch_validator.prom"))
    r, _ = sh(tmp_path, "collect", "--textfile", path=stubs(tmp_path, omit=(tool,)))
    assert r.returncode == 2
    assert f"missing tool: {tool}" in r.stderr
    with open(os.path.join(tdir, "pft_limitwatch_validator.prom"), encoding="utf-8") as fh:
        assert fh.read() == "old\n"  # previous textfile untouched


def test_sh_render_error_keeps_previous_textfile(tmp_path):
    tdir = os.path.join(str(tmp_path), "textfile")
    os.makedirs(tdir, exist_ok=True)
    write(tdir, "pft_limitwatch_validator.prom", "old\n")
    r, _ = sh(tmp_path, "collect", "--textfile", PFT_LW_NOW="not-a-number")
    assert r.returncode == 2 and "render failed" in r.stderr
    with open(os.path.join(tdir, "pft_limitwatch_validator.prom"), encoding="utf-8") as fh:
        assert fh.read() == "old\n"
    assert [x for x in os.listdir(tdir) if x.startswith(".")] == []


def test_sh_status_table(tmp_path):
    r, _ = sh(tmp_path, "status")
    assert r.returncode == 0
    assert "v4  docker_user  expected=1 OK" in r.stdout
    assert "v6  docker_user  expected=0 n/a" in r.stdout
    r, _ = sh(tmp_path, "status", path=stubs(tmp_path, v4=dup_line(V4, NEWDROP)))
    assert r.returncode == 1 and "MISSING/DUPLICATE/ORDER" in r.stdout


@pytest.mark.parametrize("args", [["collect", "--bogus"], ["status", "--textfile"], ["frobnicate"], ["pull", "x"]])
def test_sh_usage_exit_2(tmp_path, args):
    r, _ = sh(tmp_path, *args)
    assert r.returncode == 2


def test_sh_bad_host_label(tmp_path):
    r, _ = sh(tmp_path, "collect", HOST_LABEL="Bad Host")
    assert r.returncode == 2


def test_sh_validate_rejects(tmp_path):
    good, _ = sh(tmp_path, "collect")
    cases = {
        "other host": good.stdout.replace('host="validator"', 'host="sentry"'),
        "foreign metric": good.stdout + 'node_load1{host="validator"} 1\n',
        "no up": "\n".join(x for x in good.stdout.splitlines() if not x.startswith("pft_limitwatch_up")) + "\n",
        "no timestamp": "\n".join(x for x in good.stdout.splitlines() if "last_run" not in x or x.startswith("#"))
        + "\n",
        "too big": good.stdout + ("# HELP pft_limitwatch_x pad\n" * 3000),
    }
    for why, text in cases.items():
        f = write(tmp_path, "cand.prom", text)
        r, _ = sh(tmp_path, "validate", f, "validator")
        assert r.returncode == 1 and r.stdout.startswith("INVALID"), why


def test_sh_pull(tmp_path):
    good, _ = sh(tmp_path, "collect", HOST_LABEL="sentry")
    remote = os.path.join(str(tmp_path), "remote")
    os.makedirs(remote)
    write(remote, "pft_limitwatch_sentry.prom", good.stdout)
    fake_ssh = os.path.join(str(tmp_path), "fakessh")
    with open(fake_ssh, "w", encoding="utf-8") as fh:
        fh.write('#!/bin/sh\nexec "$@"\n')
    os.chmod(fake_ssh, 0o755)
    r, tdir = sh(tmp_path, "pull", PULL_SSH=fake_ssh, REMOTE_DIR=remote)
    assert r.returncode == 0, r.stderr
    with open(os.path.join(tdir, "pft_limitwatch_sentry.prom"), encoding="utf-8") as fh:
        assert fh.read() == good.stdout
    # an invalid copy (wrong host label) leaves the previous pulled file byte-identical
    write(remote, "pft_limitwatch_sentry.prom", good.stdout.replace('host="sentry"', 'host="validator"'))
    r, _ = sh(tmp_path, "pull", PULL_SSH=fake_ssh, REMOTE_DIR=remote)
    assert r.returncode == 1 and "validation failed" in r.stderr
    with open(os.path.join(tdir, "pft_limitwatch_sentry.prom"), encoding="utf-8") as fh:
        assert fh.read() == good.stdout
    assert [x for x in os.listdir(tdir) if x.startswith(".")] == []
    r, _ = sh(tmp_path, "pull", PULL_SSH=fake_ssh, REMOTE_DIR=remote, PEER_LABEL="validator")
    assert r.returncode == 2 and "own textfile" in r.stderr
