#!/usr/bin/env bash
# Recorded drill for ISOLATED_NS (task_4a78): the lo-only container false alert reproduced with the installed
# (pre-fix) binary, the fix deployed with install.sh on both hosts, then the drill on the validator. Run from the
# live checkout at pushed main:
#   bash sockwatch/drill/isolated-ns-drill.sh 2>&1 | tee LOG
#   PREFLIGHT_ONLY=1 bash sockwatch/drill/isolated-ns-drill.sh   (step 0 only; changes nothing)
#   0. preflight (read-only): pft-integrity PASS, nodes full, sockwatch installed on both hosts (the base or, on a
#      rerun, HEAD bytes), the drill image is local, throwaway topic is no operator topic, node BEFORE snapshot.
#   1. Alertmanager silence (sockwatch, fleet, integrity, rulecheck; never the pipeline watchdog) + pft-maint window
#      whose target is a throwaway topic. The silence does not stop Prometheus from evaluating: pending is graded.
#   2. reproduce with the pre-fix code (a root-owned copy of pft-sockwatch.sh at the base commit): a `--network none`
#      container and a bridge container, each listening on 127.0.0.1:<drill-port> inside -> both reported
#      NEW_LISTENER (the false alert and the control). Both removed.
#   3. deploy with install.sh: sentry (git archive of HEAD), validator (live checkout); integrity items = the binary
#      + its 2 unit files (rewritten, same bytes), pft-integrity accept + verify PASS on both hosts; baselines kept
#      byte-identical; fleet skew.
#   4. drill on the validator, checks through the sandboxed unit (textfile -> Prometheus) and the CLI
#      (--redact --notify, throwaway topic via a drill copy of the env file):
#      a. clean: findings 0, no PFTSockwatchDrift for the validator;
#      b. isolated container: exit 0, one INFO line, pft_sockwatch_isolated_ns_skipped 1, findings 0, no alert
#         over >= 6 rule evaluations;
#      c. bridge control beside it: NEW_LISTENER, exit 1, [DRILL] push, PFTSockwatchDrift pending;
#      d. cleanup: both removed, exit 0, baseline and env byte-identical to step 0, metrics 0, alert gone.
#   5. throwaway topic read-back; 6. end: integrity PASS, AFTER = BEFORE (no node restart), nothing left, operator
#      topics received nothing.
# Ports other than 22/2559 print as <port> (--redact) or <drill-port>; addresses as <redacted-ip>. No node restart,
# no firewall or SSH change; the drill containers have no published port.
# shellcheck disable=SC2016 # remote command lines are single-quoted on purpose (they expand on the target)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
BASE_SHA=fececb3cb59ee1bec006febd8d53c508843af5ba     # card base: the installed (pre-fix) pft-sockwatch
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_4a784ced
TT="pft-drill-swiso-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
IMG=python:3.12-alpine
CI=sw-iso-drill; CC=sw-ctl-drill
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
DP=$((40000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 9000))   # inside the containers' own namespaces
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b$DP\b#<drill-port>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g; s#(<redacted-ip>):(22|2559)\b#\1:@@\2#g; s#(<redacted-ip>|localhost):[0-9]{2,5}\b#\1:<port>#g; s#:@@#:#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-swiso
SWAPPED=0; MAINT=0; HAD=0; MSTART=""; MEND=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SWB=/var/lib/pft-sockwatch/baseline.json; SWE=/etc/pft-sockwatch.env; DC=/run/pft-sockwatch-drill.env
BC=/run/pft-sockwatch-base.sh   # root-owned copy of pft-sockwatch.sh at BASE_SHA: the pre-fix code, also on a rerun
restore() { # end the window, put the real pft-maint target back, remove the drill containers and the drill env copy
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; MEND="$(sudo -n pft-maint end 2>&1)"; printf '%s\n' "$MEND" | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  sudo -n docker rm -f "$CI" "$CC" >/dev/null 2>&1 || true
  sudo -n rm -f "$DC" "$BC"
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
drift_alerts() { # the validator's PFTSockwatchDrift alerts: "class state" lines (none: no line)
  curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname == "PFTSockwatchDrift" and .labels.host == "validator") | "\(.labels.class) \(.state)"'
}
alert_wait() { # STATE: wait (<= 180 s) until the validator has a PFTSockwatchDrift alert in STATE, or none for "none"
  local s="" i
  for i in $(seq 0 10 180); do
    s="$(drift_alerts)"
    if [ "$1" = none ]; then [ -z "$s" ] && break; else grep -q " $1\$" <<<"$s" && break; fi
    sleep 10
  done
  echo "PFTSockwatchDrift host=validator after ${i}s: ${s:-none}"
}
unit_run() { # one check through the sandboxed unit (writes the textfile, as the timer does)
  sudo -n systemctl start pft-sockwatch.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service
}
CK="sudo -n env SW_CONF=$DC pft-sockwatch check --redact --notify; echo rc=\$?"
CKB="sudo -n env SW_CONF=$DC bash $BC check --redact --notify; echo rc=\$?"
INTEG_OK='\] (bin:pft-sockwatch +changed|unit:pft-sockwatch\.(service|timer) +changed  mtime$)'
integ_grade() { # integrity WARN/FAIL lines: only the binary (any change) and the 2 units (mtime only, same bytes)
  local n bad
  n="$(grep -cE '\[(WARN|FAIL)\]' <<<"$1")"; bad="$(grep -E '\[(WARN|FAIL)\]' <<<"$1" | grep -cvE "$INTEG_OK")"
  [ "$n" -ge 1 ] && [ "$bad" = 0 ] && echo 0 || echo 1
}
PY='import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(1800)'
ctr() { # NAME NETWORK: a container listening on 127.0.0.1:<drill-port> in its own namespace, no published port
  sudo -n docker run -d --rm --pull never --network "$2" --name "$1" --label "pft-drill=$TASK" "$IMG" python3 -c "$PY" "$DP" >/dev/null \
    && sleep 2 && sudo -n docker inspect -f '{{.Name}} running={{.State.Running}} network={{.HostConfig.NetworkMode}}' "$1" \
    && echo "interfaces: $(sudo -n docker exec "$1" awk -F: 'NR > 2 { gsub(/ /, "", $1); printf "%s ", $1 }' /proc/net/dev)"
}
ctr_count() { sudo -n docker ps -aq --filter "label=pft-drill=$TASK" | wc -l; }

