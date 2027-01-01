#!/usr/bin/env bash
# Edge stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #971: applies edge.patch (review-only
# tests, nothing else) to a copy of build.sh's head workspace, builds the postfiat-node lib and bin test binaries with
# it, runs the four edge checks one at a time with --nocapture, and grades the "EDGE <id> expected=... actual=..."
# lines they print:
#   E1  written-form bytes: one asset transaction at exactly the 3,000,000-byte block limit (not refused for size),
#       then one byte more (refused exceeds_block_limits, 0 signature checks)         lib tests::fits_block::review_edge_pr971
#   E2  account-work room: smallest room the block's budget functions accept for an appointment; admission refuses at
#       room-1 (and a block never selects it when forced into the list), admits at room and room+1 (and a block
#       carries it)                                                                  lib tests::fits_block::review_edge_pr971
#   E3  oversized entry relayed by another validator: refused exceeds_block_limits with 0 signature checks on the
#       admitting thread; control: the valid entry through the same path costs >= 1   bin validator_loop::tests::session_share
#   E4  a queued spending-limit edit that fits only on the prepaid budget is removed by the after-block prune once the
#       account's limit drops below it; control: prune keeps it while the limit is unchanged
# Usage: edge.sh <build.sh scratch dir> <out dir>
#   <build.sh scratch dir>  after build.sh (and build-bin.sh) exited 0; gets a new edge/ workspace (replaced if present)
#   <out dir>               new or empty dir; receives build and run transcripts and bin/
# Same container limits as build.sh (--network none, --memory 4500m, 3 CPUs, CARGO_BUILD_JOBS=1); each edge test
# runs in a throwaway container with a 1800 s timeout. No live node, key, wallet or RPC is touched.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

HEAD=${PR971_HEAD:-f52f985e9e7ce1dddd76c88c0c73ded76e7e842a}
IMG=rust:1.95.0-bookworm
MEM=4500m
BUILD_CPUS=3
TIMEOUT=1800
FEAT=new-devnet-accounts
LIBMOD=tests::fits_block::review_edge_pr971::
BINMOD=validator_loop::tests::session_share::session::review_edge_pr971::
PATCHED="crates/node/src/tests/fits_block.rs crates/node/src/validator_loop_session_share_tests.rs"
# The 9 PR files. All are touched before each build: the workspace copy keeps the head mtimes, and the shared target
# dir's last non-test lib build may be another pin's, which cargo would otherwise link into the bin test unchanged.
PRFILES="crates/node/src/consensus_artifacts.rs crates/node/src/lib_tests.rs crates/node/src/mempool_proposals.rs crates/node/src/tests/atomic_swap_consensus.rs crates/node/src/tests/fastpay_account_epoch.rs crates/node/src/tests/fits_block.rs crates/node/src/tests/genesis_external_lane_tests.rs crates/node/src/validator_loop.rs crates/node/src/validator_loop_session_share_tests.rs"

[ $# -eq 2 ] || { echo "usage: $0 <build.sh scratch dir> <out dir>" >&2; exit 2; }
for tool in docker git sha256sum awk sed grep touch cp timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
PATCH=$HERE/edge.patch
[ -f "$PATCH" ] || { echo "missing $PATCH" >&2; exit 2; }
SCR=$(cd "$1" && pwd) || exit 2
for d in head cargo rustup target; do [ -d "$SCR/$d" ] || { echo "not a build.sh scratch dir (no $d/): $SCR" >&2; exit 2; }; done
[ "$(cat "$SCR/head/.git/HEAD" 2>/dev/null)" = "$HEAD" ] || { echo "head workspace is not $HEAD" >&2; exit 2; }
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
mkdir -p "$OUT/bin" "$OUT/runs" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#$HERE#<bundle>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <cmd...>: build container on the edge workspace, --network none
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
    --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e CARGO_TARGET_DIR=/target \
    -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" \
    -v "$SCR/target:/target" -v "$SCR/edge:/src" -w /src "$IMG" nice -n 15 "$@"
}

