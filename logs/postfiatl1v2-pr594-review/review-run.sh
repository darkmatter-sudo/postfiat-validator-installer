#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #594 (testnet-config-bundle: runbook setup
# that leaves a validator able to start, fixes #589, head 4f76730) against base 7cccb4c.
#   1. anonymous clone; head and base pinned; PR state read anonymously; changed-file list
#   2. debug postfiat-node built at base and at head in EMPTY target dirs in throwaway
#      rust:1.95.0-bookworm containers (l1v2-cargo.sh); the PR changes no Rust, so both must match
#   3. scripts/test-testnet-config-bundle, --network none: GREEN = head tree + head binary,
#      RED = base + only the PR's test file, with the base binary (native MAC-mismatch failure)
#   4. matrix.py (expected results declared in its EXPECT table) at head and at base: 2/12/25
#      validators, verbatim runbook block for validator-0 and validator-1 with state_root/genesis
#      comparisons, pftmac1 trailer edge cases through the generator's own copy_public_artifact()
#      plus native migrate, untouched-file byte identity, manifest re-derivation, tamper control
#   5. live-node guard: postfiatd (validator) and postfiatd-sentry are only read
#      (docker inspect, pft-integrity verify) before and after; no exec, stop or restart
# Tests run in pft-l1v2-repro:305 = rust:1.95.0-bookworm + `apt-get install jq` (the generator needs jq).
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
export TZ=UTC  # commit dates below print in UTC (%cd with iso-strict-local)
HEAD_SHA=4f7673018730ee13d576883dba60c19e9627a439
BASE_SHA=7cccb4cc23ec222129bb63258c6141e85f767807
TEST=scripts/test-testnet-config-bundle
GEN=scripts/testnet-config-bundle
IMG=pft-l1v2-repro:305
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr594rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
TH=pr594-rec-head-$STAMP; TB=pr594-rec-base-$STAMP
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry" </dev/null
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify" </dev/null
}
build() { # build <label> <tree> <target>
  local label=$1 tree=$2 tgt=$3 t0; t0=$(date +%s)
  echo "\$ l1v2-cargo.sh $tree $tgt build --locked -p postfiat-node --bin postfiat-node"
  "$HERE/l1v2-cargo.sh" "$WORK/$tree" "$tgt" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
    | grep -vP '^ +(Compiling (?!postfiat-node)|Downloaded |Downloading )' | tee "$WORK/build-$label.txt"
  local rc=${PIPESTATUS[0]}; echo "# $label exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
}
box() { # box <tree> <target> <cmd...>: throwaway --network none container, tree read-only, 1200 s cap
  local tree=$1 tgt=$2; shift 2
  docker run --rm --network none --cpus 2 --memory 3g --memory-swap 3g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -v "$WORK:$WORK:ro" -v "$HOME/.cache/$tgt/debug:/pfbin:ro" -v "$HERE:/h:ro" -w "$WORK/$tree" "$IMG" \
    timeout -k 10 1200 "$@"; }

echo "# task_bda7 PR #594 review run start $(date -u +%FT%TZ)"
for f in review-run.sh matrix.py l1v2-cargo.sh; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
x docker image inspect -f '{{.Id}}' "$IMG" rust:1.95.0-bookworm
echo "\$ docker history --no-trunc --format '{{.CreatedBy}}' $IMG  (newest layer only)"
docker history --no-trunc --format '{{.CreatedBy}}' "$IMG" > "$WORK/img.txt"; rc=$?; sed -n 1p "$WORK/img.txt"; echo "# exit=$rc"
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned before: postfiatd $L1"
echo "# pinned before: postfiatd-sentry $L2"

echo "## 1. anonymous clone, pins, PR state, changed files"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/594/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = base $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/594 > "$WORK/pr.json"
echo "# anonymous api.github.com/repos/postfiatorg/postfiatl1v2/pulls/594:"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("PR", d["number"], "state="+d["state"], "merged="+str(d["merged"]), "head="+d["head"]["sha"], "base_ref="+d["base"]["ref"], "updated="+d["updated_at"])' "$WORK/pr.json"
check "PR #594 still open, not merged, head unchanged" grep -q "\"sha\": \"$HEAD_SHA\"" <(python3 -I -m json.tool "$WORK/pr.json")
x git -C "$WORK/src" log -1 --date=iso-strict-local --format='%H %cd %s' "$HEAD_SHA"
x git -C "$WORK/src" log -1 --format='%H %s' origin/main
echo "\$ git diff --name-status $BASE_SHA $HEAD_SHA"
git -C "$WORK/src" diff --name-status "$BASE_SHA" "$HEAD_SHA" | tee "$WORK/changed.txt"
check "changed files = M $GEN, M $TEST" [ "$(cat "$WORK/changed.txt")" = "$(printf 'M\t%s\nM\t%s' "$TEST" "$GEN")" ]
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "no file outside scripts/ changed (no Rust)" git -C "$WORK/src" diff --quiet "$BASE_SHA" "$HEAD_SHA" -- . ':!scripts'
echo "# files under the two changed scripts that main changed since base (if any):"
x git -C "$WORK/src" diff --stat "$BASE_SHA" origin/main -- "$GEN" "$TEST" scripts/testnet-local-harness
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
echo "# RED tree = base $BASE_SHA + only the PR's test file copied from head"
x cp "$WORK/head/$TEST" "$WORK/red/$TEST"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" diff --numstat
x git -C "$WORK/red" hash-object "$TEST"
x git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST" "$BASE_SHA:$TEST"
check "RED test file blob = head blob" [ "$(git -C "$WORK/red" hash-object "$TEST")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST")" ]
check "RED tree differs from base only in $TEST" [ "$(git -C "$WORK/red" status --short)" = " M $TEST" ]

