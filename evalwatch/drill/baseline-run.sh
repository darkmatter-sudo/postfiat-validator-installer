#!/usr/bin/env bash
# Recorded capture of the evalwatch baseline (task_f34f0ea4f65759682ddc73f23fa2c057, step 2). Read-only: only
# query_range calls against the local Prometheus; writes the three data folders below and prints CHECK lines.
#   1. evalwatch/baseline          START..END at 60 s: per-minute max_over_time, eval age at 1 s (the thresholds)
#   2. evalwatch/baseline/SUMMARY.md  baseline_summary.py over it (p50/p99/max per group and job)
#   3. evalwatch/baseline-fine     the last hour of the window at 5 s (same queries)
#   4. evalwatch/baseline-instant  the same hour at 60 s with FETCH_MODE=instant (plain step samples: the control)
#   5. phase_check.py: the baseline max >= the 5 s max for every series (graded); what instant sampling misses
#      (observed); derive_thresholds.py table from the baseline
#   bash evalwatch/drill/baseline-run.sh START END 2>&1 | tee LOG     (START/END RFC 3339, END not in the future)
set -uo pipefail
[ $# -eq 2 ] || { echo "usage: $0 START END" >&2; exit 2; }
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 2
export TZ=UTC
START="$1"; END="$2"
E="$(date -u -d "$END" +%s)" || exit 2
FS="$(date -u -d "@$((E - 3600))" +%FT%TZ)"
B=evalwatch/baseline; F=evalwatch/baseline-fine; I=evalwatch/baseline-instant
XRC=0
x() { echo "\$ $*"; eval "$*" 2>&1 | sed 's/^/  /'; XRC=${PIPESTATUS[0]}; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
echo "evalwatch baseline capture - $(date -u +%FT%TZ) - repo HEAD $(git rev-parse HEAD) (evalwatch/ tools clean: $(git diff --quiet HEAD -- evalwatch/*.py evalwatch/*.sh && echo yes || echo NO))"
for d in "$B" "$F" "$I"; do [ ! -e "$d" ] || { echo "$d exists - remove it first"; exit 2; }; done

echo; echo "== 1. baseline $START .. $END, 60 s step"
x "bash evalwatch/fetch-baseline.sh $START $END 60s $B"
check "baseline fetched (every query success)" "$XRC"
x "cat $B/query.tsv"
x "python3 -I evalwatch/drill/points.py $B"
check "every series of the 4 data files has 1441 points (24 h at 60 s, no gap)" "$([ "$XRC" = 0 ] && echo 0 || echo 1)"

echo; echo "== 2. summary"
x "python3 -I evalwatch/baseline_summary.py $B > $B/SUMMARY.md && sha256sum $B/SUMMARY.md && sed -n 1,3p $B/SUMMARY.md"
check "SUMMARY.md written" "$XRC"

echo; echo "== 3-4. the window's last hour: 5 s (fine) and plain 60 s samples (instant control)"
x "bash evalwatch/fetch-baseline.sh $FS $END 5s $F"
check "fine hour fetched" "$XRC"
x "FETCH_MODE=instant bash evalwatch/fetch-baseline.sh $FS $END 60s $I"
check "instant control hour fetched" "$XRC"

echo; echo "== 5. phase check and thresholds"
x "python3 -I evalwatch/phase_check.py $B $F $I"
check "phase_check.py exit 0 = RESULT PASS (no sampling phase exceeds the baseline maxima)" "$XRC"
x "python3 -I evalwatch/derive_thresholds.py $B"
check "thresholds derived from the baseline" "$XRC"
x "sha256sum $B/* $F/* $I/*"
echo; echo "baseline-run done $(date -u +%FT%TZ): RESULT $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
