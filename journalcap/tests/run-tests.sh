#!/usr/bin/env bash
# Offline test suite for journalcap: shellcheck + ruff + pytest (grading rules, red controls, parsers, collectors
# against stub journalctl, metrics) + wrapper exit codes + test-apply.sh (plan/apply/rollback/confhash/archive/
# restore/pull validation in a fake root with stub systemctl/ufw/journalctl) + promtool check/test of
# ../alerts/journalcap.rules.yml with a red control (a mutated threshold must fail the tests).
# No root, no network, no journald changes. promtool runs in Docker (PROM_IMAGE); SKIP_PROMTOOL=1 skips it.
# Usage: bash journalcap/tests/run-tests.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PY=${PY:-python3}
PROM_IMAGE=${PROM_IMAGE:-prom/prometheus:v3.16.0}
export TMPDIR="${TMPDIR:-$HOME/.cache}"
shellcheck -x pft-journalcap.sh journalcap_apply.sh journalcap_archive.sh tests/run-tests.sh tests/test-apply.sh drill/*.sh
echo "shellcheck: OK"
ruff check . && ruff format --check .
"$PY" -m pytest -q -p no:cacheprovider tests/
# wrapper: grade passes the exit code through, usage errors are 2
set +e
bash pft-journalcap.sh grade tests/fixtures/after-synthetic.json >/dev/null; a=$?
bash pft-journalcap.sh grade tests/fixtures/before-validator.json >/dev/null; b=$?
bash pft-journalcap.sh bogus 2>/dev/null; c=$?
set -e
[ "$a$b$c" = 012 ] || { echo "FAIL - wrapper exit codes $a$b$c, want 012"; exit 1; }
echo "wrapper exit codes: OK (pass 0, fail 1, usage 2)"
bash tests/test-apply.sh
if [ "${SKIP_PROMTOOL:-0}" != 1 ]; then
  # the committed tests must be what the generator writes from the committed rules
  if git rev-parse --git-dir >/dev/null 2>&1; then
    "$PY" -I tests/gen_promtool_tests.py >/dev/null
    git diff --quiet -- ../alerts/journalcap.tests.yml || { echo "FAIL - alerts/journalcap.tests.yml is stale: re-run gen_promtool_tests.py"; exit 1; }
    echo "promtool tests file: matches the generator"
  fi
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" check rules journalcap.rules.yml
  ${DOCKER:-docker} run --rm -v "$PWD/../alerts:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules journalcap.tests.yml
  # red control: archive threshold 3 h -> 4 h must break the archive firing case
  red="$(mktemp -d -p "$TMPDIR" jc-red.XXXXXX)"; trap 'rm -rf "$red"' EXIT
  cp ../alerts/journalcap.rules.yml ../alerts/journalcap.tests.yml "$red/"
  sed -i 's/store=~"archive_.*"}) > 10800/store=~"archive_.*"}) > 14400/' "$red/journalcap.rules.yml"
  grep -q '> 14400' "$red/journalcap.rules.yml" || { echo "FAIL - red control mutation did not apply"; exit 1; }
  chmod 755 "$red"; chmod 644 "$red"/*
  if ${DOCKER:-docker} run --rm -v "$red:/w:ro" -w /w --entrypoint promtool "$PROM_IMAGE" test rules journalcap.tests.yml >"$red/out" 2>&1; then
    echo "FAIL - red control: promtool passed with a mutated threshold"; exit 1
  fi
  grep -q 'PFTJournalcapArchiveStale' "$red/out" || { echo "FAIL - red control failed for another reason"; cat "$red/out"; exit 1; }
  echo "promtool red control: OK (mutated archive threshold fails the PFTJournalcapArchiveStale case)"
fi
echo "journalcap tests: OK"
