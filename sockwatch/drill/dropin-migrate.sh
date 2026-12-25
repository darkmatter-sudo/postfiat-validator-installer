#!/usr/bin/env bash
# Recorded two-host migration for the allowlist drop-ins (task_94a2): the hand-added 'outbound tcp 19532 curl' line
# in /etc/pft-sockwatch.allow is replaced by the drop-in that 'pft-logship apply' installs. Per host (sentry first):
# pft-sockwatch at HEAD with install.sh, pft-logship at HEAD through its own apply path (run twice: the second run
# must leave the drop-in untouched), pft-integrity accepts only the expected items, the hand-added line is removed,
# then checks before/after a forced probe. Run from the live checkout at pushed main:
#   bash sockwatch/drill/dropin-migrate.sh 2>&1 | tee LOG
#   PREFLIGHT_ONLY=1 bash sockwatch/drill/dropin-migrate.sh   (step 0 only; changes nothing)
#   0. preflight (read-only): integrity PASS, nodes full, installed binaries = base (or HEAD on a rerun), main
#      allowlist state, no paging alert, node BEFORE snapshot, operator topics.
#   1. Alertmanager silence (sockwatch, logship, fleet, integrity, rulecheck; never the pipeline watchdog) + pft-maint
#      window whose target is a throwaway topic.
#   2. per host: install.sh, logship apply x2, integrity grade/accept/PASS, drop-in = 'logship plan' bytes, main
#      allowlist diff, check exit 0 findings=0 -> forced probe ('pft-logship check' exit 0) -> check exit 0
#      findings=0; held probe seen in the check's own ss output with findings=0; the same probe with ALLOW_D pointed at
#      an empty dir -> UNEXPECTED_OUTBOUND (live negative control); a run of the sandboxed unit, textfile findings 0.
#   3. validator pulls the sentry textfile, Prometheus findings 0, no PFTSockwatchDrift/PFTLogship alert, fleet CURRENT.
#   4. end: window closed, integrity PASS, AFTER = BEFORE (no node restart), both full, operator topics received nothing.
# Addresses print as <redacted-ip>, ports other than 22/2559/19532 as <port> (19532 is the subject of this run).
# shellcheck disable=SC2016 # remote command lines are single-quoted on purpose (they expand on the target)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
BASE_SHA=b1a5216728db1345e48607f89034761057b65a63     # card base: the installed (pre-fix) tools
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_94a28530
TT="pft-drill-swdrop-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g; s#/root/sw-dropin-probe\.[A-Za-z0-9]+#<probe-dir>#g; s#(<redacted-ip>):(22|2559|19532)\b#\1:@@\2#g; s#(<redacted-ip>|localhost):[0-9]{2,5}\b#\1:<port>#g; s#:@@#:#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-swdrop
SWAPPED=0; MAINT=0; HAD=0; MSTART=""; MEND=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SWA=/etc/pft-sockwatch.allow; DROP=/etc/pft-sockwatch.allow.d/pft-logship.allow
RD="pft-dropin-$SHORT"   # copy of sockwatch/ + logship/ at HEAD on the sentry
restore() { # end the window, put the real pft-maint target back, remove the copy on the sentry
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; MEND="$(sudo -n pft-maint end 2>&1)"; printf '%s\n' "$MEND" | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$NE.pre-swdrop \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/$RD" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() {
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
node_snap() { # node container id/StartedAt/RestartCount/status on both hosts
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
}
promq() { # QUERY VALUE: wait (<= 150 s) until Prometheus returns VALUE ("none" = no series) for QUERY
  local v="" i
  for i in $(seq 0 10 150); do
    v="$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$1" | jq -r '.data.result[0].value[1] // "none"')"
    [ "$v" = "$2" ] && break
    sleep 10
  done
  echo "prometheus $1 = $v (after ${i}s)"
}
# integrity items an install.sh + 'pft-logship apply' may change: the two tools (content), and the units they rewrite
# with the same bytes (mtime only). Anything else stops the run before accept.
INTEG_OK='\] (bin:pft-sockwatch +changed|sched:/usr/local/sbin/pft-logship +changed|unit:pft-(sockwatch|sockwatch-pull|logship-check|logship-vacuum|logship-dockerlog@)\.(service|timer) +changed  mtime$)'
integ_grade() { # integrity WARN/FAIL lines: only INTEG_OK items; the two tools must both be among them
  local bad
  bad="$(grep -E '\[(WARN|FAIL)\]' <<<"$1" | grep -cvE "$INTEG_OK")"
  [ "$bad" = 0 ] && grep -qE '\] bin:pft-sockwatch +changed' <<<"$1" && grep -qE '\] sched:/usr/local/sbin/pft-logship +changed' <<<"$1" && echo 0 || echo 1
}
which_build() { # INSTALLED BASE HEAD -> pre-fix | HEAD | other
  if [ "$1" = "$2" ]; then echo pre-fix; elif [ "$1" = "$3" ]; then echo HEAD; else echo other; fi
}
# the drop-in exactly as this commit renders it
WANT="$(PFT_LS_CONF=/nonexistent bash logship/pft-logship.sh plan 2>/dev/null | awk '/^== \/etc\/pft-sockwatch.allow.d\/pft-logship.allow$/ { on = 1; next } on && /^$/ { exit } on')"
WANT_SHA="$(printf '%s\n' "$WANT" | sha256sum | cut -c1-64)"

