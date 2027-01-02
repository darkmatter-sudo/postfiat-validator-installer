#!/usr/bin/env bash
# Flake stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #971. The PR body says: "One test counts
# signature checks for the whole process and can fail when it runs beside others. It passes alone." The only test the
# PR adds that counts signature checks is tests::fits_block::size_before_signature; at the pin its counters
# (postfiat_crypto_provider::take_signature_verifications, mempool_pending_view::test_support::take_executor_runs)
# are thread_local, so parallel tests should not change them. This stage measures it, from the head lib test binary
# build.sh produced, N times in each mode:
#   alone     '--exact <test>' --test-threads 1
#   beside-3  the whole tests::fits_block:: module (11 runnable tests) --test-threads 3
#   beside-8  the same module --test-threads 8 (more interleaving than CPUs)
# Usage: flake.sh <bin dir> <out dir> [N, default 5]
#   <bin dir>  build.sh's <out dir>/bin (head-node-lib)
#   <out dir>  new or empty dir; receives one redacted transcript per run in runs/ and results.tsv
# Every run is a throwaway container of the local image rust:1.95.0-bookworm with --network none, --memory 4500m,
# --cpus 3, the binary mounted read-only and a 1800 s timeout. No live node, key, wallet or RPC is touched.
# PR971_FLAKE_TEST=<full test name> measures another test (development runs only).
# Prints per-mode pass counts for the measured test and any other test that failed, and ends with "RESULT fails=N";
# a fail is a harness problem only (missing binary, timeout, no "test result:" line, the measured test without a
# result line). A measured-test failure is a finding and is reported, not counted as a harness fail. Exit 0 iff N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

IMG=rust:1.95.0-bookworm
MEM=4500m
CPUS=3
TIMEOUT=1800
TEST=${PR971_FLAKE_TEST:-tests::fits_block::size_before_signature}
MODULE=tests::fits_block::

if [ $# -lt 2 ] || [ $# -gt 3 ]; then echo "usage: $0 <bin dir> <out dir> [N]" >&2; exit 2; fi
for tool in docker sha256sum awk sed grep timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
BINDIR=$(cd "$1" && pwd) || exit 2
BIN=head-node-lib
[ -x "$BINDIR/$BIN" ] || { echo "missing $BINDIR/$BIN (run build.sh)" >&2; exit 2; }
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
N=${3:-5}
case "$N" in '' | *[!0-9]* | 0) echo "N must be a positive integer" >&2; exit 2 ;; esac
mkdir -p "$OUT/runs" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
red() { sed -E "s#$BINDIR#<bin>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
run() { # <log> <args...>
  local log=$1 t0 wall
  shift
  t0=$(date +%s)
  {
    echo "# start $(date -u +%FT%TZ) load $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "# \$ $BIN $*"
    timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
      --cpus "$CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$BINDIR:/b:ro" "$IMG" \
      timeout "$TIMEOUT" "/b/$BIN" "$@" 2>&1
    echo "# exit $?"
  } > "$OUT/runs/.raw" 2>&1
  wall=$(( $(date +%s) - t0 ))
  red < "$OUT/runs/.raw" > "$log" && rm -f "$OUT/runs/.raw"
  echo "# wall ${wall}s" >> "$log"
}

echo "pr971 flake stage - $(date -u +%FT%TZ)"
echo "bundle: flake.sh=$(sha256sum "$0" | cut -c1-16)"
echo "host: $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), load $(cut -d' ' -f1-3 /proc/loadavg), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
[ -z "${PR971_FLAKE_TEST:-}" ] || echo "DEVELOPMENT RUN: measured test set by PR971_FLAKE_TEST"
echo "measured test: $TEST; N=$N per mode; runs: --network none --memory $MEM --cpus $CPUS, timeout ${TIMEOUT}s"
(cd "$BINDIR" && sha256sum "$BIN") | sed 's/^/  /'
listed=$(docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$BINDIR:/b:ro" "$IMG" \
  "/b/$BIN" --list "$MODULE" 2>/dev/null | sed -n 's/: test$//p')
grep -qxF "$TEST" <<< "$listed"; check $? "head lists $TEST"
echo "  $MODULE lists $(grep -c . <<< "$listed") tests"
printf 'mode\trun\ttest_status\tsummary\tother_failed\twall_s\n' > "$OUT/results.tsv"

for mode in alone beside-3 beside-8; do
  echo
  echo "## mode $mode"
  case $mode in
    alone) args=(--exact "$TEST" --test-threads 1) ;;
    beside-3) args=("$MODULE" --test-threads 3) ;;
    beside-8) args=("$MODULE" --test-threads 8) ;;
  esac
  for i in $(seq 1 "$N"); do
    log="$OUT/runs/$mode-$i.txt"
    run "$log" "${args[@]}"
    # children re-run this binary with --exact and print their own summaries first; the run's own is the last
    summary=$(grep '^test result:' "$log" | tail -1)
    [ -n "$summary" ]; check $? "$mode run $i produced a 'test result:' line"
    st=$(sed -nE "s/^test $TEST \.\.\. (ok|FAILED)$/\1/p" "$log" | tail -1)
    [ -n "$st" ] || { grep -qxF -- "---- $TEST stdout ----" "$log" && st=FAILED; }
    [ -n "$st" ]; check $? "$mode run $i: $TEST has a result line"
    other=$( { sed -nE 's/^test ([^ ]+) \.\.\. FAILED$/\1/p' "$log"; sed -nE 's/^---- ([^ ]+) stdout ----$/\1/p' "$log"; } \
      | grep -vxF "$TEST" | sort -u | paste -sd, -)
    wall=$(sed -n 's/^# wall //p' "$log" | tr -d s)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$mode" "$i" "${st:-missing}" "${summary:-none}" "${other:--}" "$wall" >> "$OUT/results.tsv"
    echo "  run $i: $TEST ${st:-missing}; ${summary:-NO RESULT LINE}; other failed: ${other:--} (runs/$mode-$i.txt)"
  done
done

echo
echo "## totals ($TEST passed / runs, per mode)"
awk -F'\t' 'NR > 1 {n[$1]++; if ($3 == "ok") ok[$1]++; if ($5 != "-") o[$1]++}
  END {for (m in n) printf "  %-9s %d/%d passed; runs with another test failed: %d\n", m, ok[m], n[m], o[m] + 0}' \
  "$OUT/results.tsv" | sort
echo "load at end $(cut -d' ' -f1-3 /proc/loadavg)"
echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
