#!/usr/bin/env bash
# Offline test suite: shellcheck + ruff + pytest (no Docker, no node needed).
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
shellcheck pft-rpcauthz.sh tests/run-tests.sh negative-control.sh fix-sentry-network.sh drill/check-run.sh drill/fix-run.sh
echo "shellcheck: OK"
if command -v ruff >/dev/null; then ruff check pft_rpcauthz.py tests/test_rpcauthz.py && ruff format --check pft_rpcauthz.py tests/test_rpcauthz.py; fi
"$PY" -m pytest -q -p no:cacheprovider tests/
