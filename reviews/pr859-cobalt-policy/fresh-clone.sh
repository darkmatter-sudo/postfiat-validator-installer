#!/usr/bin/env bash
# Fresh anonymous check of the published PR #859 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify reviews/pr859-cobalt-policy/SHA256SUMS, clone postfiatorg/postfiatl1v2
# anonymously (full clone), run the CLONED review-run.sh with MODE=focused (pins, diff scope, cargo fetch, the PR's
# focused filters at base and head, claim lines; KEEP_OUT=<dir> keeps its out dir; edge tests and mutants are in the
# recorded run only), then confirm every published file of this folder returns HTTP 200 as a raw URL
# pinned to the commit and is byte-identical to the clone, and (if given) that the PR review returns HTTP 200.
# Clones live under ~/.cache (/tmp is noexec here) and are removed afterwards.
# Usage: [KEEP_OUT=<dir>] fresh-clone.sh <postfiat-validator-installer-commit-sha> [<review id>]   (stdout; tee it to a log)
set -uo pipefail
export TZ=UTC
PIN=${1:?usage: fresh-clone.sh <commit-sha> [<review id>]}
REVIEW=${2:-}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
L1V2=https://github.com/postfiatorg/postfiatl1v2.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/pr859-cobalt-policy
for tool in git curl sha256sum awk diff python3 cmp; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
anon_clone() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$@"; }
WORK=$(mktemp -d "$HOME/.cache/pr859fresh.XXXXXX"); chmod 755 "$WORK"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

echo "pr859 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
echo "## A. anonymous clone of the review repo, checksums"
echo "\$ git clone -q $REPO <tmp>/pvi && git -C <tmp>/pvi checkout -q $PIN"
if ! { anon_clone "$REPO" "$WORK/pvi" && git -C "$WORK/pvi" checkout -q "$PIN"; }; then echo "clone failed"; exit 1; fi
check "HEAD = $PIN" [ "$(git -C "$WORK/pvi" rev-parse HEAD)" = "$PIN" ]
echo "\$ (cd $DIR && sha256sum -c SHA256SUMS)"
(cd "$WORK/pvi/$DIR" && sha256sum -c SHA256SUMS); rc=$?
check "sha256sum -c SHA256SUMS exit 0" [ $rc = 0 ]
check "SHA256SUMS lists every other file of the folder" \
  diff <(cd "$WORK/pvi/$DIR" && git ls-files | grep -vx SHA256SUMS | sort) \
       <(awk '{print $2}' "$WORK/pvi/$DIR/SHA256SUMS" | sed 's/^\*//' | sort)

echo "## B. anonymous postfiatl1v2 clone, cloned review-run.sh MODE=focused (fresh scratch)"
echo "\$ git clone -q $L1V2 <tmp>/l1v2"
anon_clone "$L1V2" "$WORK/l1v2" || { echo "l1v2 clone failed"; exit 1; }
echo "\$ MODE=focused $DIR/review-run.sh <tmp>/l1v2 <tmp>/scratch <tmp>/out"
MODE=focused bash "$WORK/pvi/$DIR/review-run.sh" "$WORK/l1v2" "$WORK/scratch" "$WORK/out" > "$WORK/run.txt" 2>&1; rc=$?
sed -E "s|$WORK|<tmp>|g; s#(^|[ \"'=(:])$HOME/#\\1<home>/#g; s/^RESULT fails=/RERUN_RESULT fails=/" "$WORK/run.txt"
check "cloned review-run.sh exit 0" [ $rc = 0 ]
check "cloned review-run.sh RESULT fails=0" grep -qx 'RESULT fails=0' "$WORK/run.txt"
check "cloned run: base 28 passed, 0 failed" grep -qE '^CHECK ok   base: 28 passed, 0 failed, 0 ignored' "$WORK/run.txt"
check "cloned run: head 29 passed, 0 failed" grep -qE '^CHECK ok   head: 29 passed, 0 failed, 0 ignored' "$WORK/run.txt"
echo "# CHECK lines in the cloned run: $(grep -c '^CHECK ok' "$WORK/run.txt") ok, $(grep -c '^CHECK FAIL' "$WORK/run.txt") FAIL"

if [ -n "${KEEP_OUT:-}" ]; then   # the recorder keeps the out dir of this run for logs/
  mkdir -p "$KEEP_OUT" && cp -r "$WORK"/out/. "$KEEP_OUT"/ && echo "# kept the out dir of this run"
  for f in "$KEEP_OUT"/*; do   # lesson: kept files go through the same redaction as the transcript
    [ -f "$f" ] && sed -E -i "s|$WORK|<tmp>|g; s#(^|[ \"'=(:])$HOME/#\\1<home>/#g" "$f"
  done
fi

echo "## C. raw URLs pinned to $PIN (unauthenticated)"
while read -r f; do
  code=$(curl -s -o "$WORK/raw.bin" -w '%{http_code}' "$RAW/$PIN/$DIR/$f")
  same=no; cmp -s "$WORK/raw.bin" "$WORK/pvi/$DIR/$f" && same=identical
  echo "$code $same $RAW/$PIN/$DIR/$f"
  if [ "$code" != 200 ] || [ $same != identical ]; then echo "CHECK FAIL raw $f -> $code $same"; FAILS=$((FAILS + 1)); fi
done < <(git -C "$WORK/pvi/$DIR" ls-files)
echo "# raw URLs checked: $(git -C "$WORK/pvi/$DIR" ls-files | wc -l)"

if [ -n "$REVIEW" ]; then
  echo "## D. PR #859 review $REVIEW (unauthenticated)"
  for u in "https://github.com/postfiatorg/postfiatl1v2/pull/859#pullrequestreview-$REVIEW" \
           "https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/859/reviews/$REVIEW"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$u"); echo "$code $u"
    [ "$code" = 200 ] || { echo "CHECK FAIL review URL -> $code"; FAILS=$((FAILS + 1)); }
  done
  curl -s -D "$WORK/hdr" -o "$WORK/review.json" "https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/859/reviews/$REVIEW"
  echo "single-review API status line: $(head -1 "$WORK/hdr" | tr -d '\r')"
  python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
print("review state=%s user=%s commit_id=%s submitted_at=%s" % (r["state"], r["user"]["login"], r["commit_id"], r["submitted_at"]))
for n, line in enumerate(r["body"].splitlines()[:2], 1):
    print("review body L%d: %s" % (n, line))' "$WORK/review.json"
fi

echo
echo "FRESH CLONE $PIN fails=$FAILS"
[ "$FAILS" = 0 ]
