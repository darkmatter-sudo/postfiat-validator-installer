#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # os-release; jq programs and remote commands are single-quoted on purpose
# quiet-alerts step 4: two-host rollout in ONE pft-maint window, then a drill on a throwaway ntfy topic, without
# touching postfiatd. Built from ../../monupgrade/drill/live-run.sh (bridge to a throwaway topic and back, drain,
# read-back of every operator topic).
#   0. preflight (read-only): this copy clean at TO, TO pushed to origin/main and a fast-forward of the live checkout,
#      integrity PASS + server_state full on both hosts, no window/lock, nothing outside digest-only alerts active,
#      operator topics found.
#   1. [MAINT] notices -> throwaway topic TM; one Alertmanager silence for every PFT* alert except the watchdog and
#      the drill's own PFTQuietDrill*; pft-maint window on both hosts.
#   2. live checkout fast-forwarded to TO; pft-fleet sync fleet, aptrust (manifest copies, both hosts, sentry first)
#      and digest (validator); digest/install.sh (pft-digest.timer on, the three old digest timers off);
#      integrity/schedaudit/jobwatch bookkeeping.
#   3. Prometheus + Alertmanager reload (Alertmanager restarted if its single-file bind mount still shows the old
#      bytes); rules + routes read back; the bridge re-created from TO (PAGE_ONLY=1) on the drill topic TT.
#   4. drill on TT: page alert FIRING then RESOLVED, a digest-only alert, a resolved-only page alert (through
#      Alertmanager), a non-page and a resolved-only webhook straight to the bridge, one forced pft-digest
#      (scratch STATE_DIR, so today's 07:00 UTC digest still goes out). TT must hold exactly
#      [FIRING] PFTQuietDrillPage, [RESOLVED] PFTQuietDrillPage and one "Daily digest" - nothing else.
#   5. bridge -> real target, window end, envs restored, integrity PASS + full on both hosts, rulecheck, drain,
#      silence expired, both operator topics read back (0 messages).
#   TO=<sha> RUN=01 bash quiet-alerts/drill/rollout.sh 2>&1 | tee LOG     (from a clean checkout of TO, not the live one)
#   DRY=1 RUN=dry1 ...   no fast-forward, no sync/install, no reload: the drill runs against the CURRENT live
#   config (counts printed, not graded) and pft-digest runs from this copy; every helper, gate and restore path runs.
set -uo pipefail
export TZ=UTC
HERE_REPO="$(git rev-parse --show-toplevel)"; cd "$HERE_REPO" || exit 3
LIVE="${LIVE:-$HOME/work/postfiat-validator-installer}"
TASK=task_c8b01e2d863429aa50bc9394b9b963ce
RUN="${RUN:?set RUN}"; DRY="${DRY:-0}"; TO="${TO:-$(git rev-parse HEAD)}"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005; BR=http://127.0.0.1:9095/alert
ME="$(id -un)"; HN="$(hostname)"
rnd() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
TM="pft-drill-qa-m-$(rnd)"   # [MAINT] start/end
TT="pft-drill-qa-$(rnd)"     # the drill topic: bridge + forced digest
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"; [ "$RME" = root ] && RME="$ME"
red() { sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#$TM#<throwaway-maint-topic>#g; s#$TT#<throwaway-drill-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
info() { echo "INFO (dry, not graded) $1"; }
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next change (restore runs)"; exit 1; }; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-quietalerts
REAL_BRIDGE_ENV="$HOME/.config/pft-alerts/ntfy.env"
TENV="$HOME/.cache/qa-rollout-$RUN-bridge.env"
DDIR="/var/lib/pft-qa-drill-$RUN"   # root-owned: drill ntfy env for pft-digest + scratch STATE_DIR
HAD=0; MADE=0; MSTART=0; SIL=""; BRIDGE_TEST=0
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SIL_MIN="${SIL_MIN:-90}"; TTL_MIN="${TTL_MIN:-60}"; DRAIN_MAX_S="${DRAIN_MAX_S:-900}"

state_v() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -r '.result.info.server_state // "?"'; }
state_s() { # sentry state from Prometheus (pft-statewatch), never by exec into the node container
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state{container="postfiatd-sentry"} == 1' \
    | jq -r '.data.result[0].metric.state // "?"'; }
others() { # Prometheus alerts (pending included) that could reach the bridge once this run's silence ($SIL) and any
  # earlier run's (comment "$TASK quiet-alerts rollout ...") are gone and no other active silence matches them. Real mode: page="yes" only (everything else is digest-only now);
  # DRY (old routing): everything but the watchdog and notify="digest". Unreadable/empty fails closed.
  local d out
  d="$(mktemp -d -p "$HOME/.cache")"
  if curl -s -m 15 "${PROM_URL_O:-$PROM}/api/v1/alerts" >"$d/p" && curl -s -m 15 "${AM_URL_O:-$AM}/api/v2/silences" >"$d/s" \
    && [ -s "$d/p" ] && [ -s "$d/s" ] && jq -e '.data.alerts | type == "array"' "$d/p" >/dev/null 2>&1 && jq -e 'type == "array"' "$d/s" >/dev/null 2>&1; then
    out="$(jq -rn --slurpfile p "$d/p" --slurpfile s "$d/s" --arg sil "$SIL" --arg dry "$DRY" --arg own "$TASK quiet-alerts rollout " '
      [$s[0][] | select(.status.state == "active" and .id != $sil and ((.comment // "") | startswith($own) | not)) | .matchers] as $ms
      | $p[0].data.alerts[] | select(.labels.alertname != "PFTAlertPipelineWatchdog")
      | select(if $dry == "1" then (.labels.notify // "") != "digest" else (.labels.page // "") == "yes" end)
      | .labels as $l
      | select(any($ms[]; all(.[]; . as $m | ($l[$m.name] // "") as $v
          | (if $m.isRegex then ($v | test("^(?:" + $m.value + ")$")) else $v == $m.value end) == ($m.isEqual != false))) | not)
      | "\(.labels.alertname) \(.labels.host // .labels.node // .labels.instance // "-") \(.state)"')" || out=query-error
  else out=query-error; fi
  rm -rf "$d"; [ -z "$out" ] || printf '%s\n' "$out"
}
tt_titles() { curl -s -m 15 "https://ntfy.sh/$TT/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .title // ""'; }
am_post() { # NAME LABELS_JSON STARTS ENDS: one alert into Alertmanager
  jq -nc --arg n "$1" --argjson l "$2" --arg s "$3" --arg e "$4" '[{labels: ({alertname: $n, run: "qa-drill"} + $l), startsAt: $s, endsAt: $e,
    annotations: {summary: "quiet-alerts drill (synthetic, posted by the rollout runner)"}}]' \
    | curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -X POST "$AM/api/v2/alerts" -d @-; }
br_post() { # STATUS NAME LABELS_JSON: one webhook straight to the bridge (Alertmanager webhook v4 shape)
  jq -nc --arg st "$1" --arg n "$2" --argjson l "$3" --arg t "$(date -u +%FT%TZ)" '{version: "4", status: $st, receiver: "page",
    alerts: [{status: $st, labels: ({alertname: $n, run: "qa-drill"} + $l), annotations: {summary: "quiet-alerts drill (direct webhook)"},
      startsAt: $t, endsAt: (if $st == "resolved" then $t else "0001-01-01T00:00:00Z" end), fingerprint: ("qa" + $n)}]}' \
    | curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -X POST "$BR" -d @-; }
drill_drain() { # rc 0 when no PFTQuietDrill* alert is active in Alertmanager and every [FIRING] on TT has its [RESOLVED]
  local t0 a n f r
  t0="$(date -u +%s)"
  while :; do
    a="$(curl -s -m 10 "$AM/api/v2/alerts?filter=alertname%3D~%22PFTQuietDrill.%2A%22")"
    n="$(tt_titles)" || n=""
    if [ -n "$a" ] && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$a"; then
      a="$(jq '[.[] | select(.status.state == "active")] | length' <<<"$a")"
      f="$(grep -c '^\[FIRING\]' <<<"$n")"; r="$(grep -c '^\[RESOLVED\]' <<<"$n")"
      [ "$a" = 0 ] && [ "$r" -ge "$f" ] && { echo "drill alerts drained: active 0, firing $f, resolved $r"; return 0; }
    else a=query-error; f='?'; r='?'; fi
    [ $(($(date -u +%s) - t0)) -ge "${TEST_DRAIN_S:-240}" ] && break
    sleep 5
  done
  echo "drill alerts NOT drained after ${TEST_DRAIN_S:-240}s: active $a, firing $f, resolved $r"; return 1
}
bridge_to() { NTFY_ENV_FILE="$1" DOCKER="sudo -n docker" bash "$LIVE/alerts/run-stack.sh" bridge; }
restore() {
  echo; echo "== restore (trap)"
  if [ "$BRIDGE_TEST" = 1 ]; then echo "\$ drill_drain"; drill_drain 2>&1 | red | sed 's/^/  /'; echo "\$ bridge_to \$REAL_BRIDGE_ENV"; bridge_to "$REAL_BRIDGE_ENV" 2>&1 | red | sed 's/^/  /'; BRIDGE_TEST=0; fi
  rm -f "$TENV"
  if [ "$MSTART" = 1 ] && sudo -n pft-maint active >/dev/null 2>&1; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; fi
  MSTART=0
  if [ "$MADE" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$NE.bk \$NE"; sudo -n mv -f "$BK" "$NE"; else echo "\$ sudo -n rm -f \$NE"; sudo -n rm -f "$NE"; fi
    MADE=0
    echo "\$ sudo -n systemctl start pft-keyescrow.service"; sudo -n systemctl start pft-keyescrow.service; echo "  (exit $?)"
  fi
  sudo -n rm -rf "$DDIR"
  [ -z "$SIL" ] || echo "silence ${SIL:0:8} left active until its end (expired only after a clean drain)"
  rm -f "$OPS"
}
trap restore EXIT

echo "quiet-alerts rollout $RUN - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - runner copy HEAD $(git rev-parse HEAD) (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - TO $TO - dry=$DRY"
[ -z "$(git status --short)" ] || { echo "dirty runner copy - stopping"; exit 3; }
[ "$(git rev-parse HEAD)" = "$TO" ] || { echo "runner copy is not at TO - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "git -C $LIVE fetch -q origin && git -C $LIVE rev-parse origin/main HEAD && git -C $LIVE status --short | wc -l"
LHEAD="$(sed -n 2p <<<"$XOUT")"
if [ "$DRY" = 1 ]; then info "TO pushed to origin/main: $([ "$(head -1 <<<"$XOUT")" = "$TO" ] && echo yes || echo no)"
else check "TO is origin/main" "$(ok "$([ "$(head -1 <<<"$XOUT")" = "$TO" ] && echo 0)")"; fi
check "live checkout clean" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0)")"
x "git -C $LIVE merge-base --is-ancestor $LHEAD $TO && echo fast-forward"
check "TO is a fast-forward of the live checkout ($(git rev-parse --short "$LHEAD" 2>/dev/null))" "$XRC"
x "shellcheck quiet-alerts/drill/rollout.sh digest/install.sh alerts/run-stack.sh && echo shellcheck clean"
check "shellcheck clean" "$XRC"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
x "state_v; state_s"
check "both nodes full or proposing" "$(ok "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd '; R \"docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd-sentry '\""
PRE_PS="$(sed -E 's/Up [^ ]+ [a-z]+$//' <<<"$XOUT")"
x "sudo -n pft-maint status | head -1; sudo -n pft-maint lock list; R 'sudo -n pft-maint status | head -1'"
check "no maintenance window on either host, no lock" "$(ok "$([ "$(grep -c '^no maintenance window' <<<"$XOUT")" = 2 ] && grep -q '^no data-collection locks' <<<"$XOUT" && echo 0)")"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == \"firing\") | .labels.alertname' | sort -u | grep -Fxf <(grep -v '^#' quiet-alerts/page-set.txt) | sed 's/^/page-set alert firing: /'"
check "no page-set alert firing (its first push after the reload would be a real page)" "$(ok "$([ -z "$XOUT" ] && echo 0)")"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | \"\(.id[0:8]) until \(.endsAt) \(.comment)\"'"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.state) \(.labels.alertname) \(.labels.host // .labels.instance // \"-\") notify=\(.labels.notify // \"-\") page=\(.labels.page // \"-\")\"' | sort"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$REAL_BRIDGE_ENV" 2>/dev/null; sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$(ok "$([ -s "$OPS" ] && echo 0)")"
gate

echo; echo "== 1. throwaway [MAINT] target, silence, maintenance window on both hosts"
sudo -n test -e "$NE" && HAD=1; echo "real \$NE present before: $HAD"
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TM' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && MADE=1; check "pft-maint target is the throwaway [MAINT] topic" "$(ok "$([ "$MADE" = 1 ] && echo 0)")"
gate
ends="$(date -u -d "+${SIL_MIN} min" +%FT%TZ)"
SBODY="$(jq -nc --arg e "$ends" --arg s "$(date -u +%FT%TZ)" --arg c "$TASK quiet-alerts rollout $RUN" '{startsAt:$s, endsAt:$e, createdBy:"pft-agent", comment:$c, matchers:[
  {name:"alertname",value:"PFT.+",isRegex:true,isEqual:true},
  {name:"alertname",value:"PFTAlertPipelineWatchdog|PFTQuietDrill.*",isRegex:true,isEqual:false}]}')"
SIL="$(curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
echo "silence (every PFT* alert but the watchdog and PFTQuietDrill*) until $ends id ${SIL:0:8}"
check "Alertmanager silence created" "$(ok "$([ -n "$SIL" ] && echo 0)")"
gate
x "sudo -n pft-maint start --ttl ${TTL_MIN}m --reason '$TASK quiet-alerts rollout $RUN'"
[ "$XRC" = 0 ] && MSTART=1; check "maintenance window started" "$(ok "$([ "$MSTART" = 1 ] && echo 0)")"
gate
x "for i in \$(seq 1 30); do R 'sudo -n pft-maint active' >/dev/null && { echo active after \$((i * 10))s; break; }; sleep 10; done"
check "window valid on the sentry" "$(ok "$(grep -q '^active after' <<<"$XOUT" && echo 0)")"
gate

echo; echo "== 2. live checkout -> TO, add-on files, digest timers"
if [ "$DRY" = 1 ]; then
  info "skipped: fast-forward, pft-fleet sync fleet/aptrust/digest, digest/install.sh (plans only)"
  for a in fleet aptrust; do x "sudo -n pft-fleet sync --addon $a --to $LHEAD | tail -4"; done
else
  x "git -C $LIVE merge --ff-only $TO && git -C $LIVE rev-parse HEAD"
  check "live checkout at TO" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = "$TO" ] && echo 0)")"; gate
  for a in fleet aptrust digest; do
    x "sudo -n pft-fleet sync --addon $a --to $TO --apply --reason '$TASK quiet-alerts rollout $RUN' | tail -12"
    check "pft-fleet sync $a" "$XRC"; gate
  done
  x "cd $LIVE/digest && sudo -n ./install.sh"
  check "digest/install.sh" "$XRC"; gate
  x "systemctl is-enabled pft-digest.timer pft-authwatch-digest.timer pft-valwatch-digest.timer pft-upstreamwatch-digest.timer; systemctl is-active pft-digest.timer pft-authwatch-digest.timer pft-valwatch-digest.timer pft-upstreamwatch-digest.timer"
  check "pft-digest.timer enabled+active, the three old digest timers disabled+inactive" "$(ok "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "enabled disabled disabled disabled active inactive inactive inactive " ] && echo 0)")"
  x "TZ=UTC systemctl list-timers pft-digest.timer --all --no-pager | sed -n 1,2p"
  x "sudo -n systemctl daemon-reload; for t in pft-authwatch-digest.timer pft-valwatch-digest.timer pft-upstreamwatch-digest.timer; do sudo -n pft-jobwatch forget \$t; done; sudo -n pft-jobwatch collect >/dev/null; echo collect exit \$?"
  x "sudo -n pft-jobwatch inventory | grep -E 'digest'"
  check "jobwatch: pft-digest.timer known, old digest timers forgotten" "$(ok "$(grep -q 'pft-digest.timer' <<<"$XOUT" && ! grep -qE 'pft-(authwatch|valwatch|upstreamwatch)-digest' <<<"$XOUT" && echo 0)")"
  x "sudo -n pft-schedaudit accept --reason '$TASK: pft-digest.timer on, 3 old digest timers off' | tail -2 && sudo -n pft-schedaudit collect && sudo -n pft-schedaudit audit | tail -1"
  check "schedaudit accepted + clean" "$XRC"
  x "sudo -n pft-integrity verify | grep -E '\[(WARN|FAIL)\]' | head -20"
  x "sudo -n pft-integrity accept --reason '$TASK: quiet-alerts rollout $RUN (pft-digest installed, 3 old digest timers disabled)' | tail -1 && sudo -n pft-integrity verify | tail -1"
  check "validator integrity accepted + PASS" "$(ok "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0)")"; gate
fi

echo; echo "== 3. Prometheus + Alertmanager reload, rules and routes read back, bridge -> drill topic"
if [ "$DRY" = 1 ]; then info "skipped: reloads (live config unchanged)"
else
  APID="$(sudo -n docker inspect -f '{{.State.Pid}}' pft-alertmanager)"
  x "sudo -n cmp /proc/$APID/root/etc/pft-alerts/alertmanager.yml $LIVE/alerts/alertmanager.yml && echo bind-mount-current"
  if [ "$XRC" != 0 ]; then
    x "sudo -n docker restart pft-alertmanager >/dev/null && for i in \$(seq 1 30); do curl -s -m 3 -o /dev/null -w '%{http_code}' $AM/-/ready | grep -q 200 && { echo ready after \$((i * 2))s; break; }; sleep 2; done"
    check "Alertmanager restarted (stale single-file bind mount)" "$(ok "$(grep -q '^ready after' <<<"$XOUT" && echo 0)")"
    x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r .status.state"
    check "run silence survived the restart" "$(ok "$([ "$XOUT" = active ] && echo 0)")"; gate
  else
    x "sudo -n docker kill -s HUP pft-alertmanager >/dev/null && sleep 3 && echo hup"
  fi
  x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 5 && curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess"
  check "Prometheus reloaded" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = true ] && echo 0)")"
  x "for i in \$(seq 1 24); do n=\$(curl -s -m 10 $PROM/api/v1/rules | jq '[.data.groups[].rules[] | select(.type == \"alerting\" and .health != \"ok\")] | length'); [ \"\$n\" = 0 ] && { echo all rules health ok after \$((i * 5))s; break; }; sleep 5; done"
  check "every alerting rule evaluated with health ok" "$(ok "$(grep -q '^all rules health ok' <<<"$XOUT" && echo 0)")"
  x "curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[].rules[] | select(.type == \"alerting\") | select(.labels.page == \"yes\" or (.query | test(\"\\\"page\\\", \\\"yes\\\"\"))) | \"\(.name) for=\(.duration)s page=\(if .labels.page == \"yes\" then \"static\" else \"expr\" end)\"' | sort -u"
  PAGED="$(awk '{print $1}' <<<"$XOUT" | sort -u)"
  check "loaded page=\"yes\" rules = page-set.txt" "$(ok "$([ "$PAGED" = "$(grep -v '^#' quiet-alerts/page-set.txt | sort -u)" ] && echo 0)")"
  x "curl -s -m 10 $AM/api/v2/status | jq -r .config.original | sed -n '/^route:/,/^receivers:/p' | grep -E 'receiver:|matchers|page|notify|severity|send_resolved' | head -30"
  check "Alertmanager runs the new routes (default receiver fallback, page=\"yes\" -> page, the rest -> digest)" "$(ok "$(grep -q '^  receiver: fallback' <<<"$XOUT" && grep -q 'receiver: page' <<<"$XOUT" && grep -q 'page="yes"' <<<"$XOUT" && grep -q 'receiver: digest' <<<"$XOUT" && ! grep -q 'receiver: bridge' <<<"$XOUT" && echo 0)")"
  gate
