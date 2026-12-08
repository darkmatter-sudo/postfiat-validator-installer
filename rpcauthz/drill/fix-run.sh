#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # jq programs and remote commands are single-quoted on purpose
# Recorded found -> fixed -> verified run for the pft-rpcauthz sentry finding (default_bridge reach), silent on the
# operator's phone. Built from coredump/drill/live-run.sh (throwaway [MAINT] target, silence, pft-maint window, drain,
# topic read-back). The VALIDATOR's postfiatd is not touched (StartedAt checked throughout).
#   0. preflight (read-only): clean pushed HEAD, run copies = HEAD bytes, offline tests, integrity PASS both, both
#      nodes full, no window/lock, no active silence, no alert beyond the preflight snapshot, sentry egress check
#      PASS, fix `plan` accepted, operator topics found
#   1. [MAINT] target -> throwaway topic, silence (every alert but the watchdog/digest-only), window on both hosts
#   2. sentry: fix-sentry-network.sh apply (re-create on pft-sentry-net) -> pft-egress apply (re-bind the egress
#      policy to the new network, dead-man inline) -> egress check PASS, reapply timer active
#   3. AFTER: rpcauthz/drill/check-run.sh on both hosts (must be: validator exit 0, sentry exit 0)
#   4. integrity: show + accept the sentry's intended changes; AppArmor/seccomp/fwaudit PASS both hosts
#   5. end window, restore target, drain (no alert beyond the preflight snapshot), expire silence, read back topics
#   PREFLIGHT_ONLY=1 runs step 0 only (read-only).
#   RUN=03 bash rpcauthz/drill/fix-run.sh 2>&1 | tee ~/work/runlogs/<task>-03-fix.log   (repo root)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
ME="$(id -un)"; HN="$(hostname)"
TASK=task_b4d74059857f59a2315f213a36c1b398
RUN="${RUN:?set RUN}"
DRAIN_MAX_S="${DRAIN_MAX_S:-1800}"; SIL_MIN="${SIL_MIN:-90}"; TTL_MIN="${TTL_MIN:-75}"; DEADMAN="${DEADMAN:-5}"
TT="pft-drill-rpcauthz-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
RD=".cache/rpcauthz-fix-$RUN"   # relative to the login home on the sentry
SC=postfiatd-sentry
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { # home/user/host names, throwaway topic; public IPv4 -> <redacted-ip> (loopback, 0.0.0.0, private ranges stay)
  sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" \
    | perl -pe 's/\b(\d{1,3}(?:\.\d{1,3}){3})\b/(do { my $ip = $1; $ip =~ m{^(?:127\.|0\.0\.0\.0$|10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)} ? $ip : "<redacted-ip>" })/ge'
}
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-rpcauthz
HAD=0; MADE=0; MSTART=0; SIL=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SNAP="$(mktemp -p "$HOME/.cache")"

