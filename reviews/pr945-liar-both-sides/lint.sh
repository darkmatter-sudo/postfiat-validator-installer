#!/usr/bin/env bash
# Lint stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #945: `cargo fmt --check` and the PR's
# own clippy command at the head pin, offline, reusing the scratch dir that build.sh filled (toolchain, crates, target).
# Usage: lint.sh <build.sh scratch dir> <out dir>
#   <out dir>  new or empty dir; receives fmt.txt and clippy.txt (redacted)
# Same container limits as build.sh (--memory 4500m, --cpus 3, CARGO_BUILD_JOBS=1, --network none). No live node,
# key, wallet or RPC is touched. Prints CHECK ok/FAIL lines and ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=126c2baee4f6f71135a5aaf09ca1ecb86272764f
IMG=rust:1.95.0-bookworm
TEST=cobalt_v2_six_process
MEM=4500m
CPUS=3

if [ $# -ne 2 ]; then echo "usage: $0 <build.sh scratch dir> <out dir>" >&2; exit 2; fi
for tool in docker sha256sum sed grep; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
SCR=$(cd "$1" && pwd) || exit 2
for d in head rustup cargo target; do [ -d "$SCR/$d" ] || { echo "not a build.sh scratch dir: $SCR (no $d/)" >&2; exit 2; }; done
grep -qx "$HEAD" "$SCR/head/.git/HEAD" || { echo "$SCR/head is not the head pin $HEAD" >&2; exit 2; }
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <cmd...>: offline throwaway rust container on the head workspace
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" --cpus "$CPUS" --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
    -e CARGO_TARGET_DIR=/target -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never \
    -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -v "$SCR/rustup:/rustup" -v "$SCR/cargo:/cargo" \
    -v "$SCR/target:/target" -v "$SCR/head:/src" -w /src "$IMG" nice -n 15 "$@"
}

echo "pr945 lint stage - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "bundle: lint.sh=$(sha256sum "$0" | cut -c1-16)"
box bash -c 'cargo -V; cargo clippy -V; rustfmt -V' 2>&1 | sed 's/^/  /'

echo; echo "## cargo fmt --all -- --check"
box cargo fmt --all -- --check > "$OUT/fmt.raw" 2>&1; rc=$?
red < "$OUT/fmt.raw" > "$OUT/fmt.txt" && rm -f "$OUT/fmt.raw"
echo "fmt rc=$rc diff_lines=$(grep -c '^Diff in' "$OUT/fmt.txt")"
head -20 "$OUT/fmt.txt" | sed 's/^/  /'
check "$rc" "cargo fmt --check clean at head"

echo; echo "## cargo clippy -p postfiat-node --test $TEST --locked --offline -- -D warnings"
# A clippy result cached by an earlier lint run would print nothing for postfiat-node: touch the target test file so
# the test target is always re-checked (the build stage's binaries are already copied out, so this cannot affect them).
touch "$SCR/head/crates/node/tests/$TEST.rs"
t0=$(date +%s)
box cargo clippy -p postfiat-node --test "$TEST" --locked --offline -- -D warnings > "$OUT/clippy.raw" 2>&1; rc=$?
red < "$OUT/clippy.raw" > "$OUT/clippy.txt" && rm -f "$OUT/clippy.raw"
echo "clippy rc=$rc wall=$(( $(date +%s) - t0 ))s warnings=$(grep -c '^warning' "$OUT/clippy.txt") errors=$(grep -c '^error' "$OUT/clippy.txt")"
grep -E '^(warning|error)' "$OUT/clippy.txt" | head -10 | sed 's/^/  /'
tail -2 "$OUT/clippy.txt" | sed 's/^/  /'
check "$rc" "clippy -D warnings clean at head"
# cargo prints one line per package: "Compiling" when it also runs the build script, otherwise "Checking".
grep -Eq '^ *(Checking|Compiling) postfiat-node v' "$OUT/clippy.txt"; check $? "clippy actually checked postfiat-node"

echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
