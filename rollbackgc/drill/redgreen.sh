#!/usr/bin/env bash
# Recorded red/green for the vanished-container fix (task_a8c87cd5687f32bd59ad8479d2ee1b1c), offline (fake docker,
# stub docker; promtool in a prom/prometheus container). Two copies of HEAD's rollbackgc/ + dockerd/ + alerts/:
#   red   = HEAD tests with the BASE code (rollbackgc/pft_rollbackgc.py, dockerd/pft-dockerd.sh from 3c4d24f0)
#   green = HEAD as committed
# Expected: red fails exactly the tests of the new behaviour (fail-closed controls pass on both, by design);
# green passes the full rollbackgc suite (shellcheck, ruff check + format, pytest, promtool), the full dockerd
# suite, and shellcheck on the drill scripts.
#   bash rollbackgc/drill/redgreen.sh 2>&1 | tee LOG     (from the repo root, as the agent user)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
BASE=3c4d24f0d7df080b94084fe848016d7c6dded87e
ME="$(id -un)"; HN="$(hostname)"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
S="$(mktemp -d -p "$HOME/.cache" rbgc-redgreen.XXXXXX)"; chmod 755 "$S"
trap 'rm -rf "$S"' EXIT
export TMPDIR="$S/tmp"; mkdir -p "$TMPDIR"
echo "rollbackgc vanished-container red/green - $(date -u +%FT%TZ) - HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - base $BASE"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
x "python3 --version; ruff --version; shellcheck --version | sed -n 2p; docker --version"

echo; echo "== 0. trees"
x "mkdir -p $S/red $S/green && git archive HEAD rollbackgc dockerd alerts | tar -x -C $S/green && git archive HEAD rollbackgc dockerd alerts | tar -x -C $S/red && git show $BASE:rollbackgc/pft_rollbackgc.py > $S/red/rollbackgc/pft_rollbackgc.py && git show $BASE:dockerd/pft-dockerd.sh > $S/red/dockerd/pft-dockerd.sh && echo trees ready"
x "git diff --stat $BASE HEAD -- rollbackgc/pft_rollbackgc.py rollbackgc/tests dockerd/pft-dockerd.sh dockerd/tests"
x "sha256sum $S/red/rollbackgc/pft_rollbackgc.py $S/green/rollbackgc/pft_rollbackgc.py $S/red/dockerd/pft-dockerd.sh $S/green/dockerd/pft-dockerd.sh | cut -c1-64; git show $BASE:rollbackgc/pft_rollbackgc.py | sha256sum | cut -c1-64; git show $BASE:dockerd/pft-dockerd.sh | sha256sum | cut -c1-64"
check "red tree carries the base code, green the HEAD code" "$([ "$(sed -n 1p <<<"$XOUT")" = "$(sed -n 5p <<<"$XOUT")" ] && [ "$(sed -n 3p <<<"$XOUT")" = "$(sed -n 6p <<<"$XOUT")" ] && [ "$(sed -n 1p <<<"$XOUT")" != "$(sed -n 2p <<<"$XOUT")" ] && [ "$(sed -n 3p <<<"$XOUT")" != "$(sed -n 4p <<<"$XOUT")" ] && echo 0 || echo 1)"

