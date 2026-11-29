#!/usr/bin/env bash
# coverage-install-run.sh: recorded two-host deploy of the manifest-coverage fix (fleet/manifest.tsv pft-coredump row,
# pft-aptrust default OFFPKG_ALLOW + postfiat-healthcheck) through ../pft-fleet, inside ONE pft-maint window whose
# [MAINT] notices go to a throwaway topic. pft-fleet sync writes the sentry first, then the validator, for each add-on
# in the order fleet (pft-fleet reads its INSTALLED manifest), aptrust (its allowlist is a second manifest copy),
# coredump (now tracked). Then: aptrust audit exit 0 with 0 WARN on both hosts, live install-target inventory of both
# hosts covered (tests/test_manifest_coverage.py), fleet skew rc 0 with the coredump rows CURRENT, schedaudit/jobwatch
# clean, integrity PASS, postfiatd container IDs + StartedAt unchanged, and both operator topics (monitor + alert
# bridge) read back for 0 messages. Never touches postfiatd (no stop/restart/exec/image change).
#   TO=<pushed sha> [PREFLIGHT_ONLY=1] bash fleet/drill/coverage-install-run.sh 2>&1 | tee runlog     (validator)
set -uo pipefail
TO="${TO:?}"; REASON="task_730a540752b2c7bdbf8ed5270e46976a: fleet manifest coverage (pft-coredump rows, aptrust OFFPKG_ALLOW)"
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-coverage
INV='find /usr/local/bin /usr/local/sbin -mindepth 1 -maxdepth 1 -type f; find /etc/systemd/system -maxdepth 1 -type f \( -name "pft*" -o -name "postfiat*" \)'
TT="pft-drill-coverage-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
OPS="$(sudo -n sed -n 's/^NTFY_TOPIC=//p' /etc/postfiat-monitor.env | head -1)"
BRIDGE_URL="$(sed -n 's/^NTFY_URL=//p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null | tr -d '"' | head -1)"
BRT="${BRIDGE_URL##*/}"
since="$(date -u +%s)"; HAD=0; MADE=0; MSTART=0; FAILS=0
red() { sed -E "s#$TT#<throwaway-topic>#g; s#${OPS:-@@none@@}#<redacted>#g; s#${BRT:-@@none@@}#<redacted>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/home/[a-z0-9_-]+#~#g; s#$(id -un)#<user>#g"; }
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
gate() { if [ "$1" = 0 ]; then echo "GATE PASS $2"; else echo "GATE FAIL $2"; FAILS=$((FAILS + 1)); fi; }
stop_if_failed() { [ "$FAILS" = 0 ] || { echo "RESULT: stopped after a failed gate ($1) -> FAIL"; exit 1; }; }
R() { ssh -o BatchMode=yes relay "$@" </dev/null; }   # sentry (root login)
restore() {
  [ "$MSTART" = 1 ] && sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MSTART=0
  if [ "$MADE" = 1 ]; then if [ "$HAD" = 1 ]; then sudo -n mv -f "$BK" "$NE"; else sudo -n rm -f "$NE"; fi; MADE=0
    sudo -n systemctl start pft-keyescrow.service; fi
}
trap restore EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO" || exit 3
SCR="$(mktemp -d -p "$HOME/.cache" coverage-run.XXXXXX)"; chmod 755 "$SCR"
ids() { # "host id startedat" for both live node containers
  printf 'validator %s\n' "$(docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd)"
  printf 'sentry %s\n' "$(R "docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd-sentry")"
}
inv() { if [ "$1" = sentry ]; then R "$INV"; else sudo -n sh -c "$INV"; fi | LC_ALL=C sort; }   # install targets
alerts() { curl -s -m 10 http://127.0.0.1:9090/api/v1/alerts | jq -r '.data.alerts[] | "\(.state) \(.labels.alertname) \(.labels.host // "-") notify=\(.labels.notify // "-")"' | sort; }
only_quiet() { [ -n "$1" ] && ! grep -v -E '^firing PFTAlertPipelineWatchdog |notify=digest$' <<< "$1" | grep -q .; }
echo "fleet coverage install-run @$TO - $(date -u +%FT%TZ)"

# ---------- preflight (changes nothing) ----------
x "git cat-file -t $TO && git fetch -q origin && git merge-base --is-ancestor $TO origin/main && echo ancestor-of-origin/main && [ \"\$(git rev-parse HEAD)\" = $TO ] && git status --short -- fleet aptrust coredump | wc -l"
gate "$([ "$XRC" = 0 ] && [ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)" "TO is pushed, checked out and the tree is clean"
x "git show $TO:fleet/manifest.tsv | grep -c '^coredump '; git show $TO:aptrust/pft-aptrust.sh | grep -c '^OFFPKG_ALLOW=.*/usr/local/bin/postfiat-healthcheck\"'"
gate "$([ "$XOUT" = $'1\n1' ] && echo 0 || echo 1)" "TO has the coredump manifest row and the OFFPKG_ALLOW entry"
x "sudo -n pft-maint status | head -1"
grep -q 'no maintenance window' <<< "$XOUT"; gate $? "no pft-maint window open"
x "curl -s -m 10 http://127.0.0.1:9093/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'"
gate "$([ "$XOUT" = 0 ] && echo 0 || echo 1)" "no active Alertmanager silence"
x "alerts"
gate "$(only_quiet "$XOUT" && echo 0 || echo 1)" "Prometheus: only the watchdog and digest-only alerts (pending included)"
x "ids"
PRE_IDS="$XOUT"
gate "$([ "$(grep -cE '^(validator|sentry) [0-9a-f]{64} 20[0-9-]+T' <<< "$PRE_IDS")" = 2 ] && echo 0 || echo 1)" "both postfiatd container IDs + StartedAt read"
x "curl -s -m 10 http://127.0.0.1:5005 -d '{\"method\":\"server_info\"}' | jq -r .result.info.server_state"
gate "$([ "$XOUT" = full ] || [ "$XOUT" = proposing ]; echo $?)" "validator server_state full"
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'"
gate "$([ "$(grep -c 'RESULT: PASS' <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "integrity PASS both hosts"
echo "== before: the gap this run closes"
x "sudo -n pft-aptrust audit | grep -E '^WARN|^RESULT'; R 'pft-aptrust audit | grep -E \"^WARN|^RESULT\"'"
x "sudo -n pft-fleet skew | grep -E ' (fleet|aptrust|coredump) |^SUMMARY'"
stop_if_failed preflight
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "RESULT: preflight only, $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"; exit "$FAILS"; }

# ---------- window ----------
sudo -n test -e "$NE" && HAD=1
{ [ "$HAD" = 0 ] || sudo -n cp -p "$NE" "$BK"; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' "$TT" | sudo -n tee "$NE" >/dev/null && sudo -n chmod 600 "$NE" && MADE=1
[ "$MADE" = 1 ] || exit 1
x "sudo -n pft-maint start --ttl 30m --reason 'pft-fleet sync fleet/aptrust/coredump (task_730a)'"; [ "$XRC" = 0 ] && MSTART=1 || exit 1
sleep 70
x "R 'pft-maint active && echo active'"
gate "$([ "$XOUT" = active ] && echo 0 || echo 1)" "window active on the sentry"; stop_if_failed window

# ---------- files through ../fleet: fleet, aptrust, coredump (pft-fleet writes the sentry first) ----------
for a in fleet aptrust coredump; do
  x "sudo -n pft-fleet sync --addon $a --to $TO | tail -6"
  x "sudo -n pft-fleet sync --addon $a --to $TO --apply --reason '$REASON' | tail -8"; gate "$XRC" "fleet sync $a both hosts"
done
stop_if_failed "fleet sync"
x "sha256sum /usr/local/lib/pft-fleet/manifest.tsv /usr/local/lib/pft-aptrust/manifest.tsv /usr/local/bin/pft-aptrust /usr/local/bin/pft-coredump; R 'sha256sum /usr/local/lib/pft-aptrust/manifest.tsv /usr/local/bin/pft-aptrust /usr/local/bin/pft-coredump'"
M="$(git show "$TO:fleet/manifest.tsv" | sha256sum | cut -c1-64)"; A="$(git show "$TO:aptrust/pft-aptrust.sh" | sha256sum | cut -c1-64)"; C="$(git show "$TO:coredump/pft-coredump.sh" | sha256sum | cut -c1-64)"
echo "  TO bytes: manifest.tsv $M | pft-aptrust.sh $A | pft-coredump.sh $C"
gate "$([ "$(grep -c "^$M " <<< "$XOUT")" = 3 ] && [ "$(grep -c "^$A " <<< "$XOUT")" = 2 ] && [ "$(grep -c "^$C " <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "installed bytes = TO's bytes on both hosts (3 manifest copies, 2 aptrust, 2 coredump)"
restore

# ---------- after: aptrust clean, coverage complete, fleet/schedaudit/jobwatch/integrity clean ----------
for h in sentry validator; do
  if [ "$h" = sentry ]; then P=R; else P="sudo -n"; fi
  x "$P pft-aptrust audit | grep -E '^(WARN|FAIL)|^RESULT'; echo audit_rc=\${PIPESTATUS[0]}"
  gate "$(grep -q '^audit_rc=0$' <<< "$XOUT" && ! grep -qE '^(WARN|FAIL) ' <<< "$XOUT" && grep -q ' 0 warn, 0 fail -> exit 0' <<< "$XOUT" && echo 0 || echo 1)" "$h: pft-aptrust audit exit 0, 0 warn, 0 fail"
  x "inv $h > $SCR/inventory-$h.txt; wc -l < $SCR/inventory-$h.txt; python3 fleet/tests/test_manifest_coverage.py $h $SCR/inventory-$h.txt"
  gate "$([ "$XRC" = 0 ] && grep -q ", 0 uncovered$" <<< "$XOUT" && echo 0 || echo 1)" "$h: live install-target inventory fully covered (manifest + coverage.tsv)"
done
x "sudo -n systemctl start pft-aptrust.service; systemctl show -p Result --value pft-aptrust.service; R 'systemctl start pft-aptrust.service; systemctl show -p Result --value pft-aptrust.service'; sudo -n systemctl start pft-aptrust-pull.service; systemctl show -p Result --value pft-aptrust-pull.service; grep -h '^pft_aptrust_checks' /var/lib/pft-exporter/textfile/pft_aptrust_*.prom"
gate "$([ "$(grep -c '^success$' <<< "$XOUT")" = 3 ] && [ "$(grep -cE '^pft_aptrust_checks\{host="(validator|sentry)",result="(warn|fail)"\} 0$' <<< "$XOUT")" = 4 ] && echo 0 || echo 1)" "aptrust units + pull ran; textfiles show 0 warn/fail findings"
x "sudo -n pft-fleet skew | grep -E ' (fleet|aptrust|coredump) |DIVERGED|^SUMMARY'; echo skew_rc=\${PIPESTATUS[0]}"
gate "$(grep -q 'skew_rc=0' <<< "$XOUT" && [ "$(grep -cE '^(sentry|validator) +coredump +CURRENT' <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "fleet skew rc 0, coredump CURRENT on both hosts"
x "sudo -n pft-fleet skew --metrics >/dev/null; echo metrics_rc=\$?"
x "sudo -n pft-schedaudit audit | grep ^SUMMARY; R 'pft-schedaudit audit | grep ^SUMMARY'"
gate "$([ "$(grep -c 'unexpected_findings=0 new=0 removed=0' <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "schedaudit clean both hosts (no unexpected, new or removed entry)"
x "sudo -n pft-jobwatch collect; echo v_rc=\$?; R 'pft-jobwatch collect; echo s_rc=\$?'; grep -hE '^pft_jobwatch_job_(failed|disabled|missed)\{' /var/lib/pft-exporter/textfile/pft_jobwatch_*.prom | grep -vc ' 0$'"
gate "$(grep -q '^v_rc=0$' <<< "$XOUT" && grep -q '^s_rc=0$' <<< "$XOUT" && [ "$(tail -1 <<< "$XOUT")" = 0 ] && echo 0 || echo 1)" "jobwatch collect clean both hosts (no failed/disabled/missed job)"
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'"
gate "$([ "$(grep -c 'RESULT: PASS' <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "integrity PASS both hosts (pft-fleet sync accepted its own writes)"
x "sudo -n pft-apparmor audit --since 3600 | tail -1; sudo -n pft-seccomp audit | tail -1; R 'pft-apparmor audit --since 3600 | tail -1; pft-seccomp audit | tail -1'"
gate "$([ "$(grep -c 'RESULT: PASS' <<< "$XOUT")" = 4 ] && echo 0 || echo 1)" "container AppArmor + seccomp: no denials (both hosts)"

# ---------- postfiatd untouched, alerts quiet, operator topics quiet ----------
x "ids"
gate "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)" "postfiatd container IDs + StartedAt unchanged (both hosts)"
x "curl -s -m 10 http://127.0.0.1:5005 -d '{\"method\":\"server_info\"}' | jq -r .result.info.server_state"
gate "$([ "$XOUT" = full ] || [ "$XOUT" = proposing ]; echo $?)" "validator server_state full"
sleep 90
# a rule evaluation can lag a state change by one interval: poll (every 30 s, up to 5 min) until only quiet alerts remain
for _ in $(seq 10); do only_quiet "$(alerts)" && break; sleep 30; done
x "alerts"
gate "$(only_quiet "$XOUT" && echo 0 || echo 1)" "Prometheus after the run: only the watchdog and digest-only alerts (pending included)"
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title'"
x "curl -s -m 15 'https://ntfy.sh/$OPS/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title' | wc -l"
gate "$([ -n "$OPS" ] && [ "$XOUT" = 0 ] && echo 0 || echo 1)" "operator monitor topic: 0 messages since the run started"
x "curl -s -m 15 '$BRIDGE_URL/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title' | wc -l"
gate "$([ -n "$BRT" ] && [ "$XOUT" = 0 ] && echo 0 || echo 1)" "operator alert-bridge topic: 0 messages since the run started"
rm -rf "${SCR:?}"
echo "RESULT: $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