info_v() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -c '.result.info // {}'; }
state_v() { info_v | jq -r '.server_state // "?"'; }
state_s() { R "sudo -n docker exec $SC curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r '.result.info.server_state // \"?\"'"; }
started_v() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; }
alerts() { # Prometheus alerts (pending included) except the watchdog and digest-only; query error fails closed
  local j; j="$(curl -s -m 15 "$PROM/api/v1/alerts")"
  jq -e '.data.alerts | type == "array"' >/dev/null 2>&1 <<<"$j" || { echo query-error; return; }
  jq -r '.data.alerts[] | select(.labels.alertname != "PFTAlertPipelineWatchdog" and (.labels.notify // "") != "digest")
    | "\(.labels.alertname) \(.labels.host // .labels.node // .labels.container // "-")"' <<<"$j" | sort -u
}
others() { alerts | grep -vxF -f "$SNAP"; }   # only alerts that were not already there at preflight
restore() {
  echo; echo "== restore (trap)"
  if [ "$MSTART" = 1 ] && sudo -n pft-maint active >/dev/null 2>&1; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; fi
  MSTART=0
  if [ "$MADE" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE"; sudo -n mv -f "$BK" "$NE"; else echo "\$ sudo -n rm -f \$NE   (pft-maint falls back to the real target again)"; sudo -n rm -f "$NE"; fi
    MADE=0
    echo "\$ sudo -n systemctl start pft-keyescrow.service"; sudo -n systemctl start pft-keyescrow.service; echo "  (exit $?)"
  fi
  R "sudo -n docker start $SC" >/dev/null 2>&1   # never leave the sentry stopped (no-op when running)
  R "sudo -n systemctl start pft-egress-reapply@$SC.timer" >/dev/null 2>&1
  [ -z "$SIL" ] || echo "silence ${SIL:0:8} left active until its end (expired only after a clean drain)"
  rm -f "$OPS" "$SNAP"
}
trap restore EXIT

echo "pft-rpcauthz fix run $RUN - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin; [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "R 'rm -rf ~/$RD && mkdir -p ~/$RD' && tar -cf - rpcauthz/fix-sentry-network.sh | ssh -o LogLevel=ERROR -o BatchMode=yes relay \"tar -C ~/$RD -xf -\"; sha256sum rpcauthz/fix-sentry-network.sh | cut -c1-64; R 'sha256sum ~/$RD/rpcauthz/fix-sentry-network.sh' | cut -c1-64"
check "sentry run copy of fix-sentry-network.sh = HEAD bytes" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && [ "$(wc -l <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "bash rpcauthz/tests/run-tests.sh 2>&1 | tail -2"
check "offline tests pass" "$XRC"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "state_v; state_s"
check "both nodes full or proposing" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
V0="$(started_v)"; U0="$(info_v | jq -r '.uptime // 0')"; T0="$(date -u +%s)"
echo "validator postfiatd StartedAt $V0, server_info uptime ${U0}s"
x "sudo -n pft-maint status | head -1; sudo -n pft-maint lock list; R 'sudo -n pft-maint status | head -1'"
check "no maintenance window on either host, no lock" "$([ "$(grep -c '^no maintenance window' <<<"$XOUT")" = 2 ] && grep -q '^no data-collection locks' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'"
check "no active silence" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
alerts > "$SNAP"
echo "preflight alert snapshot (pre-existing, not caused by this run; drain waits only for alerts beyond these):"
sed 's/^/  /' "$SNAP" | red
check "alert snapshot readable" "$(grep -q query-error "$SNAP" && echo 1 || echo 0)"
x "R 'sudo -n pft-egress check --container $SC | tail -1; systemctl is-active pft-egress-reapply@$SC.timer; sudo -n pft-fwaudit audit --role sentry | tail -1'"
check "sentry egress PASS + reapply timer active (before)" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && grep -qx active <<<"$XOUT" && echo 0 || echo 1)"
FWB="$(R 'sudo -n pft-fwaudit audit --role sentry | tail -1')"; echo "sentry fwaudit before: $FWB"
x "R 'sudo -n bash ~/$RD/rpcauthz/fix-sentry-network.sh plan'"
check "fix plan accepted (image + seccomp guards pass)" "$([ "$XRC" = 0 ] && grep -q 'plan only - nothing changed' <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null; sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
gate
if [ "${PREFLIGHT_ONLY:-0}" = 1 ]; then echo "PREFLIGHT_ONLY: stopping after step 0 ($FAILS check(s) failed -> fails=$FAILS)"; x "R 'rm -rf ~/$RD'"; exit 0; fi

echo; echo "== 1. throwaway [MAINT] target, silence, maintenance window on both hosts"
sudo -n test -e "$NE" && HAD=1; echo "real \$NE present before: $HAD"
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && MADE=1; check "pft-maint target is the throwaway topic" "$([ "$MADE" = 1 ] && echo 0 || echo 1)"
gate
ends="$(date -u -d "+${SIL_MIN} min" +%FT%TZ)"
SBODY="$(jq -nc --arg e "$ends" --arg s "$(date -u +%FT%TZ)" --arg c "$TASK rpcauthz fix run $RUN (sentry re-created on its own network; validator not restarted)" '{startsAt:$s, endsAt:$e, createdBy:"pft-agent", comment:$c, matchers:[
  {name:"alertname",value:".+",isRegex:true,isEqual:true},
  {name:"alertname",value:"PFTAlertPipelineWatchdog",isRegex:false,isEqual:false},
  {name:"notify",value:"digest",isRegex:false,isEqual:false}]}')"
