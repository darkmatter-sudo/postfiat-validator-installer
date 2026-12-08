#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #594 config-bundle review (task_bda7):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. offline: the changed-file list from a fresh anonymous postfiatl1v2 clone
#      (git diff --name-status base head) == the list recorded in 01-review-run.log
#   c. full rerun of the cloned review-run.sh (fresh clone of postfiatl1v2, fresh builds in empty
#      target dirs, fresh bundles) -> fails=0, same CHECK lines and same graded CASE results
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
export TZ=UTC
PIN=$1
DIR=logs/postfiatl1v2-pr594-review
HEAD_SHA=4f7673018730ee13d576883dba60c19e9627a439
BASE_SHA=7cccb4cc23ec222129bb63258c6141e85f767807
WORK=$(mktemp -d "$HOME/.cache/pr594fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
same_file() { [ -s "$1" ] && cmp -s "$1" "$2"; }
# graded part of a CASE line: grade, case name, expected, got (detail fields carry per-run MACs/paths)
cases() { grep -h "$1" "$2" | awk '{print $1, $2, $3, $4, $5}'; }
echo "# task_bda7 fresh public clone start $(date -u +%FT%TZ)"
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
for f in review-run.sh l1v2-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
x python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' matrix.py

echo "## b. offline: changed-file list re-derived from a fresh anonymous postfiatl1v2 clone"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/l1v2"
x git -C "$WORK/l1v2" fetch -q origin pull/594/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/l1v2" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
echo "\$ git diff --name-status $BASE_SHA $HEAD_SHA"
git -C "$WORK/l1v2" diff --name-status "$BASE_SHA" "$HEAD_SHA" | tee "$WORK/changed-now.txt"
sed -n "/^\\\$ git diff --name-status $BASE_SHA $HEAD_SHA\$/,/^CHECK/p" 01-review-run.log | sed '1d;$d' > "$WORK/changed-rec.txt"
check "changed-file list == the list in 01-review-run.log (byte-identical, $(wc -l < "$WORK/changed-rec.txt") lines)" same_file "$WORK/changed-now.txt" "$WORK/changed-rec.txt"

echo "## c. full rerun of the cloned review-run.sh"
bash ./review-run.sh 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_bda7 PR #594 review run end .* fails=0$' "$WORK/rerun.log"
grep '^CHECK' "$WORK/rerun.log" > "$WORK/checks-rerun.txt"
grep '^CHECK' 01-review-run.log > "$WORK/checks-rec.txt"
check "rerun printed the same CHECK lines as 01-review-run.log ($(wc -l < "$WORK/checks-rec.txt"))" same_file "$WORK/checks-rerun.txt" "$WORK/checks-rec.txt"
cases '^CASE' "$WORK/rerun.log" > "$WORK/cases-rerun.txt"
cases '^CASE' 01-review-run.log > "$WORK/cases-rec.txt"
check "rerun graded the same CASE results as 01-review-run.log ($(wc -l < "$WORK/cases-rec.txt") lines)" same_file "$WORK/cases-rerun.txt" "$WORK/cases-rec.txt"
grep -E '^# sha256 pr594-rec' "$WORK/rerun.log"
cd / && rm -rf "$WORK"
echo "# task_bda7 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
