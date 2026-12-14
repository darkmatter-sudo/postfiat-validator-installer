#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; remote commands are single-quoted on purpose
# Recorded live install of metamon on the validator (task_41d42bb9f77937d0ef43a879d4ea132e), from the live checkout
# at pushed main. Built from ../../dockerdisk/drill/install-run.sh (PASS). Changes: the pft-fleet manifest copy and
# aptrust's allowlist copy (both hosts), /usr/local/bin/pft-metamon (validator) and ONE SIGHUP of pft-prometheus,
# which loads the two loopback scrape jobs and metamon.rules.yml from the checkout. No node, Alertmanager or bridge
# restart, no port opened, no `docker exec` into a node container.
#   0. preflight: HEAD = pushed main in the live checkout, integrity PASS, nodes full, not installed, live Prometheus
#      has no metamon job/group yet, HEAD carries the manifest/prometheus/page-set lines, operator topics, alerts,
#      BEFORE snapshot (node + live stack containers, host listeners).
#   1. rollout silence (fleet/aptrust/integrity/rulecheck/metamon alert names; never the watchdog).  2. pft-maint window.
#   3. pft-fleet sync: fleet manifest, metamon, aptrust.  4. install.sh: CLI + SIGHUP + reload/targets/group verified.
#   5. VERIFIED: reload success, both targets up on loopback, 10 rules ok, kept series, no new listener.
#   6. routing: amtool config routes test in the live Alertmanager per alert/receiver + alertcov open=0.
#   7. metamon alerts inactive right after the reload AND after the longest digest hold (10 min) has passed.
#   8. integrity, fleet skew, rulecheck, pft-metamon status.  9. AFTER = BEFORE.  10. end window, operator topics 0.
#   bash metamon/drill/install-run.sh 2>&1 | tee LOG      (live checkout root, as the agent user)
#   PREFLIGHT_ONLY=1 bash metamon/drill/install-run.sh    (step 0 only; changes nothing; any checkout)
#   UPGRADE=1 bash metamon/drill/install-run.sh           (re-run on a host where metamon is already installed: the
#      preflight expects the CLI, both self-scrape jobs and the rule group present; every later step is the same)
# KNOWN_PENDING: alert names already pending/firing before the run that the preflight accepts (each is printed).
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_41d42bb9
KNOWN_PENDING="${KNOWN_PENDING:-}"
UPGRADE="${UPGRADE:-0}"; MODE=$([ "$UPGRADE" = 1 ] && echo upgrade || echo "first install")
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
MAINT=0
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
restore() { if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi; }
trap 'restore; rm -f "$OPS"' EXIT
srv_state() {
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
snap() { # node + live alert stack containers (id, StartedAt, restarts), host listeners
  local f='{{.Name}} {{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  sudo -n docker inspect -f "$f" postfiatd pft-prometheus pft-alertmanager pft-alert-bridge | awk '{print $1, substr($2, 1, 12), $3, $4, $5}'
  echo "sentry: $(R "sudo -n docker inspect -f '{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}}' postfiatd-sentry" | cut -c1-12,65-)"
  echo "host listeners: $(ss -Htln | awk '{print $4}' | sort -u | tr '\n' ' ' | sha256sum | cut -c1-16) ($(ss -Htln | awk '{print $4}' | sort -u | wc -l))"
}
mm_alerts() { curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname | startswith("PFTMetamon")) | "\(.labels.alertname) \(.state)"'; }

echo "metamon live install - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - mode: $MODE"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum metamon/pft-metamon.sh metamon/install.sh metamon/drill/install-run.sh alerts/metamon.rules.yml alerts/metamon.tests.yml alerts/prometheus.yml alerts/alertmanager.yml quiet-alerts/page-set.txt fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "ls /usr/local/bin/pft-metamon 2>&1"
if [ "$UPGRADE" = 1 ]; then
  check "upgrade: pft-metamon installed" "$(grep -qx /usr/local/bin/pft-metamon <<<"$XOUT" && echo 0 || echo 1)"
else
  check "pft-metamon not installed yet" "$(grep -q 'No such file' <<<"$XOUT" && echo 0 || echo 1)"
fi
x "curl -s -m 10 $PROM/api/v1/targets | jq -r '.data.activeTargets[].labels.job' | sort | uniq -c; curl -s -m 10 $PROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-metamon\")] | length'"
if [ "$UPGRADE" = 1 ]; then
  check "upgrade: live Prometheus scrapes postfiat + pft-prometheus + pft-alertmanager, pft-metamon group loaded" "$([ "$(head -n -1 <<<"$XOUT" | awk '{print $2}' | sort | tr '\n' ' ')" = "pft-alertmanager pft-prometheus postfiat " ] && [ "$(tail -1 <<<"$XOUT")" = 1 ] && echo 0 || echo 1)"
else
  check "live Prometheus: only job postfiat scraped, no pft-metamon group yet" "$([ "$(head -1 <<<"$XOUT" | awk '{print $2}')" = postfiat ] && [ "$(grep -c . <<<"$XOUT")" = 2 ] && [ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
fi
x "grep -c '^metamon ' fleet/manifest.tsv; grep -c '/etc/pft-alerts/metamon.rules.yml' alerts/prometheus.yml; grep -cE '^  - job_name: pft-(prometheus|alertmanager)$' alerts/prometheus.yml; grep -cx PFTMetamonAlertmanagerNotifyFailingPersistent quiet-alerts/page-set.txt"
check "HEAD has 1 manifest row, the rules line, 2 scrape jobs and the page-set entry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 1 2 1 " ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the watchdog (+ KNOWN_PENDING) pending/firing" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "snap"
BEFORE="$XOUT"
check "BEFORE snapshot (4 validator containers running, sentry node, listeners)" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 4 ] && grep -q '^sentry: [0-9a-f]\{12\} started=' <<<"$XOUT" && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (metamon rules are new; fleet/aptrust/integrity/rulecheck see a new file; not the watchdog)"
ends="$(date -u -d '+45 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK metamon rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTMetamon.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTIntegrity.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "metamon-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r '\"\(.id[0:8]) \(.status.state) ends \(.endsAt)\"'"
check "Alertmanager silence created and active until $ends (read back)" "$(grep -q ' active ends ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window (start/end go to the daily digest, never the phone)"
x "sudo -n pft-maint start --ttl 40m --reason '$TASK metamon install'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