SIL="$(curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
echo "silence (every alert but the watchdog and the digest-only ones, both hosts) until $ends id ${SIL:0:8}"
check "Alertmanager silence created" "$([ -n "$SIL" ] && echo 0 || echo 1)"
gate
x "sudo -n pft-maint start --ttl ${TTL_MIN}m --reason '$TASK rpcauthz fix run $RUN'"
[ "$XRC" = 0 ] && MSTART=1; check "maintenance window started" "$([ "$MSTART" = 1 ] && echo 0 || echo 1)"
gate
sleep 70   # the sentry copy travels with the next watchdog heartbeat
x "R 'sudo -n pft-maint active && echo active'"
check "window valid on the sentry" "$([ "$XOUT" = active ] && echo 0 || echo 1)"
gate

after() { # LABEL: both nodes full, validator postfiatd not restarted
  local l="$1" st u
  x "state_v; state_s"
  check "$l: both nodes full" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  st="$(started_v)"; u="$(info_v | jq -r '.uptime // 0')"
  echo "validator postfiatd StartedAt $st, uptime ${u}s (+$((u - U0))s since preflight, wall +$(( $(date -u +%s) - T0 ))s)"
  check "$l: validator postfiatd not restarted (StartedAt unchanged, uptime grew)" "$([ "$st" = "$V0" ] && [ "$u" -ge "$U0" ] && echo 0 || echo 1)"
}

echo; echo "== 2. sentry: fix (re-create on its own network) + egress re-bind"
x "R 'sudo -n systemctl stop pft-egress-reapply@$SC.timer; systemctl is-active pft-egress-reapply@$SC.timer'"
x "R 'sudo -n bash ~/$RD/rpcauthz/fix-sentry-network.sh apply --yes'"
check "sentry fix apply PASS (signature old == new, full)" "$([ "$XRC" = 0 ] && grep -q 'apply RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
gate
x "R 'sudo -n docker inspect -f \"{{.HostConfig.NetworkMode}} {{range \\\$k, \\\$v := .NetworkSettings.Networks}}{{\\\$k}} {{end}}{{json .HostConfig.PortBindings}}\" $SC'"
check "sentry NetworkMode + only network = pft-sentry-net" "$(grep -qE '^pft-sentry-net pft-sentry-net \{' <<<"$XOUT" && echo 0 || echo 1)"
after "sentry re-created"
gate
x "R 'sudo -n pft-egress plan --container $SC | tail -12'"
x "R 'sudo -n pft-egress apply --yes --container $SC --foreground --deadman $DEADMAN 2>&1 | tail -15'"
check "pft-egress re-applied on the new network (dead-man passed)" "$XRC"
x "R 'sudo -n pft-egress check --container $SC | tail -6; systemctl is-active pft-egress-reapply@$SC.timer; sudo -n iptables -S DOCKER-USER | grep -c pft-egress:$SC'"
check "sentry egress check PASS, reapply timer active, exactly one jump" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && grep -qx active <<<"$XOUT" && [ "$(tail -1 <<<"$XOUT")" = 1 ] && echo 0 || echo 1)"
after "egress re-applied"
gate

