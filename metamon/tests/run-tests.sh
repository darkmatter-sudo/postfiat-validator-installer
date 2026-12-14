#!/usr/bin/env bash
# Offline test suite for metamon: shellcheck + ruff + pytest (CLI vs a stub Prometheus API) + promtool check/test of
# ../alerts/metamon.rules.yml + promtool check config of ../alerts/prometheus.yml + the 25 red-control mutants.
# Only throwaway --network none containers run; no live Prometheus/Alertmanager is touched.
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0}
prom() { ${DOCKER:-docker} run --rm --network none "$@"; }
shellcheck pft-metamon.sh install.sh tests/run-tests.sh drill/drill.sh
echo "shellcheck: OK"
ruff check . && ruff format --check .
TMPDIR="${TMPDIR:-$HOME/.cache}" "$PY" -m pytest -q -p no:cacheprovider tests/
prom -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules metamon.rules.yml
prom -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules metamon.tests.yml
prom -v "$PWD/../alerts:/etc/pft-alerts:ro" -v "$PWD/../slo:/etc/pft-slo:ro" --entrypoint promtool "$PROM_IMAGE" \
  check config /etc/pft-alerts/prometheus.yml
PROM_IMAGE="$PROM_IMAGE" "$PY" -I tests/mutate.py
echo "metamon tests: OK"
