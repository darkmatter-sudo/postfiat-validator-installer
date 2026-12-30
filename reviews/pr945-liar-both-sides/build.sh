#!/usr/bin/env bash
# Build stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #945 (secondfmaster, "test(cobalt-v2):
# hold slot tick until liar delivers both sides in six-process suite"): builds the cobalt_v2_six_process test binary
# at the base and at the head pin with --locked and CARGO_BUILD_JOBS=1, and records toolchain versions, the container
# limits and the SHA256 of each test binary (the suite re-executes its own binary for the six validator processes).
# Usage: build.sh <postfiatl1v2 clone> <scratch dir> <out dir>
#   <postfiatl1v2 clone>  any full clone of the public repo (the pinned commits are fetched by SHA)
#   <scratch dir>         new or empty dir (git-archive workspaces, cargo/rustup homes, target dir); >= 20 GiB free
#   <out dir>             new or empty dir; receives build transcripts and bin/ (copied test binaries)
# Network: git fetch of the public repo, plus one throwaway container of the local image rust:1.95.0-bookworm (never
# pulled here) that installs the pinned toolchain from rust-toolchain.toml (1.95.0 + clippy + rustfmt, which the image
# lacks) into a scratch RUSTUP_HOME and runs `cargo fetch --locked`. Every build runs with --network none, offline and --locked. No live
# node, key, wallet or RPC is touched. Debuginfo is off and one job: the postfiat-node lib compile is OOM-killed under
# the 4.5 GiB container cap otherwise.
# Base and head differ only in crates/node/tests/cobalt_v2_six_process.rs. Both workspaces are mounted at the same
# path and share one target dir; git archive stamps files with the commit time, so that file is touched before each
# build and the build log must show the test crate recompiled.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

PR=945
HEAD=126c2baee4f6f71135a5aaf09ca1ecb86272764f # PR head reviewed
BASE=aaa15af82bbce0e9f02fb5654bd9f1205ae5339e # PR base (main)
IMG=rust:1.95.0-bookworm
TEST=cobalt_v2_six_process
TFILE=crates/node/tests/$TEST.rs
MEM=4500m
BUILD_CPUS=3

