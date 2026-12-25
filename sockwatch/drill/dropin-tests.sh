#!/usr/bin/env bash
# Recorded offline test run for the allowlist drop-ins (task_94a2): pft-sockwatch reads ALLOW_D/*.allow, pft-logship
# apply ships its own 'outbound tcp 19532 curl' drop-in and rollback removes it. Nothing on the host is read or
# changed; runs from a clean checkout:
#   bash sockwatch/drill/dropin-tests.sh 2>&1 | tee LOG
#   1. red: the HEAD suites against pft-sockwatch.sh and pft-logship.sh at the card base b1a52167 (pre-fix): only the
#      drop-in checks fail, every other check passes; the captured curl ss row is UNEXPECTED_OUTBOUND at the base.
#   2. green: both full suites against HEAD (sockwatch incl. promtool check/test + red control): fails=0; the replay
#      of the captured row gives UNEXPECTED_OUTBOUND without the drop-in and findings=0 allowlisted=1 with it.
#   3. mutants: sockwatch tests/mutants.sh ONLY='^dropin-' (9) and logship tests/mutants.sh (6): all killed, controls pass.
#   4. shellcheck (both tools, install.sh, tests, drills), docdrift (every README), the sockwatch CI pytest entry.
# Ends "TESTS_RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
BASE_SHA=b1a5216728db1345e48607f89034761057b65a63
W="$(mktemp -d -p "$HOME/.cache" dropin-rec.XXXXXX)"; trap 'rm -rf "$W"' EXIT
export TMPDIR="$W"   # the suites' stubs must be executable (/tmp is noexec on the hosts)
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
DOCKER_CLI="$(command -v docker || echo docker)"; export DOCKER_CLI   # absolute: run-tests.sh puts a docker stub on PATH
export PFT_LS_DL_SRC="$REPO/logship/pft-logship-dockerlog.py"         # the base copy of pft-logship.sh lives in $W
DROPIN_SECTIONS='/^== allowlist drop-ins/,/^== baseline integrity/'
# labels of the logship drop-in tests' FAIL lines that must fail at the base (the 11th, 'others touched', holds there)
LS_NEW=('plan drop-in' 'dry drop-in' 'apply drop-in' rerun edit mode 'rollback dry drop-in' rollback 'rollback x2' purge)

echo "allowlist drop-in test run - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD) (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
echo "\$ sha256sum sockwatch/pft-sockwatch.sh logship/pft-logship.sh sockwatch/tests/run-tests.sh logship/tests/run-tests.sh sockwatch/tests/mutants.sh logship/tests/mutants.sh sockwatch/tests/fixtures/estab-logship-curl.ss sockwatch/drill/dropin-tests.sh"
sha256sum sockwatch/pft-sockwatch.sh logship/pft-logship.sh sockwatch/tests/run-tests.sh logship/tests/run-tests.sh sockwatch/tests/mutants.sh \
  logship/tests/mutants.sh sockwatch/tests/fixtures/estab-logship-curl.ss sockwatch/drill/dropin-tests.sh | sed 's/^/  /'
echo "\$ cat sockwatch/tests/fixtures/estab-logship-curl.ss   (real ss row of the check timer's curl probe, addresses replaced by documentation ranges)"
sed 's/^/  /' sockwatch/tests/fixtures/estab-logship-curl.ss

echo; echo "== 1a. red: HEAD sockwatch suite against pft-sockwatch.sh at base ${BASE_SHA:0:7} (pre-fix)"
git show "$BASE_SHA:sockwatch/pft-sockwatch.sh" > "$W/sw-base.sh"
echo "\$ git show ${BASE_SHA:0:7}:sockwatch/pft-sockwatch.sh | sha256sum"
echo "  $(sha256sum < "$W/sw-base.sh" | cut -c1-64)"
echo "\$ SW_UNDER_TEST=<base copy> SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh   (section headers, the drop-in sections in full, RESULT)"
RED="$(SW_UNDER_TEST="$W/sw-base.sh" SKIP_PROMTOOL=1 bash sockwatch/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$RED" | sed -n "${DROPIN_SECTIONS}p" | sed '$d' | red | sed 's/^/  /'
printf '%s\n' "$RED" | grep -E '^RESULT' | sed 's/^/  /'; echo "  (exit $rc)"
IN="$(printf '%s\n' "$RED" | sed -n "${DROPIN_SECTIONS}p" | grep -c '^CHECK FAIL')"
OUT="$(printf '%s\n' "$RED" | sed "${DROPIN_SECTIONS}d" | grep -c '^CHECK FAIL')"
check "red sockwatch: suite exits 1 against the base" "$([ "$rc" = 1 ] && echo 0 || echo 1)"
check "red sockwatch: the failures are all in the drop-in sections" "$([ "$IN" -ge 1 ] && [ "$OUT" = 0 ] && echo 0 || echo 1)" "$IN in the drop-in sections, $OUT elsewhere"
check "red sockwatch: base reports the captured curl row (UNEXPECTED_OUTBOUND port=19532 proc=curl, exit 1)" \
  "$(grep -q '^CHECK ok   replay: logship curl probe without drop-in -> UNEXPECTED_OUTBOUND port=19532 proc=curl, exit 1' <<<"$RED" && echo 0 || echo 1)"
