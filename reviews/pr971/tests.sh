#!/usr/bin/env bash
# Test stage of the independent Linux review of postfiatorg/postfiatl1v2 PR #971: runs, by name, every test in the
# test modules the PR adds or changes, from the base and the head test binaries that build.sh (lib) and build-bin.sh
# (postfiat-node bin) produced, and classifies each test as
#   new-green / new-red   listed only at head, passed / failed at head
#   kept-green            listed at both pins, passed at both
#   kept-changed          listed at both pins, result differs (a regression or a fix: quoted)
#   kept-red              listed at both pins, failed at both
# Groups (binary | filter):
#   lib | tests::fits_block::                    new file (11 run + 4 #[ignore]d)
#   lib | tests::fastpay_account_epoch::         3 new tests + changed fixtures
#   lib | tests::atomic_swap_consensus::         helpers made pub(super)
#   lib | tests::genesis_external_lane_tests::   helper gained an extra-log variant
#   bin | validator_loop::tests::session_share:: 1 new peer test (too_large_is_refused)
# Usage: tests.sh <bin dir> <out dir> <scratch dir> [test threads, default 3]
#   <bin dir>  build.sh's <out dir>/bin after build-bin.sh (base/head-node-lib, base/head-node-bin)
#   <out dir>  new or empty dir; receives one redacted transcript per (group, pin) in runs/ and results.tsv
#   <scratch dir>  build.sh's <scratch dir>; its base/ and head/ git-archive workspaces are mounted read-only at /src
#              (the path the binaries were built at), so tests that read crates/node/testdata find their files
# Every run is a throwaway container of the local image rust:1.95.0-bookworm with --network none, --memory 4500m,
# --cpus 3, the binary and its pin's workspace mounted read-only and a 3600 s timeout. #[ignore]d tests are not run (they need two node
# binaries or are measurements); they are counted from --list --ignored. No live node, key, wallet or RPC is touched.
# PR971_GROUPS=<regex> limits the run to groups whose filter matches (development runs only; recorded runs run all).
# Prints per-group counts and ends with "RESULT fails=N"; a fail is a harness problem (missing binary, timeout, no
# "test result:" line, a listed test without a result line) or any test that is not green at head. Exit 0 only if N=0.
set -uo pipefail
export TZ=UTC LC_ALL=C.UTF-8
HOME=${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}

IMG=rust:1.95.0-bookworm
MEM=4500m
CPUS=3
TIMEOUT=3600
GROUPS_SPEC="lib|tests::fits_block::
lib|tests::fastpay_account_epoch::
lib|tests::atomic_swap_consensus::
lib|tests::genesis_external_lane_tests::
bin|validator_loop::tests::session_share::"
if [ -n "${PR971_GROUPS:-}" ]; then
  GROUPS_SPEC=$(grep -E -- "$PR971_GROUPS" <<< "$GROUPS_SPEC") || { echo "PR971_GROUPS matches no group" >&2; exit 2; }
fi

if [ $# -lt 3 ] || [ $# -gt 4 ]; then echo "usage: $0 <bin dir> <out dir> <scratch dir> [test threads]" >&2; exit 2; fi
for tool in docker sha256sum awk sed grep sort comm timeout; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "missing local docker image: $IMG" >&2; exit 2; }
BINDIR=$(cd "$1" && pwd) || exit 2
for b in head-node-lib base-node-lib head-node-bin base-node-bin; do
  [ -x "$BINDIR/$b" ] || { echo "missing $BINDIR/$b (run build.sh, then build-bin.sh)" >&2; exit 2; }
done
mkdir -p "$2" && OUT=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$OUT")" ] || { echo "not empty: $OUT" >&2; exit 2; }
SCR=$(cd "$3" && pwd) || exit 2
for pin in base head; do
  [ -f "$SCR/$pin/Cargo.toml" ] || { echo "missing $SCR/$pin workspace (run build.sh)" >&2; exit 2; }
