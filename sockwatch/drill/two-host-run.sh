#!/usr/bin/env bash
# Recorded two-host install + drill of pft-sockwatch (task_7bed). Run from the live checkout at pushed main:
#   bash sockwatch/drill/two-host-run.sh 2>&1 | tee LOG
#   PREFLIGHT_ONLY=1 bash sockwatch/drill/two-host-run.sh   (step 0 only; changes nothing; any branch)
#   0. preflight (read-only): pft-integrity PASS, nodes full, installed or not (a rerun purges first), HEAD has the manifest/rule/rulecheck
#      lines, tools, the pull's ssh, operator topics (counted, never printed), alert state, node BEFORE snapshot.
#   1. rollout silence (sockwatch, rulecheck, fleet, aptrust, schedaudit, jobwatch; never the pipeline watchdog).
#   2. pft-fleet sync (manifest, sockwatch, aptrust's allowlist copy).
#   3. install: sentry, validator (+ PULL_SSH, --pull, the validator's `outbound tcp 22 ssh` allowlist line).
#   4. clean uninstall: --uninstall --purge + --verify-uninstalled on both hosts, then reinstall; check exit 0.
#   5. real-finding review: the recorded baselines (scopes only) against pft-fwaudit's declared policy.
#   6. drill, sentry then validator, alerts to a THROWAWAY topic ([DRILL] prefix): loopback listener (NEW_LISTENER),
#      accepted by snapshot; the same listener on 0.0.0.0 (WIDENED_BIND) + a second 0.0.0.0 listener (NEW_LISTENER)
#      + a connection from sw-drill to the host's own primary address on the second port (UNEXPECTED_OUTBOUND: a
#      non-loopback remote, local port not a listener; it never leaves the host); all stopped (GONE_LISTENER); every step's textfile
#      and Prometheus value; then the pre-drill baseline and env restored byte-identical and check exit 0.
#   7. throwaway topic read-back (6 [DRILL] pushes, port-redacted bodies).
#   8. Prometheus rule loaded; schedaudit/jobwatch/integrity accept on both hosts; fleet skew; rulecheck.
#   9. AFTER = BEFORE node snapshot, silence left to run out, operator topics received nothing.
# Drill listeners are a python3 symlink named sw-drill (ss shows that comm) on a random high port, printed as
# <drill-port>; checks run with --redact (ports other than 22/2559 print as <port>), and red() prints every
# ADDRESS:PORT other than :22/:2559 as <redacted-ip>:<port> (card: no ports beyond 22/2559). No node restart, no firewall
# or SSH change.
# shellcheck disable=SC2016 # remote command lines are single-quoted on purpose (they expand on the target)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_7bed73bc
TT="pft-drill-sw-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
pick_port() { local p; while :; do p=$((40000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 9000)); ss -Hltn "sport = :$p" | grep -q . || R "ss -Hltn 'sport = :$p' | grep -q ." || { echo "$p"; return; }; done; }
DP="$(pick_port)"; DP2="$(pick_port)"; [ "$DP2" != "$DP" ] || DP2=$((DP + 1))
OWN_IP_CMD="ip -4 route get 192.0.2.1 | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p'"   # route lookup only, nothing sent
V_IP="$(bash -c "$OWN_IP_CMD")"; S_IP="$(R "$OWN_IP_CMD")"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b$DP2\b#<drill-port-2>#g; s#\b$DP\b#<drill-port>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g; s#(<redacted-ip>):(22|2559)\b#\1:@@\2#g; s#(<redacted-ip>|localhost):[0-9]{2,5}\b#\1:<port>#g; s#:@@#:#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
on() { # HOST CMD: run CMD on the validator (here) or the sentry (relay)
  if [ "$1" = validator ]; then bash -c "$2"; else R "bash -c $(printf %q "$2")"; fi
}
SIL=""
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-sockwatch
SWAPPED=0; MAINT=0; HAD=0; MSTART=""; MEND=""
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
DRILL_HOSTS=""
SWB=/var/lib/pft-sockwatch/baseline.json; SWE=/etc/pft-sockwatch.env
restore() { # end the window, put the real pft-maint target back, stop drill processes, put back a pre-drill
  # baseline/env left by an interrupted drill
  local h
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; MEND="$(sudo -n pft-maint end 2>&1)"; printf '%s\n' "$MEND" | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  for h in sentry validator; do
    on "$h" "pkill -f \"^\$HOME/.cache/sw-drill-bin/sw-drill \" 2>/dev/null; rm -rf ~/.cache/sw-drill-bin" || true
    on "$h" "sudo -n bash -c 'for f in $SWB $SWE; do [ -e \$f.pre-drill ] && mv -f \$f.pre-drill \$f; done; true'" || true
  done
  R "rm -rf ~/pft-sockwatch-$SHORT" || true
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
tfv() { # HOST: the findings/up samples of the host's own textfile (on that host)
  on "$1" "grep -E '^pft_sockwatch_(up|findings)\\{' $TF/pft_sockwatch_$1.prom"
}
promv() { # HOST CLASS VALUE: wait (<= 150 s) until Prometheus has pft_sockwatch_findings{host,class} == VALUE
  local q="pft_sockwatch_findings{host=\"$1\",class=\"$2\"}" v="" i
  for i in $(seq 0 10 150); do
    v="$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode "query=$q" | jq -r '.data.result[0].value[1] // "none"')"
    [ "$v" = "$3" ] && break
    [ "$1" = sentry ] && sudo -n systemctl start pft-sockwatch-pull.service
    sleep 10
  done
  echo "prometheus $q = $v (after ${i}s)"
}
echo "sockwatch two-host install + drill - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi
if [ -z "$V_IP" ] || [ -z "$S_IP" ]; then echo "own addresses unknown - stopping"; exit 3; fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/install.sh sockwatch/pft-sockwatch.allow.example sockwatch/systemd/* sockwatch/drill/two-host-run.sh alerts/sockwatch.rules.yml alerts/sockwatch.tests.yml fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "ls /usr/local/bin/pft-sockwatch /etc/pft-sockwatch.env /var/lib/pft-sockwatch 2>&1; R 'ls /usr/local/bin/pft-sockwatch /etc/pft-sockwatch.env /var/lib/pft-sockwatch 2>&1'"
INSTALLED="$([ "$(grep -c 'No such file' <<<"$XOUT")" = 6 ] && echo no || echo yes)"
echo "already installed (a rerun): $INSTALLED"
x "grep -c '^sockwatch ' fleet/manifest.tsv; grep -c sockwatch.rules.yml alerts/prometheus.yml; grep -c pft_sockwatch rulecheck/pft-rulecheck.conf.example; grep -c pft_sockwatch rulecheck/pft-rulecheck.sentry.conf.example"
check "HEAD lists 5 sockwatch manifest lines, the rule file and 3 + 2 rulecheck lines" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "5 1 3 2 " ] && echo 0 || echo 1)"
x "for c in ss jq nsenter docker sha256sum python3 curl; do command -v \$c; done | wc -l; R 'for c in ss jq nsenter docker sha256sum python3 curl; do command -v \$c; done | wc -l'; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf; R 'sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf'"
check "ss jq nsenter docker sha256sum python3 curl and a pft-rulecheck conf on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "7 7 rc-conf rc-conf " ] && echo 0 || echo 1)"
pull_probe() {
  sudo -n grep -c '^PULL_SSH=' /etc/pft-statewatch.env
  sudo -n bash -c 'c="$(sed -n "s/^PULL_SSH=//p" /etc/pft-statewatch.env | tr -d "\"")"; [ -n "$c" ] && $c true' >/dev/null 2>&1 && echo pull-ssh-ok
}
x "pull_probe"
check "the pull's ssh command (pft-statewatch's PULL_SSH) reaches the sentry when run as root" "$(grep -qx 1 <<<"$XOUT" && grep -qx pull-ssh-ok <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
check "the throwaway topic is none of them" "$(grep -qxF "$TT" "$OPS" && echo 1 || echo 0)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.state == \"firing\" and .labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.page // \"\") == \"yes\")] | length'"
check "no paging alert firing (besides the pipeline watchdog)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot: both nodes running" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (new files/timers seen by rulecheck/fleet/aptrust/schedaudit/jobwatch; sockwatch itself; not the watchdog)"
ends="$(date -u -d '+90 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK sockwatch rollout + drill $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTSockwatch.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTIntegrity.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "sockwatch-drill", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"

echo; echo "== 1b. pft-maint window (script pushers stay quiet); its target is a throwaway topic for the run (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed for pft-maint" "$XRC"
x "sudo -n pft-maint start --ttl 80m --reason '$TASK sockwatch install + drill'"
[ "$XRC" = 0 ] && MAINT=1
MSTART="$XOUT"
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

if [ "$INSTALLED" = yes ]; then
  echo; echo "== 1c. rerun: remove the earlier install on both hosts first (--uninstall --purge), so this run starts clean"
  x "git archive $SHA sockwatch | R 'rm -rf ~/pft-sockwatch-$SHORT && mkdir -m 700 ~/pft-sockwatch-$SHORT && tar -x -C ~/pft-sockwatch-$SHORT' && R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --uninstall --purge'; sudo -n bash sockwatch/install.sh --uninstall --purge"
  check "earlier install removed on both hosts" "$XRC"
fi

echo; echo "== 2. pft-fleet: manifest, sockwatch, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK sockwatch manifest lines'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon sockwatch --to $SHA --apply --reason '$TASK sockwatch $SHORT first install'"
check "sockwatch sync exit 0 (files written + integrity accepted by pft-fleet)" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += sockwatch rows'"
check "aptrust sync exit 0" "$XRC"
x "sha256sum sockwatch/pft-sockwatch.sh sockwatch/systemd/pft-sockwatch.service sockwatch/systemd/pft-sockwatch.timer | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-sockwatch /etc/systemd/system/pft-sockwatch.service /etc/systemd/system/pft-sockwatch.timer | cut -c1-64; R 'sha256sum /usr/local/bin/pft-sockwatch /etc/systemd/system/pft-sockwatch.service /etc/systemd/system/pft-sockwatch.timer | cut -c1-64'"
check "installed script + units = repo bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 3 ] && echo 0 || echo 1)"

install_sentry() {
  x "git archive $SHA sockwatch | R 'rm -rf ~/pft-sockwatch-$SHORT && mkdir -m 700 ~/pft-sockwatch-$SHORT && tar -x -C ~/pft-sockwatch-$SHORT'"
  x "R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --host sentry'"
  check "sentry install exit 0, baseline recorded, first check up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q '^snapshot: written' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'enabled pft-sockwatch.timer' <<<"$XOUT" && echo 0 || echo 1)"
}
install_validator() {
  x "sudo -n bash sockwatch/install.sh --host validator"
  check "validator install exit 0, baseline recorded, first check up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q '^snapshot: written' <<<"$XOUT" && grep -q 'pft_sockwatch_up{host="validator"} 1' <<<"$XOUT" && grep -q 'enabled pft-sockwatch.timer' <<<"$XOUT" && echo 0 || echo 1)"
  x "sudo -n bash -c 'grep -q \"^PULL_SSH=\" $SWE || grep \"^PULL_SSH=\" /etc/pft-statewatch.env >> $SWE; grep -c \"^PULL_SSH=\" $SWE; stat -c \"%a %U\" $SWE'"
  check "validator conf: one PULL_SSH (copied, not printed), root-owned 600" "$(grep -qx 1 <<<"$XOUT" && grep -qx '600 root' <<<"$XOUT" && echo 0 || echo 1)"
  x "sudo -n bash sockwatch/install.sh --pull"
  check "validator --pull exit 0, pulled sentry textfile has up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_sockwatch_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'pft-sockwatch-pull.timer copies' <<<"$XOUT" && echo 0 || echo 1)"
  # the validator's pull timers (fwaudit, journalcap, sockwatch, ...) ssh to the sentry every few minutes
  x "sudo -n sed -i 's/^#outbound tcp 22 ssh\$/outbound tcp 22 ssh/' /etc/pft-sockwatch.allow; sudo -n grep -c '^outbound tcp 22 ssh\$' /etc/pft-sockwatch.allow; stat -c '%a %U' /etc/pft-sockwatch.allow"
  check "validator allowlist: pull-timer ssh enabled, root-owned 644" "$(grep -qx 1 <<<"$XOUT" && grep -qx '644 root' <<<"$XOUT" && echo 0 || echo 1)"
}
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 3. install: sentry, then validator (+ pull)"
install_sentry
install_validator

[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
echo; echo "== 4. clean uninstall (--purge) and verification on both hosts, then reinstall"
# a check started by the timer may still be running when --uninstall runs (run 03: the sentry's :33 check rewrote its
# textfile after --purge); start one on purpose right before uninstalling, on both hosts
x "R 'sudo -n systemctl start --no-block pft-sockwatch.service; sleep 0.3; systemctl is-active pft-sockwatch.service'; sudo -n systemctl start --no-block pft-sockwatch.service; sleep 0.3; systemctl is-active pft-sockwatch.service"
x "R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --uninstall --purge && sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --verify-uninstalled'"
check "sentry: uninstall --purge exit 0, verify-uninstalled: 0 artefacts left" "$([ "$XRC" = 0 ] && grep -q 'verify-uninstalled: 0 artefact(s) left' <<<"$XOUT" && ! grep -q '^LEFT' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash sockwatch/install.sh --uninstall --purge && sudo -n bash sockwatch/install.sh --verify-uninstalled"
check "validator: uninstall --purge exit 0, verify-uninstalled: 0 artefacts left (incl. pull units and the pulled textfile)" "$([ "$XRC" = 0 ] && grep -q 'verify-uninstalled: 0 artefact(s) left' <<<"$XOUT" && ! grep -q '^LEFT' <<<"$XOUT" && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'pft-sockwatch*' | wc -l; R \"systemctl list-units --all --no-legend 'pft-sockwatch*' | wc -l\"; sudo -n grep -c pft_sockwatch /etc/pft-rulecheck.conf; R 'sudo -n grep -c pft_sockwatch /etc/pft-rulecheck.conf'"
check "no pft-sockwatch unit loaded and no rulecheck line on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 0 " ] && echo 0 || echo 1)"
x "R 'sudo -n bash ~/pft-sockwatch-$SHORT/sockwatch/install.sh --verify-uninstalled >/dev/null; echo rc=\$?'; sudo -n touch /etc/pft-sockwatch.allow; sudo -n bash sockwatch/install.sh --verify-uninstalled | grep LEFT; echo rc=\${PIPESTATUS[0]}; sudo -n rm -f /etc/pft-sockwatch.allow"
check "control: verify-uninstalled exits 1 and names a leftover (allowlist recreated by hand, then removed)" "$(grep -qx 'rc=0' <<<"$(head -1 <<<"$XOUT")" && grep -q '^LEFT    /etc/pft-sockwatch.allow' <<<"$XOUT" && grep -qx 'rc=1' <<<"$(tail -1 <<<"$XOUT")" && echo 0 || echo 1)"
install_sentry
install_validator
x "sudo -n pft-sockwatch check --redact; echo rc=\$?; R 'sudo -n pft-sockwatch check --redact; echo rc=\$?'"
check "check after reinstall: exit 0 on both hosts" "$([ "$(grep -c '^rc=0$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 5. real-finding review: recorded baselines (scope only) vs pft-fwaudit's declared inbound policy"
summ='sudo -n jq -r "[.listeners[] | \"\(.ns) \(.proto) \(.scope) \(.proc) \(if .port == 22 or .port == 2559 then .port else \"<port>\" end)\"] | group_by(.) | map(\"\(length)x \(.[0])\") | .[]" /var/lib/pft-sockwatch/baseline.json; sudo -n jq -r "\"outbound classes: \(.outbound | length)\"" /var/lib/pft-sockwatch/baseline.json'
x "echo '-- validator'; $summ; echo '-- sentry'; R $(printf %q "$summ")"
x "sudo -n pft-fwaudit audit | grep -E '^RESULT|\\[(FAIL|WARN)\\]'; R 'sudo -n pft-fwaudit audit' | grep -E '^RESULT|\\[(FAIL|WARN)\\]'"
check "every non-loopback listener is declared: pft-fwaudit PASS (0 FAIL, 0 WARN) on both hosts" "$([ "$(grep -c '^RESULT: PASS' <<<"$XOUT")" = 2 ] && ! grep -qE '\[(FAIL|WARN)\]' <<<"$XOUT" && echo 0 || echo 1)"

drill() { # HOST PEER_IP
  local h="$1" ip="$2" b0 e0 py
  echo; echo "== 6.$h drill on the $h (throwaway topic, [DRILL] prefix)"
  py='import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
if sys.argv[1] == "connect": s.connect((sys.argv[2], int(sys.argv[3])))
else: s.bind((sys.argv[2], int(sys.argv[3]))); s.listen()
time.sleep(int(sys.argv[4]))'
  start() { # MODE ADDR PORT SECONDS
    # setsid -f: the listener is forked into its own session before this (ssh) session ends; a plain `... &`
    # list is hung up with the session before it gets that far (run 01)
    on "$h" "mkdir -p ~/.cache/sw-drill-bin && ln -sf \"\$(command -v python3)\" ~/.cache/sw-drill-bin/sw-drill && setsid -f ~/.cache/sw-drill-bin/sw-drill -c $(printf %q "$py") $1 $2 $3 $4 </dev/null >/dev/null 2>&1; sleep 1.5"
  }
  started() { on "$h" "pgrep -fc \"^\$HOME/.cache/sw-drill-bin/sw-drill \" || true"; }
  stop() { on "$h" "pkill -f \"^\$HOME/.cache/sw-drill-bin/sw-drill \"; sleep 1; pgrep -fc \"^\$HOME/.cache/sw-drill-bin/sw-drill \" || true"; }
  CK="sudo -n pft-sockwatch check --redact --textfile --notify; echo rc=\$?"
  x "on $h \"sudo -n cp -p $SWB $SWB.pre-drill && sudo -n cp -p $SWE $SWE.pre-drill && sudo -n sha256sum $SWB $SWE | cut -c1-64 && printf 'NOTIFY_TOPIC=%s\nNOTIFY_PREFIX=[DRILL]\n' $TT | sudo -n tee -a $SWE >/dev/null && sudo -n grep -c '^NOTIFY_' $SWE\""
  b0="$(sed -n 1p <<<"$XOUT")"; e0="$(sed -n 2p <<<"$XOUT")"
  check "$h: baseline + env saved, throwaway topic set (2 NOTIFY_ lines)" "$([ "$XRC" = 0 ] && [ "$(tail -1 <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  x "on $h $(printf %q "$CK")"
  check "$h: clean before the drill: exit 0, nothing pushed" "$(grep -qx 'rc=0' <<<"$XOUT" && ! grep -q 'notify: sent' <<<"$XOUT" && echo 0 || echo 1)"

  echo "-- a. loopback listener 127.0.0.1:<drill-port>"
  start listen 127.0.0.1 "$DP" 600
  x "started"
  check "$h: 1 sw-drill process running" "$([ "$(tail -1 <<<"$XOUT")" = 1 ] && echo 0 || echo 1)"
  x "on $h $(printf %q "$CK")"
  check "$h: NEW_LISTENER sw-drill none->loopback, exit 1, pushed" "$(grep -qE '^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=host proto=tcp port=<port> proc=sw-drill scope=none->loopback$' <<<"$XOUT" && grep -q '^RESULT: DRIFT findings=1 (new 1 widened 0 gone 0 outbound 0)' <<<"$XOUT" && grep -qx 'rc=1' <<<"$XOUT" && grep -q 'notify: sent "\[DRILL\] sockwatch '"$h"': 1 drift finding(s)"' <<<"$XOUT" && echo 0 || echo 1)"
  x "tfv $h"
  check "$h: textfile NEW_LISTENER 1, other classes 0, up 1" "$(grep -q 'class="NEW_LISTENER"} 1$' <<<"$XOUT" && [ "$(grep -c '} 0$' <<<"$XOUT")" = 3 ] && grep -q 'up{host="'"$h"'"} 1$' <<<"$XOUT" && echo 0 || echo 1)"
  x "promv $h NEW_LISTENER 1"
  check "$h: Prometheus sees NEW_LISTENER 1" "$(grep -q '= 1 (after' <<<"$XOUT" && echo 0 || echo 1)"
  x "on $h 'sudo -n pft-sockwatch snapshot; sudo -n pft-sockwatch check --redact --textfile; echo rc=\$?'"
  check "$h: snapshot accepts it (written), check exit 0" "$(grep -q '^snapshot: written' <<<"$XOUT" && grep -qx 'rc=0' <<<"$XOUT" && echo 0 || echo 1)"

  echo "-- b. same listener widened to 0.0.0.0, a second 0.0.0.0 listener, sw-drill connecting to it via the host's own primary address"
  stop >/dev/null
  start listen 0.0.0.0 "$DP" 600
  start listen 0.0.0.0 "$DP2" 600
  start connect "$ip" "$DP2" 600
  x "started"
  check "$h: 3 sw-drill processes running" "$([ "$(tail -1 <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
  x "on $h $(printf %q "$CK")"
  check "$h: WIDENED_BIND loopback->wildcard + NEW_LISTENER none->wildcard + UNEXPECTED_OUTBOUND, exit 1, pushed" "$(grep -qE '^FINDING sw-[0-9a-f]{12} WIDENED_BIND ns=host proto=tcp port=<port> proc=sw-drill scope=loopback->wildcard$' <<<"$XOUT" && grep -qE '^FINDING sw-[0-9a-f]{12} NEW_LISTENER ns=host proto=tcp port=<port> proc=sw-drill scope=none->wildcard$' <<<"$XOUT" && grep -qE '^FINDING sw-[0-9a-f]{12} UNEXPECTED_OUTBOUND ns=host proto=tcp port=<port> proc=sw-drill scope=none->remote$' <<<"$XOUT" && grep -q '^RESULT: DRIFT findings=3 (new 1 widened 1 gone 0 outbound 1)' <<<"$XOUT" && grep -qx 'rc=1' <<<"$XOUT" && grep -q 'notify: sent "\[DRILL\] sockwatch '"$h"': 3 drift finding(s)"' <<<"$XOUT" && echo 0 || echo 1)"
  x "tfv $h"
  check "$h: textfile NEW_LISTENER 1, WIDENED_BIND 1, UNEXPECTED_OUTBOUND 1, GONE_LISTENER 0" "$(grep -q 'NEW_LISTENER"} 1$' <<<"$XOUT" && grep -q 'WIDENED_BIND"} 1$' <<<"$XOUT" && grep -q 'UNEXPECTED_OUTBOUND"} 1$' <<<"$XOUT" && grep -q 'GONE_LISTENER"} 0$' <<<"$XOUT" && echo 0 || echo 1)"
  x "promv $h WIDENED_BIND 1; promv $h UNEXPECTED_OUTBOUND 1"
  check "$h: Prometheus sees WIDENED_BIND 1 and UNEXPECTED_OUTBOUND 1" "$([ "$(grep -c '= 1 (after' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

  echo "-- c. everything stopped"
  x "stop"
  check "$h: no sw-drill process left" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
  x "on $h $(printf %q "$CK")"
  check "$h: GONE_LISTENER loopback->none (the accepted listener), exit 1, pushed" "$(grep -qE '^FINDING sw-[0-9a-f]{12} GONE_LISTENER ns=host proto=tcp port=<port> proc=sw-drill scope=loopback->none$' <<<"$XOUT" && grep -q '^RESULT: DRIFT findings=1 (new 0 widened 0 gone 1 outbound 0)' <<<"$XOUT" && grep -qx 'rc=1' <<<"$XOUT" && grep -q 'notify: sent' <<<"$XOUT" && echo 0 || echo 1)"
  x "promv $h GONE_LISTENER 1"
  check "$h: Prometheus sees GONE_LISTENER 1" "$(grep -q '= 1 (after' <<<"$XOUT" && echo 0 || echo 1)"

  echo "-- d. cleanup: pre-drill baseline and env back byte-identical, check exit 0"
  x "on $h \"sudo -n mv -f $SWB.pre-drill $SWB && sudo -n mv -f $SWE.pre-drill $SWE && sudo -n sha256sum $SWB $SWE | cut -c1-64; sudo -n grep -c '^NOTIFY_' $SWE; sudo -n stat -c '%a %U' $SWB\""
  check "$h: baseline and env sha256 equal to pre-drill, no NOTIFY_ line, baseline 600 root" "$([ "$(sed -n 1p <<<"$XOUT")" = "$b0" ] && [ "$(sed -n 2p <<<"$XOUT")" = "$e0" ] && [ "$(sed -n 3p <<<"$XOUT")" = 0 ] && [ "$(sed -n 4p <<<"$XOUT")" = '600 root' ] && echo 0 || echo 1)"
  x "on $h 'sudo -n pft-sockwatch check --redact --textfile --notify; echo rc=\$?'"
  check "$h: final check exit 0, RESULT: OK, nothing pushed" "$(grep -qx 'rc=0' <<<"$XOUT" && grep -q '^RESULT: OK findings=0' <<<"$XOUT" && ! grep -q 'notify: sent' <<<"$XOUT" && echo 0 || echo 1)"
  x "tfv $h; promv $h GONE_LISTENER 0; promv $h WIDENED_BIND 0; promv $h NEW_LISTENER 0; promv $h UNEXPECTED_OUTBOUND 0"
  check "$h: textfile all four classes 0; Prometheus back to 0 for every class" "$([ "$(grep -c 'class=.*} 0$' <<<"$XOUT")" = 4 ] && [ "$(grep -c '= 0 (after' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
  DRILL_HOSTS="$DRILL_HOSTS $h"
}
[ "$FAILS" = 0 ] || { echo "a step failed - stopping (restore runs)"; exit 1; }
drill sentry "$S_IP"
drill validator "$V_IP"

echo; echo "== 7. throwaway topic read-back"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r 'select(.event == \"message\") | .title'"
check "6 [DRILL] pushes on the throwaway topic (sentry 1/3/1, validator 1/3/1 findings)" "$([ "$(grep -c '^\[DRILL\] sockwatch ' <<<"$XOUT")" = 6 ] && [ "$(grep -c '^\[DRILL\] sockwatch sentry: ' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r 'select(.event == \"message\") | .message'"
check "push bodies: one line per finding (10), drill ports redacted to <port>" "$([ "$(grep -cE '^sw-[0-9a-f]{12} [A-Z_]+ ns=host proto=tcp port=<port> proc=sw-drill ' <<<"$XOUT")" = 10 ] && ! grep -qwE "$DP|$DP2" <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. Prometheus rule, schedaudit/jobwatch/integrity accept, fleet skew, rulecheck"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && for i in \$(seq 0 10 120); do sleep 10; s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-sockwatch\") | .rules[] | [.name, .health, .state] | @tsv'); grep -q '	ok	' <<<\"\$s\" && break; done; curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess; echo \"\$s\""
check "config reload ok, PFTSockwatchDrift loaded, health ok, inactive" "$(grep -qx true <<<"$XOUT" && grep -qE '^PFTSockwatchDrift	ok	inactive$' <<<"$XOUT" && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-sockwatch\") | .rules[] | .labels | to_entries | map(\"\(.key)=\(.value)\") | join(\",\")'"
check "rule labels: severity=warning only (no page label -> digest)" "$([ "$(tail -1 <<<"$XOUT")" = severity=warning ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-sockwatch + pft-sockwatch-pull timers installed' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-sockwatch timer installed' | tail -2; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'sockwatch|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'sockwatch|SUMMARY' | cut -c1-200"
check "jobwatch learns a 600 s interval for the 3 sockwatch timers (validator 2, sentry 1)" "$([ "$(grep -E 'sockwatch' <<<"$XOUT" | grep -cw 600)" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -30"
x "sudo -n pft-integrity accept --reason '$TASK: sockwatch $SHORT installed (binary, units, env, allowlist, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '\\[(WARN|FAIL)\\]|^RESULT' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -30"
x "R \"sudo -n pft-integrity accept --reason '$TASK: sockwatch $SHORT installed (binary, units, env, allowlist, rulecheck.conf, sched items)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts after the rebaseline" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, sockwatch CURRENT on both hosts" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *(validator|sentry) +sockwatch +CURRENT' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |sockwatch'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "R 's=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat' | grep -E '^RESULT |sockwatch'"
check "sentry pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "systemctl is-active pft-sockwatch.timer pft-sockwatch-pull.timer; R 'systemctl is-active pft-sockwatch.timer'; sudo -n systemctl start pft-sockwatch.service; R 'sudo -n systemctl start pft-sockwatch.service'; sudo -n systemctl start pft-sockwatch-pull.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service pft-sockwatch-pull.service; R 'TZ=UTC systemctl show -p Result -p ExecMainStatus pft-sockwatch.service'"
check "timers active; one more run of each unit: Result=success, exit 0 (no drift)" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && [ "$(grep -cx 'Result=success' <<<"$XOUT")" = 3 ] && [ "$(grep -cx 'ExecMainStatus=0' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 9. end the window, AFTER = BEFORE, alerts, operator topics"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r 'select(.event == \"message\") | .title' | grep -c '^\[MAINT\]'"
# pft-maint spools its [MAINT] start/end notices for the daily digest (quiet-alerts) and pushes nothing; run 02 still
# expected two pushes on the throwaway topic (a stale expectation, its only failed check)
check "pft-maint start and end: spooled for the digest, nothing pushed (0 [MAINT] on the throwaway topic)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MSTART" && grep -q 'spooled for the next daily digest, nothing sent' <<<"$MEND" && echo 0 || echo 1)"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount identical to BEFORE on both hosts (no restart)" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the run" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "on validator 'pgrep -fc \"^\$HOME/.cache/sw-drill-bin/sw-drill \" || true'; on sentry 'pgrep -fc \"^\$HOME/.cache/sw-drill-bin/sw-drill \" || true'; ls ~/.cache/sw-drill-bin 2>/dev/null | wc -l; sudo -n ls /var/lib/pft-sockwatch /etc | grep -c pre-drill; R 'sudo -n ls /var/lib/pft-sockwatch /etc | grep -c pre-drill'"
restore >/dev/null 2>&1
x "ls ~/.cache/sw-drill-bin 2>/dev/null | wc -l; R 'ls ~/.cache/sw-drill-bin 2>/dev/null | wc -l; ls -d ~/pft-sockwatch-* 2>/dev/null | wc -l'"
check "no drill process, symlink, pre-drill copy or install copy left on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Sockwatch|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|Integrity\"))] | length'"
check "no sockwatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/integrity alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "two-host-run done $(date -u +%FT%TZ): drilled:$DRILL_HOSTS; $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