echo; echo "== 3. pft-fleet: manifest (fleet add-on), metamon, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK metamon manifest row'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon metamon --to $SHA --apply --reason '$TASK metamon $SHORT first install'"
check "metamon sync exit 0 (CLI written + integrity accepted by pft-fleet)" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += metamon row'"
check "aptrust sync exit 0" "$XRC"
x "sha256sum metamon/pft-metamon.sh | cut -c1-64; sha256sum /usr/local/bin/pft-metamon | cut -c1-64; R 'ls /usr/local/bin/pft-metamon 2>&1'"
check "installed CLI = repo bytes on the validator, absent on the sentry (role validator)" "$([ "$(sed -n 1p <<<"$XOUT")" = "$(sed -n 2p <<<"$XOUT")" ] && grep -q 'No such file' <<<"$XOUT" && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the Prometheus reload (restore runs)"; exit 1; }

echo; echo "== 4. install.sh: CLI (same bytes) + SIGHUP pft-prometheus + verify"
x "stat -c '%Y %a %s' /usr/local/bin/pft-metamon"
M_BEFORE="$XOUT"
T_RELOAD="$(date -u +%s)"
x "sudo -n bash metamon/install.sh"
check "install.sh exit 0 (reload successful, both self-scrape targets up, pft-metamon status OK/WARN)" "$XRC"
x "stat -c '%Y %a %s' /usr/local/bin/pft-metamon"
check "install.sh left the CLI pft-fleet installed + accepted untouched (same mtime/mode/size: no integrity drift)" "$([ -n "$XOUT" ] && [ "$XOUT" = "$M_BEFORE" ] && echo 0 || echo 1)"

