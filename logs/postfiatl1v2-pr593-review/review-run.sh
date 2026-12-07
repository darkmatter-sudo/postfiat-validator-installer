#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #593 (acquire the redb writer lease
# before .ordered-commit.lock in keyed recovery and FastPay, head 4f9de0f) against base 7cccb4c.
# The PR was squash-merged as baeb137 (2026-12-07T19:47:21Z) before this review started.
#   1. anonymous clone; head, base and merge commit pinned; merged diff == PR diff
#   2. keyed-ledger postfiat-node binaries + lib test executables built in EMPTY target dirs in
#      throwaway rust:1.95.0-bookworm containers (l1v2-cargo.sh): head tree, and a RED tree =
#      base + only the PR's test file (a #[cfg(test)] module, so the RED binary is the base binary)
#   3. the PR's tests, --network none: GREEN at head, RED on base (assertion-level)
#   4. race.sh in a throwaway --network none container per revision: 10 concurrent
#      transport-validator-node + rpc-serve starts on fresh keyed-ledger devnet dirs, 5 sequential
#      starts (rpc-serve after the validator loop started) and 2 solo rpc-serve controls; head must
#      be all ok, base concurrent/sequential results are recorded as observed (no expected count)
#   5. lockaudit.py over crates/node at head, base and merge commit + hand verdicts
#      (audit-verdicts.tsv, written before this run) with the cited lines printed
#   6. live-node guard: postfiatd (validator) and postfiatd-sentry are only read
#      (docker inspect, pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh                       (prints to stdout; the caller tees it to a log)
#        DRY_PREBUILT=<head-tgt>:<red-tgt> DRY_EXE=postfiat_node-<hash> review-run.sh
#                                            dry run: reuse dev targets and lib test exe, skip the builds
set -uo pipefail
HEAD_SHA=4f9de0f4acc39784f562717fdc1374b74885a7f5
BASE_SHA=7cccb4cc23ec222129bb63258c6141e85f767807
MERGE_SHA=baeb1379e70631f08530f9322f2ea7a9122b488a
MERGE_PARENT=6668daf1b8d5a53c8fdf3dc5f970aaa4f0947093
TEST=crates/node/src/keyed_ledger/engine_reload_tests.rs
PR_TEST=keyed_ledger::engine_reload_tests::recover_before_service_obeys_redb_before_commit_lock_order
CHILD_TEST=keyed_ledger::engine_reload_tests::recover_before_service_lock_order_child
FP_TEST=fastpay_recovery_committee_and_admission_export_wait_for_an_in_progress_commit
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr593rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
TH=pr593-rec-head-$STAMP; TR=pr593-rec-red-$STAMP
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
# changed +/- lines of a diff (no headers), for comparing the PR diff with the merged commit
body() { git -C "$WORK/src" diff "$1" "$2" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) '; }
same_body() { [ "$(body "$BASE_SHA" "$HEAD_SHA" | sha256sum)" = "$(body "$MERGE_PARENT" "$MERGE_SHA" | sha256sum)" ]; }
build() { # build <label> <tree> <target> <cargo args...>
  local label=$1 tree=$2 tgt=$3; shift 3
  local t0; t0=$(date +%s)
  printf '$ l1v2-cargo.sh %s %s' "$tree" "$tgt"; printf ' %q' "$@"; printf '\n'
  "$HERE/l1v2-cargo.sh" "$WORK/$tree" "$tgt" "$@" 2>&1 | grep -vP '^ +(Compiling (?!postfiat-node)|Downloaded |Downloading )' | tee -a "$WORK/build-$label.txt"
  local rc=${PIPESTATUS[0]}; echo "# $label exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
}
test_exe() { grep -oP 'Executable unittests src/lib.rs \(/target/\Kdebug/deps/postfiat_node-[0-9a-f]+' "$WORK/build-$1.txt" | tail -1; }
run_tests() { # run_tests <target> <exe> -> libtest output, --network none, 600 s cap
  docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$HOME/.cache/$1:/target:ro" -v "$WORK/$3:/src:ro" -w /src/crates/node rust:1.95.0-bookworm \
    timeout -k 10 600 "/target/$2" --test-threads 1 "$PR_TEST" "$CHILD_TEST" "$FP_TEST"; }

echo "# task_593b PR #593 review run start $(date -u +%FT%TZ)"
for f in review-run.sh race.sh lockaudit.py audit-verdicts.tsv l1v2-cargo.sh; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")
echo "# pinned before: postfiatd $L1"
echo "# pinned before: postfiatd-sentry $L2"

echo "## 1. anonymous clone, pins, merged diff"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/593/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = base $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
check "merge commit $MERGE_SHA is on origin/main" git -C "$WORK/src" merge-base --is-ancestor "$MERGE_SHA" origin/main
check "merge commit parent = $MERGE_PARENT" [ "$(git -C "$WORK/src" rev-parse "$MERGE_SHA^")" = "$MERGE_PARENT" ]
x git -C "$WORK/src" log -1 --format='%H %cI %s' "$HEAD_SHA"
x git -C "$WORK/src" log -1 --format='%H %cI %s' "$MERGE_SHA"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "merged commit changes the same files as the PR" \
  [ "$(git -C "$WORK/src" diff --name-only "$BASE_SHA" "$HEAD_SHA")" = "$(git -C "$WORK/src" diff --name-only "$MERGE_PARENT" "$MERGE_SHA")" ]
check "merged commit's +/- lines == PR's +/- lines (sha256 of both line sets)" same_body
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/merged" "$MERGE_SHA"
echo "# RED tree = base $BASE_SHA + only the PR's test file copied from head"
x cp "$WORK/head/$TEST" "$WORK/red/$TEST"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" diff --numstat
x git -C "$WORK/red" hash-object "$TEST"
x git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST" "$BASE_SHA:$TEST"
check "RED test file blob = head blob" [ "$(git -C "$WORK/red" hash-object "$TEST")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST")" ]
check "RED tree differs from base only in $TEST" [ "$(git -C "$WORK/red" status --short)" = " M $TEST" ]
echo "# the test file is a #[cfg(test)] module, so the RED tree's postfiat-node binary is built from base sources only:"
x grep -n -B1 '^mod engine_reload_tests;' "$WORK/red/crates/node/src/keyed_ledger.rs"
check "engine_reload_tests is #[cfg(test)] in the RED tree" \
  [ "$(grep -B1 '^mod engine_reload_tests;' "$WORK/red/crates/node/src/keyed_ledger.rs" | head -1)" = "#[cfg(test)]" ]

echo "## 2. builds: keyed-ledger postfiat-node + lib test executable, head and RED (empty target dirs)"
if [ -n "${DRY_PREBUILT:-}" ]; then
  TH=${DRY_PREBUILT%%:*}; TR=${DRY_PREBUILT#*:}; echo "# DRY RUN: reusing $TH and $TR, no build"
  HE=debug/deps/${DRY_EXE:?DRY_EXE=postfiat_node-<hash>}; RE=$HE
else
  check "target dirs are new" [ ! -e "$HOME/.cache/$TH" ] && [ ! -e "$HOME/.cache/$TR" ]
  x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version'
  build head-bin head "$TH" build --locked -p postfiat-node --features keyed-ledger --bin postfiat-node
  build head-test head "$TH" test --locked -p postfiat-node --features keyed-ledger --lib --no-run
  build red-bin red "$TR" build --locked -p postfiat-node --features keyed-ledger --bin postfiat-node
  build red-test red "$TR" test --locked -p postfiat-node --features keyed-ledger --lib --no-run
  HE=$(test_exe head-test); RE=$(test_exe red-test)
fi
echo "# head test executable $HE; RED test executable $RE"
for t in "$TH" "$TR"; do
  ( cd "$HOME/.cache/$t" && sha256sum debug/postfiat-node | sed "s|^|# sha256 $t |" )
done
echo "# sha256 head test exe $(sha256sum "$HOME/.cache/$TH/$HE" | cut -c1-64)"
echo "# sha256 RED test exe  $(sha256sum "$HOME/.cache/$TR/$RE" | cut -c1-64)"
check "head and base binaries differ" [ "$(sha256sum < "$HOME/.cache/$TH/debug/postfiat-node")" != "$(sha256sum < "$HOME/.cache/$TR/debug/postfiat-node")" ]
[ "$FAILS" = 0 ] || { echo "# stop: fails=$FAILS before the tests"; [ -n "${DRY_PREBUILT:-}" ] || rm -rf "$HOME/.cache/$TH" "$HOME/.cache/$TR"; rm -rf "$WORK"; exit 1; }

echo "## 3. the PR's tests (--network none, --test-threads 1, timeout 600 s)"
echo "# filters: $PR_TEST | $CHILD_TEST (child half, no-op without its env) | $FP_TEST (existing commit-lock test the PR's FastPay change touches)"
echo "# GREEN: head"
run_tests "$TH" "$HE" head > "$WORK/green.txt" 2>&1; rc=$?; cat "$WORK/green.txt"; echo "# exit=$rc"
green_ok() { [ "$1" = 0 ] && grep -q '^test result: ok\. 3 passed; 0 failed' "$WORK/green.txt"; }
check "GREEN: exit 0, 3 passed, 0 failed" green_ok "$rc"
echo "# RED: base + the PR's test file"
run_tests "$TR" "$RE" red > "$WORK/red.txt" 2>&1; rc=$?; cat "$WORK/red.txt"; echo "# exit=$rc (expected 101)"
red_ok() { [ "$1" = 101 ] && grep -q '^test result: FAILED\. 2 passed; 1 failed' "$WORK/red.txt" \
  && grep -qx "test $PR_TEST ... FAILED" "$WORK/red.txt" \
  && grep -q 'recover_before_service did not acquire the redb lease before `.ordered-commit.lock`' "$WORK/red.txt"; }
check "RED: exit 101, only the PR test fails, by its lock-order assertion" red_ok "$rc"
x grep -n 'recover_before_service did not acquire the redb lease' "$WORK/head/$TEST"

echo "## 4. concurrent / sequential start race, throwaway --network none container per revision"
for rev in head base; do
  t=$TH; [ $rev = base ] && t=$TR
  C=pr593-race-$rev-$STAMP; mkdir -p "$WORK/w-$rev"; chmod 777 "$WORK/w-$rev"
  x docker run -d --init --name "$C" --network none --cpus 1 --memory 2g --memory-swap 2g --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -v "$HERE:/h:ro" -v "$HOME/.cache/$t/debug:/pfbin:ro" -v "$WORK/w-$rev:/w" -w /w rust:1.95.0-bookworm sleep 7200
  x docker exec "$C" /h/race.sh template "$rev-tpl"
  for mode in concurrent sequential solo; do
    n=10; [ $mode = sequential ] && n=5; [ $mode = solo ] && n=2
    echo "\$ docker exec $C /h/race.sh trials $rev $rev-tpl $mode $n"
    docker exec "$C" /h/race.sh trials "$rev" "$rev-tpl" "$mode" "$n" > "$WORK/race-$rev-$mode.txt" 2>&1; rc=$?
    # bash prints a job notice for a SIGKILLed child; the STOP lines already report every KILL
    grep -vE '^/h/race.sh: line [0-9]+: +[0-9]+ Killed ' "$WORK/race-$rev-$mode.txt"
    echo "# exit=$rc; bash 'Killed' job notices filtered: $(grep -cE '^/h/race.sh: line [0-9]+: +[0-9]+ Killed ' "$WORK/race-$rev-$mode.txt")"
    [ $rc = 0 ] || FAILS=$((FAILS + 1))
  done
  x docker rm -f "$C"
done
check "head: 10/10 concurrent starts ok" grep -qx 'TRIALS head concurrent n=10 ok=10 fail=0' "$WORK/race-head-concurrent.txt"
check "head: 5/5 sequential starts ok" grep -qx 'TRIALS head sequential n=5 ok=5 fail=0' "$WORK/race-head-sequential.txt"
check "head: 2/2 solo rpc-serve control starts ok" grep -qx 'TRIALS head solo n=2 ok=2 fail=0' "$WORK/race-head-solo.txt"
check "base: 2/2 solo rpc-serve control starts ok (dir + binary start cleanly alone)" grep -qx 'TRIALS base solo n=2 ok=2 fail=0' "$WORK/race-base-solo.txt"
check "base: 10 concurrent trials recorded (result observed, not graded)" grep -qE '^TRIALS base concurrent n=10 ok=[0-9]+ fail=[0-9]+$' "$WORK/race-base-concurrent.txt"
check "base: 5 sequential trials recorded (result observed, not graded)" grep -qE '^TRIALS base sequential n=5 ok=[0-9]+ fail=[0-9]+$' "$WORK/race-base-sequential.txt"
for f in base-concurrent base-sequential base-solo head-concurrent head-sequential head-solo; do
  echo "# OBSERVED $(grep '^TRIALS' "$WORK/race-$f.txt")"
done

echo "## 5. static lock-order audit of crates/node (L1 = redb writer lease/open, L2 = .ordered-commit.lock)"
echo "# trees: head = PR head; red = base + the PR's test file (production rows = base); merged = $MERGE_SHA on main"
for rev in head red merged; do
  echo "### lockaudit.py $rev"
  x python3 -I "$HERE/lockaudit.py" "$WORK/$rev"
done
# main moved under the PR (#590 lint/docs at the squash parent): line numbers shift
# (and #590 renamed one test helper), so compare production rows without line numbers
nolines() { python3 -I "$HERE/lockaudit.py" "$WORK/$1" --tsv | grep '^prod' | cut -f1,2,4- | sed -E 's/@[0-9]+//g'; }
check "merged commit audit == head audit (production fns: same orders and acquisition sequences; line numbers ignored)" [ "$(nolines head)" = "$(nolines merged)" ]
echo "### hand verdicts (audit-verdicts.tsv) vs the head audit"
python3 -I "$HERE/lockaudit.py" "$WORK/head" --tsv > "$WORK/audit-head.tsv"
verdicts_cover() { # every non-canonical head prod row has a verdict, and every verdict row matches a head row
  local miss=0 f l n o
  while IFS=$'\t' read -r kind f l n o _; do
    [ "$kind" = prod ] || continue
    case $o in 'L1>L2'|'L1 only'|'L2 only') continue ;; esac
    grep -qP "^\Q$f:$l\E\t$n\t\Q$o\E\t" "$HERE/audit-verdicts.tsv" || { echo "  no verdict: $f:$l $n $o"; miss=1; }
  done < "$WORK/audit-head.tsv"
  while IFS=$'\t' read -r fl n o _; do
    case $fl in '#'*) continue ;; esac
    grep -qP "^prod\t\Q${fl%%:*}\E\t${fl##*:}\t$n\t\Q$o\E\t" "$WORK/audit-head.tsv" || { echo "  stale verdict: $fl $n $o"; miss=1; }
  done < "$HERE/audit-verdicts.tsv"
  [ $miss = 0 ]; }
