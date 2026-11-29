#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# alert-drill.sh: recorded drill of the three roundwatch rules on the validator, through a THROWAWAY monitoring stack
# that can only reach a throwaway ntfy topic. The live Prometheus/Alertmanager/bridge, both postfiatd containers and
# the installed pft-roundwatch@ collectors are never touched.
#   - three synthetic ledger streams (synthstream.py node, ws:// on 127.0.0.1:19181-19183) and three second
#     roundwatch instances (the INSTALLED /usr/local/lib/pft-roundwatch/roundwatch.py, run unprivileged as this user,
#     containers rwdrill-slow / rwdrill-stall / rwdrill-down) writing textfiles into a private dir served by
#     synthstream.py serve (127.0.0.1:19190/metrics);
#   - drill containers pft-rwdrill-{prometheus,alertmanager,bridge} (same images as the live stack, host network,
#     loopback ports 19290/19293/19295, read-only, no-new-privileges, cap-drop ALL, tmpfs storage): Prometheus
#     loads ../../alerts/roundwatch.rules.yml unchanged; the drill Alertmanager sends EVERY alert (also the
#     digest-only PFTRoundSlow, which the live stack never sends) to the drill bridge, whose only target is the
#     throwaway topic.
# Scenarios (in parallel): slow = normal 2m, slowmix 25m (every 5th round 5.5 s), normal (resolves);
#   stall = normal 3m, silent 6m (connection open, no ledger), normal; down = collector stopped (SIGTERM: final
#   up 0, then a stale textfile) from 3m to 11m. Expected: exactly PFTRoundSlow{rwdrill-slow},
#   PFTLedgerStreamStall{rwdrill-stall}, PFTRoundwatchDown{rwdrill-down} fire, each [FIRING] and [RESOLVED] reaches
#   the throwaway topic, no other alert/instance pair ever goes pending.
# Then: teardown (no drill container, volume, port or file left), postfiatd IDs + StartedAt unchanged on both hosts,
# installed collectors still up, integrity/privesc PASS, 0 messages on every operator topic since the start.
#   bash roundwatch/drill/alert-drill.sh 2>&1 | tee LOG      (repo root, agent user, validator; ~50 min)
#   SHORT_PLAN=1 ...   dev check only: every phase / 10 (no rule can fire; proves the plumbing)
#   DEV=1 ...          dev run before the install: the drill instances run HEAD's roundwatch/ (not recorded)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
D=(sudo -n docker)
PROM_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-prometheus)"
AM_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-alertmanager)"
PY_IMAGE="$(docker inspect -f '{{.Config.Image}}' pft-alert-bridge)"
LIB=/usr/local/lib/pft-roundwatch; [ "${DEV:-0}" = 1 ] && LIB="$REPO/roundwatch"
P=127.0.0.1:19290; A=127.0.0.1:19293
PORTS="19181 19182 19183 19190 19290 19293 19295"
NAMES="pft-rwdrill-prometheus pft-rwdrill-alertmanager pft-rwdrill-bridge"
ME="$(id -un)"; HN="$(hostname)"
TT="pft-drill-rwalerts-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
W="$(mktemp -d -p "$HOME/.cache" rwdrill.XXXXXX)"; chmod 755 "$W"
OPS="$W/ops"; : > "$OPS"; chmod 600 "$OPS"
red() { sed -E "s#$W#<drilldir>#g; s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#@LOOP@#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#@LOOP@#127.0.0.1#g; s#$TT#<throwaway-topic>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1" | red; else echo "CHECK FAIL $1" | red; FAILS=$((FAILS + 1)); fi; }
stop_if_failed() { [ "$FAILS" = 0 ] || { echo "RESULT: stopped after a failed check ($1) - $FAILS failed -> FAIL"; exit 1; }; }
since="$(date -u +%s)"
PIDS=()
teardown() {
  local p
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done
  [ -n "${DOWN_PID:-}" ] && kill "$DOWN_PID" 2>/dev/null
  sleep 1
  # shellcheck disable=SC2086
  "${D[@]}" rm -fv $NAMES >/dev/null 2>&1
}
trap 'teardown; rm -rf "$W"' EXIT
ids() {
  printf 'validator %s\n' "$(docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd)"
  printf 'sentry %s\n' "$(R "docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd-sentry")"
}
f() { [ "${SHORT_PLAN:-0}" = 1 ] && echo $(( $1 / 10 > 0 ? $1 / 10 : 1 )) || echo "$1"; }

