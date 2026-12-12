#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at a pinned
# commit X for the PR #695 review (task_cfb28):
#   a. clone, checkout the pin, sha256sum -c SHA256SUMS, syntax checks
#   b. QUICK rerun of the cloned review-run.sh: fresh anonymous clone of postfiatl1v2, fresh sealed
#      builds in empty target dirs, steps 1-6 in full (RED/GREEN, devnet exit codes, six probes) and
#      step 7 on a sample (8 lib tests + the PR test, one integration target); the full
#      suite (~11 h on this host) is in 01-review-run.log
#   c. the RED/GREEN, DEVNET and probe CHECK lines of the rerun equal those of 01-review-run.log
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
export TZ=UTC LC_ALL=C
PIN=$1
DIR=logs/postfiatl1v2-pr695-review
WORK=$(mktemp -d "$HOME/.cache/pr695fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
same_file() { [ -s "$1" ] && cmp -s "$1" "$2"; }
# steps 1-6 checks (everything before the full-suite section) and the DEVNET lines
early() { sed -n '1,/^## 7\. /p' "$1" | grep -E '^(CHECK|DEVNET) ' | grep -v 'target dir for .* does not exist yet'; }
echo "# task_cfb28 fresh public clone start $(date -u +%FT%TZ)"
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
for f in review-run.sh pr695-cargo.sh devnet.sh fresh-clone.sh; do x bash -n "$f"; done

echo "## b. QUICK rerun of the cloned review-run.sh (steps 1-6 in full, step 7 on a sample)"
mkdir -p "$WORK/out"
QUICK=1 bash ./review-run.sh "$WORK/out" 2>&1 | tee "$WORK/rerun.log" | sed 's/^/rerun| /'
rc=${PIPESTATUS[0]}; echo "# rerun exit=$rc"
check "rerun ends fails=0" grep -q '^# task_cfb28 PR #695 review run end .* fails=0$' "$WORK/rerun.log"

echo "## c. steps 1-6: same CHECK and DEVNET lines as 01-review-run.log"
early "$WORK/rerun.log" > "$WORK/early-rerun.txt"
early 01-review-run.log > "$WORK/early-rec.txt"
echo "# steps 1-6 lines: rerun $(wc -l < "$WORK/early-rerun.txt"), recorded $(wc -l < "$WORK/early-rec.txt")"
x diff "$WORK/early-rec.txt" "$WORK/early-rerun.txt"
check "rerun printed the same $(wc -l < "$WORK/early-rec.txt") steps 1-6 CHECK/DEVNET lines as 01-review-run.log" same_file "$WORK/early-rerun.txt" "$WORK/early-rec.txt"
cd / && rm -rf "$WORK"
echo "# task_cfb28 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
