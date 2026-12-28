#!/usr/bin/env bash
# Offline test suite for netwatch/: shellcheck + ruff + pytest (fixture folders, no root) + promtool on the alert
# rules (Docker): check rules, test rules, the generated tests file is current, and the collector's textfile from
# both live-capture fixtures passes promtool check metrics. Run from anywhere: bash netwatch/tests/run-tests.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
# the fixture runs below must not read this host's /etc/pft-netwatch.env (root-only once installed)
export PFT_NETWATCH_CONF=/dev/null
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06}
shellcheck tests/run-tests.sh pft-netwatch.sh install.sh fresh-clone.sh drill/overflow-drill.sh
echo "shellcheck: OK"
if command -v ruff >/dev/null; then ruff check . && ruff format --check .; fi
TMPDIR="${TMPDIR:-$HOME/.cache}" PYTHONDONTWRITEBYTECODE=1 "$PY" -m pytest -q -p no:cacheprovider tests/
"$PY" tests/gen_promtool_tests.py | diff -u ../alerts/netwatch.tests.yml - && echo "netwatch.tests.yml: current"
if [ "${SKIP_PROMTOOL:-0}" != 1 ]; then
  prom() { ${DOCKER:-docker} run --rm -i --network none -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" "$@"; }
  prom check rules netwatch.rules.yml
  prom test rules netwatch.tests.yml
  for h in validator:postfiatd sentry:postfiatd-sentry; do
    tf="$(mktemp "${TMPDIR:-$HOME/.cache}/netwatch-tf.XXXXXX")"
    "$PY" netwatch.py collect --fixture "tests/fixtures/${h%%:*}" --host "${h%%:*}" --containers "${h#*:}" \
      --now 1798003600 --textfile "$tf" >/dev/null
    prom check metrics < "$tf"
    rm -f "$tf"
    echo "promtool check metrics (${h%%:*}): OK"
  done
fi
echo "netwatch tests: OK"