echo "roundwatch alert drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - HEAD $SHA$([ "${SHORT_PLAN:-0}" = 1 ] && echo ' - SHORT_PLAN (dev)')"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "git show -s --format='%H %ad %s' --date=iso-strict HEAD; sha256sum roundwatch/drill/alert-drill.sh roundwatch/drill/synthstream.py alerts/roundwatch.rules.yml alerts/ntfy_bridge.py; sha256sum $LIB/roundwatch.py $LIB/wsclient.py; git show HEAD:roundwatch/roundwatch.py | sha256sum"
check "the drill instances run roundwatch.py byte-identical to HEAD ($LIB)" "$([ "$(grep -c "$(git show HEAD:roundwatch/roundwatch.py | sha256sum | cut -c1-64)" <<<"$XOUT")" -ge 2 ] && echo 0 || echo 1)"
if [ "${DEV:-0}" != 1 ]; then
  x "systemctl is-active pft-roundwatch@postfiatd.service pft-roundwatch-pull@postfiatd-sentry.timer; R 'systemctl is-active pft-roundwatch@postfiatd-sentry.service'"
  check "installed collectors active (both hosts) + pull timer" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
fi
x "ids"; PRE_IDS="$XOUT"
check "both postfiatd container IDs + StartedAt read" "$([ "$(grep -cE '^(validator|sentry) [0-9a-f]{64} 20[0-9-]+T' <<<"$PRE_IDS")" = 2 ] && echo 0 || echo 1)"
x "for p in $PORTS; do ss -Htln \"sport = :\$p\"; done | wc -l; ${D[*]} ps -a --format '{{.Names}}' | grep -c '^pft-rwdrill-'"
check "drill ports free, no drill container" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
x "echo prometheus=$PROM_IMAGE alertmanager=$AM_IMAGE bridge=$PY_IMAGE; ${D[*]} image inspect -f '{{.Id}}' $PROM_IMAGE $AM_IMAGE $PY_IMAGE | wc -l"
check "drill images = the live stack's images, present locally (nothing is pulled)" "$([ "$(tail -1 <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "curl -s -m 10 http://127.0.0.1:9090/api/v1/alerts | jq -r '.data.alerts[] | \"\\(.state) \\(.labels.alertname) notify=\\(.labels.notify // \"-\")\"' | sort | uniq -c"
check "live Prometheus: only the watchdog and digest-only alerts active" "$(grep -q PFTAlertPipelineWatchdog <<<"$XOUT" && ! grep -vE 'PFTAlertPipelineWatchdog |notify=digest$' <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
{ for fl in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$fl" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ "$(wc -l < "$OPS")" -ge 2 ] && echo 0 || echo 1)"
stop_if_failed preflight

echo; echo "== 1. drill configs (throwaway target only) and the drill stack"
mkdir -p "$W/prom" "$W/am" "$W/text" "$W/state"; chmod 755 "$W/prom" "$W/am" "$W/text"
cp alerts/roundwatch.rules.yml "$W/prom/"
cat > "$W/prom/prometheus.yml" <<EOF
# drill-only Prometheus: scrapes only the drill textfiles, alerts only to the drill Alertmanager
global: {scrape_interval: 15s, evaluation_interval: 15s}
rule_files: [/etc/rwdrill/roundwatch.rules.yml]
alerting: {alertmanagers: [{static_configs: [{targets: ["$A"]}]}]}
scrape_configs:
  - job_name: rwdrill
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs: [{targets: ["127.0.0.1:19190"]}]
EOF
cat > "$W/am/alertmanager.yml" <<'EOF'
# drill-only Alertmanager: every alert (also notify="digest") to the drill bridge, which posts to a throwaway topic
route: {receiver: drill, group_by: [alertname, container], group_wait: 10s, group_interval: 30s, repeat_interval: 4h}
receivers:
  - name: drill
    webhook_configs: [{url: "http://127.0.0.1:19295/alert", send_resolved: true}]
EOF
printf 'NTFY_URL=https://ntfy.sh/%s\n' "$TT" > "$W/ntfy.env"; chmod 600 "$W/ntfy.env"
chmod 644 "$W/prom/"*.yml "$W/am/"*.yml
x "cat $W/prom/prometheus.yml $W/am/alertmanager.yml; stat -c '%a %U' $W/ntfy.env; cut -d/ -f1-3 $W/ntfy.env"
x "${D[*]} run --rm -v $W/prom:/w:ro -w /w --entrypoint promtool $PROM_IMAGE check config prometheus.yml; ${D[*]} run --rm -v $W/am:/w:ro -w /w --entrypoint amtool $AM_IMAGE check-config alertmanager.yml"
check "drill configs valid (promtool, amtool)" "$XRC"
x "${D[*]} run -d --name pft-rwdrill-bridge --network host --read-only --security-opt no-new-privileges --cap-drop ALL --user $(id -u):$(id -g) -e BRIDGE_PORT=19295 -e NTFY_URL_FILE=/run/secrets/ntfy.env -v $W/ntfy.env:/run/secrets/ntfy.env:ro -v $REPO/alerts/ntfy_bridge.py:/app/ntfy_bridge.py:ro $PY_IMAGE python3 -u /app/ntfy_bridge.py >/dev/null && ${D[*]} run -d --name pft-rwdrill-alertmanager --network host --read-only --security-opt no-new-privileges --cap-drop ALL --user 65534:65534 --tmpfs /alertmanager:mode=1777 -v $W/am:/etc/rwdrill:ro $AM_IMAGE --config.file=/etc/rwdrill/alertmanager.yml --web.listen-address=$A --cluster.listen-address= --storage.path=/alertmanager >/dev/null && ${D[*]} run -d --name pft-rwdrill-prometheus --network host --read-only --security-opt no-new-privileges --cap-drop ALL --user 65534:65534 --tmpfs /prometheus:mode=1777 -v $W/prom:/etc/rwdrill:ro $PROM_IMAGE --config.file=/etc/rwdrill/prometheus.yml --web.listen-address=$P --storage.tsdb.path=/prometheus >/dev/null && sleep 8 && ${D[*]} ps --filter name=pft-rwdrill- --format '{{.Names}} {{.Status}}' | sort"
check "drill stack started (3 containers up)" "$([ "$(grep -c ' Up ' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "for p in 19290 19293 19295; do ss -Htln \"sport = :\$p\" | awk '{print \$4}'; done"
check "drill stack listens on loopback only" "$([ "$(grep -c . <<<"$XOUT")" -ge 3 ] && ! grep -qvE '^(127\.0\.0\.1|\[::1\]):' <<<"$XOUT" && echo 0 || echo 1)"
stop_if_failed "drill stack"

echo; echo "== 2. synthetic streams + second roundwatch instances (installed code, unprivileged)"
python3 -I roundwatch/drill/synthstream.py serve --dir "$W/text" --port 19190 > "$W/serve.log" 2>&1 & PIDS+=($!)
node() { python3 -I roundwatch/drill/synthstream.py node --port "$1" --plan "$2" --start-index "$3" > "$W/node-$4.log" 2>&1 & PIDS+=($!); }
node 19181 "normal:$(f 120),slowmix:$(f 1500),normal:$(f 3600)" 9100000 slow
node 19182 "normal:$(f 180),silent:$(f 360),normal:$(f 3600)" 9200000 stall
node 19183 "normal:$(f 3600)" 9300000 down
sleep 1
inst() { python3 -I -u "$LIB/roundwatch.py" run --container "rwdrill-$1" --url "ws://127.0.0.1:$2/" --textfile "$W/text/pft_roundwatch_rwdrill-$1.prom" --state-dir "$W/state/$1" --maint-flag /nonexistent --max-failures 100000 >> "$W/inst-$1.log" 2>&1 & }
inst slow 19181; PIDS+=($!)
inst stall 19182; PIDS+=($!)
inst down 19183; DOWN_PID=$!
T0="$(date -u +%s)"
sleep 40
x "curl -s -m 10 http://127.0.0.1:19190/metrics | grep -E '^pft_roundwatch_(up|ledgers_total)\\{' | sort"
check "3 drill instances subscribed and counting ledgers" "$([ "$(grep -c '^pft_roundwatch_up{container="rwdrill-[a-z]*"} 1$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "curl -s -m 10 'http://$P/api/v1/query' --data-urlencode 'query=up{job=\"rwdrill\"}' | jq -r '.data.result[].value[1]'; curl -s -m 10 http://$P/api/v1/rules | jq -r '.data.groups[].rules[] | \"\\(.name) \\(.health)\"'"
check "drill Prometheus scrapes the textfiles and evaluates the 3 rules" "$(grep -qx 1 <<<"$XOUT" && [ "$(grep -cE '^PFT(RoundSlow|LedgerStreamStall|RoundwatchDown) (ok|unknown)$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
stop_if_failed "instances"

echo; echo "== 3. timeline (every 15 s: drill-Prometheus alert states; phase changes from the drill)"
declare -A FIRED=() RESOLVED=() SEEN=()
EXPECT="PFTRoundSlow/rwdrill-slow PFTLedgerStreamStall/rwdrill-stall PFTRoundwatchDown/rwdrill-down"
DOWN_AT=$(f 180); UP_AT=$(f 660); downed=0; upped=0
LIMIT=$(( $(f 3600) + 600 )); last=""
while :; do
  t=$(( $(date -u +%s) - T0 ))
  if [ "$downed" = 0 ] && [ "$t" -ge "$DOWN_AT" ]; then kill -TERM "$DOWN_PID"; wait "$DOWN_PID" 2>/dev/null; downed=1; echo "t=+${t}s rwdrill-down collector stopped (SIGTERM)"; fi
  if [ "$upped" = 0 ] && [ "$t" -ge "$UP_AT" ]; then inst down 19183; DOWN_PID=$!; upped=1; echo "t=+${t}s rwdrill-down collector started again"; fi
  cur="$(curl -s -m 10 "http://$P/api/v1/alerts" | jq -r '.data.alerts[] | "\(.labels.alertname)/\(.labels.container)=\(.state)"' | sort | tr '\n' ' ')"
  if [ "$cur" != "$last" ]; then echo "t=+${t}s $(date -u +%T)Z alerts: ${cur:-none}"; last="$cur"; fi
  for kv in $cur; do k="${kv%=*}"; SEEN[$k]=1; [ "${kv#*=}" = firing ] && FIRED[$k]=1; done
  for k in "${!FIRED[@]}"; do grep -q "$k=" <<<"$cur" || RESOLVED[$k]=1; done
  done_all=1; for k in $EXPECT; do [ -n "${RESOLVED[$k]:-}" ] || done_all=0; done
  [ "${SHORT_PLAN:-0}" = 1 ] && [ "$t" -ge 300 ] && break
  [ "$done_all" = 1 ] && break
  [ "$t" -ge "$LIMIT" ] && { echo "t=+${t}s timeline limit reached"; break; }
  sleep 15
done
sleep 90  # the [RESOLVED] notices: group_interval 30s + bridge
echo "seen (pending or firing): ${!SEEN[*]}"
echo "fired: ${!FIRED[*]}"
echo "resolved: ${!RESOLVED[*]}"
if [ "${SHORT_PLAN:-0}" != 1 ]; then
  for k in $EXPECT; do check "$k fired and resolved" "$([ -n "${FIRED[$k]:-}" ] && [ -n "${RESOLVED[$k]:-}" ] && echo 0 || echo 1)"; done
  extra=0; for k in "${!FIRED[@]}"; do grep -qw "$k" <<<"$EXPECT" || extra=$((extra + 1)); done
  pend=""; for k in "${!SEEN[@]}"; do grep -qw "$k" <<<"$EXPECT" || [ -n "${FIRED[$k]:-}" ] || pend="$pend $k"; done
  echo "pending only, never fired (expected: a stall reconnect can read up 0 for one scrape; Down needs 5m):${pend:- none}"
  check "no other alert/instance pair fired ($extra)" "$([ "$extra" = 0 ] && echo 0 || echo 1)"
fi
for i in slow stall down; do x "python3 -I $LIB/roundwatch.py status $W/text/pft_roundwatch_rwdrill-$i.prom | sed 1d; grep -cE 'connected #|disconnected|stop:' $W/inst-$i.log"; done
for i in slow stall down; do x "cat $W/node-$i.log"; done

echo; echo "== 4. throwaway topic: every [FIRING] and [RESOLVED] notice"
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | \"\\(.time | todate) \\(.title) prio=\\(.priority // 3)\"'"
if [ "${SHORT_PLAN:-0}" != 1 ]; then
  for a in PFTRoundSlow PFTLedgerStreamStall PFTRoundwatchDown; do
    check "throwaway topic: [FIRING] and [RESOLVED] $a" "$(grep -q "\[FIRING\] $a\b" <<<"$XOUT" && grep -q "\[RESOLVED\] $a\b" <<<"$XOUT" && echo 0 || echo 1)"
  done
  x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\" and (.title | test(\"FIRING\"))) | .message' | grep -oE 'container=rwdrill-[a-z]+|container: rwdrill-[a-z]+|rwdrill-[a-z]+' | sort | uniq -c"
fi

echo; echo "== 5. teardown, then the live hosts"
teardown; PIDS=(); DOWN_PID=""
x "${D[*]} ps -a --format '{{.Names}}' | grep -c '^pft-rwdrill-'; for p in $PORTS; do ss -Htln \"sport = :\$p\"; done | wc -l; pgrep -u $(id -u) -fc 'synthstream[.]py|rwdrill-(slow|stall|down)'"
check "no drill container, listener or process left" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
x "ids"
check "postfiatd container IDs + StartedAt unchanged (both hosts)" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
[ "${DEV:-0}" = 1 ] || x "systemctl is-active pft-roundwatch@postfiatd.service; R 'systemctl is-active pft-roundwatch@postfiatd-sentry.service'; grep -E '^pft_roundwatch_(up|reconnects_total)\\{' /var/lib/pft-exporter/textfile/pft_roundwatch_postfiatd.prom /var/lib/pft-exporter/textfile/pft_roundwatch_postfiatd-sentry.prom | sed 's#.*/##'"
[ "${DEV:-0}" = 1 ] || check "installed collectors untouched (active, up 1 both)" "$([ "$(grep -cx active <<<"$XOUT")" = 2 ] && [ "$(grep -c '_up{container="postfiatd[a-z-]*"} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'; sudo -n pft-privesc audit | tail -1; R 'pft-privesc audit | tail -1'"
check "pft-integrity + pft-privesc PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
sleep 20
tot=0; while read -r t; do n="$(curl -s -m 15 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .id' | wc -l)"; tot=$((tot + n)); done < "$OPS"
echo "operator topics read back: $(wc -l < "$OPS"), messages since the start: $tot"
check "0 messages on every operator topic since the drill started" "$([ "$tot" = 0 ] && echo 0 || echo 1)"
echo "RESULT: $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
