#!/usr/bin/env bash
# Offline test suite for fswatch/: shellcheck + ruff + pytest (fixture folders, no root) + promtool on the alert
# rules (Docker): check rules, test rules, the generated tests file is current, and the collector's fixture textfile
# passes promtool check metrics. Run from anywhere: bash fswatch/tests/run-tests.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
# the fixture runs below must not read this host's /etc/pft-fswatch.env (root-only 0600 once installed)
export PFT_FSWATCH_CONF=/dev/null
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06}
shellcheck tests/run-tests.sh
echo "shellcheck: OK"
if command -v ruff >/dev/null; then ruff check . && ruff format --check .; fi
TMPDIR="${TMPDIR:-$HOME/.cache}" PYTHONDONTWRITEBYTECODE=1 "$PY" -m pytest -q -p no:cacheprovider tests/
"$PY" tests/gen_promtool_tests.py | diff -u ../alerts/fswatch.tests.yml - && echo "fswatch.tests.yml: current"
if [ "${SKIP_PROMTOOL:-0}" != 1 ]; then
  prom() { ${DOCKER:-docker} run --rm -i --network none -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" "$@"; }
  prom check rules fswatch.rules.yml
  prom test rules fswatch.tests.yml
  "$PY" fswatch.py check --fixture tests/fixtures/base --now 1798003600 --format json >/dev/null
  tf="$(mktemp "${TMPDIR:-$HOME/.cache}/fswatch-tf.XXXXXX")"
  "$PY" fswatch.py check --fixture tests/fixtures/base --now 1798003600 --textfile "$tf" >/dev/null
  prom check metrics < "$tf"
  rm -f "$tf"
  echo "promtool check metrics: OK"
fi
echo "fswatch tests: OK"
