#!/usr/bin/env bash
# Edge stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #976: applies edge.patch (one review-only
# test module, tests/full_blocks_review_edge.rs, plus its mod line in tests/full_blocks.rs) to a copy of build.sh's
# head workspace ("edge-head") and to a copy of ref.sh's reference workspace ("edge-ref" = base selection code + the
# PR's test files and hooks, built with PF_FILL_PEER=reference), builds the postfiat-node lib test binary of each, runs
# every edge test one at a time with --nocapture on both builds and grades the
# "EDGE <id> build=<b> <what> expected=<x> actual=<y> MATCH|DIFF" lines they print:
#   E1  exact limit: a list of 52 transfers (the most that fit) -> 52 on both builds
#   E2  limit+1: 53 -> head 52 (longest fitting prefix; adding entry 53 breaks the budget), base 26 (half)
#   E3  oversized first entry (every candidate padded past the byte limit by the PR's with_extra_bytes hook): each
#       entry is removed instead of blocking the queue; result NotFound "mempool has no valid pending transactions"
#   E4  protected place: 69 transfers + a root-signed Replace edit: no search, head packs what base packs (32 transfers,
#       the base result), edit kept
#   E5  base vs head packing: 1000 -> head 52 / base 34, 69 -> 52 / 34, 62 -> 52 / 31 (the PR body's 62-payment case);
#       every block a prefix of the list
#   E6  control: expects the head result (52 of 69) on both builds -> passes on edge-head, must FAIL on edge-ref
# Then E1, E3 and E4 must print identical expected/actual pairs on both builds (consensus-neutral cases).
# Usage: edge.sh <build.sh scratch dir> <out dir>
#   <build.sh scratch dir>  after build.sh and ref.sh exited 0; gets new edge-head/ and edge-ref/ workspaces
#   <out dir>               new or empty dir; receives build and run transcripts and bin/
# Same container limits as build.sh (--network none, --memory 4500m, 3 CPUs, CARGO_BUILD_JOBS=1); each edge test
# runs in a throwaway container with a 1800 s timeout. No live node, key, wallet or RPC is touched.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

HEAD=${PR976_HEAD:-0069019c09c10b1124769d3b32e80242780498c1}
BASE=${PR976_BASE:-411d00f4bb758d6a54b20210e11a61a2fd8b8f7c}
IMG=rust:1.95.0-bookworm
MEM=4500m
BUILD_CPUS=3
TIMEOUT=1800
FEAT=new-devnet-accounts
MOD=tests::full_blocks::review_edge::
PATCHED="crates/node/src/tests/full_blocks.rs crates/node/src/tests/full_blocks_review_edge.rs"
TESTS="e1_exact_limit e2_limit_plus_one e3_oversized_first_entry e4_protected_place e5_base_vs_head_packing e6_control_head_code_linked"

[ $# -eq 2 ] || { echo "usage: $0 <build.sh scratch dir> <out dir>" >&2; exit 2; }
for tool in docker git sha256sum awk sed grep touch cp find timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
PATCH=$HERE/edge.patch
[ -f "$PATCH" ] || { echo "missing $PATCH" >&2; exit 2; }
SCR=$(cd "$1" && pwd) || exit 2
for d in head ref cargo rustup target; do [ -d "$SCR/$d" ] || { echo "not a build.sh + ref.sh scratch dir (no $d/): $SCR" >&2; exit 2; }; done
[ "$(cat "$SCR/head/.git/HEAD" 2>/dev/null)" = "$HEAD" ] || { echo "head workspace is not $HEAD" >&2; exit 2; }
[ "$(cat "$SCR/ref/.git/HEAD" 2>/dev/null)" = "$BASE" ] || { echo "ref workspace is not built on base $BASE" >&2; exit 2; }
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
mkdir -p "$OUT/bin" "$OUT/runs" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#$HERE#<bundle>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <workspace> <PF_FILL_PEER value or -> <cmd...>: build container, --network none
  local ws=$1 peer=$2 env=()
  shift 2
  [ "$peer" = - ] || env=(-e "PF_FILL_PEER=$peer")
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
    --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e CARGO_TARGET_DIR=/target \
    -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 "${env[@]}" -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" \
    -v "$SCR/target:/target" -v "$SCR/$ws:/src" -w /src "$IMG" nice -n 15 "$@"
}

