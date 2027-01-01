#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; jq/curl programs are single-quoted on purpose
# Recorded validator rollout of the evalwatch keep-list (task_f34f0ea4f65759682ddc73f23fa2c057, step 1): the
# pft-prometheus self-scrape job starts keeping prometheus_rule_group_{last_duration_seconds,interval_seconds,
# iterations_missed_total,last_evaluation_timestamp_seconds}, so the >= 24 h baseline (step 2) can be collected.
# Helpers from ../../consensus/drill/deploy-run.sh (PASS). Only Prometheus is reloaded (SIGHUP, no restart); no rule,
# route or notifier changes, so no silence and no maint window. postfiatd is never touched: BEFORE = AFTER snapshot.
#   0. preflight (read-only): clean pushed HEAD in the live checkout (Prometheus mounts its alerts/), integrity PASS,
#      node full, the four metrics absent in the TSDB, HEAD's keep-list names them, head series count, alert snapshot.
#   1. promtool check config inside pft-prometheus.   2. SIGHUP; reload success + new config timestamp.
#   3. after >= 2 scrapes: exactly one series per loaded rule group and name, all job=pft-prometheus; head series
#      delta recorded (cardinality bound = 4 x groups).   4. no new alert pending/firing, integrity still PASS.
#   5. AFTER snapshot = BEFORE, node full; every operator topic read back (0 messages).
#   bash evalwatch/drill/keeplist-run.sh 2>&1 | tee LOG     (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash evalwatch/drill/keeplist-run.sh    (step 0 only; changes nothing)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
ME="$(id -un)"; HN="$(hostname)"
M='prometheus_rule_group_(last_duration_seconds|interval_seconds|iterations_missed_total|last_evaluation_timestamp_seconds)'
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
trap 'rm -f "$OPS"' EXIT
pq() { curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"'; }
node_snap() {
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}} image={{.Image}}'
  echo "postfiatd: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65- | sed -E 's/image=sha256:([0-9a-f]{12})[0-9a-f]*/image=\1/')"
}
alerts_now() { curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | "\(.labels.alertname) \(.state)"' | sort | uniq -c; }
echo "evalwatch keep-list rollout - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum alerts/prometheus.yml evalwatch/drill/keeplist-run.sh; sudo -n docker exec pft-prometheus sha256sum /etc/pft-alerts/prometheus.yml"
check "the mounted prometheus.yml is HEAD's file" "$([ "$(awk '{print $1}' <<<"$XOUT" | sed -n 1p)" = "$(awk '{print $1}' <<<"$XOUT" | sed -n 3p)" ] && echo 0 || echo 1)"
x "grep -cE 'rule_group_\(last_duration_seconds\|interval_seconds\|iterations_missed_total\|last_evaluation_timestamp_seconds\)' alerts/prometheus.yml"
check "HEAD's pft-prometheus keep-list names the four rule-group metrics" "$([ "$XOUT" = 1 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS before the rollout" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s -m 10 -d '{\"method\":\"server_info\"}' $RPC | jq -r .result.info.server_state"
check "validator full" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/series --data-urlencode 'match[]={__name__=~\"$M\"}' --data-urlencode start=\$(( \$(date +%s) - 86400 )) | jq -r '.data | length'"
check "the four metrics have no series in the last 24 h (dropped by the old keep-list)" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups | length'"
GROUPS_N="$XOUT"
check "rule groups loaded" "$([ "${GROUPS_N:-0}" -gt 0 ] 2>/dev/null && echo 0 || echo 1)" "$GROUPS_N"
x "curl -s -m 10 $PROM/api/v1/status/tsdb | jq -r .data.headStats.numSeries; curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'"
HEAD0="$(sed -n 1p <<<"$XOUT")"; CFG0="$(sed -n 2p <<<"$XOUT")"
x "alerts_now"
ALERTS0="$XOUT"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot (postfiatd running)" "$(grep -q 'status=running' <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)" "$(wc -l < "$OPS") topic(s), not printed"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. promtool check config (inside pft-prometheus)"
x "sudo -n docker exec pft-prometheus promtool check config --syntax-only /etc/pft-alerts/prometheus.yml"
check "promtool check config SUCCESS" "$XRC"
[ "$FAILS" = 0 ] || { echo "config check failed - stopping before the reload"; exit 1; }

echo; echo "== 2. reload (SIGHUP; Prometheus keeps running)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null; for i in \$(seq 1 30); do sleep 2; r=\$(curl -s -m 5 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'); [ \"\$r\" != '$CFG0' ] && break; done; echo \"\$r\""
check "reloadConfigSuccess true with a new lastConfigTime" "$(grep -q '^true ' <<<"$XOUT" && [ "$XOUT" != "$CFG0" ] && echo 0 || echo 1)"

echo; echo "== 3. ingestion: one series per rule group and name, job=pft-prometheus only"
x "sleep 75; for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do echo \"\$n \$(pq \"count(prometheus_rule_group_\$n)\" | awk '{print \$NF}')\"; done; pq 'count by (job) ({__name__=~\"$M\"})'"
OK3=0
for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do grep -qx "$n $GROUPS_N" <<<"$XOUT" || OK3=1; done
[ "$(grep -c '^job=' <<<"$XOUT")" = 1 ] && grep -qE "^job=pft-prometheus $((GROUPS_N * 4))$" <<<"$XOUT" || OK3=1
check "each metric has exactly $GROUPS_N series (one per loaded group); all $((GROUPS_N * 4)) from job=pft-prometheus" "$OK3"
x "pq 'max by (rule_group) (prometheus_rule_group_last_duration_seconds)' | sort -k2 -g | tail -3; pq 'sum(prometheus_rule_group_iterations_missed_total)'; pq 'time() - min(prometheus_rule_group_last_evaluation_timestamp_seconds)'"
check "values readable (slowest groups, missed total, oldest evaluation age)" "$([ "$(wc -l <<<"$XOUT")" -ge 3 ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/status/tsdb | jq -r .data.headStats.numSeries"
HEAD1="$XOUT"
echo "head series: before $HEAD0, after $HEAD1, delta $((HEAD1 - HEAD0)) (the keep-list adds $((GROUPS_N * 4)); other series churn with scrapes)"
check "head series grew by at most 4 x groups + 5 % of the before count" "$([ $((HEAD1 - HEAD0)) -le $((GROUPS_N * 4 + HEAD0 / 20)) ] && echo 0 || echo 1)"

echo; echo "== 4. no new alert, integrity"
x "alerts_now"
NEWA="$(comm -13 <(awk '{print $2}' <<<"$ALERTS0" | sort -u) <(awk '{print $2}' <<<"$XOUT" | sort -u) | tr '\n' ' ')"
check "no alert name pending/firing that was not already pending/firing BEFORE (state changes of known ones allowed)" "$([ -z "$NEWA" ] && echo 0 || echo 1)" "${NEWA:-none new}"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS (the keep-list lives in the checkout, not in the integrity baseline)" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 5. AFTER = BEFORE, operator topics"
x "node_snap"
check "postfiatd id/StartedAt/RestartCount/image identical to BEFORE" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "curl -s -m 10 -d '{\"method\":\"server_info\"}' $RPC | jq -r .result.info.server_state"
check "validator full after the rollout" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "keeplist-run done $(date -u +%FT%TZ): RESULT $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