check "red sockwatch: base ignores logship's drop-in (replay with it still fails)" \
  "$(grep -q '^CHECK FAIL replay: with logship.s drop-in -> findings=0 allowlisted=1, exit 0' <<<"$RED" && echo 0 || echo 1)"

echo; echo "== 1b. red: HEAD logship suite against pft-logship.sh at base ${BASE_SHA:0:7} (pre-fix)"
git show "$BASE_SHA:logship/pft-logship.sh" > "$W/ls-base.sh"
echo "\$ git show ${BASE_SHA:0:7}:logship/pft-logship.sh | sha256sum"
echo "  $(sha256sum < "$W/ls-base.sh" | cut -c1-64)"
echo "\$ PFT_LS_SCRIPT=<base copy> bash logship/tests/run-tests.sh   (FAIL lines + summary)"
LRED="$(PFT_LS_SCRIPT="$W/ls-base.sh" bash logship/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$LRED" | grep -E '^FAIL - ' | cut -c1-110 | red | sed 's/^/  /'
tail -n 1 <<<"$LRED" | sed 's/^/  /'; echo "  (exit $rc)"
FL="$(grep -E '^FAIL - ' <<<"$LRED" | sed -E 's/^FAIL - ([^:]*):.*/\1/' | sort)"
EXP="$(printf '%s\n' "${LS_NEW[@]}" | sort)"
check "red logship: suite exits 1 against the base" "$([ "$rc" = 1 ] && echo 0 || echo 1)"
check "red logship: the failing tests are exactly the 10 drop-in tests (the 11th, 'others untouched', holds at the base too)" \
  "$([ "$FL" = "$EXP" ] && echo 0 || echo 1)" "$(grep -c '' <<<"$FL") failed: $(paste -sd, - <<<"$FL")"
check "red logship: every pre-existing test passes at the base" "$(grep -qE '^61 passed, 10 failed$' <<<"$(tail -n 1 <<<"$LRED")" && echo 0 || echo 1)"

echo; echo "== 2a. green: full sockwatch suite against HEAD (promtool via Docker)"
echo "\$ bash sockwatch/tests/run-tests.sh"
GREEN="$(bash sockwatch/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$GREEN" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "green sockwatch: RESULT fails=0, exit 0" "$([ "$rc" = 0 ] && grep -qE '^RESULT: fails=0 checks=[0-9]+$' <<<"$GREEN" && echo 0 || echo 1)" "$(grep -E '^RESULT' <<<"$GREEN")"
check "green sockwatch: every drop-in check ran and passed (29 checks, 0 FAIL in the sections)" \
  "$(s="$(sed -n "${DROPIN_SECTIONS}p" <<<"$GREEN")"; [ "$(grep -c '^CHECK ok' <<<"$s")" = 29 ] && ! grep -q '^CHECK FAIL' <<<"$s" && echo 0 || echo 1)"
check "green replay: captured curl row without the drop-in -> UNEXPECTED_OUTBOUND, exit 1" \
  "$(grep -q '^CHECK ok   replay: logship curl probe without drop-in -> UNEXPECTED_OUTBOUND port=19532 proc=curl, exit 1' <<<"$GREEN" && echo 0 || echo 1)"
check "green replay: with logship's drop-in (bytes from logship plan) -> findings=0 allowlisted=1, exit 0" \
  "$(grep -q '^CHECK ok   replay: with logship.s drop-in -> findings=0 allowlisted=1, exit 0' <<<"$GREEN" && grep -q '^CHECK ok   logship plan renders its drop-in' <<<"$GREEN" && echo 0 || echo 1)"