[ $# -eq 3 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir> <out dir>" >&2; exit 2; }
for tool in git docker sha256sum awk sed grep df touch; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" "$3" && SCR=$(cd "$2" && pwd) && OUT=$(cd "$3" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "not empty: $SCR" >&2; exit 2; }
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
AVAIL_GIB=$(df -Pk "$SCR" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$AVAIL_GIB" -ge 20 ] || { echo "need >= 20 GiB free under $SCR (have $AVAIL_GIB)" >&2; exit 2; }
mkdir -p "$SCR/cargo" "$SCR/rustup" "$SCR/target" "$OUT/bin" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() { echo; echo "## $*"; }
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#$REPO#<l1v2>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <net|none> <workspace> <cmd...>: throwaway rust container as this user, workspace mounted at /src
  docker run --rm --network "$( [ "$1" = net ] && echo bridge || echo none )" --memory "$MEM" --memory-swap "$MEM" \
    --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin -e CARGO_TARGET_DIR=/target \
    -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never -e CARGO_PROFILE_DEV_DEBUG=0 \
    -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" \
    -v "$SCR/target:/target" \
    -v "$SCR/$2:/src" -w /src "$IMG" nice -n 15 "${@:3}"
}

echo "pr$PR build stage - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "base $BASE"
echo "bundle: build.sh=$(sha256sum "$0" | cut -c1-16)"
# shellcheck disable=SC1091
echo "host: $(. /etc/os-release && echo "$PRETTY_NAME"), $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
echo "build container: --memory $MEM --memory-swap $MEM --cpus $BUILD_CPUS, CARGO_BUILD_JOBS=1, debuginfo 0, --network none"

step "1. pins and workspaces"
git -C "$REPO" fetch -q origin "$HEAD" "$BASE" 2>/dev/null || echo "fetch by SHA failed (using local objects)"
git -C "$REPO" cat-file -e "$HEAD^{commit}" && git -C "$REPO" cat-file -e "$BASE^{commit}"
check $? "both pins present in the clone"
[ "$(git -C "$REPO" merge-base "$HEAD" "$BASE")" = "$BASE" ]; check $? "merge-base(head, base) = base"
DIFF=$(git -C "$REPO" diff --name-only "$BASE" "$HEAD")
echo "changed files: $DIFF"
[ "$DIFF" = "$TFILE" ]; check $? "base..head changes exactly $TFILE"
for pin in base head; do
  sha=$BASE; [ $pin = head ] && sha=$HEAD
  mkdir -p "$SCR/$pin" && git -C "$REPO" archive "$sha" | tar -x -C "$SCR/$pin"
  # crates/node build.rs declares rerun-if-changed=../../.git/HEAD: give the archive a stable stub
  mkdir -p "$SCR/$pin/.git/refs/heads" && echo "$sha" > "$SCR/$pin/.git/HEAD"
  touch -d "@$(git -C "$REPO" log -1 --format=%ct "$sha")" "$SCR/$pin/.git/HEAD"
  echo "$pin workspace: $(git -C "$REPO" log -1 --format='%H %cI %s' "$sha" | red)"
done
cmp -s "$SCR/base/Cargo.lock" "$SCR/head/Cargo.lock"; check $? "Cargo.lock identical at base and head"
sed 's/^/  toolchain file | /' "$SCR/head/rust-toolchain.toml"

step "2. toolchain install + cargo fetch --locked (network, head workspace)"
# rustup ends its install with "rustup is not installed at '/cargo'" (rc 1, it looks for itself under CARGO_HOME to
# add proxies) after the toolchain is in place; the offline clippy/rustfmt check below proves the install.
box net head bash -c 'rustup toolchain install; cargo fetch --locked' > "$OUT/fetch.raw" 2>&1; rc=$?
red < "$OUT/fetch.raw" > "$OUT/fetch.txt" && rm -f "$OUT/fetch.raw"
echo "fetch rc=$rc ($(wc -l < "$OUT/fetch.txt") lines)"
check "$rc" "cargo fetch --locked"
box none head bash -c 'rustc -Vv; cargo -V; cargo clippy -V; rustfmt -V' 2>&1 | sed 's/^/  /'
box none head bash -c 'cargo clippy -V && rustfmt -V' >/dev/null 2>&1; check $? "offline toolchain has clippy and rustfmt"

build() { # <pin>
  local t0 rc exe
  step "build $1: cargo test -p postfiat-node --test $TEST --locked --offline --no-run"
  touch "$SCR/$1/$TFILE"
  t0=$(date +%s)
  box none "$1" bash -c "cargo test -p postfiat-node --test $TEST --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*$TEST-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" > "$OUT/build-$1.raw" 2>&1
  rc=$?
  red < "$OUT/build-$1.raw" > "$OUT/build-$1.txt" && rm -f "$OUT/build-$1.raw"
  echo "build $1: rc=$rc wall=$(( $(date +%s) - t0 ))s compiled=$(grep -c '^ *Compiling ' "$OUT/build-$1.txt")"
  grep -E '^error(\[|:)|SIGKILL|warning: unused' "$OUT/build-$1.txt" | head -5 | sed 's/^/  /'
  check "$rc" "$1 test binary built"
  grep -q '^ *Compiling postfiat-node ' "$OUT/build-$1.txt"; check $? "$1 build compiled postfiat-node (test crate not served stale)"
  exe=$(grep -o '/target/[^"]*' "$OUT/build-$1.txt" | tail -1)
  if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
    cp "$SCR$exe" "$OUT/bin/$1-$TEST"; check $? "$1 test binary copied"
  else
    check 1 "$1 test executable found ($exe)"
  fi
}
build head
build base

step "3. binary hashes"
(cd "$OUT/bin" && sha256sum ./*) | sed 's/^/  /'
cmp -s "$OUT/bin/base-$TEST" "$OUT/bin/head-$TEST"; [ $? -eq 1 ]; check $? "base and head test binaries differ"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
