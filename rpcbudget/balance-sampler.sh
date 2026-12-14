#!/usr/bin/env bash
# rpcbudget balance sampler: every INTERVAL s, read postfiatd's own resource-manager
# table with the admin `blacklist` command (threshold 0 = every entry) from inside the
# container (127.0.0.1 = admin role = unlimited, so sampling is never charged), and print
# one JSON line per sample with only the private (172.16/12, 127/8) entries.
# Public peer addresses are dropped before anything is written.
# usage: balance-sampler.sh CONTAINER SECONDS [INTERVAL]
set -euo pipefail
ctr=${1:?container}; secs=${2:?seconds}; ivl=${3:-10}
for t in docker jq date; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[[ $secs =~ ^[0-9]+$ && $ivl =~ ^[1-9][0-9]*$ ]] || { echo "SECONDS/INTERVAL must be integers" >&2; exit 2; }
end=$(( $(date +%s) + secs ))
echo "SAMPLER_START $(date -u +%FT%TZ) container=$ctr seconds=$secs interval=$ivl"
n=0; bad=0
while (( $(date +%s) < end )); do
  ts=$(date -u +%FT%TZ)
  if out=$(docker exec "$ctr" curl -s -m 5 -d '{"method":"blacklist","params":[{"threshold":0}]}' http://127.0.0.1:5005) &&
     line=$(jq -ce --arg ts "$ts" '.result | select(.status == "success")
        | {ts: $ts, entries: (del(.status) | with_entries(select(.key | test("^(127\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)"))))}' <<<"$out"); then
    echo "$line"
  else
    bad=$((bad + 1)); echo "{\"ts\":\"$ts\",\"error\":true}"
  fi
  n=$((n + 1))
  sleep "$ivl"
done
echo "SAMPLER_END $(date -u +%FT%TZ) samples=$n errors=$bad"
