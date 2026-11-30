#!/usr/bin/env bash
# Recorded fresh public clone of the PR branch for postfiatl1v2 #333 (PR #349):
# HEAD/base check, one-file diff, RED tree = base production code + the PR's
# test module (every PR hunk inside `mod tests` is a pure addition, so this is
# base + only the test-module hunks; checked by diff below), RED
# jsonl_ tests on that tree, GREEN jsonl_ tests at the PR head (3 repeats), the
# full postfiat-storage suite, cargo fmt --check and clippy -D warnings, all in a
# throwaway rust:1.95.0-bookworm container (--network none, --cpus 2, --memory 4g).
# Usage: fresh-clone.sh <expected-pr-head-sha>
set -uo pipefail
EXPECT=$1
BASE=f6fd31608933bd58c95a4b2d659e0c48d71531ca
LIB=crates/storage/src/lib.rs
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=$HERE/l1v2-cargo.sh
# RED and GREEN both mount at /src: separate, fresh target caches, or cargo's
# mtime fingerprint would reuse the RED test binary for GREEN
RED_CACHE=l1v2-target-333-red
GREEN_CACHE=l1v2-target-333-green
rm -rf "${HOME:?}/.cache/$RED_CACHE" "${HOME:?}/.cache/$GREEN_CACHE"
WORK=$(mktemp -d /tmp/l1v2-333.XXXXXX)
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; return $rc; }
# c <dir> <target-cache> <cmd...>: run in the throwaway container; drop only third-party "Compiling" lines
c() { local d=$1 t=$2; shift 2; printf '$ [container %s, target %s]' "$d" "$t"; printf ' %q' "$@"; printf '\n'
  "$RUNNER" "$d" "$t" "$@" 2>&1 | grep -vP '^ +Compiling (?!postfiat)'; rc=${PIPESTATUS[0]}; echo "# exit=$rc"; return "$rc"; }
TESTSEL=(cargo test --offline --locked -p postfiat-storage --lib jsonl_ -- --nocapture --test-threads 4)
echo "# l1v2-jsonl-head-race fresh public clone $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q --branch jsonl-head-race-333 https://github.com/darkmatter-sudo/postfiatl1v2.git l1v2
cd l1v2 || exit 2
x git remote add upstream https://github.com/postfiatorg/postfiatl1v2.git
x git fetch -q upstream main
HEAD_SHA=$(git rev-parse HEAD)
echo "# HEAD=$HEAD_SHA expected=$EXPECT match=$([ "$HEAD_SHA" = "$EXPECT" ] && echo yes || echo NO)"
x git merge-base --is-ancestor "$BASE" HEAD
x git log --format='%H parent=%P %ad %s' --date=iso "$BASE..HEAD"
x git diff --name-status "$BASE..HEAD"
x git diff --numstat "$BASE..HEAD"
echo "# hunks base..head (zero context)"
git diff -U0 "$BASE..HEAD" -- "$LIB" | grep '^@@'
TSTART=$(git show "$BASE:$LIB" | grep -n '^mod tests {' | cut -d: -f1)
HSTART=$(grep -n '^mod tests {' "$LIB" | cut -d: -f1)
echo "# mod tests line: base=$TSTART head=$HSTART"
echo "# reason-code occurrences in production code (above mod tests), base vs head"
for code in storage_legacy_jsonl_head_rollback storage_legacy_jsonl_head_busy 'unauthenticated partial JSONL suffix' 'unauthenticated trailing bytes'; do
  echo "#   '$code' base=$(git show "$BASE:$LIB" | head -n $((TSTART-1)) | grep -c "$code") head=$(head -n $((HSTART-1)) "$LIB" | grep -c "$code")"
done
echo "# deleted lines inside mod tests base..head: $(git diff -U0 "$BASE..HEAD" -- "$LIB" | awk -v t="$TSTART" '/^@@/{split($2,a,","); o=substr(a[1],2)+0} /^-[^-]/{if(o>=t)n++} END{print n+0}')"
echo "# --- container constraints (same runner flags as every cargo step below)"
# shellcheck disable=SC2016  # expanded inside the container
c . "$GREEN_CACHE" bash -c 'echo memory.max=$(cat /sys/fs/cgroup/memory.max) memory.swap.max=$(cat /sys/fs/cgroup/memory.swap.max) cpu.max="$(cat /sys/fs/cgroup/cpu.max)"; echo net_ifaces=$(ls /sys/class/net); echo uid=$(id -u); (exec 3<>/dev/tcp/github.com/443) 2>&1 | head -1 || true'
c . "$GREEN_CACHE" rustc --version
c . "$GREEN_CACHE" cargo --version
echo "# --- RED tree: base $BASE + only the test-module hunks (old start >= base 'mod tests {' line)"
x git worktree add -q --detach ../red "$BASE"
{ git show "$BASE:$LIB" | head -n $((TSTART-1)); tail -n +"$HSTART" "$LIB"; } > "../red/$LIB"
x git -C ../red diff --numstat
x git -C ../red diff --stat
echo "# RED diff hunks (zero context):"; git -C ../red diff -U0 | grep '^@@'
echo "# RED diff deletes 0 lines: $([ "$(git -C ../red diff | grep -c '^-[^-]')" = 0 ] && echo yes || echo NO)"
echo "# RED non-test part == base: $(cmp -s <(head -n $((TSTART-1)) "../red/$LIB") <(git show "$BASE:$LIB" | head -n $((TSTART-1))) && echo yes || echo NO)"
echo "# RED test module == PR head test module: $(cmp -s <(tail -n +"$TSTART" "../red/$LIB") <(tail -n +"$HSTART" "$LIB") && echo yes || echo NO)"
echo "# RED added lines == PR added lines inside mod tests: $(cmp -s <(git -C ../red diff -U0 | grep '^+[^+]') <(git diff -U0 "$BASE..HEAD" -- "$LIB" | awk -v t="$TSTART" '/^@@/{split($2,a,","); o=substr(a[1],2)+0} /^\+[^+]/{if(o>=t)print}') && echo yes || echo NO)"
echo "# RED tree sha256 $LIB: $(sha256sum < "../red/$LIB" | cut -d' ' -f1)"
c ../red "$RED_CACHE" "${TESTSEL[@]}"
echo "# --- GREEN: PR head, jsonl_ tests x3"
for i in 1 2 3; do echo "# green repeat $i"; c . "$GREEN_CACHE" "${TESTSEL[@]}"; done
echo "# --- full postfiat-storage suite at PR head (all targets incl. doc-tests)"
c . "$GREEN_CACHE" cargo test --offline --locked -p postfiat-storage
echo "# --- quality gates at PR head"
c . "$GREEN_CACHE" cargo fmt -p postfiat-storage --check
c . "$GREEN_CACHE" cargo clippy --offline --locked -p postfiat-storage --all-targets -- -D warnings
echo "# HEAD after runs $(git rev-parse HEAD) tree clean: $([ -z "$(git status --porcelain)" ] && echo yes || echo NO)"
echo "# done $(date -u +%FT%TZ)"
cd / && rm -rf "$WORK" "${HOME:?}/.cache/$RED_CACHE" "${HOME:?}/.cache/$GREEN_CACHE"