echo "sockwatch ISOLATED_NS drill - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/tests/run-tests.sh sockwatch/tests/mutants.sh sockwatch/drill/isolated-ns-drill.sh"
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
x "sudo -n grep -c '^ISOLATED_NS=' $SWE; R \"sudo -n grep -c '^ISOLATED_NS=' $SWE\"; systemctl is-active pft-sockwatch.timer; R 'systemctl is-active pft-sockwatch.timer'"
check "no ISOLATED_NS line in either env file (default skip applies), timers active" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 active active " ] && echo 0 || echo 1)"
x "sudo -n docker image inspect -f '{{.Id}}' $IMG | cut -c1-19; ctr_count"
check "drill image present locally (no pull), no drill container yet" "$([ "$XRC" = 0 ] && [ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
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

echo; echo "== 1. silence (Prometheus still evaluates: pending is graded below) + pft-maint window, throwaway target"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK sockwatch ISOLATED_NS deploy + drill $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTSockwatch.*|PFTFleet.*|PFTIntegrity.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "sockwatch-isolated-ns-drill", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed for pft-maint" "$XRC"
x "sudo -n pft-maint start --ttl 70m --reason '$TASK sockwatch ISOLATED_NS deploy + drill'"
[ "$XRC" = 0 ] && MAINT=1
MSTART="$XOUT"
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
x "sudo -n bash -c 'cp $SWE $DC && chmod 600 $DC && printf \"NOTIFY_TOPIC=%s\nNOTIFY_PREFIX=[DRILL]\n\" $TT >> $DC && grep -c ^NOTIFY_ $DC && stat -c \"%a %U\" $DC'"
check "drill env copy $DC: throwaway topic + [DRILL] prefix, 600 root (the real env is not edited)" "$([ "$XRC" = 0 ] && [ "$(tr '\n' ' ' <<<"$XOUT")" = "2 600 root " ] && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 2. reproduce with the pre-fix code (pft-sockwatch.sh at base ${BASE_SHA:0:7}, root-owned copy $BC): isolated container + bridge control"
x "git show $BASE_SHA:sockwatch/pft-sockwatch.sh | sudo -n install -m 700 -o root -g root /dev/stdin $BC && sudo -n sha256sum $BC | cut -c1-64 && git show $BASE_SHA:sockwatch/pft-sockwatch.sh | sha256sum | cut -c1-64"
check "base copy installed, sha256 = pft-sockwatch.sh at ${BASE_SHA:0:7}" "$([ "$XRC" = 0 ] && [ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
x "ctr $CI none"
check "isolated container running, --network none, interfaces: lo only" "$([ "$XRC" = 0 ] && grep -q 'running=true network=none' <<<"$XOUT" && grep -qx 'interfaces: lo ' <<<"$(tail -1 <<<"$XOUT")" && echo 0 || echo 1)"
x "ctr $CC bridge"
check "control container running, bridge, interfaces: lo + eth0" "$([ "$XRC" = 0 ] && grep -q 'running=true network=bridge' <<<"$XOUT" && grep -qx 'interfaces: lo eth0 ' <<<"$(tail -1 <<<"$XOUT")" && echo 0 || echo 1)"
x "$CKB"
check "pre-fix: the isolated container IS reported (the false alert): NEW_LISTENER ns=$CI" "$(grep -qE "^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=$CI proto=tcp port=<port> proc=python3[.0-9]* scope=none->loopback\$" <<<"$XOUT" && echo 0 || echo 1)"
check "pre-fix: the control is reported too (NEW_LISTENER ns=$CC), 2 findings, exit 1, pushed, no INFO line" "$(grep -qE "^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=$CC proto=tcp port=<port> proc=python3[.0-9]* scope=none->loopback\$" <<<"$XOUT" && grep -q '^RESULT: DRIFT findings=2 (new 2 widened 0 gone 0 outbound 0)' <<<"$XOUT" && grep -qx 'rc=1' <<<"$XOUT" && grep -q 'notify: sent "\[DRILL\] sockwatch validator: 2 drift finding(s)"' <<<"$XOUT" && ! grep -q '^INFO' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n docker rm -f $CI $CC >/dev/null; ctr_count; $CKB"
check "both removed: pre-fix check exit 0 again" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 3. deploy with install.sh: sentry, then validator; integrity accept; baselines kept"
x "git archive $SHA sockwatch | R 'rm -rf ~/pft-sockwatch-$SHORT && mkdir -m 700 ~/pft-sockwatch-$SHORT && tar -x -C ~/pft-sockwatch-$SHORT' && R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --host sentry'"
check "sentry install.sh exit 0, baseline kept, first check up 1" "$([ "$XRC" = 0 ] && grep -q 'baseline kept' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="sentry"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n pft-integrity verify' | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140"
check "sentry integrity: changed items = the pft-sockwatch binary + its 2 units rewritten by install.sh (mtime only)" "$(integ_grade "$XOUT")"
x "R \"sudo -n pft-integrity accept --reason '$TASK: pft-sockwatch $SHORT (ISOLATED_NS) installed with install.sh'\" | tail -2; R 'sudo -n pft-integrity verify | tail -1'"
check "sentry pft-integrity accept + verify PASS" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash sockwatch/install.sh --host validator"
check "validator install.sh exit 0, baseline kept, first check up 1" "$([ "$XRC" = 0 ] && grep -q 'baseline kept' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="validator"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140"
check "validator integrity: changed items = the pft-sockwatch binary + its 2 units rewritten by install.sh (mtime only)" "$(integ_grade "$XOUT")"
x "sudo -n pft-integrity accept --reason '$TASK: pft-sockwatch $SHORT (ISOLATED_NS) installed with install.sh' | tail -2; sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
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
echo; echo "== 4. drill on the validator (new binary; throwaway topic)"
echo "-- a. clean"
x "unit_run; tfv"
check "unit run success, textfile findings 0, isolated_ns_skipped 0" "$(grep -qx 'Result=success' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && grep -q 'isolated_ns_skipped{host="validator"} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "promq 'sum(pft_sockwatch_findings{host=\"validator\"})' 0; alert_wait none"
check "Prometheus findings 0 and no PFTSockwatchDrift for the validator" "$(grep -q '= 0 (after' <<<"$XOUT" && grep -q 'after [0-9]*s: none$' <<<"$XOUT" && echo 0 || echo 1)"

