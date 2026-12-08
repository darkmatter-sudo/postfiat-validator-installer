#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host install of rollbackgc at the current HEAD + retirement of the eligible sentry rollback copies
# (task_5ace595b192009a2185fa407e54dbc2d). Built from ../../budget/drill/install-run.sh (PASS). Installing changes
# NO node config and restarts nothing: it adds the read-only 15-minute inventory textfile on both hosts, the
# validator's pull of the sentry textfile and one digest-only alert rule. Then `retire --apply` on the sentry removes
# the eligible copies by exact name; the live containers, the volume lists and server_state must not change.
#   0. preflight: integrity PASS, nodes full, not installed, HEAD carries the manifest/prometheus/rulecheck lines,
#      tools on both hosts, jobwatch textfile room, the pull's ssh source, operator topics, Prometheus, alerts.
#   1. rollout silence.  2. pft-maint window ([MAINT] to a throwaway topic).
#   3. pft-fleet writes the manifest copy (fleet), the rollbackgc files on both hosts, then aptrust's allowlist copy.
#   4. sentry: install.sh --host sentry.  5. validator: install.sh --host validator, PULL_SSH, install.sh --pull.
#   6. BEFORE: inventory (check, list --json, textfiles) + volume lists + live mounts on both hosts.
#   7. rulecheck lines.  8. rule loaded.  9. retire on the sentry: dry run, --apply, AFTER check on both hosts.
#  10. schedaudit + jobwatch + integrity accept, both hosts.  11. VERIFIED: textfiles, Prometheus series (eligible 0),
#      alert inactive, aptrust, confinement.  12. skew, rulecheck, timers, jobwatch.  13. restore + read-back.
# pft-maint's [MAINT] messages go to a throwaway topic; the real target is restored and compared, pft-keyescrow is
# re-run (it fingerprints that env file) and every operator topic is read back (must be 0 messages). The rollout
# silence names only the rollbackgc/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow alerts (never the
# pipeline watchdog) and is left to run out.
#   bash rollbackgc/drill/install-run.sh 2>&1 | tee LOG    (from the repo root, as the agent user)
#   PREFLIGHT_ONLY=1 bash rollbackgc/drill/install-run.sh  (step 0 only; changes nothing)
# KNOWN_PENDING: alert names already pending (long `for:`) before the run that the preflight accepts (each is printed).
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_5ace595b
KNOWN_PENDING="${KNOWN_PENDING:-}"
TT="pft-drill-rbgc-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-rollbackgc
SWAPPED=0; MAINT=0; HAD=0
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real monitor target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/pft-rollbackgc-$SHORT" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() { # both nodes' server_state, validator first (same exec shape as budget/drill/install-run.sh)
  sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state
  R "sudo -n docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r .result.info.server_state"
}
vol_live() { # volume list (count + sha256 of the sorted names) + live container id/mounts per host; BEFORE vs AFTER
  local m='{{.Id}} {{range .Mounts}}{{.Type}}:{{if eq .Type "volume"}}{{.Name}}{{else}}{{.Source}}{{end}}->{{.Destination}} {{end}}'
  echo "validator volumes: $(sudo -n docker volume ls -q | sort | wc -l) sha256 $(sudo -n docker volume ls -q | sort | sha256sum | cut -c1-16)"
  echo "validator live: $(sudo -n docker inspect -f "$m" postfiatd | cut -c1-12,65-)"
  echo "sentry volumes: $(R 'sudo -n docker volume ls -q | sort | wc -l') sha256 $(R 'sudo -n docker volume ls -q | sort | sha256sum | cut -c1-16') ($(R 'sudo -n docker volume ls -q | sort | tr "\n" " "'))"
  echo "sentry live: $(R "sudo -n docker inspect -f '$m' postfiatd-sentry" | cut -c1-12,65-)"
}
tf_check() { # NAME BYTES SAMPLES valid, per textfile on the validator (local + pulled sentry copy)
  local n f
  for n in validator sentry; do
    f="$TF/pft_rollbackgc_$n.prom"
    echo "$n $(stat -c %s "$f") $(grep -vc '^#' "$f") $(pft-rollbackgc validate "$f" "$n" >/dev/null && echo valid)"
  done
}
prom_check() { # up / eligible / unsafe / copies per host
  curl -s "$PROM/api/v1/query" --data-urlencode 'query={__name__=~"pft_rollbackgc_(up|eligible_copies|unsafe_copies|copies|referenced_copies)"}' \
    | jq -r '.data.result[] | "\(.metric.host) \(.metric.__name__) \(.value[1])"' | sort
}
echo "rollbackgc two-host install + sentry retirement - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py rollbackgc/install.sh rollbackgc/drill/install-run.sh rollbackgc/systemd/* alerts/rollbackgc.rules.yml alerts/rollbackgc.tests.yml fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "ls /usr/local/bin/pft-rollbackgc /etc/pft-rollbackgc.env /usr/local/lib/pft-rollbackgc 2>&1; R 'ls /usr/local/bin/pft-rollbackgc /etc/pft-rollbackgc.env /usr/local/lib/pft-rollbackgc 2>&1'"
check "not installed yet on either host" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
x "grep -c '^rollbackgc ' fleet/manifest.tsv; grep -c rollbackgc.rules.yml alerts/prometheus.yml; grep -c pft_rollbackgc rulecheck/pft-rulecheck.conf.example; grep -c pft_rollbackgc rulecheck/pft-rulecheck.sentry.conf.example"
check "HEAD lists 6 rollbackgc manifest lines, the rule file and 3 + 2 rulecheck lines" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 1 3 2 " ] && echo 0 || echo 1)"
x "for h in L R; do if [ \$h = L ]; then bash -c 'for c in python3 docker jq timeout; do command -v \$c; done | wc -l; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf'; else R 'for c in python3 docker jq timeout; do command -v \$c; done | wc -l; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf'; fi; done"
check "python3 docker jq timeout and a pft-rulecheck conf on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "4 rc-conf 4 rc-conf " ] && echo 0 || echo 1)"
x "sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c; R 'sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c'; sudo -n sed -n 's/^TEXT_BUDGET=//p' /etc/pft-jobwatch.env"
JW_V="$(sed -n 1p <<<"$XOUT")"; JW_S="$(sed -n 2p <<<"$XOUT")"; JW_BUDGET="$(sed -n 3p <<<"$XOUT")"; JW_BUDGET="${JW_BUDGET:-61440}"
check "jobwatch textfiles have room for the new timers (validator $JW_V + 2x1200, sentry $JW_S + 1200 <= budget $JW_BUDGET / 61440)" "$([ $((JW_V + 2400)) -le "$JW_BUDGET" ] && [ $((JW_S + 1200)) -le 61440 ] && echo 0 || echo 1)"
pull_probe() { # run pft-statewatch's PULL_SSH (as root, like the unit) with `true`; prints nothing of the command
  sudo -n grep -c '^PULL_SSH=' /etc/pft-statewatch.env
  sudo -n bash -c 'c="$(sed -n "s/^PULL_SSH=//p" /etc/pft-statewatch.env | tr -d "\"")"; [ -n "$c" ] && $c true' >/dev/null 2>&1 && echo pull-ssh-ok
}
x "pull_probe"
check "the pull's ssh command (pft-statewatch's PULL_SSH, non-empty) reaches the sentry when run as root" "$(grep -qx 1 <<<"$XOUT" && grep -qx pull-ssh-ok <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer (alert gates below fail closed)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.state == \"firing\" and .labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.notify // \"\") != \"digest\")] | length'"
check "nothing but the watchdog (and digest-only alerts) FIRING" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "R 'sudo -n docker ps -a --format \"{{.Names}} {{.Status}}\" | sort'"
check "sentry has stopped rollback copies to inventory (postfiatd-sentry-pre*)" "$([ "$(grep -c '^postfiatd-sentry-pre[a-z]*-.* Exited' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (new rule; rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow see new files and timers; not the watchdog)"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK rollbackgc rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTRollback.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTKeyEscrow.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "rollbackgc-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created (rollbackgc rule, rulecheck, fleet, aptrust, schedaudit, jobwatch, keyescrow; not the watchdog) until $ends" "$([ -n "$SIL" ] && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] messages to a throwaway topic (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK rollbackgc install + sentry retirement'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

echo; echo "== 3. pft-fleet: manifest (fleet add-on), rollbackgc, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK rollbackgc manifest lines'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon rollbackgc --to $SHA --apply --reason '$TASK rollbackgc $SHORT first install'"
check "rollbackgc sync exit 0 (files written + integrity accepted by pft-fleet)" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += rollbackgc rows'"
check "aptrust sync exit 0 (its manifest copy follows the new rows)" "$XRC"
x "sha256sum rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py rollbackgc/systemd/pft-rollbackgc-collect.service rollbackgc/systemd/pft-rollbackgc-collect.timer | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py /etc/systemd/system/pft-rollbackgc-collect.service /etc/systemd/system/pft-rollbackgc-collect.timer | cut -c1-64; R 'sha256sum /usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py /etc/systemd/system/pft-rollbackgc-collect.service /etc/systemd/system/pft-rollbackgc-collect.timer | cut -c1-64'"
check "installed script + helper + units = repo bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 4 ] && echo 0 || echo 1)"
x "sha256sum rollbackgc/systemd/pft-rollbackgc-pull@.service rollbackgc/systemd/pft-rollbackgc-pull@.timer | cut -c1-64; sudo -n sha256sum /etc/systemd/system/pft-rollbackgc-pull@.service /etc/systemd/system/pft-rollbackgc-pull@.timer | cut -c1-64; R 'ls /etc/systemd/system/pft-rollbackgc-pull@.service 2>&1'"
check "pull units = repo bytes on the validator, absent on the sentry (role validator)" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 2' | wc -l)" = 2 ] && grep -q 'No such file' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 4. sentry: install.sh --host sentry"
x "git archive $SHA rollbackgc | R 'rm -rf ~/pft-rollbackgc-$SHORT && mkdir -m 700 ~/pft-rollbackgc-$SHORT && tar -x -C ~/pft-rollbackgc-$SHORT'"
x "R 'sudo -n bash ~/pft-rollbackgc-$SHORT/rollbackgc/install.sh --host sentry'"
check "sentry install exit 0, first collection up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_rollbackgc_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'enabled pft-rollbackgc-collect.timer' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 5. validator: install.sh --host validator, then PULL_SSH and install.sh --pull sentry"
x "sudo -n bash rollbackgc/install.sh --host validator"
check "validator install exit 0, first collection up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_rollbackgc_up{host="validator"} 1' <<<"$XOUT" && grep -q 'enabled pft-rollbackgc-collect.timer' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash -c 'grep -q \"^PULL_SSH=\" /etc/pft-rollbackgc.env || grep \"^PULL_SSH=\" /etc/pft-statewatch.env >> /etc/pft-rollbackgc.env; grep -c \"^PULL_SSH=\" /etc/pft-rollbackgc.env; stat -c \"%a %U\" /etc/pft-rollbackgc.env'"
check "validator conf: one PULL_SSH (copied, not printed), root-owned 644 (no secret in it)" "$(grep -qx 1 <<<"$XOUT" && grep -qx '644 root' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash rollbackgc/install.sh --pull sentry"
check "validator --pull exit 0, pulled sentry textfile has up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_rollbackgc_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'enabled pft-rollbackgc-pull@sentry.timer' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash rollbackgc/install.sh --host validator 2>&1 | grep -E 'added to|ERROR|created'"
check "second install run adds no rulecheck line, creates nothing and reports no error" "$([ "$(grep -cE 'added to|ERROR|created' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 6. BEFORE: inventory, volumes and live mounts on both hosts (installed, nothing removed yet)"
x "vol_live"
BEFORE_VL="$XOUT"
x "sudo -n pft-rollbackgc check"
check "BEFORE validator check exit 0 (no rollback copies; compose-managed node)" "$XRC"
x "R 'sudo -n pft-rollbackgc check'"
check "BEFORE sentry check exit 2 (eligible copies), 0 unsafe" "$([ "$XRC" = 2 ] && grep -q 'unsafe=0' <<<"$XOUT" && echo 0 || echo 1)"
ELIG="$(grep -oE '^COPY \S+ RETIRE' <<<"$XOUT" | awk '{print $2}' | sort | tr '\n' ' ')"
KEPT="$(grep -oE '^COPY \S+ KEEP-[a-z]+' <<<"$XOUT" | awk '{print $2}' | sort | tr '\n' ' ')"
echo "eligible on the sentry: ${ELIG:-none}"; echo "kept on the sentry: ${KEPT:-none}"
check "at least one eligible copy on the sentry" "$([ -n "$ELIG" ] && echo 0 || echo 1)"
x "R 'sudo -n pft-rollbackgc list --json' | jq -c '.copies[] | {name, decision, status, restart_policy, age_days: (.age_sec / 86400 | floor), shared_volumes: (.shared_volumes | length), referenced_by, findings}'"
x "grep -hE '^pft_rollbackgc_(eligible|unsafe|referenced)_copies\{' $TF/pft_rollbackgc_validator.prom $TF/pft_rollbackgc_sentry.prom"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 7. rulecheck inputs (written by install.sh)"
x "sudo -n grep -n pft_rollbackgc /etc/pft-rulecheck.conf; R 'sudo -n grep -n pft_rollbackgc /etc/pft-rulecheck.conf'"
check "validator 3 + sentry 2 pft_rollbackgc rulecheck lines" "$([ "$(grep -c pft_rollbackgc <<<"$XOUT")" = 5 ] && [ "$(grep -c 'require pft_rollbackgc_sentry.prom' <<<"$XOUT")" = 2 ] && grep -q 'require pft_rollbackgc_validator.prom' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. load the alert rule (alerts/ is mounted at /etc/pft-alerts) and check it"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 40 && curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess && curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-rollbackgc\") | .rules[] | [.name, .health, .state] | @tsv'"
check "config reload ok, 1 rollbackgc rule loaded, health ok, inactive or pending (sentry eligible copy, for: 6h)" "$(grep -qx true <<<"$XOUT" && [ "$(grep -cE '^PFTRollbackCopies	ok	(inactive|pending)$' <<<"$XOUT")" = 1 ] && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the retirement (restore runs)"; exit 1; }
echo; echo "== 9. retire on the sentry: dry run, --apply, AFTER check on both hosts"
x "R 'sudo -n pft-rollbackgc retire'"
check "dry run exit 2, plans exactly the step-4 eligible copies, removes nothing" "$([ "$XRC" = 2 ] && [ "$(grep -oE '^PLAN docker rm \S+' <<<"$XOUT" | awk '{print $4}' | sort | tr '\n' ' ')" = "$ELIG" ] && echo 0 || echo 1)"
x "R 'sudo -n docker ps -a --format \"{{.Names}}\" | sort'"
check "dry run changed nothing: every step-4 copy still present" "$(for c in $ELIG $KEPT; do grep -qx "$c" <<<"$XOUT" || echo missing; done | grep -c missing | grep -qx 0 && echo 0 || echo 1)"
x "R 'sudo -n pft-rollbackgc retire --apply'"
check "--apply exit 0: RM lines = the eligible copies only, exit 0 each, ASSERT ok, assertions PASS" "$([ "$XRC" = 0 ] && [ "$(grep -oE '^RM \S+ exit=0' <<<"$XOUT" | awk '{print $2}' | sort | tr '\n' ' ')" = "$ELIG" ] && grep -q 'ASSERT ok volumes' <<<"$XOUT" && grep -q 'assertions PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n docker ps -a --format \"{{.Names}} {{.Status}}\" | sort'"
check "the eligible copies are gone, every kept copy and the live sentry remain" "$(r=0; for c in $ELIG; do grep -q "^$c " <<<"$XOUT" && r=1; done; for c in $KEPT postfiatd-sentry; do grep -q "^$c " <<<"$XOUT" || r=1; done; echo $r)"
x "vol_live"
check "AFTER volumes and live container id/mounts identical to BEFORE on both hosts" "$([ "$XOUT" = "$BEFORE_VL" ] && echo 0 || echo 1)"
x "sudo -n pft-rollbackgc check; R 'sudo -n pft-rollbackgc check'"
check "AFTER check exit 0 on both hosts" "$([ "$(grep -c 'RESULT OK -> exit 0' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing after the retirement" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 10. new units/timers + conf: pft-schedaudit accept + collect, jobwatch inventory, then pft-integrity accept, both hosts"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160; R 'sudo -n pft-schedaudit audit' | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-rollbackgc-collect + pft-rollbackgc-pull@sentry installed' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-rollbackgc-collect installed' | tail -2; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'rollbackgc|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'rollbackgc|SUMMARY' | cut -c1-200"
check "jobwatch learns a 900 s interval for the 3 rollbackgc timers (validator 2, sentry 1)" "$([ "$(grep -E 'rollbackgc' <<<"$XOUT" | grep -cw 900)" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "sudo -n pft-integrity accept --reason '$TASK: rollbackgc $SHORT installed (conf, units, timers, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "R \"sudo -n pft-integrity accept --reason '$TASK: rollbackgc $SHORT installed (conf, units, timer, rulecheck.conf, sched items)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-schedaudit-pull.service; grep -h '^pft_schedaudit_unexpected' $TF/pft_schedaudit_*.prom | grep -vc ' 0$'"
check "schedaudit textfiles: every pft_schedaudit_unexpected series 0 (validator + pulled sentry copy)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo; echo "== 11. VERIFIED: textfiles on both hosts, Prometheus series, alert inactive, aptrust, confinement"
x "sudo -n systemctl start pft-rollbackgc-collect.service; R 'sudo -n systemctl start pft-rollbackgc-collect.service'; sudo -n systemctl start pft-rollbackgc-pull@sentry.service; tf_check"
check "both textfiles valid and under 16384 bytes" "$([ "$(awk '$2 < 16384 && $3 > 10 && $4 == "valid"' <<<"$XOUT" | wc -l)" = 2 ] && echo 0 || echo 1)"
x "grep -hE '^pft_rollbackgc_(up|copies|eligible_copies|unsafe_copies|referenced_copies)\{' $TF/pft_rollbackgc_validator.prom $TF/pft_rollbackgc_sentry.prom"
check "textfiles: up 1 both, eligible 0 and unsafe 0 both" "$([ "$(grep -cE '^pft_rollbackgc_up\{host="(validator|sentry)"\} 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^pft_rollbackgc_(eligible|unsafe)_copies\{.*\} 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "sleep 45; prom_check"
check "Prometheus: up 1, eligible 0, unsafe 0 for validator and sentry" "$([ "$(grep -cE '^(validator|sentry) pft_rollbackgc_up 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(validator|sentry) pft_rollbackgc_(eligible|unsafe)_copies 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 120); do s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-rollbackgc\") | .rules[] | \"\(.name) \(.health) \(.state)\"'); echo \"+\${i}s: \$s\"; [ \"\$s\" = 'PFTRollbackCopies ok inactive' ] && break; sleep 15; done"
check "PFTRollbackCopies loaded, health ok, inactive" "$(tail -1 <<<"$XOUT" | grep -q 'PFTRollbackCopies ok inactive$' && echo 0 || echo 1)"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail (new binaries are in its allowlist copy)" "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(WARN|FAIL) ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-aptrust.service; R 'sudo -n systemctl start pft-aptrust.service'; sudo -n systemctl start pft-aptrust-pull.service; grep -hE '^pft_aptrust_checks\{.*result=\"(warn|fail)\"' $TF/pft_aptrust_*.prom"
check "aptrust textfiles (validator + pulled sentry): warn 0, fail 0" "$([ "$(grep -c '} 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "sudo -n pft-apparmor audit | grep -E 'denials|RESULT'; sudo -n pft-seccomp audit | grep -E 'RESULT'; R 'sudo -n pft-apparmor audit | grep -E \"denials|RESULT\"; sudo -n pft-seccomp audit | grep -E RESULT'"
check "AppArmor + seccomp audits PASS on both hosts with 0 denials (rollbackgc only execs curl like the health checks)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && [ "$(grep -c ' 0 DENIED events' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 12. fleet skew, rulecheck, timers, jobwatch"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, rollbackgc CURRENT on both hosts, nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *(validator|sentry) +rollbackgc +CURRENT' <<<"$XOUT")" = 2 ] && grep -qE '^ *SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-jobwatch.service'; sudo -n systemctl start pft-jobwatch-pull.service; echo pulled"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |rollbackgc'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "R 's=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat' | grep -E '^RESULT |rollbackgc'"
check "sentry pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-rulecheck-pull.service; echo pulled"
x "systemctl is-active pft-rollbackgc-collect.timer pft-rollbackgc-pull@sentry.timer; R 'systemctl is-active pft-rollbackgc-collect.timer'; systemctl is-failed pft-rollbackgc-collect.service pft-rollbackgc-pull@sentry.service; R 'systemctl is-failed pft-rollbackgc-collect.service'"
check "timers active and services not failed on both hosts" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && [ "$(grep -cx failed <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "TZ=UTC systemctl show -p TimersCalendar pft-rollbackgc-collect.timer pft-rollbackgc-pull@sentry.timer"
check "timer calendars: collect every 15 minutes at :07:30, pull at :08:30" "$(grep -q 'OnCalendar=\*-\*-\* \*:07/15:30' <<<"$XOUT" && grep -q 'OnCalendar=\*-\*-\* \*:08/15:30' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-jobwatch.service; grep -E '^pft_jobwatch_job_(failed|missed|disabled)\{.*rollbackgc' $TF/pft_jobwatch_validator.prom; wc -c < $TF/pft_jobwatch_validator.prom"
check "jobwatch sees both validator rollbackgc timers: not failed, missed or disabled" "$([ "$(grep -cE 'rollbackgc.* 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"

echo; echo "== 13. end window, restore the real target, compare, keyescrow, read back the throwaway and every operator topic"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n test ! -e \$BK && echo backup gone"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r '.title'"
check "the [MAINT] start and end messages reached the throwaway topic" "$([ "$(grep -c '^\[MAINT\]' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 150); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Rollback|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp\"))] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"Rollback|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp\")) | \"still: \\(.labels.alertname) \\(.labels.host // .labels.instance) \\(.state)\"'; echo \$n"
check "no rollbackgc/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow/confinement alert pending or firing (silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing at the end" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l; R 'ls -d ~/pft-rollbackgc-* 2>/dev/null | wc -l'"
check "no transient run-u services/timers, no install copy left on the sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "install-run done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
