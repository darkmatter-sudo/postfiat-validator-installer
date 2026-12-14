#!/usr/bin/env bash
# Offline test suite for limitwatch: shellcheck + ruff + pytest (library + shell wrapper on the redacted captures of
# both hosts, stub iptables-save/ip6tables-save) + promtool check/test of ../alerts/limitwatch.rules.yml (tests file
# regenerated and compared first) + the 40 red-control mutants. Only throwaway --network none containers run; no
# live firewall, Prometheus or Alertmanager is read or touched.
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0}
SCRATCH="${LW_SCRATCH:-$HOME/.cache}"
mkdir -p "$SCRATCH"
prom() { ${DOCKER:-docker} run --rm --network none "$@"; }
shellcheck pft-limitwatch.sh install.sh tests/run-tests.sh
echo "shellcheck: OK"
ruff check . && ruff format --check .
TMPDIR="$SCRATCH" "$PY" -m pytest -q -p no:cacheprovider tests/
gen="$(mktemp -p "$SCRATCH" lw-gen.XXXXXX)"
"$PY" -I tests/gen_promtool_tests.py "$gen"
cmp "$gen" ../alerts/limitwatch.tests.yml && echo "limitwatch.tests.yml: identical to the generator output"
rm -f "$gen"
prom -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules limitwatch.rules.yml
prom -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules limitwatch.tests.yml
PROM_IMAGE="$PROM_IMAGE" LW_SCRATCH="$SCRATCH" "$PY" -I tests/mutate.py
echo "limitwatch tests: OK"
