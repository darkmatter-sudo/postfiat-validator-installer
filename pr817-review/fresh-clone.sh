#!/usr/bin/env bash
# Fresh anonymous check of the published PR #817 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify pr817-review/SHA256SUMS, then rerun
# review-run.sh FROM THE CLONE (every step: pins, red/green, per-file suites at base/head, classification, edge cases at head/fix, check counts, burst timing, revert)
# against a postfiatl1v2 clone, and require its own "RESULT fails=0". Finally every file of the folder
# must return HTTP 200 as a raw URL pinned to the commit.
# Usage: fresh-clone.sh <installer-commit-sha> <postfiatl1v2 clone>
#   (prints to stdout; the caller tees it to a log). Scratch lives under ~/.cache and is removed.
set -uo pipefail
export TZ=UTC
PIN=${1:?usage: fresh-clone.sh <commit-sha> <postfiatl1v2 clone>}
L1V2=${2:?usage: fresh-clone.sh <commit-sha> <postfiatl1v2 clone>}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=pr817-review
for tool in git curl sha256sum awk diff docker; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
WORK=$(mktemp -d "$HOME/.cache/pr817fresh.XXXXXX"); chmod 755 "$WORK"
trap 'rm -rf "$WORK"' EXIT

echo "pr817 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
echo "## A. anonymous clone of the review repo, checksums"
echo "\$ git clone -q $REPO <tmp>/inst && git -C <tmp>/inst checkout -q $PIN"
if ! { GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$REPO" "$WORK/inst" \
       && git -C "$WORK/inst" checkout -q "$PIN"; }; then echo "clone failed"; exit 1; fi
check "HEAD = $PIN" [ "$(git -C "$WORK/inst" rev-parse HEAD)" = "$PIN" ]
D=$WORK/inst/$DIR
echo "\$ (cd $DIR && sha256sum -c SHA256SUMS)"
(cd "$D" && sha256sum -c SHA256SUMS); rc=$?
check "sha256sum -c SHA256SUMS exit 0" [ $rc = 0 ]
check "SHA256SUMS lists every other file of the folder" \
  diff <(cd "$D" && git ls-files | grep -vx SHA256SUMS | sort) <(awk '{print $2}' "$D/SHA256SUMS" | sed 's/^\*//' | sort)

echo "## B. rerun review-run.sh from the clone"
echo "\$ bash $DIR/review-run.sh <postfiatl1v2 clone> <tmp>/scratch"
bash "$D/review-run.sh" "$L1V2" "$WORK/scratch" >"$WORK/rerun.log" 2>&1; rc=$?
grep -E '^(## |CHECK |SUITE_TOTAL |SUITE [a-z]+ rc=[1-9]|CLASSIFY|REDGREEN |  [a-z]+ [|] |EDGE [a-z]+ (CASE|exit|EDGE_SUMMARY)|COUNT_RUN |BURST_RUN |FIX |RESULT )' "$WORK/rerun.log" |
  sed "s|$WORK|<tmp>|g; s|^|RERUN |"
if [ $rc != 0 ]; then # keep the cause: full rerun log next to the transcript, plus its CHECK FAIL context here
  KEEP=$HOME/.cache/pr817fresh-rerun-$(date -u +%Y%m%dT%H%M%SZ).log; sed "s|$WORK|<tmp>|g" "$WORK/rerun.log" >"$KEEP"
  echo "rerun failed; full rerun log kept at ~/.cache/$(basename "$KEEP")"
  grep -B8 '^CHECK FAIL' "$WORK/rerun.log" | sed "s|$WORK|<tmp>|g; s/^/  fail-context | /"
fi
check "review-run.sh from the clone exit 0" [ $rc = 0 ]
check "review-run.sh from the clone ends with RESULT fails=0 (shown above as RERUN RESULT)" [ "$(tail -1 "$WORK/rerun.log")" = "RESULT fails=0" ]

echo "## C. every folder file as a raw URL pinned to $PIN"
while read -r f; do
  code=$(curl -s -o "$WORK/raw" -w '%{http_code}' "$RAW/$PIN/$DIR/$f")
  same=no; cmp -s "$WORK/raw" "$D/$f" && same=yes
  echo "$code $RAW/$PIN/$DIR/$f identical=$same"
  check "raw $f: HTTP 200 and identical to the clone" [ "$code:$same" = "200:yes" ]
done < <(cd "$D" && git ls-files)

echo
echo "CLONE_RESULT fails=$FAILS"
[ "$FAILS" -eq 0 ]