fi
x "printf 'NTFY_URL=https://ntfy.sh/%s\n' '$TT' > $TENV && chmod 600 $TENV && bridge_to $TENV"
[ "$XRC" = 0 ] && BRIDGE_TEST=1; check "bridge re-created on the drill topic" "$XRC"; gate
x "sudo -n docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' pft-alert-bridge | grep -E '^PAGE_ONLY=' ; sudo -n docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' pft-alert-bridge"
[ "$DRY" = 1 ] || check "bridge PAGE_ONLY=1, drill env + TO's ntfy_bridge.py mounted" "$(ok "$(grep -q '^PAGE_ONLY=1$' <<<"$XOUT" && grep -q "$(basename "$TENV")" <<<"$XOUT" && echo 0)")"
BSINCE="$(date -u +%FT%TZ)"

echo; echo "== 4. drill on the drill topic"
now="$(date -u +%FT%TZ)"; later="$(date -u -d '+60 min' +%FT%TZ)"
x "am_post PFTQuietDrillPage '{\"page\":\"yes\",\"severity\":\"critical\",\"host\":\"drill\"}' $now $later"
check "page alert posted to Alertmanager" "$(ok "$([ "$XOUT" = 200 ] && echo 0)")"
x "am_post PFTQuietDrillDigest '{\"severity\":\"warning\",\"host\":\"drill\"}' $now $later"
check "digest-only alert posted to Alertmanager" "$(ok "$([ "$XOUT" = 200 ] && echo 0)")"
x "am_post PFTQuietDrillResolvedOnly '{\"page\":\"yes\",\"severity\":\"critical\",\"host\":\"drill\"}' $(date -u -d '-10 min' +%FT%TZ) $(date -u -d '-5 min' +%FT%TZ)"
check "resolved-only page alert posted to Alertmanager" "$(ok "$([ "$XOUT" = 200 ] && echo 0)")"
x "for i in \$(seq 1 24); do t=\$(tt_titles); grep -q '^\[FIRING\] PFTQuietDrillPage' <<<\"\$t\" && { echo FIRING seen after \$((i * 5))s; break; }; sleep 5; done"
check "[FIRING] PFTQuietDrillPage on the drill topic" "$(ok "$(grep -q '^FIRING seen' <<<"$XOUT" && echo 0)")"
x "curl -s -m 10 '$AM/api/v2/alerts?filter=alertname%3D~%22PFTQuietDrill.%2A%22' | jq -r '.[] | \"\(.labels.alertname) state=\(.status.state) receivers=\([.receivers[].name] | join(\",\"))\"' | sort"
[ "$DRY" = 1 ] || check "Alertmanager routed: page -> page, digest-only -> digest" "$(ok "$(grep -q '^PFTQuietDrillPage state=active receivers=page$' <<<"$XOUT" && grep -q '^PFTQuietDrillDigest state=active receivers=digest$' <<<"$XOUT" && echo 0)")"
x "br_post firing PFTQuietDrillDirectNonPage '{\"severity\":\"critical\",\"host\":\"drill\"}'; echo; br_post resolved PFTQuietDrillDirectResolvedOnly '{\"page\":\"yes\",\"severity\":\"critical\",\"host\":\"drill\"}'"
check "direct webhooks accepted by the bridge (non-page firing, never-fired resolved)" "$(ok "$([ "$(tr -d '\n' <<<"$XOUT")" = 200200 ] && echo 0)")"
x "am_post PFTQuietDrillPage '{\"page\":\"yes\",\"severity\":\"critical\",\"host\":\"drill\"}' $now $(date -u +%FT%TZ); echo; am_post PFTQuietDrillDigest '{\"severity\":\"warning\",\"host\":\"drill\"}' $now $(date -u +%FT%TZ)"
check "page + digest-only alerts resolved in Alertmanager" "$(ok "$([ "$(tr -d '\n' <<<"$XOUT")" = 200200 ] && echo 0)")"
x "drill_drain"
check "drill alerts drained (RESOLVED delivered)" "$XRC"
echo; echo "-- forced digest (scratch STATE_DIR: today's real 07:00 UTC digest is not affected)"
DIG=/usr/local/bin/pft-digest; [ "$DRY" = 1 ] && DIG="python3 $HERE_REPO/digest/pft_digest.py"
x "sudo -n install -d -m 700 $DDIR $DDIR/state && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $DDIR/ntfy.env >/dev/null && sudo -n chmod 600 $DDIR/ntfy.env && sudo -n env NTFY_ENV=$DDIR/ntfy.env STATE_DIR=$DDIR/state $DIG send --force; echo digest exit \$?"
check "forced digest sent" "$(ok "$(grep -q '^digest exit 0$' <<<"$XOUT" && echo 0)")"
x "for i in \$(seq 1 12); do tt_titles | grep -q '^Daily digest ' && { echo digest seen after \$((i * 5))s; break; }; sleep 5; done; curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\" and (.title // \"\" | startswith(\"Daily digest \"))) | \"priority=\(.priority // 3)\n\(.message)\"' | head -40"
check "digest on the drill topic" "$(ok "$(grep -q '^digest seen' <<<"$XOUT" && echo 0)")"
sleep 60
x "tt_titles | sort | uniq -c"
TTL="$XOUT"
if [ "$DRY" = 1 ]; then info "drill topic titles above (old routing)"
else
  check "drill topic: exactly [FIRING]+[RESOLVED] PFTQuietDrillPage + one Daily digest, nothing else" "$(ok "$([ "$(tt_titles | sed -E 's/^(Daily digest) .*/\1/' | sort | tr '\n' '|')" = 'Daily digest|[FIRING] PFTQuietDrillPage|[RESOLVED] PFTQuietDrillPage|' ] && echo 0)")"