done
THREADS=${4:-3}
case "$THREADS" in '' | *[!0-9]*) echo "test threads must be an integer" >&2; exit 2 ;; esac
mkdir -p "$OUT/runs" "$OUT/lists" || exit 2

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
red() { sed -E "s#$BINDIR#<bin>#g; s#$OUT#<out>#g; s#$SCR#<scratch>#g; s#(^|[ \"'=(:])$HOME/#\1<home>/#g"; }
box() { # <extra docker args...> -- <cmd...>
  local a=()
  while [ "$1" != -- ]; do a+=("$1"); shift; done
  shift
  docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" --cpus "$CPUS" --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$BINDIR:/b:ro" "${a[@]}" "$IMG" "$@"
}
list() { # <binary> <filter> [--ignored]: sorted test names
  box -- "/b/$1" --list "$2" ${3:+"$3"} 2>/dev/null | sed -n 's/: test$//p' | sort
}

echo "pr971 tests stage - $(date -u +%FT%TZ)"
echo "bundle: tests.sh=$(sha256sum "$0" | cut -c1-16)"
echo "host: $(nproc) cpus, $(awk '/MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo), load $(cut -d' ' -f1-3 /proc/loadavg), image $IMG $(docker image inspect -f '{{.Id}}' "$IMG" | cut -c1-19)"
[ -z "${PR971_GROUPS:-}" ] || echo "DEVELOPMENT RUN: groups limited by PR971_GROUPS='$PR971_GROUPS'"
echo "runs: --network none --memory $MEM --cpus $CPUS --test-threads $THREADS, timeout ${TIMEOUT}s, pin workspace ro at /src"
(cd "$BINDIR" && sha256sum head-node-lib base-node-lib head-node-bin base-node-bin) | sed 's/^/  /'
printf 'group\ttest\tbase\thead\tclass\n' > "$OUT/results.tsv"

