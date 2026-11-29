#!/usr/bin/env bash
# metrics-run.sh: recorded report of the first >= 2 hours of real pft-roundwatch metrics on both hosts, from the
# live (validator) Prometheus, compared with the 6 h two-host baseline in darkmatter-sudo/pft-ledger-stats
# roundtime/REPORT.md at 7755810 (lines 24-29: arrival interval quantiles, 39-42: slow rounds; fetched anonymously).
# Read-only: Prometheus HTTP queries at one evaluation time END, `pft-roundwatch status` on each host.
# Quantiles are histogram_quantile estimates over increase(...[RANGE]) (linear inside a bucket); a host passes the
# comparison when each estimate lies within the width of the bucket that holds the baseline value.
#   START=<epoch of the install> bash roundwatch/drill/metrics-run.sh 2>&1 | tee LOG     (END = START + 2h + 5m,
#   or now if later; refuses to run before END)
set -uo pipefail
START="${START:?START=<epoch of the install>}"
export TZ=UTC
PROM=http://127.0.0.1:9090
BASE_SHA=7755810628bd01c6ccee003cce8b5904c64dbd54
BASE_URL="https://raw.githubusercontent.com/darkmatter-sudo/pft-ledger-stats/$BASE_SHA/roundtime/REPORT.md"
END=$(( START + 7500 )); now="$(date -u +%s)"; [ "$now" -gt "$END" ] && END="$now"
[ "$now" -ge $(( START + 7500 )) ] || { echo "too early: END $(date -u -d "@$END" +%FT%TZ) not reached"; exit 3; }
RANGE="$(( (END - START - 300) / 60 ))m"   # from 5 min after the install (first pull, rule load) to END
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
red() { sed -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g; s#\b127\.0\.0\.1\b#@LOOP@#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#@LOOP@#127.0.0.1#g"; }
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
q() { curl -s -m 20 "$PROM/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$END" | jq -r '.data.result[] | "\(.metric.container // "-") \(.value[1])"' | sort; }

echo "roundwatch 2h metrics report - $(date -u +%FT%TZ) - install $(date -u -d "@$START" +%FT%TZ), END $(date -u -d "@$END" +%FT%TZ), RANGE $RANGE"
echo; echo "== baseline (REPORT.md at ${BASE_SHA:0:7}, line-numbered)"
x "curl -s -m 20 -o /dev/null -w '%{http_code}\\n' '$BASE_URL'; curl -s -m 20 '$BASE_URL' | sed -n '24,29{=;p}; 39,42{=;p}' | paste - - | sed 's/^/L/'"
check "baseline REPORT.md fetched anonymously (HTTP 200)" "$(head -1 <<<"$XOUT" | grep -qx 200 && echo 0 || echo 1)"
BASEV="$(grep -E '^L26	' <<<"$XOUT" | awk -F'|' '{print $5, $7, $8}')"   # p50 p95 p99 validator
BASES="$(grep -E '^L28	' <<<"$XOUT" | awk -F'|' '{print $5, $7, $8}')"
echo "baseline p50 p95 p99: validator $BASEV | sentry $BASES"

echo; echo "== coverage of the window"
x "q 'count_over_time(pft_roundwatch_up[$RANGE])'"
check "both containers scraped >= 90 % of the window (15 s scrapes)" "$(awk -v n=$(( ( ${RANGE%m} * 60 / 15 ) * 9 / 10 )) '$2 >= n {c++} END {exit !(c == 2)}' <<<"$XOUT" && echo 0 || echo 1)"
x "q 'min_over_time(pft_roundwatch_up[$RANGE])'"
check "collector subscribed at every scrape (min up 1, both)" "$([ "$(grep -c ' 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "q 'max_over_time((timestamp(pft_roundwatch_write_timestamp_seconds) - pft_roundwatch_write_timestamp_seconds)[$RANGE:15s])'"
check "textfile age at scrape <= 180 s (Down threshold) on both" "$(awk '$2 <= 180 {c++} END {exit !(c == 2)}' <<<"$XOUT" && echo 0 || echo 1)"
x "q 'max_over_time(pft_roundwatch_seconds_since_last_ledger[$RANGE])'"
check "longest gap without a new ledger < 60 s (Stall threshold) on both" "$(awk '$2 < 60 {c++} END {exit !(c == 2)}' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== counters over the window"
for m in interval_seconds_count ledgers_total slow_rounds_total stalls_total reconnects_total duplicates_total state_resets_total; do
  x "q 'increase(pft_roundwatch_${m}[$RANGE])'"
  case "$m" in interval_seconds_count) ROUNDS="$XOUT" ;; slow_rounds_total) SLOW="$XOUT" ;; esac
