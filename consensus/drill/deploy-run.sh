#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; jq/curl programs are single-quoted on purpose
# Recorded validator deploy of the consensus gauges and rules at the current HEAD (task_8e6c6b09869fba7b2299cd0d40ef22ed).
# Built from ../../limitwatch/drill/install-run.sh (PASS), cut down to one host: the sentry runs no exporter and no
# Prometheus. postfiatd is never restarted, reconfigured or entered (no `docker exec` into postfiatd): its container
# id, StartedAt, RestartCount, image and config-volume hash are compared BEFORE and AFTER.
#   0. preflight (read-only): clean pushed HEAD in the live checkout, integrity PASS, node full, the installed exporter
#      serves no consensus series yet, Prometheus has no pft-consensus group, the checkout's exporter run on a scratch
#      port serves both gauges equal to server_info, alerts and silences, BEFORE snapshot.
#   1. rollout silence on PFTConsensus.* only (3 digest rules: covers no page rule, not BROAD for pft-silencewatch).
#   2. pft-maint window, [MAINT] target moved to a throwaway topic.
#   3. pft-fleet sync of the exporter (and of the fleet/aptrust manifest copies, BEHIND since 2027-01-01T06:21Z).
#   4. restart pft-exporter (not postfiatd); both gauges served and equal to server_info.
#   5. Prometheus reload: 3 consensus rules loaded, health ok, inactive, notify=digest.
#   6. live queries of the new series.  7. routing read-back (amtool): all three -> digest, not page.
#   8. schedaudit + integrity.  9. fleet skew, rulecheck.  10. AFTER snapshot = BEFORE, node full.
#  11. restore, then read back the throwaway and every operator topic (must be 0 messages).
#   bash consensus/drill/deploy-run.sh 2>&1 | tee LOG        (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash consensus/drill/deploy-run.sh       (step 0 only; changes nothing; any checkout, may be unpushed)
#   (add ALLOW_DIRTY=1 to run the preflight on an uncommitted tree during development)
# KNOWN_PENDING: alert names already pending/firing before the run that the preflight accepts (each is printed).
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005; EXP=http://127.0.0.1:9877
ME="$(id -un)"; HN="$(hostname)"
TASK=task_8e6c
KNOWN_PENDING="${KNOWN_PENDING:-}"
TT="pft-drill-cs-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }   # pipefail is set
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-consensus
SWAPPED=0; MAINT=0; HAD=0; SCR=""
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
trap 'restore; rm -f "$OPS"; [ -z "$SCR" ] || rm -rf "$SCR"' EXIT
node_snap() { # postfiatd id/StartedAt/RestartCount/status/image + config-volume hash (host side, no exec)
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}} image={{.Image}}'
  local cv='{{range .Mounts}}{{if eq .Destination "/etc/postfiatd"}}{{.Source}}{{end}}{{end}}'
  echo "postfiatd: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65- | sed -E 's/image=sha256:([0-9a-f]{12})[0-9a-f]*/image=\1/')"
  echo "postfiatd config: $(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")"
}
rpc_vals() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -r '.result.info | "server_info state=\(.server_state) proposers=\(.last_close.proposers) quorum=\(.validation_quorum)"'; }
exp_vals() { curl -s -m 10 "$1/metrics" | grep -E '^pft_(last_close_proposers|validation_quorum|up) '; }
echo "consensus validator deploy - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || [ "${PREFLIGHT_ONLY:-0}:${ALLOW_DIRTY:-0}" = 1:1 ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum exporter/pft_exporter.py alerts/consensus.rules.yml alerts/consensus.tests.yml alerts/prometheus.yml consensus/drill/deploy-run.sh; sudo -n sha256sum /opt/pft-exporter/pft_exporter.py"
check "installed exporter differs from HEAD's (the deploy changes it)" "$([ "$(awk '{print $1}' <<<"$XOUT" | sed -n 1p)" != "$(awk '{print $1}' <<<"$XOUT" | sed -n 6p)" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS before the deploy" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "rpc_vals"
check "validator full, proposers and quorum reported" "$(grep -qE '^server_info state=full proposers=[0-9]+ quorum=[0-9]+$' <<<"$XOUT" && echo 0 || echo 1)"
x "exp_vals $EXP"
check "installed exporter up and serves no consensus series yet" "$(grep -qx 'pft_up 1' <<<"$XOUT" && ! grep -qE '^pft_(last_close_proposers|validation_quorum) ' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-consensus\")] | length'"
check "live Prometheus has no pft-consensus rule group yet" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "grep -c consensus.rules.yml alerts/prometheus.yml; grep -c '^exporter ' fleet/manifest.tsv; grep -c Consensus quiet-alerts/page-set.txt; grep -c 'notify: digest' alerts/consensus.rules.yml"
check "HEAD registers the rule file, 2 exporter manifest rows, no consensus alert in the page set, 3 digest labels" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 2 0 3 " ] && echo 0 || echo 1)"
SCR="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$SCR"
PORT=19877
echo "\$ PFT_EXPORTER_PORT=$PORT PFT_TEXTFILE_DIR=<scratch> python3 -I exporter/pft_exporter.py &   (checkout's exporter, scratch port, read-only server_info)"
PFT_EXPORTER_ADDR=127.0.0.1 PFT_EXPORTER_PORT=$PORT PFT_TEXTFILE_DIR="$SCR" python3 -I exporter/pft_exporter.py >"$SCR/exp.out" 2>&1 &
DPID=$!
for _ in $(seq 1 20); do curl -s -m 2 "http://127.0.0.1:$PORT/metrics" >/dev/null && break; sleep 0.5; done
x "rpc_vals; exp_vals http://127.0.0.1:$PORT; rpc_vals"
kill "$DPID" 2>/dev/null; wait "$DPID" 2>/dev/null
dry_ok() { # both gauges present and equal to server_info read just before or just after
  local p q
  p="$(sed -n 's/^pft_last_close_proposers //p' <<<"$XOUT")"; q="$(sed -n 's/^pft_validation_quorum //p' <<<"$XOUT")"
  [ -n "$p" ] && [ -n "$q" ] && grep -qE "^server_info state=full proposers=$p quorum=$q$" <<<"$XOUT"
}
check "checkout's exporter (scratch port) serves both gauges, equal to server_info" "$(dry_ok && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r .status; curl -s -m 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer (alert gates below fail closed)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot complete (postfiatd running, config hash)" "$(grep -q 'status=running' <<<"$XOUT" && grep -qE '^postfiatd config: [0-9a-f]{16}$' <<<"$XOUT" && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (the 3 digest-only consensus rules only: no page rule, fewer than silencewatch BROAD_RULES; never the watchdog)"
ends="$(date -u -d '+30 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK consensus deploy $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTConsensus.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "consensus-deploy", comment: $c}')"
SIL="$(curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r '\"\(.id[0:8]) \(.status.state) ends \(.endsAt)\"'"
check "Alertmanager silence created and active until $ends (read back; never the watchdog)" "$(grep -q ' active ends ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-silencewatch check | tail -3"
check "pft-silencewatch: the rollout silence has no finding (not PAGE, BROAD, LONG, WATCHDOG or HIDING)" "$(grep -qE '^RESULT: 1 active silence\(s\), 0 with findings' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] messages to a throwaway topic (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 30m --reason '$TASK consensus deploy'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"

