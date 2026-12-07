#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #583 (testnet-validator-doctor:
# ask the node for the last committed block, head e0fcf00) against base 044fc97:
#   1. anonymous clone; PR head and merge-base pinned; the PR touches no Rust
#   2. postfiat-node built at head in an EMPTY target dir in a throwaway
#      rust:1.95.0-bookworm container (l1v2-cargo.sh)
#   3. the PR's test file, --network none: GREEN at head, RED on the base script
#      (base tree + only the new test file, derivation printed)
#   4. matrix.sh in a throwaway --network none container: base and head doctor on
#      8 data-dir states of a throwaway devnet + 5 node-binary controls, each graded
#      against ground truth (truth.py: node rpc, node status, plain file read) and
#      the expectation table matrix.tsv written before the run
#   5. live-node guard: postfiatd (validator) and postfiatd-sentry are only read
#      (docker inspect, pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh <out-dir>   (prints to stdout; the caller tees it to a log)
#        DRY_PREBUILT=<target-cache-name> review-run.sh <out-dir>   dry run: reuse a dev binary, skip the build
set -uo pipefail
HEAD_SHA=e0fcf00972a1e438449a33f5cd746632e2daa006
BASE_SHA=044fc97918d8f4e367bbf77842b88c88ecd253ef
TEST=python/tests/test_validator_doctor_latest_block.py
HERE=$(cd "$(dirname "$0")" && pwd)
PUB=${1:?out dir}
WORK=$(mktemp -d "$HOME/.cache/pr583rec.XXXXXX"); chmod 755 "$WORK"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
TGT=pr583-rec-head-$STAMP; C=pr583-rec-$STAMP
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
echo "# task_3fd9 PR #583 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh devnet.sh matrix.sh matrix.tsv truth.py grade.py stubnode.sh; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")
echo "# pinned before: postfiatd $L1"
echo "# pinned before: postfiatd-sentry $L2"

echo "## 1. anonymous clone, pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/583/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
x git -C "$WORK/src" log -1 --format='%H %s' "$HEAD_SHA"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"
check "PR changes no Rust or Cargo file (one node binary serves both revisions)" \
  [ -z "$(git -C "$WORK/src" diff --name-only "$BASE_SHA" "$HEAD_SHA" -- crates Cargo.toml Cargo.lock)" ]
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git -C "$WORK/src" worktree add -q --detach "$WORK/red" "$BASE_SHA"
echo "# RED tree = base $BASE_SHA + only the PR's new test file copied from head"
x cp "$WORK/head/$TEST" "$WORK/red/$TEST"
x git -C "$WORK/red" status --short
x git -C "$WORK/red" hash-object "$TEST"
x git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST"
check "RED test file blob = head blob" [ "$(git -C "$WORK/red" hash-object "$TEST")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$TEST")" ]
check "RED script = base script (scripts/testnet-validator-doctor unchanged in RED)" \
  [ "$(git -C "$WORK/red" hash-object scripts/testnet-validator-doctor)" = "$(git -C "$WORK/src" rev-parse "$BASE_SHA:scripts/testnet-validator-doctor")" ]
x git -C "$WORK/src" rev-parse "$BASE_SHA:scripts/testnet-validator-doctor" "$HEAD_SHA:scripts/testnet-validator-doctor"

echo "## 2. build postfiat-node at head (empty target dir $TGT)"
if [ -n "${DRY_PREBUILT:-}" ]; then
  TGT=$DRY_PREBUILT; echo "# DRY RUN: reusing $TGT, no build"
