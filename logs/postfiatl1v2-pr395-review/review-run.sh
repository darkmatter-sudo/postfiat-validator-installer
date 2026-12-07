#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #395 (`upgrade --help` / `top --help`
# print help instead of running, #392; head 67526f7, base 3034615):
#   1. live-node guard (before): postfiatd container Id/StartedAt/RestartCount on the
#      validator and the sentry, read with docker inspect only; anonymous clone; pins
#   2. toolchain; rustfmt --check and clippy -D warnings (postfiat-node, all targets) at the head
#   3. scratch trees in a temp dir: base = 3034615 + head's crates/node/tests/upgrade_top_help.rs
#      (proven by git diff --numstat and blob hashes); first = a98959f (the PR's first commit)
#      + the same file; head = 67526f7 unchanged
#   4. build postfiat-node + the upgrade_top_help test binary for both trees, each in its
#      own EMPTY target dir (throwaway rust:1.95.0-bookworm container, l1v2-cargo.sh)
#   5. upgrade_top_help (5 tests): base red (the 4 help tests fail; the help-as-a-value guard
#      passes there by design), a98959f red on the help-as-a-value guard only, head 5/5 green; the PR's cited bin unit-test
#      filter (upgrade top help usage) at the head; every test run in a --network none container
#   6. cases.sh: 29 upgrade/top argv cases at both revisions against expected.tsv
#      (pre-written), each in a --network none container with a per-case temp tree
#   7. pinned-head file:line reads of the help scanner and the argument check
#   8. live-node guard (after) and cleanup (target dirs, scratch)
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=67526f72320671c82bd6a344dffedfbf1a2f312e
FIRST_SHA=a98959f5a4e7acc76b17f0e4660ec3063cfbcde5
GUARD=help_as_a_flag_value_is_a_value_not_a_help_request
BASE_SHA=30346158bc371fa807b5c5d1221277f37e69f9de
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr395rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
CARGO="$HERE/l1v2-cargo.sh"
TF=crates/node/tests/upgrade_top_help.rs
IMG=rust:1.95.0-bookworm
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
quiet() { grep -vP '^ +(Compiling (?!postfiat)|Checking (?!postfiat)|Downloaded |Downloading |Fresh )'; }
lines() { echo "# $1:$2 L$3-L$4"; git -C "$WORK/src" show "$1:$2" | awk -v a="$3" -v b="$4" 'NR>=a && NR<=b {printf "%6d  %s\n", NR, $0}'; }
live() {
  echo "# live node containers ($1): read-only docker inspect (no exec, stop or restart)"
  docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd | tee "$WORK/live-$1-validator.txt"
  ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null | tee "$WORK/live-$1-sentry.txt"
}
echo "# task_0b09 PR #395 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh cases.sh expected.tsv; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release

echo "## 1. live-node guard (before), clone, pins"
live before
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/395/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "base $BASE_SHA is on origin/main" git -C "$WORK/src" merge-base --is-ancestor "$BASE_SHA" origin/main
echo "# origin/main = $(git -C "$WORK/src" rev-parse origin/main); merge-base(head, base) = $(git -C "$WORK/src" merge-base "$HEAD_SHA" "$BASE_SHA")"
x git -C "$WORK/src" log --format='%h %s' "$(git -C "$WORK/src" merge-base "$HEAD_SHA" "$BASE_SHA")..$HEAD_SHA"
x git -C "$WORK/src" diff --stat "$(git -C "$WORK/src" merge-base "$HEAD_SHA" "$BASE_SHA")" "$HEAD_SHA"

echo "## 2. toolchain, rustfmt, clippy (head)"
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x docker run --rm -e RUSTUP_HOME=/rustup -v "$HOME/.cache/l1v2-rustup:/rustup:ro" "$IMG" rustc --version
for t in --version "fmt --version" "clippy --version"; do
  # shellcheck disable=SC2086
  x "$CARGO" "$WORK/head" "pr395-rec-$STAMP-head" $t
