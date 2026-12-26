#!/usr/bin/env bash
# Recorded two-host uninstall -> path-assert -> reinstall -> health cycle for rollbackgc, the one host installer whose
# uninstall path changed in task_ae41 (--uninstall now also runs `pft-jobwatch forget`). Run from the live checkout:
#   bash uninstcheck/live/rollbackgc-cycle.sh 2>&1 | tee LOG        (HEAD must be pushed main)
#   PREFLIGHT_ONLY=1 bash uninstcheck/live/rollbackgc-cycle.sh     (step 0 only; changes nothing; any branch)
#   DEV=1 ...                                                       (dev run: skips the pushed-main check)
#   0. preflight (read-only): clean tree, pft-integrity PASS both hosts, both nodes full, rollbackgc installed and
#      byte-identical to HEAD, the next pft-integrity timer run >= 25 min away on both hosts, no paging alert firing,
#      BEFORE snapshot (node containers, kept files, conf hashes, container list).
#   1. Alertmanager silence for the add-ons that see the change (rollbackgc, rulecheck, schedaudit, jobwatch,
#      integrity; never the pipeline watchdog), 40 min.
#   2. uninstall: validator --pull sentry --uninstall, validator --uninstall, sentry --uninstall.
#   3. path asserts: removed = timers disabled + inactive, textfiles, rulecheck require lines, jobwatch state entries;
#      kept (README "Uninstall") = script, helper, conf (same sha256), unit files, every container (operator data).
#   4. reinstall in the README order: sentry --host sentry, validator --host validator, validator --pull sentry
#      (exit 0, up 1; the first pull needs the sentry textfile back).
#   5. health: postfiat-health, server_state full both, node containers untouched (AFTER == BEFORE), installed files
#      byte-identical to HEAD, jobwatch watches the 3 timers again.
#   6. schedaudit accept + audit, pft-integrity accept + verify PASS on both hosts; silence expired; no alert of the
#      silenced add-ons pending or firing.
# The sentry copy runs as `bash FILE` (/var/tmp is noexec there, ../mounts). No node restart, no firewall/SSH change, nothing is pushed to any ntfy topic.
# shellcheck disable=SC2016 # remote command lines are single-quoted on purpose (they expand on the target)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_ae41adfd
TF=/var/lib/pft-exporter/textfile
RC=/etc/pft-rulecheck.conf
RCOPY="/var/tmp/pft-rollbackgc-$SHORT"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
RHOME="$(R 'echo $HOME' 2>/dev/null)"; RHOME="${RHOME:-/nonexistent-remote-home}"
red() { sed -E "s#\b127\.0\.0\.1\b#@@LO#g; s#$HOME/#~/#g; s#$RHOME/#<sentry-home>/#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g; s#@@LO#127.0.0.1#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)" | red; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
on() { # HOST CMD: run CMD on the validator (here) or the sentry (relay)
  if [ "$1" = validator ]; then bash -c "$2"; else R "bash -c $(printf %q "$2")"; fi
}
SIL=""
restore() { # expire the silence (only if the run stopped before step 6) and remove the sentry copy
  if [ -n "$SIL" ]; then
    echo "\$ curl -X DELETE \$AM/api/v2/silence/$SIL   (exit path)"
    curl -s --max-time 10 -X DELETE "$AM/api/v2/silence/$SIL" >/dev/null; SIL=""
  fi
  R "rm -rf $RCOPY" || true
}
trap restore EXIT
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
KEPT_V="/usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py /etc/pft-rollbackgc.env /etc/systemd/system/pft-rollbackgc-collect.service /etc/systemd/system/pft-rollbackgc-collect.timer /etc/systemd/system/pft-rollbackgc-pull@.service /etc/systemd/system/pft-rollbackgc-pull@.timer"
KEPT_S="/usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py /etc/pft-rollbackgc.env /etc/systemd/system/pft-rollbackgc-collect.service /etc/systemd/system/pft-rollbackgc-collect.timer"
kept() { # sha256 (16 chars) of every kept file and the container list (names, ids, status) on both hosts
  on validator "sudo -n sha256sum $KEPT_V | cut -c1-16,65- | sed 's/^/validator /'"
  on sentry "sudo -n sha256sum $KEPT_S | cut -c1-16,65- | sed 's/^/sentry /'"
  on validator "sudo -n docker ps -a --no-trunc --format '{{.Names}} {{.ID}}' | cut -c1-60 | sort | sed 's/^/validator container /'"
  on sentry "sudo -n docker ps -a --no-trunc --format '{{.Names}} {{.ID}}' | cut -c1-60 | sort | sed 's/^/sentry container /'"
}
timers() { # enabled/active state of the 3 timers
  echo "validator collect $(systemctl is-enabled pft-rollbackgc-collect.timer 2>&1) $(systemctl is-active pft-rollbackgc-collect.timer 2>&1)"
  echo "validator pull@sentry $(systemctl is-enabled pft-rollbackgc-pull@sentry.timer 2>&1) $(systemctl is-active pft-rollbackgc-pull@sentry.timer 2>&1)"
  echo "sentry collect $(R 'systemctl is-enabled pft-rollbackgc-collect.timer 2>&1; systemctl is-active pft-rollbackgc-collect.timer 2>&1' | tr '\n' ' ')"
}
removable() { # the things an uninstall removes: textfiles, rulecheck require lines, jobwatch state entries
  on validator "ls $TF/pft_rollbackgc_validator.prom $TF/pft_rollbackgc_sentry.prom 2>&1 | sed 's/^/validator /'"
  on sentry "ls $TF/pft_rollbackgc_sentry.prom 2>&1 | sed 's/^/sentry /'"
  echo "validator rulecheck require lines: $(sudo -n grep -c '^require pft_rollbackgc_' $RC)"
  echo "sentry rulecheck require lines: $(R "sudo -n grep -c '^require pft_rollbackgc_' $RC")"
  echo "validator jobwatch state entries: $(sudo -n grep -o 'pft-rollbackgc[^\"]*\.timer' /var/lib/pft-jobwatch/state.json | sort -u | tr '\n' ' ')"
  echo "sentry jobwatch state entries: $(R "sudo -n grep -o 'pft-rollbackgc[^\"]*\.timer' /var/lib/pft-jobwatch/state.json" | sort -u | tr '\n' ' ')"
}
next_integrity() { # seconds until the next pft-integrity.timer run on HOST
  on "$1" 'n="$(systemctl show -P NextElapseUSecRealtime pft-integrity.timer)"; echo $(( $(date -d "$n" +%s) - $(date +%s) ))'
}

echo "rollbackgc two-host uninstall/reinstall cycle - $(date -u +%FT%TZ) - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ] && [ "${DEV:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum rollbackgc/install.sh rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py rollbackgc/systemd/* uninstcheck/live/rollbackgc-cycle.sh"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before the cycle" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "echo validator \$(next_integrity validator); echo sentry \$(next_integrity sentry)"
check "next pft-integrity run >= 1500 s away on both hosts (a run mid-cycle would grade the disabled timers)" "$(awk '$2 < 1500 { bad = 1 } END { print bad + 0 }' <<<"$XOUT")"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "grep -n 'jw_forget' rollbackgc/install.sh"
check "HEAD's rollbackgc/install.sh runs pft-jobwatch forget on both uninstall paths" "$([ "$(grep -c 'jw_forget ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "cd rollbackgc && sha256sum pft-rollbackgc.sh pft_rollbackgc.py systemd/* | cut -c1-16"
HEAD_SUMS="$(tr '\n' ' ' <<<"$XOUT")"
x "kept"
BEFORE_KEPT="$XOUT"
inst_sums() { grep -E '^(validator|sentry) [0-9a-f]{16} ' <<<"$1" | grep -v 'rollbackgc.env' | awk '{print $2}'; }
check "installed script, helper and units byte-identical to HEAD (validator 6, sentry 4)" \
  "$([ "$(inst_sums "$XOUT" | grep -cFx -f <(tr ' ' '\n' <<<"$HEAD_SUMS" | grep .))" = 10 ] && echo 0 || echo 1)"
x "timers"
check "3 rollbackgc timers enabled + active before" "$([ "$(grep -c ' enabled active' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "removable"
check "before: 3 textfiles, require lines 2 + 1, jobwatch entries 2 + 1" \
  "$([ "$(grep -vc 'No such file' <<<"$(grep -E '^(validator|sentry) .*\.prom' <<<"$XOUT")")" = 3 ] && grep -q 'validator rulecheck require lines: 2$' <<<"$XOUT" && grep -q 'sentry rulecheck require lines: 1$' <<<"$XOUT" && [ "$(grep 'jobwatch state entries' <<<"$XOUT" | grep -o 'pft-rollbackgc' | wc -l)" = 3 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.state == \"firing\" and .labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.page // \"\") == \"yes\")] | length'"
check "no paging alert firing (besides the pipeline watchdog)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot: both nodes running" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. silence (rollbackgc, rulecheck, schedaudit, jobwatch, integrity; not the watchdog), 40 min"
ends="$(date -u -d '+40 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK rollbackgc uninstall/reinstall cycle $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTRollback.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTIntegrity.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "uninstcheck-live", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created until $ends" "$([ -n "$SIL" ] && echo 0 || echo 1)"
x "R 'rm -rf $RCOPY && mkdir -p $RCOPY' && tar -C rollbackgc -cf - install.sh pft-rollbackgc.sh pft_rollbackgc.py pft-rollbackgc.env.example systemd | R 'tar -C $RCOPY -xf - && cd $RCOPY && sha256sum install.sh | cut -c1-16'"
check "sentry copy of HEAD's rollbackgc/ (install.sh sha256 matches)" "$([ "$(tail -1 <<<"$XOUT")" = "$(sha256sum rollbackgc/install.sh | cut -c1-16)" ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "setup failed - stopping before any change"; exit 3; }

UOUT=""
echo; echo "== 2. uninstall (validator pull, validator collect, sentry collect)"
x "sudo -n rollbackgc/install.sh --pull sentry --uninstall"
UOUT+="$XOUT"$'\n'
check "validator --pull sentry --uninstall exit 0" "$XRC"
x "sudo -n rollbackgc/install.sh --uninstall"
UOUT+="$XOUT"$'\n'
check "validator --uninstall exit 0" "$XRC"
x "R 'sudo -n bash $RCOPY/install.sh --uninstall'"
UOUT+="$XOUT"$'\n'
check "sentry --uninstall exit 0" "$XRC"
check "every uninstall logged 'pft-jobwatch: forgot' (3 lines in total)" "$([ "$(grep -c 'pft-jobwatch: forgot pft-rollbackgc' <<<"$UOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 3. path asserts after the uninstall"
x "timers"
check "3 rollbackgc timers disabled + inactive" "$([ "$(grep -c ' disabled inactive' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "removable"
check "removed: 3 textfiles absent" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
check "removed: rulecheck require lines 0 + 0" "$(grep -q 'validator rulecheck require lines: 0$' <<<"$XOUT" && grep -q 'sentry rulecheck require lines: 0$' <<<"$XOUT" && echo 0 || echo 1)"
check "removed: jobwatch state entries 0 + 0" "$([ "$(grep 'jobwatch state entries' <<<"$XOUT" | grep -o 'pft-rollbackgc' | wc -l)" = 0 ] && echo 0 || echo 1)"
x "sudo -n grep -c '^textfile pft_rollbackgc_' $RC; R 'sudo -n grep -c \"^textfile pft_rollbackgc_\" $RC'"
check "kept: the rulecheck max-age line on both hosts (README: only the require line is removed)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 1 " ] && echo 0 || echo 1)"
x "kept"
check "kept: script, helper, conf, unit files and every container unchanged (sha256 + container list == BEFORE)" "$([ "$XOUT" = "$BEFORE_KEPT" ] && echo 0 || echo 1)"
x "sudo -n pft-jobwatch inventory 2>&1 | grep -c rollbackgc; R 'sudo -n pft-jobwatch inventory 2>&1 | grep -c rollbackgc'"
check "jobwatch inventory lists no rollbackgc job on either host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"

echo; echo "== 4. reinstall in the README Install order (sentry collect, validator collect, validator pull: the first pull needs the sentry textfile)"
x "R 'sudo -n bash $RCOPY/install.sh --host sentry'"
check "sentry --host sentry exit 0 (first collection up 1)" "$XRC"
x "sudo -n rollbackgc/install.sh --host validator"
check "validator --host validator exit 0 (first collection up 1)" "$XRC"
x "sudo -n rollbackgc/install.sh --pull sentry"
check "validator --pull sentry exit 0 (first pull ok)" "$XRC"

echo; echo "== 5. health after the reinstall"
x "timers"
check "3 rollbackgc timers enabled + active again" "$([ "$(grep -c ' enabled active' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "on validator \"grep -h '^pft_rollbackgc_up' $TF/pft_rollbackgc_validator.prom $TF/pft_rollbackgc_sentry.prom\"; on sentry \"grep -h '^pft_rollbackgc_up' $TF/pft_rollbackgc_sentry.prom\""
check "3 textfiles back with pft_rollbackgc_up 1" "$([ "$(grep -c '} 1$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-jobwatch collect | tail -1; R 'sudo -n pft-jobwatch collect | tail -1'; sudo -n pft-jobwatch inventory 2>&1 | grep rollbackgc | cut -f1-3; R 'sudo -n pft-jobwatch inventory 2>&1' | grep rollbackgc | cut -f1-3"
check "jobwatch watches the 3 timers again at 900 s" "$([ "$(grep -cE '^pft-rollbackgc.*	900$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "removable"
check "require lines 2 + 1 back" "$(grep -q 'validator rulecheck require lines: 2$' <<<"$XOUT" && grep -q 'sentry rulecheck require lines: 1$' <<<"$XOUT" && echo 0 || echo 1)"
x "kept"
check "installed files and containers identical to BEFORE (reinstall wrote the same bytes, touched no container)" "$([ "$XOUT" = "$BEFORE_KEPT" ] && echo 0 || echo 1)"
x "sudo -n postfiat-health | tail -1"
check "postfiat-health HEALTHY on the validator" "$(grep -q 'RESULT: HEALTHY' <<<"$XOUT" && echo 0 || echo 1)"
x "srv_state"
check "both nodes full" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "node_snap"
check "node containers untouched (AFTER == BEFORE: id, StartedAt, RestartCount)" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "sudo -n pft-rulecheck check | grep '^RESULT'; R 'sudo -n pft-rulecheck check' | grep '^RESULT'"
check "pft-rulecheck clean on both hosts" "$([ "$(grep -c '^RESULT OK ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 6. schedaudit + integrity accept, silence expired, alert state"
x "sudo -n pft-schedaudit accept --reason '$TASK: rollbackgc timers re-enabled by the uninstall/reinstall cycle' | tail -1; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: rollbackgc timer re-enabled by the uninstall/reinstall cycle' | tail -1; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E 'WARN|FAIL|RESULT' | cut -c1-160; R 'sudo -n pft-integrity verify' | grep -E 'WARN|FAIL|RESULT' | cut -c1-160"
check "integrity before accept: no FAIL item on either host" "$(grep -q 'FAIL' <<<"$(grep -v 'RESULT' <<<"$XOUT")" && echo 1 || echo 0)"
x "sudo -n pft-integrity accept --reason '$TASK: rollbackgc uninstall/reinstall cycle $SHORT (rulecheck.conf require lines re-appended, units rewritten)' | tail -1"
x "R \"sudo -n pft-integrity accept --reason '$TASK: rollbackgc uninstall/reinstall cycle $SHORT (rulecheck.conf require line re-appended, units rewritten)'\" | tail -1"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts after accept" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s --max-time 10 -X DELETE $AM/api/v2/silence/$SIL -o /dev/null -w '%{http_code}\n'"
check "silence expired" "$([ "$(tail -1 <<<"$XOUT")" = 200 ] && echo 0 || echo 1)"
SIL=""
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"^(PFTRollback.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTSched.*|PFTJob.*|PFTIntegrity.*)$\"))] | length'"
check "no rollbackgc/rulecheck/schedaudit/jobwatch/integrity alert pending or firing" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo
echo "LIVE CYCLE $SHORT fails=$FAILS"
exit "$((FAILS > 0))"