else
check "target dir is new" [ ! -e "$HOME/.cache/$TGT" ]
x docker run --rm rust:1.95.0-bookworm sh -c 'rustc --version; cargo --version; python3 --version; git --version'
t0=$(date +%s)
printf '$ %q %q %q build --locked -p postfiat-node --bin postfiat-node\n' "$HERE/l1v2-cargo.sh" "$WORK/head" "$TGT"
"$HERE/l1v2-cargo.sh" "$WORK/head" "$TGT" build --locked -p postfiat-node --bin postfiat-node 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )'
rc=${PIPESTATUS[0]}; echo "# head cargo build exit=$rc build_seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
fi
echo "# head binary sha256 $(sha256sum "$HOME/.cache/$TGT/debug/postfiat-node" | cut -c1-64)"
[ "$FAILS" = 0 ] || { echo "# stop: fails=$FAILS before the tests"; rm -rf "$HOME/.cache/$TGT" "$WORK"; exit 1; }

echo "## 3. the PR's test file, --network none (rust:1.95.0-bookworm: python3 + git, stdlib only)"
PY() { docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$WORK/$1:/src:ro" -w /src rust:1.95.0-bookworm python3 -m unittest -v "$TEST"; }
echo "# GREEN: head tree"
printf '$ docker run --rm --network none ... -v head:/src:ro rust:1.95.0-bookworm python3 -m unittest -v %s\n' "$TEST"
PY head > "$WORK/green.txt" 2>&1; rc=$?; cat "$WORK/green.txt"; echo "# exit=$rc"
green_ok() { [ "$1" = 0 ] && grep -q '^Ran 5 tests' "$WORK/green.txt" && grep -qx 'OK' "$WORK/green.txt"; }
check "GREEN: exit 0, Ran 5 tests, OK" green_ok "$rc"
echo "# RED: base script + the new test file"
printf '$ docker run --rm --network none ... -v red:/src:ro rust:1.95.0-bookworm python3 -m unittest -v %s\n' "$TEST"
PY red > "$WORK/red.txt" 2>&1; rc=$?; cat "$WORK/red.txt"; echo "# exit=$rc (expected 1)"
red_ok() { [ "$1" = 1 ] && grep -q '^Ran 5 tests' "$WORK/red.txt" && grep -qx 'FAILED (failures=5)' "$WORK/red.txt"; }
check "RED: exit 1, Ran 5 tests, FAILED (failures=5), no errors" red_ok "$rc"
echo "# RED failure reasons (one AssertionError per test):"
grep -E '^(FAIL:|AssertionError)' "$WORK/red.txt"

echo "## 4. base/head behaviour matrix in a throwaway --network none container"
mkdir -p "$WORK/w"; chmod 777 "$WORK/w"
x docker run -d --init --name "$C" --network none --cpus 2 --memory 2g --memory-swap 2g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 -v "$HERE:/h:ro" -v "$WORK/head:/src:ro" -v "$WORK/base:/base:ro" \
  -v "$HOME/.cache/$TGT/debug:/pfbin:ro" -v "$WORK/w:/w" -w /w rust:1.95.0-bookworm sleep 14400
x docker exec "$C" /h/matrix.sh
x docker rm -f "$C"

echo "## 5. live guard + publish"
live after
check "postfiatd Id/StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry Id/StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]
mkdir -p "$PUB/truth" "$PUB/latest"
cp "$WORK/w/truth/"*.json "$PUB/truth/"
for f in "$WORK/w/out/"*.json; do
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(json.dumps(r["validators"][0]["latest_committed_block"], indent=1, sort_keys=True))' "$f" \
    > "$PUB/latest/$(basename "$f")"
done
check "no key material or host paths in published truth/latest" \
  [ -z "$(grep -rlE "secret|private_key|seed_hex|/home/|$(id -un)" "$PUB/truth" "$PUB/latest" 2>/dev/null)" ]
( cd "$PUB" && find truth latest -type f | sort | xargs sha256sum )
echo "# cleanup: target dir and scratch (throwaway devnet keys) removed"
[ -n "${DRY_PREBUILT:-}" ] || rm -rf "$HOME/.cache/$TGT"
rm -rf "$WORK"
echo "# task_3fd9 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