echo; echo "== 3. pft-fleet: manifest copies (fleet, aptrust; BEHIND before the run), then the exporter"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK manifest copy to $SHORT'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy to $SHORT'"
check "aptrust sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon exporter --to $SHA --apply --reason '$TASK consensus gauges'"
check "exporter sync exit 0 (file written + integrity accepted by pft-fleet)" "$XRC"
x "sha256sum exporter/pft_exporter.py | cut -c1-64; sudo -n sha256sum /opt/pft-exporter/pft_exporter.py | cut -c1-64"
check "installed exporter = HEAD bytes" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== 4. restart pft-exporter (postfiatd untouched)"
x "sudo -n systemctl restart pft-exporter && for i in \$(seq 1 30); do curl -s -m 2 $EXP/metrics >/dev/null && break; sleep 1; done; systemctl is-active pft-exporter"
check "pft-exporter active again" "$(grep -qx active <<<"$XOUT" && echo 0 || echo 1)"
x "rpc_vals; exp_vals $EXP; rpc_vals"
check "live exporter serves both gauges, equal to server_info" "$(dry_ok && echo 0 || echo 1)"

echo; echo "== 5. load the rules (alerts/ is mounted at /etc/pft-alerts)"
x "sleep 30; curl -s $PROM/api/v1/query --data-urlencode 'query=count(pft_last_close_proposers) + count(pft_validation_quorum)' | jq -r '.data.result[0].value[1]'"
check "Prometheus scraped both new series before the reload" "$([ "$XOUT" = 2 ] && echo 0 || echo 1)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && for i in \$(seq 0 10 120); do sleep 10; s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-consensus\") | .rules[] | [.name, .health, .state, .labels.notify, .labels.severity] | @tsv'); [ \"\$(grep -c '	ok	' <<<\"\$s\")\" = 3 ] && break; done; curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess; echo \"\$s\""
check "config reload ok, 3 consensus rules health ok, inactive, notify=digest, severity=warning" "$(grep -qx true <<<"$XOUT" && [ "$(grep -cE '^PFTConsensus[A-Za-z]+	ok	inactive	digest	warning$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 6. live queries of the new series"
x "for q in pft_last_close_proposers pft_validation_quorum 'pft_last_close_proposers - on (job, instance) pft_validation_quorum'; do curl -s $PROM/api/v1/query --data-urlencode \"query=\$q\" | jq -r --arg q \"\$q\" '.data.result[] | \"\(\$q) job=\(.metric.job) \(.value[1])\"'; done"
check "Prometheus returns proposers, quorum and the margin for job=postfiat" "$([ "$(grep -cE ' job=postfiat [0-9]+$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 7. routing read-back in the live Alertmanager (all three digest, none page)"
x "sha256sum alerts/alertmanager.yml | cut -c1-64; sudo -n docker exec pft-alertmanager sha256sum /etc/pft-alerts/alertmanager.yml | cut -c1-64"
check "live Alertmanager config = repo alerts/alertmanager.yml" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
AMT='sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml'
x "for a in PFTConsensusProposersLow PFTConsensusConvergeSlow PFTConsensusMetricsAbsent; do $AMT alertname=\$a severity=warning notify=digest; done; $AMT alertname=PFTNodeNotFull severity=critical page=yes"
check "routing: the 3 consensus alerts -> digest; control page=yes -> page" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "digest digest digest page " ] && echo 0 || echo 1)"