echo "sockwatch allow.d migration - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/install.sh logship/pft-logship.sh sockwatch/drill/dropin-probe.sh sockwatch/drill/dropin-migrate.sh"
echo "drop-in rendered by this commit ('logship plan'), sha256 $WANT_SHA:"; printf '%s\n' "$WANT" | sed 's/^/  | /'
check "rendered drop-in = comment lines + the one rule 'outbound tcp 19532 curl'" "$([ "$(grep -v '^#' <<<"$WANT")" = 'outbound tcp 19532 curl' ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before the change" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
for t in "sockwatch/pft-sockwatch.sh /usr/local/bin/pft-sockwatch" "logship/pft-logship.sh /usr/local/sbin/pft-logship"; do
  src="${t% *}"; dst="${t#* }"
  x "git show $BASE_SHA:$src | sha256sum | cut -c1-64; sudo -n sha256sum $dst | cut -c1-64; R 'sudo -n sha256sum $dst' | cut -c1-64; sha256sum < $src | cut -c1-64"
  b="$(sed -n 1p <<<"$XOUT")"; v="$(sed -n 2p <<<"$XOUT")"; s="$(sed -n 3p <<<"$XOUT")"; h="$(sed -n 4p <<<"$XOUT")"
  echo "installed $dst: validator $(which_build "$v" "$b" "$h"), sentry $(which_build "$s" "$b" "$h")"
  check "installed $dst is the base (pre-fix) or HEAD bytes on both hosts; HEAD differs from base" \
    "$({ [ "$v" = "$b" ] || [ "$v" = "$h" ]; } && { [ "$s" = "$b" ] || [ "$s" = "$h" ]; } && [ "$b" != "$h" ] && echo 0 || echo 1)"