echo; echo "== 1. RED: HEAD tests against the base code"
x "cd $S/red/rollbackgc && python3 -m pytest -q -p no:cacheprovider -rA tests/ 2>&1 | grep -E '^(FAILED|SUBFAILED|ERROR)|^[0-9]+ (passed|failed)'; cd $REPO"
# pytest 9 reports a failed subTest as SUBFAILED(param) and counts it in "N failed" (the parent line says PASSED)
NFAIL="$(sed -n 's/^\([0-9]*\) failed.*/\1/p' <<<"$XOUT")"
NVR="$(grep -cE '^(FAILED|SUBFAILED\([^)]*\)) tests/test_rollbackgc.py::TestVanishedRace::test_' <<<"$XOUT")"
RED_RB="$(grep -oE '^(FAILED|SUBFAILED\([^)]*\)) tests/test_rollbackgc.py::TestVanishedRace::test_[a-z0-9_]+' <<<"$XOUT" | sed 's/.*:://' | sort -u)"
echo "red rollbackgc: $NFAIL failed (tests + subtests), $NVR of them TestVanishedRace, distinct tests $(wc -w <<<"$RED_RB") -> $(tr '\n' ' ' <<<"$RED_RB")"
check "red rollbackgc: pytest fails, every failure (incl. subtests) is a TestVanishedRace test (old tests still pass on base)" "$([ "${NFAIL:-0}" -ge 1 ] && [ "$NFAIL" = "$NVR" ] && [ "$(grep -cE '^(FAILED|SUBFAILED|ERROR)' <<<"$XOUT")" = "$NVR" ] && echo 0 || echo 1)"
for t in test_surviving_containers_are_reported_when_one_vanished test_all_listed_containers_vanished test_case_variants_of_no_such_object test_collect_stays_up_with_vanished_gauge; do
  check "red rollbackgc: $t FAILS on base" "$(grep -qx "$t" <<<"$RED_RB" && echo 0 || echo 1)"
done
for t in test_mixed_vanished_and_permission_error_fails_closed test_daemon_error_fails_closed test_no_such_object_for_an_unlisted_id_fails_closed; do
  check "red rollbackgc: fail-closed control $t PASSES on base too (behaviour preserved)" "$(grep -qx "$t" <<<"$RED_RB" && echo 1 || echo 0)"
done
x "bash $S/red/dockerd/tests/run-tests.sh 2>&1 | grep -E '^FAIL|^RESULT'"
check "red dockerd: the vanished/AutoRemove snapshot tests fail on base" "$(grep -qE '^RESULT: [0-9]+ passed, [1-9][0-9]* failed' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. GREEN: HEAD"
x "SKIP_PROMTOOL=${SKIP_PROMTOOL:-0} PROM_IMAGE=prom/prometheus:v3.16.0 DOCKER='docker' bash $S/green/rollbackgc/tests/run-tests.sh 2>&1 | grep -vE '^\.+ *\[' "
check "green rollbackgc full suite (shellcheck, ruff check + format, pytest, promtool) exit 0" "$([ "$XRC" = 0 ] && grep -q 'rollbackgc tests: OK' <<<"$XOUT" && grep -qE '^[0-9]+ passed' <<<"$XOUT" && ! grep -qE '[0-9]+ failed' <<<"$XOUT" && echo 0 || echo 1)"
x "cd $S/green/rollbackgc && python3 -m pytest -q -p no:cacheprovider tests/ -k TestVanishedRace 2>&1 | tail -1; cd $REPO"
check "green: every TestVanishedRace test passes" "$(grep -qE '^[0-9]+ passed, [0-9]+ deselected' <<<"$XOUT" && ! grep -q failed <<<"$XOUT" && echo 0 || echo 1)"
x "bash $S/green/dockerd/tests/run-tests.sh 2>&1 | grep -E '^FAIL|^RESULT'"
check "green dockerd full suite: 0 failed" "$(grep -qE '^RESULT: [0-9]+ passed, 0 failed' <<<"$XOUT" && echo 0 || echo 1)"
# subshells, so XRC is shellcheck's own exit code; dockerd is checked from its folder as its README says
# (run-tests.sh's source directive is relative to dockerd/)
x "(cd $S/green && shellcheck -x rollbackgc/drill/*.sh)"
check "shellcheck clean: drill scripts" "$XRC"
x "(cd $S/green/dockerd && shellcheck -x pft-dockerd.sh tests/*.sh)"
check "shellcheck clean: pft-dockerd.sh + dockerd tests" "$XRC"

echo; echo "RESULT: fails=$FAILS ($(date -u +%FT%TZ))"
[ "$FAILS" = 0 ]