echo "-- b. isolated container (--network none, listener on 127.0.0.1:<drill-port> inside)"
x "ctr $CI none"
check "isolated container running, interfaces: lo only" "$([ "$XRC" = 0 ] && grep -qx 'interfaces: lo ' <<<"$(tail -1 <<<"$XOUT")" && echo 0 || echo 1)"
x "$CK"
check "check exit 0, RESULT: OK, one INFO line for $CI with 1 listener, nothing pushed" "$(grep -qx 'rc=0' <<<"$XOUT" && grep -q '^RESULT: OK findings=0' <<<"$XOUT" && [ "$(grep -c '^INFO isolated-ns' <<<"$XOUT")" = 1 ] && grep -q "^INFO isolated-ns skipped ns=$CI listeners=1 " <<<"$XOUT" && ! grep -q 'notify: sent' <<<"$XOUT" && echo 0 || echo 1)"
x "unit_run; tfv"
check "unit run success; textfile isolated_ns_skipped 1, findings all 0" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ExecMainStatus=0' <<<"$XOUT" && grep -q 'isolated_ns_skipped{host="validator"} 1$' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "promq 'pft_sockwatch_isolated_ns_skipped{host=\"validator\"}' 1; promq 'sum(pft_sockwatch_findings{host=\"validator\"})' 0"
check "Prometheus: isolated_ns_skipped 1, findings 0" "$(grep -q 'skipped{host="validator"} = 1 (after' <<<"$XOUT" && grep -q 'findings{host="validator"}) = 0 (after' <<<"$XOUT" && echo 0 || echo 1)"
x "for i in 1 2 3 4 5 6 7 8 9; do sleep 10; drift_alerts; done | sort | uniq -c; echo samples=9"
check "no PFTSockwatchDrift for the validator over 90 s (6 evaluations at 15 s)" "$([ "$(grep -vc '^samples=' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo "-- c. bridge control beside it (same listener, namespace with eth0)"
x "ctr $CC bridge"
check "control container running, interfaces: lo + eth0" "$([ "$XRC" = 0 ] && grep -qx 'interfaces: lo eth0 ' <<<"$(tail -1 <<<"$XOUT")" && echo 0 || echo 1)"
x "$CK"
check "NEW_LISTENER ns=$CC none->loopback, exit 1, [DRILL] push; the isolated one still skipped (INFO)" "$(grep -qE "^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=$CC proto=tcp port=<port> proc=python3[.0-9]* scope=none->loopback\$" <<<"$XOUT" && grep -q '^RESULT: DRIFT findings=1 (new 1 widened 0 gone 0 outbound 0)' <<<"$XOUT" && grep -qx 'rc=1' <<<"$XOUT" && grep -q 'notify: sent "\[DRILL\] sockwatch validator: 1 drift finding(s)"' <<<"$XOUT" && grep -q "^INFO isolated-ns skipped ns=$CI listeners=1 " <<<"$XOUT" && ! grep -q "ns=$CI proto" <<<"$XOUT" && echo 0 || echo 1)"
x "unit_run; tfv"
check "unit run (exit 1 = findings, Result=success); textfile NEW_LISTENER 1, skipped 1" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ExecMainStatus=1' <<<"$XOUT" && grep -q 'class="NEW_LISTENER"} 1$' <<<"$XOUT" && grep -q 'isolated_ns_skipped{host="validator"} 1$' <<<"$XOUT" && echo 0 || echo 1)"
x "promq 'pft_sockwatch_findings{host=\"validator\",class=\"NEW_LISTENER\"}' 1; alert_wait pending"
check "Prometheus NEW_LISTENER 1; PFTSockwatchDrift host=validator class=NEW_LISTENER pending" "$(grep -q '= 1 (after' <<<"$XOUT" && grep -qE 'after [0-9]+s: NEW_LISTENER pending$' <<<"$XOUT" && echo 0 || echo 1)"

echo "-- d. cleanup"
x "sudo -n docker rm -f $CI $CC >/dev/null; ctr_count; $CK"
check "both containers removed; check exit 0, RESULT: OK, no INFO line, nothing pushed" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && grep -qx 'rc=0' <<<"$XOUT" && grep -q '^RESULT: OK findings=0' <<<"$XOUT" && ! grep -q '^INFO' <<<"$XOUT" && ! grep -q 'notify: sent' <<<"$XOUT" && echo 0 || echo 1)"
x "unit_run; tfv"
check "unit run exit 0; textfile findings all 0, isolated_ns_skipped 0" "$(grep -qx 'ExecMainStatus=0' <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && grep -q 'isolated_ns_skipped{host="validator"} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n sha256sum $SWB $SWE | cut -c1-64; sudo -n stat -c '%a %U' $SWB"
check "baseline and env byte-identical to step 0 (sha256), baseline 600 root" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "$B0 $E0 600 root " ] && echo 0 || echo 1)"
x "promq 'sum(pft_sockwatch_findings{host=\"validator\"})' 0; promq 'pft_sockwatch_isolated_ns_skipped{host=\"validator\"}' 0; alert_wait none"
check "Prometheus findings 0, skipped 0, PFTSockwatchDrift gone (never fired)" "$([ "$(grep -c '= 0 (after' <<<"$XOUT")" = 2 ] && grep -q 'after [0-9]*s: none$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 5. throwaway topic read-back"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r 'select(.event == \"message\") | .title'"
check "2 [DRILL] pushes: pre-fix (2 findings), control (1 finding); none for the isolated container after the fix" "$([ "$(grep -c '^\[DRILL\] sockwatch validator: ' <<<"$XOUT")" = 2 ] && grep -qx '\[DRILL\] sockwatch validator: 2 drift finding(s)' <<<"$XOUT" && grep -qx '\[DRILL\] sockwatch validator: 1 drift finding(s)' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r 'select(.event == \"message\") | .message'"
check "push bodies: 3 finding lines, drill port redacted to <port>" "$([ "$(grep -cE '^sw-[0-9a-f]{12} NEW_LISTENER ns=sw-(iso|ctl)-drill proto=tcp port=<port> ' <<<"$XOUT")" = 3 ] && ! grep -qw "$DP" <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 6. end the window, integrity, AFTER = BEFORE, nothing left, operator topics"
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
x "ctr_count; sudo -n test -e $DC && echo drill-env-left || echo 0; R 'ls -d ~/pft-sockwatch-* 2>/dev/null | wc -l'"
check "no drill container, drill env copy or install copy left" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Sockwatch|Fleet|Integrity|RuleDead|TextfileStale|Rulecheck\"))] | length'"
check "no sockwatch/fleet/integrity/rulecheck alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "isolated-ns-drill done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