done
x "sudo -n grep -cx 'outbound tcp 19532 curl' $SWA; R \"sudo -n grep -cx 'outbound tcp 19532 curl' $SWA\"; sudo -n test -e $DROP && echo drop-in || echo no-drop-in; R \"sudo -n test -e $DROP && echo drop-in || echo no-drop-in\""
echo "main allowlist hand-added line count (validator, sentry) and drop-in presence: $(tr '\n' ' ' <<<"$XOUT")"
check "state before: the hand-added line in the main allowlist (1 or 0 on a rerun) on both hosts" "$(grep -qE '^[01] [01] (no-drop-in|drop-in) (no-drop-in|drop-in) $' <<<"$(tr '\n' ' ' <<<"$XOUT")" && echo 0 || echo 1)"
x "sudo -n pft-sockwatch check --redact; R 'sudo -n pft-sockwatch check --redact'"
check "both hosts: check RESULT: OK findings=0 before the change" "$([ "$(grep -c '^RESULT: OK findings=0' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found, the throwaway topic is none of them" "$([ -s "$OPS" ] && ! grep -qxF "$TT" "$OPS" && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.page // \"\") == \"yes\")] | length'"
check "no paging alert pending or firing (besides the pipeline watchdog)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot: both nodes running" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change"; exit 0; }

echo; echo "== 1. silence (Prometheus still evaluates: pending/firing is graded below) + pft-maint window, throwaway target"
ends="$(date -u -d '+50 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK sockwatch allow.d migration $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTSockwatch.*|PFTLogship.*|PFTFleet.*|PFTIntegrity.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "sockwatch-dropin-migrate", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed for pft-maint" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK sockwatch allow.d migration'"
[ "$XRC" = 0 ] && MAINT=1
MSTART="$XOUT"
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
x "git archive $SHA sockwatch logship | R 'rm -rf ~/$RD && mkdir -m 700 ~/$RD && tar -x -C ~/$RD' && R 'ls ~/$RD'"
check "sentry has a copy of sockwatch/ + logship/ at $SHORT" "$XRC"

migrate_host() { # LABEL: validator (local, live checkout) | sentry (R, the copy)
  local h="$1" sw ls pr d1 d2
  # shellcheck disable=SC2088 # ~ expands on the sentry
  if [ "$h" = validator ]; then on() { eval "$1"; }; sw=sockwatch; ls=logship; pr=sockwatch/drill/dropin-probe.sh
  else on() { R "$1"; }; sw="~/$RD/sockwatch"; ls="~/$RD/logship"; pr="~/$RD/sockwatch/drill/dropin-probe.sh"; fi
  echo; echo "== 2.$h: install.sh, logship apply (x2), integrity, main allowlist, checks around a forced probe"
  x "on 'sudo -n bash $sw/install.sh --host $h'"
  check "$h: sockwatch install.sh exit 0, baseline kept, first check up 1" "$([ "$XRC" = 0 ] && grep -q 'baseline kept' <<<"$XOUT" && grep -q "pft_sockwatch_up{host=\"$h\"} 1" <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n bash $ls/pft-logship.sh apply'"
  check "$h: pft-logship apply exit 0, writes the drop-in" "$([ "$XRC" = 0 ] && grep -qx "+ write $DROP (644)" <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n stat -c \"%n %F %a %U:%G %.9Y\" ${DROP%/*} $DROP; sudo -n sha256sum $DROP | cut -c1-64'"
  d1="$(grep -E "^$DROP " <<<"$XOUT")"
  check "$h: allow.d directory 755 root:root, drop-in regular file 644 root:root, bytes = 'logship plan' of this commit" \
    "$(grep -qE "^${DROP%/*} directory 755 root:root " <<<"$XOUT" && grep -qE "^$DROP regular file 644 root:root " <<<"$XOUT" && grep -qx "$WANT_SHA" <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n bash $ls/pft-logship.sh apply' | grep -E 'pft-sockwatch|^applied'; on 'sudo -n stat -c \"%n %F %a %U:%G %.9Y\" $DROP'"
  d2="$(grep -E "^$DROP " <<<"$XOUT")"
  echo "drop-in before the 2nd apply: ${d1:-?}"; echo "drop-in after the 2nd apply:  ${d2:-?}"
  check "$h: 2nd apply leaves the drop-in untouched ('= unchanged', mode/owner/mtime_ns identical)" \
    "$(grep -qx "= $DROP unchanged" <<<"$XOUT" && [ -n "$d1" ] && [ "$d1" = "$d2" ] && echo 0 || echo 1)"
  x "on 'sudo -n pft-integrity verify' | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140"
  check "$h integrity: changed items = pft-sockwatch + pft-logship (content) and the units they rewrite (mtime only)" "$(integ_grade "$XOUT")"
  [ "$FAILS" = 0 ] || { echo "unexpected integrity item - stopping before accept (restore runs)"; exit 1; }
  x "on \"sudo -n pft-integrity accept --reason '$TASK: pft-sockwatch + pft-logship $SHORT (allow.d drop-in) via install.sh + logship apply'\" | tail -2; on 'sudo -n pft-integrity verify | tail -1'"
  check "$h: pft-integrity accept + verify PASS" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n bash $pr migrate-main'"
  check "$h: hand-added line removed from the main allowlist (diff above; 0 rule lines left, 644 root:root)" \
    "$([ "$XRC" = 0 ] && grep -qE '^migrated: 0 rule line\(s\) left; 644 root:root$|^no hand-added line' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n grep -c \"19532\" $SWA; sudo -n pft-integrity verify | tail -1'"
  check "$h: no 19532 line left in the main allowlist; integrity still PASS" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n pft-sockwatch check --redact; echo rc=\$?'"
  check "$h: check before the probe: RESULT: OK findings=0, exit 0, drop-in INFO line" \
    "$(grep -q '^RESULT: OK findings=0' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && grep -qx 'INFO allowlist drop-ins=1 (pft-logship.allow) in pft-sockwatch.allow.d' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n pft-logship check; echo rc=\$?'"
  check "$h: forced probe 'pft-logship check': mutual-TLS handshake ok, exit 0" "$(grep -q '^tls: mutual-TLS handshake with .* journal-remote ok' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n pft-sockwatch check --redact; echo rc=\$?'"
  check "$h: check after the probe: RESULT: OK findings=0, exit 0" "$(grep -q '^RESULT: OK findings=0' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n bash $pr scan'"
  check "$h: held probe row in the check's own ss output, RESULT: OK findings=0, exit 0" \
    "$(grep -qE '^SCAN attempts=[1-5] seen=[1-9][0-9]* rc=0$' <<<"$XOUT" && [ "$(grep -c '^  RESULT: OK findings=0' <<<"$XOUT")" = "$(grep -c '^attempt ' <<<"$XOUT")" ] && echo 0 || echo 1)"
  x "on 'sudo -n bash $pr scan-no-dropin'"
  check "$h: live control, ALLOW_D -> empty dir: the same probe row -> UNEXPECTED_OUTBOUND port=19532 proc=curl, exit 1" \
    "$(grep -qE '^SCAN attempts=[1-5] seen=[1-9][0-9]* rc=1$' <<<"$XOUT" && grep -qE '^  FINDING sw-[0-9a-f]{12} UNEXPECTED_OUTBOUND ns=host proto=tcp port=19532 proc=curl ' <<<"$XOUT" && echo 0 || echo 1)"
  x "on 'sudo -n systemctl start pft-sockwatch.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service; grep -E \"^pft_sockwatch_(up|findings)\\{\" $TF/pft_sockwatch_$h.prom'"
  check "$h unit run: Result=success, exit 0; textfile up 1, findings 0 x4" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ExecMainStatus=0' <<<"$XOUT" && grep -q "pft_sockwatch_up{host=\"$h\"} 1$" <<<"$XOUT" && [ "$(grep -c 'findings{.*} 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
}
migrate_host sentry
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
migrate_host validator
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }

echo; echo "== 3. both hosts: pull, Prometheus, alerts, fleet"
x "sudo -n systemctl start pft-sockwatch-pull.service; TZ=UTC systemctl show -p Result pft-sockwatch-pull.service"
check "validator pull of the sentry textfile: success" "$(grep -qx 'Result=success' <<<"$XOUT" && echo 0 || echo 1)"
x "promq 'sum(pft_sockwatch_findings)' 0; promq 'count(pft_sockwatch_up == 1)' 2"
check "Prometheus: sockwatch up on both hosts, findings 0" "$(grep -q 'findings) = 0 (after' <<<"$XOUT" && grep -q 'up == 1) = 2 (after' <<<"$XOUT" && echo 0 || echo 1)"
x "systemctl is-active pft-logship-check.timer; R 'systemctl is-active pft-logship-check.timer'; sudo -n systemctl start pft-logship-check.service; TZ=UTC systemctl show -p Result pft-logship-check.service"
check "logship check timers active on both hosts, a check unit run succeeds" "$([ "$(grep -cx active <<<"$XOUT")" = 2 ] && grep -qx 'Result=success' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-fleet skew 2>&1 | grep -E '^ *(validator|sentry) +(sockwatch|logship) '"
check "pft-fleet skew: sockwatch + logship CURRENT on both hosts" "$([ "$(grep -cE '^ *(validator|sentry) +(sockwatch|logship) +CURRENT' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"Sockwatch|Logship|Integrity|Fleet|RuleDead|TextfileStale|Rulecheck\")) | \"\\(.labels.alertname) \\(.labels.host // \"\") \\(.state)\"'; echo end"
check "no sockwatch/logship/integrity/fleet/rulecheck alert pending or firing" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "end " ] && echo 0 || echo 1)"

echo; echo "== 4. end the window, integrity, AFTER = BEFORE, nothing left, operator topics"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
check "pft-maint start and end: spooled for the digest, nothing pushed" "$(grep -q 'spooled for the next daily digest, nothing sent' <<<"$MSTART" && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MEND" && echo 0 || echo 1)"
if [ -n "$SIL" ]; then curl -s --max-time 10 -X DELETE "$AM/api/v2/silence/$SIL" >/dev/null; fi
x "curl -s $AM/api/v2/silence/$SIL | jq -r .status.state"
check "Alertmanager silence expired" "$([ "$(tail -1 <<<"$XOUT")" = expired ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount identical to BEFORE on both hosts (no restart)" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the run" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "R 'ls -d ~/pft-dropin-* 2>/dev/null | wc -l'; sudo -n sh -c 'ls -d /root/sw-dropin-probe.* 2>/dev/null | wc -l'; R \"sudo -n sh -c 'ls -d /root/sw-dropin-probe.* 2>/dev/null | wc -l'\""
check "no copy on the sentry, no probe dir left on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "dropin-migrate done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
