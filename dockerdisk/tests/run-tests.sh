#!/usr/bin/env bash
# Offline test suite: shellcheck + ruff + pytest (fake Docker API on a unix socket, real-capture fixtures of both
# hosts) + promtool check/test on the alert rules (Docker), + the PFTAlertFlapping digest-list sync test.
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0}
shellcheck pft-dockerdisk.sh install.sh tests/run-tests.sh tests/capture-fixture.sh
echo "shellcheck: OK"
if command -v ruff >/dev/null; then ruff check . && ruff format --check pft_dockerdisk.py tests/test_dockerdisk.py; fi
TMPDIR="${TMPDIR:-$HOME/.cache}" "$PY" -m pytest -q -p no:cacheprovider tests/ ../alertstats/tests/test_digest_list.py
if [ "${SKIP_PROMTOOL:-0}" != 1 ]; then
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules dockerdisk.rules.yml
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules dockerdisk.tests.yml
fi
echo "dockerdisk tests: OK"
