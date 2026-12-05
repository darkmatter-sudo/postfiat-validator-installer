#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #502 (gate final-fence
# recovery reveal pruning, fixes #376): base 719b949 vs head 855c1bc.
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins;
#      trial merge of the head into current main (no commit, scratch worktree)
#   2. per revision (base, head), each in its own EMPTY target dir, in a throwaway
#      rust:1.95.0-bookworm container (l1v2-cargo.sh: --rm, --cpus 2, --memory 4g,
#      debuginfo 0): toolchain, build postfiat-node, sha256 of the binary, then the
#      same suites on both: execution owned_transfer_recovery_tests + fastlane_primary
#      tests, node governance_amendment_replay_tests / governance_bft_quorum /
#      train_a_review_tests, consensus-cobalt lib
#   3. red tree (red-tree.sh): base + the PR's reveal_retention tests. 3a without any
#      PR source (must fail to compile: the API is missing), 3b plus the PR's gate
#      plumbing and a no-op prune stub (must fail by assertion), own empty target dir
#   4. genesis probe (genesis_gate_probe.rs, scratch test, removed afterwards)
#   5. mutation probe of the PR's pruning logic and gate (mutate.py) on the head tree
#   6. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=855c1bc262c718e52d741d34c5dcd6898d703125
BASE_SHA=719b949adf682bc5675045b649af1031f095ab7f
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
WORK=$(mktemp -d "$HOME/.cache/pr502rec.XXXXXX")
chmod 755 "$WORK"
OUT=$WORK/out
mkdir -p "$OUT"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# c <expect-rc> <name> <dir> <target-cache> <cargo args...>: cargo in the throwaway
# container; output also saved to $OUT/<name>.txt; third-party "Compiling" lines dropped
c() { local want=$1 name=$2 d=$3 t=$4; shift 4
  printf '$ [container %s, target %s] cargo' "${d##*/}" "$t"; printf ' %q' "$@"; printf '\n'
  "$RUNNER" "$d" "$t" "$@" 2>&1 | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )' | tee "$OUT/$name.txt"
  rc=${PIPESTATUS[0]}; echo "# exit=$rc (expected $want)"
  [ "$rc" = "$want" ] || FAILS=$((FAILS + 1)); return 0; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