done
x "curl -s -m 20 $PROM/api/v1/query --data-urlencode 'query=increase(pft_roundwatch_gap_ledgers_total[$RANGE])' --data-urlencode time=$END | jq -r '.data.result[] | \"\\(.metric.container) \\(.metric.reason) \\(.value[1])\"' | sort"
check ">= 2000 rounds per host in the window" "$(awk '$2 >= 2000 {c++} END {exit !(c == 2)}' <<<"$ROUNDS" && echo 0 || echo 1)"
x "q 'count_over_time(ALERTS{alertname=~\"PFTRoundSlow|PFTLedgerStreamStall|PFTRoundwatchDown\"}[$RANGE])' | grep -c . || true"
check "no roundwatch alert pending or firing in the window" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"

echo; echo "== quantiles vs baseline"
x "for qq in 0.5 0.9 0.95 0.99; do q \"histogram_quantile(\$qq, sum by (container, le) (increase(pft_roundwatch_interval_seconds_bucket[$RANGE])))\" | sed \"s/^/q\$qq /\"; done; q 'increase(pft_roundwatch_interval_seconds_sum[$RANGE]) / increase(pft_roundwatch_interval_seconds_count[$RANGE])' | sed 's/^/mean /'"
QS="$XOUT"
BOUNDS="1 2 2.5 3 3.25 3.5 4 4.5 5 6 8 10 15 30 60"
width() { awk -v v="$1" -v b="$BOUNDS" 'BEGIN {n = split(b, a, " "); lo = 0; for (i = 1; i <= n; i++) { if (v <= a[i]) { print a[i] - lo; exit } lo = a[i] } print 0 }'; }
printf '%-17s %-6s %9s %9s %8s %9s %s\n' container q estimate baseline delta tolerance verdict
for c in postfiatd postfiatd-sentry; do
  if [ "$c" = postfiatd ]; then base="$BASEV"; else base="$BASES"; fi
  i=0
  for qq in 0.5 0.95 0.99; do
    i=$((i + 1)); b="$(awk -v i=$i '{print $i}' <<<"$base")"
    e="$(awk -v qq="q$qq" -v c="$c" '$1 == qq && $2 == c {print $3}' <<<"$QS")"
    w="$(width "$b")"
    v="$(awk -v e="$e" -v b="$b" -v w="$w" 'BEGIN {d = e - b; if (d < 0) d = -d; print (e != "" && d <= w) ? "ok" : "FAIL"}')"
    printf '%-17s %-6s %9.3f %9.3f %+8.3f %9.3f %s\n' "$c" "p$(awk -v q="$qq" 'BEGIN {print q * 100}')" "${e:-0}" "$b" "$(awk -v e="${e:-0}" -v b="$b" 'BEGIN {print e - b}')" "$w" "$v"
    [ "$v" = ok ] || FAILS=$((FAILS + 1))
  done
  r="$(awk -v c="$c" '$1 == c {print $2}' <<<"$ROUNDS")"; s="$(awk -v c="$c" '$1 == c {print $2}' <<<"$SLOW")"
  echo "$c: slow rounds (>= 4.5 s) $(printf '%.0f' "${s:-0}") of $(printf '%.0f' "${r:-0}") = $(awk -v s="${s:-0}" -v r="${r:-1}" 'BEGIN {printf "%.3f", 100 * s / r}') % (baseline: $( [ "$c" = postfiatd ] && echo '5 of 7135 = 0.070 %' || echo '4 of 7136 = 0.056 %'))"
done
echo "(quantile verdicts: ok = |estimate - baseline| <= width of the baseline value's bucket; a FAIL is counted)"

echo; echo "== status on each host (cumulative since the install)"
x "sudo -n pft-roundwatch status; R 'pft-roundwatch status --container postfiatd-sentry'; sudo -n pft-roundwatch status --container postfiatd-sentry"
echo "RESULT: $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
