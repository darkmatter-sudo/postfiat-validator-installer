#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #583 doctor latest-block review (task_3fd9):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. offline re-grade of the COMMITTED doctor outputs (latest/) against the COMMITTED
#      ground truth (truth/) with the cloned grade.py and matrix.tsv: every CHECK line must
#      equal the one recorded in 01-review-run.log
#   c. full rerun of the cloned review-run.sh (fresh clone of postfiatl1v2, fresh build,
#      fresh devnets) -> fails=0
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
DIR=logs/postfiatl1v2-pr583-review
WORK=$(mktemp -d "$HOME/.cache/pr583fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# same_line GOT RECORDED: non-empty and identical (a function, so check() can call it)
same_line() { [ -n "$2" ] && [ "$1" = "$2" ]; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
echo "# task_3fd9 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
echo "## a. clone at the pin"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git -c advice.detachedHead=false checkout -q "$PIN"
check "HEAD = pin $PIN" [ "$(git rev-parse HEAD)" = "$PIN" ]
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x sha256sum -c --quiet SHA256SUMS
echo "# $(wc -l < SHA256SUMS) files listed in SHA256SUMS; key scripts:"
x sha256sum review-run.sh matrix.sh matrix.tsv truth.py grade.py stubnode.sh devnet.sh l1v2-cargo.sh fresh-clone.sh
for f in review-run.sh matrix.sh stubnode.sh devnet.sh l1v2-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
x python3 -I -c 'import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]' truth.py grade.py

echo "## b. offline re-grade of the committed outputs (no node, no network)"
# The committed latest/STATE-REV.json hold latest_committed_block only; wrap them back into
# a doctor-report shape so grade.py reads them exactly as in the recorded run.
mkdir -p "$WORK/regrade"
n=0
while IFS=$'\t' read -r state rev want; do
  case $want in crash:*) continue ;; esac
  truth=$state; case $state in stub-*|missing-bin) truth=running ;; esac
  python3 -I -c 'import json,sys; print(json.dumps({"validators": [{"latest_committed_block": json.load(open(sys.argv[1]))}]}))' \
    "latest/$state-$rev.json" > "$WORK/regrade/$state-$rev.json"
  got=$(python3 -I grade.py "$state" "$rev" "$WORK/regrade/$state-$rev.json" "truth/$truth.json" "$want" | grep '^CHECK')
  echo "$got"
  rec=$(grep -m1 -F "CHECK ok   $state $rev $want" 01-review-run.log)
  check "re-grade $state $rev == recorded line" same_line "$got" "$rec"
  n=$((n + 1))
done < matrix.tsv
echo "# re-graded $n cases (the 2 crash:* cases write no report; their stderr lines are in 01-review-run.log)"

echo "## c. full rerun of the cloned review-run.sh"
mkdir -p "$WORK/rerun-pub"
bash ./review-run.sh "$WORK/rerun-pub" 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_3fd9 review run end .* fails=0$' "$WORK/rerun.log"
check "rerun graded the same CHECK lines for every matrix case (heights/hashes differ per devnet)" \
  [ "$(grep -c '^CHECK ok   ' "$WORK/rerun.log")" = "$(grep -c '^CHECK ok   ' 01-review-run.log)" ]
cd / && rm -rf "$WORK"
echo "# task_3fd9 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
