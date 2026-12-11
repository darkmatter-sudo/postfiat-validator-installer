#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a
# pinned commit X for the PR #690 review (task_31dd):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. full rerun of the cloned review-run.sh (fresh anonymous clone of postfiatl1v2, fresh
#      sealed builds in empty target dirs, the cloned probe files) -> fails=0 and the same
#      CHECK lines as 01-review-run.log
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
export TZ=UTC
PIN=$1
DIR=logs/postfiatl1v2-pr690
WORK=$(mktemp -d "$HOME/.cache/pr690fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
same_file() { [ -s "$1" ] && cmp -s "$1" "$2"; }
echo "# task_31dd fresh public clone start $(date -u +%FT%TZ)"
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
for f in review-run.sh pr690-cargo.sh fresh-clone.sh; do x bash -n "$f"; done

echo "## b. full rerun of the cloned review-run.sh"
bash ./review-run.sh 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_31dd PR #690 review run end .* fails=0$' "$WORK/rerun.log"
grep '^CHECK' "$WORK/rerun.log" > "$WORK/checks-rerun.txt"
grep '^CHECK' 01-review-run.log > "$WORK/checks-rec.txt"
check "rerun printed the same CHECK lines as 01-review-run.log ($(wc -l < "$WORK/checks-rec.txt"))" same_file "$WORK/checks-rerun.txt" "$WORK/checks-rec.txt"
cd / && rm -rf "$WORK"
echo "# task_31dd fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
