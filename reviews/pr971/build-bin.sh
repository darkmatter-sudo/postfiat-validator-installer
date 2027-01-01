#!/usr/bin/env bash
# Second build stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #971: the PR's peer-relay test
# (validator_loop_session_share_tests.rs, module validator_loop::tests::session_share) is compiled into the
# postfiat-node BINARY target (main.rs declares validator_loop), not into the lib that build.sh builds. This stage
# reuses build.sh's scratch (workspaces, toolchain, fetched dependencies, target dir) and builds, at the head and at
# the base, `cargo test -p postfiat-node --features new-devnet-accounts --bin postfiat-node --no-run` under the same
# container limits (--network none, --memory 4500m, 3 CPUs, CARGO_BUILD_JOBS=1), then copies the two test binaries.
# Usage: build-bin.sh <build.sh scratch dir> <build.sh out dir>
#   Run after build.sh exited 0 with the same two dirs. Adds build-<pin>-node-bin.txt and bin/<pin>-node-bin.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

HEAD=${PR971_HEAD:-f52f985e9e7ce1dddd76c88c0c73ded76e7e842a}
BASE=${PR971_BASE:-93e93e8dcc896b219899cafc9d7a90d84625f772}
IMG=rust:1.95.0-bookworm
MEM=4500m
BUILD_CPUS=3
PRFILES="crates/node/src/consensus_artifacts.rs crates/node/src/lib_tests.rs crates/node/src/mempool_proposals.rs crates/node/src/tests/atomic_swap_consensus.rs crates/node/src/tests/fastpay_account_epoch.rs crates/node/src/tests/fits_block.rs crates/node/src/tests/genesis_external_lane_tests.rs crates/node/src/validator_loop.rs crates/node/src/validator_loop_session_share_tests.rs"
FEAT=new-devnet-accounts

[ $# -eq 2 ] || { echo "usage: $0 <build.sh scratch dir> <build.sh out dir>" >&2; exit 2; }
for tool in docker sha256sum awk sed grep touch cmp; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
SCR=$(cd "$1" && pwd) && OUT=$(cd "$2" && pwd) || exit 2
for d in head base cargo rustup target; do [ -d "$SCR/$d" ] || { echo "not a build.sh scratch dir (no $d/): $SCR" >&2; exit 2; }; done
[ -d "$OUT/bin" ] || { echo "not a build.sh out dir (no bin/): $OUT" >&2; exit 2; }
for pin in head base; do
  sha=$BASE; [ $pin = head ] && sha=$HEAD
  [ "$(cat "$SCR/$pin/.git/HEAD" 2>/dev/null)" = "$sha" ] || { echo "$pin workspace is not $sha" >&2; exit 2; }
  [ ! -e "$OUT/bin/$pin-node-bin" ] || { echo "exists, remove it first: $OUT/bin/$pin-node-bin" >&2; exit 2; }
done

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <workspace> <cmd...>: same throwaway container as build.sh, always --network none
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
    --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e CARGO_TARGET_DIR=/target \
    -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" \
    -v "$SCR/target:/target" \
    -v "$SCR/$1:/src" -w /src "$IMG" nice -n 15 "${@:2}"
}

echo "pr971 build-bin stage - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "bundle: build-bin.sh=$(sha256sum "$0" | cut -c1-16)"
echo "build container: --memory $MEM --memory-swap $MEM --cpus $BUILD_CPUS, CARGO_BUILD_JOBS=1, debuginfo 0, --network none"

for pin in head base; do
  step "build $pin/node-bin: cargo test -p postfiat-node --features $FEAT --bin postfiat-node --locked --offline --no-run"
  for f in $PRFILES; do [ -f "$SCR/$pin/$f" ] && touch "$SCR/$pin/$f"; done
  t0=$(date +%s)
  box "$pin" bash -c "cargo test -p postfiat-node --features $FEAT --bin postfiat-node --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*/deps/postfiat_node-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" \
    > "$OUT/build-$pin-node-bin.raw" 2>&1
  rc=$?
  red < "$OUT/build-$pin-node-bin.raw" > "$OUT/build-$pin-node-bin.txt" && rm -f "$OUT/build-$pin-node-bin.raw"
  echo "build $pin/node-bin: rc=$rc wall=$(( $(date +%s) - t0 ))s compiled=$(grep -cE '^ *(Compiling|Checking) ' "$OUT/build-$pin-node-bin.txt")"
  grep -E '^error(\[|:)|SIGKILL' "$OUT/build-$pin-node-bin.txt" | head -5 | sed 's/^/  /'
  check "$rc" "$pin/node-bin test binary built"
  grep -qE "^ *Compiling postfiat-node " "$OUT/build-$pin-node-bin.txt"; check $? "$pin/node-bin build compiled postfiat-node (not served stale)"
  exe=$(grep -o '"executable":"[^"]*"' "$OUT/build-$pin-node-bin.txt" | tail -1 | sed 's/.*:"//; s/"$//')
  if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
    cp "$SCR$exe" "$OUT/bin/$pin-node-bin"; check $? "$pin/node-bin test binary copied"
  else
    check 1 "$pin/node-bin test executable found ($exe)"
  fi
done

step "test lists"
lists() { # <binary> <filter>
  docker run --rm --network none --user "$(id -u):$(id -g)" -v "$OUT/bin:/b:ro" "$IMG" "/b/$1" --list "$2" 2>/dev/null \
    | grep -c ': test$'
}
for pin in head base; do
  [ -f "$OUT/bin/$pin-node-bin" ] || continue
  n=$(lists "$pin-node-bin" validator_loop::tests::session_share::)
  echo "  $pin-node-bin lists $(lists "$pin-node-bin" '') tests in total, $n under 'validator_loop::tests::session_share::'"
done
n=$(lists head-node-bin validator_loop::tests::session_share::session::too_large_is_refused)
[ "$n" -eq 1 ]; check $? "head lists validator_loop::tests::session_share::session::too_large_is_refused"
n=$(lists base-node-bin validator_loop::tests::session_share::session::too_large_is_refused)
[ "$n" -eq 0 ]; check $? "base does not list it (new test)"
(cd "$OUT/bin" && sha256sum ./*-node-bin) | sed 's/^/  /'
cmp -s "$OUT/bin/base-node-bin" "$OUT/bin/head-node-bin"; [ $? -eq 1 ]; check $? "base and head node-bin binaries differ"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