done
"$CARGO" "$WORK/head" "pr395-rec-$STAMP-head" fmt --all -- --check > "$WORK/fmt.txt" 2>&1; rc=$?
echo "\$ l1v2-cargo.sh HEAD fmt --all -- --check"
echo "# exit=$rc; 'Diff in' lines: $(grep -c '^Diff in' "$WORK/fmt.txt"); nightly-option warnings: $(grep -c '^Warning: can.t set' "$WORK/fmt.txt")"
check "rustfmt: no 'Diff in' at head" [ "$(grep -c '^Diff in' "$WORK/fmt.txt")" = 0 ]
t0=$(date +%s)
echo "\$ l1v2-cargo.sh HEAD clippy -j 1 --locked -p postfiat-node --all-targets -- -D warnings"
"$CARGO" "$WORK/head" "pr395-rec-$STAMP-head" clippy -j 1 --locked -p postfiat-node --all-targets -- -D warnings 2>&1 | quiet
rc=${PIPESTATUS[0]}; echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"
[ "$rc" = 0 ] || FAILS=$((FAILS + 1))

echo "## 3. scratch trees"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/first" "$FIRST_SHA"
for v in base first; do
  echo "\$ git show $HEAD_SHA:$TF > $v/$TF"
  git -C "$WORK/src" show "$HEAD_SHA:$TF" > "$WORK/$v/$TF"
done
for v in base first head; do
  echo "# $v tree vs its pin (git add -N; diff --numstat; status --short):"
  git -C "$WORK/$v" add -N .; git -C "$WORK/$v" diff --numstat; git -C "$WORK/$v" status --short
done
HB=$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TF"); CB=$(git -C "$WORK/base" hash-object "$TF"); CF=$(git -C "$WORK/first" hash-object "$TF")
echo "# blob of $TF: head $HB; base-tree copy $CB; first-tree copy $CF; at first (pin) $(git -C "$WORK/src" rev-parse "$FIRST_SHA:$TF")"
echo "# $TF at base: $(git -C "$WORK/src" cat-file -e "$BASE_SHA:$TF" 2>/dev/null && echo present || echo absent)"
check "base tree: copied test file == head blob" [ "$HB" = "$CB" ]
check "first tree: copied test file == head blob" [ "$HB" = "$CF" ]
check "base tree: the copy is the only change, pure addition (299/0)" [ "$(git -C "$WORK/base" diff --numstat)" = "$(printf '299\t0\t%s' "$TF")" ]
check "first tree: the copy is the only change, pure addition (119/0)" [ "$(git -C "$WORK/first" diff --numstat)" = "$(printf '119\t0\t%s' "$TF")" ]
check "head tree: no change" [ -z "$(git -C "$WORK/head" status --short)" ]

echo "## 4. builds (empty target dir per tree)"
for v in head base first; do
  t0=$(date +%s)
  echo "\$ l1v2-cargo.sh $v pr395-rec-$STAMP-$v test --locked -p postfiat-node --test upgrade_top_help --no-run"
  "$CARGO" "$WORK/$v" "pr395-rec-$STAMP-$v" test --locked -p postfiat-node --test upgrade_top_help --no-run 2>&1 | quiet | tee "$WORK/norun-$v.txt"
  rc=${PIPESTATUS[0]}; echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  exe=$(sed -n 's|.*Executable tests/upgrade_top_help.rs (/target/\(.*\))$|\1|p' "$WORK/norun-$v.txt")
  echo "$exe" > "$WORK/exe-$v.txt"
  echo "# $v postfiat-node sha256 $(sha256sum "$HOME/.cache/pr395-rec-$STAMP-$v/debug/postfiat-node" | cut -c1-64); test binary $exe sha256 $(sha256sum "$HOME/.cache/pr395-rec-$STAMP-$v/$exe" | cut -c1-64)"
done
t0=$(date +%s)
echo "\$ l1v2-cargo.sh head pr395-rec-$STAMP-head test --locked -p postfiat-node --bin postfiat-node --no-run"
"$CARGO" "$WORK/head" "pr395-rec-$STAMP-head" test --locked -p postfiat-node --bin postfiat-node --no-run 2>&1 | quiet | tee "$WORK/norun-unit.txt"
rc=${PIPESTATUS[0]}; echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
UEXE=$(sed -n 's|.*Executable unittests src/main.rs (/target/\(.*\))$|\1|p' "$WORK/norun-unit.txt")

