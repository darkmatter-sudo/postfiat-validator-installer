"""ntfyaudit/install.sh in a sandbox root (NTFYAUDIT_PREFIX): redactor installed 0755, context written 0644 without
secrets, existing context kept, self-test, bad context refused, uninstall refused while pft-push uses the redactor."""

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
INSTALL = HERE.parent / "install.sh"
REPO = HERE.parent.parent
CTX_IN = {"hostnames": ["box-a", "box-a.example.net"], "usernames": ["alice"], "secrets": ["topic-xyz", "tk_dummy"]}


def run(root, *args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("NTFYAUDIT_")}
    env["NTFYAUDIT_PREFIX"] = str(root)
    return subprocess.run(["bash", str(INSTALL), *args], env=env, capture_output=True, text=True, check=False)


@pytest.fixture
def root(tmp_path):
    return tmp_path / "root"


@pytest.fixture
def ctx_file(tmp_path):
    f = tmp_path / "merged.json"
    f.write_text(json.dumps(CTX_IN))
    return f


def paths(root):
    return root / "usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py", root / "etc/pft-ntfyaudit/context.json"


def test_patterns_only_install(root):
    p = run(root)
    redact, ctx = paths(root)
    assert p.returncode == 0, p.stderr
    assert redact.read_bytes() == (HERE.parent / "redact_ntfyaudit.py").read_bytes()
    assert oct(redact.stat().st_mode & 0o777) == "0o755"
    assert not ctx.exists()
    assert "pattern classes only" in p.stdout
    assert "TEST-NET address redacted -> ok" in p.stdout


def test_context_drops_secrets_and_self_tests(root, ctx_file):
    p = run(root, "--context", str(ctx_file))
    _, ctx = paths(root)
    assert p.returncode == 0, p.stderr
    data = json.loads(ctx.read_text())
    assert data == {"hostnames": CTX_IN["hostnames"], "usernames": ["alice"], "secrets": []}
    assert oct(ctx.stat().st_mode & 0o777) == "0o644"
    assert "secrets=0 (dropped 2)" in p.stdout
    assert "context host name redacted" in p.stdout
    for v in ("box-a", "topic-xyz", "tk_dummy"):  # nothing from the context is echoed
        assert v not in p.stdout.replace(str(root), "") and v not in p.stderr


def test_rerun_keeps_context(root, ctx_file):
    assert run(root, "--context", str(ctx_file)).returncode == 0
    _, ctx = paths(root)
    before = ctx.read_bytes()
    p = run(root)
    assert p.returncode == 0, p.stderr
    assert ctx.read_bytes() == before


@pytest.mark.parametrize(
    "body",
    ['{"hostnames": []}', '{"usernames": ["alice"]}', "not json", '{"hostnames": "box-a"}'],
)
def test_bad_context_refused(root, tmp_path, body):
    f = tmp_path / "bad.json"
    f.write_text(body)
    p = run(root, "--context", str(f))
    assert p.returncode == 3
    assert not paths(root)[1].exists()


def test_installed_context_with_secrets_refused(root, ctx_file):
    assert run(root, "--context", str(ctx_file)).returncode == 0
    _, ctx = paths(root)
    ctx.write_text(json.dumps(CTX_IN))
    ctx.chmod(0o644)
    p = run(root)
    assert p.returncode == 3
    assert "holds secrets" in p.stderr


def test_uninstall_refused_while_pft_push_uses_it(root, ctx_file):
    assert run(root, "--context", str(ctx_file)).returncode == 0
    push = root / "usr/local/bin/pft-push"
    push.parent.mkdir(parents=True)
    shutil.copy(REPO / "quiet-alerts" / "pft-push.sh", push)
    p = run(root, "--uninstall")
    assert p.returncode == 3
    assert all(x.exists() for x in paths(root))
    push.unlink()
    p = run(root, "--uninstall")
    assert p.returncode == 0, p.stderr
    assert not any(x.exists() for x in paths(root))
    assert not (root / "usr/local/lib/pft-ntfyaudit").exists()


def test_unknown_argument(root):
    assert run(root, "--bogus").returncode == 3


@pytest.mark.parametrize("ctx", [True, False])
def test_redactor_that_cannot_run_stops_install(root, ctx_file, tmp_path, ctx):
    """install.sh run from a copy whose redactor always exits 2: exit 3, and no self-test line claims success."""
    src = tmp_path / "src"
    src.mkdir()
    shutil.copy(INSTALL, src / "install.sh")
    (src / "redact_ntfyaudit.py").write_text("#!/bin/sh\nexit 2\n")
    env = {k: v for k, v in os.environ.items() if not k.startswith("NTFYAUDIT_")}
    env["NTFYAUDIT_PREFIX"] = str(root)
    args = ["--context", str(ctx_file)] if ctx else []
    p = subprocess.run(["bash", str(src / "install.sh"), *args], env=env, capture_output=True, text=True, check=False)
    assert p.returncode == 3
    assert "failed to run" in p.stderr
    assert "self-test:" not in p.stdout
