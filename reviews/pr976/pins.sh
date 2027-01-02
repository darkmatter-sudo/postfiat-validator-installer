#!/usr/bin/env bash
# Pins stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #976 (goodalexander, "Fill a block up to
# its size limit"): records the live PR head and main, the task card pins (head 0069019c on merge base 411d00f4), the
# head commit's parents, diffstat, changed files, whether main has drifted into any PR file since the base, and, if
# the author rebased or merged the PR, whether the live patch is identical (git patch-id) to the card's.
# Read-only: git fetch of the public repo and `gh pr view` (no auth needed).
# Usage: pins.sh <postfiatl1v2 clone>
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

PR=976
HEAD=0069019c09c10b1124769d3b32e80242780498c1 # card head
BASE=411d00f4bb758d6a54b20210e11a61a2fd8b8f7c # card merge base (main when the PR was opened)
UPSTREAM=https://github.com/postfiatorg/postfiatl1v2.git

[ $# -eq 1 ] || { echo "usage: $0 <postfiatl1v2 clone>" >&2; exit 2; }
for tool in git gh awk grep; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
cd "$1" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}

echo "pr$PR pins - $(date -u +%FT%TZ)"
echo "card pins: head $HEAD base $BASE"
echo "\$ git ls-remote $UPSTREAM refs/heads/main refs/pull/$PR/head"
LS=$(git ls-remote "$UPSTREAM" refs/heads/main "refs/pull/$PR/head") || LS=
echo "$LS"
LIVEHEAD=$(awk -v r="refs/pull/$PR/head" '$2 == r {print $1}' <<<"$LS")
MAIN=$(awk '$2 == "refs/heads/main" {print $1}' <<<"$LS")
[ -n "$LIVEHEAD" ] && [ -n "$MAIN" ]; check $? "ls-remote returned PR head and main"
git fetch -q "$UPSTREAM" "$HEAD" "$BASE" "refs/pull/$PR/head" main 2>/dev/null
git cat-file -e "$HEAD^{commit}" && git cat-file -e "$BASE^{commit}"; check $? "both card pins fetched"
# The author keeps pushing to the PR; the review stays on the card head, so a later live head is recorded as drift
# (card head must still be in its history), never silently reviewed.
# A rebase onto newer main is accepted only if the PR's own patch is byte-identical (same stable patch-id).
pid() { git diff "$1" "$2" | git patch-id --stable | awk '{print $1}'; }
CARDPID=$(pid "$BASE" "$HEAD")
echo "card patch-id $CARDPID"
if [ "$LIVEHEAD" = "$HEAD" ]; then
  check 0 "live PR head == card head"
elif git merge-base --is-ancestor "$HEAD" "$LIVEHEAD" 2>/dev/null; then
  check 0 "card head is an ancestor of the live PR head (live $LIVEHEAD)"
  echo "NOTE live PR head moved past the card head; commits after the card head (NOT covered by this review):"
  git log --format='  %H %cd %s' --date=format-local:'%FT%TZ' "$HEAD..$LIVEHEAD"
else
  LIVEBASE=$(git merge-base "$LIVEHEAD" "$MAIN")
  if [ "$LIVEBASE" = "$LIVEHEAD" ]; then
    # merged: the live head is in main, so merge-base is the head itself; take the PR's recorded base instead
    LIVEBASE=$(gh pr view "$PR" -R postfiatorg/postfiatl1v2 --json baseRefOid -q .baseRefOid 2>/dev/null) || LIVEBASE=
    echo "NOTE live PR head $LIVEHEAD is in main (PR merged); PR base from gh: ${LIVEBASE:-none}"
    [ -z "$LIVEBASE" ] || git cat-file -e "$LIVEBASE^{commit}" 2>/dev/null || git fetch -q "$UPSTREAM" "$LIVEBASE" 2>/dev/null
  fi
  LIVEPID=$(pid "$LIVEBASE" "$LIVEHEAD")
  echo "NOTE live PR head $LIVEHEAD was rebased onto $LIVEBASE; live patch-id $LIVEPID"
  git log --format='  %H %P %s' "$LIVEBASE..$LIVEHEAD"
  [ -n "$CARDPID" ] && [ "$CARDPID" = "$LIVEPID" ]
  check $? "rebased live PR patch is identical to the card patch (stable patch-id)"
fi

echo "\$ git merge-base HEAD BASE"
MB=$(git merge-base "$HEAD" "$BASE"); echo "$MB"
[ "$MB" = "$BASE" ]; check $? "merge base == card base"
echo "\$ git log --format='%H %P %s' BASE..HEAD"
git log --format='%H %P %s' "$BASE..$HEAD"
N=$(git rev-list --count "$BASE..$HEAD")
echo "commits in BASE..HEAD: $N"
echo "\$ git diff --stat BASE HEAD"
git diff --stat "$BASE" "$HEAD"
FILES=$(git diff --name-only "$BASE" "$HEAD")
NF=$(grep -c . <<<"$FILES")
SHORT=$(git diff --shortstat "$BASE" "$HEAD")
[ "$NF" -eq 10 ] && grep -q '2070 insertions(+), 32 deletions(-)' <<<"$SHORT"; check $? "diffstat = 10 files +2070 -32 (PR page)"

# Merged PR: record the merge commit, check it brings exactly the card patch into main, and measure drift after it.
MERGE=$(gh pr view "$PR" -R postfiatorg/postfiatl1v2 --json mergeCommit -q '.mergeCommit.oid // empty' 2>/dev/null) || MERGE=
SINCE=$BASE
if [ -n "$MERGE" ]; then
  git cat-file -e "$MERGE^{commit}" 2>/dev/null || git fetch -q "$UPSTREAM" "$MERGE" 2>/dev/null
  echo "\$ merged: git log -1 --format='%H parents %P %s' MERGE"
  git log -1 --format='%H parents %P %s' "$MERGE"
  git merge-base --is-ancestor "$MERGE" "$MAIN"; check $? "merge commit $MERGE is in main"
  read -r _ P1 P2 _ <<<"$(git log -1 --format='%H %P' "$MERGE") x"
  [ "$P2" = "$HEAD" ]; check $? "merge commit's second parent == card head"
  MPID=$(pid "$MERGE^1" "$MERGE")
  echo "merge patch-id (MERGE^1..MERGE) $MPID"
  [ -n "$CARDPID" ] && [ "$CARDPID" = "$MPID" ]; check $? "merge brings exactly the card patch into main (stable patch-id)"
  if [ "$P1" = "$BASE" ]; then
    [ -z "$(git diff --name-only "$HEAD" "$MERGE")" ]; check $? "merge first parent == card base, so the merged tree == card head tree (git diff HEAD MERGE empty)"
  fi
  SINCE=$MERGE
fi
echo "\$ main drift since $([ "$SINCE" = "$BASE" ] && echo base || echo merge): git diff --name-only $SINCE MAIN"
DRIFT=$(git diff --name-only "$SINCE" "$MAIN")
echo "main $MAIN; files changed on main since then: $(grep -c . <<<"$DRIFT")"
OVER=$(comm -12 <(sort <<<"$FILES") <(sort <<<"$DRIFT"))
echo "PR files also changed on main since then: ${OVER:-none}"

echo "\$ gh pr view $PR state/reviews/comments"
gh pr view "$PR" -R postfiatorg/postfiatl1v2 --json state,author,reviews,comments,headRefOid,mergedAt \
  -q '"state=\(.state) author=\(.author.login) head=\(.headRefOid) mergedAt=\(.mergedAt) reviews=\(.reviews|length) comments=\(.comments|length)"'

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
