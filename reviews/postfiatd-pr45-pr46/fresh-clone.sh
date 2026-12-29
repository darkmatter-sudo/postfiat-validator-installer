#!/usr/bin/env bash
# Fresh anonymous check of the published PR #45/#46 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify reviews/postfiatd-pr45-pr46/SHA256SUMS, clone postfiatorg/postfiatd
# anonymously, confirm the four pins exist and that a real `git merge --no-ff` of each PR head onto main gives the
# same tree as the merge recorded by `review-run.sh prepare` (logs/*prepare*.log), then confirm every published file
# of this folder returns HTTP 200 as a raw URL pinned to the commit and is byte-identical to the clone, and (if given)
# that both PR reviews return HTTP 200 and are COMMENTED reviews on the pinned heads.
# No rebuild: the capped full build takes hours at -j1; the recorded variant runs in logs/ are the build evidence,
# and section B proves they were built from the trees a reader gets today.
# Clones live under ~/.cache (/tmp is noexec here) and are removed afterwards.
# Usage: fresh-clone.sh <postfiat-validator-installer-commit-sha> [<review id #45> <review id #46>]   (stdout; tee it)
set -uo pipefail
export TZ=UTC
PIN=${1:?usage: fresh-clone.sh <commit-sha> [<review id #45> <review id #46>]}
REV45=${2:-}; REV46=${3:-}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
PFD=https://github.com/postfiatorg/postfiatd.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/postfiatd-pr45-pr46
BASE=e395f28259ba8174c56fb2956683fb1ed4b952ba
MAIN=0085a1ff885d6a446369cf73a4430f75af22be55
HEAD45=55ccc0ac286ce884cc4b04bf5546139b954c5d36
HEAD46=a0c9520c6212b31ac2114815fccb864cd6732032
for tool in git curl sha256sum awk diff python3 cmp; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
anon_git() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"; }
WORK=$(mktemp -d "$HOME/.cache/pr4546fresh.XXXXXX"); chmod 755 "$WORK"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

echo "pr45/46 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
echo "## A. anonymous clone of the review repo, checksums"
echo "\$ git clone -q $REPO <tmp>/pvi && git -C <tmp>/pvi checkout -q $PIN"
if ! { anon_git clone -q "$REPO" "$WORK/pvi" && git -C "$WORK/pvi" checkout -q "$PIN"; }; then echo "clone failed"; exit 1; fi
check "HEAD = $PIN" [ "$(git -C "$WORK/pvi" rev-parse HEAD)" = "$PIN" ]
echo "\$ (cd $DIR && sha256sum -c SHA256SUMS)"
(cd "$WORK/pvi/$DIR" && sha256sum -c SHA256SUMS); rc=$?
check "sha256sum -c SHA256SUMS exit 0" [ $rc = 0 ]
check "SHA256SUMS lists every other file of the folder" \
  diff <(cd "$WORK/pvi/$DIR" && git ls-files | grep -vx SHA256SUMS | sort) \
       <(awk '{print $2}' "$WORK/pvi/$DIR/SHA256SUMS" | sed 's/^\*//' | sort)

echo "## B. anonymous postfiatd clone: pins and merge trees"
echo "\$ git clone -q $PFD <tmp>/postfiatd && git fetch -q origin pull/45/head:pr45 pull/46/head:pr46"
anon_git clone -q "$PFD" "$WORK/postfiatd" || { echo "postfiatd clone failed"; exit 1; }
p() { git -C "$WORK/postfiatd" "$@"; }
anon_git -C "$WORK/postfiatd" fetch -q origin pull/45/head:pr45 pull/46/head:pr46 || { echo "PR fetch failed"; exit 1; }
for s in $BASE $MAIN $HEAD45 $HEAD46; do check "commit $s present" p cat-file -e "$s^{commit}"; done
check "base $BASE is an ancestor of main" p merge-base --is-ancestor $BASE $MAIN
for n in 45 46; do
  h=HEAD$n; tip=$(p rev-parse "pr$n")
  echo "pr$n tip today=$tip pinned=${!h}"
  [ "$tip" = "${!h}" ] || echo "# note: PR #$n moved after the review; the review covers the pinned head"
  p worktree add -q --detach "$WORK/m$n" $MAIN || { echo "worktree failed"; exit 1; }
  git -C "$WORK/m$n" -c user.name=review -c user.email=review@invalid merge -q --no-ff --no-edit "${!h}"; rc=$?
  check "merge of #$n head onto main exit 0" [ $rc = 0 ]
  tree=$(git -C "$WORK/m$n" rev-parse 'HEAD^{tree}')
  rec=$(grep -h "^merge$n commit=" "$WORK/pvi/$DIR"/logs/*prepare*.log 2>/dev/null | head -1 | sed -n 's/.* tree=\([0-9a-f]*\).*/\1/p')
  echo "merge$n tree today=$tree recorded=${rec:-<none>}"
  check "merge$n tree = tree recorded by review-run.sh prepare" [ "${rec:-none}" = "$tree" ]
  echo "merge$n files vs main: $(git -C "$WORK/m$n" diff --name-only $MAIN HEAD | tr '\n' ' ')"
done

echo "## C. raw URLs pinned to $PIN (unauthenticated)"
while read -r f; do
  code=$(curl -s -o "$WORK/raw.bin" -w '%{http_code}' "$RAW/$PIN/$DIR/$f")
  same=no; cmp -s "$WORK/raw.bin" "$WORK/pvi/$DIR/$f" && same=identical
  echo "$code $same $RAW/$PIN/$DIR/$f"
  if [ "$code" != 200 ] || [ $same != identical ]; then echo "CHECK FAIL raw $f -> $code $same"; FAILS=$((FAILS + 1)); fi
done < <(git -C "$WORK/pvi/$DIR" ls-files)
echo "# raw URLs checked: $(git -C "$WORK/pvi/$DIR" ls-files | wc -l)"

review() { local n=$1 id=$2 head=$3
  echo "## D. PR #$n review $id (unauthenticated)"
  for u in "https://github.com/postfiatorg/postfiatd/pull/$n#pullrequestreview-$id" \
           "https://api.github.com/repos/postfiatorg/postfiatd/pulls/$n/reviews/$id"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$u"); echo "$code $u"
    [ "$code" = 200 ] || { echo "CHECK FAIL review URL -> $code"; FAILS=$((FAILS + 1)); }
  done
  curl -s -o "$WORK/review$n.json" "https://api.github.com/repos/postfiatorg/postfiatd/pulls/$n/reviews/$id"
  python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
print("review state=%s user=%s commit_id=%s submitted_at=%s" % (r["state"], r["user"]["login"], r["commit_id"], r["submitted_at"]))
for n, line in enumerate(r["body"].splitlines(), 1):
    print("review body L%d: %s" % (n, line))' "$WORK/review$n.json"
  check "PR #$n review is COMMENTED on $head" python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
sys.exit(r["state"] != "COMMENTED" or r["commit_id"] != sys.argv[2])' "$WORK/review$n.json" "$head"
}
[ -n "$REV45" ] && review 45 "$REV45" $HEAD45
[ -n "$REV46" ] && review 46 "$REV46" $HEAD46

echo
echo "FRESH CLONE $PIN fails=$FAILS"
[ "$FAILS" = 0 ]
