#!/usr/bin/env bash
# Recorded offline run of every pft-digest check (quiet-alerts step 3), from a clean committed tree.
#   TMPDIR=$HOME/.cache bash digest/tests/record.sh 2>&1 | tee LOG      (repo root)
# Steps: ruff format/check, shellcheck, unit tests, mutants, promtool check/test of ../alerts/digest.rules.yml,
# RED: the ack tests against pft_digest.py at ACK_BASE (before acknowledgements; must FAIL there), legacy-guard test,
# the same guard test against the install scripts at BASE (main before quiet-alerts; must FAIL there), fleet manifest
# tests. RESULT line at the end.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 2
BASE="${BASE:-94ec991f7d2517f2cdd0554aa499f4196c56af29}"
ACK_BASE="${ACK_BASE:-e265aedf4dfdac763c9d3dfce550c0b2da6f10a6}"
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
export TMPDIR="${TMPDIR:-$HOME/.cache}"
for t in git python3 ruff shellcheck tar docker; do command -v "$t" >/dev/null || { echo "missing tool: $t"; exit 2; }; done
red() { sed -e "s|$HOME|~|g" -e "s|$(hostname)|<host>|g"; }
fails=0
step() { # NAME EXPECT(0|fail) CMD...
  local name="$1" want="$2" rc; shift 2
  echo; echo "== $name"; echo "\$ $*" | red
  "$@" 2>&1 </dev/null | red; rc=${PIPESTATUS[0]}
  if { [ "$want" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$want" = fail ] && [ "$rc" -ne 0 ]; }; then
    echo "-- $name: exit $rc (expected $want) ok"
  else echo "-- $name: exit $rc (expected $want) FAIL"; fails=$((fails + 1)); fi
}
echo "pft-digest offline checks - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD)"
dirty="$(git status --short)"
if [ -n "$dirty" ]; then echo "tree not clean:"; echo "$dirty"; exit 2; fi
echo "tree clean; sha256:"
sha256sum digest/pft_digest.py digest/install.sh digest/ack.tsv.example digest/systemd/* digest/tests/* \
  alerts/digest.rules.yml alerts/digest.tests.yml authwatch/install.sh \
  valwatch/install.sh upstreamwatch/install.sh | red
step "ruff format --check" 0 ruff format --check --config digest/ruff.toml digest
step "ruff check" 0 ruff check --config digest/ruff.toml digest
step "shellcheck" 0 shellcheck digest/install.sh digest/tests/test-legacy-guards.sh digest/tests/record.sh \
  authwatch/install.sh valwatch/install.sh upstreamwatch/install.sh specdrill/drill/live-run.sh
step "unit tests" 0 python3 -B -m unittest -v digest/tests/test_digest.py
step "mutants" 0 python3 -B -u digest/tests/mutate.py
promtool() { docker run --rm --network none --entrypoint promtool -v "$PWD/alerts:/w:ro" -w /w "$PROM_IMAGE" "$@"; }
step "promtool check rules digest.rules.yml" 0 promtool check rules digest.rules.yml
step "promtool test rules digest.tests.yml" 0 promtool test rules digest.tests.yml
sb="$(mktemp -d -p "$TMPDIR" digest-ackred.XXXXXX)"
git show "$ACK_BASE:digest/pft_digest.py" > "$sb/pft_digest.py"
step "RED: ack tests vs pft_digest.py at $ACK_BASE" fail env DIGEST_SCRIPT="$sb/pft_digest.py" \
  python3 -B -m unittest -k ack digest/tests/test_digest.py
rm -rf "$sb"
step "legacy digest guards" 0 bash digest/tests/test-legacy-guards.sh
sb="$(mktemp -d -p "$TMPDIR" digest-red.XXXXXX)"; chmod 755 "$sb"
git archive "$BASE" authwatch valwatch upstreamwatch | tar -x -C "$sb"
mkdir -p "$sb/digest/tests" && cp digest/tests/test-legacy-guards.sh "$sb/digest/tests/"
# the BASE scripts call the installed add-on CLIs for their own read-only digest dry run (nothing sent)
step "RED: legacy guards vs install scripts at $BASE" fail bash "$sb/digest/tests/test-legacy-guards.sh"
rm -rf "$sb"
step "fleet manifest tests" 0 python3 -B -m pytest -q -p no:cacheprovider fleet/tests
echo; echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
