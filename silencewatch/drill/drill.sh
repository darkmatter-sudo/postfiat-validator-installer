#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # os-release; remote and x commands are single-quoted on purpose (expand later)
# Recorded install + live drill of silencewatch on the validator (the host that runs ../alerts) at the current HEAD
# (task_93131c1290f4ca5cfcbacafcdd85f5fc). Install part built from ../../alertstats/drill/install-run.sh (PASS).
#   0. preflight: integrity PASS both hosts, nodes full (+ container start times), not installed, HEAD carries the
#      manifest/prometheus/rulecheck lines, no active silence, only the watchdog (+ KNOWN_PENDING) in Prometheus.
#   1. rollout silence (not the watchdog, not PFTSilence*).  2. pft-maint window (notes spooled for the digest; any
#      push would go to a throwaway topic).
#   3. pft-fleet: fleet (manifest copy), silencewatch, aptrust.  4. install.sh (first audit through the unit).
#   5. pft-schedaudit/jobwatch/integrity accept on both hosts.  6. settle, expire the rollout silence, unit -> exit 0.
#   7. load the alert rules (after the textfile is clean, so nothing can fire from the rollout silence).
#   8. DRILL: a synthetic info alert (routes to the digest receiver: no push) + four silences, each <= 15 min:
#        D1 LONG (15 min, run with --max-duration 10m)  D2 NO_REASON  D3 BROAD + PAGE (host label no alert carries)
#        D4 HIDING (hides only the synthetic alert). check table + json + textfile, AM cross-check, live unit run.
#   9. expire the four silences, resolve the synthetic alert, check exit 0, unit textfile all zero, nothing fired.
#  10. restore + VERIFIED: integrity, nodes full + not restarted, aptrust, skew, rulecheck, timer; zero operator ntfy.
#   bash silencewatch/drill/drill.sh 2>&1 | tee LOG    (from the repo root, as the agent user)
#   PREFLIGHT_ONLY=1 bash silencewatch/drill/drill.sh   (step 0 only; changes nothing)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_93131c12
KNOWN_PENDING="${KNOWN_PENDING:-}"
TT="pft-drill-silencewatch-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
OUT="${OUT:-$REPO/silencewatch/logs/01-drill-out}"; case "$OUT" in /*) ;; *) OUT="$REPO/$OUT" ;; esac
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
RHOME="$(R 'echo $HOME' 2>/dev/null)"; RHOME="${RHOME:-/nonexistent-remote-home}"
red() { sed -E "s#$HOME#~#g; s#$RHOME/#<sentry-home>/#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#<redacted-ip>(:9[0-9]{3})#127.0.0.1\1#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-silencewatch
SWAPPED=0; MAINT=0; HAD=0; SIL=""; DRILL_IDS=""; SYN=0; MSTART=""; MEND=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
expire() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X DELETE "$AM/api/v2/silence/$1"; }
syn_alert() { # $1 = endsAt: the synthetic drill alert (severity info -> digest receiver, never pushed)
  jq -nc --arg s "$SYN_START" --arg e "$1" '[{labels: {alertname: "PFTSilencewatchDrill", severity: "info", host: "validator", drill: "silencewatch"},
    annotations: {summary: "silencewatch drill: synthetic alert for the HIDING case (not a real condition)"}, startsAt: $s, endsAt: $e}]' |
    curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/alerts" -d @-
}
end_window() { # end the pft-maint window and put the real ntfy.env back (keyescrow sees the swap as drift)
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; MEND="$(sudo -n pft-maint end 2>&1)"; printf '%s\n' "$MEND" | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real monitor target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
}
restore() {
  for id in $DRILL_IDS; do echo "restore: expire drill silence ${id:0:8}: HTTP $(expire "$id")"; done; DRILL_IDS=""
  if [ "$SYN" = 1 ]; then echo "restore: resolve the synthetic alert: HTTP $(syn_alert "$(date -u +%FT%TZ)")"; SYN=0; fi
  end_window
  if [ -n "$SIL" ]; then echo "restore: expire rollout silence ${SIL:0:8}: HTTP $(expire "$SIL")"; SIL=""; fi
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() { # both nodes' server_state, validator first
  sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state
  R "sudo -n docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r .result.info.server_state"
}
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; R "sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd-sentry"; }
active_silences() { curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == "active")] | length'; }
echo "silencewatch install + drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum silencewatch/silencewatch.py silencewatch/install.sh silencewatch/drill/drill.sh silencewatch/systemd/* alerts/silencewatch.rules.yml fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "started"; STARTED0="$XOUT"
x "ls /usr/local/bin/pft-silencewatch /etc/systemd/system/pft-silencewatch.service /etc/systemd/system/pft-silencewatch.timer 2>&1"
check "not installed yet" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "grep -c '^silencewatch ' fleet/manifest.tsv; grep -c silencewatch.rules.yml alerts/prometheus.yml; grep -c pft_silencewatch rulecheck/pft-rulecheck.conf.example"
check "HEAD lists 3 silencewatch manifest lines, the rule file and 2 rulecheck lines" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "3 1 2 " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-silencewatch\")] | length'"
echo "silencewatch rule groups loaded before the run: $XOUT (0 on a first install; step 7 reloads and checks either way)"
x "for c in python3 docker jq; do command -v \$c; done | wc -l; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf"
check "python3 docker jq and a pft-rulecheck conf on the validator" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "3 rc-conf " ] && echo 0 || echo 1)"
x "sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c; sudo -n sed -n 's/^TEXT_BUDGET=//p' /etc/pft-jobwatch.env"
JW_V="$(sed -n 1p <<<"$XOUT")"; JW_BUDGET="$(sed -n 2p <<<"$XOUT")"; JW_BUDGET="${JW_BUDGET:-61440}"
check "jobwatch textfile has room for the new timer (validator $JW_V + 1200 <= budget $JW_BUDGET)" "$([ $((JW_V + 1200)) -le "$JW_BUDGET" ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "active_silences; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "curl -s $AM/api/v2/alerts | jq -r '.[] | .labels | [.alertname, (.page // \"-\")] | @tsv' | sort | uniq -c"
check "no page=\"yes\" alert active in Alertmanager" "$(grep -qP '\tyes$' <<<"$XOUT" && echo 1 || echo 0)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow see new files and timers; not the watchdog)"
ends="$(date -u -d '+40 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK silencewatch rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTKeyEscrow.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "silencewatch-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "rollout silence ${SIL:0:8} created until $ends (expired in step 6, before the drill)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
gate

echo; echo "== 2. pft-maint window; its ntfy target is a throwaway topic for the run (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && sudo -n install -o root -g root -m 600 /dev/null \$NE && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed (600 root)" "$([ "$XRC" = 0 ] && grep -qx '600 root' <<<"$XOUT" && echo 0 || echo 1)"
gate
x "sudo -n pft-maint start --ttl 35m --reason '$TASK silencewatch install'"
[ "$XRC" = 0 ] && MAINT=1; MSTART="$XOUT"
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"
gate

echo; echo "== 3. pft-fleet: manifest (fleet add-on), silencewatch, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK silencewatch manifest lines'"
check "fleet manifest sync exit 0" "$XRC"
gate
x "sudo -n pft-fleet sync --addon silencewatch --to $SHA --apply --reason '$TASK silencewatch $SHORT first install'"
check "silencewatch sync exit 0 (files written + integrity accepted by pft-fleet)" "$XRC"
gate
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += silencewatch rows'"
check "aptrust sync exit 0 (its manifest copy follows the new rows, both hosts)" "$XRC"
gate
x "sha256sum silencewatch/silencewatch.py | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-silencewatch | cut -c1-64"
check "installed script = repo bytes" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
gate

echo; echo "== 4. install.sh (first audit through the sandboxed unit, then the timer)"
x "sudo -n bash silencewatch/install.sh"
check "install exit 0, up 1, timer enabled, 2 rulecheck lines added" "$([ "$XRC" = 0 ] && grep -q 'pft_silencewatch_up{host="validator"} 1' <<<"$XOUT" && grep -q 'enabled pft-silencewatch.timer' <<<"$XOUT" && [ "$(grep -c 'added to /etc/pft-rulecheck.conf' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n bash silencewatch/install.sh 2>&1 | grep -E 'installed |added to|ERROR|changed: '"
check "second install run changes nothing (idempotent)" "$([ "$(grep -cE 'installed |added to|ERROR' <<<"$XOUT")" = 0 ] && grep -q 'changed: false' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n grep -n pft_silencewatch /etc/pft-rulecheck.conf"
check "2 pft_silencewatch rulecheck lines" "$([ "$(grep -c pft_silencewatch <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl show -p SuccessExitStatus,IPAddressAllow,IPAddressDeny,RestrictAddressFamilies,ProtectSystem,CapabilityBoundingSet,NoNewPrivileges pft-silencewatch.service"
x "sudo -n systemd-analyze security pft-silencewatch.service --no-pager | tail -1"
gate

echo; echo "== 5. new unit/timer: pft-schedaudit accept + collect, jobwatch inventory, then pft-integrity accept, both hosts"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-silencewatch timer installed' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'silencewatch|SUMMARY' | cut -c1-200"
check "jobwatch learns a 300 s interval for pft-silencewatch.timer" "$([ "$(grep -E 'silencewatch' <<<"$XOUT" | grep -cw 300)" = 1 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "sudo -n pft-integrity accept --reason '$TASK: silencewatch $SHORT installed (bin, units, timer, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "R \"sudo -n pft-integrity accept --reason '$TASK: aptrust allowlist copy += silencewatch rows ($SHORT)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts (baseline updated)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
gate

echo; echo "== 6. end the window + restore the real target, keyescrow re-run, settle, expire the rollout silence, clean audit"
end_window
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n test ! -e \$BK && echo backup gone"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "for i in \$(seq 0 15 300); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity\"))] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; echo \$n"
check "no rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow/integrity alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
gate
x "sudo -n pft-silencewatch check"
check "the installed check lists the rollout silence (1 active silence, as expected before expiry)" "$(grep -q '^RESULT: 1 active silence' <<<"$XOUT" && echo 0 || echo 1)"
echo "expire rollout silence ${SIL:0:8}: HTTP $(expire "$SIL")"; SIL=""
x "active_silences"
check "0 active silences after the rollout silence expired" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-silencewatch.service; systemctl show -p ExecMainStatus --value pft-silencewatch.service; grep -E '^pft_silencewatch_(up|active_silences|findings)\{' $TF/pft_silencewatch.prom"
check "unit exit 0, textfile up 1, 0 active, all 6 findings 0" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && grep -q 'up{host="validator"} 1$' <<<"$XOUT" && grep -q 'active_silences{host="validator"} 0$' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
gate

echo; echo "== 7. load the alert rules (alerts/ is mounted at /etc/pft-alerts) and check them"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 40 && curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess && curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-silencewatch\") | .rules[] | [.name, .health, .state] | @tsv'"
check "config reload ok, 2 silencewatch rules loaded, health ok, inactive" "$(grep -qx true <<<"$XOUT" && [ "$(grep -c '	ok	inactive' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/query --data-urlencode 'query={__name__=~\"pft_silencewatch_.*\"}' | jq -r '.data.result[] | \"\(.metric.__name__)\(if .metric.finding then \"{\" + .metric.finding + \"}\" else \"\" end) \(.value[1])\"' | grep -v collect_timestamp | sort"
check "Prometheus scrapes the textfile: up 1, 6 finding series all 0" "$(grep -qx 'pft_silencewatch_up 1' <<<"$XOUT" && [ "$(grep -c '^pft_silencewatch_findings{.*} 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
gate

echo; echo "== 8. DRILL: synthetic info alert + four silences (each <= 15 min), check output, Alertmanager cross-check"
SYN_START="$(date -u +%FT%TZ)"
x "sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml alertname=PFTSilencewatchDrill severity=info host=validator drill=silencewatch"
check "the synthetic alert routes to the digest receiver (no integration: never pushed)" "$([ "$XOUT" = digest ] && echo 0 || echo 1)"
gate
x "syn_alert $(date -u -d '+15 min' +%FT%TZ)"
[ "$XOUT" = 200 ] && SYN=1
check "synthetic alert PFTSilencewatchDrill{drill=\"silencewatch\"} posted (ends in 15 min)" "$([ "$XOUT" = 200 ] && echo 0 || echo 1)"
tf_grade() { # FILE -> 0 if every expected drill value is present exactly (keys: name, or name_FINDING)
  local t e
  t="$(grep -v '^#' "$1" | sed -E 's/\{host="validator",finding="([A-Z_]+)"\}/_\1/; s/\{host="validator"\}//' | awk '{print $1 "=" $2}')"
  for e in pft_silencewatch_up=1 pft_silencewatch_active_silences=4 pft_silencewatch_findings_LONG=1 pft_silencewatch_findings_NO_REASON=1 \
    pft_silencewatch_findings_BROAD=1 pft_silencewatch_findings_PAGE=1 pft_silencewatch_findings_WATCHDOG=0 pft_silencewatch_findings_HIDING=1 \
    pft_silencewatch_hidden_alerts=1 pft_silencewatch_matcher_disagreements=0; do
    grep -qxF -- "$e" <<<"$t" || { echo 1; return; }
  done
  echo 0
}
mk() { # NAME MINUTES COMMENT MATCHERS_JSON -> silence id
  jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$(date -u -d "+$2 min" +%FT%TZ)" --arg c "$3" --argjson m "$4" \
    '{matchers: $m, startsAt: $s, endsAt: $e, createdBy: "silencewatch-drill", comment: $c}' |
    curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d @- | jq -r '.silenceID // empty'
}
D1="$(mk D1 15 "$TASK silencewatch drill D1: LONG case (15 min > the drill's 10m limit)" '[{"name":"alertname","value":"PFTSilencewatchDrillLong","isRegex":false,"isEqual":true}]')"
D2="$(mk D2 9 "drill" '[{"name":"alertname","value":"PFTSilencewatchDrillNoReason","isRegex":false,"isEqual":true}]')"
D3="$(mk D3 9 "$TASK silencewatch drill D3: BROAD + PAGE case (host label no alert carries)" '[{"name":"host","value":"silencewatch-drill.invalid","isRegex":false,"isEqual":true}]')"
D4="$(mk D4 9 "$TASK silencewatch drill D4: HIDING case (synthetic drill alert only)" '[{"name":"alertname","value":"PFTSilencewatchDrill","isRegex":false,"isEqual":true},{"name":"drill","value":"silence.*","isRegex":true,"isEqual":true}]')"
DRILL_IDS="$D1 $D2 $D3 $D4"
echo "drill silences: D1 ${D1:0:8} D2 ${D2:0:8} D3 ${D3:0:8} D4 ${D4:0:8}"
check "4 drill silences created" "$([ "$(wc -w <<<"$DRILL_IDS")" = 4 ] && echo 0 || echo 1)"
gate
sleep 5
mkdir -p "$OUT"
x "curl -s $AM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | [.id[0:8], .startsAt, .endsAt, ([.matchers[] | .name + (if .isRegex then (if .isEqual then \"=~\" else \"!~\" end) else (if .isEqual then \"=\" else \"!=\" end) end) + .value] | join(\",\")), .comment] | @tsv'"
x "pft-silencewatch check --max-duration 10m"
check "table: 4 active silences, 4 with findings, exit 1" "$([ "$XRC" = 1 ] && grep -q '^RESULT: 4 active silence(s), 4 with findings -> exit 1$' <<<"$XOUT" && echo 0 || echo 1)"
x "pft-silencewatch check --max-duration 10m --format json --textfile $OUT/drill-textfile.prom > $OUT/drill-check.json; echo rc=\$?; jq -c '.silences[] | {id: .id[0:8], findings, rules_covered, page_rules_covered, watchdog, hidden_alerts, matcher_disagreements}' $OUT/drill-check.json"
J="$OUT/drill-check.json"
f() { jq -r --arg id "$1" '.silences[] | select(.id == $id) | .findings | join(",")' "$J"; }
echo "drill finding table: D1 $(f "$D1") | D2 $(f "$D2") | D3 $(f "$D3") | D4 $(f "$D4")"
check "D1 = LONG only" "$([ "$(f "$D1")" = LONG ] && echo 0 || echo 1)"
check "D2 = NO_REASON only" "$([ "$(f "$D2")" = NO_REASON ] && echo 0 || echo 1)"
check "D3 = BROAD,PAGE (not WATCHDOG: the live watchdog has no host label)" "$([ "$(f "$D3")" = BROAD,PAGE ] && echo 0 || echo 1)"
check "D4 = HIDING only" "$([ "$(f "$D4")" = HIDING ] && echo 0 || echo 1)"
x "jq -r '.silences[] | select(.findings | index(\"HIDING\")) | .hidden_alerts[]' $J"
check "the only hidden alert is the synthetic drill alert" "$([ "$(wc -l <<<"$XOUT")" = 1 ] && grep -q '\"alertname\": \"PFTSilencewatchDrill\"' <<<"$XOUT" && echo 0 || echo 1)"
x "jq '[.silences[].matcher_disagreements] | add' $J"
check "0 matcher disagreements with Alertmanager's silencedBy" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "curl -s '$AM/api/v2/alerts?silenced=true&active=false&inhibited=false' | jq -r '.[] | [.labels.alertname, (.status.silencedBy | map(.[0:8]) | join(\",\"))] | @tsv'"
check "Alertmanager: exactly one silenced alert, PFTSilencewatchDrill, silenced by D4 only (no real alert hidden)" "$([ "$XOUT" = "PFTSilencewatchDrill	${D4:0:8}" ] && echo 0 || echo 1)"
x "cat $OUT/drill-textfile.prom | grep -v '^#'"
check "drill textfile: up 1, active 4, LONG 1, NO_REASON 1, BROAD 1, PAGE 1, WATCHDOG 0, HIDING 1, hidden 1" "$(tf_grade "$OUT/drill-textfile.prom")"
x "sudo -n systemctl start pft-silencewatch.service; systemctl show -p ExecMainStatus,Result pft-silencewatch.service; grep -E '^pft_silencewatch_findings\{' $TF/pft_silencewatch.prom"
check "live unit (24h default limit): exit 1 = findings, Result=success, NO_REASON/BROAD/PAGE/HIDING 1, LONG 0" "$(grep -qx 'ExecMainStatus=1' <<<"$XOUT" && grep -qx 'Result=success' <<<"$XOUT" && [ "$(grep -cE 'finding="(NO_REASON|BROAD|PAGE|HIDING)"\} 1$' <<<"$XOUT")" = 4 ] && grep -q 'finding="LONG"} 0$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 9. expire the four silences, resolve the synthetic alert, back to clean"
for d in "$D1" "$D2" "$D3" "$D4"; do echo "expire ${d:0:8}: HTTP $(expire "$d")"; done; DRILL_IDS=""
echo "resolve the synthetic alert: HTTP $(syn_alert "$(date -u +%FT%TZ)")"; SYN=0
sleep 5
x "active_silences; curl -s '$AM/api/v2/alerts?silenced=true&active=false&inhibited=false' | jq length"
check "0 active silences, 0 silenced alerts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
x "pft-silencewatch check --max-duration 10m"
check "check after cleanup: exit 0" "$([ "$XRC" = 0 ] && grep -q '^RESULT: 0 active silence(s), 0 with findings -> exit 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-silencewatch.service; systemctl show -p ExecMainStatus --value pft-silencewatch.service; grep -E '^pft_silencewatch_(up|active_silences|findings|hidden_alerts)\{' $TF/pft_silencewatch.prom"
check "live unit after cleanup: exit 0, all findings 0, hidden 0" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 6 ] && grep -q 'hidden_alerts{host="validator"} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 75; curl -s $PROM/api/v1/query --data-urlencode 'query=max by (finding) (pft_silencewatch_findings)' | jq -r '.data.result[] | \"\(.metric.finding) \(.value[1])\"' | sort"
check "Prometheus sees all findings back at 0" "$([ "$(grep -c ' 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/query --data-urlencode 'query=count_over_time(ALERTS{alertname=~\"PFTSilence.*\",alertstate=\"firing\"}[1h])' | jq '.data.result | length'"
check "PFTSilenceDangerous/PFTSilencewatchStale never fired (drill shorter than for: 10m)" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"

echo; echo "== 10. restore + VERIFIED: integrity, nodes, aptrust, skew, rulecheck, timer, zero operator ntfy"
restore
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow at the end: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail (new files are in its allowlist copy)" "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(WARN|FAIL) ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, silencewatch CURRENT, nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *validator +silencewatch +CURRENT' <<<"$XOUT")" = 1 ] && grep -qE '^ *SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |silencewatch'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "systemctl is-active pft-silencewatch.timer; systemctl is-failed pft-silencewatch.service; TZ=UTC systemctl show -p TimersCalendar pft-silencewatch.timer; systemd-analyze verify /etc/systemd/system/pft-silencewatch.service /etc/systemd/system/pft-silencewatch.timer 2>&1 | grep pft-silencewatch"
check "timer active (every 5 min), service not failed, installed units verify clean" "$(grep -qx active <<<"$XOUT" && ! grep -qx failed <<<"$XOUT" && grep -qF 'OnCalendar=*-*-* *:00/5:40 ;' <<<"$XOUT" && [ "$(grep -c 'pft-silencewatch\.' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-jobwatch.service; grep -E '^pft_jobwatch_job_(failed|missed|disabled)\{.*silencewatch' $TF/pft_jobwatch_validator.prom"
check "jobwatch sees pft-silencewatch.timer: not failed, missed or disabled" "$([ "$(grep -cE 'silencewatch.* 0$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 150); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Silence|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity\"))] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; echo \$n"
check "no silencewatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow/integrity alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing at the end" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "started"
check "postfiatd not restarted on either host (container StartedAt unchanged)" "$([ "$XOUT" = "$STARTED0" ] && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r '.title'"
check "pft-maint pushed nothing (start + end notes spooled for the daily digest; throwaway topic 0 messages)" "$([ -z "$(tr -d '[:space:]' <<<"$XOUT")" ] && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MSTART" && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MEND" && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "drill done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