echo; echo "== 3. AFTER: pft-rpcauthz on both hosts"
x "RUN=$RUN-after LABEL=after NC=0 bash rpcauthz/drill/check-run.sh 2>&1 | grep -vE '^\\$ |^  \\(exit'"
check "AFTER: validator exit=0 and sentry exit=0 (zero findings on both)" "$(grep -q '^SUMMARY after: validator exit=0 sentry exit=0' <<<"$XOUT" && grep -q 'fails=0$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 4. intended changes into pft-integrity; audits"
x "sudo -n pft-integrity verify | grep -vE '^ *(OK|PASS)' | tail -12; R 'sudo -n pft-integrity verify | grep -vE \"^ *(OK|PASS)\" | tail -20'"
x "R 'sudo -n pft-integrity accept --reason \"$TASK: rpcauthz fix run $RUN (postfiatd-sentry re-created on its own bridge network pft-sentry-net, options unchanged; pft-egress re-applied for the new network; pre-fix container kept stopped)\" | tail -1'"
check "sentry integrity accept" "$XRC"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "integrity PASS both hosts after accept" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-apparmor audit | grep RESULT; sudo -n pft-seccomp audit | grep RESULT; R 'sudo -n pft-apparmor audit | grep RESULT; sudo -n pft-seccomp audit | grep RESULT'"
check "AppArmor + seccomp PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "R 'sudo -n pft-fwaudit audit --role sentry | tail -1'"
check "sentry fwaudit PASS or unchanged vs before ($FWB)" "$({ [ "$(tail -1 <<<"$XOUT")" = 'RESULT: PASS' ] || [ "$(tail -1 <<<"$XOUT")" = "$FWB" ]; } && echo 0 || echo 1)"

echo; echo "== 5. end window, restore, drain, read back"
x "sudo -n pft-maint end"; MSTART=0; check "window ended" "$XRC"
if [ "$HAD" = 1 ]; then x "sudo -n mv -f $BK $NE"; else x "sudo -n rm -f $NE"; fi; MADE=0
x "sudo -n systemctl start pft-keyescrow.service; sudo -n pft-keyescrow inventory | tail -1"
check "keyescrow drift 0 after the target restore" "$(grep -q 'escrow drift 0, new 0,' <<<"$XOUT" && echo 0 || echo 1)"
after "end"
t=0; while :; do o="$(others)"; [ -z "$o" ] && break; [ "$t" -ge "$DRAIN_MAX_S" ] && break; sleep 30; t=$((t + 30)); done
echo "drain after ${t}s (alerts beyond the preflight snapshot):"; printf '%s\n' "${o:-  (none)}" | red | sed 's/^/  /'
if [ -z "$o" ]; then
  sleep 90   # resolve_timeout + group_interval: let AM forget anything resolved inside the silence
  x "curl -s -m 10 -o /dev/null -w '%{http_code}' -X DELETE $AM/api/v2/silence/$SIL"
  check "silence expired after a clean drain" "$([ "$XOUT" = 200 ] && echo 0 || echo 1)"; SIL=""
else check "drained within ${DRAIN_MAX_S}s" 1; fi
sleep 30
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title'"
check "[MAINT] start/end reached the throwaway topic" "$([ "$(grep -c '^\[MAINT\]' <<<"$XOUT")" -ge 2 ] && echo 0 || echo 1)"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); m="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .title // ""')"
  n=0; [ -n "$m" ] && n="$(grep -vc '^\[pft-agent\] ' <<<"$m")"
  echo "  operator #$i topic: $n non-agent message(s)"; [ "$n" = 0 ] || { OPN=$((OPN + 1)); printf '%s\n' "$m" | red | sed 's/^/    /'; }
done < "$OPS"
check "operator topics got no alert/[MAINT] message during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s)"
x "R 'rm -rf ~/$RD'"
echo; echo "pft-rpcauthz fix run $RUN done $(date -u +%FT%TZ): $FAILS check(s) failed -> fails=$FAILS"
[ "$FAILS" = 0 ]
