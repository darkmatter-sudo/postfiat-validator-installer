#!/usr/bin/env bash
# Reference stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #976: the PR's cross-version tests
# (#[ignore] "requires the reference proposer test binaries") start a second test binary named by PF_FILL_OLD_TEST /
# PF_FILL_OLD_PROPOSE, a "test build of public main" compiled with PF_FILL_PEER=reference (option_env!) that already
# contains the PR's test files. The PR ships no recipe for it, so this review builds one: the BASE workspace plus
# reference.patch, which adds only the PR's test-side changes (tests/full_blocks.rs, tests/full_blocks_kinds.rs, the
# lib_tests.rs module line, atomic_swap_consensus.rs fixture helper, validator_loop_tests.rs child test, the
# block_state_work.rs pub(crate) visibility) and the PR's three #[cfg(all(test, feature = "new-devnet-accounts"))] hook
# lines in select_mempool_batch, copied verbatim. Block selection code stays the base code.
# Reuses build.sh's scratch (base workspace, toolchain, fetched dependencies, target dir) and its container limits, then
# builds the postfiat-node lib and bin test binaries as bin/ref-node-lib and bin/ref-node-bin.
# Usage: ref.sh <build.sh scratch dir> <build.sh out dir>
#   Run after build.sh exited 0 with the same two dirs. reference.patch must sit next to this script.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

BASE=${PR976_BASE:-411d00f4bb758d6a54b20210e11a61a2fd8b8f7c}
IMG=rust:1.95.0-bookworm
MEM=4500m
BUILD_CPUS=3
FEAT=new-devnet-accounts
HERE=$(cd "$(dirname "$0")" && pwd)
PATCH=$HERE/reference.patch
# Every file reference.patch may touch, with its exact numstat (added, deleted).
ALLOWED="crates/node/src/block_state_work.rs 1 1
crates/node/src/lib_tests.rs 2 0
crates/node/src/mempool_proposals.rs 9 3
crates/node/src/tests/atomic_swap_consensus.rs 33 3
crates/node/src/tests/full_blocks.rs 878 0
crates/node/src/tests/full_blocks_kinds.rs 941 0
crates/node/src/validator_loop_tests.rs 76 0"

[ $# -eq 2 ] || { echo "usage: $0 <build.sh scratch dir> <build.sh out dir>" >&2; exit 2; }
for tool in docker git sha256sum awk sed grep touch cp find; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
[ -f "$PATCH" ] || { echo "missing $PATCH" >&2; exit 2; }
SCR=$(cd "$1" && pwd) && OUT=$(cd "$2" && pwd) || exit 2
for d in base cargo rustup target; do [ -d "$SCR/$d" ] || { echo "not a build.sh scratch dir (no $d/): $SCR" >&2; exit 2; }; done
[ -d "$OUT/bin" ] || { echo "not a build.sh out dir (no bin/): $OUT" >&2; exit 2; }
[ "$(cat "$SCR/base/.git/HEAD" 2>/dev/null)" = "$BASE" ] || { echo "base workspace is not $BASE" >&2; exit 2; }
rm -rf "$SCR/ref"
for b in ref-node-lib ref-node-bin; do rm -f "$OUT/bin/$b"; done

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <cmd...>: same throwaway container as build.sh, always --network none, reference workspace, PF_FILL_PEER set
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
    --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e CARGO_TARGET_DIR=/target \
    -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 -e PF_FILL_PEER=reference \
    -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" -v "$SCR/target:/target" \
    -v "$SCR/ref:/src" -w /src "$IMG" nice -n 15 "$@"
}

echo "pr976 ref stage - $(date -u +%FT%TZ)"
echo "base $BASE"
echo "bundle: ref.sh=$(sha256sum "$0" | cut -c1-16) reference.patch=$(sha256sum "$PATCH" | cut -c1-16)"
echo "build container: --memory $MEM --memory-swap $MEM --cpus $BUILD_CPUS, CARGO_BUILD_JOBS=1, debuginfo 0, --network none, PF_FILL_PEER=reference"

