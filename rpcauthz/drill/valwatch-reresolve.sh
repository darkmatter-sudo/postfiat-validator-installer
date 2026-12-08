#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose
# Read-only record of the post-fix valwatch re-resolve (task_b4d74059857f59a2315f213a36c1b398, after fix run 03):
# pft-valwatch@postfiatd-sentry resolves the container's bridge IP once at start, so after the re-create on
# pft-sentry-net the running stream kept dialling the old default-bridge address and pft_valwatch_reconnects climbed.
# The collector was restarted (systemctl restart pft-valwatch@postfiatd-sentry). This prints the resolved endpoint,
# the unit's start time, the reconnect/up series from Prometheus around the fix and the current Valwatch alerts.
#   bash rpcauthz/drill/valwatch-reresolve.sh FROM_EPOCH 2>&1 | tee LOG   (repo root, validator)
set -uo pipefail
FROM="${1:?usage: valwatch-reresolve.sh FROM_EPOCH}"
export TZ=UTC
PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g"; }
FAILS=0
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
q() { curl -s -m 15 --data-urlencode "query=$1" "$PROM/api/v1/query" | jq -r '.data.result[] | "\(.metric.node) \(.value[1])"'; }
echo "pft-rpcauthz valwatch re-resolve record - $(date -u +%FT%TZ) - repo HEAD $(git rev-parse HEAD)"
x "R 'sudo -n pft-valwatch endpoint --container postfiatd-sentry | head -2; sudo -n docker inspect -f \"{{range \\\$k, \\\$v := .NetworkSettings.Networks}}{{\\\$k}}={{\\\$v.IPAddress}} {{end}}\" postfiatd-sentry'"
check "valwatch endpoint = the container's address on pft-sentry-net" "$(awk '/^host /{h=$2} /pft-sentry-net=/{split($0, a, "="); n=a[2]; gsub(/ /, "", n)} END {exit !(h != "" && h == n)}' <<<"$XOUT"; echo $?)"
x "R 'TZ=UTC systemctl show -p ActiveEnterTimestamp -p NRestarts pft-valwatch@postfiatd-sentry.service; systemctl is-active pft-valwatch@postfiatd-sentry.service'"
echo "== pft_valwatch_reconnects / pft_valwatch_up, node=postfiatd-sentry, 60 s steps from $(date -u -d "@$FROM" +%FT%TZ)"
x "curl -s -m 30 --data-urlencode 'query=pft_valwatch_reconnects{node=\"postfiatd-sentry\"}' --data-urlencode start=$FROM --data-urlencode end=\$(date +%s) --data-urlencode step=60 $PROM/api/v1/query_range | jq -r '.data.result[0].values[] | \"\\(.[0] | todate) \\(.[1])\"'"
x "curl -s -m 30 --data-urlencode 'query=pft_valwatch_up{node=\"postfiatd-sentry\"}' --data-urlencode start=$FROM --data-urlencode end=\$(date +%s) --data-urlencode step=60 $PROM/api/v1/query_range | jq -r '.data.result[0].values[] | \"\\(.[0] | todate) \\(.[1])\"'"
now_r="$(q 'pft_valwatch_reconnects{node="postfiatd-sentry"}' | awk '{print $2}')"
now_u="$(q 'pft_valwatch_up{node="postfiatd-sentry"}' | awk '{print $2}')"
echo "now: reconnects=$now_r up=$now_u"
check "reconnects now <= 3 (alert threshold) and up == 1" "$(awk -v r="${now_r:-999}" -v u="${now_u:-0}" 'BEGIN {exit !(r + 0 <= 3 && u + 0 == 1)}'; echo $?)"
x "curl -s -m 15 $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Valwatch\"))] | length'"
check "no Valwatch alert pending or firing" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
echo "valwatch re-resolve record done $(date -u +%FT%TZ): fails=$FAILS"
[ "$FAILS" = 0 ]
