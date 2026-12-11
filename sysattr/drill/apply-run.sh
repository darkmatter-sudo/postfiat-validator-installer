#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016,SC2088  # remote commands are quoted on purpose: they (and ~) expand on the sentry
# Recorded apply of fix/pft-sentry-upstream.sh on the sentry (task_ac677e84cb289cec51250612db092a92), or its
# recorded rollback drill (MODE=rollback: rollback -> verify -> re-apply, reloads only).
# Built from ../../dockerdisk/drill/install-run.sh (PASS). The node, its container, Docker and the firewall are
# not touched; the only host change is the nginx stream file (+ its one-time backup).
#   0. preflight (read-only): clean pushed HEAD, integrity PASS both hosts, both nodes full, sentry peers, nginx
#      listening, not applied yet (apply) / applied (rollback), operator topics, no silence, nothing firing.
#   1. Alertmanager silence for the peer/state alerts an nginx restart can raise (both hosts; never the watchdog).
#   2. pft-maint window with its [MAINT] messages on a throwaway topic.
#   3. apply (nginx -t + reload) from a `git archive` of HEAD; check = OK.
#   4. apply: restart nginx inside the window so established peer connections move to the direct path, then
#      wait until the sentry is full with peers >= the preflight count and the validator's fixed link is back.
#      rollback: rollback (byte-identical, reload) -> check NOT_APPLIED -> re-apply -> check OK (no restart).
#   5. path proof: nginx->container connections vs nginx->127.0.0.1:2560 connections, docker-proxy CPU delta.
#   6. integrity accept on the sentry (the stream file + backup dir are intended changes), verify PASS both.
#   7. health: sentry full + peers, pft-fwaudit audit (sentry), pft-peerexpose audit --role sentry over the public
#      address (what the internet sees), postfiat-health (validator).
#   8. end the window, restore the pft-maint target, expire the silence once only the watchdog remains, read
#      back the throwaway topic and every operator topic (operator must be 0 messages).
#   bash sysattr/drill/apply-run.sh 2>&1 | tee LOG          (live checkout root, agent user)
#   MODE=rollback bash sysattr/drill/apply-run.sh 2>&1 | tee LOG
#   PREFLIGHT_ONLY=1 bash sysattr/drill/apply-run.sh
# KNOWN_PENDING: alert names already pending/firing before the run that the preflight accepts.
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
MODE="${MODE:-apply}"
case "$MODE" in apply|rollback) ;; *) echo "MODE must be apply or rollback"; exit 3 ;; esac
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_ac677
KNOWN_PENDING="${KNOWN_PENDING:-}"
TT="pft-drill-sa-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RI() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }   # with stdin (archive pipe)
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
SADDR="$(ssh -G relay 2>/dev/null | awk '$1 == "hostname" {print $2}')"
red() { sed -E "s#$HOME#~#g; s#/root/#~/#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-sysattr
SWAPPED=0; MAINT=0; HAD=0; SIL=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
D="~/pft-sysattr-$SHORT"
FIX="sudo -n bash $D/sysattr/fix/pft-sentry-upstream.sh"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf $D" || true
}
trap 'restore; rm -f "$OPS"' EXIT
node_sentry() { # live server_info of the sentry node (same docker exec shape as pft-statewatch / record-window.sh)
  R "sudo -n docker exec postfiatd-sentry curl -s --max-time 10 http://localhost:5005/ -X POST -H 'Content-Type: application/json' -d '{\"method\":\"server_info\",\"params\":[{}]}'" \
    | jq -r '.result.info | "sentry server_state=\(.server_state) peers=\(.peers)"'
}
node_validator() { curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r '.result.info | "validator server_state=\(.server_state) peers=\(.peers)"'; }
fixed_link() { # validator<->sentry link: established connections on the sentry's :2559 from the validator's address
  # (the ssh source address; never printed) + both pft_peerwatch_fixed_link_up series
  R 'ss -Htn state established "( sport = :2559 )" dst "${SSH_CLIENT%% *}" | wc -l'
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_peerwatch_fixed_link_up' \
    | jq -r '.data.result[] | "fixed_link_up \(.metric.container)->\(.metric.link) \(.value[1])"' | sort
}
link_ok() { [ "$(head -1 <<<"$1")" -ge 1 ] 2>/dev/null && [ "$(grep -c 'fixed_link_up .* 1$' <<<"$1")" = 2 ]; }
paths() { # established nginx upstream connections on the sentry: direct to the container vs via docker-proxy
  # nginx's own upstream sockets only (docker-proxy's legs to the container also use dport 2559)
  R 'echo "nginx_direct_to_container $(sudo -n ss -Htnp state established "( dport = :2559 )" | grep -c "\"nginx\"")"
     echo "nginx_via_docker_proxy $(sudo -n ss -Htnp state established "( dport = :2560 )" | grep -c "\"nginx\"")"
     echo "docker_proxy_to_container $(sudo -n ss -Htnp state established "( dport = :2559 )" | grep -c "\"docker-proxy\"")"
     p=$(pgrep -x docker-proxy | head -1); echo "docker_proxy_cpu_ticks $(awk "{print \$14+\$15}" /proc/$p/stat)"'
}
peers_n() { sed -n 's/.*sentry server_state=full peers=\([0-9]*\).*/\1/p' <<<"$1"; }

