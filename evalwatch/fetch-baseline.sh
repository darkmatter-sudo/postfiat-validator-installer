#!/usr/bin/env bash
# Read-only: fetch the evalwatch baseline from the local Prometheus as raw query_range JSON (one file per query).
#   bash evalwatch/fetch-baseline.sh START END STEP OUTDIR      (START/END: RFC 3339 or unix seconds; STEP e.g. 60s,
#                                                                a Prometheus duration: it is also the max_over_time window)
# Writes OUTDIR/{rule_duration,rule_interval,rule_missed,rule_age,scrape_duration,scrape_samples}.json and
# OUTDIR/query.tsv (name, PromQL, start, end, step), then prints sha256 + series/point counts. Exit 2 on bad usage
# (including an END in the future or START >= END), 1 when Prometheus returns anything but success.
set -euo pipefail
[ $# -eq 4 ] || { echo "usage: $0 START END STEP OUTDIR" >&2; exit 2; }
START="$1"; END="$2"; STEP="$3"; OUT="$4"
MODE="${FETCH_MODE:-max}"   # max (the baseline) | instant (plain samples at each step: the control in drill/phase-check.sh)
case "$MODE" in max|instant) ;; *) echo "FETCH_MODE must be max or instant" >&2; exit 2 ;; esac
[[ "$STEP" =~ ^[1-9][0-9]*[smh]$ ]] || { echo "STEP must be a Prometheus duration such as 60s, 5m, 1h" >&2; exit 2; }
PROM="${PROM_URL:-http://127.0.0.1:9090}"
for t in curl jq sha256sum; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
to_epoch() { case "$1" in *[!0-9.]*) date -u -d "$1" +%s ;; *) printf '%.0f\n' "$1" ;; esac; }
if ! s_ep="$(to_epoch "$START")" || ! e_ep="$(to_epoch "$END")"; then echo "bad START/END" >&2; exit 2; fi
# query_range past "now" repeats each last sample for the 5 min lookback: eval ages then ramp up by STEP per point
[ "$e_ep" -le "$(date -u +%s)" ] || { echo "END is in the future: the window would hold lookback-extrapolated points" >&2; exit 2; }
[ "$s_ep" -lt "$e_ep" ] || { echo "START must be before END" >&2; exit 2; }
mkdir -p "$OUT"
# Gauges are fetched as max_over_time over one STEP, so every raw sample (scraped every 15 s) counts, not just the one
# at each step: plain 60 s sampling missed scrape spikes (logs/03-phase-check.log). The eval age is a sawtooth that
# the alert rule reads at its own 15 s phase, so it is taken at 1 s resolution (subquery). The counter and the
# constant interval need no window: their value at each step loses nothing.
queries=(
  "rule_duration	max_over_time(prometheus_rule_group_last_duration_seconds[$STEP])"
  "rule_interval	prometheus_rule_group_interval_seconds"
  "rule_missed	prometheus_rule_group_iterations_missed_total"
  "rule_age	max_over_time((time() - prometheus_rule_group_last_evaluation_timestamp_seconds)[$STEP:1s])"
  "scrape_duration	max_over_time(scrape_duration_seconds[$STEP])"
  "scrape_samples	max_over_time(scrape_samples_scraped[$STEP])"
)
if [ "$MODE" = instant ]; then
  queries=(
    "rule_duration	prometheus_rule_group_last_duration_seconds"
    "rule_interval	prometheus_rule_group_interval_seconds"
    "rule_missed	prometheus_rule_group_iterations_missed_total"
    "rule_age	time() - prometheus_rule_group_last_evaluation_timestamp_seconds"
    "scrape_duration	scrape_duration_seconds"
    "scrape_samples	scrape_samples_scraped"
  )
fi
printf 'name\tquery\tstart\tend\tstep\n' > "$OUT/query.tsv"
rc=0
for q in "${queries[@]}"; do
  name="${q%%	*}"; expr="${q#*	}"
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$expr" "$START" "$END" "$STEP" >> "$OUT/query.tsv"
  curl -sf -m 60 "$PROM/api/v1/query_range" --data-urlencode "query=$expr" --data-urlencode "start=$START" \
    --data-urlencode "end=$END" --data-urlencode "step=$STEP" | jq -S -c . > "$OUT/$name.json"
  st="$(jq -r .status "$OUT/$name.json")"
  [ "$st" = success ] || { echo "$name: status $st" >&2; rc=1; }
  echo "$(sha256sum "$OUT/$name.json" | cut -c1-64)  $name.json  series=$(jq '.data.result | length' "$OUT/$name.json") points=$(jq '[.data.result[].values | length] | add // 0' "$OUT/$name.json")"
done
exit "$rc"
