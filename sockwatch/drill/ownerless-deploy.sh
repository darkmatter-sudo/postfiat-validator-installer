#!/usr/bin/env bash
# Recorded two-host deploy for the ownerless-outbound re-sample (task_c0b0): pft-sockwatch at HEAD installed with
# install.sh on the sentry and the validator, pft-integrity re-accepted for the changed binary/units only, then one
# clean scan per host with the new metric present. Run from the live checkout at pushed main:
#   bash sockwatch/drill/ownerless-deploy.sh 2>&1 | tee LOG
#   PREFLIGHT_ONLY=1 bash sockwatch/drill/ownerless-deploy.sh   (step 0 only; changes nothing)
#   0. preflight (read-only): pft-integrity PASS, nodes full, the installed binary is the base (or, on a rerun, HEAD),
#      no OUTBOUND_RESAMPLE_SECS line in either env file (default 2 applies), node BEFORE snapshot.
#   1. Alertmanager silence (sockwatch, fleet, integrity, rulecheck; never the pipeline watchdog) + pft-maint window
#      whose target is a throwaway topic, so the install's integrity drift never reaches the operator.
#   2. deploy with install.sh: sentry (git archive of HEAD), validator (live checkout); integrity WARN items = the
#      binary + its 2 unit files (rewritten, same bytes: mtime only), accept + verify PASS on both hosts; baselines
#      and env files byte-identical; fleet skew CURRENT.
#   3. one clean scan per host: CLI `check --redact` exit 0, a run of the sandboxed unit (Result=success, exit 0),
#      textfile with pft_sockwatch_transient_outbound_dropped and findings 0, the sentry file pulled to the
#      validator, Prometheus has the metric for both hosts, no PFTSockwatchDrift.
#   4. end: window closed, integrity PASS, AFTER = BEFORE (no node restart), both full, nothing left, operator topics
#      received nothing.
# Ports other than 22/2559 print as <port> (--redact); addresses as <redacted-ip>. No node restart, no firewall or
# SSH change.
# shellcheck disable=SC2016 # remote command lines are single-quoted on purpose (they expand on the target)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
BASE_SHA=0eaa3a70475d5713b4c73d28235e2cdbc0e6a1a6     # card base: the installed (pre-fix) pft-sockwatch
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_c0b04353
TT="pft-drill-swown-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g; s#(<redacted-ip>):(22|2559)\b#\1:@@\2#g; s#(<redacted-ip>|localhost):[0-9]{2,5}\b#\1:<port>#g; s#:@@#:#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-swown
SWAPPED=0; MAINT=0; HAD=0; MSTART=""; MEND=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SWB=/var/lib/pft-sockwatch/baseline.json; SWE=/etc/pft-sockwatch.env
restore() { # end the window, put the real pft-maint target back, remove the install copy on the sentry
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; MEND="$(sudo -n pft-maint end 2>&1)"; printf '%s\n' "$MEND" | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/pft-sockwatch-$SHORT" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() {
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
node_snap() { # node container id/StartedAt/RestartCount/status on both hosts
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
}
tfv() { grep -E '^pft_sockwatch_(up|findings|isolated_ns_skipped)\{' "$TF/pft_sockwatch_validator.prom"; }
promq() { # QUERY VALUE: wait (<= 150 s) until Prometheus returns VALUE ("none" = no series) for QUERY
  local v="" i
  for i in $(seq 0 10 150); do
    v="$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[0].value[1] // "none"')"
    [ "$v" = "$2" ] && break
    sleep 10
  done
  echo "prometheus $1 = $v (after ${i}s)"
}
drift_alerts() { # PFTSockwatchDrift alerts of either host: "host class state" lines (none: no line)
  curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname == "PFTSockwatchDrift") | "\(.labels.host) \(.labels.class) \(.state)"'
}
unit_run() { # one check through the sandboxed unit (writes the textfile, as the timer does)
  sudo -n systemctl start pft-sockwatch.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service
}
tfv() { # HOST-LABEL: the textfile samples graded below (validator local, sentry via R)
  local g='^pft_sockwatch_(up|findings|transient_outbound_dropped)\{'
  if [ "$1" = validator ]; then grep -E "$g" "$TF/pft_sockwatch_validator.prom"; else R "grep -E '$g' $TF/pft_sockwatch_sentry.prom"; fi
}
INTEG_OK='\] (bin:pft-sockwatch +changed|unit:pft-sockwatch\.(service|timer) +changed  mtime$)'
integ_grade() { # integrity WARN/FAIL lines: only the binary (any change) and the 2 units (mtime only, same bytes)
  local n bad
  n="$(grep -cE '\[(WARN|FAIL)\]' <<<"$1")"; bad="$(grep -E '\[(WARN|FAIL)\]' <<<"$1" | grep -cvE "$INTEG_OK")"
  [ "$n" -ge 1 ] && [ "$bad" = 0 ] && echo 0 || echo 1
}