echo "pr971 edge stage - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "bundle: edge.sh=$(sha256sum "$0" | cut -c1-16) edge.patch=$(sha256sum "$PATCH" | cut -c1-16)"
echo "build container: --memory $MEM --memory-swap $MEM --cpus $BUILD_CPUS, CARGO_BUILD_JOBS=1, debuginfo 0, --network none"

step "1. edge workspace = head + edge.patch (review tests only)"
rm -rf "$SCR/edge" && cp -a "$SCR/head" "$SCR/edge" || exit 2
git apply --numstat "$PATCH" | sed 's/^/  numstat | /'
files=$(git apply --numstat "$PATCH" | awk '{print $3}' | paste -sd' ')
[ "$files" = "$PATCHED" ]; check $? "patch touches only the two test files ($files)"
dels=$(git apply --numstat "$PATCH" | awk '{s += $2} END {print s + 0}')
[ "$dels" -eq 0 ]; check $? "patch only adds lines (deleted: $dels)"
(cd "$SCR/edge" && git apply "$PATCH"); check $? "git apply edge.patch on the head workspace"
n=$(grep -c '^ *fn e[0-9]_' "$SCR/edge/crates/node/src/tests/fits_block.rs" "$SCR/edge/crates/node/src/validator_loop_session_share_tests.rs" | awk -F: '{s += $2} END {print s}')
[ "$n" -eq 4 ]; check $? "4 edge test functions in the patched files ($n)"