fi
x "sudo -n docker logs --since $BSINCE pft-alert-bridge 2>&1 | grep -E 'webhook|skip|dedup|ntfy'"
[ "$DRY" = 1 ] || check "bridge log: non-page skipped, never-fired RESOLVED dropped, 2 ntfy sends HTTP 200" "$(ok "$(grep -q '^skip: not a page alert' <<<"$XOUT" && grep -q 'resolved without a sent firing' <<<"$XOUT" && [ "$(grep -c '^ntfy .* -> HTTP 200$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "drill_drain"; check "drill drained before the bridge moves back" "$XRC"; gate
x "bridge_to $REAL_BRIDGE_ENV && rm -f $TENV"; check "bridge -> real target again" "$XRC"; BRIDGE_TEST=0
x "sudo -n docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' pft-alert-bridge | grep -E '^PAGE_ONLY='; sudo -n docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' pft-alert-bridge"
check "real bridge mounts the real env" "$(ok "$(grep -q 'pft-alerts/ntfy.env' <<<"$XOUT" && echo 0)")"

echo; echo "== 5. end window, restore, checks, drain, read back"
x "sudo -n pft-maint end"; MSTART=0; check "window ended" "$XRC"
x "for i in \$(seq 1 30); do R 'sudo -n pft-maint active' >/dev/null || { echo sentry window closed after \$((i * 10))s; break; }; sleep 10; done; R 'sudo -n tail -1 /var/lib/pft-maint/history.jsonl' | jq -c '{id, start, ended_at, host}'"
check "sentry window closed too" "$(ok "$(grep -q '^sentry window closed' <<<"$XOUT" && echo 0)")"
if [ "$HAD" = 1 ]; then x "sudo -n mv -f $BK $NE"; else x "sudo -n rm -f $NE"; fi; MADE=0
x "sudo -n rm -rf $DDIR; sudo -n systemctl start pft-keyescrow.service; sudo -n pft-keyescrow inventory | tail -1"
check "keyescrow drift 0 after the env restore" "$(ok "$(grep -q 'escrow drift 0, new 0,' <<<"$XOUT" && echo 0)")"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
x "state_v; state_s"
check "server_state full on both hosts" "$(ok "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd '; R \"docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd-sentry '\""
check "postfiatd containers untouched (same name/image, still up)" "$(ok "$([ "$(sed -E 's/Up [^ ]+ [a-z]+$//' <<<"$XOUT")" = "$PRE_PS" ] && echo 0)")"
x "sudo -n pft-fleet skew | grep -E '^ *(validator|sentry) +(fleet|aptrust|digest) |DIVERGED|^RESULT'; echo skew_rc=\${PIPESTATUS[0]}"
[ "$DRY" = 1 ] || check "fleet skew rc 0" "$(ok "$(grep -q 'skew_rc=0' <<<"$XOUT" && echo 0)")"
x "sudo -n systemctl start pft-rulecheck.service; systemctl is-failed pft-rulecheck.service; grep -hE '^pft_rulecheck_(up|problems|rules_dead)' /var/lib/pft-exporter/textfile/pft_rulecheck*.prom | head -6"
t=0; while :; do o="$(others)"; [ -z "$o" ] && break; [ "$t" -ge "$DRAIN_MAX_S" ] && break; sleep 30; t=$((t + 30)); done
echo "drain after ${t}s:"; printf '%s\n' "${o:-  (nothing that could page)}" | red | sed 's/^/  /'
if [ -z "$o" ]; then
  x "curl -s -m 10 -o /dev/null -w '%{http_code}' -X DELETE $AM/api/v2/silence/$SIL"
  check "silence expired after a clean drain" "$(ok "$([ "$XOUT" = 200 ] && echo 0)")"; SIL=""
elif [ "$DRY" = 1 ]; then info "not drained (old routing counts the pre-existing non-digest alerts); the run's silence ends on its own"
else check "drained within ${DRAIN_MAX_S}s" 1; fi
sleep 90
x "curl -s -m 15 'https://ntfy.sh/$TM/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title'"
check "[MAINT] start/end reached the throwaway [MAINT] topic" "$(ok "$([ "$(grep -c '^\[MAINT\]' <<<"$XOUT")" -ge 2 ] && echo 0)")"
x "tt_titles | sort | uniq -c"
[ "$DRY" = 1 ] || check "drill topic unchanged after the restore (3 messages)" "$(ok "$([ "$XOUT" = "$TTL" ] && echo 0)")"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); m="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .title // ""')"
  n=0; [ -n "$m" ] && n="$(grep -c . <<<"$m")"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || { OPN=$((OPN + 1)); printf '%s\n' "$m" | red | sed 's/^/    /'; }
done < "$OPS"
check "operator topics got no message during the run" "$(ok "$([ "$OPN" = 0 ] && echo 0)")" "$i topic(s)"
echo; echo "quiet-alerts rollout $RUN done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
