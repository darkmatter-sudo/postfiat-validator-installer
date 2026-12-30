#!/usr/bin/env bash
# Run stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #945: runs the named six-process test
# from the base and head test binaries that build.sh produced, N times per pin under a CPU limit ("loaded runner")
# and M times per pin without one, base and head interleaved so a slow period hits both pins alike.
# Usage: run.sh <bin dir> <out dir> [N constrained per pin, default 5] [M unconstrained per pin, default 3]
#   <bin dir>  build.sh's <out dir>/bin (base-cobalt_v2_six_process, head-cobalt_v2_six_process)
#   <out dir>  new or empty dir; receives one redacted transcript per run (runs/) and results.tsv
# Every run is a fresh throwaway container of the local image rust:1.95.0-bookworm (the image that built the
# binaries) with --network none, --memory 4500m, the binary mounted read-only, the suite's own tempdir under the
# container's /tmp, and a 1800 s timeout. No live node, key, wallet or RPC is touched.
# Prints one RUN line per run and the per-pin/mode counts; ends with "RESULT fails=N" where a fail is a harness
# problem (missing binary, timeout, no test result line), NOT a test failure: test failures are the data and are
# counted and quoted. Exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8

IMG=rust:1.95.0-bookworm
BIN=cobalt_v2_six_process
TEST=six_processes_stagger_views_survive_external_kills_and_bootstrap_a_seventh
MEM=4500m
CPUS_CONSTRAINED=2 # "loaded runner": the seven test processes share two CPUs (a standard 2-vCPU CI runner)
TIMEOUT=1800

if [ $# -lt 2 ] || [ $# -gt 4 ]; then echo "usage: $0 <bin dir> <out dir> [N constrained] [M unconstrained]" >&2; exit 2; fi
for tool in docker sha256sum awk sed grep timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
BINDIR=$(cd "$1" && pwd) || exit 2
for pin in base head; do [ -x "$BINDIR/$pin-$BIN" ] || { echo "missing $BINDIR/$pin-$BIN" >&2; exit 2; }; done
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
N=${3:-5}
M=${4:-3}
case "$N$M" in *[!0-9]*) echo "N and M must be integers" >&2; exit 2 ;; esac
mkdir -p "$OUT/runs" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
red() { sed -E "s#$BINDIR#<bin>#g; s#$OUT#<out>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }

echo "pr945 run stage - $(date -u +%FT%TZ)"
echo "bundle: run.sh=$(sha256sum "$0" | cut -c1-16)"
echo "host: $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), load $(cut -d' ' -f1-3 /proc/loadavg), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
echo "test: $BIN --exact $TEST --test-threads 1 --nocapture"
echo "constrained: --cpus $CPUS_CONSTRAINED x $N per pin; unconstrained: no --cpus x $M per pin; --memory $MEM, --network none, timeout ${TIMEOUT}s"
(cd "$BINDIR" && sha256sum "base-$BIN" "head-$BIN") | sed 's/^/  /'
printf 'pin\tmode\trun\texit\twall_s\tresult\tfirst_failure_line\n' > "$OUT/results.tsv"

one() { # <pin> <mode> <i>
  local pin=$1 mode=$2 i=$3 log t0 rc wall result fl cpus=()
  [ "$mode" = constrained ] && cpus=(--cpus "$CPUS_CONSTRAINED")
  log="$OUT/runs/$mode-$i-$pin.txt"
  t0=$(date +%s)
  {
    echo "# $pin $mode run $i start $(date -u +%FT%TZ) cpus=${cpus[1]:-unlimited} load $(cut -d' ' -f1-3 /proc/loadavg)"
    timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
      "${cpus[@]}" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$BINDIR:/bin2:ro" "$IMG" \
      timeout "$TIMEOUT" "/bin2/$pin-$BIN" --exact "$TEST" --test-threads 1 --nocapture 2>&1
    echo "# exit $?"
  } > "$OUT/runs/.raw" 2>&1
  rc=$(sed -n 's/^# exit //p' "$OUT/runs/.raw" | tail -1)
  wall=$(( $(date +%s) - t0 ))
  red < "$OUT/runs/.raw" > "$log" && rm -f "$OUT/runs/.raw"
  echo "# wall ${wall}s" >> "$log"
  if grep -q '^test result: ok\. 1 passed' "$log"; then
    result=PASS
  elif grep -q '^test result: FAILED\. 0 passed; 1 failed' "$log"; then
    result=FAIL
  else
    result=HARNESS
  fi
  # first panic location + its message line (or the first error-looking line when there is no panic)
  fl=$(grep -m1 -A1 'panicked at' "$log" | paste -sd ' ' | cut -c1-300)
  [ -n "$fl" ] || fl=$(grep -m1 -E "assertion|Error|error:" "$log" | cut -c1-300)
  [ "$result" = PASS ] && fl=""
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pin" "$mode" "$i" "$rc" "$wall" "$result" "$fl" >> "$OUT/results.tsv"
  echo "RUN $pin $mode $i exit=$rc wall=${wall}s $result${fl:+ | $fl} (runs/$(basename "$log"))"
  [ "$result" != HARNESS ]; check $? "$pin $mode $i produced a test result line"
}

for i in $(seq 1 "$N"); do one base constrained "$i"; one head constrained "$i"; done
for i in $(seq 1 "$M"); do one base unconstrained "$i"; one head unconstrained "$i"; done

echo
echo "## counts (pin mode runs pass fail harness median_wall_s)"
awk -F'\t' 'NR > 1 {k = $1 " " $2; n[k]++; c[k, $6]++; w[k] = w[k] " " $5}
  END {for (k in n) {split(substr(w[k], 2), a, " "); m = asort(a); med = (m % 2) ? a[(m + 1) / 2] : (a[m / 2] + a[m / 2 + 1]) / 2;
    printf "  %-22s runs=%d pass=%d fail=%d harness=%d median_wall=%s\n", k, n[k], c[k, "PASS"] + 0, c[k, "FAIL"] + 0, c[k, "HARNESS"] + 0, med}}' \
  "$OUT/results.tsv" | sort
echo "load at end $(cut -d' ' -f1-3 /proc/loadavg)"
echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
