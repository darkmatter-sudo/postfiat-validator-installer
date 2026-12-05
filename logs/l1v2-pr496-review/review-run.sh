#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #496 (resume certified ledger
# history sync from a durable checkpoint), Rust node side: base bcf8c08 vs head be321eb.
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins;
#      trial merge of the head into current main (no commit, scratch worktree)
#   2. per revision (base, head), each in its own EMPTY target dir, in a throwaway
#      rust:1.95.0-bookworm container (l1v2-cargo.sh: --rm, --cpus 2, --memory 4g,
#      debuginfo 0): toolchain, build postfiat-node, sha256 of the binary, the PR's
#      `cargo test --locked -p postfiat-node --bin postfiat-node rpc_catch_up`;
#      `cargo fmt --all -- --check` on head
#   3. the PR's scripts/test-ledger-history-resume.py on the head binary (throwaway
#      container, --network none); block hashes / state roots compared with the PR table
#   4. edge.py: concurrent writers, wrong metadata, malformed, ahead-of-tip, hash
#      mismatch, read-only storage, flag combinations (head; base for the absent flag)
#   5. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=be321eb45b344eecad5548bf1d047d34bfb63c3d
BASE_SHA=bcf8c08f92b8741138270a51a19ac7df96d31ba0
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
WORK=$(mktemp -d "$HOME/.cache/pr496rec.XXXXXX")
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
# py <name> <src-dir> <args...>: python3 in the same image, no network, read-only binaries
py() { local name=$1 src=$2; shift 2
  printf '$ [container %s, --network none] python3' "${src##*/}"; printf ' %q' "$@"; printf '\n'
  docker run --rm --network none --cpus 2 --memory 2g --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e PYTHONPATH=/src/python -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$src:/src:ro" -v "$HERE:/h:ro" -v "$HOME/.cache/pr496-rec-head/debug:/head:ro" \
    -v "$HOME/.cache/pr496-rec-base/debug:/base:ro" -w /tmp rust:1.95.0-bookworm python3 "$@" 2>&1 | tee "$OUT/$name.txt"
  rc=${PIPESTATUS[0]}; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1)); return 0; }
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
echo "# task_8869 PR #496 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh edge.py compare.py pr-table.txt; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
echo "== 1. anonymous upstream clone"
cd "$WORK" || exit 2
x git clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git fetch -q origin pull/496/head:pr496
echo "# pr496 head=$(git rev-parse pr496) expected=$HEAD_SHA match=$([ "$(git rev-parse pr496)" = "$HEAD_SHA" ] && echo yes || echo NO)"
echo "# merge-base(origin/main, pr496)=$(git merge-base origin/main pr496) expected base=$BASE_SHA match=$([ "$(git merge-base origin/main pr496)" = "$BASE_SHA" ] && echo yes || echo NO)"
echo "# origin/main=$(git rev-parse origin/main)"
x git log --format='%H parent=%P %s' "$BASE_SHA..$HEAD_SHA"
x git diff --numstat "$BASE_SHA" "$HEAD_SHA"
x git worktree add -q --detach "$WORK/merge" origin/main
x git -C "$WORK/merge" -c user.name=review -c user.email=review@invalid merge --no-commit --no-ff -q "$HEAD_SHA"
echo "# trial merge into origin/main: staged files $(git -C "$WORK/merge" diff --cached --name-only | wc -l), unmerged paths $(git -C "$WORK/merge" diff --name-only --diff-filter=U | wc -l)"
x git -C "$WORK/merge" merge --abort
x git worktree remove --force "$WORK/merge"
x git worktree add -q --detach "$WORK/base" "$BASE_SHA"
x git worktree add -q --detach "$WORK/head" "$HEAD_SHA"
for rev in base head; do
  echo "== 2. $rev: build + rpc_catch_up tests ($(git -C "$WORK/$rev" rev-parse HEAD))"
  tgt=pr496-rec-$rev
  rm -rf "${HOME:?}/.cache/$tgt" && mkdir -p "$HOME/.cache/$tgt"
  echo "# target cache $tgt: empty ($(find "$HOME/.cache/$tgt" -mindepth 1 | wc -l) entries)"
  c 0 "$rev-version" "$WORK/$rev" "$tgt" --version
  x docker run --rm --user "$(id -u):$(id -g)" -e RUSTUP_HOME=/rustup -v "$HOME/.cache/l1v2-rustup:/rustup:ro" -v "$WORK/$rev:/src:ro" -w /src rust:1.95.0-bookworm rustc --version
  c 0 "$rev-build" "$WORK/$rev" "$tgt" build --locked -p postfiat-node --bin postfiat-node
  x sha256sum "$HOME/.cache/$tgt/debug/postfiat-node"
  c 0 "$rev-catchup" "$WORK/$rev" "$tgt" test --locked -p postfiat-node --bin postfiat-node rpc_catch_up
  echo "# $rev rpc_catch_up: $(result "$rev-catchup")"
done
c 0 head-fmt "$WORK/head" pr496-rec-head fmt --all -- --check
echo "== 2c. counts"
check "base and head rpc_catch_up: same passed count, 0 failed, >0 tests" bash -c \
  "test \"\$(grep -E '^test result:' '$OUT/base-catchup.txt' | tail -1 | awk '{print \$4, \$6}')\" = \"\$(grep -E '^test result:' '$OUT/head-catchup.txt' | tail -1 | awk '{print \$4, \$6}')\" && grep -E '^test result:' '$OUT/head-catchup.txt' | tail -1 | grep -qE 'ok\. [1-9][0-9]* passed; 0 failed'"
x grep -E '^test .* \.\.\. (ok|FAILED|ignored)$' "$OUT/head-catchup.txt"
# rustfmt.toml sets nightly-only options; stable rustfmt warns about each one, so count only diffs
echo "# head fmt: $(grep -c "^Warning: can't set" "$OUT/head-fmt.txt") nightly-only-option warnings, $(grep -c '^Diff in' "$OUT/head-fmt.txt") diffs"
check "head cargo fmt --check reported no diff" bash -c "! grep -q '^Diff in' '$OUT/head-fmt.txt'"
echo "== 3. the PR's replay script on head"
# the script's imports need PYTHONPATH, so -P -s here instead of -I (still in the throwaway container)
for n in 1 2; do
  py "replay$n" "$WORK/head" -P -s /src/scripts/test-ledger-history-resume.py --node /head/postfiat-node
  check "replay run $n printed boundary 1, 2 and 3 match lines" \
    test "$(grep -c '^boundary=[123] Rust records and state root match; restarted SDK sequence matches$' "$OUT/replay$n.txt")" = 3
done
x python3 -I "$HERE/compare.py" "$OUT/replay1.txt" "$OUT/replay2.txt" "$HERE/pr-table.txt" | tee "$OUT/compare.txt"
check "each replay run produced 4 baseline (height, hash, root) entries" grep -q '^COMPARE heights=4 ' "$OUT/compare.txt"
echo "== 4. edge cases on a throwaway devnet (head; base only for the absent flag)"
py edge "$WORK/head" -I /h/edge.py --node /head/postfiat-node --base-node /base/postfiat-node
check "edge.py: every case matched its expectation" grep -qE '^RESULT edge cases: ([0-9]+)/\1 matched' "$OUT/edge.txt"
echo "== 5. live nodes after"
live after
echo "# leftover rust containers: $(docker ps -q --filter ancestor=rust:1.95.0-bookworm | wc -l)"
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr496-rec-base" "${HOME:?}/.cache/pr496-rec-head"
echo "# task_8869 PR #496 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
