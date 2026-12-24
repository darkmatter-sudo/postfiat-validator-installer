#!/usr/bin/env bash
# suite-partial.sh <suite-run out dir>
# Read-only summary of a suite-run.sh step 3 that was stopped before it finished (review time budget).
# For each tree: the listed count, every chunk with a libtest summary line, every chunk without one, the
# per-test totals over the finished chunks, the failure set, and the PR #826 tests seen. Changes nothing.
set -uo pipefail
OUT=${1:?usage: suite-partial.sh <suite-run out dir>}
MP=tests::fee_quote_pending_committed_payment
for t in head merge; do
  L=$OUT/full-$t
  [ -s "$L/list" ] || { echo "ERROR $t: no test list in $L"; exit 2; }
  echo "== $t: listed=$(wc -l <"$L/list") chunks=$(find "$L" -maxdepth 1 -name 'chunk-[0-9][0-9][0-9]' | wc -l)"
  grep -h '^CHUNK ' "$OUT/$t.txt" || true
  done_logs=()
  for c in "$L"/chunk-[0-9][0-9][0-9]; do
    k=${c##*-}
    if [ ! -e "$c.log" ]; then
      echo "NOT_STARTED $t $k tests=$(wc -l <"$c")"
    elif s=$(grep -h '^test result: ' "$c.log" | tail -1) && [ -n "$s" ]; then
      echo "FINISHED $t $k $s"
      done_logs+=("$c.log")
    elif grep -q "^CHUNK $t $k " "$OUT/$t.txt"; then
      echo "NO_SUMMARY $t $k tests=$(wc -l <"$c") (chunk ended without a libtest summary; see its CHUNK line rc)"
    else
      echo "STOPPED $t $k tests=$(wc -l <"$c") (running when the run was stopped)"
    fi
  done
  # per-test results from every chunk log that exists (finished, killed or stopped), as suite-run.sh's lib_results reads them
  r=$(mktemp -p "${TMPDIR:-$HOME/.cache}")
  sed -n -E 's/^test (.+) \.\.\. (ok|FAILED|ignored)(, .*)?$/\2 \1/p' "$L"/chunk-[0-9][0-9][0-9].log | sort -k2 -u >"$r"
  echo "PARTIAL $t finished_chunks=${#done_logs[@]} tests_with_result=$(wc -l <"$r") of listed=$(wc -l <"$L/list") passed=$(grep -c '^ok ' "$r") failed=$(grep -c '^FAILED ' "$r") ignored=$(grep -c '^ignored ' "$r")"
  for c in "$L"/chunk-[0-9][0-9][0-9]; do [ -e "$c.log" ] && cat "$c"; done | sort | comm -23 - <(awk '{print $2}' "$r" | sort) | sed "s/^/NO_RESULT_IN_STARTED_CHUNK $t /"
  awk '$1 == "FAILED" {print "FAILSET " t " " $2}' t="$t" "$r"
  grep " $MP::" "$r" | sed "s/^/PR_TEST $t /"
  rm -f "$r"
done
