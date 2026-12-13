"""Offline tests for quiet-alerts/lint_raw_ntfy.py: fixture repos (positive + negative controls) and red/green on git.

Run: python3 -B -m pytest -q quiet-alerts/tests/test_lint_raw_ntfy.py
"""

import io
import subprocess
import sys
import tarfile
from pathlib import Path

import pytest

LINT = Path(__file__).resolve().parent.parent / "lint_raw_ntfy.py"
ROOT = LINT.parent.parent
# the last commit before the senders were migrated (inventory 8078163 + helper e6a5f89)
PRE_MIGRATION = "e6a5f89ccb45f27160260eb364fc655d7520f993"
RED_FILES = {
    "alertpath/pft-alertpath.sh",
    "authwatch/pft-authwatch.sh",
    "digest/pft_digest.py",
    "integrity/pft-integrity.sh",
    "maint/pft-maint.sh",
    "monitor/install-monitor.sh",
    "monitor/postfiat-monitor.sh",
    "upstreamwatch/pft-upstreamwatch.sh",
    "valwatch/pft-valwatch.sh",
    "vlwatch/pft-vlwatch.sh",
    "watchdog/pft-watchdog.sh",
}


def lint(root):
    p = subprocess.run(
        [sys.executable, "-I", "-B", str(LINT), str(root)],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )
    raw = [
        ln.split()[1].split(":")[0]  # "RAW file:line: text" -> file
        for ln in p.stdout.splitlines()
        if ln.startswith("RAW ")
    ]
    return p.returncode, raw, p.stdout


@pytest.fixture
def repo(tmp_path):
    (tmp_path / "quiet-alerts").mkdir()

    def put(rel, text):
        f = tmp_path / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)

    put.root = tmp_path
    return put


def test_empty_repo_is_green(repo):
    rc, raw, out = lint(repo.root)
    assert rc == 0 and raw == [] and "RESULT: 0 raw send(s) in 0 file(s)" in out


@pytest.mark.parametrize(
    "text",
    [
        'curl -fsS -d "$m" "$NTFY_SERVER/$NTFY_TOPIC"\n',
        'x=1; curl -s -H "Title: t" \\\n  --data-binary "$b" "${NTFY_SERVER%/}/$NTFY_TOPIC"\n',
        'curl -s -o /dev/null -K <(\n  printf \'url = "%s/%s"\' "$NTFY_SERVER" "$NTFY_TOPIC"\n) -d x\n',
        'curl -d hi "https://ntfy.sh/$TOPIC"\n',
    ],
    ids=["one-line", "continued", "curl-config-fd", "literal-url"],
)
def test_shell_raw_sends_are_red(repo, text):
    repo("addon/pft-x.sh", "#!/bin/bash\n" + text)
    rc, raw, _ = lint(repo.root)
    assert rc == 1 and raw == ["addon/pft-x.sh"]


@pytest.mark.parametrize(
    "text",
    [
        'curl -fsS "$PROM_URL/api/v1/query"\nNTFY_TOPIC=x\n',
        '# curl -d x "$NTFY_SERVER/$NTFY_TOPIC"\n',
        'echo hi # curl "$NTFY_SERVER/$NTFY_TOPIC"\n',
        'pft-push page --key k "T" "M"  # pages via NTFY_TOPIC in pft-push\n',
    ],
    ids=["prom-curl", "comment-line", "trailing-comment", "helper-call"],
)
def test_shell_non_sends_are_green(repo, text):
    repo("addon/pft-x.sh", "#!/bin/bash\n" + text)
    assert lint(repo.root)[:2] == (0, [])


def test_python_ntfy_urlopen_is_red_prometheus_urlopen_is_green(repo):
    send = (
        "import urllib.request\n"
        "def send(conf, body):\n"
        "    url = f\"{conf['NTFY_SERVER']}/{conf['NTFY_TOPIC']}\"\n"
        "    req = urllib.request.Request(url, data=body)\n"
        "    urllib.request.urlopen(req)\n"
    )
    query = (
        '"""docs: NTFY_SERVER is read by pft-push."""\n'
        + "\n" * 8
        + "urllib.request.urlopen(prom_url)\n"
    )
    repo("a/sender.py", send)
    repo("b/query.py", query)
    rc, raw, _ = lint(repo.root)
    assert rc == 1 and raw == ["a/sender.py"]


@pytest.mark.parametrize(
    "rel",
    [
        "quiet-alerts/pft-push.sh",
        "alerts/ntfy_bridge.py",
        "x/tests/run.sh",
        "x/drill/live-run.sh",
        "x/logs/old.sh",
        "x/drill.sh",
        "x/test-x.sh",
        "x/live-proof.sh",
    ],
)
def test_allowed_and_non_host_files_are_skipped(repo, rel):
    body = 'curl -d x "$NTFY_SERVER/$NTFY_TOPIC"\n'
    if rel.endswith(".py"):
        body = "url = conf['NTFY_SERVER']\nurlopen(url)\n"
    repo(rel, body)
    assert lint(repo.root)[:2] == (0, [])


def test_usage_errors_exit_2(tmp_path):
    p = subprocess.run(
        [sys.executable, "-I", str(LINT), str(tmp_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert p.returncode == 2 and "not the repo root" in p.stderr
    p = subprocess.run(
        [sys.executable, "-I", str(LINT), "a", "b"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert p.returncode == 2


def test_this_repo_is_green():
    rc, raw, out = lint(ROOT)
    assert rc == 0 and raw == [], out


def test_pre_migration_commit_is_red_with_every_sender(tmp_path):
    try:
        blob = subprocess.run(
            ["git", "-C", str(ROOT), "archive", PRE_MIGRATION],
            capture_output=True,
            check=True,
            timeout=120,
        ).stdout
    except (OSError, subprocess.CalledProcessError) as e:
        pytest.skip(f"git archive {PRE_MIGRATION[:7]} unavailable: {e}")
    with tarfile.open(fileobj=io.BytesIO(blob)) as tf:
        tf.extractall(tmp_path, filter="data")
    rc, raw, out = lint(tmp_path)
    assert rc == 1 and set(raw) == RED_FILES and len(raw) == 11, out
