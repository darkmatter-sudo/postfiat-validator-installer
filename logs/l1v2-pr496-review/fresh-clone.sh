#!/usr/bin/env bash
# Recorded fresh public clone of darkmatter-sudo/postfiat-validator-installer at a pinned
# commit: checks the published PR #496 review files against SHA256SUMS, syntax-checks
# the replay scripts, and reads the headline lines of the recorded run log.
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
DIR=logs/l1v2-pr496-review
WORK=$(mktemp -d "$HOME/.cache/pr496fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_8869 fresh public clone start $(date -u +%FT%TZ)"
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
x bash -n review-run.sh
x bash -n l1v2-cargo.sh
x bash -n fresh-clone.sh
x python3 -I -m py_compile edge.py
rm -rf __pycache__
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E '^(RESULT|COMPARE|# pr496 head|# merge-base|# (base|head) rpc_catch_up|# task_8869 PR #496 review run end)' 02-review-run.log
x grep -c '^CHECK ok' 02-review-run.log
echo "# CHECK FAIL lines: $(grep -c '^CHECK FAIL' 02-review-run.log)"
cd / && rm -rf "$WORK"
echo "# task_8869 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
