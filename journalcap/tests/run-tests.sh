#!/usr/bin/env bash
# Offline test suite for journalcap: shellcheck + ruff + pytest (grading rules, red controls, parsers, collectors
# against stub journalctl) + wrapper exit codes. No root, no network, no journald changes.
# Usage: bash journalcap/tests/run-tests.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
shellcheck pft-journalcap.sh tests/run-tests.sh
echo "shellcheck: OK"
ruff check . && ruff format --check .
TMPDIR="${TMPDIR:-$HOME/.cache}" "$PY" -m pytest -q -p no:cacheprovider tests/
# wrapper: grade passes the exit code through, usage errors are 2
set +e
bash pft-journalcap.sh grade tests/fixtures/after-synthetic.json >/dev/null; a=$?
bash pft-journalcap.sh grade tests/fixtures/before-validator.json >/dev/null; b=$?
bash pft-journalcap.sh bogus 2>/dev/null; c=$?
set -e
[ "$a$b$c" = 012 ] || { echo "FAIL - wrapper exit codes $a$b$c, want 012"; exit 1; }
echo "wrapper exit codes: OK (pass 0, fail 1, usage 2)"
echo "journalcap tests: OK"
