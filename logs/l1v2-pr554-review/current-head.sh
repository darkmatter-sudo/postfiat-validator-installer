#!/usr/bin/env bash
# Supplementary run: the PR head moved after the reviewed pin 6286023 (a050f5e, 96b3c47 change
# crates/state_engine). Re-run the crate tests, the harness (Part S vectors, recovery examples)
# and edge.py against a later PR head, using the files of this folder unchanged.
# The engine gained dependencies (tokio-uring, futures-util), so the harness lock file is
# regenerated in a temp copy (cargo build without --locked); the PR's own workspace stays --locked.
# Usage: current-head.sh <pr-head-sha>
set -uo pipefail
SHA=$1
SPEC_SHA=39e6a33704b2031d9c50bd37636798ed67d086ac
IMG=rust:1.95.0-bookworm
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr554cur.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
echo "# task_00b7 PR #554 current-head run start $(date -u +%FT%TZ)"
for f in current-head.sh edge.py vectors-compare.py harness/Cargo.toml harness/src/main.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
cd "$WORK" || exit 2
x git clone -q --filter=blob:none --no-checkout https://github.com/postfiatorg/postfiatl1v2.git l1v2
x git -C l1v2 fetch -q origin "$SPEC_SHA"
x git -C l1v2 fetch -q origin pull/554/head
echo "# PR head now=$(git -C l1v2 rev-parse FETCH_HEAD) tested=$SHA"
x git -C l1v2 log --format='%H %cI %s' "6286023085422ccc7853d669afab95df9a111e7a..$SHA"
x git -C l1v2 worktree add -q --detach "$WORK/head" "$SHA"
x git -C l1v2 worktree add -q --detach "$WORK/spec" "$SPEC_SHA"
echo "== crate tests at $SHA"
"$HERE/l1v2-cargo.sh" "$WORK/head" pr554-cur-head test --locked -p postfiat-state-engine 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )' | tee "$WORK/test.txt"
echo "# exit=${PIPESTATUS[0]}"
x grep -E '^(     Running|test result:)' "$WORK/test.txt"
echo "# test totals: $(awk '/^test result:/{p+=$4; f+=$6; i+=$8} END{print p" passed, "f" failed, "i" ignored"}' "$WORK/test.txt")"
check "crate tests: 0 failed" bash -c "test \"\$(awk '/^test result:/{f+=\$6} END{print f+0}' '$WORK/test.txt')\" = 0 && grep -q '^test result:' '$WORK/test.txt'"
rm -rf "${HOME:?}/.cache/pr554-cur-head"
echo "== harness against $SHA"
x cp -r "$HERE/harness" "$WORK/harness"
x rm "$WORK/harness/Cargo.lock"
x "$HERE/harness-cargo.sh" "$WORK/head" "$WORK/harness" pr554-cur-harness build --release
HB=$HOME/.cache/pr554-cur-harness/release
run() { local name=$1; shift
  printf '$ [container, --network none] %s\n' "$*"
  docker run --rm --network none --cpus 2 --memory 2g --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
    --tmpfs /small:rw,size=24m,mode=1777 --tmpfs /acks:rw,size=16m,mode=1777 \
    -v "$HB:/b:ro" -v "$HERE:/h:ro" -v "$WORK/edge:/work" -w /tmp "$IMG" "$@" 2>&1 | tee "$WORK/$name.txt"
  echo "# exit=${PIPESTATUS[0]}"; }
mkdir -p "$WORK/edge" && chmod 777 "$WORK/edge"
run vectors /b/pr554-edge vectors /tmp/v > /dev/null
x python3 -I "$HERE/vectors-compare.py" "$WORK/spec/docs/specs/ledger-state-by-key-v1.md" "$WORK/vectors.txt"
run recovery /b/pr554-edge recovery /tmp/r
check "recovery examples: 9/9 checks matched" grep -q '^RECOVERY matched 9/9 ' "$WORK/recovery.txt"
run edge python3 -I /h/edge.py --bin /b/pr554-edge --work /work --small /small --acks /acks
grep -E '^(RESULT|MISMATCH)' "$WORK/edge.txt"
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr554-cur-harness"
echo "# task_00b7 PR #554 current-head run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
