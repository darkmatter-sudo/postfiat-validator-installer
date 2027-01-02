#!/usr/bin/env bash
# Fresh anonymous check of the published PR #976 review: clone darkmatter-sudo/postfiat-validator-installer at a
# pinned commit with no credentials, verify reviews/pr976/SHA256SUMS, clone postfiatorg/postfiatl1v2 anonymously and
# confirm both pins, the 10-file diff, the merge commit (parents base + head, same stable patch-id) and every
# pinned-head line cited in the README (cited-lines.tsv), then RE-RUN the edge tests from the clone: new head and
# reference workspaces (git archive of the pinned head / base from the anonymous clone; reference = base + the cloned
# reference.patch, numstat-checked as ref.sh does), toolchain install + `cargo fetch --locked`, and the cloned edge.sh +
# edge.patch, whose EDGE expected/actual lines must equal the ones in the committed logs/04-edge.log (no masking: the
# lines hold only counts, booleans and error text). Finally every published file of the folder must return HTTP 200
# as a raw URL pinned to the commit and be byte-identical to the clone, and (if given) the PR review must be a
# COMMENTED review by darkmatter-sudo on the pinned head.
# Usage: fresh-clone.sh <postfiat-validator-installer-commit-sha> [<review id>]   (stdout; tee it)
# Needs docker and the local image rust:1.95.0-bookworm (the one edge.sh uses), ~10 GiB free under ~/.cache and
# about 40-60 min (edge-head and edge-ref lib test builds at CARGO_BUILD_JOBS=1). Only the toolchain install and cargo fetch use the
# network; every build and test runs with --network none. No live node, key, wallet or RPC is touched.
# PR976_FRESH_SKIP_EDGE=1 skips section C (development runs only; the line "DEVELOPMENT RUN" marks such a transcript).
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}
PIN=${1:?usage: fresh-clone.sh <commit-sha> [<review id>]}
REV=${2:-}
REPO=https://github.com/darkmatter-sudo/postfiat-validator-installer.git
L1=https://github.com/postfiatorg/postfiatl1v2.git
RAW=https://raw.githubusercontent.com/darkmatter-sudo/postfiat-validator-installer
DIR=reviews/pr976
PR=976
BASE=411d00f4bb758d6a54b20210e11a61a2fd8b8f7c
HEAD=0069019c09c10b1124769d3b32e80242780498c1
# merged unchanged (merge commit parents = base + head); GitHub files the review at the head
MERGE=a34e628c1ffbfb4243db286b1dc65a551e8d463d
IMG=rust:1.95.0-bookworm
PRFILES="crates/mempool_dag/src/lib.rs crates/node/src/block_state_work.rs crates/node/src/lib.rs crates/node/src/lib_tests.rs crates/node/src/mempool_proposals.rs crates/node/src/tests/atomic_swap_consensus.rs crates/node/src/tests/full_blocks.rs crates/node/src/tests/full_blocks_kinds.rs crates/node/src/validator_loop.rs crates/node/src/validator_loop_tests.rs"
for tool in git curl sha256sum awk sed grep diff cmp docker tar python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
FAILS=0
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
anon_git() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= "$@"; }
mkdir -p "$HOME/.cache" || exit 2
WORK=$(mktemp -d "$HOME/.cache/pr976fresh.XXXXXX") || exit 2
chmod 755 "$WORK"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
red() { sed -E "s#$WORK#<tmp>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }

echo "pr976 fresh clone - $(date -u +%FT%TZ) - $REPO @ $PIN"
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
check "merge base of head and base = base" [ "$(p merge-base "$HEAD" "$BASE")" = "$BASE" ]
if ! p cat-file -e "$MERGE^{commit}" 2>/dev/null; then anon_git -C "$WORK/l1" fetch -q origin "$MERGE" 2>/dev/null; fi
echo "\$ git log -1 --format='%H parents %P' $MERGE"
p log -1 --format='%H parents %P' "$MERGE" | sed 's/^/  /'
check "merge commit parents = base + head" [ "$(p log -1 --format=%P "$MERGE")" = "$BASE $HEAD" ]
pid() { p diff "$1" "$2" | git patch-id --stable | awk '{print $1}'; }
echo "  stable patch-id base..head $(pid "$BASE" "$HEAD"), merge^1..merge $(pid "$MERGE^1" "$MERGE")"
check "merge brings exactly the reviewed patch (same stable patch-id)" [ "$(pid "$BASE" "$HEAD")" = "$(pid "$MERGE^1" "$MERGE")" ]
tip=$(p rev-parse "pr$PR")
echo "pr$PR tip today=$tip pinned=$HEAD"
check "PR tip = pinned head" [ "$tip" = "$HEAD" ]
echo "\$ git diff --numstat $BASE $HEAD"
p diff --numstat $BASE $HEAD | sed 's/^/  /'
check "base..head changes exactly the 10 PR files" [ "$(p diff --name-only $BASE $HEAD | paste -sd' ')" = "$PRFILES" ]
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

echo; echo "## C. re-run the edge tests from the clone (new head and reference workspaces)"
if [ "${PR976_FRESH_SKIP_EDGE:-}" = 1 ]; then
  echo "DEVELOPMENT RUN: section C skipped (PR976_FRESH_SKIP_EDGE=1)"
else
  SCR=$WORK/scr OUT=$WORK/edge-out
  mkdir -p "$SCR/cargo" "$SCR/rustup" "$SCR/target" "$SCR/head" "$SCR/ref" || exit 2
  for w in head ref; do
    s=$HEAD; [ "$w" = ref ] && s=$BASE
    echo "\$ git archive $s | tar -x -C <tmp>/scr/$w   (+ .git/HEAD stub, as build.sh does)"
    p archive "$s" | tar -x -C "$SCR/$w"
    check "$w workspace extracted" [ -f "$SCR/$w/Cargo.lock" ]
    mkdir -p "$SCR/$w/.git/refs/heads" && echo "$s" > "$SCR/$w/.git/HEAD"
    touch -d "@$(p log -1 --format=%ct "$s")" "$SCR/$w/.git/HEAD"
  done
  # reference = base + reference.patch (the PR's test-side files and its three cfg(test) hooks), as ref.sh step 1
  echo "\$ (cd <tmp>/scr/ref && git apply $DIR/reference.patch); numstat:"
  (cd / && git apply --numstat "$D/reference.patch") | sed 's/^/  /'
  check "reference.patch touches the 7 files ref.sh allows" [ "$( (cd / && git apply --numstat "$D/reference.patch") | awk '{print $3}' | sort | paste -sd' ')" = "crates/node/src/block_state_work.rs crates/node/src/lib_tests.rs crates/node/src/mempool_proposals.rs crates/node/src/tests/atomic_swap_consensus.rs crates/node/src/tests/full_blocks.rs crates/node/src/tests/full_blocks_kinds.rs crates/node/src/validator_loop_tests.rs" ]
  check "git apply reference.patch on the base copy" bash -c "cd '$SCR/ref' && git apply '$D/reference.patch'"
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
  # EDGE lines without the indentation (counts, booleans and error text only: nothing run-dependent to mask)
  edge_lines() { grep -oE 'EDGE E[0-9] .*' "$1"; }
  echo "\$ diff <(EDGE lines of committed logs/04-edge.log) <(EDGE lines of this run)"
  diff <(edge_lines "$D/logs/04-edge.log") <(edge_lines "$WORK/edge.log") | sed 's/^/  /'
  check "EDGE lines identical to the committed logs/04-edge.log ($(edge_lines "$WORK/edge.log" | wc -l) lines)" \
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
  check "review is COMMENTED by darkmatter-sudo on the pinned head $HEAD" python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(0 if r.get("state") == "COMMENTED" and r.get("commit_id") == sys.argv[2]
         and (r.get("user") or {}).get("login") == "darkmatter-sudo" else 1)' "$WORK/rev.json" "$HEAD"
fi

echo; echo "$(date -u +%FT%TZ) RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