echo "pr976 edge stage - $(date -u +%FT%TZ)"
echo "head $HEAD base $BASE"
echo "bundle: edge.sh=$(sha256sum "$0" | cut -c1-16) edge.patch=$(sha256sum "$PATCH" | cut -c1-16)"
echo "build container: --memory $MEM --memory-swap $MEM --cpus $BUILD_CPUS, CARGO_BUILD_JOBS=1, debuginfo 0, --network none"

step "1. edge workspaces = head + edge.patch and ref + edge.patch (review tests only)"
# git apply inside a repo subdirectory skips paths outside it: read the numstat from / .
(cd / && git apply --numstat "$PATCH") | sed 's/^/  numstat | /'
files=$(cd / && git apply --numstat "$PATCH" | awk '{print $3}' | paste -sd' ')
[ "$files" = "$PATCHED" ]; check $? "patch touches only the two test files ($files)"
dels=$(cd / && git apply --numstat "$PATCH" | awk '{s += $2} END {print s + 0}')
[ "$dels" -eq 0 ]; check $? "patch only adds lines (deleted: $dels)"
for w in head ref; do
  rm -rf "$SCR/edge-$w" && cp -a "$SCR/$w" "$SCR/edge-$w" || exit 2
  (cd "$SCR/edge-$w" && git apply "$PATCH"); check $? "git apply edge.patch on the $w workspace"
  n=$(grep -c '^fn review_edge_e[0-9]_' "$SCR/edge-$w/crates/node/src/tests/full_blocks_review_edge.rs")
  [ "$n" -eq 6 ]; check $? "edge-$w: 6 edge test functions ($n)"
done
cmp -s "$SCR/edge-head/crates/node/src/tests/full_blocks.rs" "$SCR/edge-ref/crates/node/src/tests/full_blocks.rs"
check $? "edge-head and edge-ref carry the same full_blocks.rs (the PR's test file is identical in both)"

