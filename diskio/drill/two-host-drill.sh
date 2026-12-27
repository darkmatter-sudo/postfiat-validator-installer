#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1091  # jq programs, PromQL and remote command lines are single-quoted on purpose
# Recorded two-host drill of pft-diskio (task_5c288173): a THROWAWAY dm-delay device (200 ms per write, 0 ms per
# read) on a 64 MiB loop image on the validator and the sentry, written ~4 times a second by a transient unit, seen
# by the INSTALLED collectors (validator collect, sentry collect + the validator's pft-diskio-pull@sentry) and
# alerting through a throwaway stack: PFTDiskWriteLatencyHighOther pending -> firing, then the delay is reloaded to 0 ms
# with the writes still running -> resolved. postfiatd, its data and the host disk are never delayed: the dm table
# maps only the loop device (checked with dmsetup deps), and postfiatd must stay full with an unchanged StartedAt.
# Throwaway containers (host network, loopback ports 19290/19293/19295, names pft-dskdrill-*, EXIT trap):
#   prometheus   the live Prometheus image, scraping the LIVE pft exporter (127.0.0.1:9877, keep pft_diskio_* only)
#                with the repo's alerts/diskio.rules.yml unmodified (15 s scrape/eval)
#   alertmanager the live Alertmanager image, the repo's alerts/alertmanager.yml with only the two webhook ports changed
#   bridge       the repo's alerts/ntfy_bridge.py as the live bridge runs it (PAGE_ONLY=1, ntfyaudit redactor, user
#                1001), NTFY_URL = a fresh random throwaway ntfy.sh topic; the drill alert is digest-only (role
#                other), so the topic must stay empty
# The live Prometheus also loads diskio.rules.yml and sees the dm device: a live silence scoped to the PFTDisk*
# alerts of role="other" dm-* devices with page!="yes" (so silencewatch does not flag it as covering a page rule) (preflight: neither host has any dm device) keeps the drill out of the digest;
# it is expired at the end once no live PFTDisk* alert for a dm device is left.
#   bash diskio/drill/two-host-drill.sh 2>&1 | tee LOG     (live checkout, agent user with docker + sudo; ~25 min)
#   PREFLIGHT_ONLY=1 bash diskio/drill/two-host-drill.sh   (step 0 only; changes nothing)
#   DEV=1 ...                                              (allows an unpushed HEAD; for dry runs, not published)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
ME="$(id -un)"; HN="$(hostname)"
TASK=task_5c288173
TOPIC="pftdrill-dsk-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
LAM=http://127.0.0.1:9093; LPROM=http://127.0.0.1:9090
PROM=http://127.0.0.1:19290; AM=http://127.0.0.1:19293
TF=/var/lib/pft-exporter/textfile
IMGD=/var/tmp/pft-diskio-drill; DMN=pft-diskio-drill; LUNIT=pft-diskio-drill-load
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
RHOME="$(R 'echo $HOME' 2>/dev/null)"; RHOME="${RHOME:-/nonexistent-remote-home}"
red() {
  sed -E -e "s#$HOME#~#g; s#$RHOME/#<sentry-home>/#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#$TOPIC#<throwaway-topic>#g" \
    -e "s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" \
    -e '/\b127\.0\.0\.1\b/!s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g'
}
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
gate() { [ "$FAILS" = 0 ] || { echo "RESULT: FAIL - $FAILS check(s) failed, stopping after step $1 (trap cleans up)"; exit 1; }; }
on() { # HOST CMD: run CMD as root on the validator (sudo) or the sentry (ssh relay logs in as root)
  if [ "$1" = validator ]; then sudo -n bash -c "$2"; else R "bash -c $(printf %q "$2")"; fi
}
NAMES=(pft-dskdrill-prom pft-dskdrill-am pft-dskdrill-bridge)
SCR="$(mktemp -d -p "$HOME/.cache" dskdrill.XXXXXX)"; chmod 755 "$SCR"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SIL=""; STARTED=0
teardown() { # HOST: stop the load, remove the dm device, detach the loop, remove the image, unload dm_delay (idempotent)
  on "$1" "systemctl stop $LUNIT.service 2>/dev/null; systemctl reset-failed $LUNIT.service 2>/dev/null
    for _ in 1 2 3 4 5; do [ -e /dev/mapper/$DMN ] || break; dmsetup remove $DMN 2>/dev/null || sleep 2; done
    for l in \$(losetup -j $IMGD/disk.img -O NAME -n 2>/dev/null); do losetup -d \$l; done
    rm -rf $IMGD; lsmod | grep -q '^dm_delay ' && modprobe -r dm_delay; true"
}
cleanup() {
  if [ "$STARTED" = 1 ]; then for h in validator sentry; do teardown "$h"; done; echo "trap: drill load, dm device, loop and image removed on both hosts"; fi
  docker rm -f "${NAMES[@]}" >/dev/null 2>&1; rm -rf "$SCR" "$OPS"; echo "trap: removed ${NAMES[*]} and the scratch dir"
}
trap cleanup EXIT
T0="$(date -u +%s)"
alerts() { curl -fsS "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | "\(.labels.alertname)/\(.labels.host)/\(.labels.device // "-")=\(.state)"] | sort | join(" ")'; }
topic() { curl -fsS --max-time 20 "https://ntfy.sh/$TOPIC/json?poll=1&since=$T0" | jq -r 'select(.event == "message") | [(.time | todate), .title // "-"] | @tsv'; }
collect() { # run the installed collectors now (the timers run them every minute anyway), then the validator's pull
  sudo -n systemctl start pft-diskio.service; R 'systemctl start pft-diskio.service'; sudo -n systemctl start pft-diskio-pull@sentry.service
  systemctl show -p Result --value pft-diskio.service; R 'systemctl show -p Result --value pft-diskio.service'; systemctl show -p Result --value pft-diskio-pull@sentry.service
}
drill_tf() { # the drill device's info series in the validator's own and the pulled sentry textfile (both read on the validator)
  grep -h "dm_name=\"$DMN\"" $TF/pft_diskio_validator.prom $TF/pft_diskio_sentry.prom
}
srv_state() {
  printf 'validator %s\n' "$(sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  printf 'sentry %s\n' "$(R "docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005" | jq -r .result.info.server_state)"
}
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; R "docker inspect -f '{{.State.StartedAt}}' postfiatd-sentry"; }
transitions() { # ALERTS history of the drill alert in the drill Prometheus since T0: first/last sample per host, device, state
  curl -fsS "$PROM/api/v1/query_range" --data-urlencode 'query=ALERTS{alertname="PFTDiskWriteLatencyHighOther"}' \
    --data-urlencode "start=$T0" --data-urlencode "end=$(date -u +%s)" --data-urlencode step=15s |
    jq -r '.data.result[] | [.metric.host, .metric.device, .metric.role, (.metric.page // .metric.notify), .metric.alertstate, (.values[0][0] | todate), (.values[-1][0] | todate), (.values | length)] | @tsv' | sort -k1,1 -k6,6
}

echo "diskio two-host drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${DEV:-0}" != 1 ] && [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
fi
[ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum diskio/diskio.py diskio/pft-diskio.sh diskio/drill/two-host-drill.sh alerts/diskio.rules.yml alerts/alertmanager.yml alerts/ntfy_bridge.py ntfyaudit/redact_ntfyaudit.py"
REPO_PY="$(awk 'NR == 1 {print $1}' <<<"$XOUT")"; REPO_SH="$(awk 'NR == 2 {print $1}' <<<"$XOUT")"; REPO_RULES="$(awk 'NR == 4 {print $1}' <<<"$XOUT")"
x "sudo -n sha256sum /usr/local/lib/pft-diskio/diskio.py /usr/local/bin/pft-diskio | cut -c1-64; R 'sha256sum /usr/local/lib/pft-diskio/diskio.py /usr/local/bin/pft-diskio' | cut -c1-64"
check "installed collector + wrapper = repo bytes on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "$REPO_PY $REPO_SH $REPO_PY $REPO_SH " ] && echo 0 || echo 1)"
x "systemctl is-active pft-diskio.timer pft-diskio-pull@sentry.timer; R 'systemctl is-active pft-diskio.timer'"
check "timers active: validator collect + pull@sentry, sentry collect" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full" "$([ "$(grep -cE '^(validator|sentry) full$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "started"; STARTED0="$XOUT"
PIMG="$(docker inspect -f '{{.Config.Image}}' pft-prometheus)"; AIMG="$(docker inspect -f '{{.Config.Image}}' pft-alertmanager)"
BIMG="$(docker inspect -f '{{.Config.Image}}' pft-alert-bridge)"
x "echo $PIMG; echo $AIMG; echo $BIMG; docker image inspect -f '{{.Id}}' $PIMG $AIMG $BIMG | cut -c1-19"
check "the live stack's images are on the host (no pull)" "$XRC"
x 'ss -ltnH | grep -cE "127\.0\.0\.1:(19290|19293|19295|19296) " || true'
check "drill ports free" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "docker ps -a --format '{{.Names}}' | grep -c '^pft-dskdrill-' || true"
check "no leftover drill containers" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "for h in validator sentry; do on \$h 'ls /dev/mapper | grep -vcx control; lsmod | grep -c \"^dm_delay \"; ls -d $IMGD 2>/dev/null | wc -l; systemctl is-active $LUNIT.service'; done"
check "neither host has a dm device, dm_delay loaded, a drill image or a drill load unit" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 inactive 0 0 0 inactive " ] && echo 0 || echo 1)"
x "for h in validator sentry; do on \$h 'modprobe -n dm_delay && echo dm_delay loadable; command -v dmsetup losetup blockdev systemd-run | wc -l'; done"
check "dm_delay loadable, dmsetup losetup blockdev systemd-run on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "dm_delay loadable 4 dm_delay loadable 4 " ] && echo 0 || echo 1)"
x "curl -s $LPROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-diskio\") | .file' | xargs -r -n1 basename; sha256sum alerts/diskio.rules.yml | cut -c1-64"
echo "  (the live Prometheus loads the same rules from the checkout: repo rules sha256 $REPO_RULES)"
x "curl -s 127.0.0.1:9877/metrics | grep -E '^pft_diskio_up'"
check "the live exporter serves pft_diskio_up 1 for both hosts" "$([ "$(grep -cE '^pft_diskio_up\{host="(validator|sentry)"\} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found, the throwaway topic is none of them" "$([ -s "$OPS" ] && ! grep -qxF "$TOPIC" "$OPS" && echo 0 || echo 1)"
x "curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.host // \"-\") \(.state) page=\(.labels.page // \"-\")\"' | sort | uniq -c"
check "no paging alert pending or firing in the live Prometheus (besides the pipeline watchdog)" "$(grep -v PFTAlertPipelineWatchdog <<<"$XOUT" | grep -q 'page=yes' && echo 1 || echo 0)"
check "no PFTDisk* alert in the live Prometheus" "$(grep -q 'PFTDisk' <<<"$XOUT" && echo 1 || echo 0)"
# shellcheck disable=SC2034  # read by the eval in x() at the end
FIRING0="$(curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | "\(.labels.alertname) \(.labels.host // "-")"' | sort -u)"
x "curl -s $LAM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | [.id[0:8], .endsAt, .comment] | @tsv'"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change ($FAILS failed)"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. live silence: PFTDisk* on role=other dm devices (the drill device; digest-only alerts kept out of the digest)"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK diskio drill: throwaway dm-delay device" \
  '{matchers: [{name: "alertname", value: "PFTDiskWriteLatencyHighOther|PFTDiskReadLatencyHigh|PFTDiskSaturated", isRegex: true, isEqual: true}, {name: "role", value: "other", isRegex: false, isEqual: true}, {name: "device", value: "dm-[0-9]+", isRegex: true, isEqual: true}, {name: "host", value: "validator|sentry", isRegex: true, isEqual: true}, {name: "page", value: "yes", isRegex: false, isEqual: false}],
    startsAt: $s, endsAt: $e, createdBy: "diskio-drill", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$LAM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "live silence ${SIL:0:8} (PFTDisk*, role=other, device=~dm-[0-9]+, page!=yes, both hosts) until $ends" "$([ -n "$SIL" ] && echo 0 || echo 1)"
gate 1

echo; echo "== 2. throwaway stack $(date -u +%FT%TZ)"
mkdir -p "$SCR/p" "$SCR/a"
cat > "$SCR/p/prometheus.yml" <<'EOP'
global: {scrape_interval: 15s, evaluation_interval: 15s}
rule_files: [/rules/diskio.rules.yml]
alerting: {alertmanagers: [{static_configs: [{targets: ["127.0.0.1:19293"]}]}]}
scrape_configs:
  - job_name: pft-exporter
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs: [{targets: ["127.0.0.1:9877"]}]
    metric_relabel_configs: [{source_labels: [__name__], regex: "pft_diskio_.*", action: keep}]
EOP
sed -e 's#127.0.0.1:9095/#127.0.0.1:19295/#; s#127.0.0.1:9096/#127.0.0.1:19296/#' alerts/alertmanager.yml > "$SCR/a/alertmanager.yml"
printf 'NTFY_URL=https://ntfy.sh/%s\n' "$TOPIC" > "$SCR/ntfy.env"
chmod -R a+rX "$SCR"
x "diff alerts/alertmanager.yml $SCR/a/alertmanager.yml"
check "alertmanager.yml differs only in the two webhook ports" "$([ "$(diff alerts/alertmanager.yml "$SCR/a/alertmanager.yml" | grep -c '^[<>]')" = 4 ] && echo 0 || echo 1)"
x "docker run -d --name pft-dskdrill-bridge --network host --user 1001:1001 -e PAGE_ONLY=1 -e BRIDGE_PORT=19295 -e NTFY_URL_FILE=/run/secrets/ntfy.env -v $SCR/ntfy.env:/run/secrets/ntfy.env:ro -v $REPO/alerts/ntfy_bridge.py:/app/ntfy_bridge.py:ro -v $REPO/ntfyaudit/redact_ntfyaudit.py:/app/redact_ntfyaudit.py:ro -v /etc/pft-ntfyaudit/context.json:/etc/pft-ntfyaudit/context.json:ro $BIMG python3 -u /app/ntfy_bridge.py | cut -c1-12"
x "docker run -d --name pft-dskdrill-am --network host --user 65534 --tmpfs /data:mode=1777 -v $SCR/a:/c:ro $AIMG --config.file=/c/alertmanager.yml --storage.path=/data --web.listen-address=127.0.0.1:19293 --cluster.listen-address= | cut -c1-12"
x "docker run -d --name pft-dskdrill-prom --network host --user 65534 --tmpfs /prometheus:mode=1777 -v $SCR/p:/etc/prometheus:ro -v $REPO/alerts/diskio.rules.yml:/rules/diskio.rules.yml:ro $PIMG --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus --web.listen-address=127.0.0.1:19290 | cut -c1-12"
for _ in $(seq 1 30); do curl -fsS -o /dev/null "$PROM/-/ready" 2>/dev/null && break; sleep 2; done; sleep 20
x "curl -fsS $PROM/api/v1/rules | jq -r '.data.groups[].rules[] | \"\(.name) \(.health)\"'"
check "drill Prometheus loaded the repo's 5 diskio rules, health ok" "$([ "$(grep -c ' ok$' <<<"$XOUT")" = 5 ] && echo 0 || echo 1)"
x "curl -fsS $PROM/api/v1/targets | jq -r '.data.activeTargets[] | \"\(.labels.job) \(.health)\"'"
check "scrape target (live exporter) up" "$(grep -qx 'pft-exporter up' <<<"$XOUT"; echo $?)"
x "curl -fsS -o /dev/null -w '%{http_code}' $AM/-/ready; echo; docker logs pft-dskdrill-bridge 2>&1 | tail -2"
check "alertmanager ready, bridge listening with ntfy on" "$(grep -qx 200 <<<"$XOUT" && grep -q 'ntfy=on' <<<"$XOUT" && echo 0 || echo 1)"
x "alerts"
check "no diskio alert before the drill" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
gate 2

echo; echo "== 3. throwaway dm-delay device on both hosts (writes 200 ms, reads 0 ms) $(date -u +%FT%TZ)"
STARTED=1
SETUP="set -e; mkdir -p $IMGD; truncate -s 64M $IMGD/disk.img; l=\$(losetup -f --show $IMGD/disk.img)
  modprobe dm_delay; s=\$(blockdev --getsz \$l)
  dmsetup create $DMN --table \"0 \$s delay \$l 0 0 \$l 0 200\"
  echo \"table: \$(dmsetup table $DMN | sed -E 's#[0-9]+:[0-9]+#<loop>#g')\"
  echo \"deps: \$(dmsetup deps -o devname $DMN)\" | sed -E 's#\(loop[0-9]+\)#(<loop>)#'
  echo \"device: \$(basename \$(readlink -f /dev/mapper/$DMN)) majors: \$(dmsetup deps $DMN | grep -oE '\([0-9]+, ' | tr -d '(, ' | sort -u | paste -sd,)\"
  echo \"nodestore disk untouched: \$(dmsetup deps $DMN | grep -c '(8, ' || true) sd deps\"
  printf '%s\n' 'i=0; while :; do dd if=/dev/zero of=/dev/mapper/$DMN bs=4k count=1 seek=\$((i % 16000)) oflag=direct conv=notrunc status=none || exit 1; i=\$((i + 1)); sleep 0.1; done' > $IMGD/load.sh"
echo "setup script (run as root on each host):"; printf '%s\n' "$SETUP" | red | sed 's/^/    /'
declare -A DEV
for h in validator sentry; do
  x "on $h \"\$SETUP\""
  DEV[$h]="$(sed -n 's/^device: \(dm-[0-9]*\) .*/\1/p' <<<"$XOUT")"
  check "$h: $DMN = ${DEV[$h]:-?} maps only the loop image (deps major 7 only, write delay 200, read delay 0, 0 sd deps)" "$([ "$XRC" = 0 ] && grep -qE '^table: 0 [0-9]+ delay <loop> 0 0 <loop> 0 200$' <<<"$XOUT" && grep -qE '^device: dm-[0-9]+ majors: 7$' <<<"$XOUT" && grep -qx 'nodestore disk untouched: 0 sd deps' <<<"$XOUT" && echo 0 || echo 1)"
done
x "on validator 'cat $IMGD/load.sh'"
gate 3
x "collect; sleep 20; drill_tf"
check "collector runs Result=success (3); the drill device is watched on both hosts as kind=disk role=other" "$([ "$(grep -cx success <<<"$XOUT")" = 3 ] && [ "$(grep -cE "^pft_diskio_device_info\{host=\"(validator|sentry)\",device=\"dm-[0-9]+\",majmin=\"[0-9]+:[0-9]+\",kind=\"disk\",role=\"other\",dm_name=\"$DMN\"\} 1$" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
gate 3

echo; echo "== 4. write load: transient unit $LUNIT (one 4 KiB O_DIRECT write, then 0.1 s sleep, in a loop) $(date -u +%FT%TZ)"
for h in validator sentry; do
  x "on $h 'systemd-run --quiet --unit=$LUNIT --collect -p Nice=10 /bin/bash $IMGD/load.sh && sleep 2 && systemctl is-active $LUNIT.service'"
  check "$h: load unit active" "$(grep -qx active <<<"$XOUT" && echo 0 || echo 1)"
done
gate 4
sleep 15
for h in validator sentry; do
  x "on $h 'pft-diskio check --interval 10 --devices \"sd[a-z]+|${DEV[$h]}\"'"
  check "$h: iostat view: ${DEV[$h]} w_await >= 150 ms at >= 0.5 w/s -> finding, exit 1; the nodestore disk's w_await under 100 ms" "$([ "$XRC" = 1 ] && awk -v d="${DEV[$h]}" '$1 == d && $4 >= 0.5 && $6 >= 150 && $9 != "ok" {f=1} END {exit !f}' <<<"$XOUT" && awk '$2 == "nodestore" && $6 != "-" && $6 >= 100 {f=1} END {exit f}' <<<"$XOUT" && echo 0 || echo 1)"
done
gate 4

echo; echo "== 5. pending -> firing in the drill Prometheus (poll 30 s, <= 20 min; timers keep collecting)"
SEENP=""
for i in $(seq 1 40); do
  sleep 30
  P="$(alerts)"; N="$(topic)"
  echo "$(date -u +%T) +$((i * 30))s prom: ${P:--} | throwaway: $(grep -c . <<<"$N") msg(s)"
  for h in validator sentry; do grep -q "PFTDiskWriteLatencyHighOther/$h/${DEV[$h]}=pending" <<<"$P" && SEENP="$SEENP $h"; done
  grep -q "PFTDiskWriteLatencyHighOther/validator/${DEV[validator]}=firing" <<<"$P" && grep -q "PFTDiskWriteLatencyHighOther/sentry/${DEV[sentry]}=firing" <<<"$P" && break
done
check "a poll saw PFTDiskWriteLatencyHighOther pending on each host before it fired" "$(grep -qw validator <<<"$SEENP" && grep -qw sentry <<<"$SEENP" && echo 0 || echo 1)"
sleep 45
x "curl -fsS $PROM/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.host, .labels.device, .labels.role, (.labels.page // .labels.notify // \"-\"), .state, .activeAt, (.value | tonumber | . * 1000 | floor | tostring) + \" ms\"] | @tsv' | sort"
check "drill Prometheus: PFTDiskWriteLatencyHighOther firing on each host's drill device, role=other, digest" "$([ "$(grep -cP "^PFTDiskWriteLatencyHighOther\t(validator\t${DEV[validator]}|sentry\t${DEV[sentry]})\tother\tdigest\tfiring" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
check "drill Prometheus: no alert on the nodestore disk, no PFTDiskioStale (collectors healthy throughout)" "$(grep -qE 'nodestore|PFTDiskioStale' <<<"$XOUT" && echo 1 || echo 0)"
x "curl -fsS $AM/api/v2/alerts/groups | jq -r '.[] | \"\(.receiver.name) \(.labels.alertname) alerts=\(.alerts | length)\"' | sort"
check "drill Alertmanager: digest receiver holds PFTDiskWriteLatencyHighOther (2), page receiver nothing" "$([ "$(grep '^digest PFTDiskWriteLatencyHighOther' <<<"$XOUT" | sed 's/.*alerts=//' | paste -sd+ | bc)" = 2 ] && ! grep -q '^page ' <<<"$XOUT" && echo 0 || echo 1)"
x "srv_state"
check "both nodes full during the drill" "$([ "$(grep -cE '^(validator|sentry) full$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s $LAM/api/v2/alerts | jq -r '.[] | select(.labels.alertname | test(\"PFTDisk\")) | [.labels.alertname, .labels.host, .labels.device, .status.state, (.status.silencedBy | join(\",\") | .[0:8])] | @tsv'"
check "live Alertmanager: any PFTDisk* alert of the drill device is suppressed by silence ${SIL:0:8}" "$(awk -F'\t' '$4 != "suppressed" || $5 != substr(s, 1, 8) {f=1} END {exit f}' s="$SIL" <<<"$XOUT" && echo 0 || echo 1)"
gate 5

echo; echo "== 6. recovery: reload the dm table with a 0 ms write delay, writes keep running $(date -u +%FT%TZ)"
RECOVER="l=\$(dmsetup table $DMN | awk '{print \$4}'); s=\$(dmsetup table $DMN | awk '{print \$2}')
  dmsetup suspend $DMN && dmsetup reload $DMN --table \"0 \$s delay \$l 0 0 \$l 0 0\" && dmsetup resume $DMN
  echo \"table: \$(dmsetup table $DMN | sed -E 's#[0-9]+:[0-9]+#<loop>#g')\"; echo \"load: \$(systemctl is-active $LUNIT.service)\""
echo "recovery script (run as root on each host):"; printf '%s\n' "$RECOVER" | red | sed 's/^/    /'
for h in validator sentry; do
  x "on $h \"\$RECOVER\""
  check "$h: write delay 0, load still active" "$(grep -qE '^table: 0 [0-9]+ delay <loop> 0 0 <loop> 0 0$' <<<"$XOUT" && grep -qx 'load: active' <<<"$XOUT" && echo 0 || echo 1)"
done
gate 6
sleep 5
for h in validator sentry; do
  x "on $h 'pft-diskio check --interval 10 --devices \"sd[a-z]+|${DEV[$h]}\"'"
  check "$h: iostat view: ${DEV[$h]} still written (>= 0.5 w/s) with w_await < 100 ms, exit 0" "$([ "$XRC" = 0 ] && awk -v d="${DEV[$h]}" '$1 == d && $4 >= 0.5 && $6 < 100 && $9 == "ok" {f=1} END {exit !f}' <<<"$XOUT" && echo 0 || echo 1)"
done
for i in $(seq 1 40); do
  sleep 30
  P="$(alerts)"
  echo "$(date -u +%T) +$((i * 30))s prom: ${P:--}"
  grep -q PFTDiskWriteLatencyHighOther <<<"$P" || break
done
sleep 30
x "alerts"
check "drill Prometheus: PFTDiskWriteLatencyHighOther resolved on both hosts while the device is still written" "$(grep -q 'PFTDisk' <<<"$XOUT" && echo 1 || echo 0)"
x "curl -fsS '$AM/api/v2/alerts?active=true' | jq -r '.[] | [.labels.alertname, .labels.host, .labels.device, .status.state] | @tsv'"
check "drill Alertmanager: no active diskio alert left" "$(grep -q 'PFTDisk' <<<"$XOUT" && echo 1 || echo 0)"
x "transitions"
check "ALERTS history: pending then firing, both hosts (role other, digest)" "$([ "$(grep -cP "^(validator\t${DEV[validator]}|sentry\t${DEV[sentry]})\tother\tdigest\tpending\t" <<<"$XOUT")" = 2 ] && [ "$(grep -cP "^(validator\t${DEV[validator]}|sentry\t${DEV[sentry]})\tother\tdigest\tfiring\t" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "on validator 'pft-diskio check --devices ${DEV[validator]}' | sed -E 's/  +/ /g'; on sentry 'pft-diskio check --devices ${DEV[sentry]}' | sed -E 's/  +/ /g'"
gate 6

echo; echo "== 7. cleanup: stop the load, dmsetup remove, losetup -d, remove the image, unload dm_delay $(date -u +%FT%TZ)"
for h in validator sentry; do teardown "$h"; done; STARTED=0
x "for h in validator sentry; do on \$h 'ls /dev/mapper | grep -vcx control; lsmod | grep -c \"^dm_delay \"; ls -d $IMGD 2>/dev/null | wc -l; losetup -a | grep -c pft-diskio-drill; systemctl is-active $LUNIT.service'; done"
check "no dm device, dm_delay, image, loop device or load unit left on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 0 inactive 0 0 0 0 inactive " ] && echo 0 || echo 1)"
x "collect; sleep 20; grep -c 'dm-[0-9]' $TF/pft_diskio_validator.prom $TF/pft_diskio_sentry.prom; grep -h '^pft_diskio_up' $TF/pft_diskio_validator.prom $TF/pft_diskio_sentry.prom"
check "textfiles: no dm series left, up 1 on both hosts" "$([ "$(grep -c ':0$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^pft_diskio_up{.*} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "docker logs pft-dskdrill-bridge 2>&1 | grep -E 'webhook|ntfy ' | sed -E 's/startsAt=[^ ]+ endsAt=[^ ]+//' || true"
check "bridge forwarded nothing (the drill alert is digest-only)" "$(grep -q 'ntfy \[' <<<"$XOUT" && echo 1 || echo 0)"
x "topic"
check "throwaway topic received nothing" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
docker rm -f "${NAMES[@]}" >/dev/null 2>&1; echo "throwaway stack removed"

echo; echo "== 8. end state: nodes, integrity, live pipeline, operator topics"
x "srv_state"
check "both nodes full at the end" "$([ "$(grep -cE '^(validator|sentry) full$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "started"
check "postfiatd not restarted on either host (StartedAt unchanged)" "$([ "$XOUT" = "$STARTED0" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)' | cut -c1-160; R 'pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)' | cut -c1-160"
check "pft-integrity PASS on both hosts after the drill (nothing to accept: the drill left no file behind)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
for i in $(seq 1 20); do
  n="$(curl -s $LPROM/api/v1/alerts | jq '[.data.alerts[] | select(.labels.alertname | test("PFTDisk"))] | length')"; [ "$n" = 0 ] && break; sleep 30
done
x "curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.host // \"-\") \(.labels.device // \"-\") \(.state) page=\(.labels.page // \"-\")\"' | sort | uniq -c"
check "live Prometheus: no PFTDisk* alert left, no paging alert pending or firing (besides the pipeline watchdog)" "$(if grep -q PFTDisk <<<"$XOUT" || grep -v PFTAlertPipelineWatchdog <<<"$XOUT" | grep -q 'page=yes'; then echo 1; else echo 0; fi)"
# shellcheck disable=SC2034  # read by the eval in x() below
FIRING1="$(curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == "firing") | "\(.labels.alertname) \(.labels.host // "-")"' | sort -u)"
x "comm -13 <(printf '%s\n' \"\$FIRING0\") <(printf '%s\n' \"\$FIRING1\")"
check "live Prometheus: no alert firing now that was not firing at preflight (pending ones from the throwaway stack's ports may show above)" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
x "curl -s -o /dev/null -w '%{http_code}' -X DELETE $LAM/api/v2/silence/$SIL; echo; curl -s $LAM/api/v2/silence/$SIL | jq -r .status.state"
check "live silence ${SIL:0:8} expired" "$(grep -qx expired <<<"$XOUT" && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$T0" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "drill done $(date -u +%FT%TZ) (start $(date -u -d "@$T0" +%FT%TZ)): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
