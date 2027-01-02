#!/usr/bin/env bash
# Fresh anonymous check of the published PR #971 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify reviews/pr971/SHA256SUMS, clone postfiatorg/postfiatl1v2 anonymously and
# confirm both pins, the 9-file diff and every pinned-head line cited in the README (cited-lines.tsv), then RE-RUN the
# edge checks from the clone: a new head-only workspace (git archive of the pinned head from the anonymous clone),
# toolchain install + `cargo fetch --locked`, and the cloned edge.sh + edge.patch, whose EDGE expected/actual lines must
# equal the ones in the committed logs/04-edge.log (with E1 pad= and the E3a transaction id masked). Finally every published file of the folder must return HTTP 200 as a
# raw URL pinned to the commit and be byte-identical to the clone, and (if given) the PR review must be a COMMENTED
# review by darkmatter-sudo on the PR's merged head (the rebased pin, identical patch-id).
# Usage: fresh-clone.sh <postfiat-validator-installer-commit-sha> [<review id>]   (stdout; tee it)
# Needs docker and the local image rust:1.95.0-bookworm (the one edge.sh uses), ~10 GiB free under ~/.cache and
# about 30-40 min (head lib + bin test builds at CARGO_BUILD_JOBS=1). Only the toolchain install and cargo fetch use the
# network; every build and test runs with --network none. No live node, key, wallet or RPC is touched.
# PR971_FRESH_SKIP_EDGE=1 skips section C (development runs only; the line "DEVELOPMENT RUN" marks such a transcript).
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}
PIN=${1:?usage: fresh-clone.sh <commit-sha> [<review id>]}
REV=${2:-}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
L1=https://github.com/postfiatorg/postfiatl1v2.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/pr971
PR=971
BASE=93e93e8dcc896b219899cafc9d7a90d84625f772
HEAD=f52f985e9e7ce1dddd76c88c0c73ded76e7e842a
# the PR was rebased (same patch-id) and merged with head ddd8edbe; GitHub files a review on a merged PR at that head
MERGED_HEAD=ddd8edbeea829f9f96fb75a2a2337de30500c30a
IMG=rust:1.95.0-bookworm
PRFILES="crates/node/src/consensus_artifacts.rs crates/node/src/lib_tests.rs crates/node/src/mempool_proposals.rs crates/node/src/tests/atomic_swap_consensus.rs crates/node/src/tests/fastpay_account_epoch.rs crates/node/src/tests/fits_block.rs crates/node/src/tests/genesis_external_lane_tests.rs crates/node/src/validator_loop.rs crates/node/src/validator_loop_session_share_tests.rs"
for tool in git curl sha256sum awk sed grep diff cmp docker tar python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
anon_git() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"; }
mkdir -p "$HOME/.cache" || exit 2
WORK=$(mktemp -d "$HOME/.cache/pr971fresh.XXXXXX") || exit 2
chmod 755 "$WORK"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
red() { sed -E "s#$WORK#<tmp>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }

echo "pr971 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
echo "bundle pin $PIN, postfiatl1v2 base $BASE head $HEAD"

echo; echo "## A. anonymous clone of the review repo, checksums"
echo "\$ git clone -q $REPO <tmp>/pvi && git -C <tmp>/pvi checkout -q $PIN"
if ! { anon_git clone -q "$REPO" "$WORK/pvi" && git -C "$WORK/pvi" checkout -q "$PIN"; }; then echo "clone failed"; exit 1; fi
check "HEAD = $PIN" [ "$(git -C "$WORK/pvi" rev-parse HEAD)" = "$PIN" ]
D=$WORK/pvi/$DIR
echo "\$ (cd $DIR && sha256sum -c SHA256SUMS)"
(cd "$D" && sha256sum -c SHA256SUMS) | sed 's/^/  /'
rc=${PIPESTATUS[0]}
check "sha256sum -c SHA256SUMS exit 0" [ "$rc" = 0 ]
check "SHA256SUMS lists every other file of the folder" \
  diff <(cd "$D" && git ls-files | grep -vx SHA256SUMS | sort) \
       <(awk '{print $2}' "$D/SHA256SUMS" | sed 's/^\*//' | sort)

echo; echo "## B. anonymous postfiatl1v2 clone: pins, diff, cited head lines"
echo "\$ git clone -q --filter=blob:none $L1 <tmp>/l1 && git fetch -q origin pull/$PR/head:pr$PR"
anon_git clone -q --filter=blob:none "$L1" "$WORK/l1" || { echo "postfiatl1v2 clone failed"; exit 1; }
p() { git -C "$WORK/l1" "$@"; }
anon_git -C "$WORK/l1" fetch -q origin "pull/$PR/head:pr$PR" || { echo "PR fetch failed"; exit 1; }
for s in $BASE $HEAD; do
  if ! p cat-file -e "$s^{commit}" 2>/dev/null; then anon_git -C "$WORK/l1" fetch -q origin "$s" 2>/dev/null; fi
  check "commit $s present" p cat-file -e "$s^{commit}"
done
check "head is one commit on top of base" [ "$(p rev-list --count "$BASE..$HEAD")" = 1 ]
tip=$(p rev-parse "pr$PR")
echo "pr$PR tip today=$tip pinned=$HEAD"
[ "$tip" = $HEAD ] || echo "# note: the PR was rebased after the pin; the review covers the pinned head (pins.sh log compares patch-ids)"
echo "\$ git diff --numstat $BASE $HEAD"
p diff --numstat $BASE $HEAD | sed 's/^/  /'
check "base..head changes exactly the 9 PR files" [ "$(p diff --name-only $BASE $HEAD | paste -sd' ')" = "$PRFILES" ]
echo "\$ for each cited-lines.tsv row: git show $HEAD:<path> | sed -n <line>p = cited text"
n=0 bad=0
while IFS=$'\t' read -r loc text; do
  [ -n "$loc" ] || continue
  n=$((n + 1))
  path=${loc%:*} line=${loc##*:}
  got=$(p show "$HEAD:$path" 2>/dev/null | sed -n "${line}p")
  if [ "$got" = "$text" ]; then echo "  ok   $loc"; else echo "  DIFF $loc: cited '$text' got '$got'"; bad=$((bad + 1)); fi
done < "$D/cited-lines.tsv"
check "cited-lines.tsv has rows ($n)" [ "$n" -gt 0 ]
check "every cited head line matches the pinned head ($bad differ)" [ "$bad" = 0 ]

echo; echo "## C. re-run the edge checks from the clone (new head-only workspace)"
if [ "${PR971_FRESH_SKIP_EDGE:-}" = 1 ]; then
  echo "DEVELOPMENT RUN: section C skipped (PR971_FRESH_SKIP_EDGE=1)"
else
  SCR=$WORK/scr OUT=$WORK/edge-out
  mkdir -p "$SCR/cargo" "$SCR/rustup" "$SCR/target" "$SCR/head" || exit 2
  echo "\$ git archive $HEAD | tar -x -C <tmp>/scr/head   (+ .git/HEAD stub, as build.sh does)"
  p archive "$HEAD" | tar -x -C "$SCR/head"
  check "head workspace extracted" [ -f "$SCR/head/Cargo.lock" ]
  mkdir -p "$SCR/head/.git/refs/heads" && echo "$HEAD" > "$SCR/head/.git/HEAD"
  touch -d "@$(p log -1 --format=%ct "$HEAD")" "$SCR/head/.git/HEAD"
  fetchbox() { docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" -v "$SCR/head:/src" \
    -w /src "$IMG" "$@"; }
  echo "\$ docker run ... $IMG bash -c 'rustup toolchain install; cargo fetch --locked'   (network)"
  fetchbox bash -c 'rustup toolchain install; cargo fetch --locked' > "$WORK/fetch.txt" 2>&1
  echo "  fetch rc=$? ($(wc -l < "$WORK/fetch.txt") lines; the offline check below is the gate)"
  check "offline toolchain present and dependencies fetched (--locked --offline)" \
    fetchbox bash -c 'cargo fetch --locked --offline >/dev/null 2>&1'
  echo "\$ bash $DIR/edge.sh <tmp>/scr <tmp>/edge-out"
  bash "$D/edge.sh" "$SCR" "$OUT" </dev/null > "$WORK/edge.log" 2>&1
  rc=$?
  red < "$WORK/edge.log" | sed 's/^/  | /'
  check "edge.sh exit 0 (rc=$rc)" [ "$rc" = 0 ]
  check "edge.sh ends with RESULT fails=0" grep -qE 'RESULT fails=0$' "$WORK/edge.log"
  # EDGE lines without the indentation. Two values depend on the throwaway keys each run generates and are masked:
  # E1's pad= (filler that brings the written form to exactly 3,000,000 bytes) and E3a's transaction id (64+ hex).
  edge_lines() { grep -oE 'EDGE E[0-9][a-z]? .*' "$1" | sed -E 's/ pad=[0-9]+ / pad=<n> /; s/[0-9a-f]{64,}/<id>/g'; }
  echo "\$ diff <(EDGE lines of committed logs/04-edge.log) <(EDGE lines of this run)"
  diff <(edge_lines "$D/logs/04-edge.log") <(edge_lines "$WORK/edge.log") | sed 's/^/  /'
  check "EDGE lines identical to the committed logs/04-edge.log, pad/id masked ($(edge_lines "$WORK/edge.log" | wc -l) lines)" \
    diff -q <(edge_lines "$D/logs/04-edge.log") <(edge_lines "$WORK/edge.log")
fi

echo; echo "## D. raw URLs pinned to $PIN: HTTP 200 and byte-identical"
n=0 bad=0
while read -r f; do
  n=$((n + 1))
  code=$(curl -s -o "$WORK/raw.bin" -w '%{http_code}' "$RAW/$PIN/$DIR/$f")
  if [ "$code" = 200 ] && cmp -s "$WORK/raw.bin" "$D/$f"; then :; else echo "  BAD $code $f"; bad=$((bad + 1)); fi
done < <(cd "$D" && git ls-files)
echo "  $n files fetched from $RAW/$PIN/$DIR/"
check "every file returns 200 and equals the clone ($bad bad of $n)" [ "$bad" = 0 ]
if [ -n "$REV" ]; then
  echo "\$ curl -s https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR/reviews/$REV"
  curl -s "https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/$PR/reviews/$REV" > "$WORK/rev.json"
  python3 -I - "$WORK/rev.json" <<'PYEOF' | sed 's/^/  /'
import json, sys
r = json.load(open(sys.argv[1]))
print("id", r.get("id"), "state", r.get("state"), "user", (r.get("user") or {}).get("login"), "commit_id", r.get("commit_id"))
print("first body line:", (r.get("body") or "").splitlines()[0] if r.get("body") else "")
PYEOF
  check "review is COMMENTED by darkmatter-sudo on the merged head $MERGED_HEAD" python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(0 if r.get("state") == "COMMENTED" and r.get("commit_id") == sys.argv[2]
         and (r.get("user") or {}).get("login") == "darkmatter-sudo" else 1)' "$WORK/rev.json" "$MERGED_HEAD"
fi

echo; echo "$(date -u +%FT%TZ) RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
