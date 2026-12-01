"""Tests for install.sh: files installed with modes, first run must succeed with up 1 before the timer is enabled,
rulecheck lines added once and only after the first textfile, idempotent re-run, uninstall. systemctl and
journalctl are stubs; every path is under a temporary PFT_MT_DESTDIR. Scratch goes under TEST_TMPDIR (default
~/.cache): /tmp is noexec on a host hardened by ../mounts, and the stubs must run."""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

SYSTEMCTL = r"""#!/bin/bash
# stub: records calls; `start pft-memtrend.service` writes the textfile given by $STUB_UP (1 = ok, 0 = failed run)
echo "systemctl $*" >> "$STUB/calls"
case "$1" in
  daemon-reload|enable|disable) ;;
  start) if [ "${STUB_UP:-1}" = 1 ]; then
           printf '%s\n' "pft_memtrend_up 1" 'pft_memtrend_state{container="postfiatd",state="ok"} 1' \
             'pft_memtrend_hours_to_limit{container="postfiatd"} 73.2' > "$DEST/var/lib/pft-exporter/textfile/pft_memtrend.prom"
           echo success > "$STUB/result"
         else
           echo "pft_memtrend_up 0" > "$DEST/var/lib/pft-exporter/textfile/pft_memtrend.prom"; echo exit-code > "$STUB/result"
         fi ;;
  show) cat "$STUB/result" ;;
  *) echo "unexpected systemctl $*" >&2; exit 9 ;;
esac
"""


@pytest.fixture()
def scratch():
    base = os.environ.get("TEST_TMPDIR") or os.path.expanduser("~/.cache")
    os.makedirs(base, exist_ok=True)
    d = tempfile.mkdtemp(prefix="pft-memtrend-test.", dir=base)
    yield Path(d)
    shutil.rmtree(d, ignore_errors=True)


@pytest.fixture()
def env(scratch):
    tmp_path = scratch
    dest, stub, src = tmp_path / "dest", tmp_path / "stub", tmp_path / "src"
    for d in (dest / "etc", dest / "var/lib/pft-exporter/textfile", stub):
        d.mkdir(parents=True)
    shutil.copytree(ROOT, src, ignore=shutil.ignore_patterns("__pycache__", ".ruff_cache", "tests", "logs"))
    (stub / "systemctl").write_text(SYSTEMCTL)
    (stub / "journalctl").write_text("#!/bin/bash\necho journal-stub\n")
    for f in ("systemctl", "journalctl"):
        (stub / f).chmod(0o755)
    (dest / "etc/pft-rulecheck.conf").write_text("# rulecheck\n")
    e = dict(
        os.environ,
        PFT_MT_TEST="1",
        PFT_MT_DESTDIR=str(dest),
        PFT_MT_SYSTEMCTL=str(stub / "systemctl"),
        PFT_MT_JOURNALCTL=str(stub / "journalctl"),
        STUB=str(stub),
        DEST=str(dest),
    )
    return {"dest": dest, "stub": stub, "src": src, "env": e}


def inst(env, *args, **extra):
    return subprocess.run(
        ["bash", str(env["src"] / "install.sh"), *args],
        check=False,
        capture_output=True,
        text=True,
        env={**env["env"], **extra},
        stdin=subprocess.DEVNULL,
        timeout=60,
    )


def calls(env):
    p = env["stub"] / "calls"
    out = p.read_text().splitlines() if p.exists() else []
    p.unlink(missing_ok=True)
    return out


def test_install_files_first_run_then_timer_and_rulecheck(env):
    r = inst(env)
    assert r.returncode == 0, r.stderr
    d = env["dest"]
    for rel, mode in (
        ("usr/local/bin/pft-memtrend", 0o755),
        ("etc/systemd/system/pft-memtrend.service", 0o644),
        ("etc/systemd/system/pft-memtrend.timer", 0o644),
    ):
        p = d / rel
        assert p.is_file() and (p.stat().st_mode & 0o777) == mode, rel
    assert (d / "usr/local/bin/pft-memtrend").read_bytes() == (env["src"] / "pft-memtrend.py").read_bytes()
    c = calls(env)
    assert c.index("systemctl start pft-memtrend.service") < c.index("systemctl enable --now pft-memtrend.timer")
    rc = (d / "etc/pft-rulecheck.conf").read_text().splitlines()
    assert rc.count("require pft_memtrend.prom") == 1
    assert sum(ln.startswith("textfile pft_memtrend.prom ") for ln in rc) == 1
    assert 'pft_memtrend_state{container="postfiatd",state="ok"} 1' in r.stdout


def test_rerun_is_idempotent(env):
    assert inst(env).returncode == 0
    conf = (env["dest"] / "etc/pft-rulecheck.conf").read_text()
    r = inst(env)
    assert r.returncode == 0
    assert r.stdout.count("unchanged ") == 3 and "installed " not in r.stdout
    assert (env["dest"] / "etc/pft-rulecheck.conf").read_text() == conf


def test_failed_first_run_does_not_enable_timer_or_rulecheck(env):
    r = inst(env, STUB_UP="0")
    assert r.returncode == 1 and "first run failed" in r.stdout
    assert "systemctl enable --now pft-memtrend.timer" not in calls(env)
    assert "memtrend" not in (env["dest"] / "etc/pft-rulecheck.conf").read_text()


def test_uninstall_removes_everything_it_added(env):
    assert inst(env).returncode == 0
    calls(env)
    r = inst(env, "--uninstall")
    assert r.returncode == 0, r.stderr
    d = env["dest"]
    for rel in (
        "usr/local/bin/pft-memtrend",
        "etc/systemd/system/pft-memtrend.service",
        "etc/systemd/system/pft-memtrend.timer",
        "var/lib/pft-exporter/textfile/pft_memtrend.prom",
    ):
        assert not (d / rel).exists(), rel
    assert (d / "etc/pft-rulecheck.conf").read_text() == "# rulecheck\n"
    assert "systemctl disable --now pft-memtrend.timer" in calls(env)


def test_unknown_argument_and_missing_textfile_dir(env):
    r = inst(env, "--purge")
    assert r.returncode == 3 and "unknown argument" in r.stderr
    shutil.rmtree(env["dest"] / "var/lib/pft-exporter/textfile")
    r = inst(env)
    assert r.returncode == 3 and "install ../exporter first" in r.stderr