result() { grep -E '^test result:' "$OUT/$1.txt" | tail -1; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_5133 PR #502 review run start $(date -u +%FT%TZ)"
for f in review-run.sh red-tree.sh l1v2-cargo.sh mutate.py genesis_gate_probe.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
live before
echo "== 1. anonymous upstream clone"
cd "$WORK" || exit 2
x git clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git fetch -q origin pull/502/head:pr502
echo "# pr502 head=$(git rev-parse pr502) expected=$HEAD_SHA match=$([ "$(git rev-parse pr502)" = "$HEAD_SHA" ] && echo yes || echo NO)"
echo "# merge-base(origin/main, pr502)=$(git merge-base origin/main pr502) expected base=$BASE_SHA match=$([ "$(git merge-base origin/main pr502)" = "$BASE_SHA" ] && echo yes || echo NO)"
echo "# origin/main=$(git rev-parse origin/main)"
x git log --format='%H parent=%P %s' "$BASE_SHA..$HEAD_SHA"
x git diff --name-status "$BASE_SHA" "$HEAD_SHA"
x git diff --numstat "$BASE_SHA" "$HEAD_SHA"
x git worktree add -q --detach "$WORK/merge" origin/main
x git -C "$WORK/merge" -c user.name=review -c user.email=review@invalid merge --no-commit --no-ff -q "$HEAD_SHA"
echo "# trial merge into origin/main: staged files $(git -C "$WORK/merge" diff --cached --name-only | wc -l), unmerged paths $(git -C "$WORK/merge" diff --name-only --diff-filter=U | wc -l)"
x git -C "$WORK/merge" merge --abort
x git worktree remove --force "$WORK/merge"
x git worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git worktree add -q --detach "$WORK/head" "$HEAD_SHA"
for rev in base head; do
  echo "== 2. $rev: build + suites ($(git -C "$WORK/$rev" rev-parse HEAD))"
  tgt=pr502-rec-$rev
  rm -rf "${HOME:?}/.cache/$tgt" && mkdir -p "$HOME/.cache/$tgt"
  echo "# target cache $tgt: empty ($(find "$HOME/.cache/$tgt" -mindepth 1 | wc -l) entries)"
  c 0 "$rev-version" "$WORK/$rev" "$tgt" --version
  x docker run --rm --user "$(id -u):$(id -g)" -e RUSTUP_HOME=/rustup -v "$HOME/.cache/l1v2-rustup:/rustup:ro" rust:1.95.0-bookworm rustc --version
  c 0 "$rev-build" "$WORK/$rev" "$tgt" build --locked -p postfiat-node --bin postfiat-node
  x sha256sum "$HOME/.cache/$tgt/debug/postfiat-node"
  c 0 "$rev-recovery" "$WORK/$rev" "$tgt" test --locked -p postfiat-execution --lib owned_transfer_recovery_tests
  c 0 "$rev-fastlane" "$WORK/$rev" "$tgt" test --locked -p postfiat-execution --lib fastlane_primary::tests
  c 0 "$rev-node" "$WORK/$rev" "$tgt" test --locked -p postfiat-node --lib -- governance_amendment_replay_tests governance_bft_quorum train_a_review_tests
  c 0 "$rev-cobalt" "$WORK/$rev" "$tgt" test --locked -p postfiat-consensus-cobalt --lib
  for s in recovery fastlane node cobalt; do echo "# $rev $s: $(result "$rev-$s")"; done
done
echo "== 2c. counts"
check "head recovery suite has the 9 reveal_retention tests, all ok" \
  test "$(grep -c '^test .*reveal_retention::.* \.\.\. ok$' "$OUT/head-recovery.txt")" = 9
check "base recovery suite has no reveal_retention tests" \
  test "$(grep -c 'reveal_retention' "$OUT/base-recovery.txt")" = 0
check "head recovery = base recovery + 9 tests" \
  test "$(result head-recovery | awk '{print $4}')" = "$(( $(result base-recovery | awk '{print $4}') + 9 ))"
for s in fastlane node cobalt; do
  check "$s: same passed count on base and head, 0 failed" \
    test "$(result base-$s | awk '{print $4, $6}')" = "$(result head-$s | awk '{print $4, $6}')"
done
echo "== 3. red tree: the PR's tests against base production code"
x git worktree add -q --detach "$WORK/red" "$BASE_SHA"
tgt=pr502-rec-red
rm -rf "${HOME:?}/.cache/$tgt" && mkdir -p "$HOME/.cache/$tgt"
echo "# target cache $tgt: empty ($(find "$HOME/.cache/$tgt" -mindepth 1 | wc -l) entries)"
x bash "$HERE/red-tree.sh" tests-only "$WORK/red" "$WORK/l1v2" "$HEAD_SHA"
c 101 red-a "$WORK/red" "$tgt" test --locked -p postfiat-execution --lib reveal_retention
check "3a fails at compile time (missing PR API), no test ran" \
  bash -c "grep -q '^error\[E' '$OUT/red-a.txt' && ! grep -q '^test result:' '$OUT/red-a.txt'"
x bash "$HERE/red-tree.sh" plumbing "$WORK/red" "$WORK/l1v2" "$HEAD_SHA"
RED=$(git -C "$WORK/red" rev-parse HEAD)
echo "# red tree commit $RED parent=$(git -C "$WORK/red" rev-parse HEAD^) (local only, never pushed)"
x git -C "$WORK/red" diff --name-status "$BASE_SHA" "$RED"
x git -C "$WORK/red" diff "$BASE_SHA" "$RED" -- crates/execution/src/fastpay_recovery_v2_tests.rs crates/execution/src/owned_transfer_recovery.rs
x git -C "$WORK/red" diff --stat "$HEAD_SHA" "$RED" -- crates/execution/src/fastpay_reveal_pruning_tests.rs crates/execution/src/fastpay_recovery_v2_tests.rs crates/execution/src/nft_escrow_asset_execution.rs
c 101 red-b "$WORK/red" "$tgt" test --locked -p postfiat-execution --lib reveal_retention
echo "# red 3b: $(result red-b)"
x grep -E '^test .*reveal_retention::.* \.\.\. (ok|FAILED)$' "$OUT/red-b.txt"
x grep -E -A3 'panicked at' "$OUT/red-b.txt"
check "3b compiled (no error[E)" bash -c "! grep -q '^error\[E' '$OUT/red-b.txt'"
check "3b: 7 failed, 2 passed" test "$(result red-b | awk '{print $4, $6}')" = "2 7"
check "3b: every failure panicked at an assertion in fastpay_reveal_pruning_tests.rs" \
  test "$(grep -c 'panicked at crates/execution/src/fastpay_reveal_pruning_tests.rs' "$OUT/red-b.txt")" = 7
check "3b: the 2 passing tests are the no-cleanup/atomicity tests" bash -c \
  "grep -E '^test .* \.\.\. ok$' '$OUT/red-b.txt' | grep -oE '[a-z_]+ \.\.\. ok$' | sort | tr '\n' ' ' | grep -qx 'failed_reveal_does_not_commit_cleanup ... ok live_reveals_at_full_capacity_are_preserved_and_refusal_is_atomic ... ok '"
echo "== 4. genesis probe on head (scratch test, removed afterwards)"
x install -D -m 644 "$HERE/genesis_gate_probe.rs" "$WORK/head/crates/types/tests/genesis_gate_probe.rs"
c 0 genesis "$WORK/head" pr502-rec-head test --locked -p postfiat-types --test genesis_gate_probe -- --nocapture
x rm "$WORK/head/crates/types/tests/genesis_gate_probe.rs"
rmdir "$WORK/head/crates/types/tests" 2>/dev/null
# shellcheck disable=SC2016  # literal backticks of the serde message
check "genesis naming the gate is refused as an unknown field" \
  grep -q 'unknown field `fastpay_reveal_pruning_v1_activation_height`' "$OUT/genesis.txt"
check "head worktree clean after the probe" test -z "$(git -C "$WORK/head" status --short)"
echo "== 5. mutation probe on head (pruning logic + gate)"
printf '$ python3 -u mutate.py %s pr502-rec-head %s\n' "$WORK/head" "$RUNNER"
python3 -u "$HERE/mutate.py" "$WORK/head" pr502-rec-head "$RUNNER" | tee "$OUT/mutants.txt"
rc=${PIPESTATUS[0]}; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
check "mutation probe: baseline PASS, no harness failure, worktree restored" \
  bash -c "grep -q '^BASELINE .* -> PASS' '$OUT/mutants.txt' && grep -qE '^RESULT .* harness_fail=0 worktree_restored=yes' '$OUT/mutants.txt'"
echo "== 6. live nodes after"
live after
echo "# leftover rust containers: $(docker ps -q --filter ancestor=rust:1.95.0-bookworm | wc -l)"
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr502-rec-base" "${HOME:?}/.cache/pr502-rec-head" "${HOME:?}/.cache/pr502-rec-red"
echo "# task_5133 PR #502 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
