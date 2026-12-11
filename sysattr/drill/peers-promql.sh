#!/usr/bin/env bash
# task_ac677 verification 18: exact PromQL + returned values for pft_statewatch_peers (sentry)
# over the BEFORE 02 window, the AFTER 15 window and the 7-day baseline at the decision point.
set -uo pipefail
P=http://127.0.0.1:9090
S='pft_statewatch_peers{container="postfiatd-sentry"}'
OUT=${1:?outdir}
mkdir -p "$OUT"
echo "# recorded $(date -u +%FT%TZ) prometheus=$P (validator; sentry series pulled from the sentry textfile)"

rng() { # name start end step
  local f="$OUT/$1.json"
  echo
  echo "\$ curl -s $P/api/v1/query_range --data-urlencode 'query=$S' --data-urlencode start=$2 --data-urlencode end=$3 --data-urlencode step=$4"
  curl -s "$P/api/v1/query_range" --data-urlencode "query=$S" --data-urlencode "start=$2" \
    --data-urlencode "end=$3" --data-urlencode "step=$4" >"$f"
  echo "# status=$(jq -r .status "$f") series=$(jq '.data.result|length' "$f") points=$(jq '.data.result[0].values|length' "$f") sha256=$(sha256sum "$f" | cut -c1-64) file=$1.json"
  echo "# min=$(jq '[.data.result[0].values[][1]|tonumber]|min' "$f") max=$(jq '[.data.result[0].values[][1]|tonumber]|max' "$f") avg=$(jq '[.data.result[0].values[][1]|tonumber]|add/length*100|round/100' "$f")"
  echo "# run-length (first_ts_utc .. last_ts_utc value n_points):"
  jq -r '.data.result[0].values|reduce .[] as $p ([]; if (length>0 and .[-1].v==$p[1]) then .[-1].last=$p[0] | .[-1].n+=1 else .+[{first:$p[0],last:$p[0],v:$p[1],n:1}] end)
    |.[]|"\(.first|todate) .. \(.last|todate) peers=\(.v) n=\(.n)"' "$f"
}

inst() { # time query...
  local t=$1; shift
  local q
  for q in "$@"; do
    echo
    echo "\$ curl -s $P/api/v1/query --data-urlencode 'query=$q' --data-urlencode time=$t"
    curl -s "$P/api/v1/query" --data-urlencode "query=$q" --data-urlencode "time=$t" |
      jq -c '{status, result: [.data.result[] | {container: .metric.container, ts: (.value[0]|todate), value: .value[1]}]}'
  done
}

rng before02-window 2026-12-11T10:10:33Z 2026-12-11T10:40:36Z 15s
rng after15-window 2026-12-11T19:09:27Z 2026-12-11T19:39:28Z 15s
rng day-context-0900-2000 2026-12-11T09:00:00Z 2026-12-11T20:00:00Z 60s

T=2026-12-11T19:09:00Z
echo
echo "# 7-day baseline evaluated at the decision point $T (window 2026-12-04T19:09:00Z .. $T)"
inst "$T" \
  "count_over_time(${S}[7d])" \
  "avg_over_time(${S}[7d])" \
  "min_over_time(${S}[7d])" \
  "max_over_time(${S}[7d])" \
  "quantile_over_time(0.5, ${S}[7d])" \
  "avg_over_time(($S >= bool 21)[7d:])" \
  "avg_over_time(($S >= bool 18)[7d:])" \
  "count_over_time(($S >= 21)[7d:])" \
  "count_over_time(($S == 22)[7d:])" \
  "count_over_time(($S)[7d:])"
echo
echo "# same 7-day queries evaluated now, for comparison"
inst "$(date -u +%FT%TZ)" "avg_over_time(${S}[7d])" "avg_over_time(($S >= bool 21)[7d:])" "max_over_time(${S}[7d])"
echo
echo "# done rc=0"