echo; echo "== 5. VERIFIED: reload, targets, rule group, kept series, no new listener"
x "curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -c '.data | {reloadConfigSuccess, lastConfigTime}'"
check "reloadConfigSuccess true, lastConfigTime after the HUP" "$(jq -e --argjson t "$T_RELOAD" '.reloadConfigSuccess == true and (.lastConfigTime | sub("\\.[0-9]+"; "") | fromdateiso8601) >= ($t - 1)' <<<"$XOUT" >/dev/null && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/targets | jq -r '.data.activeTargets[] | \"\(.labels.job) \(.scrapeUrl) \(.health) lastError=\(.lastError)\"' | sort"
check "targets: pft-prometheus http://127.0.0.1:9090/metrics up, pft-alertmanager http://127.0.0.1:9093/metrics up" "$(grep -q '^pft-prometheus http://127.0.0.1:9090/metrics up lastError=$' <<<"$XOUT" && grep -q '^pft-alertmanager http://127.0.0.1:9093/metrics up lastError=$' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=up{job=~\"pft-prometheus|pft-alertmanager\"}' | jq -r '.data.result[] | \"up{job=\\\"\(.metric.job)\\\"} \(.value[1])\"' | sort"
check "up{job=pft-prometheus} == 1 and up{job=pft-alertmanager} == 1" "$([ "$(grep -c ' 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-metamon\") | \"\(.file) rules=\(.rules | length) unhealthy=\\([.rules[] | select(.health != \"ok\")] | length)\"'"
check "rule group pft-metamon loaded: 10 rules, 0 unhealthy" "$(grep -q 'rules=10 unhealthy=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 20; curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=count by (job) ({job=~\"pft-prometheus|pft-alertmanager\"})' | jq -r '.data.result[] | \"\(.metric.job) \(.value[1]) series\"' | sort"
x "snap | grep 'host listeners'"
check "host listener set unchanged (the scrapes use the existing loopback listeners)" "$([ "$XOUT" = "$(grep 'host listeners' <<<"$BEFORE")" ] && echo 0 || echo 1)"

echo; echo "== 6. routing: amtool in the live Alertmanager (its mounted alertmanager.yml) per alert, then alertcov"
x "sha256sum alerts/alertmanager.yml | cut -c1-64; sudo -n docker exec pft-alertmanager sha256sum /etc/pft-alerts/alertmanager.yml | cut -c1-64"
check "live Alertmanager config = repo alerts/alertmanager.yml" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
RT=""
for a in PFTMetamonTargetDown PFTMetamonRuleEvalFailures PFTMetamonPrometheusReloadFailed PFTMetamonAlertmanagerReloadFailed PFTMetamonNotificationsDropped PFTMetamonNotificationErrors PFTMetamonNoAlertmanager PFTMetamonTSDBFailures PFTMetamonAlertmanagerNotifyFailing; do
  x "sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=$a severity=warning"
  RT="$RT$a=$XOUT "
done
x "sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=PFTMetamonAlertmanagerNotifyFailingPersistent severity=critical page=yes integration=webhook"
RT="${RT}Persistent=$XOUT"
x "sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=PFTMetamonAlertmanagerNotifyFailingPersistent severity=critical integration=webhook"
check "9 digest-only alerts -> receiver digest; Persistent (page=yes) -> page; control: Persistent WITHOUT page=yes -> digest" "$([ "$(grep -o '=digest ' <<<"$RT" | wc -l)" = 9 ] && grep -q 'Persistent=page$' <<<"$RT" && [ "$XOUT" = digest ] && echo 0 || echo 1)"
x "timeout 900 python3 -I alertcov/check_alertcov.py | tail -2"
check "alertcov open=0 (every alert fires, stays quiet, holds and routes to its intended receiver)" "$(grep -q '^open=0 ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 7. metamon alerts inactive: right after the reload and after the longest digest hold (10 min)"
x "mm_alerts | sort | uniq -c; echo pending/firing: \$(mm_alerts | grep -c .)"
check "no metamon alert pending or firing after the reload" "$(grep -q 'pending/firing: 0$' <<<"$XOUT" && echo 0 || echo 1)"
left=$(( T_RELOAD + 660 - $(date -u +%s) )); [ "$left" -gt 0 ] && { echo "  waiting ${left}s (reload + 11 min)"; sleep "$left"; }
x "mm_alerts | sort | uniq -c; echo pending/firing: \$(mm_alerts | grep -c .); curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-metamon\") | .rules[] | \"\(.name) state=\(.state) health=\(.health)\"'"
check "reload + 11 min: all 10 metamon rules state=inactive health=ok, nothing pending/firing" "$([ "$(grep -c 'state=inactive health=ok$' <<<"$XOUT")" = 10 ] && grep -q 'pending/firing: 0$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. integrity, fleet skew, rulecheck, pft-metamon status"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, metamon CURRENT on the validator, nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$XRC" = 0 ] && grep -qE '^ *validator +metamon +CURRENT' <<<"$XOUT" && grep -qE '^ *SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |[Mm]etamon'"
check "validator pft-rulecheck RESULT OK (every metamon selector has data)" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "pft-metamon status"
check "pft-metamon status OK (exit 0)" "$XRC"

echo; echo "== 9. AFTER = BEFORE: no node / Prometheus / Alertmanager / bridge restart, no new listener"
x "snap"
check "AFTER container ids, StartedAt, restart counts and host listeners identical to BEFORE" "$([ "$XOUT" = "$BEFORE" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the install" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 10. end window, expire the rollout silence, read back every operator topic"
restore
x "curl -s -m 10 -X DELETE $AM/api/v2/silence/$SIL -o /dev/null -w '%{http_code}\n'; curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r .status.state"
check "rollout silence expired (metamon alerts all inactive, nothing left to hide)" "$(tail -1 <<<"$XOUT" | grep -qx expired && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l"
check "no transient run-u units" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the install" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "install-run done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
