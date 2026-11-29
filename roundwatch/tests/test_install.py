"""Tests for install.sh: idempotent install (a re-run changes nothing and does not restart), one restart after a
changed file, pft-rulecheck lines added once and only after the first textfile, pull install, uninstall/purge.
systemctl, docker and journalctl are stubs; every path is under a temporary PFT_RW_DESTDIR."""

import os
import shutil
import subprocess

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

SYSTEMCTL = r"""#!/bin/bash
# stub: records calls; units "active" while a file exists in $STUB/active; enabling a collector writes its textfile
echo "systemctl $*" >> "$STUB/calls"
A="$STUB/active"; mkdir -p "$A"
tf() { printf '%s\n' "pft_roundwatch_up{container=\"$1\"} 1" "pft_roundwatch_write_timestamp_seconds{container=\"$1\"} 1764400000.5" \
  "pft_roundwatch_last_ledger_index{container=\"$1\"} 8470000" "pft_roundwatch_interval_seconds_count{container=\"$1\"} 3" \
  "pft_roundwatch_reconnects_total{container=\"$1\"} 0" > "$DEST/var/lib/pft-exporter/textfile/pft_roundwatch_$1.prom"; }
case "$1" in
  daemon-reload) ;;
  enable) [ "$2" = --now ] && touch "$A/$3"
          case "$3" in pft-roundwatch@*.service) n="${3#pft-roundwatch@}"; tf "${n%.service}" ;; esac ;;
  disable) rm -f "$A/$3" ;;
  start) case "$2" in pft-roundwatch-pull@*.service) n="${2#pft-roundwatch-pull@}"; tf "${n%.service}" ;; esac ;;
  restart) ;;
  is-active) [ -e "$A/$3" ] ;;
  is-failed) exit 1 ;;
  list-units) for f in "$A"/*; do [ -e "$f" ] && echo "${f##*/} loaded active running stub"; done; exit 0 ;;
  *) echo "unexpected systemctl $*" >&2; exit 9 ;;
esac
"""


@pytest.fixture()
def env(tmp_path):
    dest = tmp_path / "dest"
    stub = tmp_path / "stub"
    src = tmp_path / "src"
    for d in (dest / "etc", dest / "var/lib/pft-exporter/textfile", stub):
        d.mkdir(parents=True)
    shutil.copytree(ROOT, src, ignore=shutil.ignore_patterns("__pycache__", ".ruff_cache", "tests", "logs"))
    (stub / "systemctl").write_text(SYSTEMCTL)
    (stub / "docker").write_text('#!/bin/bash\necho "docker $*" >> "$STUB/calls"; echo true\n')
    (stub / "journalctl").write_text("#!/bin/bash\necho journal-stub\n")
    for f in ("systemctl", "docker", "journalctl"):
        (stub / f).chmod(0o755)
    (dest / "etc/pft-rulecheck.conf").write_text("# rulecheck\n")
    e = dict(
        os.environ,
        PFT_RW_TEST="1",
        PFT_RW_DESTDIR=str(dest),
        PFT_RW_SYSTEMCTL=str(stub / "systemctl"),
        PFT_RW_DOCKER=str(stub / "docker"),
        PFT_RW_JOURNALCTL=str(stub / "journalctl"),
        PFT_RW_WAIT_S="0",
        STUB=str(stub),
        DEST=str(dest),
    )
    return {"dest": dest, "stub": stub, "src": src, "env": e}


def inst(env, *args):
    return subprocess.run(
        ["bash", str(env["src"] / "install.sh"), *args],
        check=False,
        capture_output=True,
        text=True,
        env=env["env"],
        stdin=subprocess.DEVNULL,
        timeout=60,
    )


def calls(env):
    p = env["stub"] / "calls"
    out = p.read_text().splitlines() if p.exists() else []
    p.unlink(missing_ok=True)
    return out


def rc_lines(env):
    return [x for x in (env["dest"] / "etc/pft-rulecheck.conf").read_text().splitlines() if "roundwatch" in x]


