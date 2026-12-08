#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host install of the projection fix (task_bd94f653: PROJ_MIN_RUNS=10 + Theil-Sen slope) through
# budget/install.sh on each host, inside a pft-maint window. Built from ./upgrade-run.sh (run 15 PASS); differences:
# install.sh instead of pft-fleet sync (the sentry gets a `git archive` of budget/ at HEAD), pft-integrity accept on
# both hosts after the install, before/after reports + Prometheus queries for pft-imagescan.service, and node state
# from the validator's host RPC + Prometheus statewatch (never `docker exec` into the node containers).
# Restarts no node and changes no node config: only pft-budget files + pft-budget-sampler restarts.
#   0. preflight: integrity PASS, nodes full, installed helper = FROM bytes, only the expected files changed since,
#      nothing pending/firing but the watchdog, KNOWN_RE alerts and PFTBudgetCapReached{unit=pft-imagescan.service}.
#   1. BEFORE: report rows + Prometheus verdict/projection/ALERTS for pft-imagescan.service on both hosts.
#   2. rollout silence + pft-maint window ([MAINT] to a throwaway topic).
#   3. install.sh --host validator / --host sentry; bytes = HEAD; pft-integrity accept on both hosts.
#   4. sampler restart, collect, pull.  5. AFTER: same rows/queries: no FAIL, no projection, alert inactive.
#   6. integrity PASS, fleet skew CURRENT, timers, postfiatd untouched (container StartedAt + .env/compose sha).
#   7. restore, read back every operator topic (0 messages).
#   bash budget/drill/fix-install-run.sh 2>&1 | tee LOG     (repo root, agent user, clean pushed HEAD; run detached)
#   PREFLIGHT_ONLY=1 bash budget/drill/fix-install-run.sh
#   RESUME=1: continue after run 17 (logs/17), which installed + accepted on both hosts and then stopped at its own
#      integrity grader (it matched '^WARN' but pft-integrity prints items as '  [WARN] item change detail'; fixed here). Preflight expects the
#      HEAD helper already installed and run 17's rollout silence (budget-projfix) still active; step 3 re-runs
#      install.sh on both hosts (the files it rewrites show up as changed items again) and the run goes on to the end.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_bd94f653
UNIT=pft-imagescan.service
FROM="${FROM:-f540d49}"; EXPECT="${EXPECT:-budget/README.md budget/budget.py budget/install.sh budget/pft-budget.env.example }"
# known alerts unrelated to budget (feed digests, the sentry's owed kernel reboot) that may stay active throughout
KNOWN_RE="${KNOWN_RE:-^(PFTUpstreamFeedQuiet|PFTVulnRebootOwed) (pending|firing) - (active|suppressed|none)\$}"
DEFECT_RE="^PFTBudgetCapReached (pending|firing) ${UNIT//./\\.} (active|suppressed|none)\$"
TT="pft-drill-budget-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#/root/#~/#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-budget
SWAPPED=0; MAINT=0; HAD=0; SIL=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real monitor target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
}
trap 'restore; rm -f "$OPS"' EXIT
# node state without entering the containers: validator host RPC (public method), sentry via Prometheus statewatch
srv_state() {
  curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state{container="postfiatd-sentry"} == 1' | jq -r '.data.result[0].metric.state // "unknown"'
}
# container id, start time and restart count: unchanged = no restart, no re-create (a config change needs one)
node_ids() {
  sudo -n docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd
  R "sudo -n docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry"
}
# alerts other than the watchdog, with whether AM suppresses them: "NAME STATE UNIT SUPPRESSED"
other_alerts() {
  local p a
  p="$(curl -s --max-time 10 "$PROM/api/v1/alerts")"
  if [ -z "$p" ] || ! jq -e 'type == "object"' <<<"$p" >/dev/null; then echo query-error; return; fi
  a="$(curl -s --max-time 10 "$AM/api/v2/alerts")"
  if [ -z "$a" ] || ! jq -e 'type == "array"' <<<"$a" >/dev/null; then echo query-error; return; fi
  jq -r --argjson am "$a" '.data.alerts[] | select(.labels.alertname != "PFTAlertPipelineWatchdog")
    | .labels.alertname as $n | (.labels.unit // "-") as $u
    | ([$am[] | select(.labels.alertname == $n and (.labels.unit // "-") == $u) | .status.state] | first // "none") as $s
    | "\($n) \(.state) \($u) \($s)"' <<<"$p"
}
pq() { curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric.host // .metric.alertname) \(.metric.alertstate // "") \(.value[1])"' | sort; }
rows() {
  x "sudo -n pft-budget report | grep -E '^(host|validator) .*$UNIT |^RESULT'; R 'sudo -n pft-budget report' | grep -E '^(host|sentry) .*$UNIT |^RESULT'"
  x "sudo -n pft-budget report --json | jq -c '.units[] | select(.unit == \"$UNIT\") | {host, invocations, verdict, proj30, proj90, slope_per_day, target, reasons}'; R 'sudo -n pft-budget report --json' | jq -c '.units[] | select(.unit == \"$UNIT\") | {host, invocations, verdict, proj30, proj90, slope_per_day, target, reasons}'"
  JSON="$XOUT"
  x "echo 'pft_budget_verdict{unit=\"$UNIT\"} (0 OK, 1 WARN, 2 FAIL):'; pq 'pft_budget_verdict{unit=\"$UNIT\"}'; echo 'pft_budget_projected_30d_bytes{unit=\"$UNIT\"}:'; pq 'pft_budget_projected_30d_bytes{unit=\"$UNIT\"}'; echo 'ALERTS{alertname=\"PFTBudgetCapReached\",unit=\"$UNIT\"}:'; pq 'ALERTS{alertname=\"PFTBudgetCapReached\",unit=\"$UNIT\"}'"
}
echo "budget projection-fix install - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum budget/budget.py budget/pft-budget.sh budget/install.sh budget/drill/fix-install-run.sh | cut -c1-64; sudo -n sha256sum /usr/local/lib/pft-budget/budget.py | cut -c1-64; R 'sha256sum /usr/local/lib/pft-budget/budget.py | cut -c1-64'"
NEW="$(sed -n 1p <<<"$XOUT")"
RESUME="${RESUME:-0}"
if [ "$RESUME" = 1 ]; then
  check "RESUME: installed helper on both hosts = HEAD (installed by run 17)" "$([ "$(grep -cx "$NEW" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
else
  check "installed helper on both hosts differs from HEAD (install pending)" "$([ "$(grep -cx "$NEW" <<<"$XOUT")" = 1 ] && [ "$(sed -n 5p <<<"$XOUT")" = "$(sed -n 6p <<<"$XOUT")" ] && echo 0 || echo 1)"
fi
x "git diff --stat $FROM $SHA -- budget/systemd budget/pft-budget.sh alerts/budget.rules.yml | tail -1; git diff -U0 $FROM $SHA -- fleet/manifest.tsv | grep -E '^[+-]budget[[:space:]]'; git diff --name-only $FROM $SHA -- budget | grep -vE '^budget/(logs|tests|drill)/' "
[ "$RESUME" = 1 ] || check "installed helper = $FROM bytes on both hosts" "$([ "$(git show "$FROM":budget/budget.py | sha256sum | cut -c1-64)" = "$(sudo -n sha256sum /usr/local/lib/pft-budget/budget.py | cut -c1-64)" ] && [ "$(git show "$FROM":budget/budget.py | sha256sum | cut -c1-64)" = "$(R 'sha256sum /usr/local/lib/pft-budget/budget.py' | cut -c1-64)" ] && echo 0 || echo 1)"
check "since the installed commit $FROM only: $EXPECT(no unit/script/rule/manifest change)" "$([ "$(sort <<<"$XOUT" | grep -v '^$' | tr '\n' ' ')" = "$EXPECT" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_ids"
NODES_BEFORE="$XOUT"
check "both node containers inspected" "$([ "$XRC" = 0 ] && [ "$(grep -c . <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "other_alerts; curl -s $AM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | \"silence \(.createdBy) \(.endsAt)\"'"
check "alert queries answered" "$(grep -q query-error <<<"$XOUT" && echo 1 || echo 0)"
OLDSIL=""
if [ "$RESUME" = 1 ]; then
  OLDSIL="$(curl -s --max-time 10 "$AM/api/v2/silences" | jq -r '[.[] | select(.status.state == "active" and .createdBy == "budget-projfix")] | first | .id // empty')"
  check "RESUME: run 17's rollout silence (budget-projfix) still active" "$([ -n "$OLDSIL" ] && echo 0 || echo 1)"
fi
BAD="$(grep -vE "$KNOWN_RE" <<<"$XOUT" | grep -vE "$DEFECT_RE" | { if [ "$RESUME" = 1 ]; then grep -v '^silence budget-projfix '; else cat; fi; } | grep -c .)"
check "nothing but the watchdog, the known alerts and the defect (PFTBudgetCapReached $UNIT); no other active silence" "$([ "$BAD" = 0 ] && echo 0 || echo 1)"
echo; echo "== 1. BEFORE: $UNIT on both hosts (old helper $FROM)"
rows
if [ "$RESUME" = 1 ]; then echo "RESUME: the BEFORE rows of the old helper are in run 17 (logs/17); these rows are already the fixed helper's"
else check "BEFORE: $UNIT FAILs on both hosts on a 30-day projection >= cap" "$([ "$(grep -c '"verdict":"FAIL".*30-day projection [0-9]*MiB >= cap 768MiB' <<<"$JSON")" = 2 ] && echo 0 || echo 1)"; fi

[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 2. rollout silence (fleet/aptrust/jobwatch/keyescrow/integrity see a rewritten file + a restarted service; not the watchdog)"
ends="$(date -u -d '+40 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK budget projection fix $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTBudget.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTJob.*|PFTKeyEscrow.*|PFTIntegrity.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "budget-projfix", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 30m --reason '$TASK budget projection fix'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== 3. install.sh on both hosts"
x "sudo -n bash budget/install.sh --host validator"
check "validator: install.sh --host validator exit 0" "$XRC"
x "git archive --format=tar $SHA budget | R 'd=\$(mktemp -d -p ~/.cache bd94-install.XXXXXX) && tar -x -C \"\$d\" && sudo -n bash \"\$d/budget/install.sh\" --host sentry; rc=\$?; rm -rf \"\$d\"; exit \$rc'"
check "sentry: install.sh --host sentry (git archive of budget/ at $SHORT) exit 0" "$XRC"
x "sha256sum budget/budget.py budget/pft-budget.sh | cut -c1-64; sudo -n sha256sum /usr/local/lib/pft-budget/budget.py /usr/local/bin/pft-budget | cut -c1-64; R 'sha256sum /usr/local/lib/pft-budget/budget.py /usr/local/bin/pft-budget | cut -c1-64'"
check "installed helper + script = HEAD bytes on both hosts" "$([ "$(sed -n '1p;3p;5p' <<<"$XOUT" | sort -u | wc -l)" = 1 ] && [ "$(sed -n '2p;4p;6p' <<<"$XOUT" | sort -u | wc -l)" = 1 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^[[:space:]]*\[(WARN|FAIL)\]|RESULT'; R 'sudo -n pft-integrity verify' | grep -E '^[[:space:]]*\[(WARN|FAIL)\]|RESULT'"
# a changed sha256 is a FAIL item in pft-integrity: every WARN/FAIL item must be a pft-budget path, none of postfiatd
CH="$(grep -E '^[[:space:]]*\[(WARN|FAIL)\]' <<<"$XOUT")"  # items print as '  [WARN] item change detail' (run 17 matched '^WARN')
check "integrity before accept: changed items are pft-budget files only (nothing of postfiatd or any other path)" "$([ -n "$CH" ] && ! grep -qv 'pft-budget' <<<"$CH" && ! grep -q 'postfiatd' <<<"$CH" && echo 0 || echo 1)"
x "sudo -n pft-integrity accept --reason '$TASK: pft-budget $SHORT (PROJ_MIN_RUNS + Theil-Sen) via install.sh' | tail -2; R \"sudo -n pft-integrity accept --reason '$TASK: pft-budget $SHORT (PROJ_MIN_RUNS + Theil-Sen) via install.sh'\" | tail -2"
check "pft-integrity accept on both hosts" "$XRC"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== 4. restart the samplers (load the shipped helper), collect on both hosts, pull the sentry"
x "sudo -n systemctl restart pft-budget-sampler.service && R 'sudo -n systemctl restart pft-budget-sampler.service' && sleep 5 && systemctl is-active pft-budget-sampler.service && R 'systemctl is-active pft-budget-sampler.service'"
check "both samplers restarted and active" "$([ "$XRC" = 0 ] && [ "$(grep -cx active <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-budget-collect.service && R 'sudo -n systemctl start pft-budget-collect.service' && sudo -n systemctl start pft-budget-pull@sentry.service && echo collected"
check "collect on both hosts + pull exit 0" "$XRC"

echo; echo "== 5. AFTER: $UNIT on both hosts (helper $SHORT)"
rows
check "AFTER: $UNIT on both hosts: no FAIL, no projection, insufficient-history reason" "$([ "$(grep -c '"verdict":"WARN","proj30":null,"proj90":null,"slope_per_day":null.*insufficient history: [0-9] run(s) < PROJ_MIN_RUNS 10: no projection' <<<"$JSON")" = 2 ] && echo 0 || echo 1)"
x "grep -h \"^pft_budget_verdict{.*unit=\\\"$UNIT\\\"\" $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom; grep -h \"^pft_budget_projected_30d_bytes{.*unit=\\\"$UNIT\\\"\" $TF/pft_budget_validator.prom $TF/pft_budget_sentry.prom | grep -c ."
check "textfiles: $UNIT verdict 1 (WARN) on both hosts, no 30-day projection series" "$([ "$(grep -c ' 1$' <<<"$XOUT")" = 2 ] && [ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 300); do v=\$(pq 'pft_budget_verdict{unit=\"$UNIT\"}' | awk '{print \$NF}' | paste -sd ' '); p=\$(pq 'pft_budget_projected_30d_bytes{unit=\"$UNIT\"}' | grep -c .); a=\$(pq 'ALERTS{alertname=\"PFTBudgetCapReached\",unit=\"$UNIT\"}' | grep -c .); echo \"+\${i}s: verdicts \$v projections \$p alerts \$a\"; [ \"\$v|\$p|\$a\" = '1 1|0|0' ] && break; sleep 15; done"
check "Prometheus: $UNIT verdict 1 on both hosts, no projection series, PFTBudgetCapReached{unit=$UNIT} inactive" "$(tail -1 <<<"$XOUT" | grep -q 'verdicts 1 1 projections 0 alerts 0$' && echo 0 || echo 1)"
x "pq 'ALERTS{alertname=\"PFTBudgetCapReached\"}' | grep -c .; other_alerts | grep -c '^PFTBudget'"
check "no PFTBudgetCapReached series at all, no PFTBudget alert pending/firing" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
x "sleep 60; systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service; R 'systemctl show -p NRestarts -p ActiveState pft-budget-sampler.service'"
check "both samplers still active 60 s after the restart, NRestarts=0" "$([ "$(grep -cx 'NRestarts=0' <<<"$XOUT")" = 2 ] && [ "$(grep -cx 'ActiveState=active' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-rulecheck.service' && sudo -n systemctl start pft-rulecheck.service pft-rulecheck-pull.service && for i in \$(seq 0 15 300); do n=\$(curl -s $PROM/api/v1/query --data-urlencode 'query=pft_rulecheck_rule_dead{rule=~\"PFTBudget.*\"} == 1' | jq '.data.result | length'); a=\$(other_alerts | grep -c '^PFTRuleDead'); echo \"+\${i}s: dead \$n alert \$a\"; [ \"\$n\$a\" = 00 ] && break; sleep 15; done"
check "rulecheck: no PFTBudget rule dead/partial, PFTRuleDead inactive" "$(tail -1 <<<"$XOUT" | grep -q 'dead 0 alert 0$' && echo 0 || echo 1)"

echo; echo "== 6. integrity, skew, timers, nodes untouched"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fleet skew | grep -E ' budget '"
check "pft-fleet skew: budget CURRENT on both hosts" "$([ "$(grep -cE '^ *(validator|sentry) +budget +CURRENT' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl is-active pft-budget-collect.timer pft-budget-pull@sentry.timer; R 'systemctl is-active pft-budget-collect.timer'; systemctl is-failed pft-budget-sampler.service pft-budget-collect.service; R 'systemctl is-failed pft-budget-sampler.service pft-budget-collect.service'"
check "timers active, nothing failed" "$([ "$(head -3 <<<"$XOUT" | grep -cx active)" = 3 ] && [ "$(grep -cx failed <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "node_ids"
check "postfiatd + postfiatd-sentry: same container id, StartedAt and RestartCount as before (no restart, no re-create)" "$([ "$XOUT" = "$NODES_BEFORE" ] && echo 0 || echo 1)"

echo; echo "== 7. end window, restore, read back"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r '.title'"
check "the [MAINT] start and end messages reached the throwaway topic" "$([ "$(grep -c '^\[MAINT\]' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 300); do n=\$(other_alerts | grep -vE \"\$KNOWN_RE\" | grep -c .); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; other_alerts"
check "nothing but the watchdog and KNOWN_RE alerts pending/firing at the end" "$(grep -E '^[A-Z]' <<<"$XOUT" | grep -qvE "$KNOWN_RE" && echo 1 || echo 0)"
x "curl -s --max-time 10 -X DELETE $AM/api/v2/silence/$SIL -o /dev/null -w '%{http_code}\n'; curl -s $AM/api/v2/silences | jq '[.[] | select(.status.state == \"active\")] | length'"
[ -z "$OLDSIL" ] || x "curl -s --max-time 10 -X DELETE $AM/api/v2/silence/$OLDSIL -o /dev/null -w '%{http_code}\n'; curl -s $AM/api/v2/silences | jq '[.[] | select(.status.state == \"active\")] | length'"
check "rollout silence(s) expired, 0 active silences" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "200 0 " ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing at the end" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "fix-install-run done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