while IFS='|' read -r kind filter; do
  g=$(echo "$filter" | sed 's/::$//; s/.*:://')
  echo
  echo "## group $g: $kind binary, filter '$filter'"
  for pin in base head; do
    list "$pin-node-$kind" "$filter" > "$OUT/lists/$g-$pin.all"
    list "$pin-node-$kind" "$filter" --ignored > "$OUT/lists/$g-$pin.ignored"
    comm -23 "$OUT/lists/$g-$pin.all" "$OUT/lists/$g-$pin.ignored" > "$OUT/lists/$g-$pin.run"
    echo "  $pin lists $(wc -l < "$OUT/lists/$g-$pin.all") ($(wc -l < "$OUT/lists/$g-$pin.run") run + $(wc -l < "$OUT/lists/$g-$pin.ignored") #[ignore]d)"
    [ "$pin" = base ] || { [ -s "$OUT/lists/$g-$pin.run" ]; check $? "$g: head lists runnable tests"; }
    log="$OUT/runs/$g-$pin.txt"
    if [ ! -s "$OUT/lists/$g-$pin.run" ]; then
      echo "# $pin lists no runnable test under $filter" > "$log"
      echo "  $pin: nothing to run"
      continue
    fi
    t0=$(date +%s)
    {
      echo "# $pin $kind $filter start $(date -u +%FT%TZ) load $(cut -d' ' -f1-3 /proc/loadavg)"
      echo "# \$ $pin-node-$kind '$filter' --test-threads $THREADS"
      timeout --kill-after 30 "$((TIMEOUT + 60))" docker run --rm --network none --memory "$MEM" --memory-swap "$MEM" \
        --cpus "$CPUS" --user "$(id -u):$(id -g)" -e HOME=/tmp -e RUST_BACKTRACE=0 -v "$BINDIR:/b:ro" -v "$SCR/$pin:/src:ro" -w /src "$IMG" \
        timeout "$TIMEOUT" "/b/$pin-node-$kind" "$filter" --test-threads "$THREADS" 2>&1
      echo "# exit $?"
    } > "$OUT/runs/.raw" 2>&1
    wall=$(( $(date +%s) - t0 ))
    red < "$OUT/runs/.raw" > "$log" && rm -f "$OUT/runs/.raw"
    echo "# wall ${wall}s" >> "$log"
    # some tests re-run this binary as a child process (--exact NAME), whose own "test result:" lines come first;
    # the run's own summary is the last one
    summary=$(grep '^test result:' "$log" | tail -1)
    echo "  $pin: exit=$(sed -n 's/^# exit //p' "$log" | tail -1) wall=${wall}s ${summary:-NO RESULT LINE} (runs/$g-$pin.txt)"
    [ -n "$summary" ]; check $? "$g $pin produced a 'test result:' line"
    done_n=$(echo "$summary" | awk '{for (i = 1; i <= NF; i++) if ($(i + 1) ~ /^(passed|failed);$/) n += $i} END {print n + 0}')
    [ "$done_n" -eq "$(wc -l < "$OUT/lists/$g-$pin.run")" ]
    check $? "$g $pin: summary passed+failed ($done_n) = runnable listed tests ($(wc -l < "$OUT/lists/$g-$pin.run"))"
    # per-test result lines; tests that print their own output may split "... ok" onto a later line, so take the
    # name/status pair from "test NAME ... STATUS" where present and from "---- NAME stdout ----" for failures
    sed -nE 's/^test ([^ ]+) \.\.\. (ok|FAILED|ignored)$/\1\t\2/p' "$log" | sort -u > "$OUT/lists/$g-$pin.status"
    sed -nE 's/^---- ([^ ]+) stdout ----$/\1\tFAILED/p' "$log" | sort -u >> "$OUT/lists/$g-$pin.status"
    sort -u -o "$OUT/lists/$g-$pin.status" "$OUT/lists/$g-$pin.status"
    missing=$(cut -f1 "$OUT/lists/$g-$pin.status" | sort -u | comm -23 "$OUT/lists/$g-$pin.run" - | wc -l)
    [ "$missing" -eq 0 ]; check $? "$g $pin: every runnable listed test has a result line ($missing missing)"
  done
  # classify every runnable test of the union
  sort -u "$OUT/lists/$g-base.run" "$OUT/lists/$g-head.run" | while read -r t; do
    st() { [ -f "$OUT/lists/$g-$1.status" ] || { echo absent; return; }
      s=$(awk -F'\t' -v t="$t" '$1 == t {print $2}' "$OUT/lists/$g-$1.status" | sort -u | paste -sd/)
      if [ -n "$s" ]; then echo "$s"; elif grep -qxF "$t" "$OUT/lists/$g-$1.all"; then echo missing; else echo absent; fi; }
    b=$(st base); h=$(st head)
    case "$b/$h" in
      absent/ok) c=new-green ;;
      absent/*) c=new-red ;;
      ok/ok) c=kept-green ;;
      FAILED/FAILED) c=kept-red ;;
      *) c=kept-changed ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\n' "$g" "$t" "$b" "$h" "$c" >> "$OUT/results.tsv"
  done
  awk -F'\t' -v g="$g" '$1 == g {n[$5]++} END {printf "  classes:"; for (c in n) printf " %s=%d", c, n[c]; print ""}' "$OUT/results.tsv"
  awk -F'\t' -v g="$g" '$1 == g && $5 ~ /^new-/ {printf "  %-11s %s (base %s, head %s)\n", $5, $2, $3, $4}' "$OUT/results.tsv"
  awk -F'\t' -v g="$g" '$1 == g && $5 !~ /^(new-green|kept-green)$/ {printf "  NOT GREEN %-12s %s (base %s, head %s)\n", $5, $2, $3, $4}' "$OUT/results.tsv"
  bad=$(awk -F'\t' -v g="$g" '$1 == g && $4 != "ok" {n++} END {print n + 0}' "$OUT/results.tsv")
  [ "$bad" -eq 0 ]; check $? "$g: every runnable test passes at head ($bad not ok)"
done <<< "$GROUPS_SPEC"

echo
echo "## totals (class count)"
awk -F'\t' 'NR > 1 {n[$5]++} END {for (c in n) printf "  %-12s %d\n", c, n[c]}' "$OUT/results.tsv" | sort
echo "  ignored at head (not run): $(cat "$OUT"/lists/*-head.ignored | wc -l)"
echo "load at end $(cut -d' ' -f1-3 /proc/loadavg)"
echo
echo "$(date -u +%FT%TZ) RESULT fails=$fails"
[ "$fails" -eq 0 ]
