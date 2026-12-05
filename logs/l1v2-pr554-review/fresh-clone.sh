#!/usr/bin/env bash
# Recorded fresh public clone of darkmatter-sudo/postfiat-validator-installer at a pinned
# commit: checks the published PR #554 review files against SHA256SUMS, syntax-checks the
# scripts, reads the headline lines of the recorded run log, then rebuilds the harness from
# the clone against an anonymous clone of postfiatl1v2 at the PR head and re-runs the
# Part S vectors (vs the spec table at 39e6a33) and the six recovery examples.
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
HEAD_SHA=6286023085422ccc7853d669afab95df9a111e7a
SPEC_SHA=39e6a33704b2031d9c50bd37636798ed67d086ac
DIR=logs/l1v2-pr554-review
WORK=$(mktemp -d "$HOME/.cache/pr554fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_00b7 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git checkout -q "$PIN"
echo "# HEAD=$(git rev-parse HEAD) pin=$PIN match=$([ "$(git rev-parse HEAD)" = "$PIN" ] && echo yes || echo NO)"
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x cat SHA256SUMS
x sha256sum -c SHA256SUMS
for f in review-run.sh l1v2-cargo.sh harness-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
x python3 -I -m py_compile edge.py growth.py vectors-compare.py
rm -rf __pycache__
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E '^(RESULT edge|VECTOR-CMP spec|RECOVERY matched|GROWTH (RESULT|overlap|cold|warm)|# pr554 head|# merge-base|# head test totals|# head fmt|# task_00b7 PR #554 review run end)' 01-review-run.log
x grep -c '^CHECK ok' 01-review-run.log
echo "# CHECK FAIL lines: $(grep -c '^CHECK FAIL' 01-review-run.log)"
echo "== rebuild the harness from this clone and re-run vectors + recovery"
cd "$WORK" || exit 2
x git clone -q --filter=blob:none --no-checkout https://github.com/postfiatorg/postfiatl1v2.git l1v2
x git -C l1v2 fetch -q origin "$SPEC_SHA"
x git -C l1v2 fetch -q origin pull/554/head
x git -C l1v2 worktree add -q --detach "$WORK/head" "$HEAD_SHA"
x git -C l1v2 worktree add -q --detach "$WORK/spec" "$SPEC_SHA"
echo "# head=$(git -C "$WORK/head" rev-parse HEAD) expected=$HEAD_SHA"
# the PR head can move after the reviewed pin; list what changed since the pin outside benchmarks/
echo "# current PR head=$(git -C l1v2 rev-parse FETCH_HEAD)"
x git -C l1v2 log --format='%H %cI %s' "$HEAD_SHA..FETCH_HEAD"
echo "# files changed since the reviewed head: $(git -C l1v2 diff --name-only "$HEAD_SHA" FETCH_HEAD | wc -l) total, $(git -C l1v2 diff --name-only "$HEAD_SHA" FETCH_HEAD | grep -vc '^benchmarks/') outside benchmarks/"
H=$WORK/repo/$DIR
x "$H/harness-cargo.sh" "$WORK/head" "$H/harness" pr554-fc-harness build --release --locked
B=$HOME/.cache/pr554-fc-harness/release
run() { docker run --rm --network none --user "$(id -u):$(id -g)" -v "$B:/b:ro" -w /tmp rust:1.95.0-bookworm "$@"; }
printf '$ [container, --network none] pr554-edge vectors /tmp/v\n'
run /b/pr554-edge vectors /tmp/v > "$WORK/vectors.txt"; echo "# exit=$?"
x python3 -I "$H/vectors-compare.py" "$WORK/spec/docs/specs/ledger-state-by-key-v1.md" "$WORK/vectors.txt"
printf '$ [container, --network none] pr554-edge recovery /tmp/r\n'
run /b/pr554-edge recovery /tmp/r | tee "$WORK/recovery.txt" | cut -c1-200
if grep -q '^RECOVERY matched 9/9 ' "$WORK/recovery.txt"; then echo "CHECK ok   recovery 9/9"; else echo "CHECK FAIL recovery"; FAILS=$((FAILS + 1)); fi
cd / && rm -rf "$WORK" "${HOME:?}/.cache/pr554-fc-harness"
echo "# task_00b7 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
