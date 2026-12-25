#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (they expand on the target host)
# feedmem-run.sh: recorded two-host rollout of the bounded-memory Debian tracker check in `pft-imagescan fetch`
# (imagescan 1.1.1, task_7e8e8ca6097d490a7ecc2a83beeb5b35). Per host, sentry first:
#   B. before (installed 1.1.0): check_feed peak RSS on the live tracker; the feed cache is copied to a scratch
#      snapshot and the OLD binary scans a copy of it with --no-fetch (findings digest).
#   D. one pft-maint window ([MAINT] to a throwaway topic): pft-fleet sync imagescan@TO on both hosts (pft-fleet
#      accepts the rewritten files into pft-integrity in the same step).
#   A. after (1.1.1): the NEW binary scans a second copy of the same snapshot with --no-fetch (findings digest and the
#      whole last-scan.json minus generated_at must equal the before scan); check_feed peak RSS on the same tracker.
#   H. (inside the window, so no --notify run sees the edit) HISTORY_FROM=<deploy epoch> for both imagescan units in /etc/pft-budget.env (the budget window must not
#      judge 1.1.1 by 1.1.0 runs; budget/README "HISTORY_FROM"), integrity accept of that one file only.
#   R. real units: pft-imagescan-heal.service, then pft-imagescan.service, each once; their pft-budget sampler
#      records (1 s cgroup polling: kernel 5.15/systemd 249 have no memory.peak/MemoryPeak), pft-budget report.
#   E. textfiles collected/pulled, Prometheus series + PFTBudgetCapReached state, integrity, skew, postfiatd
#      container IDs/StartedAt unchanged, server_state, operator topics read back (0 messages).
# Usage (validator, repo root or anywhere in the repo): TO=<pushed sha> bash imagescan/drill/feedmem-run.sh 2>&1 | tee LOG
#        BEFORE_ONLY=1 TO=<sha> ...   dry run of the gates and step B only (changes nothing outside the scratch dirs)
set -uo pipefail
TO="${TO:?}"; TASK=task_7e8e8ca6097d490a7ecc2a83beeb5b35
REASON="$TASK: imagescan 1.1.1 bounded-memory Debian tracker check"
CAP=$((384 * 1024 * 1024))    # half of the units' MemoryMax=768M
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-feedmem; BE=/etc/pft-budget.env
TT="pft-drill-feedmem-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
OPS="$(sudo -n sed -n 's/^NTFY_TOPIC=//p' /etc/postfiat-monitor.env | head -1)"
BRIDGE_URL="$(sed -n 's/^NTFY_URL=//p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null | tr -d '"' | head -1)"
BRT="${BRIDGE_URL##*/}"
since="$(date -u +%s)"; HAD=0; MADE=0; MSTART=0; FAILS=0
declare -A SCR DIG FULL
red() { sed -E "s#$TT#<throwaway-topic>#g; s#${OPS:-@@none@@}#<redacted>#g; s#${BRT:-@@none@@}#<redacted>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/home/[a-z0-9_-]+#~#g"; }
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
gate() { if [ "$1" = 0 ]; then echo "GATE PASS $2"; else echo "GATE FAIL $2"; FAILS=$((FAILS + 1)); fi; }
# on HOST 'command' -> runs on the validator (local bash) or the sentry (ssh relay); single-quote the command
on() { local h="$1"; shift; if [ "$h" = validator ]; then bash -c "$*"; else ssh -o BatchMode=yes relay "$*" </dev/null; fi; }
restore() {
  [ "$MSTART" = 1 ] && sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MSTART=0
  if [ "$MADE" = 1 ]; then if [ "$HAD" = 1 ]; then sudo -n mv -f "$BK" "$NE"; else sudo -n rm -f "$NE"; fi; MADE=0
    sudo -n systemctl start pft-keyescrow.service; fi
}
cleanup() { restore; for h in sentry validator; do [ -n "${SCR[$h]:-}" ] && on "$h" "sudo -n rm -rf -- ${SCR[$h]}"; done; }
trap cleanup EXIT
node_ids() {
  docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}} {{.State.Status}}' postfiatd
  on sentry "docker inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}} {{.State.Status}}' postfiatd-sentry"
}
TRK=/var/cache/pft-imagescan/feeds/debian-tracker.json
# rss HOST -> check_feed of the INSTALLED binary on the live tracker: "maxrss_kb N rc R" (+ the tracker's size/sha)
rss() {
  on "$1" 'sed -n "/^check_feed() {/,/^}/p" /usr/local/bin/pft-imagescan > '"${SCR[$1]}"'/cf.sh
    sudo -n stat -c "tracker %s bytes" '"$TRK"'; sudo -n sha256sum '"$TRK"' | cut -c1-16
    sudo -n /usr/bin/time -f "maxrss_kb %M" bash -c "source '"${SCR[$1]}"'/cf.sh; check_feed debian-tracker '"$TRK"' \"Thu, 24 Dec 2026 20:41:39 GMT\" >/dev/null; echo rc \$?" 2>&1'
}
# scan HOST NAME -> --no-fetch scan of a fresh copy of the snapshot with the installed binary; prints both digests
scan() {
  on "$1" 'S='"${SCR[$1]}"'; sudo -n rm -rf $S/'"$2"' && sudo -n cp -a $S/snap $S/'"$2"' && sudo -n mkdir -p $S/tf-'"$2"' &&
    printf "HOST_LABEL='"$1"'\nCACHE_DIR=%s\nTEXTFILE_DIR=%s\n" $S/'"$2"' $S/tf-'"$2"' | sudo -n tee $S/'"$2"'.env >/dev/null &&
    sudo -n env PFT_IS_CONF=$S/'"$2"'.env pft-imagescan scan --no-fetch | tail -1; echo "scan rc ${PIPESTATUS[0]}"
    echo "findings_digest $(sudo -n jq -S "[.images[] | {ref, image_id, in_use, findings_sha256, counts}], .drift, .containers" $S/'"$2"'/last-scan.json | sha256sum | cut -c1-64)"
    echo "full_digest $(sudo -n jq -S "del(.generated_at)" $S/'"$2"'/last-scan.json | sha256sum | cut -c1-64)"'
}
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"; cd "$REPO" || exit 3
echo "feedmem rollout imagescan@$TO - $(date -u +%FT%TZ) - runner sha256 $(sha256sum "${BASH_SOURCE[0]}" | cut -c1-16)"
x "git cat-file -t $TO && git merge-base --is-ancestor $TO origin/main && echo ancestor-of-origin/main"
gate "$XRC" "TO is a pushed commit"
x "git show $TO:imagescan/pft-imagescan.sh | grep -c 'object_pairs_hook=Obj'"
[ "$XOUT" = 1 ]; gate $? "TO carries the bounded tracker check"
x "sudo -n pft-maint status | head -1"
grep -q 'no maintenance window' <<< "$XOUT" || { echo "a window is open - stopping"; exit 1; }
x "node_ids"; PRE_IDS="$XOUT"
[ "$(grep -c ' running$' <<< "$PRE_IDS")" = 2 ]; gate $? "both postfiatd containers running before"

