#!/usr/bin/env bash
# Diagnostic stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #945 (review-only, never proposed
# to the PR): copies the head workspace that build.sh extracted, applies diag.patch (two eprintln! lines: what the
# per-slot adversary delivered, and which attack-slot-k-done markers exist when the "never reached <phase>" stall
# fires), builds that test binary in the same container as build.sh, and runs it M times without a CPU limit.
# Question it answers: when head stalls before a phase marker, which slot's done-marker is missing and which side
# was not delivered.
# Usage: diag.sh <build.sh scratch dir> <out dir> [M runs, default 3]
#   <out dir>  new or empty dir; receives build-diag.txt, runs/diag-<i>.txt and the binary bin/diag-cobalt_v2_six_process
# Same build container as build.sh (--memory 4500m, --cpus 3, CARGO_BUILD_JOBS=1, --network none) and same run
# container as run.sh. No live node, key, wallet or RPC is touched. Ends with "RESULT fails=N" (harness problems only;
# test failures are the data); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

HEAD=126c2baee4f6f71135a5aaf09ca1ecb86272764f
IMG=rust:1.95.0-bookworm
BIN=cobalt_v2_six_process
TEST=six_processes_stagger_views_survive_external_kills_and_bootstrap_a_seventh
TFILE=crates/node/tests/$BIN.rs
MEM=4500m
BUILD_CPUS=3
TIMEOUT=1800

if [ $# -lt 2 ] || [ $# -gt 3 ]; then echo "usage: $0 <build.sh scratch dir> <out dir> [M]" >&2; exit 2; fi
for tool in docker patch sha256sum sed grep timeout cp strings awk; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
HERE=$(cd "$(dirname "$0")" && pwd) || exit 2
PATCH=$HERE/diag.patch
[ -f "$PATCH" ] || { echo "missing $PATCH" >&2; exit 2; }
SCR=$(cd "$1" && pwd) || exit 2
for d in head rustup cargo target; do [ -d "$SCR/$d" ] || { echo "not a build.sh scratch dir: $SCR (no $d/)" >&2; exit 2; }; done
grep -qx "$HEAD" "$SCR/head/.git/HEAD" || { echo "$SCR/head is not the head pin $HEAD" >&2; exit 2; }
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
M=${3:-3}
case "$M" in '' | *[!0-9]*) echo "M must be an integer" >&2; exit 2 ;; esac
mkdir -p "$OUT/bin" "$OUT/runs" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
red() { sed -E "s#$SCR#<scratch>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }

echo "pr945 diag stage - $(date -u +%FT%TZ)"
echo "head $HEAD"
echo "bundle: diag.sh=$(sha256sum "$0" | cut -c1-16) diag.patch=$(sha256sum "$PATCH" | cut -c1-16)"
echo "host: $(nproc) cpus, load $(cut -d' ' -f1-3 /proc/loadavg)"

echo; echo "## 1. diag workspace = head + diag.patch"
rm -rf "$SCR/diag" && cp -a "$SCR/head" "$SCR/diag"; check $? "head workspace copied"
patch -s -p1 -d "$SCR/diag" < "$PATCH"; check $? "diag.patch applies to head"
echo "  diff head..diag: $(diff -u "$SCR/head/$TFILE" "$SCR/diag/$TFILE" | grep -c '^[+-][^+-]') changed lines"

echo; echo "## 2. build diag: cargo test -p postfiat-node --test $BIN --locked --offline --no-run"
# Same mount path (/src) and target dir as head: touch so cargo cannot serve head's test binary as fresh.
touch "$SCR/diag/$TFILE"
t0=$(date +%s)
docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" --cpus "$BUILD_CPUS" --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
  -e CARGO_TARGET_DIR=/target -e CARGO_BUILD_JOBS=1 -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never \
  -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 -e RUST_BACKTRACE=0 -v "$SCR/rustup:/rustup" \
  -v "$SCR/cargo:/cargo" -v "$SCR/target:/target" -v "$SCR/diag:/src" -w /src "$IMG" nice -n 15 \
  bash -c "cargo test -p postfiat-node --test $BIN --locked --offline --no-run \
    --message-format=json-render-diagnostics > /tmp/b.json 2> /tmp/b.err; rc=\$?; cat /tmp/b.err; \
    grep -o '\"executable\":\"[^\"]*$BIN-[0-9a-f]*\"' /tmp/b.json | tail -1; exit \$rc" > "$OUT/build.raw" 2>&1
rc=$?
red < "$OUT/build.raw" > "$OUT/build-diag.txt" && rm -f "$OUT/build.raw"
echo "build diag: rc=$rc wall=$(( $(date +%s) - t0 ))s"
grep -E '^error(\[|:)|warning' "$OUT/build-diag.txt" | head -5 | sed 's/^/  /'
check "$rc" "diag test binary built"
grep -Eq '^ *Compiling postfiat-node ' "$OUT/build-diag.txt"; check $? "diag build compiled postfiat-node (not served stale)"
exe=$(grep -o '/target/[^"]*' "$OUT/build-diag.txt" | tail -1)
if [ -n "$exe" ] && [ -f "$SCR$exe" ]; then
  cp "$SCR$exe" "$OUT/bin/diag-$BIN"; check $? "diag test binary copied"
else
  check 1 "diag test executable found ($exe)"
fi
(cd "$OUT/bin" && sha256sum ./*) | sed 's/^/  /'
strings "$OUT/bin/diag-$BIN" | grep -q 'DIAG markers at stall'; check $? "diag binary contains the diag.patch strings"

echo; echo "## 3. $M unconstrained diag runs ($BIN --exact $TEST --test-threads 1 --nocapture)"
for i in $(seq 1 "$M"); do
  [ -x "$OUT/bin/diag-$BIN" ] || break
  log="$OUT/runs/diag-$i.txt"
  t0=$(date +%s)
  {
    echo "# diag run $i start $(date -u +%FT%TZ) load $(cut -d' ' -f1-3 /proc/loadavg)"
    timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
      --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$OUT/bin:/bin2:ro" "$IMG" \
      timeout "$TIMEOUT" "/bin2/diag-$BIN" --exact "$TEST" --test-threads 1 --nocapture 2>&1
    echo "# exit $?"
  } > "$OUT/runs/.raw" 2>&1
  red < "$OUT/runs/.raw" > "$log" && rm -f "$OUT/runs/.raw"
  echo "# wall $(( $(date +%s) - t0 ))s" >> "$log"
  if grep -q '^test result: ok\. 1 passed' "$log"; then result=PASS
  elif grep -q '^test result: FAILED\. 0 passed; 1 failed' "$log"; then result=FAIL
  else result=HARNESS; fi
  echo "RUN diag $i $result wall=$(sed -n 's/^# wall //p' "$log") $(grep -m1 -A1 'panicked at' "$log" | paste -sd ' ' | cut -c1-200)"
  grep -E '^killed |^DIAG markers' "$log" | sed 's/^/  /'
  grep -E '^DIAG adversary' "$log" | sed -E 's/^DIAG adversary slot ([0-9]+) delivered to ([0-9]+) .*side_false (\w+) side_true (\w+)$/\1 \2 \3 \4/' |
    awk '{d[$1] = d[$1] " " $2; f[$1] = $3; t[$1] = $4} END {for (k in d) printf "  slot %2d delivered to%s | side_false %s side_true %s\n", k, d[k], f[k], t[k]}' | sort -n -k2
  [ "$result" != HARNESS ]; check $? "diag $i produced a test result line"
done

echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
