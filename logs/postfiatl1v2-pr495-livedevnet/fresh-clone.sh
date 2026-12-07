#!/usr/bin/env bash
# Recorded anonymous fresh public clone of darkmatter-sudo/postfiat-validator-installer at
# a pinned commit X: checks every published PR #495 live-devnet review file against
# SHA256SUMS, syntax-checks the scripts and reads the headline lines of the recorded run.
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
DIR=logs/postfiatl1v2-pr495-livedevnet
WORK=$(mktemp -d "$HOME/.cache/pr495fc.XXXXXX")
chmod 755 "$WORK"
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_e01a fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git -c advice.detachedHead=false checkout -q "$PIN"
echo "# HEAD=$(git rev-parse HEAD) pin=$PIN match=$([ "$(git rev-parse HEAD)" = "$PIN" ] && echo yes || echo NO)"
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x sha256sum -c SHA256SUMS
for f in review-run.sh l1v2-cargo.sh scenario.sh fresh-clone.sh; do x bash -n "$f"; done
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E '^(CHECK |CHK |SCENARIO |# exit=[0-9]+ \(expected|# cargo build|# binary sha256|# task_e01a)' 01-review-run.log
echo "# CHECK FAIL lines: $(grep -c '^CHECK FAIL' 01-review-run.log); CHK MISMATCH lines: $(grep -c '^CHK .* MISMATCH$' 01-review-run.log)"
cd / && rm -rf "$WORK"
echo "# task_e01a fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
