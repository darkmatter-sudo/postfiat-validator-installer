"""pytest entry for CI: runs the shell suite (tests/run-tests.sh) offline and requires fails=0.

promtool runs in ci/run-local.sh's `rules` job (every alerts/*.tests.yml), so it is skipped here.
"""

import os
import pathlib
import shutil
import subprocess

import pytest

HERE = pathlib.Path(__file__).resolve().parent


@pytest.mark.skipif(shutil.which("jq") is None, reason="jq is required by pft-sockwatch")
def test_shell_suite():
    env = dict(os.environ, SKIP_PROMTOOL="1")
    proc = subprocess.run(
        ["bash", str(HERE / "run-tests.sh")],
        env=env,
        capture_output=True,
        text=True,
        timeout=600,
        check=False,
    )
    print(proc.stdout[-4000:])
    assert proc.returncode == 0, proc.stdout[-4000:] + proc.stderr[-2000:]
    assert "RESULT: fails=0 " in proc.stdout
