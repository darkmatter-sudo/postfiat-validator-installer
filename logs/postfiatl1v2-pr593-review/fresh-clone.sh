#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #593 lock-order review (task_593b):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. offline re-derivation: the cloned lockaudit.py over a fresh anonymous clone of
#      postfiatl1v2 at the PR head must print exactly the head table recorded in 01-review-run.log
#   c. full rerun of the cloned review-run.sh (fresh clone of postfiatl1v2, fresh builds,
#      fresh devnet dirs) -> fails=0, same CHECK lines as the recorded run
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
DIR=logs/postfiatl1v2-pr593-review
HEAD_SHA=4f9de0f4acc39784f562717fdc1374b74885a7f5
WORK=$(mktemp -d "$HOME/.cache/pr593fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
same_file() { [ -s "$1" ] && cmp -s "$1" "$2"; }
echo "# task_593b fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
echo "## a. clone at the pin"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git -c advice.detachedHead=false checkout -q "$PIN"
check "HEAD = pin $PIN" [ "$(git rev-parse HEAD)" = "$PIN" ]
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x sha256sum -c SHA256SUMS
for f in review-run.sh race.sh l1v2-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
x python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' lockaudit.py

echo "## b. offline re-derivation of the head lock-order table"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/l1v2"
x git -C "$WORK/l1v2" fetch -q origin pull/593/head
x git -C "$WORK/l1v2" -c advice.detachedHead=false checkout -q "$HEAD_SHA"
check "postfiatl1v2 HEAD = PR head $HEAD_SHA" [ "$(git -C "$WORK/l1v2" rev-parse HEAD)" = "$HEAD_SHA" ]
python3 -I lockaudit.py "$WORK/l1v2" > "$WORK/audit-now.txt"; echo "# lockaudit.py head exit=$? rows=$(wc -l < "$WORK/audit-now.txt")"
# the recorded head table: the lines after '### lockaudit.py head' up to its '# exit=' line, minus the command line
sed -n '/^### lockaudit.py head$/,/^# exit=/p' 01-review-run.log | sed '1,2d;$d' > "$WORK/audit-rec.txt"
echo "# recorded head table rows=$(wc -l < "$WORK/audit-rec.txt")"
check "re-derived head lock-order table == the table in 01-review-run.log (byte-identical)" same_file "$WORK/audit-now.txt" "$WORK/audit-rec.txt"
grep '^SUMMARY' "$WORK/audit-now.txt"

echo "## c. full rerun of the cloned review-run.sh"
bash ./review-run.sh 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_593b review run end .* fails=0$' "$WORK/rerun.log"
grep '^CHECK' "$WORK/rerun.log" | sed -E 's/\([0-9a-f]{64} [^)]*\)//' > "$WORK/checks-rerun.txt"
grep '^CHECK' 01-review-run.log | sed -E 's/\([0-9a-f]{64} [^)]*\)//' > "$WORK/checks-rec.txt"
check "rerun printed the same CHECK lines as 01-review-run.log ($(wc -l < "$WORK/checks-rec.txt"))" same_file "$WORK/checks-rerun.txt" "$WORK/checks-rec.txt"
grep '^# OBSERVED' "$WORK/rerun.log"
cd / && rm -rf "$WORK"
echo "# task_593b fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