build() { # <name> <cargo target args...>
  local name=$1 t0 rc exe f
  shift
  step "build edge/$name: cargo test -p postfiat-node --features $FEAT $* --locked --offline --no-run"
  for f in $PRFILES; do touch "$SCR/edge/$f"; done
  t0=$(date +%s)
  box bash -c "cargo test -p postfiat-node --features $FEAT $* --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*/deps/postfiat_node-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" \
    > "$OUT/build-$name.raw" 2>&1
  rc=$?
  red < "$OUT/build-$name.raw" > "$OUT/build-$name.txt" && rm -f "$OUT/build-$name.raw"
  echo "build edge/$name: rc=$rc wall=$(( $(date +%s) - t0 ))s compiled=$(grep -cE '^ *(Compiling|Checking) ' "$OUT/build-$name.txt")"
  grep -E '^(error|warning)(\[|:)|SIGKILL' "$OUT/build-$name.txt" | head -10 | sed 's/^/  /'
  check "$rc" "edge/$name test binary built"
  grep -qE "^ *Compiling postfiat-node " "$OUT/build-$name.txt"; check $? "edge/$name build compiled postfiat-node (not served stale)"
  exe=$(grep -o '"executable":"[^"]*"' "$OUT/build-$name.txt" | tail -1 | sed 's/.*:"//; s/"$//')
  if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
    cp "$SCR$exe" "$OUT/bin/edge-$name"; check $? "edge/$name test binary copied"
  else
    check 1 "edge/$name test executable found ($exe)"
  fi
}
build node-lib --lib
build node-bin --bin postfiat-node
(cd "$OUT/bin" && sha256sum ./*) | sed 's/^/  /'

step "2. run the edge tests one at a time (--exact, --test-threads 1, --nocapture)"
run() { # <binary> <full test name> <short>
  local bin=$1 t=$2 s=$3 t0 rc
  [ -f "$OUT/bin/$bin" ] || { check 1 "$s: binary $bin present"; return; }
  t0=$(date +%s)
  {
    echo "# \$ $bin --exact $t --test-threads 1 --nocapture   (start $(date -u +%FT%TZ))"
    timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
      --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$OUT/bin:/b:ro" "$IMG" \
      timeout "$TIMEOUT" "/b/$bin" --exact "$t" --test-threads 1 --nocapture 2>&1
    echo "# exit $?"
  } > "$OUT/runs/.raw" 2>&1
  red < "$OUT/runs/.raw" > "$OUT/runs/$s.txt" && rm -f "$OUT/runs/.raw"
  rc=$(sed -n 's/^# exit //p' "$OUT/runs/$s.txt" | tail -1)
  echo "  $s: exit=$rc wall=$(( $(date +%s) - t0 ))s $(grep -m1 '^test result:' "$OUT/runs/$s.txt") (runs/$s.txt)"
  grep -oE 'EDGE .*' "$OUT/runs/$s.txt" | awk '!seen[$0]++' | sed 's/^/    /'
  grep -q '^test result: ok\. 1 passed; 0 failed' "$OUT/runs/$s.txt"; check $? "$s passed (1 passed, 0 failed)"
}
run edge-node-lib "${LIBMOD}e1_written_bytes_exact_and_plus_one" e1
run edge-node-lib "${LIBMOD}e2_work_exact_boundary_matches_block" e2
run edge-node-bin "${BINMOD}e3_oversized_peer_entry_refused_before_signature_check" e3
run edge-node-lib "${LIBMOD}e4_spending_limit_change_makes_queued_edit_unfit" e4
# control: the PR's own peer test passes from the edge bin only if that bin links the head (PR) library
run edge-node-bin validator_loop::tests::session_share::session::too_large_is_refused control-pr-peer-test
grep -qE 'mempool refused [0-9a-f]+: exceeds_block_limits' "$OUT/runs/control-pr-peer-test.txt"
check $? "control: edge bin refuses the PR's oversized peer entry with exceeds_block_limits (head library linked)"

step "3. expected vs actual"
has() { grep -qE "$2" "$OUT/runs/$1.txt"; }
has e1 '(^|\.\.\. )EDGE E1a written=LIMIT expected=not-refused-for-size actual=' && ! has e1 '(^|\.\.\. )EDGE E1a .*actual=refused\(exceeds_block_limits\)'
check $? "E1a exactly 3,000,000 written bytes: not refused for size"
has e1 '(^|\.\.\. )EDGE E1b written=LIMIT\+1 .*actual=refused\(exceeds_block_limits\),sig_checks=0$'
check $? "E1b 3,000,001 written bytes: refused exceeds_block_limits, 0 signature checks"
has e2 '(^|\.\.\. )EDGE E2 room=[0-9]+ expected=refused\(exceeds_block_limits\) actual=refused\(exceeds_block_limits\)$'
check $? "E2 room-1: admission refused exceeds_block_limits"
has e2 '(^|\.\.\. )EDGE E2 room=[0-9]+ forced-into-list expected=not-selected actual=.* selected=0 '
check $? "E2 room-1: forced into the list, no block selects it"
[ "$(grep -cE '(^|\.\.\. )EDGE E2 room=[0-9]+ expected=admitted actual=admitted$' "$OUT/runs/e2.txt")" -eq 2 ]
check $? "E2 room and room+1: admitted"
[ "$(grep -cE '(^|\.\.\. )EDGE E2 room=[0-9]+ block expected=carries-it actual=carries-it$' "$OUT/runs/e2.txt")" -eq 2 ]
check $? "E2 room and room+1: the next block carries it"
has e3 '(^|\.\.\. )EDGE E3a .*actual=refused=1,admitted=0,detail=\[".*: exceeds_block_limits"\],sig_checks=0$'
check $? "E3a oversized peer entry: refused exceeds_block_limits, 0 signature checks"
has e3 '(^|\.\.\. )EDGE E3b .*actual=admitted=1,refused=0,detail=\[\],sig_checks=[1-9][0-9]*$'
check $? "E3b control valid peer entry: admitted, >= 1 signature check (the counter sees this path)"
has e4 '(^|\.\.\. )EDGE E4a .*expected=admitted actual=admitted$'; check $? "E4a lowering edit admitted at room 1"
has e4 '(^|\.\.\. )EDGE E4b .*prune expected=0 actual=0$'; check $? "E4b control: prune keeps it while the limit is unchanged"
has e4 '(^|\.\.\. )EDGE E4c .*prepaid-eligible=false\): prune expected=1,list-empty actual=1,left=0$'
check $? "E4c limit lowered below it: prune removes it"
has e4 'mempool removed [0-9a-f]+: exceeds_block_limits'; check $? "E4c removal logged with reason exceeds_block_limits"

echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