step "1. reference workspace = base + reference.patch"
cp -a "$SCR/base" "$SCR/ref"; check $? "copied the base workspace"
# git apply inside a repo subdirectory skips paths outside it: read the numstat from / .
NUM=$(cd / && git apply --numstat "$PATCH" | awk '{print $3, $1, $2}' | sort)
while IFS= read -r l; do echo "  numstat | $l"; done <<<"$NUM"
[ "$NUM" = "$(sort <<<"$ALLOWED")" ]; check $? "reference.patch touches exactly the 7 allowed files with the expected line counts"
(cd "$SCR/ref" && git apply "$PATCH"); check $? "git apply reference.patch on the base copy"
[ -f "$SCR/ref/crates/node/src/tests/full_blocks.rs" ] && [ -f "$SCR/ref/crates/node/src/tests/full_blocks_kinds.rs" ]
check $? "the PR's two new test files exist in the reference workspace (patch not skipped)"
# The only production-file change is the PR's three test hooks: every added mempool_proposals.rs line must be one of them.
ADDED=$(awk '/^\+\+\+ b\/crates\/node\/src\/mempool_proposals.rs/ {f=1; next} /^diff --git/ {f=0} f && /^\+/' "$PATCH")
while IFS= read -r l; do echo "  mempool_proposals.rs | $l"; done <<<"$ADDED"
BAD=$(grep -vxE '\+ *(#\[cfg\(all\(test, feature = "new-devnet-accounts"\)\)\]|let external_work = crate::tests::full_blocks::work\(external_work\);|let candidate = crate::tests::full_blocks::with_extra_bytes\(candidate\);|let refusal = refusal\.or_else\(crate::tests::full_blocks::growth_refusal\);|let refusal =|crate::block_state_work::batch_state_size_refusal\(finalized_state, &dry_run_ledger\)\?;|if let Some\(reason\) = refusal \{)' <<<"$ADDED")
[ -z "$BAD" ]; check $? "added mempool_proposals.rs lines are only the PR's cfg(test) hooks and the refusal binding they need"
[ "$(grep -c 'cfg(all(test, feature = "new-devnet-accounts"))' <<<"$ADDED")" -eq 3 ]; check $? "exactly 3 cfg(test) hook attributes added"
# git archive stamps files with the commit time and the target dir is shared with base/head: touch the whole crate.
find "$SCR/ref/crates/node/src" "$SCR/ref/crates/mempool_dag/src" -name '*.rs' -exec touch {} +

build() { # <name> <cargo args...>
  local name=$1 t0 rc exe
  shift
  step "build ref/$name: PF_FILL_PEER=reference cargo test $* --locked --offline --no-run"
  t0=$(date +%s)
  box bash -c "cargo test $* --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*/deps/postfiat_node-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" \
    > "$OUT/build-ref-$name.raw" 2>&1
  rc=$?
  red < "$OUT/build-ref-$name.raw" > "$OUT/build-ref-$name.txt" && rm -f "$OUT/build-ref-$name.raw"
  echo "build ref/$name: rc=$rc wall=$(( $(date +%s) - t0 ))s compiled=$(grep -cE '^ *(Compiling|Checking) ' "$OUT/build-ref-$name.txt")"
  grep -E '^error(\[|:)|SIGKILL' "$OUT/build-ref-$name.txt" | head -5 | sed 's/^/  /'
  check "$rc" "ref/$name test binary built"
  grep -qE "^ *Compiling postfiat-node " "$OUT/build-ref-$name.txt"; check $? "ref/$name build compiled postfiat-node (not served stale)"
  exe=$(grep -o '"executable":"[^"]*"' "$OUT/build-ref-$name.txt" | tail -1 | sed 's/.*:"//; s/"$//')
  if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
    cp "$SCR$exe" "$OUT/bin/ref-$name"; check $? "ref/$name test binary copied"
  else
    check 1 "ref/$name test executable found ($exe)"
  fi
}
build node-lib -p postfiat-node --features "$FEAT" --lib
build node-bin -p postfiat-node --features "$FEAT" --bin postfiat-node

step "2. test lists"
lists() { # <binary> <filter>
  docker run --rm --network none --user "$(id -u):$(id -g)" -v "$OUT/bin:/b:ro" "$IMG" "/b/$1" --list "$2" 2>/dev/null \
    | grep -c ': test$'
}
n=$(lists ref-node-lib tests::full_blocks::); echo "  ref-node-lib lists $n tests under 'tests::full_blocks::'"
[ "$n" -eq 25 ]; check $? "ref lib lists the same 25 full_blocks tests as head"
n=$(lists ref-node-lib tests::full_blocks::historical_proposer); [ "$n" -eq 1 ]; check $? "ref lib lists tests::full_blocks::historical_proposer"
n=$(lists ref-node-bin validator_loop::tests::full_blocks_propose); [ "$n" -eq 1 ]; check $? "ref bin lists validator_loop::tests::full_blocks_propose"
(cd "$OUT/bin" && sha256sum ./ref-*) | sed 's/^/  /'
for t in node-lib node-bin; do
  if [ ! -f "$OUT/bin/base-$t" ] || [ ! -f "$OUT/bin/head-$t" ]; then check 1 "base-$t and head-$t present"; continue; fi
  cmp -s "$OUT/bin/ref-$t" "$OUT/bin/base-$t"; [ $? -eq 1 ]; check $? "ref-$t differs from base-$t"
  cmp -s "$OUT/bin/ref-$t" "$OUT/bin/head-$t"; [ $? -eq 1 ]; check $? "ref-$t differs from head-$t"
done

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
