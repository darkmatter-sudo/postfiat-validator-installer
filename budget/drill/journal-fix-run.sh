#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host before/after + install of the pft-budget journal result fallback (task_8b07125c): record schema v2
# (result_source systemctl|journal|none, result "unknown"), bounded journalctl lookup by INVOCATION_ID, sampler with
# SupplementaryGroups=systemd-journal. Built from ./fix-install-run.sh (run 17/18) and ../../imagescan/drill/
# feedmem-run.sh. Restarts no node and changes no node config: only pft-budget files + pft-budget-sampler restarts.
#   P. preflight (read-only): clean pushed HEAD, installed helper = FROM bytes on both hosts, only the expected files
#      changed since FROM, integrity PASS, nodes full, nothing pending/firing but the watchdog and KNOWN_RE alerts.
#   W. rollout silence (budget/job/integrity/fleet/rule alerts only, not the watchdog) + pft-maint window with the
#      pft-maint target swapped to a throwaway topic.
#   B. BEFORE (old helper): ./journal-fix-probe.sh on both hosts: pft-imagescan-heal + a collected transient unit
#      that exits 1 -> the old sampler writes result null for both (systemd unloaded them; InvocationID empty).
#   I. budget/install.sh --host validator / --host sentry (git archive of budget/ at HEAD for the sentry); changed
#      integrity items are pft-budget paths only; pft-integrity accept on both hosts in the same step; restart the
#      samplers (install.sh does not restart a running sampler).
#   A. AFTER (new helper): the same probe: heal result success / result_source journal / exit_status 0; transient
#      result exit-code / exit_status 1 / result_source journal; report + textfile count it in failed_runs.
#   E. integrity PASS, fleet skew, samplers stable, nodes untouched; end window, restore, throwaway topic + operator
#      alert topics read back (0 messages).
#   bash budget/drill/journal-fix-run.sh 2>&1 | tee LOG     (repo root, agent user, clean pushed HEAD; run detached)
#   PREFLIGHT_ONLY=1 bash budget/drill/journal-fix-run.sh
#   RERUN=1: after run 22 (logs/22), which recorded BEFORE on both hosts with the old helper, installed 6f10e97 on both
#      hosts (integrity accepted) and then stopped: the validator's first v2 collect wrote 70684 B > TEXT_MAX_BYTES
#      65000 (one failed_runs + one unknown_runs line per unit). The fix writes both only for nonzero counts. RERUN
#      expects 6f10e97 installed, allows the resulting PFTBudgetStale/PFTJobFailed{pft-budget-collect.timer} at the
#      preflight only (they must be gone at the end), skips B (the old helper is no longer installed; see logs/22) and
#      checks the drill unit counts and the validator textfile size after the install.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
TASK=task_8b07125cdd8ee2c2388838bcc4e3cda0
RERUN="${RERUN:-0}"
if [ "$RERUN" = 1 ]; then
  FROM="${FROM:-6f10e974546665dc3189b692384fcdd8d77e423e}"; EXPECT="budget/README.md budget/budget.py "
else
  FROM="${FROM:-b02085f5477ad796e749c93ffdcfdd6604f4ea0b}"
  EXPECT="budget/README.md budget/budget.py budget/pft-budget.env.example budget/systemd/pft-budget-sampler.service "
