#!/usr/bin/env bash
# rpcbudget caller fix on the validator: install the histarchive follower unit at COMMIT
# (`--poll 3`) through pft-fleet (backup, gate, rollback, integrity accept) inside a
# validator-only pft-maint window, restart only pft-histarchive (never postfiatd), check
# that the follower runs with the new flag and keeps archiving, then re-baseline
# schedaudit and end the window. Prints CHECK lines and ends with fails=N.
# VERIFY_ONLY=1 runs only the read-only checks (no window, no sync, no restart, no accept).
# usage: sudo [VERIFY_ONLY=1] apply-fix.sh COMMIT TASK_ID
set -uo pipefail
commit=${1:?commit}; task=${2:?task id}
for t in pft-fleet pft-maint pft-integrity pft-schedaudit pft-histarchive postfiat-health systemctl jq; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[[ $(id -u) -eq 0 ]] || { echo "run as root" >&2; exit 2; }
fails=0
check() { local name=$1; shift; if "$@"; then echo "CHECK PASS $name"; else echo "CHECK FAIL $name"; fails=$((fails + 1)); fi; }
log() { echo "$(date -u +%FT%TZ) $*"; }
last_archived() { pft-histarchive status 2>/dev/null | jq -r '.status.last // empty'; }
# capture first, then grep: `cmd | grep -q` under pipefail fails when grep exits early (SIGPIPE)
full() { local out; out=$(postfiat-health 2>/dev/null); grep -q 'server_state: full' <<<"$out"; }

log "FIX_START commit=$commit task=$task"
check node-full-before full
check integrity-pass-before pft-integrity verify >/dev/null
log "histarchive ExecStart before: $(systemctl show -p ExecStart --value pft-histarchive.service | grep -oE 'follow [^;]*' | head -1)"
before=$(last_archived); log "archive last ledger before: ${before:-?}"
if [[ ${VERIFY_ONLY:-0} == 1 ]]; then
  log "VERIFY_ONLY: read-only checks of the installed fix"
  check follower-active systemctl is-active -q pft-histarchive.service
  check follower-has-poll-3 bash -c "systemctl show -p ExecStart --value pft-histarchive.service | grep -q -- '--poll 3 '"
  check unit-matches-commit bash -c "git -C '$(dirname "$0")/..' show '$commit:histarchive/systemd/pft-histarchive.service' | cmp -s - /etc/systemd/system/pft-histarchive.service"
  sleep 30
  after=$(last_archived); log "archive last ledger 30 s later: ${after:-?}"
  check follower-advanced test "${after:-0}" -gt "${before:-0}"
  check schedaudit-clean bash -c "pft-schedaudit audit 2>&1 | grep '^SUMMARY' | grep -q 'unexpected_findings=0 new=0 removed=0'"
  check integrity-pass-after bash -c "pft-integrity verify | grep -q 'RESULT: PASS'"
else
  pft-maint start --ttl 20m --reason "$task: histarchive follower --poll 3 (pft-fleet sync)" --no-sentry
  pft-fleet sync --addon histarchive --to "$commit" --hosts validator --apply --reason "$task: --poll 3"; rc=$?
  check fleet-sync-rc0 test "$rc" -eq 0
  systemctl restart pft-histarchive.service
  sleep 5
  check follower-active systemctl is-active -q pft-histarchive.service
  check follower-has-poll-3 bash -c "systemctl show -p ExecStart --value pft-histarchive.service | grep -q -- '--poll 3 '"
  sleep 60
  after=$(last_archived); log "archive last ledger 65 s after restart: ${after:-?}"
  check follower-advanced test "${after:-0}" -gt "${before:-0}"
  sa=$(pft-schedaudit audit 2>&1 | grep '^SUMMARY'); log "schedaudit before accept: $sa"
  pft-schedaudit accept --reason "$task: histarchive follower --poll 3 ($commit)" | tail -1
  check schedaudit-clean bash -c "pft-schedaudit audit 2>&1 | grep '^SUMMARY' | grep -q 'unexpected_findings=0 new=0 removed=0'"
  check integrity-pass-after bash -c "pft-integrity verify | grep -q 'RESULT: PASS'"
  pft-maint end --reason "$task: histarchive --poll 3 done"
fi
check node-full-after full
check fleet-histarchive-current bash -c "pft-fleet skew 2>/dev/null | grep -E '^histarchive|histarchive ' | grep -qv -E 'BEHIND|MODIFIED|MISSING|DIVERGED'"
log "FIX_END fails=$fails"
[[ $fails -eq 0 ]]