echo "sysattr sentry-upstream $MODE - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || [ "${PREFLIGHT_ONLY:-0}" = 1 ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || [ "${PREFLIGHT_ONLY:-0}" = 1 ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
[ -n "$SADDR" ] || { echo "cannot resolve the sentry address - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum sysattr/fix/pft-sentry-upstream.sh sysattr/drill/apply-run.sh sysattr/tests/test-sentry-upstream.sh sysattr/tests/failover-nginx.sh"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_validator; node_sentry"
P0="$(peers_n "$XOUT")"
check "both nodes full" "$([ "$(grep -c 'server_state=full' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)" "sentry peers before: ${P0:-?}"
x "fixed_link"
check "validator-sentry link up (sentry socket + both fixed_link_up = 1)" "$(link_ok "$XOUT" && echo 0 || echo 1)"
x "R 'ss -Hltn \"( sport = :2559 )\" | wc -l; sudo -n nginx -t 2>&1 | tail -1'"
check "nginx listens on 2559 and its config tests ok" "$([ "$(head -1 <<<"$XOUT")" -ge 1 ] && grep -q 'test is successful' <<<"$XOUT" && echo 0 || echo 1)"
x "git archive $SHA sysattr | RI 'rm -rf $D && mkdir -m 700 $D && tar -x -C $D' && R '$FIX check'"
if [ "$MODE" = apply ]; then
  check "fix not applied yet (check exit 4)" "$([ "$XRC" = 4 ] && echo 0 || echo 1)"
else
  check "fix applied and current (check exit 0)" "$XRC"
fi
x "R 'sudo -n sha256sum /etc/nginx/streams.d/postfiat-sentry.conf; sudo -n ls -la /var/lib/pft-sysattr/backup 2>&1'"
x "paths"
PATHS0="$XOUT"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the watchdog (+ KNOWN_PENDING) pending/firing" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. silence: peer/state alerts an nginx restart can raise (both hosts; not the watchdog)"
ends="$(date -u -d '+50 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK sentry nginx upstream $MODE $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTLowPeers|PFTNoPeers|PFTPeerFixedLinkDown|PFTPeerDisconnectRateHigh|PFTPeerQualityDegraded|PFTNodeBriefFullExit|PFTNodeNotFull|PFTNodeStateFlapping|PFTValwatch.*|PFTAlertFlapping|PFTIntegrity.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "sysattr-apply", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends" "$([ -n "$SIL" ] && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] messages to a throwaway topic"
if sudo -n test -e "$NE"; then HAD=1; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK sentry nginx upstream $MODE'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the host change (restore runs)"; exit 1; }

recover() { # wait (max 15 min) for: sentry full with peers >= P0, validator fixed link up
  local t=0 s l
  while :; do
    s="$(node_sentry)"; l="$(fixed_link)"
    if [ -n "$(peers_n "$s")" ] && [ "$(peers_n "$s")" -ge "$P0" ] && link_ok "$l"; then break; fi
    t=$((t + 15)); [ "$t" -le 900 ] || break; sleep 15
  done
  echo "after ${t}s: $s; link $(link_ok "$l" && echo up || echo DOWN): $(tr '\n' ' ' <<<"$l")"
}
if [ "$MODE" = apply ]; then
  echo; echo "== 3. apply"
  x "R '$FIX render | sed -n 1,12p'"
  x "R '$FIX apply' && R '$FIX check'"
  check "apply exit 0 and check OK" "$([ "$XRC" = 0 ] && grep -q '^APPLIED' <<<"$XOUT" && grep -q '^OK upstream=' <<<"$XOUT" && echo 0 || echo 1)"
  [ "$FAILS" = 0 ] || { echo "apply failed - stopping (restore runs; the file was restored by the tool)"; exit 1; }
  echo; echo "== 4. restart nginx inside the window (moves established peers to the direct path), wait for recovery"
  x "R 'sudo -n systemctl restart nginx && systemctl is-active nginx'"
  check "nginx restarted and active" "$XRC"
  x "recover"
  check "sentry full with peers >= $P0 and the validator's fixed link back" \
    "$([ -n "$(peers_n "$XOUT")" ] && [ "$(peers_n "$XOUT")" -ge "$P0" ] && grep -q 'link up:' <<<"$XOUT" && echo 0 || echo 1)"
else
  echo; echo "== 3-4. rollback drill: rollback -> NOT_APPLIED -> re-apply -> OK (reloads only)"
  x "R 'sudo -n sha256sum /etc/nginx/streams.d/postfiat-sentry.conf /var/lib/pft-sysattr/backup/postfiat-sentry.conf.orig'"
  x "R '$FIX rollback'; R '$FIX check'"
  check "rollback exit 0, file = backup byte-identical, check NOT_APPLIED" "$(grep -q '^ROLLED_BACK.*(= backup)' <<<"$XOUT" && grep -q '^NOT_APPLIED' <<<"$XOUT" && echo 0 || echo 1)"
  x "R 'sudo -n grep -n proxy_pass /etc/nginx/streams.d/postfiat-sentry.conf; sudo -n sha256sum /etc/nginx/streams.d/postfiat-sentry.conf'"
  check "the original docker-proxy target is back" "$(grep -q 'proxy_pass 127.0.0.1:2560;' <<<"$XOUT" && echo 0 || echo 1)"
  x "recover"
  check "after rollback: sentry full with peers >= $P0, fixed link up" \
    "$([ -n "$(peers_n "$XOUT")" ] && [ "$(peers_n "$XOUT")" -ge "$P0" ] && grep -q 'link up:' <<<"$XOUT" && echo 0 || echo 1)"
  x "R '$FIX apply' && R '$FIX check'"
  check "re-apply exit 0 and check OK" "$([ "$XRC" = 0 ] && grep -q '^APPLIED' <<<"$XOUT" && grep -q '^OK upstream=' <<<"$XOUT" && echo 0 || echo 1)"
fi

echo; echo "== 5. path proof (sentry): established nginx upstream connections, docker-proxy CPU over 60 s"
x "paths; sleep 60; paths"
D_DIRECT="$(sed -n 's/^nginx_direct_to_container //p' <<<"$XOUT" | tail -1)"
T1="$(sed -n 's/^docker_proxy_cpu_ticks //p' <<<"$XOUT" | head -1)"; T2="$(sed -n 's/^docker_proxy_cpu_ticks //p' <<<"$XOUT" | tail -1)"
echo "before the change: $(tr '\n' ' ' <<<"$PATHS0")"
echo "docker-proxy CPU over 60 s: $((T2 - T1)) ticks"
check "nginx -> container direct connections present" "$([ "${D_DIRECT:-0}" -ge 1 ] && echo 0 || echo 1)" "direct=${D_DIRECT:-0}"

echo; echo "== 6. integrity: accept the intended change on the sentry, verify both"
x "R 'sudo -n pft-integrity verify | grep -E \"WARN|FAIL|RESULT\" | head -8'"
x "R 'sudo -n pft-integrity accept --reason \"$TASK: sysattr sentry-upstream $MODE (nginx stream file + backup dir) $SHORT\" | tail -2'"
check "sentry integrity accept exit 0" "$XRC"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts after accept" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 7. health"
x "node_validator; node_sentry; fixed_link"
check "both nodes full, sentry peers >= $P0" "$([ "$(grep -c 'server_state=full' <<<"$XOUT")" = 2 ] && [ "$(peers_n "$XOUT")" -ge "$P0" ] && echo 0 || echo 1)"
x "R 'sudo -n pft-fwaudit audit --role sentry' 2>&1 | grep '^RESULT'"   # RESULT line only: the port table stays private (rule: no host details)
check "pft-fwaudit audit (sentry) PASS" "$([ "$XRC" = 0 ] && grep -q '^RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "bash peerexpose/pft-peerexpose.sh audit --role sentry --url https://$SADDR:2559 | tail -6"
check "pft-peerexpose audit --role sentry over the public address: no violation" "$XRC"
x "sudo -n postfiat-health | tail -1"
check "postfiat-health (validator) HEALTHY" "$(grep -q 'RESULT: HEALTHY' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. restore and read back"
restore
x "sleep 20; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.host // \"\") \(.state)\"' | sort | uniq -c"
if [ -n "$SIL" ]; then
  LEFT="$(awk '{print $2}' <<<"$XOUT" | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
  if [ "$LEFT" = 0 ]; then
    x "curl -s -X DELETE $AM/api/v2/silence/$SIL -o /dev/null -w '%{http_code}'"
    check "silence expired (only the watchdog / known alerts left)" "$([ "$XOUT" = 200 ] && echo 0 || echo 1)"
  else
    echo "silence $SIL left to run out at $ends (an alert of this run is still pending/firing)"
  fi
fi
sleep 30
x "curl -s --max-time 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r '.title // .message' | head -5"
echo "throwaway topic messages: $(grep -c . <<<"$XOUT")"
n=0; while read -r t; do c="$(curl -s --max-time 15 "https://ntfy.sh/$t/json?poll=1&since=$since" | grep -c '"event":"message"')"; n=$((n + c)); done < "$OPS"
check "operator ntfy topics: 0 messages since the run started" "$([ "$n" = 0 ] && echo 0 || echo 1)" "messages=$n"
echo; echo "RESULT mode=$MODE fails=$FAILS head=$SHA end=$(date -u +%FT%TZ)"
[ "$FAILS" = 0 ]
