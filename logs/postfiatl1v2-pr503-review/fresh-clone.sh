#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #503 wallet cancel-attestation review (task_9851):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. offline: the changed-file list from a fresh anonymous postfiatl1v2 clone
#      (git diff --name-status base head) == the list recorded in 01-review-run.log
#   c. full rerun of the cloned review-run.sh (fresh clone of postfiatl1v2, fresh npm ci, all suites,
#      merge onto the pinned main, edge cases) -> fails=0, same CHECK lines and same EDGE lines
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
export TZ=UTC
PIN=$1
DIR=logs/postfiatl1v2-pr503-review
HEAD_SHA=1a111d32e8c09ca38cde4e401cb705cd32246a65
BASE_SHA=719b949adf682bc5675045b649af1031f095ab7f
WORK=$(mktemp -d "$HOME/.cache/pr503fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
same_file() { [ -s "$1" ] && cmp -s "$1" "$2"; }
echo "# task_9851 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
echo "## a. clone at the pin"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git -c advice.detachedHead=false checkout -q "$PIN"
check "HEAD = pin $PIN" [ "$(git rev-parse HEAD)" = "$PIN" ]
x git log -1 --date=iso-strict-local --format='%H parent=%P %cd %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x sha256sum -c SHA256SUMS
for f in review-run.sh fresh-clone.sh; do x bash -n "$f"; done
x docker run --rm --network none -v "$PWD:/h:ro" node:22-bookworm-slim node --check /h/edge.test.js

echo "## b. offline: changed-file list re-derived from a fresh anonymous postfiatl1v2 clone"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/l1v2"
x git -C "$WORK/l1v2" fetch -q origin pull/503/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/l1v2" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
echo "\$ git diff --name-status $BASE_SHA $HEAD_SHA"
git -C "$WORK/l1v2" diff --name-status "$BASE_SHA" "$HEAD_SHA" | tee "$WORK/changed-now.txt"
sed -n "/^\\\$ git diff --name-status $BASE_SHA $HEAD_SHA\$/,/^CHECK/p" 01-review-run.log | sed '1d;$d' > "$WORK/changed-rec.txt"
check "changed-file list == the list in 01-review-run.log (byte-identical, $(wc -l < "$WORK/changed-rec.txt") lines)" same_file "$WORK/changed-now.txt" "$WORK/changed-rec.txt"

echo "## c. full rerun of the cloned review-run.sh"
bash ./review-run.sh 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_9851 PR #503 review run end .* fails=0$' "$WORK/rerun.log"
grep '^CHECK' "$WORK/rerun.log" > "$WORK/checks-rerun.txt"
grep '^CHECK' 01-review-run.log > "$WORK/checks-rec.txt"
check "rerun printed the same CHECK lines as 01-review-run.log ($(wc -l < "$WORK/checks-rec.txt"))" same_file "$WORK/checks-rerun.txt" "$WORK/checks-rec.txt"
grep '^# EDGE' "$WORK/rerun.log" > "$WORK/edge-rerun.txt"
grep '^# EDGE' 01-review-run.log > "$WORK/edge-rec.txt"
check "rerun printed the same EDGE lines as 01-review-run.log ($(wc -l < "$WORK/edge-rec.txt"))" same_file "$WORK/edge-rerun.txt" "$WORK/edge-rec.txt"
grep -E '^# (base-full|head-full|red|green|main-full|merge-full|merge-pr|edge) exit=' "$WORK/rerun.log"
cd / && rm -rf "$WORK"
echo "# task_9851 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