echo "## 2. builds: debug postfiat-node at base and head (empty target dirs)"
check "target dirs are new" [ ! -e "$HOME/.cache/$TH" ] && [ ! -e "$HOME/.cache/$TB" ]
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version'
build base base "$TB"
build head head "$TH"
for t in "$TB" "$TH"; do
  ( cd "$HOME/.cache/$t" && sha256sum debug/postfiat-node | sed "s|^|# sha256 $t |" )
done
check "head and base binaries are byte-identical (the PR changes no Rust)" \
  [ "$(sha256sum < "$HOME/.cache/$TH/debug/postfiat-node")" = "$(sha256sum < "$HOME/.cache/$TB/debug/postfiat-node")" ]
[ "$FAILS" = 0 ] || { echo "# stop: fails=$FAILS before the tests"; rm -rf "$HOME/.cache/$TH" "$HOME/.cache/$TB" "$WORK"; exit 1; }

echo "## 3. upstream $TEST, --network none"
echo "# GREEN: head tree, head binary"
echo "\$ box head $TH env POSTFIAT_NODE_BIN=/pfbin/postfiat-node python3 $TEST"
box head "$TH" env POSTFIAT_NODE_BIN=/pfbin/postfiat-node python3 "$TEST" > "$WORK/green.txt" 2>&1; rc=$?
sed "s|$WORK|\$W|g" "$WORK/green.txt"; echo "# exit=$rc"
green_ok() { [ "$1" = 0 ] && grep -qx 'ok: runbook per-validator block (validator-1 of 2): untagged public state, migrate, status, run, verify-state' "$WORK/green.txt" \
  && grep -q '^ok: 12 validators' "$WORK/green.txt" && grep -q '^ok: 25 validators' "$WORK/green.txt" && ! grep -q '^FAIL' "$WORK/green.txt"; }
check "GREEN: exit 0, runbook check ok, 12 and 25 ok, no FAIL" green_ok "$rc"
echo "# RED: base + the PR's test file, base binary"
echo "\$ box red $TB env POSTFIAT_NODE_BIN=/pfbin/postfiat-node python3 $TEST"
box red "$TB" env POSTFIAT_NODE_BIN=/pfbin/postfiat-node python3 "$TEST" > "$WORK/red.txt" 2>&1; rc=$?
sed "s|$WORK|\$W|g" "$WORK/red.txt"; echo "# exit=$rc (expected 1)"
# shellcheck disable=SC2016  # the backticks are literal text in the node's error message
red_ok() { [ "$1" = 1 ] && [ "$(grep -c '^FAIL' "$WORK/red.txt")" = 1 ] \
  && grep -qP '^FAIL: runbook: per-validator block exited 1: error: status failed: integrity MAC mismatch in genesis `/tmp/pf-bundle-runbook-[^/]+/remote/validator-1/genesis.json`; refusing to load possibly tampered state$' "$WORK/red.txt" \
  && grep -q '^ok: 12 validators' "$WORK/red.txt" && grep -q '^ok: 25 validators' "$WORK/red.txt"; }
check "RED: exit 1, only the runbook check fails, by the native integrity-MAC mismatch; 12/25 still ok" red_ok "$rc"

echo "## 4. expected-result matrix (matrix.py EXPECT table), throwaway --network none containers"
x sed -n '/^EXPECT = {/,/^}/p' "$HERE/matrix.py"
for rev in head base; do
  t=$TH; [ $rev = base ] && t=$TB
  echo "### matrix $rev"
  echo "\$ box $rev $t bash -c 'mkdir /tmp/mx && python3 -u /h/matrix.py $rev . /pfbin/postfiat-node /tmp/mx'"
  box "$rev" "$t" bash -c "mkdir /tmp/mx && python3 -u /h/matrix.py $rev . /pfbin/postfiat-node /tmp/mx" > "$WORK/mx-$rev.txt" 2>&1; rc=$?
  sed "s|$WORK|\$W|g" "$WORK/mx-$rev.txt"; echo "# exit=$rc"
  check "matrix $rev: exit 0, every case as declared" [ "$rc" = 0 ]
  check "matrix $rev: summary line unexpected=0 missing=0" grep -qP "^MATRIX rev=$rev cases=\d+ unexpected=0 missing=0$" "$WORK/mx-$rev.txt"
done
check "matrix head ran 20 cases, base 6" [ "$(grep -c '^CASE' "$WORK/mx-head.txt") $(grep -c '^CASE' "$WORK/mx-base.txt")" = "20 6" ]
echo "# CASE summary"
grep -h '^CASE' "$WORK/mx-head.txt" | sed 's/^/head /' | cut -c1-120
grep -h '^CASE' "$WORK/mx-base.txt" | sed 's/^/base /' | cut -c1-120

echo "## 5. cleanup + live-node guard"
x rm -rf "$HOME/.cache/$TH" "$HOME/.cache/$TB"
x git -C "$WORK/src" worktree prune
rm -rf "$WORK"; echo "# removed run scratch (clone, worktrees)"
live after
A1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
A2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null)
echo "# pinned after: postfiatd $A1"
echo "# pinned after: postfiatd-sentry $A2"
check "postfiatd: same container id, StartedAt and RestartCount before/after" [ "$L1" = "$A1" ]
check "postfiatd-sentry: same container id, StartedAt and RestartCount before/after" [ "$L2" = "$A2" ]
echo "# task_bda7 PR #594 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