echo "sockwatch ownerless-outbound deploy - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/ownerless-deploy.sh"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before the change" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "git show $BASE_SHA:sockwatch/pft-sockwatch.sh | sha256sum | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-sockwatch | cut -c1-64; R 'sha256sum /usr/local/bin/pft-sockwatch' | cut -c1-64; sha256sum < sockwatch/pft-sockwatch.sh | cut -c1-64"
if [ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 1p <<<"$XOUT")" ]; then INST=pre-fix
elif [ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 4p <<<"$XOUT")" ]; then INST=HEAD
else INST=other; fi
echo "installed pft-sockwatch: $INST (pre-fix = base ${BASE_SHA:0:7}; HEAD = an earlier run of this recorder already deployed it)"
check "installed binary identical on both hosts and either the base (pre-fix) or HEAD bytes; HEAD differs from base" "$([ "$(sed -n 2p <<<"$XOUT")" = "$(sed -n 3p <<<"$XOUT")" ] && [ "$INST" != other ] && [ "$(sed -n 1p <<<"$XOUT")" != "$(sed -n 4p <<<"$XOUT")" ] && echo 0 || echo 1)"
x "sudo -n grep -c '^OUTBOUND_RESAMPLE_SECS=' $SWE; R \"sudo -n grep -c '^OUTBOUND_RESAMPLE_SECS=' $SWE\"; systemctl is-active pft-sockwatch.timer; R 'systemctl is-active pft-sockwatch.timer'"
check "no OUTBOUND_RESAMPLE_SECS line in either env file (default 2 applies), timers active" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 active active " ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found, the throwaway topic is none of them" "$([ -s "$OPS" ] && ! grep -qxF "$TT" "$OPS" && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.state == \"firing\" and .labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.page // \"\") == \"yes\")] | length'"
check "no paging alert firing (besides the pipeline watchdog)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot: both nodes running" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n sha256sum $SWB $SWE | cut -c1-64; R \"sudo -n sha256sum $SWB $SWE | cut -c1-64\""
B0="$(sed -n 1p <<<"$XOUT")"; E0="$(sed -n 2p <<<"$XOUT")"; SB0="$(sed -n 3p <<<"$XOUT")"; SE0="$(sed -n 4p <<<"$XOUT")"
check "baseline + env sha256 recorded on both hosts" "$([ "$(grep -cE '^[0-9a-f]{64}$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. silence (Prometheus still evaluates: pending/firing is graded below) + pft-maint window, throwaway target"
ends="$(date -u -d '+45 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK sockwatch ownerless re-sample deploy $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTSockwatch.*|PFTFleet.*|PFTIntegrity.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "sockwatch-ownerless-deploy", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed for pft-maint" "$XRC"
x "sudo -n pft-maint start --ttl 40m --reason '$TASK sockwatch ownerless re-sample deploy'"
[ "$XRC" = 0 ] && MAINT=1
MSTART="$XOUT"
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 2. deploy with install.sh: sentry, then validator; integrity accept; baselines kept"
x "git archive $SHA sockwatch | R 'rm -rf ~/pft-sockwatch-$SHORT && mkdir -m 700 ~/pft-sockwatch-$SHORT && tar -x -C ~/pft-sockwatch-$SHORT' && R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --host sentry'"
check "sentry install.sh exit 0, baseline kept, first check up 1" "$([ "$XRC" = 0 ] && grep -q 'baseline kept' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="sentry"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n pft-integrity verify' | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140"
check "sentry integrity: changed items = the pft-sockwatch binary + its 2 units rewritten by install.sh (mtime only)" "$(integ_grade "$XOUT")"
x "R \"sudo -n pft-integrity accept --reason '$TASK: pft-sockwatch $SHORT (ownerless re-sample) installed with install.sh'\" | tail -2; R 'sudo -n pft-integrity verify | tail -1'"
check "sentry pft-integrity accept + verify PASS" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash sockwatch/install.sh --host validator"
check "validator install.sh exit 0, baseline kept, first check up 1" "$([ "$XRC" = 0 ] && grep -q 'baseline kept' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="validator"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140"
check "validator integrity: changed items = the pft-sockwatch binary + its 2 units rewritten by install.sh (mtime only)" "$(integ_grade "$XOUT")"
x "sudo -n pft-integrity accept --reason '$TASK: pft-sockwatch $SHORT (ownerless re-sample) installed with install.sh' | tail -2; sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity accept on the validator; verify PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sha256sum < sockwatch/pft-sockwatch.sh | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-sockwatch | cut -c1-64; R 'sha256sum /usr/local/bin/pft-sockwatch' | cut -c1-64"
check "installed binary = repo bytes at $SHORT on both hosts" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
x "sudo -n sha256sum $SWB $SWE | cut -c1-64; R \"sudo -n sha256sum $SWB $SWE | cut -c1-64\""
check "baselines and env files byte-identical to step 0 on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "$B0 $E0 $SB0 $SE0 " ] && echo 0 || echo 1)"
x "R 'sudo -n pft-sockwatch check --redact; echo rc=\$?'"
check "sentry check with the new binary: exit 0" "$(grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-fleet skew 2>&1 | grep -E 'sockwatch'; sudo -n pft-fleet skew >/dev/null 2>&1; echo rc=\$?"
check "pft-fleet skew: sockwatch CURRENT on both hosts, exit 0" "$([ "$(grep -cE '^ *(validator|sentry) +sockwatch +CURRENT' <<<"$XOUT")" = 2 ] && grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 3. one clean scan per host with the new binary"
x "sudo -n pft-sockwatch check --redact; echo rc=\$?"
check "validator CLI check: RESULT: OK, exit 0, no WARN line" "$(grep -q '^RESULT: OK findings=0' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && ! grep -q '^WARN' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n pft-sockwatch check --redact; echo rc=\$?'"
check "sentry CLI check: RESULT: OK, exit 0, no WARN line" "$(grep -q '^RESULT: OK findings=0' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && ! grep -q '^WARN' <<<"$XOUT" && echo 0 || echo 1)"
x "unit_run; tfv validator"
check "validator unit run: Result=success, exit 0; textfile up 1, findings 0 x4, transient_outbound_dropped present" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ExecMainStatus=0' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="validator"} 1$' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && grep -qE '^pft_sockwatch_transient_outbound_dropped\{host="validator"\} [0-9]+$' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-sockwatch.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service'; tfv sentry"
check "sentry unit run: Result=success, exit 0; textfile up 1, findings 0 x4, transient_outbound_dropped present" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ExecMainStatus=0' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="sentry"} 1$' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && grep -qE '^pft_sockwatch_transient_outbound_dropped\{host="sentry"\} [0-9]+$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-sockwatch-pull.service; TZ=UTC systemctl show -p Result pft-sockwatch-pull.service; grep -E '^pft_sockwatch_transient_outbound_dropped' $TF/pft_sockwatch_sentry.prom"
check "validator pull of the sentry textfile: success, metric present in the pulled copy" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qE '^pft_sockwatch_transient_outbound_dropped\{host="sentry"\} [0-9]+$' <<<"$XOUT" && echo 0 || echo 1)"
x "promq 'count(pft_sockwatch_transient_outbound_dropped)' 2; promq 'sum(pft_sockwatch_findings)' 0"
check "Prometheus: pft_sockwatch_transient_outbound_dropped for both hosts, findings 0" "$(grep -q 'dropped) = 2 (after' <<<"$XOUT" && grep -q 'findings) = 0 (after' <<<"$XOUT" && echo 0 || echo 1)"
x "drift_alerts | wc -l"
check "no PFTSockwatchDrift pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo; echo "== 4. end the window, integrity, AFTER = BEFORE, nothing left, operator topics"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
check "pft-maint start and end: spooled for the digest, nothing pushed" "$(grep -q 'spooled for the next daily digest, nothing sent' <<<"$MSTART" && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MEND" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount identical to BEFORE on both hosts (no restart)" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the run" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "R 'ls -d ~/pft-sockwatch-* 2>/dev/null | wc -l'"
check "no install copy left on the sentry" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Sockwatch|Fleet|Integrity|RuleDead|TextfileStale|Rulecheck\"))] | length'"
check "no sockwatch/fleet/integrity/rulecheck alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "ownerless-deploy done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