fi
DRILL=pft-budget-drill-false.service
# active before the run and unrelated to pft-budget (feed digests, image findings, memtrend after the 12-25 reboots)
KNOWN_RE="${KNOWN_RE:-^(PFTUpstreamFeedQuiet|PFTImagescanFixableHighCritical|PFTRuleDead) (pending|firing)\$}"
PRE_RE="$KNOWN_RE"
[ "$RERUN" = 0 ] || PRE_RE="^(PFTUpstreamFeedQuiet|PFTImagescanFixableHighCritical|PFTRuleDead|PFTBudgetStale|PFTJobFailed) (pending|firing)\$"
TT="pft-drill-budjournal-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-budjournal
PROBE=budget/drill/journal-fix-probe.sh
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
on() { local h="$1"; shift; if [ "$h" = validator ]; then bash -c "$*"; else R "$*" </dev/null; fi; }
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done' </dev/null
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
HN="$(hostname)"; RHN="$(R hostname 2>/dev/null </dev/null)"; RHN="${RHN:-$HN}"; ME="$(id -un)"
red() { sed -E "s#$TT#<throwaway-topic>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b$ME\b#<user>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/home/[a-z0-9_-]+#~#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" | grep -vFf "$OPS"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
gate() { if [ "$1" = 0 ]; then echo "GATE PASS $2"; else echo "GATE FAIL $2"; FAILS=$((FAILS + 1)); fi; }
since="$(date -u +%s)"; HAD=0; MADE=0; MSTART=0; SIL=""
restore() {
  if [ "$MSTART" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MSTART=0; fi
  if [ "$MADE" = 1 ]; then
    if [ "$HAD" = 1 ]; then sudo -n mv -f "$BK" "$NE"; else sudo -n rm -f "$NE"; fi
    echo "pft-maint target restored (had a ntfy.env before: $HAD)"; MADE=0
  fi
  if [ -n "$SIL" ]; then
    echo "\$ expire rollout silence"; curl -s --max-time 10 -X DELETE "$AM/api/v2/silence/$SIL" -o /dev/null -w '  %{http_code}\n'; SIL=""
  fi
}
trap 'restore; rm -f "$OPS"' EXIT
node_ids() {
  sudo -n docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd
  R "sudo -n docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry" </dev/null
}
srv_state() {
  curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state{container="postfiatd-sentry"} == 1' | jq -r '.data.result[0].metric.state // "unknown"'
}
# "NAME STATE" of every pending/firing alert but the watchdog
other_alerts() {
  curl -s --max-time 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname != "PFTAlertPipelineWatchdog") | "\(.labels.alertname) \(.state)"' | sort -u
}
probe() { # HOST PHASE -> the probe's output (journal-fix-probe.sh at HEAD, fed over stdin)
  if [ "$1" = validator ]; then bash "$PROBE" "$2"; else R "bash -s -- $2" < "$PROBE"; fi
}
drill_row() { # HOST -> the drill unit's report row as JSON
  on "$1" "sudo -n pft-budget report --json | jq -c '.units[] | select(.unit == \"$DRILL\") | {host, unit, invocations, failed_runs, unknown_runs, reasons}'"
}

echo "pft-budget journal result fallback - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }
echo "operator alert topics to read back: $(wc -l < "$OPS") (not printed)"

echo; echo "== P. preflight (read-only)"
x "sha256sum budget/budget.py budget/drill/journal-fix-run.sh $PROBE; git show $FROM:budget/budget.py | sha256sum; sudo -n sha256sum /usr/local/lib/pft-budget/budget.py; R 'sha256sum /usr/local/lib/pft-budget/budget.py'"
OLD="$(sed -n 4p <<<"$XOUT" | cut -c1-64)"
[ "$(sed -n 5p <<<"$XOUT" | cut -c1-64)" = "$OLD" ] && [ "$(sed -n 6p <<<"$XOUT" | cut -c1-64)" = "$OLD" ]; gate $? "installed helper = ${FROM:0:8} bytes on both hosts"
x "git diff --name-only $FROM $SHA -- budget alerts fleet | grep -vE '^budget/(logs|tests|drill)/' | sort | tr '\n' ' '"
[ "$XOUT" = "$EXPECT" ]; gate $? "changed since ${FROM:0:8} (outside logs/tests/drill): $EXPECT"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
[ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ]; gate $? "pft-integrity PASS on both hosts"
x "srv_state"
[ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ]; gate $? "both nodes full or proposing"
x "node_ids"; NODES_BEFORE="$XOUT"
[ "$XRC" = 0 ] && [ "$(grep -c . <<<"$XOUT")" = 2 ]; gate $? "both node containers inspected"
x "other_alerts"
! grep -vE "$PRE_RE" <<<"$XOUT" | grep -q .; gate $? "nothing pending/firing but the watchdog and $([ "$RERUN" = 1 ] && echo "KNOWN_RE + run 22's PFTBudgetStale/PFTJobFailed" || echo KNOWN_RE)"
x "systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service | tr '\n' ' '; echo; R 'systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service' | tr '\n' ' '"
[ -s "$OPS" ]; gate $? "operator alert topics found"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== W. rollout silence + pft-maint window (target: throwaway topic)"
ends="$(date -u -d '+40 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK pft-budget journal fallback $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTBudget.*|PFTJob.*|PFTIntegrity.*|PFTFleet.*|PFTAptrust.*|PFTKeyEscrow.*|PFTSchedaudit.*|PFTRuleDead|PFTRulecheck.*|PFTTextfileStale", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "budget-journalfix", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
[ -n "$SIL" ]; gate $? "Alertmanager rollout silence until $ends (budget/job/integrity/fleet/rule alerts; not the watchdog)"
sudo -n test -e "$NE" && HAD=1
{ [ "$HAD" = 0 ] || sudo -n cp -p "$NE" "$BK"; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' "$TT" | sudo -n tee "$NE" >/dev/null && sudo -n chmod 600 "$NE" && MADE=1
[ "$MADE" = 1 ]; gate $? "pft-maint target swapped to the throwaway topic (had one before: $HAD)"
x "sudo -n pft-maint start --ttl 30m --reason '$TASK pft-budget journal fallback'"; [ "$XRC" = 0 ] && MSTART=1
gate "$XRC" "pft-maint window open"
w=0; until R "sudo -n pft-maint active" </dev/null >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" </dev/null >/dev/null 2>&1; gate $? "sentry has the window after ${w}s"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== B. BEFORE: old helper ${FROM:0:8}"
[ "$RERUN" = 0 ] || echo "RERUN: skipped - the old helper b02085f5 is no longer installed; its BEFORE probes on both hosts are in logs/22"
[ "$RERUN" = 1 ] || for h in validator sentry; do
  x "probe $h before"
  grep -q '^RECORD before heal .*"result":null.*"result_source":null' <<<"$XOUT" && grep -q 'heal systemctl show after: .*InvocationID= ' <<<"$XOUT"
  gate $? "$h BEFORE: heal unloaded (InvocationID empty) -> old record result null"
  grep -q '^RECORD before false .*"result":null.*"exit_status":null' <<<"$XOUT" && grep -q '^false systemd-run exit 1$' <<<"$XOUT"
  gate $? "$h BEFORE: transient exits 1 -> old record result null, exit_status null"
  x "drill_row $h"
  grep -q '"failed_runs":0' <<<"$XOUT"; gate $? "$h BEFORE: report counts the failed transient run in failed_runs 0 times (the defect)"
done

echo; echo "== I. install.sh on both hosts + integrity accept in the same step"
x "sudo -n bash budget/install.sh --host validator"
gate "$XRC" "validator: install.sh --host validator exit 0"
x "git archive --format=tar $SHA budget | R 'd=\$(mktemp -d -p ~/.cache b8b07-install.XXXXXX) && tar -x -C \"\$d\" && sudo -n bash \"\$d/budget/install.sh\" --host sentry; rc=\$?; rm -rf \"\$d\"; exit \$rc'"
gate "$XRC" "sentry: install.sh --host sentry (git archive of budget/ at $SHORT) exit 0"
for h in validator sentry; do
  x "on $h 'sudo -n pft-integrity verify | grep -E \"^[[:space:]]*\\[(WARN|FAIL)\\]|RESULT\"'"
  CH="$(grep -E '^[[:space:]]*\[(WARN|FAIL)\]' <<<"$XOUT")"
  [ -n "$CH" ] && ! grep -qv 'pft-budget' <<<"$CH" && ! grep -q 'postfiatd' <<<"$CH"
  gate $? "$h: changed integrity items are pft-budget paths only"
  x "on $h 'sudo -n pft-integrity accept --reason \"$TASK: pft-budget $SHORT journal result fallback via install.sh\" | tail -2'"
  gate "$XRC" "$h: pft-integrity accept"
done
x "sha256sum budget/budget.py budget/systemd/pft-budget-sampler.service | cut -c1-64; sudo -n sha256sum /usr/local/lib/pft-budget/budget.py /etc/systemd/system/pft-budget-sampler.service | cut -c1-64; R 'sha256sum /usr/local/lib/pft-budget/budget.py /etc/systemd/system/pft-budget-sampler.service' | cut -c1-64"
[ "$(sed -n '1p;3p;5p' <<<"$XOUT" | sort -u | wc -l)" = 1 ] && [ "$(sed -n '2p;4p;6p' <<<"$XOUT" | sort -u | wc -l)" = 1 ]
gate $? "installed helper + sampler unit = HEAD bytes on both hosts"
x "sudo -n systemctl restart pft-budget-sampler.service && R 'sudo -n systemctl restart pft-budget-sampler.service' && sleep 5 && systemctl is-active pft-budget-sampler.service && R 'systemctl is-active pft-budget-sampler.service' && systemctl show -p SupplementaryGroups --value pft-budget-sampler.service"
[ "$XRC" = 0 ] && [ "$(grep -cx active <<<"$XOUT")" = 2 ] && grep -qx systemd-journal <<<"$XOUT"; gate $? "both samplers restarted on the new unit (SupplementaryGroups=systemd-journal) and active"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== A. AFTER: helper $SHORT"
for h in validator sentry; do
  x "probe $h after"
  grep -q '^RECORD after heal .*"v":2.*"result":"success","result_source":"journal".*' <<<"$XOUT" && grep -q '^RECORD after heal .*"exit_status":0' <<<"$XOUT"
  gate $? "$h AFTER: heal (unloaded) -> v2 record result success, result_source journal, exit_status 0"
  grep -q '^RECORD after false .*"exit_status":1.*' <<<"$XOUT" && grep -q '^RECORD after false .*"result":"exit-code","result_source":"journal"' <<<"$XOUT" && grep -q '^false systemd-run exit 1$' <<<"$XOUT"
  gate $? "$h AFTER: transient exits 1 -> result exit-code, exit_status 1, result_source journal"
  x "drill_row $h"
  grep -q '"failed_runs":1,"unknown_runs":1' <<<"$XOUT"
  gate $? "$h AFTER: report failed_runs 1 (this run) + unknown_runs 1 (the BEFORE null record) for $DRILL"
done
x "sudo -n systemctl start pft-budget-collect.service && R 'sudo -n systemctl start pft-budget-collect.service' && sudo -n systemctl start pft-budget-pull@sentry.service && grep -h \"^pft_budget_\\(failed\\|unknown\\)_runs{.*unit=\\\"$DRILL\\\"\" $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom"
[ "$(grep -c "^pft_budget_failed_runs{.*$DRILL\"} 1$" <<<"$XOUT")" = 2 ] && [ "$(grep -c "^pft_budget_unknown_runs{.*$DRILL\"} 1$" <<<"$XOUT")" = 2 ]
gate $? "textfiles (validator + pulled sentry): pft_budget_failed_runs 1 and pft_budget_unknown_runs 1 for $DRILL"
x "systemctl show -p Result --value pft-budget-collect.service; R 'systemctl show -p Result --value pft-budget-collect.service'; stat -c '%s %n' $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom; grep -h '^pft_budget_up{' $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom; grep -hcE '^pft_budget_(failed|unknown)_runs\{.*\} 0\$' $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom"
[ "$(grep -cx success <<<"$XOUT")" = 2 ] && [ "$(grep -c '} 1$' <<<"$XOUT")" = 2 ] && [ "$(awk '/pft_budget_validator.prom/ {print ($1 <= 65000)}' <<<"$XOUT")" = 1 ] && [ "$(tail -2 <<<"$XOUT" | tr '\n' ' ')" = "0 0 " ]
gate $? "collect Result success + pft_budget_up 1 on both hosts, validator textfile <= TEXT_MAX_BYTES 65000, no zero-valued failed/unknown lines"

echo; echo "== E. integrity, skew, samplers, nodes; end window, restore, read back"
x "sleep 60; systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service; R 'systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service'"
[ "$(grep -cx 'NRestarts=0' <<<"$XOUT")" = 2 ] && [ "$(grep -cx 'ActiveState=active' <<<"$XOUT")" = 2 ]; gate $? "both samplers still active 60 s later, NRestarts=0"
x "sudo -n journalctl -u pft-budget-sampler.service --since @$since --no-pager -q -p warning | grep -c .; R 'sudo -n journalctl -u pft-budget-sampler.service --since @$since --no-pager -q -p warning | grep -c .'"
[ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ]; gate $? "no sampler warnings/errors in the journal on either host since the run started"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
[ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ]; gate $? "pft-integrity PASS on both hosts"
x "sudo -n pft-fleet skew | grep -E ' budget |^RESULT'; echo skew_rc=\${PIPESTATUS[0]}"
[ "$(grep -cE '^ *(validator|sentry) +budget +CURRENT' <<<"$XOUT")" = 2 ]; gate $? "pft-fleet skew: budget CURRENT on both hosts"
x "node_ids"; [ "$XOUT" = "$NODES_BEFORE" ]; gate $? "postfiatd + postfiatd-sentry: same container id, StartedAt, RestartCount"
x "srv_state"; [ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ]; gate $? "both nodes full or proposing at the end"
restore
x "for i in \$(seq 0 15 300); do n=\$(other_alerts | grep -vE \"\$KNOWN_RE\" | grep -c .); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; other_alerts"
! grep -E '^[A-Z]' <<<"$XOUT" | grep -vE "$KNOWN_RE" | grep -q .; gate $? "nothing but the watchdog and KNOWN_RE alerts pending/firing after the silence ended"
echo "operator topic read-back waits 60 s"; sleep 60
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title' | wc -l"
echo "throwaway topic: $XOUT message(s) (pft-maint spools start/end into the daily digest instead of pushing)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator alert topic #$i: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
[ "$OPN" = 0 ]; gate $? "operator alert topics received nothing during the run ($i topic(s))"
echo; echo "journal-fix-run done $(date -u +%FT%TZ): RESULT: $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
