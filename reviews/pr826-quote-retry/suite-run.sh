#!/usr/bin/env bash
# Full postfiat-node lib test suite for the PR #826 review, at the PR head and at main + head merged, run side by
# side so the whole review stays within a ~6 h test budget. Default features (cargo test -p postfiat-node --lib),
# debug profile without debuginfo (CARGO_PROFILE_DEV_DEBUG=0), in throwaway rust:1.95.0-bookworm containers
# (--rm, --network none --offline after one dependency fetch, nice 15). Live postfiatd containers are only read.
# Usage: suite-run.sh <postfiatl1v2 clone> <scratch dir>
# The two lib test binaries are built one after the other (MEM, default 4500m), then both suites run at the same
# time, each in fresh-process chunks of CHUNK tests (2 threads, TEST_MEM each, in-container timeout); a test
# without a result line after its chunk is re-run alone once; one that still has no result is listed (NORESULT).
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C

BASE=276b64cbdb77b1e8acfc6445669561dc461f0d20   # PR #826 base = merge base with main
HEAD_=976fd84125543f303c5a42fc746fb287dc47bae7  # PR #826 head
MAIN=81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35   # postfiatl1v2 main (card pin)
UP=https://github.com/postfiatorg/postfiatl1v2.git
IMG=rust:1.95.0-bookworm
MEM=${MEM:-4500m}; TEST_MEM=${TEST_MEM:-2500m}; CPUS=${CPUS:-2}; TEST_CPUS=${TEST_CPUS:-1.5}; BUILD_JOBS=${BUILD_JOBS:-2}
CACHE=${PR826_CACHE:-$HOME/.cache/pr826}
CHUNK=${CHUNK:-50}; CHUNK_TIMEOUT=${CHUNK_TIMEOUT:-7200}; ALONE_TIMEOUT=${ALONE_TIMEOUT:-1800}
SUITE_LIMIT=${SUITE_LIMIT:-0}             # dev only: run just the first N listed tests (0 = all)
PKG=postfiat-node
MP=tests::fee_quote_pending_committed_payment
HERE=$(cd "$(dirname "$0")" && pwd)

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker sha256sum grep awk sed sort comm split wc; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
mkdir -p "$CACHE/rustup" "$CACHE/cargo" "$SCR/out"
OUT=$SCR/out

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*  ($(date -u +%FT%TZ))"; }
docker_c() { # <net> <tree> <mem> <workdir under /src> -- <cmd...>
  local net=$1 t=$2 mem=$3 wd=$4; shift 5
  mkdir -p "$SCR/target-$t/tmp"
  docker run --rm --network "$net" --cpus "$CPUS" --memory "$mem" --memory-swap "$mem" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target -e TMPDIR=/target/tmp \
    -e CARGO_BUILD_JOBS="$BUILD_JOBS" -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
    -v "$CACHE/rustup:/rustup" -v "$CACHE/cargo:/cargo" -v "$SCR/target-$t:/target" -v "$SCR/$t:/src" \
    -w "/src$wd" "$IMG" nice -n 15 "$@"
}
lib_results() { # <log...> : "<status> <name>" per test line
  sed -n -E 's/^test (.+) \.\.\. (ok|FAILED|ignored)(, .*)?$/\2 \1/p' "$@" | sort -k2
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
suite() { # <tree> <bin> : chunked full suite; writes $OUT/<tree>.txt (one summary line per chunk + totals)
  local t=$1 b=$2 L=$OUT/full-$1 c k names crc c0 s tn arc ast CPUS=$TEST_CPUS   # docker_c reads CPUS
  s=$(date +%s); mkdir -p "$L"
  docker_c none "$t" "$TEST_MEM" /crates/node -- "$b" --list --format terse >"$L/list.raw" 2>"$L/list.err"
  sed -n 's/: test$//p' "$L/list.raw" | sort >"$L/list"
  [ "$SUITE_LIMIT" -gt 0 ] && { head -n "$SUITE_LIMIT" "$L/list" >"$L/list.lim"; mv "$L/list.lim" "$L/list"; }
  echo "LIST $t tests=$(wc -l <"$L/list")"
  split -l "$CHUNK" -d -a 3 "$L/list" "$L/chunk-"
  for c in "$L"/chunk-[0-9][0-9][0-9]; do
    k=${c##*-}; mapfile -t names <"$c"; c0=$(date +%s)
    docker_c none "$t" "$TEST_MEM" /crates/node -- timeout -k 30 "$CHUNK_TIMEOUT" "$b" --exact --test-threads=2 "${names[@]}" \
      >"$c.log" 2>&1 </dev/null; crc=$?
    echo "CHUNK $t $k tests=${#names[@]} rc=$crc results=$(lib_results "$c.log" | wc -l) took=$(( $(date +%s) - c0 ))s ended=$(date -u +%TZ)"
  done
  lib_results "$L"/chunk-[0-9][0-9][0-9].log >"$L/results"
  awk '{print $2}' "$L/results" | sort -u | comm -23 "$L/list" - >"$L/noresult"
  while read -r tn; do
    docker_c none "$t" "$TEST_MEM" /crates/node -- timeout -k 30 "$ALONE_TIMEOUT" "$b" --exact --test-threads=1 "$tn" \
      >"$L/alone.tmp" 2>&1 </dev/null; arc=$?
    ast=$(lib_results "$L/alone.tmp" | awk '{print $1}'); echo "ALONE $t $tn -> ${ast:-no-result} rc=$arc"
    cat "$L/alone.tmp" >>"$L/alone.log"
  done <"$L/noresult"
  rm -f "$L/alone.tmp"
  [ -s "$L/noresult" ] && lib_results "$L/alone.log" >>"$L/results"
  sort -k2 -u "$L/results" -o "$L/results"
  awk '{print $2}' "$L/results" | comm -23 "$L/list" - >"$L/missing"
  echo "FULL $t listed=$(wc -l <"$L/list") passed=$(grep -c '^ok ' "$L/results") failed=$(grep -c '^FAILED ' "$L/results") ignored=$(grep -c '^ignored ' "$L/results") rerun_alone=$(wc -l <"$L/noresult") no_result=$(wc -l <"$L/missing") took=$(( $(date +%s) - s ))s"
}

BEFORE=$(live_nodes)
step "1. pins, trees (head; main + head merged), dependency fetch"
echo "# live node containers (before):"; echo "${BEFORE:-<none>}"
echo "sha256 review suite-run.sh $(sha256sum <"$HERE/suite-run.sh" | cut -d' ' -f1)"
echo "MEM=$MEM TEST_MEM=$TEST_MEM CPUS=$CPUS TEST_CPUS=$TEST_CPUS BUILD_JOBS=$BUILD_JOBS chunk=$CHUNK chunk_timeout=${CHUNK_TIMEOUT}s alone_timeout=${ALONE_TIMEOUT}s suite_limit=$SUITE_LIMIT"
echo "host: $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" 2>/dev/null | cut -c1-19)"
git ls-remote "$UP" refs/pull/826/head refs/heads/main | sed 's/^/ls-remote /'
git clone -q --no-checkout "$REPO" "$SCR/head" && {
  git -C "$SCR/head" cat-file -e "$HEAD_^{commit}" 2>/dev/null && git -C "$SCR/head" cat-file -e "$MAIN^{commit}" 2>/dev/null ||
    git -C "$SCR/head" fetch -q "$UP" "$MAIN" pull/826/head; } && git -C "$SCR/head" checkout -q --detach "$HEAD_"
check $? "head tree at $HEAD_"
[ "$(git -C "$SCR/head" merge-base "$HEAD_" "$MAIN")" = "$BASE" ]; check $? "merge base of head and main is the pinned base $BASE"
git clone -q --no-checkout "$SCR/head" "$SCR/merge" && git -C "$SCR/merge" fetch -q "$SCR/head" "$HEAD_" "$MAIN" 2>/dev/null
git -C "$SCR/merge" checkout -q --detach "$MAIN" &&
  git -C "$SCR/merge" -c user.name=review -c user.email=review@invalid merge -q --no-ff --no-edit "$HEAD_" >"$OUT/merge.log" 2>&1
check $? "head merges onto main $MAIN with no conflict"
echo "merge parents=$(git -C "$SCR/merge" log -1 --format=%P) tree=$(git -C "$SCR/merge" rev-parse 'HEAD^{tree}')"
[ "$(git -C "$SCR/merge" log -1 --format=%P)" = "$MAIN $HEAD_" ]; check $? "merge commit parents = main, head"
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
for t in head merge; do
  docker_c bridge "$t" "$MEM" "" -- cargo fetch --locked >"$OUT/fetch-$t.log" 2>&1; check $? "cargo fetch --locked ($t)"
done

step "2. lib test binaries (default features), head then merge"
declare -A BIN
for t in head merge; do
  docker_c none "$t" "$MEM" "" -- cargo test --locked --offline -p "$PKG" --lib --no-run >"$OUT/build-$t.log" 2>&1; rc=$?
  b=$(sed -n -E 's/.*Executable unittests src\/lib\.rs \((.*)\)$/\1/p' "$OUT/build-$t.log" | tail -1); BIN[$t]=/${b#*/}
  echo "BUILD $t rc=$rc compiled_$PKG=$(grep -c "Compiling $PKG v" "$OUT/build-$t.log") bin=${BIN[$t]} ended=$(date -u +%TZ)"
  [ "$rc" = 0 ] && [ -n "$b" ]; check $? "$t lib test binary built"
done

step "3. full suites, head and merge side by side (2 threads per chunk, $TEST_MEM each)"
suite head "${BIN[head]}" >"$OUT/head.txt" 2>&1 &
p1=$!
suite merge "${BIN[merge]}" >"$OUT/merge.txt" 2>&1 &
p2=$!
wait "$p1" "$p2"
for t in head merge; do
  cat "$OUT/$t.txt"
  L=$OUT/full-$t
  sed "s/^/NORESULT $t /" "$L/missing"
  awk '$1 == "FAILED" {print $2}' "$L/results" | while read -r tn; do
    echo "FAILSET $t $tn"
    cat "$L"/chunk-[0-9][0-9][0-9].log "$L"/alone.log 2>/dev/null | awk -v t="$tn" '$0 == "---- " t " stdout ----" {on = 1; next}
      on && (/^---- / || /^failures:$/) {exit} on && NF' | head -3 | sed "s/^/  PANIC $t /"
  done
  grep " $MP::" "$L/results" | sed "s/^/PR_TEST $t /"
  [ "$(grep -c '^ok ' "$L/results")" -gt 0 ]; check $? "$t: suite ran"
  n=$(grep -c " $MP::" "$L/results"); want=7; [ "$SUITE_LIMIT" -gt 0 ] && want=$n
  [ "$n" = "$want" ] && ! grep -q "^FAILED $MP::" "$L/results"; check $? "$t: the 7 always-compiled PR #826 tests ran in the suite and none failed ($n)"
done
awk '$1 == "FAILED" {print $2}' "$OUT/full-head/results" >"$OUT/fail-head"
awk '$1 == "FAILED" {print $2}' "$OUT/full-merge/results" >"$OUT/fail-merge"
comm -3 "$OUT/fail-head" "$OUT/fail-merge" | sed 's/^/FAILSET_DIFF /'
echo "failure sets: head=$(wc -l <"$OUT/fail-head") merge=$(wc -l <"$OUT/fail-merge") only-in-one=$(comm -3 "$OUT/fail-head" "$OUT/fail-merge" | wc -l)"

step "4. live nodes untouched"
AFTER=$(live_nodes); echo "# live node containers (after):"; echo "${AFTER:-<none>}"
[ "$BEFORE" = "$AFTER" ]; check $? "live node containers unchanged (name, state, start time, restarts)"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
