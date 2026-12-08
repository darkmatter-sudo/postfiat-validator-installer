#!/usr/bin/env bash
# Offline test suite: shellcheck + ruff + pytest (fake docker, no daemon) + promtool on the alert rule (Docker).
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0}
shellcheck pft-rollbackgc.sh install.sh tests/run-tests.sh
echo "shellcheck: OK"
if command -v ruff >/dev/null; then ruff check . && ruff format --check .; fi
TMPDIR="${TMPDIR:-$HOME/.cache}" "$PY" -m pytest -q -p no:cacheprovider tests/
if [ "${SKIP_PROMTOOL:-0}" != 1 ]; then
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules rollbackgc.rules.yml
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules rollbackgc.tests.yml
fi
echo "rollbackgc tests: OK"