check "every non-canonical head production row has a hand verdict, every verdict matches the head audit" verdicts_cover
check "exactly one REMAINING verdict" [ "$(grep -c $'\tREMAINING' "$HERE/audit-verdicts.tsv")" = 1 ]
x cat "$HERE/audit-verdicts.tsv"
echo "### cited lines at head $HEAD_SHA"
H=$WORK/head/crates/node/src
for s in keyed_ledger.rs:225,237 fastpay_recovery_node.rs:219,245 fastpay_recovery_node.rs:1337,1378 lifecycle_queries.rs:1593,1600 \
         lifecycle_queries.rs:1625,1628 storage_commit.rs:3089,3092 storage_commit.rs:3134,3141 storage_commit.rs:2834,2842 \
         rpc_dispatch.rs:1953,1955 transport_runtime.rs:2246,2253 transport_runtime.rs:2283,2283 block_replay_wallet.rs:63,63 \
         batch_snapshot.rs:1584,1584 lifecycle_queries.rs:1586,1586 storage_migration.rs:121,121; do
  f=${s%%:*}; r=${s#*:}; echo "--- $f:${r/,/-}"; sed -n "${r}p" "$H/$f" | nl -ba -w5 -s': ' -v "${r%,*}"
done
x python3 -I "$HERE/lockaudit.py" "$WORK/head" --why recover_ordered_commit_journal_locked verify_blocks recover_interrupted_ordered_commit

echo "## 6. live guard"
live after
check "postfiatd Id/StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry Id/StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]
check "no pr593 race containers left" [ -z "$(docker ps -aq --filter name=pr593-race-)" ]
echo "# cleanup: target dirs and scratch (throwaway devnet keys) removed"
[ -n "${DRY_PREBUILT:-}" ] || rm -rf "$HOME/.cache/$TH" "$HOME/.cache/$TR"
rm -rf "$WORK"
echo "# task_593b review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