build() { # <head|ref>
  local w=$1 peer=- t0 rc exe
  [ "$w" = ref ] && peer=reference
  step "build edge-$w: $([ "$w" = ref ] && echo 'PF_FILL_PEER=reference ')cargo test -p postfiat-node --features $FEAT --lib --locked --offline --no-run"
  # the target dir is shared with the base, head and ref builds: touch every crate source so cargo rebuilds this one
  find "$SCR/edge-$w/crates/node/src" "$SCR/edge-$w/crates/mempool_dag/src" -name '*.rs' -exec touch {} +
  t0=$(date +%s)
  box "edge-$w" "$peer" bash -c "cargo test -p postfiat-node --features $FEAT --lib --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*/deps/postfiat_node-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" \
    > "$OUT/build-$w.raw" 2>&1
  rc=$?
  red < "$OUT/build-$w.raw" > "$OUT/build-$w.txt" && rm -f "$OUT/build-$w.raw"
  echo "build edge-$w: rc=$rc wall=$(( $(date +%s) - t0 ))s compiled=$(grep -cE '^ *(Compiling|Checking) ' "$OUT/build-$w.txt")"
  grep -E '^(error|warning)(\[|:)|SIGKILL' "$OUT/build-$w.txt" | head -10 | sed 's/^/  /'
  check "$rc" "edge-$w test binary built"
  grep -qE "^ *Compiling postfiat-node " "$OUT/build-$w.txt"; check $? "edge-$w build compiled postfiat-node (not served stale)"
  exe=$(grep -o '"executable":"[^"]*"' "$OUT/build-$w.txt" | tail -1 | sed 's/.*:"//; s/"$//')
  if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
    cp "$SCR$exe" "$OUT/bin/edge-$w"; check $? "edge-$w test binary copied"
  else
    check 1 "edge-$w test executable found ($exe)"
  fi
}
build head
build ref
(cd "$OUT/bin" && sha256sum ./*) | sed 's/^/  /'

step "2. run every edge test on both builds (--exact, --test-threads 1, --nocapture)"
run() { # <head|ref> <test> -> runs/<w>-<eN>.txt
  local w=$1 t=$2 s t0 rc
  s=$w-${t%%_*}
  [ -f "$OUT/bin/edge-$w" ] || { check 1 "$s: binary edge-$w present"; return; }
  t0=$(date +%s)
  {
    echo "# \$ edge-$w --exact ${MOD}review_edge_$t --test-threads 1 --nocapture   (start $(date -u +%FT%TZ))"
    timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
      --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$OUT/bin:/b:ro" \
      -v "$SCR/edge-$w:/src:ro" -w /src "$IMG" \
      timeout "$TIMEOUT" "/b/edge-$w" --exact "${MOD}review_edge_$t" --test-threads 1 --nocapture 2>&1
    echo "# exit $?"
  } > "$OUT/runs/.raw" 2>&1
  red < "$OUT/runs/.raw" > "$OUT/runs/$s.txt" && rm -f "$OUT/runs/.raw"
  rc=$(sed -n 's/^# exit //p' "$OUT/runs/$s.txt" | tail -1)
  echo "  $s: exit=$rc wall=$(( $(date +%s) - t0 ))s $(grep '^test result:' "$OUT/runs/$s.txt" | tail -1) (runs/$s.txt)"
  grep -oE 'EDGE .*' "$OUT/runs/$s.txt" | sed 's/^/    /'
}
for w in head ref; do for t in $TESTS; do run "$w" "$t"; done; done

step "3. expected vs actual"
passed() { grep -q '^test result: ok\. 1 passed; 0 failed' "$OUT/runs/$1.txt"; }
failed() { grep -q '^test result: FAILED\. 0 passed; 1 failed' "$OUT/runs/$1.txt"; }
edges() { grep -oE 'EDGE .*' "$OUT/runs/$1.txt"; }
for w in head ref; do
  for e in e1 e2 e3 e4 e5; do
    passed "$w-$e"; check $? "$w $e passed (1 passed, 0 failed)"
    n=$(edges "$w-$e" | grep -c " build=$w .* MATCH$")
    d=$(edges "$w-$e" | grep -c ' DIFF$')
    [ "$n" -gt 0 ] && [ "$d" -eq 0 ]; check $? "$w $e: every EDGE line MATCH ($n match, $d diff)"
  done
done
# the count expectations that differ between builds, checked on the printed lines themselves
has() { edges "$1" | grep -qE "$2"; }
has head-e2 '^EDGE E2 build=head list=53 count expected=52 actual=52 MATCH$'; check $? "E2 head: 52 of 53"
has ref-e2 '^EDGE E2 build=ref list=53 count expected=26 actual=26 MATCH$'; check $? "E2 ref (base code): 26 of 53"
has head-e2 '^EDGE E2 build=head list=53 next_entry_added budget_ok expected=false actual=false MATCH$'
check $? "E2 head: the 52-entry block plus entry 53 breaks the budget (52 is the longest fitting prefix)"
e5() { has head-e5 "^EDGE E5 build=head list=$1 count expected=52 actual=52 MATCH\$" &&
  has ref-e5 "^EDGE E5 build=ref list=$1 count expected=$2 actual=$2 MATCH\$"; }
check_e5() { e5 "$1" "$2"; check $? "E5 list=$1: head 52, base $2"; }
check_e5 1000 34
check_e5 69 34
check_e5 62 31
# control
passed head-e6; check $? "E6 control passes on edge-head (PR selection code linked)"
failed ref-e6 && has ref-e6 '^EDGE E6 build=ref .* expected=52 actual=34 DIFF$'
check $? "E6 control FAILS on edge-ref with actual=34 (base selection code linked)"
# consensus-neutral cases: identical expected/actual pairs on both builds
for e in e1 e3 e4; do
  a=$(edges "head-$e" | sed 's/ build=head / /'); b=$(edges "ref-$e" | sed 's/ build=ref / /')
  [ -n "$a" ] && [ "$a" = "$b" ]; check $? "$e: head and ref print the same $(echo "$a" | grep -c .) expected/actual pairs"
done
has head-e3 '^EDGE E3 build=head list=3 padded entries_left_in_queue expected=0 actual=0 MATCH$'
check $? "E3 head: the padded entries were removed from the queue (0 left)"

echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
