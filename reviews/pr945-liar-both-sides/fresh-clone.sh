#!/usr/bin/env bash
# Fresh anonymous check of the published PR #945 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify reviews/pr945-liar-both-sides/SHA256SUMS, recount the per-run table from
# the committed run transcripts, clone postfiatorg/postfiatl1v2 anonymously and confirm both pins, the one-file diff
# (+40 -17) and the cited head lines, then confirm every published file of this folder returns HTTP 200 as a raw URL
# pinned to the commit and is byte-identical to the clone, and (if given) that the PR review returns HTTP 200 and is a
# COMMENTED review on the pinned head.
# No rebuild: build.sh takes ~20 min at -j1 plus the runs (~3.5 h); the recorded logs in logs/ are the build and run
# evidence, and section B proves the pins and lines they cite are what a reader gets today.
# Clones live under ~/.cache (/tmp is noexec here) and are removed afterwards.
# Usage: fresh-clone.sh <postfiat-validator-installer-commit-sha> [<review id>]   (stdout; tee it)
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
PIN=${1:?usage: fresh-clone.sh <commit-sha> [<review id>]}
REV=${2:-}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
L1=https://github.com/postfiatorg/postfiatl1v2.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/pr945-liar-both-sides
BASE=aaa15af82bbce0e9f02fb5654bd9f1205ae5339e
HEAD=126c2baee4f6f71135a5aaf09ca1ecb86272764f
FILE=crates/node/tests/cobalt_v2_six_process.rs
for tool in git curl sha256sum awk sed grep diff python3 cmp; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
anon_git() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"; }
WORK=$(mktemp -d "$HOME/.cache/pr945fresh.XXXXXX"); chmod 755 "$WORK"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

echo "pr945 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
echo "## A. anonymous clone of the review repo, checksums, per-run table"
echo "\$ git clone -q $REPO <tmp>/pvi && git -C <tmp>/pvi checkout -q $PIN"
if ! { anon_git clone -q "$REPO" "$WORK/pvi" && git -C "$WORK/pvi" checkout -q "$PIN"; }; then echo "clone failed"; exit 1; fi
check "HEAD = $PIN" [ "$(git -C "$WORK/pvi" rev-parse HEAD)" = "$PIN" ]
D=$WORK/pvi/$DIR
echo "\$ (cd $DIR && sha256sum -c SHA256SUMS)"
(cd "$D" && sha256sum -c SHA256SUMS); rc=$?
check "sha256sum -c SHA256SUMS exit 0" [ $rc = 0 ]
check "SHA256SUMS lists every other file of the folder" \
  diff <(cd "$D" && git ls-files | grep -vx SHA256SUMS | sort) \
       <(awk '{print $2}' "$D/SHA256SUMS" | sed 's/^\*//' | sort)
echo "\$ per pin/mode: runs, passes, failures (from logs/runs/*.txt test result lines)"
for pin in base head; do
  for mode in constrained unconstrained; do
    n=0 pass=0 fail=0
    for f in "$D"/logs/runs/run0[12]-"$mode"-*-"$pin".txt; do
      [ -e "$f" ] || continue
      n=$((n + 1))
      if grep -q '^test result: ok\. 1 passed' "$f"; then pass=$((pass + 1)); else fail=$((fail + 1)); fi
    done
    echo "  $pin $mode runs=$n pass=$pass fail=$fail"
  done
done
check "results.tsv has one row per run transcript" \
  [ "$(($(wc -l < "$D/logs/results.tsv") - 1))" = "$(find "$D/logs/runs" -name 'run0*.txt' | wc -l)" ]