echo "== B. before (installed binary)"
for h in sentry validator; do
  SCR[$h]="$(on "$h" 'mktemp -d "$HOME/.cache/t7e8e.XXXXXX"')" || exit 1
  x "on $h 'pft-imagescan version'"
  grep -q '^pft-imagescan 1\.1\.0 ' <<< "$XOUT"; gate $? "$h: 1.1.0 installed before"
  x "rss $h"; grep -q '^rc 0$' <<< "$XOUT"; gate $? "$h: old check_feed accepts the live tracker"
  x "on $h 'sudo -n cp -a /var/cache/pft-imagescan ${SCR[$h]}/snap && sudo -n du -sh ${SCR[$h]}/snap | cut -f1'"
  x "scan $h before"
  DIG[$h]="$(sed -n 's/^findings_digest //p' <<< "$XOUT")"; FULL[$h]="$(sed -n 's/^full_digest //p' <<< "$XOUT")"
  [ -n "${DIG[$h]}" ]; gate $? "$h: before scan digest recorded"
done

[ "${BEFORE_ONLY:-0}" = 1 ] && { echo "BEFORE_ONLY: nothing deployed. RESULT: $FAILS gate(s) failed"; exit 0; }
echo "== D. deploy"
sudo -n test -e "$NE" && HAD=1
{ [ "$HAD" = 0 ] || sudo -n cp -p "$NE" "$BK"; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' "$TT" | sudo -n tee "$NE" >/dev/null && sudo -n chmod 600 "$NE" && MADE=1
[ "$MADE" = 1 ] || exit 1
x "sudo -n pft-maint start --ttl 25m --reason 'pft-fleet sync imagescan 1.1.1 ($TASK)'"; [ "$XRC" = 0 ] && MSTART=1 || exit 1
sleep 70
x "on sentry 'sudo -n pft-maint active && echo active'"; [ "$XOUT" = active ] || { echo "window not on sentry"; exit 1; }
x "sudo -n pft-fleet sync --addon imagescan --to $TO"
x "sudo -n pft-fleet sync --addon imagescan --to $TO --apply --reason '$REASON'"; gate "$XRC" "fleet sync imagescan both hosts (integrity accepted in the same step)"
DEPLOY="$(date -u +%s)"
echo "== H. (inside the window) budget history cut at the deploy ($(date -u -d "@$DEPLOY" +%FT%TZ))"
for h in sentry validator; do
  x "on $h 'grep -n ^HISTORY_FROM= $BE'"
  x "on $h '{ grep -q ^HISTORY_FROM= $BE || echo HISTORY_FROM= | sudo -n tee -a $BE >/dev/null; } && sudo -n sed -i \"s/^HISTORY_FROM=.*/& pft-imagescan-heal.service=$DEPLOY pft-imagescan.service=$DEPLOY/\" $BE && grep -n ^HISTORY_FROM= $BE'"
  gate "$XRC" "$h: HISTORY_FROM extended"
  x "on $h 'sudo -n pft-integrity verify | grep -E \"^  \\[(WARN|FAIL)\\]|RESULT\"'"
  [ "$(grep -cE '^ +\[(WARN|FAIL)\]' <<< "$XOUT")" = "$(grep -cE '^ +\[WARN\] .*pft-budget\.env' <<< "$XOUT")" ]; gate $? "$h: only $BE changed"
  x "on $h 'sudo -n pft-integrity accept --reason \"$TASK: HISTORY_FROM for both imagescan units (1.1.1 deploy)\" | tail -1'"
done

restore

echo "== A. after (same snapshot, new binary)"
for h in sentry validator; do
  x "on $h 'pft-imagescan version'"; grep -q '^pft-imagescan 1\.1\.1 ' <<< "$XOUT"; gate $? "$h: 1.1.1 installed"
  x "scan $h after"
  [ "$(sed -n 's/^findings_digest //p' <<< "$XOUT")" = "${DIG[$h]}" ]; gate $? "$h: findings digest identical before/after"
  [ "$(sed -n 's/^full_digest //p' <<< "$XOUT")" = "${FULL[$h]}" ]; gate $? "$h: whole last-scan.json (minus generated_at) identical"
  x "on $h 'diff <(sudo -n jq -S \"del(.generated_at)\" ${SCR[$h]}/before/last-scan.json) <(sudo -n jq -S \"del(.generated_at)\" ${SCR[$h]}/after/last-scan.json) | wc -l'"
  [ "$XOUT" = 0 ]; gate $? "$h: diff empty"
  x "rss $h"; kb="$(sed -n 's/^maxrss_kb //p' <<< "$XOUT")"
  grep -q '^rc 0$' <<< "$XOUT" && [ -n "$kb" ] && [ $((kb * 1024)) -lt "$CAP" ]; gate $? "$h: new check_feed accepts the same tracker, peak < 384 MiB"
done

echo "== R. real units (one run each)"
for h in sentry validator; do
  for u in pft-imagescan-heal.service pft-imagescan.service; do
    x "on $h 'date -u +%FT%TZ; sudo -n systemctl start $u; echo start rc \$?; systemctl show -p Result --value $u; date -u +%FT%TZ'"
  done
done
sleep 10
for h in sentry validator; do
  x "on $h 'sudo -n sh -c \"cat /var/lib/pft-budget/samples.jsonl\" | jq -c \"select(.kind == \\\"final\\\" and (.unit == \\\"pft-imagescan-heal.service\\\" or .unit == \\\"pft-imagescan.service\\\") and .t_first >= $DEPLOY) | {unit, result, runtime_sec, peak_mib: (.peak_bytes / 1048576 | floor), peak_unrecl_mib: (.peak_unrecl_bytes / 1048576 | floor), oom_kills}\"'"
  [ "$(grep -c '"result":"success"' <<< "$XOUT")" = 2 ]; gate $? "$h: both units ran once, result success"
  hu="$(grep -F '"unit":"pft-imagescan-heal.service"' <<< "$XOUT" | sed -n 's/.*"peak_unrecl_mib":\([0-9]*\).*/\1/p')"
  su="$(grep -F '"unit":"pft-imagescan.service"' <<< "$XOUT" | sed -n 's/.*"peak_unrecl_mib":\([0-9]*\).*/\1/p')"
  [ -n "$hu" ] && [ "$hu" -lt 384 ]; gate $? "$h: heal (fetch only) unreclaimable peak ${hu:-?} MiB < 384 MiB (half the cap)"
  # the scan unit's peak is now set by the scan path (imagescan_lib's pruned tracker load, unchanged), not by fetch
  [ -n "$su" ] && [ "$su" -lt 520 ]; gate $? "$h: scan unreclaimable peak ${su:-?} MiB < 520 MiB (its 1.1.0 p50)"
  x "on $h 'sudo -n pft-budget report | grep -E \"^host|imagescan(-heal)?\\.service\"'"
  ! grep -qE 'imagescan(-heal)?\.service .* FAIL$' <<< "$XOUT"; gate $? "$h: no FAIL verdict for the imagescan units"
done

echo "== E. metrics, alert, host state"
x "on sentry 'sudo -n systemctl start pft-budget-collect.service; echo \$?'"
x "sudo -n systemctl start pft-budget-collect.service; sudo -n systemctl start pft-budget-pull@sentry.service; echo \$?"
sleep 90
x "curl -s http://127.0.0.1:9090/api/v1/query --data-urlencode 'query={__name__=~\"pft_budget_(projected_30d|peak_unrecl|cap)_bytes\",unit=\"pft-imagescan-heal.service\"}' | jq -r '.data.result[] | \"\(.metric.__name__) \(.metric.host) \(.value[1])\"' | sort"
x "curl -s http://127.0.0.1:9090/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname == \"PFTBudgetCapReached\") | \"\(.labels.host) \(.labels.unit) \(.state)\"'"
! grep -q 'pft-imagescan' <<< "$XOUT"; gate $? "PFTBudgetCapReached not active for any imagescan unit"
x "sudo -n pft-integrity verify | tail -1; on sentry 'sudo -n pft-integrity verify | tail -1'"
[ "$(grep -c 'RESULT: PASS' <<< "$XOUT")" = 2 ]; gate $? "integrity PASS both hosts"
x "sudo -n pft-fleet skew | grep -E 'imagescan|^RESULT|DIVERGED'; echo skew_rc=\${PIPESTATUS[0]}"
grep -q 'skew_rc=0' <<< "$XOUT"; gate $? "fleet skew rc 0"
x "node_ids"; [ "$XOUT" = "$PRE_IDS" ]; gate $? "postfiatd container IDs + StartedAt unchanged on both hosts"
x "curl -s -m 10 http://127.0.0.1:5005 -d '{\"method\":\"server_info\"}' | jq -r .result.info.server_state"
[ "$XOUT" = full ] || [ "$XOUT" = proposing ]; gate $? "validator server_state full"
sleep 20
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title'"
x "curl -s -m 15 'https://ntfy.sh/$OPS/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title' | wc -l"
[ "$XOUT" = 0 ]; gate $? "operator monitor topic: 0 messages since the run started"
x "curl -s -m 15 '$BRIDGE_URL/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title' | wc -l"
[ -n "$BRT" ] && [ "$XOUT" = 0 ]; gate $? "operator alert-bridge topic: 0 messages since the run started"
echo "RESULT: $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