# ntest LABEL REV EXPECT-RC EXE ARGS...: run a test binary of REV's target dir in a --network none container
ntest() {
  local label=$1 v=$2 want=$3 exe=$4; shift 4
  echo "## tests $label ($v, expect exit $want)"
  echo "\$ [container --network none, target dir read-only] /target/$exe $* --test-threads 1"
  timeout -k 10 1200 docker run --rm --network none --cpus 2 --memory 2g --memory-swap 2g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=512m \
    -v "$HOME/.cache/pr395-rec-$STAMP-$v:/target:ro" "$IMG" "/target/$exe" "$@" --test-threads 1 > "$WORK/t-$label.txt" 2>&1
  rc=$?
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$|^test result:|^running |panicked at|^    [a-z_]+$' "$WORK/t-$label.txt"
  grep -A3 'panicked at' "$WORK/t-$label.txt" | grep -vE 'panicked at|^--$|^note:' | cut -c1-200
  echo "# exit=$rc (expected $want)"
  [ "$rc" = "$want" ] || FAILS=$((FAILS + 1))
}
echo "## 5. tests"
ntest upgrade_top_help-base base 101 "$(cat "$WORK/exe-base.txt")"
ntest upgrade_top_help-head head 0 "$(cat "$WORK/exe-head.txt")"
ntest upgrade_top_help-first first 101 "$(cat "$WORK/exe-first.txt")"
check "base: 4 FAILED, all four help tests (not the guard)" [ "$(grep -E ' \.\.\. FAILED$' "$WORK/t-upgrade_top_help-base.txt" | grep -vc "$GUARD")" = 4 ]
check "base: the help-as-a-value guard passes (base already treats values as values)" grep -q "^test $GUARD ... ok$" "$WORK/t-upgrade_top_help-base.txt"
check "first (a98959f): the only FAILED test is the help-as-a-value guard" [ "$(grep -E ' \.\.\. FAILED$' "$WORK/t-upgrade_top_help-first.txt" | awk '{print $2}')" = "$GUARD" ]
check "head: 5 passed, 0 failed" grep -q '^test result: ok. 5 passed; 0 failed' "$WORK/t-upgrade_top_help-head.txt"
ntest unit-filter-head head 0 "$UEXE" upgrade top help usage
check "head unit filter: >0 passed, 0 failed" grep -qE '^test result: ok. [1-9][0-9]* passed; 0 failed' "$WORK/t-unit-filter-head.txt"

echo "## 6. argv cases (container --network none, per-case temp tree, loopback listener for top)"
x cat "$HERE/expected.tsv"
for v in base head; do
  echo "\$ [container --network none] cases.sh /pr/postfiat-node $v /h/expected.tsv"
  timeout -k 10 900 docker run --rm --network none --cpus 2 --memory 2g --memory-swap 2g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=256m \
    -v "$HOME/.cache/pr395-rec-$STAMP-$v/debug:/pr:ro" -v "$HERE:/h:ro" "$IMG" \
    bash /h/cases.sh /pr/postfiat-node "$v" /h/expected.tsv
  rc=$?; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
done

echo "## 7. pinned-head reads"
lines "$HEAD_SHA" crates/node/src/main_parts/cli_dispatch.rs 838 861
lines "$HEAD_SHA" crates/node/src/main_parts/cli_dispatch.rs 937 982
lines "$HEAD_SHA" crates/node/src/main_parts/cli_dispatch.rs 1019 1029
lines "$HEAD_SHA" crates/node/src/main_parts/cli_dispatch_parts/group_05.rs 3700 3706
lines "$BASE_SHA" crates/node/src/main_parts/cli_dispatch.rs 876 882

echo "## 8. live-node guard (after), cleanup"
live after
check "validator postfiatd: Id/StartedAt/RestartCount unchanged" cmp -s "$WORK/live-before-validator.txt" "$WORK/live-after-validator.txt"
check "sentry postfiatd: Id/StartedAt/RestartCount unchanged" cmp -s "$WORK/live-before-sentry.txt" "$WORK/live-after-sentry.txt"
rm -rf "$HOME/.cache/pr395-rec-$STAMP-head" "$HOME/.cache/pr395-rec-$STAMP-base" "$HOME/.cache/pr395-rec-$STAMP-first" "$WORK"
echo "# target dirs and scratch removed: $( [ ! -e "$WORK" ] && echo yes || echo no )"
echo "# task_0b09 PR #395 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