echo; echo "== 8. schedaudit + integrity"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'"
check "schedaudit: 0 unexpected, 0 new/removed (no unit or timer changed)" "$(grep -q '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-schedaudit accept --reason '$TASK: consensus deploy $SHORT (no schedule change)' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "sudo -n pft-integrity verify | grep -E '^RESULT|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -20"
x "sudo -n pft-integrity accept --reason '$TASK: consensus gauges in pft_exporter.py $SHORT + manifest copies' | tail -2; sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS after accept" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 9. fleet skew, rulecheck"
x "sudo -n pft-fleet skew | grep -E '^ *validator +(exporter|fleet|aptrust) |^ *sentry +aptrust |SUMMARY'"
check "exporter, fleet, aptrust CURRENT; nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$(grep -cE '^ *(validator|sentry) +[a-z]+ +CURRENT *$' <<<"$XOUT")" = 4 ] && grep -qE 'SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0' <<<"$XOUT" && echo 0 || echo 1)"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |[Cc]onsensus'"
check "pft-rulecheck RESULT OK (no dead consensus rule)" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 10. AFTER snapshot = BEFORE: postfiatd not restarted, not reconfigured"
x "node_snap"
check "AFTER postfiatd id/StartedAt/RestartCount/image and config hash identical to BEFORE" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "rpc_vals"
check "validator full after the deploy" "$(grep -q '^server_info state=full ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 11. end window, restore the real target, read back the throwaway and every operator topic"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' /var/lib/pft-exporter/textfile/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s -m 15 \"https://ntfy.sh/$TT/json?poll=1&since=$since\" | jq -c 'select(.event == \"message\")' | wc -l"
check "the throwaway topic received no message" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"Consensus|Fleet|Aptrust|Integrity|RuleDead|TextfileStale|Rulecheck|ExporterDown\")) | \"\(.labels.alertname) \(.state)\"' | wc -l"
check "no consensus/fleet/aptrust/integrity/rulecheck/exporter alert pending or firing (silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l"
check "no transient run-u services/timers" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "deploy-run done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
