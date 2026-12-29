#!/usr/bin/env bash
# Fresh anonymous clone of this bundle at a pinned commit, then one review-run.sh run from that clone.
# Usage: fresh-clone.sh <bundle commit SHA> <postfiatl1v2 clone> <work dir (new or empty)>
# Prints the clone/checkout, sha256 of every bundle file at the pin, and the full review-run.sh transcript.
# CARGO_CACHE / TARGET_CACHE (see review-run.sh) are passed through unchanged.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8 GIT_TERMINAL_PROMPT=0
URL=https://github.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/pr921-ci-test-split
[ $# -eq 3 ] || { echo "usage: $0 <bundle commit SHA> <postfiatl1v2 clone> <work dir>" >&2; exit 2; }
PIN=$1
L1=$(cd "$2" && pwd) || exit 2
mkdir -p "$3" && W=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$W")" ] || { echo "not empty: $W" >&2; exit 2; }
red() { sed -E "s#$W/#<work>/#g; s#$L1([/ ]|$)#<l1v2>\1#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
x() { echo "\$ $*" | red; eval "$*" 2>&1 | red; return "${PIPESTATUS[0]}"; }

echo "fresh-clone transcript - $(date -u +%FT%TZ)"
x git -c credential.helper= clone -q "$URL" "$W/pvi" || exit 1
x git -C "$W/pvi" -c advice.detachedHead=false checkout -q "$PIN" || exit 1
x git -C "$W/pvi" log -1 --format="'%H %ad %an %s'" --date=iso-strict
x "(cd $W/pvi/$DIR && sha256sum review-run.sh claims_pr921.py mutants_pr921.py triage.sh fresh-clone.sh pr921-body.md .gitignore joblogs/JOBS.tsv joblogs/SHA256SUMS)"
x git -C "$L1" remote get-url origin
x bash "$W/pvi/$DIR/review-run.sh" "$L1" "$W/scratch" "$W/out"
rc=$?
echo "review-run.sh exit $rc"
exit "$rc"