check "green sockwatch: promtool ran (not skipped)" "$(grep -q '^CHECK ok   promtool test rules sockwatch.tests.yml' <<<"$GREEN" && echo 0 || echo 1)"

echo; echo "== 2b. green: full logship suite against HEAD"
echo "\$ bash logship/tests/run-tests.sh"
LGREEN="$(bash logship/tests/run-tests.sh 2>&1)"; rc=$?
printf '%s\n' "$LGREEN" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "green logship: 71 passed, 0 failed, exit 0" "$([ "$rc" = 0 ] && grep -qE '^71 passed, 0 failed$' <<<"$(tail -n 1 <<<"$LGREEN")" && echo 0 || echo 1)"
n=0; for t in "plan: drop-in" "apply --dry-run: shows the drop-in" "apply (no allow.d yet)" "apply rerun: drop-in left untouched" \
  "apply after a hand edit" "apply after chmod 664" "apply: another add-on" "rollback --dry-run: shows the drop-in" \
  "rollback: drop-in removed" "rollback again" "rollback --purge-keys: drop-in removed"; do
  grep -qF "ok   - $t" <<<"$LGREEN" && n=$((n + 1))
done
check "green logship: the 11 drop-in lifecycle tests passed" "$([ "$n" = 11 ] && echo 0 || echo 1)" "$n/11"
echo "\$ bash logship/tests/test-dockerlog.sh | tail -n 1"
DL="$(bash logship/tests/test-dockerlog.sh 2>&1)"; rc=$?
tail -n 1 <<<"$DL" | sed 's/^/  /'; echo "  (exit $rc)"
check "logship bridge suite unchanged and passing" "$rc"

echo; echo "== 3. mutants"
echo "\$ ONLY='^dropin-' bash sockwatch/tests/mutants.sh"
MUT="$(ONLY='^dropin-' bash sockwatch/tests/mutants.sh 2>&1)"; rc=$?
printf '%s\n' "$MUT" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "sockwatch drop-in mutants: 9 of 9 killed, unmodified control passes" "$([ "$rc" = 0 ] && grep -qx 'MUTANTS killed=9 total=9 control=ok' <<<"$MUT" && echo 0 || echo 1)" "$(grep -E '^MUTANTS' <<<"$MUT")"
echo "\$ bash logship/tests/mutants.sh"
LMUT="$(bash logship/tests/mutants.sh 2>&1)"; rc=$?
printf '%s\n' "$LMUT" | red | sed 's/^/  /'; echo "  (exit $rc)"
check "logship drop-in mutants: 6 of 6 killed, unmodified control passes" "$([ "$rc" = 0 ] && grep -qx 'MUTANTS killed=6 total=6 control=ok' <<<"$LMUT" && echo 0 || echo 1)" "$(grep -E '^MUTANTS' <<<"$LMUT")"

echo; echo "== 4. shellcheck, docdrift, CI pytest entry"
echo "\$ shellcheck -x sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/*.sh logship/pft-logship.sh logship/tests/run-tests.sh logship/tests/mutants.sh"
shellcheck -x sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/*.sh \
  logship/pft-logship.sh logship/tests/run-tests.sh logship/tests/mutants.sh 2>&1 | red | sed 's/^/  /'
rc=${PIPESTATUS[0]}; echo "  (exit $rc)"; check "shellcheck clean" "$rc"
echo "\$ python3 -I docdrift/check_docdrift.py | grep -E '^(SUMMARY (sockwatch|logship)|RESULT)'"
DD="$(python3 -I docdrift/check_docdrift.py 2>&1)"; rc=$?
grep -E '^(SUMMARY (sockwatch|logship)|RESULT)' <<<"$DD" | sed 's/^/  /'; echo "  (exit $rc)"
check "docdrift: RESULT CLEAN, open=0" "$([ "$rc" = 0 ] && grep -qE '^RESULT CLEAN: .* open=0 ' <<<"$DD" && echo 0 || echo 1)"
echo "\$ SKIP_PROMTOOL=1 python3 -m pytest -q -p no:cacheprovider sockwatch/tests | tail -n 1"
PT="$(SKIP_PROMTOOL=1 python3 -m pytest -q -p no:cacheprovider sockwatch/tests 2>&1)"; rc=$?
tail -n 1 <<<"$PT" | sed 's/^/  /'; echo "  (exit $rc)"
check "CI pytest entry passes" "$rc"

echo; echo "TESTS_RESULT fails=$FAILS $(date -u +%FT%TZ)"
[ "$FAILS" = 0 ]