def test_install_is_idempotent_and_restarts_only_after_a_change(env):
    d = env["dest"]
    r = inst(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert r.stdout.count("installed ") == 4  # wrapper, 2 helpers, collector unit
    assert "created " in r.stdout and (d / "etc/pft-roundwatch.env").exists()
    assert (d / "usr/local/bin/pft-roundwatch").stat().st_mode & 0o777 == 0o755
    assert (d / "usr/local/lib/pft-roundwatch/roundwatch.py").stat().st_mode & 0o777 == 0o644
    assert (d / "var/lib/pft-roundwatch").stat().st_mode & 0o777 == 0o750
    c = calls(env)
    assert "systemctl enable --now pft-roundwatch@postfiatd.service" in c
    assert not any(x.startswith("systemctl restart") for x in c)
    assert rc_lines(env) == [
        "textfile pft_roundwatch_*.prom   2m   pft_roundwatch_write_timestamp_seconds",
        "require pft_roundwatch_postfiatd.prom",
    ]
    # second run: nothing changes, the running collector is left alone, no duplicate rulecheck lines
    before = {p: p.stat().st_mtime_ns for p in d.rglob("*") if p.is_file() and "textfile" not in str(p)}
    r = inst(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "installed " not in r.stdout and r.stdout.count("unchanged ") == 4
    assert "already running, files unchanged" in r.stdout
    assert not any(x.startswith("systemctl restart") for x in calls(env))
    assert {p: p.stat().st_mtime_ns for p in before} == before
    assert len(rc_lines(env)) == 2
    # a changed helper: installed again and the collector restarted exactly once
    with open(env["src"] / "roundwatch.py", "a") as fh:
        fh.write("# changed\n")
    r = inst(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert r.stdout.count("installed ") == 1 and "restarted pft-roundwatch@postfiatd.service" in r.stdout
    assert [x for x in calls(env) if x.startswith("systemctl restart")] == [
        "systemctl restart pft-roundwatch@postfiatd.service"
    ]


def test_conf_is_never_overwritten(env):
    conf = env["dest"] / "etc/pft-roundwatch.env"
    conf.write_text("URL=wss://127.0.0.1:6005/\n# operator edit\n")
    conf.chmod(0o644)
    r = inst(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "operator edit" in conf.read_text() and "created " not in r.stdout


def test_rulecheck_lines_only_after_a_subscribed_textfile(env):
    # the stub writes up 0 / ledger 0: install must fail and must not add the require line (PFTTextfileStale lesson)
    s = env["stub"] / "systemctl"
    s.write_text(s.read_text().replace('} 1" "pft_roundwatch_write', '} 0" "pft_roundwatch_write'))
    r = inst(env)
    assert r.returncode == 1 and "no subscribed textfile" in r.stdout
    assert rc_lines(env) == []


def test_container_not_running_refused(env):
    (env["stub"] / "docker").write_text("#!/bin/bash\necho false\n")
    r = inst(env)
    assert r.returncode == 3 and "not running" in r.stderr
    assert not (env["dest"] / "usr/local/bin/pft-roundwatch").exists()


def test_pull_install_needs_pull_ssh_then_enables_timer(env):
    r = inst(env, "--pull", "postfiatd-sentry")
    assert r.returncode == 3 and "no PULL_SSH=" in r.stderr
    conf = env["dest"] / "etc/pft-roundwatch.env"
    conf.write_text(conf.read_text() + "PULL_SSH=true\n")
    calls(env)
    r = inst(env, "--pull", "postfiatd-sentry")
    assert r.returncode == 0, r.stdout + r.stderr
    c = calls(env)
    assert c.index("systemctl start pft-roundwatch-pull@postfiatd-sentry.service") < c.index(
        "systemctl enable --now pft-roundwatch-pull@postfiatd-sentry.timer"
    )
    assert "require pft_roundwatch_postfiatd-sentry.prom" in rc_lines(env)
    assert (env["dest"] / "etc/systemd/system/pft-roundwatch-pull@.timer").exists()


def test_uninstall_keeps_shared_files_while_used_and_purge_removes_state(env):
    d = env["dest"]
    assert inst(env).returncode == 0
    assert inst(env, "--container", "postfiatd-sentry").returncode == 0
    (d / "var/lib/pft-roundwatch/postfiatd").mkdir(exist_ok=True)
    (d / "var/lib/pft-roundwatch/postfiatd/state.json").write_text("{}")
    r = inst(env, "--uninstall")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not (d / "var/lib/pft-exporter/textfile/pft_roundwatch_postfiatd.prom").exists()
    assert (d / "var/lib/pft-roundwatch/postfiatd/state.json").exists()  # kept without --purge
    assert (d / "usr/local/bin/pft-roundwatch").exists()  # postfiatd-sentry still uses it
    assert "require pft_roundwatch_postfiatd.prom" not in rc_lines(env)
    r = inst(env, "--uninstall", "--container", "postfiatd-sentry", "--purge")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "no instance left" in r.stdout
    for p in (
        "usr/local/bin/pft-roundwatch",
        "usr/local/lib/pft-roundwatch",
        "etc/systemd/system/pft-roundwatch@.service",
    ):
        assert not (d / p).exists(), p
    assert (d / "etc/pft-roundwatch.env").exists()
    assert rc_lines(env) == []
    # uninstall again: still exit 0 (idempotent)
    assert inst(env, "--uninstall", "--container", "postfiatd-sentry").returncode == 0


def test_bad_arguments(env):
    assert inst(env, "--container", "a b").returncode == 3
    assert inst(env, "--bogus").returncode == 3