echo "## B. anonymous postfiatl1v2 clone: pins, diff, cited head lines"
echo "\$ git clone -q --filter=blob:none $L1 <tmp>/l1 && git fetch -q origin pull/945/head:pr945"
anon_git clone -q --filter=blob:none "$L1" "$WORK/l1" || { echo "postfiatl1v2 clone failed"; exit 1; }
p() { git -C "$WORK/l1" "$@"; }
anon_git -C "$WORK/l1" fetch -q origin pull/945/head:pr945 || { echo "PR fetch failed"; exit 1; }
for s in $BASE $HEAD; do check "commit $s present" p cat-file -e "$s^{commit}"; done
check "merge-base(head, base) = base" [ "$(p merge-base $HEAD $BASE)" = $BASE ]
tip=$(p rev-parse pr945)
echo "pr945 tip today=$tip pinned=$HEAD"
[ "$tip" = $HEAD ] || echo "# note: PR #945 moved after the review; the review covers the pinned head"
echo "\$ git diff --numstat $BASE $HEAD"
p diff --numstat $BASE $HEAD
check "base..head = $FILE only, +40 -17" [ "$(p diff --numstat $BASE $HEAD)" = "40	17	$FILE" ]
echo "  sha256 $FILE at base $(p show "$BASE:$FILE" | sha256sum | cut -c1-64)"
echo "  sha256 $FILE at head $(p show "$HEAD:$FILE" | sha256sum | cut -c1-64)"
echo "\$ git show $HEAD:$FILE | grep -n (lines cited in README)"
p show "$HEAD:$FILE" > "$WORK/head.rs"
grep -nE '^const (WAIT|LIAR|CHANGE|RESTORE|SLOTS)|attack-slot-\{k\}-done|let both_waiting|fn side_delivered|never reached \{\}|if connected \|\| !self.attack_connected|attack_connected \|=|fs::write\(&self.done_marker|a\.side_delivered\(side\)' "$WORK/head.rs"
for want in '30:const WAIT' '59:fn view(i: usize, first: u64)' '382:            node.control(Control::ConfirmViewChange).unwrap();' \
            '396:                .join(format!("attack-slot-{k}-done"));' \
            '657:                if self.both_sides_delivered() && !self.done_marker.exists() {' \
            '812:                    .map(|k| Adversary::new(k, &signer, root.join(format!("attack-slot-{k}-done"))))' \
            '958:            root: tempfile::tempdir().unwrap(),' '983:            dir: self.root.path().join(i.to_string()),' \
            '56:const CHANGE' '57:const RESTORE' '218:const SLOTS' '391:            self.attack_connected |=' \
            '397:            if connected || !self.attack_connected || !done.exists()' '594:    fn side_delivered' \
            '658:                    fs::write(&self.done_marker' '664:        let both_waiting' \
            '830:                            a.side_delivered(side)' '1092:        let end = Instant::now() + WAIT * 5;' '1106:                assert!(Instant::now() < end, "validator {i} applied' \
            '1252:        let end = Instant::now() + WAIT * 3;' '1260:                panic!("never reached'; do
  # shellcheck disable=SC2016  # awk program, not shell
  check "head line ${want%%:*} as cited" awk -v w="$want" 'index($0, w) == 1 { f = 1 } END { exit !f }' \
    <(grep -n '' "$WORK/head.rs")
done

p show "$BASE:$FILE" > "$WORK/base.rs"
for want in '797:                        assert!(' '798:                            a.delivered.iter().any(|&i| {' \
            '807:                            }),' '1237:                panic!("never reached'; do
  # shellcheck disable=SC2016  # awk program, not shell
  check "base line ${want%%:*} as cited" awk -v w="$want" 'index($0, w) == 1 { f = 1 } END { exit !f }' \
    <(grep -n '' "$WORK/base.rs")
done
echo "\$ side_delivered body (head L596-604) vs base VerifyAttack closure (L799-807), a. -> self."
check "head L596-604 = base L799-807 with a. -> self." \
  diff <(sed -n 799,807p "$WORK/base.rs" | sed 's/a\.slot/self.slot/; s/^ *//; s/}),$/})/') \
       <(sed -n 596,604p "$WORK/head.rs" | sed 's/^ *//')

echo "## C. raw URLs pinned to $PIN (unauthenticated)"
while read -r f; do
  code=$(curl -s -o "$WORK/raw.bin" -w '%{http_code}' "$RAW/$PIN/$DIR/$f")
  same=no; cmp -s "$WORK/raw.bin" "$D/$f" && same=identical
  echo "$code $same $RAW/$PIN/$DIR/$f"
  if [ "$code" != 200 ] || [ $same != identical ]; then echo "CHECK FAIL raw $f -> $code $same"; FAILS=$((FAILS + 1)); fi
done < <(git -C "$D" ls-files)
echo "# raw URLs checked: $(git -C "$D" ls-files | wc -l)"

if [ -n "$REV" ]; then
  echo "## D. PR #945 review $REV (unauthenticated)"
  for u in "https://github.com/postfiatorg/postfiatl1v2/pull/945#pullrequestreview-$REV" \
           "https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/945/reviews/$REV"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$u"); echo "$code $u"
    [ "$code" = 200 ] || { echo "CHECK FAIL review URL -> $code"; FAILS=$((FAILS + 1)); }
  done
  curl -s -o "$WORK/review.json" "https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/945/reviews/$REV"
  python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
print("review state=%s user=%s commit_id=%s submitted_at=%s" % (r["state"], r["user"]["login"], r["commit_id"], r["submitted_at"]))
for n, line in enumerate(r["body"].splitlines(), 1):
    print("review body L%d: %s" % (n, line))' "$WORK/review.json"
  check "PR #945 review is COMMENTED on $HEAD" python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
sys.exit(r["state"] != "COMMENTED" or r["commit_id"] != sys.argv[2])' "$WORK/review.json" $HEAD
fi

echo
echo "FRESH CLONE $PIN fails=$FAILS"
[ "$FAILS" = 0 ]
