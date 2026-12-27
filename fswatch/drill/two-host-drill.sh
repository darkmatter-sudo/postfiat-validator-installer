#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1091  # jq programs, PromQL and remote command lines are single-quoted on purpose
# Recorded two-host drill of pft-fswatch (task_3d6c40a3): inode exhaustion, a read-only remount and an injected ext4
# error on THROWAWAY loop ext4 images on the validator and the sentry, seen by the INSTALLED collectors (validator
# collect, sentry collect + the validator's pft-fswatch-pull@sentry), alerting through a throwaway stack. Nothing of
# postfiatd, its data or the host filesystems is touched; the live Prometheus does not load the fswatch rules during
# the run (preflight checks it), so the live pipeline cannot page on the drill mounts.
# Throwaway containers (host network, loopback ports 19290/19293/19295/19296, names pft-fswdrill-*, EXIT trap):
#   prometheus   the live Prometheus image, scraping the LIVE pft exporter (127.0.0.1:9877, keep pft_fswatch_* only)
#                with the repo's alerts/fswatch.rules.yml unmodified (15 s scrape/eval)
#   alertmanager the live Alertmanager image, the repo's alerts/alertmanager.yml with only the two webhook ports changed
#   bridge       the repo's alerts/ntfy_bridge.py as the live bridge runs it (PAGE_ONLY=1, ntfyaudit redactor, user
#                1001), NTFY_URL = a fresh random throwaway ntfy.sh topic
# Per host, three images under /var/tmp/pft-fswatch-drill, mounted nodev,nosuid,noexec,errors=remount-ro under
# /mnt/pft-fswatch-drill/{inodes,ro,err}:
#   inodes  128-inode ext4, filled with empty files until ENOSPC        -> PFTInodesLow (page, for 15m)
#   ro      mount -o remount,ro                                         -> PFTFsReadOnly (page, for 5m)
#   err     echo 1 > /sys/fs/ext4/<loop>/trigger_fs_error (one ext4 error under errors=remount-ro: writes fail EROFS,
#           mountinfo still rw)                                         -> PFTFsReadOnly via error_readonly + PFTFsErrorsIncreased (digest)
# Recovery: inodes -> files removed; ro -> remount,rw; err -> umount, e2fsck -fy, mount. Then cleanup (umount, losetup
# -d, rm). A live silence (PFTKernelCritical|PFTKernelWarning, class=fs, both hosts) keeps kernwatch's records of the
# injected error out of the daily digest; it runs out on its own.
#   bash fswatch/drill/two-host-drill.sh 2>&1 | tee LOG     (live checkout, agent user with docker + sudo; ~40 min)
#   PREFLIGHT_ONLY=1 bash fswatch/drill/two-host-drill.sh   (step 0 only; changes nothing)
#   DEV=1 ...                                               (allows an unpushed HEAD; for dry runs, not published)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"
ME="$(id -un)"; HN="$(hostname)"
TASK=task_3d6c40a3
TOPIC="pftdrill-fsw-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
LAM=http://127.0.0.1:9093; LPROM=http://127.0.0.1:9090
PROM=http://127.0.0.1:19290; AM=http://127.0.0.1:19293
TF=/var/lib/pft-exporter/textfile
IMGD=/var/tmp/pft-fswatch-drill; MNT=/mnt/pft-fswatch-drill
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
NAMES=(pft-fswdrill-prom pft-fswdrill-am pft-fswdrill-bridge)
SCR="$(mktemp -d -p "$HOME/.cache" fswdrill.XXXXXX)"; chmod 755 "$SCR"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SIL=""; STARTED=0
teardown() { # HOST: unmount and detach every drill image, remove the drill dirs (idempotent)
  on "$1" "for m in inodes ro err; do mountpoint -q $MNT/\$m && umount $MNT/\$m; done
    for l in \$(losetup -j $IMGD/inodes.img -O NAME -n; losetup -j $IMGD/ro.img -O NAME -n; losetup -j $IMGD/err.img -O NAME -n); do losetup -d \$l; done
    rm -rf $IMGD; [ -d $MNT ] && rmdir $MNT/* $MNT 2>/dev/null; true"
}
cleanup() {
  if [ "$STARTED" = 1 ]; then for h in validator sentry; do teardown "$h"; done; echo "trap: drill mounts/loops/images removed on both hosts"; fi
  docker rm -f "${NAMES[@]}" >/dev/null 2>&1; rm -rf "$SCR" "$OPS"; echo "trap: removed ${NAMES[*]} and the scratch dir"
}
trap cleanup EXIT
T0="$(date -u +%s)"
alerts() { curl -fsS "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | "\(.labels.alertname)/\(.labels.host)/\(.labels.device // "-")=\(.state)"] | sort | join(" ")'; }
topic() { curl -fsS --max-time 20 "https://ntfy.sh/$TOPIC/json?poll=1&since=$T0" | jq -r 'select(.event == "message") | [(.time | todate), .title // "-"] | @tsv'; }
collect() { # run the installed collectors now (the timers run them every 2 min anyway), then the validator's pull
  sudo -n systemctl start pft-fswatch.service; R 'systemctl start pft-fswatch.service'; sudo -n systemctl start pft-fswatch-pull@sentry.service
  systemctl show -p Result --value pft-fswatch.service; R 'systemctl show -p Result --value pft-fswatch.service'; systemctl show -p Result --value pft-fswatch-pull@sentry.service
}
drill_tf() { # the drill mounts' samples in the validator's own and the pulled sentry textfile (both read on the validator)
  grep -h "mountpoint=\"$MNT/" $TF/pft_fswatch_validator.prom $TF/pft_fswatch_sentry.prom | grep -v '_time_seconds' | sed -E 's/,device="loop[0-9]+"/,device="<loop>"/'
}
srv_state() {
  printf 'validator %s\n' "$(sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  printf 'sentry %s\n' "$(R "docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005" | jq -r .result.info.server_state)"
}
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' postfiatd; R "docker inspect -f '{{.State.StartedAt}}' postfiatd-sentry"; }

echo "fswatch two-host drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
if [ "${DEV:-0}" != 1 ] && [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  git fetch -q origin
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
fi
[ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum fswatch/fswatch.py fswatch/pft-fswatch.sh fswatch/drill/two-host-drill.sh alerts/fswatch.rules.yml alerts/alertmanager.yml alerts/ntfy_bridge.py ntfyaudit/redact_ntfyaudit.py"
REPO_PY="$(awk 'NR == 1 {print $1}' <<<"$XOUT")"; REPO_SH="$(awk 'NR == 2 {print $1}' <<<"$XOUT")"
x "sudo -n sha256sum /usr/local/lib/pft-fswatch/fswatch.py /usr/local/bin/pft-fswatch | cut -c1-64; R 'sha256sum /usr/local/lib/pft-fswatch/fswatch.py /usr/local/bin/pft-fswatch' | cut -c1-64"
check "installed collector + wrapper = repo bytes on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "$REPO_PY $REPO_SH $REPO_PY $REPO_SH " ] && echo 0 || echo 1)"
x "systemctl is-active pft-fswatch.timer pft-fswatch-pull@sentry.timer; R 'systemctl is-active pft-fswatch.timer'"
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
x "docker ps -a --format '{{.Names}}' | grep -c '^pft-fswdrill-' || true"
check "no leftover drill containers" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "for h in validator sentry; do on \$h 'ls -d $IMGD $MNT 2>/dev/null | wc -l; losetup -a | grep -c pft-fswatch-drill || true'; done"
check "no drill images, mounts or loop devices on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 0 " ] && echo 0 || echo 1)"
x "for h in validator sentry; do on \$h 'command -v mkfs.ext4 e2fsck losetup mountpoint | wc -l'; done"
check "mkfs.ext4 e2fsck losetup mountpoint on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "4 4 " ] && echo 0 || echo 1)"
x "curl -s $LPROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-fswatch\")] | length'"
check "the LIVE Prometheus has no pft-fswatch rule group loaded (the drill mounts cannot page through it)" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "curl -s 127.0.0.1:9877/metrics | grep -E '^pft_fswatch_up'"
check "the live exporter serves pft_fswatch_up 1 for both hosts" "$([ "$(grep -cE '^pft_fswatch_up\{host="(validator|sentry)"\} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found, the throwaway topic is none of them" "$([ -s "$OPS" ] && ! grep -qxF "$TOPIC" "$OPS" && echo 0 || echo 1)"
x "curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.host // \"-\") \(.state) page=\(.labels.page // \"-\")\"' | sort | uniq -c"
check "no paging alert pending or firing in the live Prometheus (besides the pipeline watchdog)" "$(grep -v PFTAlertPipelineWatchdog <<<"$XOUT" | grep -q 'page=yes' && echo 1 || echo 0)"
x "curl -s $LAM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | [.id[0:8], .endsAt, .comment] | @tsv'"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change ($FAILS failed)"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. live silence: kernwatch fs records of the injected ext4 error (digest-only alerts; kept out of the digest)"
ends="$(date -u -d '+90 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK fswatch drill: injected ext4 error on throwaway loop images" \
  '{matchers: [{name: "alertname", value: "PFTKernelCritical|PFTKernelWarning", isRegex: true, isEqual: true}, {name: "class", value: "fs", isRegex: false, isEqual: true}, {name: "host", value: "validator|sentry", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "fswatch-drill", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$LAM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "live silence ${SIL:0:8} (PFTKernel*, class=fs, both hosts) until $ends; left to run out (kernwatch keeps a record 15-30 min)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
gate 1

echo; echo "== 2. throwaway stack $(date -u +%FT%TZ)"
mkdir -p "$SCR/p" "$SCR/a"
cat > "$SCR/p/prometheus.yml" <<'EOP'
global: {scrape_interval: 15s, evaluation_interval: 15s}
rule_files: [/rules/fswatch.rules.yml]
alerting: {alertmanagers: [{static_configs: [{targets: ["127.0.0.1:19293"]}]}]}
scrape_configs:
  - job_name: pft-exporter
    fallback_scrape_protocol: PrometheusText0.0.4
    static_configs: [{targets: ["127.0.0.1:9877"]}]
    metric_relabel_configs: [{source_labels: [__name__], regex: "pft_fswatch_.*", action: keep}]
EOP
sed -e 's#127.0.0.1:9095/#127.0.0.1:19295/#; s#127.0.0.1:9096/#127.0.0.1:19296/#' alerts/alertmanager.yml > "$SCR/a/alertmanager.yml"
printf 'NTFY_URL=https://ntfy.sh/%s\n' "$TOPIC" > "$SCR/ntfy.env"
chmod -R a+rX "$SCR"
x "diff alerts/alertmanager.yml $SCR/a/alertmanager.yml"
check "alertmanager.yml differs only in the two webhook ports" "$([ "$(diff alerts/alertmanager.yml "$SCR/a/alertmanager.yml" | grep -c '^[<>]')" = 4 ] && echo 0 || echo 1)"
x "docker run -d --name pft-fswdrill-bridge --network host --user 1001:1001 -e PAGE_ONLY=1 -e BRIDGE_PORT=19295 -e NTFY_URL_FILE=/run/secrets/ntfy.env -v $SCR/ntfy.env:/run/secrets/ntfy.env:ro -v $REPO/alerts/ntfy_bridge.py:/app/ntfy_bridge.py:ro -v $REPO/ntfyaudit/redact_ntfyaudit.py:/app/redact_ntfyaudit.py:ro -v /etc/pft-ntfyaudit/context.json:/etc/pft-ntfyaudit/context.json:ro $BIMG python3 -u /app/ntfy_bridge.py | cut -c1-12"
x "docker run -d --name pft-fswdrill-am --network host --user 65534 --tmpfs /data:mode=1777 -v $SCR/a:/c:ro $AIMG --config.file=/c/alertmanager.yml --storage.path=/data --web.listen-address=127.0.0.1:19293 --cluster.listen-address= | cut -c1-12"
x "docker run -d --name pft-fswdrill-prom --network host --user 65534 --tmpfs /prometheus:mode=1777 -v $SCR/p:/etc/prometheus:ro -v $REPO/alerts/fswatch.rules.yml:/rules/fswatch.rules.yml:ro $PIMG --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus --web.listen-address=127.0.0.1:19290 | cut -c1-12"
for _ in $(seq 1 30); do curl -fsS -o /dev/null "$PROM/-/ready" 2>/dev/null && break; sleep 2; done; sleep 20
x "curl -fsS $PROM/api/v1/rules | jq -r '.data.groups[].rules[] | \"\(.name) \(.health)\"'"
check "drill Prometheus loaded the repo's 4 fswatch rules, health ok" "$([ "$(grep -c ' ok$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "curl -fsS $PROM/api/v1/targets | jq -r '.data.activeTargets[] | \"\(.labels.job) \(.health)\"'"
check "scrape target (live exporter) up" "$(grep -qx 'pft-exporter up' <<<"$XOUT"; echo $?)"
x "curl -fsS -o /dev/null -w '%{http_code}' $AM/-/ready; echo; docker logs pft-fswdrill-bridge 2>&1 | tail -2"
check "alertmanager ready, bridge listening with ntfy on" "$(grep -qx 200 <<<"$XOUT" && grep -q 'ntfy=on' <<<"$XOUT" && echo 0 || echo 1)"
x "alerts"
check "no fswatch alert before the drill" "$([ -z "$XOUT" ] && echo 0 || echo 1)"
gate 2

echo; echo "== 3. throwaway loop images on both hosts $(date -u +%FT%TZ)"
STARTED=1
SETUP="set -e; mkdir -p $IMGD $MNT/inodes $MNT/ro $MNT/err
  truncate -s 8M $IMGD/inodes.img; truncate -s 8M $IMGD/ro.img; truncate -s 8M $IMGD/err.img
  mkfs.ext4 -q -F -N 128 $IMGD/inodes.img; mkfs.ext4 -q -F $IMGD/ro.img; mkfs.ext4 -q -F $IMGD/err.img
  for m in inodes ro err; do l=\$(losetup -f --show $IMGD/\$m.img); mount -t ext4 -o nodev,nosuid,noexec,errors=remount-ro \$l $MNT/\$m; done
  for m in inodes ro err; do findmnt -rn -o TARGET,VFS-OPTIONS,FSTYPE,SOURCE,FS-OPTIONS $MNT/\$m; done | sed -E 's#/dev/loop[0-9]+#/dev/<loop>#'"
echo "setup script (run as root on each host):"; printf '%s\n' "$SETUP" | red | sed 's/^/    /'
for h in validator sentry; do
  x "on $h \"\$SETUP\""
  check "$h: 3 drill mounts (ext4, rw, errors=remount-ro)" "$([ "$XRC" = 0 ] && [ "$(grep -c 'rw,nosuid,nodev,noexec,relatime ext4 /dev/<loop> rw,errors=remount-ro' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
done
gate 3
x "collect; sleep 20; drill_tf"
check "collector runs Result=success (3), drill mounts reported clean: 6 readonly 0, 6 error_readonly 0, 6 ext4_errors 0" "$([ "$(grep -cx success <<<"$XOUT")" = 3 ] && [ "$(grep -c '^pft_fswatch_readonly{.*expected="no"} 0$' <<<"$XOUT")" = 6 ] && [ "$(grep -c '^pft_fswatch_error_readonly{.*} 0$' <<<"$XOUT")" = 6 ] && [ "$(grep -c '^pft_fswatch_ext4_errors{.*} 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
for i in $(seq 1 12); do n="$(curl -fsS "$PROM/api/v1/query" --data-urlencode "query=count(pft_fswatch_ext4_errors{mountpoint=\"$MNT/err\"} == 0)" | jq -r '.data.result[0].value[1] // 0')"; [ "$n" = 2 ] && break; sleep 10; done
check "drill Prometheus has the err mounts' ext4_errors 0 sample for both hosts before the injection (PFTFsErrorsIncreased needs it)" "$([ "$n" = 2 ] && echo 0 || echo 1)"
gate 3

echo; echo "== 4. inject: fill inodes, remount ro, trigger an ext4 error $(date -u +%FT%TZ)"
INJECT="i=0; while touch $MNT/inodes/f\$i 2>/dev/null; do i=\$((i + 1)); done; echo \"inodes: created \$i files, then: \$(touch $MNT/inodes/one-more 2>&1 | sed 's/.*: //')\"
  mount -o remount,ro $MNT/ro && echo \"ro: \$(findmnt -rn -o VFS-OPTIONS,FS-OPTIONS $MNT/ro)\"
  d=\$(basename \$(findmnt -n -o SOURCE $MNT/err)); echo 1 > /sys/fs/ext4/\$d/trigger_fs_error
  echo \"err: errors_count=\$(cat /sys/fs/ext4/\$d/errors_count) mountinfo=\$(findmnt -rn -o VFS-OPTIONS,FS-OPTIONS $MNT/err) write=\$(touch $MNT/err/x 2>&1 | sed 's/.*: //')\""
echo "inject script (run as root on each host):"; printf '%s\n' "$INJECT" | red | sed 's/^/    /'
for h in validator sentry; do
  x "on $h \"\$INJECT\""
  check "$h: inodes ENOSPC, ro mount ro, err: errors_count 1, mountinfo still rw, write EROFS" "$(grep -q 'then: No space left on device' <<<"$XOUT" && grep -q '^ro: ro,' <<<"$XOUT" && grep -q '^err: errors_count=1 mountinfo=rw,.* rw,errors=remount-ro write=Read-only file system$' <<<"$XOUT" && echo 0 || echo 1)"
done
x "on validator 'dmesg | grep -E \"EXT4-fs.*loop|journal on device loop\" | tail -7'; on sentry 'dmesg | grep -E \"EXT4-fs.*loop|journal on device loop\" | tail -7'"
gate 4
x "collect; sleep 20; drill_tf"
check "collectors: inodes ratio 1 (2), ro readonly 1 expected=no (2), err error_readonly 1 (2) + ext4_errors >= 1 (2; the EROFS write probe after the injection logs 2 more errors)" "$([ "$(grep -cE "^pft_fswatch_inodes_used_ratio\{.*mountpoint=\"$MNT/inodes\"\} 1(\.0+)?$" <<<"$XOUT")" = 2 ] && [ "$(grep -c "^pft_fswatch_readonly{.*mountpoint=\"$MNT/ro\".*expected=\"no\"} 1$" <<<"$XOUT")" = 2 ] && [ "$(grep -c "^pft_fswatch_error_readonly{.*mountpoint=\"$MNT/err\"} 1$" <<<"$XOUT")" = 2 ] && [ "$(grep -cE "^pft_fswatch_ext4_errors\{.*mountpoint=\"$MNT/err\"\} [1-9][0-9]*$" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fswatch check | grep -E 'pft-fswatch-drill|^RESULT'; R 'pft-fswatch check' | grep -E 'pft-fswatch-drill|^RESULT'"
check "check table on both hosts: INODES, RO, ERROR_READONLY findings, exit 1 (findings) not 2" "$([ "$(grep -c '^RESULT: .* 3 with findings, 0 read error(s) -> exit 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
gate 4

echo; echo "== 5. pending -> firing in the drill Prometheus, pages on the throwaway topic (poll 60 s, <= 25 min; timers keep collecting)"
WANT_F='PFTFsReadOnly/sentry/loop[0-9]+=firing.*PFTFsReadOnly/sentry/loop[0-9]+=firing.*PFTFsReadOnly/validator/loop[0-9]+=firing.*PFTFsReadOnly/validator/loop[0-9]+=firing.*PFTInodesLow/sentry/loop[0-9]+=firing.*PFTInodesLow/validator/loop[0-9]+=firing'
for i in $(seq 1 25); do
  sleep 60
  P="$(alerts)"; N="$(topic)"
  echo "$(date -u +%T) +${i}m prom: $(sed -E 's/loop[0-9]+/<loop>/g' <<<"${P:--}") | throwaway: $(grep -c FIRING <<<"$N") firing msg(s)"
  grep -qE "$WANT_F" <<<"$P" && grep -q 'FIRING\] PFTFsReadOnly' <<<"$N" && grep -q 'FIRING\] PFTInodesLow' <<<"$N" && break
done
sleep 20
x "curl -fsS $PROM/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.host, .labels.mountpoint // \"-\", (.labels.page // .labels.notify // \"-\"), .state, .activeAt] | @tsv' | sort"
check "drill Prometheus: PFTFsReadOnly firing x4 (ro + err, both hosts)" "$([ "$(grep -cP '^PFTFsReadOnly\t(validator|sentry)\t-\tyes\tfiring' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
check "drill Prometheus: PFTInodesLow firing x2 (inodes mount, both hosts)" "$([ "$(grep -cP "^PFTInodesLow\t(validator|sentry)\t$MNT/inodes\tyes\tfiring" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
check "drill Prometheus: PFTFsErrorsIncreased firing x2 (err mount, both hosts, digest)" "$([ "$(grep -cP "^PFTFsErrorsIncreased\t(validator|sentry)\t$MNT/err\tdigest\tfiring" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
check "drill Prometheus: no PFTFswatchStale (collectors healthy throughout)" "$(grep -q PFTFswatchStale <<<"$XOUT" && echo 1 || echo 0)"
x "curl -fsS $AM/api/v2/alerts/groups | jq -r '.[] | \"\(.receiver.name) \(.labels.alertname) alerts=\(.alerts | length)\"' | sort"
check "drill Alertmanager: page receiver holds PFTFsReadOnly (4) + PFTInodesLow (2), digest receiver PFTFsErrorsIncreased (2)" "$([ "$(grep -c '^page PFTFsReadOnly' <<<"$XOUT")" -ge 1 ] && [ "$(grep '^page PFTFsReadOnly' <<<"$XOUT" | sed 's/.*alerts=//' | paste -sd+ | bc)" = 4 ] && [ "$(grep '^page PFTInodesLow' <<<"$XOUT" | sed 's/.*alerts=//' | paste -sd+ | bc)" = 2 ] && [ "$(grep '^digest PFTFsErrorsIncreased' <<<"$XOUT" | sed 's/.*alerts=//' | paste -sd+ | bc)" = 2 ] && echo 0 || echo 1)"
x "topic"
check "throwaway topic: [FIRING] PFTFsReadOnly and [FIRING] PFTInodesLow, nothing for the digest-only PFTFsErrorsIncreased" "$(grep -q 'FIRING\] PFTFsReadOnly' <<<"$XOUT" && grep -q 'FIRING\] PFTInodesLow' <<<"$XOUT" && ! grep -q 'PFTFsErrorsIncreased' <<<"$XOUT" && echo 0 || echo 1)"
x "srv_state"
check "both nodes full during the drill" "$([ "$(grep -cE '^(validator|sentry) full$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
gate 5

echo; echo "== 6. recovery: delete the files, remount rw, umount + e2fsck -fy + mount $(date -u +%FT%TZ)"
RECOVER="rm -f $MNT/inodes/f* ; mount -o remount,rw $MNT/ro
  l=\$(findmnt -n -o SOURCE $MNT/err); umount $MNT/err; e2fsck -fy \$l >/dev/null 2>&1; echo \"e2fsck rc=\$?\"; mount -t ext4 -o nodev,nosuid,noexec,errors=remount-ro \$l $MNT/err
  d=\$(basename \$l); echo \"err: errors_count=\$(cat /sys/fs/ext4/\$d/errors_count) write=\$(touch $MNT/err/x && echo ok)\"; echo \"ro: \$(findmnt -rn -o VFS-OPTIONS $MNT/ro)\"; echo \"inodes: \$(df -i --output=ipcent $MNT/inodes | tail -1)\""
echo "recovery script (run as root on each host):"; printf '%s\n' "$RECOVER" | red | sed 's/^/    /'
for h in validator sentry; do
  x "on $h \"\$RECOVER\""
  check "$h: e2fsck repaired (rc 1) or clean (0), errors_count 0, writes ok, ro mount rw again" "$(grep -qE '^e2fsck rc=[01]$' <<<"$XOUT" && grep -q '^err: errors_count=0 write=ok$' <<<"$XOUT" && grep -q '^ro: rw,' <<<"$XOUT" && echo 0 || echo 1)"
done
gate 6
x "collect; sleep 20; drill_tf"
check "collectors after recovery: readonly 0 (6), error_readonly 0 (6), ext4_errors 0 (6), inodes ratio < 0.9" "$([ "$(grep -c '^pft_fswatch_readonly{.*} 0$' <<<"$XOUT")" = 6 ] && [ "$(grep -c '^pft_fswatch_error_readonly{.*} 0$' <<<"$XOUT")" = 6 ] && [ "$(grep -c '^pft_fswatch_ext4_errors{.*} 0$' <<<"$XOUT")" = 6 ] && ! grep -E "^pft_fswatch_inodes_used_ratio\{.*mountpoint=\"$MNT/inodes\"\} (0\.9|1)" <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
for i in $(seq 1 20); do
  sleep 30
  P="$(alerts)"; N="$(topic)"
  echo "$(date -u +%T) +$((i * 30))s prom: $(sed -E 's/loop[0-9]+/<loop>/g' <<<"${P:--}") | throwaway: $(grep -c RESOLVED <<<"$N") resolved msg(s)"
  ! grep -qE 'PFTFsReadOnly|PFTInodesLow' <<<"$P" && grep -q 'RESOLVED\] PFTFsReadOnly' <<<"$N" && grep -q 'RESOLVED\] PFTInodesLow' <<<"$N" && break
done
sleep 20
x "alerts"
check "drill Prometheus: PFTFsReadOnly and PFTInodesLow resolved (PFTFsErrorsIncreased may still show its 30 min delta window)" "$(grep -qE 'PFTFsReadOnly|PFTInodesLow|PFTFswatchStale' <<<"$XOUT" && echo 1 || echo 0)"
x "topic"
check "throwaway topic: [RESOLVED] PFTFsReadOnly and [RESOLVED] PFTInodesLow after the firings" "$(grep -q 'RESOLVED\] PFTFsReadOnly' <<<"$XOUT" && grep -q 'RESOLVED\] PFTInodesLow' <<<"$XOUT" && echo 0 || echo 1)"
gate 6

echo; echo "== 7. cleanup: umount, losetup -d, remove images and mount dirs $(date -u +%FT%TZ)"
for h in validator sentry; do teardown "$h"; done; STARTED=0
x "for h in validator sentry; do on \$h 'ls -d $IMGD $MNT 2>/dev/null | wc -l; losetup -a | grep -c pft-fswatch-drill || true; grep -c \" $MNT\" /proc/self/mountinfo || true'; done"
check "no drill image, mount dir, loop device or mount left on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 0 0 0 " ] && echo 0 || echo 1)"
x "collect; sleep 20; grep -c 'pft-fswatch-drill' $TF/pft_fswatch_validator.prom $TF/pft_fswatch_sentry.prom; grep -h '^pft_fswatch_up' $TF/pft_fswatch_validator.prom $TF/pft_fswatch_sentry.prom"
check "textfiles: no drill series left, up 1 on both hosts" "$([ "$(grep -c ':0$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^pft_fswatch_up{.*} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "docker logs pft-fswdrill-bridge 2>&1 | grep -E 'webhook|skip|dedup|ntfy ' | sed -E 's/startsAt=[^ ]+ endsAt=[^ ]+//'"
check "bridge forwarded FIRING + RESOLVED for both page alerts, skipped the digest one" "$(grep -q 'ntfy \[FIRING\] PFTFsReadOnly.* -> HTTP 200' <<<"$XOUT" && grep -q 'ntfy \[FIRING\] PFTInodesLow.* -> HTTP 200' <<<"$XOUT" && grep -q 'ntfy \[RESOLVED\] PFTFsReadOnly.* -> HTTP 200' <<<"$XOUT" && grep -q 'ntfy \[RESOLVED\] PFTInodesLow.* -> HTTP 200' <<<"$XOUT" && ! grep -q 'ntfy .*PFTFsErrorsIncreased' <<<"$XOUT" && echo 0 || echo 1)"
docker rm -f "${NAMES[@]}" >/dev/null 2>&1; echo "throwaway stack removed"

echo; echo "== 8. end state: nodes, integrity, live pipeline, operator topics"
x "srv_state"
check "both nodes full at the end" "$([ "$(grep -cE '^(validator|sentry) full$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "started"
check "postfiatd not restarted on either host (StartedAt unchanged)" "$([ "$XOUT" = "$STARTED0" ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)' | cut -c1-160; R 'pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)' | cut -c1-160"
check "pft-integrity PASS on both hosts after the drill (nothing to accept: the drill left no file behind)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s $LPROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.labels.host // \"-\") \(.state) page=\(.labels.page // \"-\")\"' | sort | uniq -c"
check "live Prometheus: no paging alert pending or firing (besides the pipeline watchdog)" "$(grep -v PFTAlertPipelineWatchdog <<<"$XOUT" | grep -q 'page=yes' && echo 1 || echo 0)"
x "curl -s $LAM/api/v2/alerts | jq -r '.[] | select(.labels.alertname | test(\"PFTKernel\")) | [.labels.alertname, .labels.host, .labels.pattern, .status.state] | @tsv'"
echo "kernwatch fs records of the injection (suppressed by silence ${SIL:0:8}, which runs out at $ends)"
echo "operator topic read-back waits 90 s"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$T0" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "drill done $(date -u +%FT%TZ) (start $(date -u -d "@$T0" +%FT%TZ)): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
