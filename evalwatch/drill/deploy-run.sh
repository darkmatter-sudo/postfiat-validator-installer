#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; jq/curl programs are single-quoted on purpose
# Recorded validator deploy of the pft-evalwatch rule group at the current HEAD (task_f34f0ea4f65759682ddc73f23fa2c057,
# step 4). Dry-run first: every run does the read-only phase (0-2) and stops on any failed check before the reload.
# Helpers from ./keeplist-run.sh (logs/01-keeplist.log, PASS). Only Prometheus is reloaded (SIGHUP, no restart); the
# five alerts are digest-only (no page rule, no route or notifier change), so no silence and no maint window.
# postfiatd is never touched: BEFORE = AFTER snapshot.
#   0. preflight (read-only): clean pushed HEAD in the live checkout (Prometheus mounts its alerts/), the committed
#      rule file equals what derive_thresholds.py renders from the committed baseline, HEAD registers it once, no
#      evalwatch alert in the page set, 5 digest labels, integrity PASS, node full, no pft-evalwatch group loaded yet,
#      the input series exist, alerts snapshot, operator topics.
#   1. DRY RUN inside pft-prometheus: promtool check rules + check config + test rules on the mounted files.
#   2. DRY RUN against live data: each alert expression as an instant query (must return 0 series = nothing would
#      go pending now); amtool routing of the 5 label sets -> digest (control page=yes -> page).
#      DRY_RUN=1 stops here: nothing changed.
#   3. SIGHUP; reload success + new config timestamp.  4. the group's 5 rules health ok (polled until evaluated),
#      inactive, notify=digest; the new group's own rule_group series ingested (groups + 1 per metric).
#   5. no new alert; pft-rulecheck OK; pft-integrity verify + accept (same run) -> PASS.
#   6. AFTER snapshot = BEFORE, node full; every operator topic read back after 90 s (0 messages).
#   DRY_RUN=1 bash evalwatch/drill/deploy-run.sh 2>&1 | tee LOG   (read-only phase only)
#   bash evalwatch/drill/deploy-run.sh 2>&1 | tee LOG             (dry-run phase, then the reload)
#   (run from the live checkout's root as the agent user; ALLOW_DIRTY=1 with DRY_RUN=1 for development only)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
TASK=task_f34f
RULES=alerts/evalwatch.rules.yml; TESTS=alerts/evalwatch.tests.yml; BASE="${BASELINE:-evalwatch/baseline}"
ALERTS5="PFTRuleGroupSlow PFTRuleGroupMissedIterations PFTRuleGroupStale PFTScrapeSlow PFTScrapeSamplesHigh"
ME="$(id -un)"; HN="$(hostname)"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }   # pipefail is set
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}" | red; else echo "CHECK FAIL $1${3:+ ($3)}" | red; FAILS=$((FAILS + 1)); fi; }
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
trap 'rm -f "$OPS"' EXIT
pq() { curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"'; }
pn() { # number of series an instant query returns; "query-error" unless Prometheus answers success (fails closed)
  local j; j="$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1")"
  if [ -n "$j" ] && jq -e '.status == "success"' <<<"$j" >/dev/null 2>&1; then jq -r '.data.result | length' <<<"$j"; else echo query-error; fi
}
node_snap() {
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}} image={{.Image}}'
  echo "postfiatd: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65- | sed -E 's/image=sha256:([0-9a-f]{12})[0-9a-f]*/image=\1/')"
}
alerts_now() { curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | "\(.labels.alertname) \(.state)"' | sort | uniq -c; }
group_rules() { curl -s -m 10 "$PROM/api/v1/rules" | jq -r '.data.groups[] | select(.name == "pft-evalwatch") | .rules[] | [.name, .health, .state, .labels.notify, .labels.severity] | @tsv'; }
rule_exprs() { # NAME<TAB>expr (newlines folded) for every alert in the rule file
  python3 -I -c 'import sys, yaml
for g in yaml.safe_load(open(sys.argv[1]))["groups"]:
    for r in g["rules"]:
        print(r["alert"] + "\t" + " ".join(r["expr"].split()))' "$RULES"
}
MODE=live; [ "${DRY_RUN:-0}" = 1 ] && MODE=dry-run
echo "evalwatch validator deploy ($MODE) - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || [ "${DRY_RUN:-0}:${ALLOW_DIRTY:-0}" = 1:1 ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${ALLOW_DIRTY:-0}" != 1 ]; then
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
fi
[ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum $RULES $TESTS alerts/prometheus.yml evalwatch/derive_thresholds.py evalwatch/baseline_summary.py evalwatch/drill/deploy-run.sh $BASE/*.json $BASE/query.tsv"
check "rule file, tests, baseline and tools present" "$XRC"
x "python3 -I evalwatch/derive_thresholds.py --check $BASE $RULES"
check "$RULES = derive_thresholds.py --rules $BASE (every threshold traces to the committed baseline)" "$XRC"
x "sudo -n docker exec pft-prometheus sha256sum /etc/pft-alerts/evalwatch.rules.yml /etc/pft-alerts/prometheus.yml | cut -c1-64; sha256sum $RULES alerts/prometheus.yml | cut -c1-64"
check "pft-prometheus sees the checkout's rule file and prometheus.yml (same bytes)" "$([ "$(sed -n 1,2p <<<"$XOUT")" = "$(sed -n 3,4p <<<"$XOUT")" ] && [ "$(wc -l <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "grep -c '^  - /etc/pft-alerts/evalwatch.rules.yml' alerts/prometheus.yml; grep -cE '^(PFTRuleGroup|PFTScrape)' quiet-alerts/page-set.txt; grep -c 'notify: digest' $RULES; grep -c 'page:' $RULES"
check "HEAD registers the rule file once, no evalwatch alert in the page set, 5 digest labels, no page label" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 0 5 0 " ] && echo 0 || echo 1)"
x "rule_exprs | cut -f1 | tr '\n' ' '"
check "the rule file defines exactly the 5 card alerts" "$([ "$XOUT" = "$ALERTS5 " ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS before the deploy" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s -m 10 -d '{\"method\":\"server_info\"}' $RPC | jq -r .result.info.server_state"
check "validator full" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups | length, ([.[] | select(.name == \"pft-evalwatch\")] | length)'"
GROUPS_N="$(sed -n 1p <<<"$XOUT")"
check "live Prometheus has no pft-evalwatch group yet" "$([ "$(sed -n 2p <<<"$XOUT")" = 0 ] && [ "${GROUPS_N:-0}" -gt 0 ] 2>/dev/null && echo 0 || echo 1)" "$GROUPS_N groups loaded"
x "for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do echo \"\$n \$(pn \"prometheus_rule_group_\$n{job=\\\"pft-prometheus\\\"}\")\"; done; echo \"scrape_duration_seconds \$(pn scrape_duration_seconds)\"; echo \"scrape_samples_scraped \$(pn scrape_samples_scraped)\""
OK0=0
for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do grep -qx "$n $GROUPS_N" <<<"$XOUT" || OK0=1; done
grep -qE '^scrape_duration_seconds [1-9][0-9]*$' <<<"$XOUT" && grep -qE '^scrape_samples_scraped [1-9][0-9]*$' <<<"$XOUT" || OK0=1
check "input series ingested: one per loaded group for each rule-group metric, scrape series for every target" "$OK0"
x "curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'"
CFG0="$XOUT"
x "alerts_now"
ALERTS0="$XOUT"
check "alert API answers (snapshot above)" "$XRC"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot (postfiatd running)" "$(grep -q 'status=running' <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)" "$(wc -l < "$OPS") topic(s), not printed"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; echo "RESULT FAIL fails=$FAILS"; exit 3; }

echo; echo "== 1. DRY RUN: promtool inside pft-prometheus (mounted files, nothing loaded)"
x "sudo -n docker exec pft-prometheus promtool check rules /etc/pft-alerts/evalwatch.rules.yml"
check "promtool check rules SUCCESS (5 rules)" "$([ "$XRC" = 0 ] && grep -q 'SUCCESS: 5 rules found' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n docker exec pft-prometheus promtool check config --syntax-only /etc/pft-alerts/prometheus.yml"
check "promtool check config SUCCESS" "$XRC"
x "sudo -n docker exec -w /etc/pft-alerts pft-prometheus promtool test rules evalwatch.tests.yml"
check "promtool test rules SUCCESS" "$([ "$XRC" = 0 ] && grep -q SUCCESS <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. DRY RUN against live data (instant queries; nothing loaded) and routing"
DRY=""
while IFS=$'\t' read -r name expr; do
  n="$(pn "$expr")"; echo "  $name: $n series match now"; DRY="$DRY$name=$n "
done < <(rule_exprs)
check "no expression matches any series now (no alert would go pending on load)" "$([ "$DRY" = "PFTRuleGroupSlow=0 PFTRuleGroupMissedIterations=0 PFTRuleGroupStale=0 PFTScrapeSlow=0 PFTScrapeSamplesHigh=0 " ] && echo 0 || echo 1)"
x "pq 'max(prometheus_rule_group_last_duration_seconds / prometheus_rule_group_interval_seconds)'; pq 'max(time() - prometheus_rule_group_last_evaluation_timestamp_seconds)'; pq 'max by (job) (scrape_duration_seconds)'; pq 'max by (job) (scrape_samples_scraped)'"
check "headroom values readable (what the thresholds compare against)" "$([ "$(wc -l <<<"$XOUT")" -ge 4 ] && echo 0 || echo 1)"
x "sha256sum alerts/alertmanager.yml | cut -c1-64; sudo -n docker exec pft-alertmanager sha256sum /etc/pft-alerts/alertmanager.yml | cut -c1-64"
check "live Alertmanager config = repo alerts/alertmanager.yml" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
AMT='sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml'
x "for a in $ALERTS5; do $AMT alertname=\$a severity=warning notify=digest; done; $AMT alertname=PFTNodeNotFull severity=critical page=yes"
check "routing: the 5 evalwatch alerts -> digest; control page=yes -> page" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "digest digest digest digest digest page " ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "dry run failed - stopping before the reload"; echo "RESULT FAIL fails=$FAILS"; exit 1; }
if [ "$MODE" = dry-run ]; then
  x "curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'"
  check "DRY_RUN: config not reloaded (lastConfigTime unchanged)" "$([ "$XOUT" = "$CFG0" ] && echo 0 || echo 1)"
  echo; echo "deploy-run ($MODE) done $(date -u +%FT%TZ): RESULT $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
  [ "$FAILS" = 0 ]; exit
fi

echo; echo "== 3. reload (SIGHUP; Prometheus keeps running)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null; for i in \$(seq 1 30); do sleep 2; r=\$(curl -s -m 5 $PROM/api/v1/status/runtimeinfo | jq -r '.data | \"\(.reloadConfigSuccess) \(.lastConfigTime)\"'); [ \"\$r\" != '$CFG0' ] && break; done; echo \"\$r\""
check "reloadConfigSuccess true with a new lastConfigTime" "$(grep -q '^true ' <<<"$XOUT" && [ "$XOUT" != "$CFG0" ] && echo 0 || echo 1)"

echo; echo "== 4. rule health (polled until the group has evaluated) and ingestion of the new group's own series"
x "for i in \$(seq 1 12); do s=\$(group_rules); [ \"\$(grep -c '	ok	' <<<\"\$s\")\" = 5 ] && break; sleep 5; done; echo \"\$s\""
check "5 pft-evalwatch rules health ok, inactive, notify=digest, severity=warning" "$([ "$(grep -cE '^PFT(RuleGroup|Scrape)[A-Za-z]+	ok	inactive	digest	warning$' <<<"$XOUT")" = 5 ] && echo 0 || echo 1)"
G1=$((GROUPS_N + 1))
x "sleep 45; for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do echo \"\$n \$(pn \"prometheus_rule_group_\$n{job=\\\"pft-prometheus\\\"}\")\"; done; pq 'prometheus_rule_group_last_duration_seconds{rule_group=~\".*evalwatch.rules.yml;pft-evalwatch\"}'"
OK4=0
for n in last_duration_seconds interval_seconds iterations_missed_total last_evaluation_timestamp_seconds; do grep -qx "$n $G1" <<<"$XOUT" || OK4=1; done
grep -qE 'rule_group=/etc/pft-alerts/evalwatch.rules.yml;pft-evalwatch [0-9.e-]+$' <<<"$XOUT" || OK4=1
check "each rule-group metric now has $G1 series (the new group is monitored too)" "$OK4"

echo; echo "== 5. no new alert, rulecheck, integrity (verify + accept in this run)"
x "alerts_now"
NEWA="$(comm -13 <(awk '{print $2}' <<<"$ALERTS0" | sort -u) <(awk '{print $2}' <<<"$XOUT" | sort -u) | tr '\n' ' ')"
check "no alert name pending/firing that was not already pending/firing BEFORE" "$([ -z "$NEWA" ] && echo 0 || echo 1)" "${NEWA:-none new}"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |evalwatch'"
check "pft-rulecheck RESULT OK (no dead evalwatch rule)" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^RESULT|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -20"
x "sudo -n pft-integrity accept --reason '$TASK: evalwatch rule group loaded at $SHORT (checkout rule file + SIGHUP)' | tail -2; sudo -n pft-integrity verify | tail -1"
check "pft-integrity accept ran in this run and verify PASS" "$([ "$XRC" = 0 ] && grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 6. AFTER = BEFORE, operator topics"
x "node_snap"
check "postfiatd id/StartedAt/RestartCount/image identical to BEFORE" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "curl -s -m 10 -d '{\"method\":\"server_info\"}' $RPC | jq -r .result.info.server_state"
check "validator full after the deploy" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the reload)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "deploy-run ($MODE) done $(date -u +%FT%TZ): RESULT $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
