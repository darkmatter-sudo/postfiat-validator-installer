#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1091  # jq programs and PromQL are single-quoted on purpose
# Recorded listen-overflow drill of pft-netwatch (task_9e23), entirely in THROWAWAY network namespaces on the validator:
#   pft-nwdrill-ovf  docker --network none (own netns, loopback only): a listener on 127.0.0.1:19400 with backlog 1
#                    that never accepts; 30 client connects from inside the same netns (2 s timeout each, < 5 min)
#   pft-nwdrill-ctl  the same in a second throwaway netns, but backlog 128 and every connection accepted (control)
# The repo's collector (netwatch/netwatch.py at HEAD = the code-freeze PIN) reads both namespaces every 30 s under the
# host label "drill" into a scratch textfile that only a throwaway stack scrapes (the live exporter and Prometheus never
# see it), with the repo's alerts/netwatch.rules.yml unmodified:
#   prometheus   the live Prometheus image, 15 s scrape/eval, scrapes the scratch textfile through a loopback http server
#   alertmanager the live Alertmanager image with a drill-only route (everything -> the throwaway bridge), because the
#                live alertmanager.yml sends notify="digest" alerts to a receiver with no integrations; the live routing
#                of the drill alert is checked separately with amtool against the repo's alerts/alertmanager.yml
#   bridge       the repo's alerts/ntfy_bridge.py (PAGE_ONLY off) -> a fresh random THROWAWAY ntfy.sh topic
# Expected: ListenOverflows rises only in pft-nwdrill-ovf; PFTNetListenOverflow goes pending -> firing only for
# {host="drill", netns="container", container="pft-nwdrill-ovf"} (control and the host namespace stay quiet), the
# throwaway topic gets that one alert, then it resolves. No sysctl, firewall rule, postfiatd socket or the operator's
# topics change (checked before/after). Containers, scratch dir and stack are removed by the EXIT trap.
#   bash netwatch/drill/overflow-drill.sh 2>&1 | tee LOG     (agent user with docker + sudo; ~20 min)
#   PREFLIGHT_ONLY=1 bash netwatch/drill/overflow-drill.sh   (step 0 only; changes nothing)
#   DEV=1 ...                                                (allows an unpushed HEAD; for dry runs, not published)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
ME="$(id -un)"; HN="$(hostname)"
TOPIC="pftdrill-nw-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
LPROM=http://127.0.0.1:9090
PROM=http://127.0.0.1:19390; AM=http://127.0.0.1:19393
WIMG=python:3.12-alpine
OVF=pft-nwdrill-ovf; CTL=pft-nwdrill-ctl
red() {
  sed -E -e "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$TOPIC#<throwaway-topic>#g" \
    -e "s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" \
    -e '/\b127\.0\.0\.1\b/!s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g'
}
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
gate() { [ "$FAILS" = 0 ] || { echo "RESULT: FAIL - $FAILS check(s) failed, stopping after step $1 (trap cleans up)"; exit 1; }; }
NAMES=(pft-nwdrill-prom pft-nwdrill-am pft-nwdrill-bridge pft-nwdrill-http "$OVF" "$CTL")
SCR="$(mktemp -d -p "$HOME/.cache" nwdrill.XXXXXX)"; chmod 755 "$SCR"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
LOOP=""
cleanup() {
  [ -z "$LOOP" ] || kill "$LOOP" 2>/dev/null
  docker rm -f "${NAMES[@]}" >/dev/null 2>&1; sudo -n rm -rf "$SCR"; rm -f "$OPS"
  echo "trap: stopped the collector loop, removed ${NAMES[*]} and the scratch dir"
}
trap cleanup EXIT
T0="$(date -u +%s)"
TF="$SCR/www/pft_netwatch_drill.prom"
collect() { # the repo's collector, host label "drill", both throwaway namespaces, into the scratch textfile only
  sudo -n env PFT_NETWATCH_CONF=/dev/null python3 -I "$REPO/netwatch/netwatch.py" collect --host drill \
    --containers "$OVF,$CTL" --textfile "$TF"
}
counter() { # NETNS CONTAINER COUNTER: the TcpExt value in the scratch textfile
  sed -n "s/^pft_netwatch_tcpext_total{host=\"drill\",netns=\"$1\",container=\"$2\",counter=\"$3\"} //p" "$TF"
}
alerts() { curl -fsS "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | "\(.labels.alertname)/\(.labels.netns)/\(.labels.container // "-")=\(.state)"] | sort | join(" ")'; }
topic() { curl -fsS --max-time 20 "https://ntfy.sh/$TOPIC/json?poll=1&since=$T0" | jq -r 'select(.event == "message") | [(.time | todate), .title // "-", (.message // "" | gsub("\n"; " | "))] | @tsv'; }
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; }
srv_state() { sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state; }
untouched() { # what the drill must not change: net sysctls it could matter for, firewall rules, postfiatd's listeners
  sudo -n sysctl net.core.somaxconn net.ipv4.tcp_abort_on_overflow net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_syncookies \
    net.ipv4.tcp_mem | sha256sum | cut -c1-16 | sed 's/^/sysctl /'
  { sudo -n iptables-save; sudo -n ip6tables-save; } | grep -v '^#' | sed -E 's/\[[0-9]+:[0-9]+\]//' | sha256sum | cut -c1-16 | sed 's/^/rules /'
  sudo -n nsenter -t "$(sudo -n docker inspect -f '{{.State.Pid}}' postfiatd)" -n ss -ltnH | awk '{print $4}' | sort | sha256sum | cut -c1-16 | sed 's/^/postfiatd-listeners /'
}
transitions() { # ALERTS history of the drill alert in the drill Prometheus since T0: first/last sample per series + state
  curl -fsS "$PROM/api/v1/query_range" --data-urlencode 'query=ALERTS{alertname="PFTNetListenOverflow"}' \
    --data-urlencode "start=$T0" --data-urlencode "end=$(date -u +%s)" --data-urlencode step=15s |
    jq -r '.data.result[] | [.metric.host, .metric.netns, .metric.container, .metric.notify, .metric.alertstate, (.values[0][0] | todate), (.values[-1][0] | todate), (.values | length)] | @tsv' | sort -k5,5r
}

echo "netwatch overflow drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${DEV:-0}" != 1 ] && [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum netwatch/netwatch.py netwatch/drill/overflow-drill.sh alerts/netwatch.rules.yml alerts/alertmanager.yml alerts/ntfy_bridge.py ntfyaudit/redact_ntfyaudit.py"
x "srv_state"
check "postfiatd full" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
x "started"; STARTED0="$XOUT"
x "untouched"; UNTOUCHED0="$XOUT"
check "sysctl, firewall-rule and postfiatd-listener fingerprints taken" "$([ "$(grep -cE '^(sysctl|rules|postfiatd-listeners) [0-9a-f]{16}$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1"
check "pft-integrity PASS" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
PIMG="$(docker inspect -f '{{.Config.Image}}' pft-prometheus)"; AIMG="$(docker inspect -f '{{.Config.Image}}' pft-alertmanager)"
x "echo $PIMG; echo $AIMG; echo $WIMG; docker image inspect -f '{{.Id}}' $PIMG $AIMG $WIMG | cut -c1-19"
check "the live stack's images and $WIMG (the live bridge's image) are on the host (no pull)" "$XRC"
x 'ss -ltnH | grep -cE "127\.0\.0\.1:(19390|19393|19395|19398) " || true'
check "drill ports free" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "docker ps -a --format '{{.Names}}' | grep -c '^pft-nwdrill-' || true"
check "no leftover drill containers" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "docker run --rm --network none --entrypoint amtool -v $REPO/alerts:/w:ro $AIMG config routes test --config.file=/w/alertmanager.yml alertname=PFTNetListenOverflow severity=warning notify=digest host=drill netns=container container=$OVF"
check "live routing (repo alerts/alertmanager.yml): the drill alert's labels go to the digest receiver, not page" "$([ "$XOUT" = digest ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found, the throwaway topic is none of them" "$([ -s "$OPS" ] && ! grep -qxF "$TOPIC" "$OPS" && echo 0 || echo 1)"
# shellcheck disable=SC2034  # read by the eval in x() at the end
FIRING0="$(curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | "\(.labels.alertname) \(.labels.host // "-")"' | sort -u)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change ($FAILS failed)"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. two throwaway network namespaces: $OVF (backlog 1, never accepts) and $CTL (backlog 128, accepts) $(date -u +%FT%TZ)"
mkdir -p "$SCR/w" "$SCR/www" "$SCR/p" "$SCR/a"
cat > "$SCR/w/w.py" <<'EOW'
import socket, sys, time
mode = sys.argv[1]
if mode in ("ovf", "ctl"):
    s = socket.socket()
    s.bind(("127.0.0.1", 19400))
    s.listen(1 if mode == "ovf" else 128)
    print(f"listening 127.0.0.1:19400 backlog={1 if mode == 'ovf' else 128} accept={'no' if mode == 'ovf' else 'yes'}", flush=True)
    held = []
    while True:
        if mode == "ctl":
            held.append(s.accept()[0])
        else:
            time.sleep(3600)
n, hold = int(sys.argv[2]), float(sys.argv[3])
cs, ok, err = [], 0, 0
t = time.time()
for _ in range(n):
    c = socket.socket()
    c.settimeout(2)
    try:
        c.connect(("127.0.0.1", 19400))
        ok += 1
    except OSError:
        err += 1
    cs.append(c)
print(f"client: {n} connects in {time.time() - t:.0f} s: {ok} completed, {err} timed out; holding {hold:.0f} s", flush=True)
time.sleep(hold)
EOW
chmod -R a+rX "$SCR"
for m in ovf ctl; do
  x "docker run -d --name pft-nwdrill-$m --network none --user 65534 --read-only --memory 64m -v $SCR/w/w.py:/w.py:ro $WIMG python -u /w.py $m | cut -c1-12"
done
sleep 3
x "docker logs $OVF; docker logs $CTL; for c in $OVF $CTL; do docker inspect -f '{{.Name}} {{.HostConfig.NetworkMode}} {{.State.Running}}' \$c; done"
check "both listeners up, --network none" "$([ "$(grep -cE '^/pft-nwdrill-(ovf|ctl) none true$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^listening ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "for c in $OVF $CTL; do sudo -n readlink /proc/\$(docker inspect -f '{{.State.Pid}}' \$c)/ns/net; done; sudo -n readlink /proc/1/ns/net; sudo -n readlink /proc/\$(docker inspect -f '{{.State.Pid}}' postfiatd)/ns/net"
check "four different network namespaces (ovf, ctl, host, postfiatd)" "$([ "$(sort -u <<<"$XOUT" | grep -c '^net:\[')" = 4 ] && echo 0 || echo 1)"
gate 1

echo; echo "== 2. collector loop (repo netwatch.py, every 30 s, scratch textfile only) + throwaway stack $(date -u +%FT%TZ)"
x "collect"
check "first collection: exit 0, both throwaway namespaces read" "$([ "$XRC" = 0 ] && [ "$(grep -cE "^container +pft-nwdrill-(ovf|ctl) +ok " <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "grep -E '^pft_netwatch_(up|netns_up)|counter=\"Listen(Overflows|Drops)\"' $TF"
check "baseline: ListenOverflows 0 in both throwaway namespaces" "$([ "$(counter container $OVF ListenOverflows)" = 0 ] && [ "$(counter container $CTL ListenOverflows)" = 0 ] && echo 0 || echo 1)"
(while sleep 30; do collect >/dev/null 2>>"$SCR/loop.err" || echo "collect rc $?" >> "$SCR/loop.err"; done) &
LOOP=$!
cat > "$SCR/p/prometheus.yml" <<'EOP'
global: {scrape_interval: 15s, evaluation_interval: 15s}
rule_files: [/rules/netwatch.rules.yml]
alerting: {alertmanagers: [{static_configs: [{targets: ["127.0.0.1:19393"]}]}]}
scrape_configs:
  - job_name: nwdrill
    metrics_path: /pft_netwatch_drill.prom
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs: [{targets: ["127.0.0.1:19398"]}]
EOP
cat > "$SCR/a/alertmanager.yml" <<'EOA'
route:
  receiver: throwaway
  group_by: [alertname, host, netns, container]
  group_wait: 10s
  group_interval: 30s
  repeat_interval: 4h
receivers:
  - name: throwaway
    webhook_configs: [{url: "http://127.0.0.1:19395/", send_resolved: true}]
EOA
printf 'NTFY_URL=https://ntfy.sh/%s\n' "$TOPIC" > "$SCR/ntfy.env"
# not -R: the textfile in www/ is root-written (0644) and this user cannot chmod it
chmod a+rX "$SCR/p" "$SCR/p/prometheus.yml" "$SCR/a" "$SCR/a/alertmanager.yml" "$SCR/ntfy.env"
x "docker run -d --name pft-nwdrill-http --network host --user 65534 --read-only -v $SCR/www:/www:ro $WIMG python -m http.server 19398 --bind 127.0.0.1 -d /www | cut -c1-12"
x "docker run -d --name pft-nwdrill-bridge --network host --user 1001:1001 -e BRIDGE_PORT=19395 -e NTFY_URL_FILE=/run/secrets/ntfy.env -v $SCR/ntfy.env:/run/secrets/ntfy.env:ro -v $REPO/alerts/ntfy_bridge.py:/app/ntfy_bridge.py:ro -v $REPO/ntfyaudit/redact_ntfyaudit.py:/app/redact_ntfyaudit.py:ro -v /etc/pft-ntfyaudit/context.json:/etc/pft-ntfyaudit/context.json:ro $WIMG python3 -u /app/ntfy_bridge.py | cut -c1-12"
x "docker run -d --name pft-nwdrill-am --network host --user 65534 --tmpfs /data:mode=1777 -v $SCR/a:/c:ro $AIMG --config.file=/c/alertmanager.yml --storage.path=/data --web.listen-address=127.0.0.1:19393 --cluster.listen-address= | cut -c1-12"
x "docker run -d --name pft-nwdrill-prom --network host --user 65534 --tmpfs /prometheus:mode=1777 -v $SCR/p:/etc/prometheus:ro -v $REPO/alerts/netwatch.rules.yml:/rules/netwatch.rules.yml:ro $PIMG --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus --web.listen-address=127.0.0.1:19390 | cut -c1-12"
for _ in $(seq 1 30); do curl -fsS -o /dev/null "$PROM/-/ready" 2>/dev/null && break; sleep 2; done; sleep 20
x "curl -fsS $PROM/api/v1/rules | jq -r '.data.groups[].rules[] | \"\(.name) \(.health)\"'"
check "drill Prometheus loaded the repo's 4 netwatch rules, health ok" "$([ "$(grep -c ' ok$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "curl -fsS $PROM/api/v1/targets | jq -r '.data.activeTargets[] | \"\(.labels.job) \(.health) \(.lastError)\"'"
check "scrape target (scratch textfile) up" "$(grep -q '^nwdrill up' <<<"$XOUT"; echo $?)"
x "curl -fsS -o /dev/null -w '%{http_code}' $AM/-/ready; echo; docker logs pft-nwdrill-bridge 2>&1 | tail -2"
check "alertmanager ready, bridge listening with ntfy on" "$(grep -qx 200 <<<"$XOUT" && grep -q 'ntfy=on' <<<"$XOUT" && echo 0 || echo 1)"
x "alerts"
check "no netwatch alert before the burst" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
gate 2

echo; echo "== 3. burst: 30 loopback connects inside each throwaway namespace, held 30 s $(date -u +%FT%TZ)"
TB="$(date -u +%s)"
x "docker exec $OVF python -u /w.py client 30 30"
check "$OVF: the full accept queue makes most connects time out" "$(grep -qE 'client: 30 connects in [0-9]+ s: [0-9]+ completed, ([1-9][0-9]*) timed out' <<<"$XOUT" && echo 0 || echo 1)"
x "docker exec $CTL python -u /w.py client 30 30"
check "$CTL: all 30 connects complete" "$(grep -qE 'client: 30 connects in [0-9]+ s: 30 completed, 0 timed out' <<<"$XOUT" && echo 0 || echo 1)"
echo "burst took $(( $(date -u +%s) - TB )) s (card: under five minutes)"
check "burst under five minutes" "$([ $(( $(date -u +%s) - TB )) -lt 300 ] && echo 0 || echo 1)"
sleep 35
x "grep -E 'counter=\"Listen(Overflows|Drops)\"' $TF"
O="$(counter container $OVF ListenOverflows)"; C="$(counter container $CTL ListenOverflows)"; H="$(counter host '' ListenOverflows)"
check "ListenOverflows: $OVF rose (0 -> ${O:-?}), $CTL stays 0, host namespace ${H:-?}" "$([ "${O:-0}" -gt 0 ] && [ "$C" = 0 ] && echo 0 || echo 1)"
H0="$H"
gate 3

echo; echo "== 4. pending -> firing in the drill Prometheus (poll 30 s, <= 12 min)"
SEENP=0
for i in $(seq 1 24); do
  sleep 30
  P="$(alerts)"; N="$(topic | grep -c .)"
  echo "$(date -u +%T) +$((i * 30))s prom: ${P:--} | throwaway: $N msg(s)"
  grep -q "PFTNetListenOverflow/container/$OVF=pending" <<<"$P" && SEENP=1
  grep -q "PFTNetListenOverflow/container/$OVF=firing" <<<"$P" && break
done
check "a poll saw PFTNetListenOverflow pending for $OVF before it fired" "$([ "$SEENP" = 1 ] && echo 0 || echo 1)"
sleep 30
x "curl -fsS $PROM/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.host, .labels.netns, .labels.container, .labels.notify, .state, .activeAt, .value] | @tsv' | sort"
check "drill Prometheus: exactly one alert, PFTNetListenOverflow firing for host=drill netns=container container=$OVF, notify=digest" "$([ "$(grep -c . <<<"$XOUT")" = 1 ] && grep -qP "^PFTNetListenOverflow\tdrill\tcontainer\t$OVF\tdigest\tfiring\t" <<<"$XOUT" && echo 0 || echo 1)"
x "topic"
check "throwaway topic: one FIRING message, it names $OVF and not $CTL" "$([ "$(grep -c FIRING <<<"$XOUT")" = 1 ] && grep -q "$OVF" <<<"$XOUT" && ! grep -q "$CTL" <<<"$XOUT" && echo 0 || echo 1)"
x "srv_state"
check "postfiatd full during the drill" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
gate 4

echo; echo "== 5. recovery: no new overflows; increase()[10m] ages out (poll 30 s, <= 15 min) $(date -u +%FT%TZ)"
for i in $(seq 1 30); do
  sleep 30
  P="$(alerts)"
  echo "$(date -u +%T) +$((i * 30))s prom: ${P:--}"
  grep -q PFTNetListenOverflow <<<"$P" || break
done
sleep 30
x "alerts"
check "drill Prometheus: PFTNetListenOverflow resolved" "$(grep -q PFTNet <<<"$XOUT" && echo 1 || echo 0)"
x "transitions"
check "ALERTS history: pending and firing only for netns=container container=$OVF" "$(grep -qP "^drill\tcontainer\t$OVF\tdigest\tpending\t" <<<"$XOUT" && grep -qP "^drill\tcontainer\t$OVF\tdigest\tfiring\t" <<<"$XOUT" && [ "$(grep -c . <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "grep -E 'counter=\"Listen(Overflows|Drops)\"' $TF"
check "control namespace $CTL ListenOverflows still 0" "$([ "$(counter container $CTL ListenOverflows)" = 0 ] && echo 0 || echo 1)"
check "host namespace ListenOverflows unchanged during the drill (${H0:-?} -> $(counter host '' ListenOverflows))" "$([ "$(counter host '' ListenOverflows)" = "$H0" ] && echo 0 || echo 1)"
x "cat $SCR/loop.err 2>/dev/null; echo \"collector runs with an error: \$(grep -c . $SCR/loop.err 2>/dev/null || echo 0)\""
check "collector loop: no failed run" "$(grep -q 'with an error: 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "topic"
check "throwaway topic: the FIRING and the RESOLVED message, both for $OVF" "$([ "$(grep -c FIRING <<<"$XOUT")" = 1 ] && [ "$(grep -c RESOLVED <<<"$XOUT")" = 1 ] && [ "$(grep -c . <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "docker logs pft-nwdrill-bridge 2>&1 | grep -E 'webhook|ntfy ' | sed -E 's/startsAt=[^ ]+ endsAt=[^ ]+//'"
gate 5

echo; echo "== 6. cleanup + end state $(date -u +%FT%TZ)"
kill "$LOOP" 2>/dev/null; LOOP=""
docker rm -f "${NAMES[@]}" >/dev/null 2>&1
x "docker ps -a --format '{{.Names}}' | grep -c '^pft-nwdrill-' || true; ss -ltnH | grep -cE '127\.0\.0\.1:(19390|19393|19395|19398) ' || true"
check "no drill container or listener left" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
x "srv_state"
check "postfiatd full at the end" "$([ "$XOUT" = full ] && echo 0 || echo 1)"
x "started"
check "postfiatd not restarted (StartedAt unchanged)" "$([ "$XOUT" = "$STARTED0" ] && echo 0 || echo 1)"
x "untouched"
check "sysctls, firewall rules and postfiatd's listeners unchanged" "$([ "$XOUT" = "$UNTOUCHED0" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)' | cut -c1-160"
check "pft-integrity PASS after the drill (nothing to accept: the drill left no file behind)" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
# shellcheck disable=SC2034  # read by the eval in x() below
FIRING1="$(curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | "\(.labels.alertname) \(.labels.host // "-")"' | sort -u)"
x "comm -13 <(printf '%s\n' \"\$FIRING0\") <(printf '%s\n' \"\$FIRING1\")"
check "live Prometheus: no alert firing now that was not firing at preflight" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
echo "operator topic read-back waits 60 s"; sleep 60
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$T0" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "drill done $(date -u +%FT%TZ) (start $(date -u -d "@$T0" +%FT%TZ)): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
