#!/usr/bin/env bash
# Recorded offline test run for the ownerless-outbound re-sample (task_c0b0). Nothing on the host is read or
# changed; runs from a clean checkout:
#   bash sockwatch/drill/ownerless-tests.sh 2>&1 | tee LOG
#   1. red: the current tests/run-tests.sh against pft-sockwatch.sh at the card base 0eaa3a70 (pre-fix): the
#      `== ownerless` boundary cases must fail (the race reproduced with stubbed ss), every earlier check passes.
#   2. green: the full suite (incl. promtool check/test + red control) against HEAD: fails=0.
#   3. mutants: tests/mutants.sh (ISOLATED_NS + re-sample mutants), every mutant killed, control passes.
#   4. shellcheck (tool, install.sh, tests, drills), docdrift (every README), the CI pytest entry.
# Ends "TESTS_RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
BASE_SHA=0eaa3a70475d5713b4c73d28235e2cdbc0e6a1a6
W="$(mktemp -d -p "$HOME/.cache" sockwatch-rec.XXXXXX)"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
DOCKER_CLI="$(command -v docker || echo docker)"; export DOCKER_CLI

echo "sockwatch ownerless re-sample test run - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD) (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
echo "\$ sha256sum sockwatch/pft-sockwatch.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/ownerless-tests.sh"
sha256sum sockwatch/pft-sockwatch.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/ownerless-tests.sh | sed 's/^/  /'

echo; echo "== 1. red: HEAD tests against pft-sockwatch.sh at base ${BASE_SHA:0:7} (pre-fix)"
git show "$BASE_SHA:sockwatch/pft-sockwatch.sh" > "$W/base.sh"
echo "\$ git show ${BASE_SHA:0:7}:sockwatch/pft-sockwatch.sh | sha256sum"
echo "  $(sha256sum < "$W/base.sh" | cut -c1-64)"
echo "\$ SW_UNDER_TEST=<base copy> SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh   (CHECK FAIL lines + the ownerless section + RESULT)"
RED="$(TMPDIR="$W" SW_UNDER_TEST="$W/base.sh" SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$RED" | sed -n '/^== ownerless/,/^== promtool/p' | red | sed 's/^/  /'
printf '%s\n' "$RED" | grep -E '^RESULT' | sed 's/^/  /'; echo "  (exit $rc)"
PRE="$(printf '%s\n' "$RED" | sed '/^== ownerless/,$d' | grep -c '^CHECK FAIL')"
check "red: suite exits 1 against the base" "$([ "$rc" = 1 ] && echo 0 || echo 1)"
check "red: (1) vanished ownerless flow -> base reports it (the false alert)" "$(grep -q '^CHECK FAIL (1) vanished ownerless flow -> exit 0' <<<"$RED" && echo 0 || echo 1)"
check "red: every check before the ownerless section passes against the base (no unrelated change)" "$([ "$PRE" = 0 ] && echo 0 || echo 1)" "$PRE failed"
check "red: the owned/baselined/persistent cases that need no new code still pass at the base" \
  "$(grep -q '^CHECK ok   (2) persistent ownerless flow -> UNEXPECTED_OUTBOUND proc=-, exit 1' <<<"$RED" && grep -q '^CHECK ok   (4) baselined ownerless class -> no finding, not re-sampled' <<<"$RED" && echo 0 || echo 1)"

echo; echo "== 2. green: full suite against HEAD (promtool via Docker)"
echo "\$ bash sockwatch/tests/run-tests.sh"
GREEN="$(TMPDIR="$W" bash sockwatch/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$GREEN" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "green: RESULT fails=0, exit 0" "$([ "$rc" = 0 ] && grep -qE '^RESULT: fails=0 checks=[0-9]+$' <<<"$GREEN" && echo 0 || echo 1)" "$(grep -E '^RESULT' <<<"$GREEN")"
check "green: every ownerless boundary case ran and passed (29 checks, 0 FAIL in the section)" \
  "$(s="$(sed -n '/^== ownerless/,/^== promtool/p' <<<"$GREEN")"; [ "$(grep -c '^CHECK ok' <<<"$s")" = 29 ] && ! grep -q '^CHECK FAIL' <<<"$s" && echo 0 || echo 1)"
check "green: promtool ran (not skipped)" "$(grep -q '^CHECK ok   promtool test rules sockwatch.tests.yml' <<<"$GREEN" && echo 0 || echo 1)"

echo; echo "== 3. mutants"
echo "\$ bash sockwatch/tests/mutants.sh"
MUT="$(TMPDIR="$W" bash sockwatch/tests/mutants.sh 2>&1)"; rc=$?
printf '%s\n' "$MUT" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "mutants: every mutant killed, unmodified control passes" "$([ "$rc" = 0 ] && grep -qE '^MUTANTS killed=([0-9]+) total=\1 control=ok$' <<<"$MUT" && echo 0 || echo 1)" "$(grep -E '^MUTANTS' <<<"$MUT")"
check "mutants: 12 re-sample mutants present and killed" "$(n=0; for m in resample-never-runs no-wait-before-resample owned-rows-resampled baselined-ownerless-resampled flow-key-without-address owned-resample-row-not-counted class-dropped-on-partial-vanish resample-failure-fails-open no-knob-validation transient-metric-always-0 flows-stored-in-baseline dropped-port-not-redacted; do grep -A40 "^MUTANT $m:" <<<"$MUT" | grep -m1 -E '^  (killed|SURVIVED)' | grep -q '^  killed' && n=$((n + 1)); done; [ "$n" = 12 ] && echo 0 || echo 1)"

echo; echo "== 4. shellcheck, docdrift, CI pytest entry"
echo "\$ shellcheck -x sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/*.sh"
shellcheck -x sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/*.sh 2>&1 | red | sed 's/^/  /'
rc=${PIPESTATUS[0]}; echo "  (exit $rc)"; check "shellcheck clean" "$rc"
echo "\$ python3 -I docdrift/check_docdrift.py | grep -E '^(SUMMARY sockwatch|RESULT)'"
DD="$(python3 -I docdrift/check_docdrift.py 2>&1)"; rc=$?
grep -E '^(SUMMARY sockwatch|RESULT)' <<<"$DD" | sed 's/^/  /'; echo "  (exit $rc)"
check "docdrift: RESULT CLEAN, open=0" "$([ "$rc" = 0 ] && grep -qE '^RESULT CLEAN: .* open=0 ' <<<"$DD" && echo 0 || echo 1)"
echo "\$ SKIP_PROMTOOL=1 python3 -m pytest -q -p no:cacheprovider sockwatch/tests | tail -n 1"
PT="$(TMPDIR="$W" SKIP_PROMTOOL=1 python3 -m pytest -q -p no:cacheprovider sockwatch/tests 2>&1)"; rc=$?
tail -n 1 <<<"$PT" | sed 's/^/  /'; echo "  (exit $rc)"
check "CI pytest entry passes" "$rc"

echo; echo "TESTS_RESULT fails=$FAILS $(date -u +%FT%TZ)"
[ "$FAILS" = 0 ]
