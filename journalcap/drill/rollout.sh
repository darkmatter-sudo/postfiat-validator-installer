#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; remote commands are single-quoted on purpose
# Recorded two-host rollout of journalcap at the current HEAD (card step 4, task_75c1d1a3). Built from
# ../../limitwatch/drill/install-run.sh (PASS) and ./live-cap.sh (redaction). Sentry first, validator second.
# postfiatd is never restarted or entered (no `docker exec` into postfiatd*): node state comes from the validator's
# host RPC port and Prometheus (pft_statewatch_server_state). The only restarts are journald and the
# pft-logship-dockerlog bridges (they resume from their saved position).
#   0. preflight (read-only): HEAD = pushed main in the live checkout, integrity PASS, nodes full, journalcap not
#      applied, HEAD carries the manifest/prometheus/rulecheck/fwaudit lines, tools, logship + audittrail PASS,
#      `pft-journalcap plan` on both hosts (rc 0, no address), operator topics, alerts, BEFORE snapshot.
#   1. rollout silence.  2. pft-maint window ([MAINT] goes to the digest spool; ntfy.env -> throwaway as a guard).
#   3. pft-fleet: manifest copy (fleet), fwaudit policy (19533 declared), logship (reads DOCKER_NAMESPACE),
#      journalcap programs, aptrust allowlist copy.  4. /etc/pft-journalcap.env on both hosts + confhash BEFORE.
#   5. sentry apply + idempotent re-apply.  6. validator apply + idempotent re-apply.  7. live state: UFW rule,
#      units, caps, node logs left the system journal.  8. marker routing: node marker in the namespace and in the
#      peer's received node journal (not in the system journal); audit marker in the system journal and the peer's
#      received journal.  9. first archive + metrics run, pull.  10. sealed journals (pft-audittrail check),
#      pft-logship check, fwaudit.  11. rulecheck lines, Prometheus reload (3 rules ok, inactive).
#  12. schedaudit + jobwatch + integrity accept, both hosts.  13. skew, aptrust, confinement, rulecheck.
#  14. AFTER: node continuity over the run (Prometheus min_over_time), StartedAt/RestartCount/config unchanged.
#  15. restore + read-back of the throwaway and every operator topic (must be 0 messages).
# The silence never matches the pipeline watchdog and is left to run out.
#   bash journalcap/drill/rollout.sh 2>&1 | tee LOG     (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash journalcap/drill/rollout.sh   (step 0 only; changes nothing; any checkout)
# Env: KNOWN_PENDING (alert names already pending/firing that the preflight accepts, each printed), RUN_ID (marker id),
#      UPDATE=1 (re-roll a newer HEAD over an applied install: the preflight expects journalcap applied, the rule
#      group loaded and the conf present; earlier journalcap-rollout silences are allowed; the first apply may report
#      changes or, when HEAD is already live, 'already applied')
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
TASK=task_75c1d1a3
KNOWN_PENDING="${KNOWN_PENDING:-}"
UPDATE="${UPDATE:-0}"
RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
TT="pft-drill-jc-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
REDACT="$REPO/peerexpose/drill/redact.py"
R() { ssh -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes relay "$@"; }
SEC="$(mktemp -d -p "$HOME/.cache")"; chmod 700 "$SEC"; LIT="$SEC/literals.tsv"; OPS="$SEC/ops"
{
  printf 'user\t%s\n' "$(id -un)" "$(hostname)" "$(hostname -f 2>/dev/null)" "$(R hostname)" "$(R 'hostname -f' 2>/dev/null)" "$(R 'id -un')"
  printf 'key\t%s\n' "$(cat /etc/machine-id)" "$(R 'cat /etc/machine-id')"
  sudo -n sh -c '. /etc/pft-logship.env; printf "ip\t%s\nip\t%s\n" "$SELF_ADDR" "$PEER_ADDR"'
  printf 'user\t%s\n' "$TT"
} | awk -F'\t' 'length($2) >= 3' | sort -u > "$LIT"; chmod 600 "$LIT"
red() { sed -u -E "s#$HOME#~#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g" | python3 -u "$REDACT" filter --literals "$LIT"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-journalcap
SWAPPED=0; MAINT=0; HAD=0
since="$(date -u +%s)"
RDIR="pft-journalcap-$SHORT"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real monitor target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/$RDIR" || true
}
trap 'restore; rm -rf "$SEC"' EXIT
srv_state() { # validator: host RPC port (public server_info); both: Prometheus pft_statewatch_server_state (no exec)
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
node_snap() { # per host: node container id/StartedAt/RestartCount/status and config-volume hash
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  local cv='{{range .Mounts}}{{if eq .Destination "/etc/postfiatd"}}{{.Source}}{{end}}{{end}}'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "validator config: $(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")"
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
  echo "sentry config: $(R "sudo -n bash -c $(printf %q "find \"\$(docker inspect -f '$cv' postfiatd-sentry)\" -maxdepth 1 -type f -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")")"
}
on() { # HOST CMD: run CMD on the validator (local bash) or the sentry (ssh)
  if [ "$1" = validator ]; then bash -c "$2"; else R "bash -c $(printf %q "$2")"; fi
}
JC() { # HOST ARGS: run the checkout's pft-journalcap as root (validator: this checkout; sentry: the git-archive copy)
  if [ "$1" = validator ]; then sudo -n bash "$REPO/journalcap/pft-journalcap.sh" "${@:2}"
  else R "sudo -n bash ~/$RDIR/journalcap/pft-journalcap.sh ${*:2}"; fi
}
jc_alerts() { curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname | startswith("PFTJournalcap")) | "\(.labels.alertname) \(.labels.host) \(.state)"'; }

echo "journalcap two-host rollout$([ "$UPDATE" = 1 ] && echo ' (UPDATE over an applied install)') - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - run id $RUN_ID"
python3 -u "$REDACT" control --literals "$LIT" | tail -1
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum journalcap/pft-journalcap.sh journalcap/journalcap_*.sh journalcap/journalcap_audit.py journalcap/drill/rollout.sh logship/pft-logship.sh alerts/journalcap.rules.yml fleet/manifest.tsv fwaudit/policy/*.policy"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before the rollout" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
NOTAPPLIED='for p in /var/lib/pft-journalcap/manifest /etc/pft-journalcap.env /etc/systemd/journald.conf.d/pft-journalcap.conf /etc/systemd/system/pft-journalcap-upload-node.service; do sudo -n test -e $p && echo "present $p" || echo "absent $p"; done'
x "on validator '$NOTAPPLIED'; on sentry '$NOTAPPLIED'"
if [ "$UPDATE" = 1 ]; then
  check "UPDATE: journalcap applied on both hosts (manifest, conf, journald drop-in and units present)" "$([ "$(grep -c '^present ' <<<"$XOUT")" = 8 ] && echo 0 || echo 1)"
else
  check "journalcap not applied on either host (no manifest, conf, journald drop-in or units)" "$([ "$(grep -c '^absent ' <<<"$XOUT")" = 8 ] && echo 0 || echo 1)"
fi
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-journalcap\")] | length'"
check "live Prometheus has $([ "$UPDATE" = 1 ] && echo 'the' || echo 'no') pft-journalcap rule group$([ "$UPDATE" = 1 ] || echo ' yet')" "$([ "$XOUT" = "$UPDATE" ] && echo 0 || echo 1)"
x "grep -c '^journalcap ' fleet/manifest.tsv; grep -c journalcap.rules.yml alerts/prometheus.yml; grep -c pft_journalcap rulecheck/pft-rulecheck.conf.example; grep -c pft_journalcap rulecheck/pft-rulecheck.sentry.conf.example; grep -cE '^allow tcp 19533 v4 +@(sentry|validator) ' fwaudit/policy/validator.policy fwaudit/policy/sentry.policy | cut -d: -f2"
check "HEAD lists 4 journalcap manifest lines, the rule file, 3 + 2 rulecheck lines and 19533 in both fwaudit policies" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "4 1 3 2 1 1 " ] && echo 0 || echo 1)"
TOOLS='for c in zstd ufw python3 jq /lib/systemd/systemd-journal-upload /lib/systemd/systemd-journal-remote; do command -v $c >/dev/null && echo y; done | wc -l; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf; sudo -n test -f /etc/pft-logship/tls/host.key && echo tls'
x "on validator '$TOOLS'; on sentry '$TOOLS'"
check "zstd ufw python3 jq journal-upload journal-remote, a pft-rulecheck conf and the pft-logship TLS key on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 rc-conf tls 6 rc-conf tls " ] && echo 0 || echo 1)"
x "sudo -n pft-logship check | tail -1; R 'sudo -n pft-logship check | tail -1'"
check "pft-logship check PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-audittrail check | tail -2; R 'sudo -n pft-audittrail check | tail -2'"
check "pft-audittrail check PASS on both hosts (sealed system journal, journalctl --verify)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c; R 'sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c'; sudo -n sed -n 's/^TEXT_BUDGET=//p' /etc/pft-jobwatch.env"
JW_V="$(sed -n 1p <<<"$XOUT")"; JW_S="$(sed -n 2p <<<"$XOUT")"; JW_BUDGET="$(sed -n 3p <<<"$XOUT")"; JW_BUDGET="${JW_BUDGET:-61440}"
check "jobwatch textfiles have room for the new timers (validator $JW_V + 3x1200, sentry $JW_S + 2x1200 <= budget $JW_BUDGET / 61440)" "$([ $((JW_V + 3600)) -le "$JW_BUDGET" ] && [ $((JW_S + 2400)) -le 61440 ] && echo 0 || echo 1)"
x "sudo -n bash -c 'c=\"\$(sed -n \"s/^PULL_SSH=//p\" /etc/pft-statewatch.env | tr -d \"\\\"\")\"; [ -n \"\$c\" ] && \$c true' >/dev/null 2>&1 && echo pull-ssh-ok"
check "the pull's ssh command (pft-statewatch's PULL_SSH) reaches the sentry when run as root" "$(grep -qx pull-ssh-ok <<<"$XOUT" && echo 0 || echo 1)"
PLANENV='printf "HOST=%s\n" "$1" | sudo -n tee "$2" >/dev/null && sudo -n chmod 600 "$2"'
x "git archive $SHA journalcap logship | R 'rm -rf ~/$RDIR && mkdir -m 700 ~/$RDIR && tar -x -C ~/$RDIR' && echo copied"
check "git-archive copy of HEAD (journalcap + logship) on the sentry" "$(grep -qx copied <<<"$XOUT" && echo 0 || echo 1)"
for h in sentry validator; do
  # plan = apply --dry-run with a private, root-owned conf (HOST only); prints every body, changes nothing
  # shellcheck disable=SC2088  # the sentry path is expanded by the remote shell
  x "on $h 'e=\$(sudo -n mktemp); bash -c $(printf %q "$PLANENV") _ $h \$e; sudo -n env PFT_JC_ENV=\$e bash $([ $h = validator ] && echo "$REPO" || echo "~/$RDIR")/journalcap/pft-journalcap.sh plan; rc=\$?; sudo -n rm -f \$e; echo plan-rc=\$rc'"
  check "$h: pft-journalcap plan rc 0, ends 'dry-run: nothing changed', no address in the output" "$(grep -qx 'plan-rc=0' <<<"$XOUT" && grep -q '^dry-run: nothing changed$' <<<"$XOUT" && ! grep -qE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' <<<"$XOUT" && echo 0 || echo 1)"
done
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer (alert gates below fail closed)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
x "curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s $AM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | \"silence \\(.id[0:8]) by \\(.createdBy) ends \\(.endsAt) \\([.matchers[] | .name + (if .isRegex then \"=~\" else \"=\" end) + .value] | join(\",\"))\"'; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.labels.alertname) \(.state)\"' | sort | uniq -c"
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | grep -v "^silence " | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
OTHERSIL="$(head -1 <<<"$XOUT")"
[ "$UPDATE" = 1 ] && OTHERSIL="$(grep '^silence ' <<<"$XOUT" | grep -vc ' by journalcap-rollout ends ')"
check "no active silence$([ "$UPDATE" = 1 ] && echo ' except earlier journalcap-rollout ones'); only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$OTHERSIL" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot complete (2 nodes running, 2 config hashes)" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && [ "$(grep -cE ' config: [0-9a-f]{16}$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }
T0="$(date -u +%s)"

echo; echo "== 1. rollout silence (journald/bridge restart, new rules, files and timers; not the watchdog, not fwaudit)"
ends="$(date -u -d '+90 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK journalcap rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTJournalcap.*|PFTLogshipBroken|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedauditStale|PFTJob.*|PFTKeyEscrow.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "journalcap-rollout", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r '\"\(.id[0:8]) \(.status.state) ends \(.endsAt)\"'"
check "Alertmanager silence created and active until $ends (read back; never the watchdog)" "$(grep -q ' active ends ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] to the digest spool (ntfy.env -> throwaway topic as a guard, real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 75m --reason '$TASK journalcap rollout'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

echo; echo "== 3. pft-fleet: manifest (fleet), fwaudit policy, logship, journalcap programs, aptrust allowlist copy"
for a in fleet fwaudit logship journalcap aptrust; do
  x "sudo -n pft-fleet sync --addon $a --to $SHA --apply --reason '$TASK journalcap rollout: $a at $SHORT' | tail -4"
  check "fleet sync $a exit 0" "$XRC"
done
x "sha256sum journalcap/pft-journalcap.sh journalcap/journalcap_audit.py journalcap/journalcap_apply.sh journalcap/journalcap_archive.sh logship/pft-logship.sh | cut -c1-64; sudo -n sha256sum /usr/local/sbin/pft-journalcap /usr/local/lib/pft-journalcap/journalcap_audit.py /usr/local/lib/pft-journalcap/journalcap_apply.sh /usr/local/lib/pft-journalcap/journalcap_archive.sh /usr/local/sbin/pft-logship | cut -c1-64; R 'sudo -n sha256sum /usr/local/sbin/pft-journalcap /usr/local/lib/pft-journalcap/journalcap_audit.py /usr/local/lib/pft-journalcap/journalcap_apply.sh /usr/local/lib/pft-journalcap/journalcap_archive.sh /usr/local/sbin/pft-logship | cut -c1-64'"
check "installed pft-journalcap + library + pft-logship = repo bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 5 ] && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the first journald change (restore runs)"; exit 1; }
echo; echo "== 4. /etc/pft-journalcap.env (root 600; validator: PULL_SSH copied from pft-statewatch, not printed) + confhash BEFORE"
if [ "$UPDATE" = 1 ]; then
  x "R 'sudo -n grep -cx HOST=sentry /etc/pft-journalcap.env; sudo -n stat -c \"%a %U\" /etc/pft-journalcap.env'"
  check "UPDATE: sentry conf kept (HOST=sentry, root 600)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 600 root " ] && echo 0 || echo 1)"
  x "sudo -n bash -c 'grep -cx HOST=validator /etc/pft-journalcap.env; grep -c \"^PULL_SSH=\" /etc/pft-journalcap.env; stat -c \"%a %U\" /etc/pft-journalcap.env'"
  check "UPDATE: validator conf kept (HOST=validator + one PULL_SSH, root 600)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 1 600 root " ] && echo 0 || echo 1)"
else
x "R 'printf \"HOST=sentry\n\" | sudo -n tee /etc/pft-journalcap.env >/dev/null && sudo -n chmod 600 /etc/pft-journalcap.env && sudo -n stat -c \"%a %U %s\" /etc/pft-journalcap.env'"
check "sentry conf written (HOST=sentry)" "$XRC"
x "sudo -n bash -c 'printf \"HOST=validator\n\" > /etc/pft-journalcap.env && chmod 600 /etc/pft-journalcap.env && grep \"^PULL_SSH=\" /etc/pft-statewatch.env >> /etc/pft-journalcap.env; grep -c \"^PULL_SSH=\" /etc/pft-journalcap.env; stat -c \"%a %U\" /etc/pft-journalcap.env'"
check "validator conf: HOST=validator + one PULL_SSH, root 600" "$(grep -qx 1 <<<"$XOUT" && grep -qx '600 root' <<<"$XOUT" && echo 0 || echo 1)"
fi
for h in sentry validator; do
  x "JC $h confhash"
  printf '%s\n' "$XOUT" > "$SEC/confhash-$h-before"
  UFWB=$([ "$UPDATE" = 1 ] && echo present || echo absent)
  check "$h confhash BEFORE: every managed path listed, ufw rule $UFWB" "$([ "$XRC" = 0 ] && grep -q "ufw-rule-$UFWB" <<<"$XOUT" && echo 0 || echo 1)"
done

echo; echo "== 5. sentry: apply, then apply again (idempotent)"
x "JC sentry apply"
check "sentry apply exit 0, ends 'applied.'$([ "$UPDATE" = 1 ] && echo " (UPDATE: or 'already applied' when HEAD is live)")" "$([ "$XRC" = 0 ] && { grep -q '^applied\. ' <<<"$XOUT" || { [ "$UPDATE" = 1 ] && grep -q '^already applied: nothing changed$' <<<"$XOUT"; }; } && echo 0 || echo 1)"
x "JC sentry apply"
check "sentry re-apply exit 0: 'already applied: nothing changed'" "$([ "$XRC" = 0 ] && grep -q '^already applied: nothing changed$' <<<"$XOUT" && echo 0 || echo 1)"
x "JC sentry confhash"; printf '%s\n' "$XOUT" > "$SEC/confhash-sentry-after"
check "sentry confhash AFTER: ufw rule present" "$(grep -q 'ufw-rule-present' <<<"$XOUT" && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the validator (restore runs)"; exit 1; }

echo; echo "== 6. validator: apply, then apply again (idempotent)"
x "JC validator apply"
check "validator apply exit 0, ends 'applied.'$([ "$UPDATE" = 1 ] && echo " (UPDATE: or 'already applied' when HEAD is live)")" "$([ "$XRC" = 0 ] && { grep -q '^applied\. ' <<<"$XOUT" || { [ "$UPDATE" = 1 ] && grep -q '^already applied: nothing changed$' <<<"$XOUT"; }; } && echo 0 || echo 1)"
x "JC validator apply"
check "validator re-apply exit 0: 'already applied: nothing changed'" "$([ "$XRC" = 0 ] && grep -q '^already applied: nothing changed$' <<<"$XOUT" && echo 0 || echo 1)"
x "JC validator confhash"; printf '%s\n' "$XOUT" > "$SEC/confhash-validator-after"
check "validator confhash AFTER: ufw rule present" "$(grep -q 'ufw-rule-present' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 7. live state on both hosts: units, caps, node logs out of the system journal"
UNITS='systemctl is-active systemd-journald@pftnode.service pft-journalcap-remote-node.socket pft-journalcap-upload-node.service pft-journalcap-vacuum-node.timer pft-journalcap-archive.timer; for u in $(systemctl list-units --plain --no-legend "pft-logship-dockerlog@*" | awk "{print \$1}"); do echo "$(systemctl is-active $u) bridge LogNamespace=$(systemctl show -p LogNamespace --value $u)"; done'
UNITSOK='[ "$(grep -cx active <<<"$1")" = 5 ] && [ "$(grep -c "^active bridge LogNamespace=pftnode$" <<<"$1")" -ge 1 ] && ! grep -q "bridge LogNamespace=$" <<<"$1"'
for h in sentry validator; do
  # an upload started before the peer's receiver was ready sits in its RestartSec (10 s) as "activating": poll <= 60 s
  for i in $(seq 1 12); do o="$(on "$h" "$UNITS" 2>&1)"; bash -c "$UNITSOK" _ "$o" && break; sleep 5; done
  echo "($h: polled $i x 5 s)"
  x "on $h '$UNITS'"
  check "$h: namespace journald, receiver socket, upload, vacuum + archive timers active; every bridge active in namespace pftnode" "$([ "$(grep -cx active <<<"$XOUT")" = 5 ] && [ "$(grep -c '^active bridge LogNamespace=pftnode$' <<<"$XOUT")" -ge 1 ] && ! grep -q 'bridge LogNamespace=$' <<<"$XOUT" && echo 0 || echo 1)"
done
x "systemctl is-active pft-journalcap-pull@sentry.timer"
check "validator: pft-journalcap-pull@sentry.timer active" "$([ "$XOUT" = active ] && echo 0 || echo 1)"
UFWQ='sudo -n ufw status | grep -c "^19533/tcp .*ALLOW .*# pft-journalcap$"'
x "on sentry '$UFWQ'; on validator '$UFWQ'"
check "one UFW allow for 19533/tcp (peer address only, comment pft-journalcap) on each host" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 1 " ] && echo 0 || echo 1)"
NODEQ='s=$(date +%s); sleep 30; c=$(sudo -n docker ps --format "{{.Names}}" | grep -m1 "^postfiatd"); echo "system $(sudo -n journalctl -t $c --since @$s -q --no-pager | wc -l)"; echo "namespace $(sudo -n journalctl --namespace=pftnode -t $c --since @$s -q --no-pager | wc -l)"'
for h in sentry validator; do
  x "on $h '$NODEQ'"
  check "$h: node log lines of a 30 s window are in the namespace, none in the system journal" "$([ "$(awk '$1 == "system" {print $2}' <<<"$XOUT")" = 0 ] && [ "$(awk '$1 == "namespace" {print $2}' <<<"$XOUT")" -gt 0 ] && echo 0 || echo 1)"
done

echo; echo "== 8. marker routing (node marker -> namespace -> peer node store; audit marker -> system journal -> peer remote/)"
for h in sentry validator; do
  NM="jcmark-node-$RUN_ID-$h"; AMK="jcmark-sec-$RUN_ID-$h"
  x "on $h 'sudo -n systemd-run --wait -q -p LogNamespace=pftnode -p SyslogIdentifier=pft-jc-marker /bin/echo $NM; sudo -n auditctl -m $AMK; echo sent'"
  check "$h: node marker (transient unit in namespace pftnode) and audit marker (auditctl -m) sent" "$(grep -qx sent <<<"$XOUT" && echo 0 || echo 1)"
done
MARKQ='echo "ns $(sudo -n journalctl --namespace=pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx "$1")"; echo "sys-node $(sudo -n journalctl -t pft-jc-marker -q --no-pager -o cat | grep -c "$1")"; echo "sys-sec $(sudo -n journalctl _TRANSPORT=audit -q --no-pager -o cat --since -10min | grep -c "$2")"'
PEERQ='echo "peer-node $(sudo -n journalctl --directory=/var/log/journal/remote-pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx "$1")"; echo "peer-sec $(sudo -n journalctl --directory=/var/log/journal/remote _TRANSPORT=audit -q --no-pager -o cat --since -10min | grep -c "$2")"'
for h in sentry validator; do
  p=$([ $h = sentry ] && echo validator || echo sentry)
  NM="jcmark-node-$RUN_ID-$h"; AMK="jcmark-sec-$RUN_ID-$h"
  x "on $h 'bash -c $(printf %q "$MARKQ") _ $NM $AMK'"
  check "$h local: node marker once in the namespace, 0x in the system journal; audit marker in the system journal" "$([ "$(awk '$1 == "ns" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "sys-node" {print $2}' <<<"$XOUT")" = 0 ] && [ "$(awk '$1 == "sys-sec" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
  for i in $(seq 1 12); do
    o="$(on "$p" "bash -c $(printf %q "$PEERQ") _ $NM $AMK" 2>&1)"
    [ "$(awk '$1 == "peer-node" {print $2}' <<<"$o")" = 1 ] && [ "$(awk '$1 == "peer-sec" {print $2}' <<<"$o")" -ge 1 ] 2>/dev/null && break
    sleep 10
  done
  x "on $p 'bash -c $(printf %q "$PEERQ") _ $NM $AMK'"
  check "$h -> $p: node marker once in the peer's node store (separate pair), audit marker in the peer's received system journal" "$([ "$(awk '$1 == "peer-node" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "peer-sec" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
done

echo; echo "== 9. first archive + metrics run on both hosts, then the validator's pull of the sentry textfile"
ARCQ='sudo -n systemctl start pft-journalcap-archive.service; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-journalcap-archive.service; for s in local peer; do echo "$s parts $(sudo -n find /var/lib/pft-journalcap/archive/$s -name "*.export.zst" | wc -l) sums $(sudo -n sh -c "cd /var/lib/pft-journalcap/archive/$s && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1 && echo ok || echo bad")"; done'
for h in sentry validator; do
  x "on $h '$ARCQ'"
  check "$h: archive service Result=success; one part + valid SHA256SUMS for local and peer" "$(grep -qx 'Result=success' <<<"$XOUT" && [ "$(grep -cE '^(local|peer) parts [1-9][0-9]* sums ok$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
done
VACQ='sudo -n systemctl start pft-journalcap-vacuum-node.service; TZ=UTC systemctl show -p Result -p ConditionResult pft-journalcap-vacuum-node.service; sudo -n test -d /var/log/journal/remote-pftnode && echo store-present'
for h in sentry validator; do
  x "on $h '$VACQ'"
  check "$h: peer node-log vacuum Result=success (store present after the peer's upload)" "$(grep -qx 'Result=success' <<<"$XOUT" && grep -qx 'ConditionResult=yes' <<<"$XOUT" && grep -qx store-present <<<"$XOUT" && echo 0 || echo 1)"
done
x "sudo -n systemctl start pft-journalcap-pull@sentry.service; for n in validator sentry; do f=$TF/pft_journalcap_\$n.prom; echo \"\$n \$(stat -c %s \$f) \$(grep -c '^pft_journalcap_up{host=\"'\$n'\"} 1\$' \$f) \$(grep -cE '([0-9]{1,3}\\.){3}[0-9]{1,3}' \$f)\"; done"
check "validator holds both textfiles (< 32 KiB, up 1, no address)" "$([ "$(awk '$2 < 32768 && $3 == 1 && $4 == 0' <<<"$XOUT" | wc -l)" = 2 ] && echo 0 || echo 1)"

echo; echo "== 10. sealed journals, pft-logship, fwaudit on both hosts"
x "sudo -n pft-audittrail check | tail -2; R 'sudo -n pft-audittrail check | tail -2'"
check "pft-audittrail check PASS on both hosts (sealed system journal, journalctl --verify)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-logship check | tail -3; R 'sudo -n pft-logship check | tail -3'"
check "pft-logship check PASS on both hosts (bridge entries now read in DOCKER_NAMESPACE)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fwaudit audit | tail -1; R 'sudo -n pft-fwaudit audit | tail -1'"
check "pft-fwaudit audit PASS on both hosts (19533 declared and reachable from the peer only)" "$([ "$(grep -c 'PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 11. rulecheck lines + Prometheus reload (alerts/ is mounted at /etc/pft-alerts)"
x "sudo -n bash -c 'grep -q pft_journalcap /etc/pft-rulecheck.conf || grep pft_journalcap $REPO/rulecheck/pft-rulecheck.conf.example >> /etc/pft-rulecheck.conf; grep -n pft_journalcap /etc/pft-rulecheck.conf'"
x "git show $SHA:rulecheck/pft-rulecheck.sentry.conf.example | grep pft_journalcap | R 'sudo -n bash -c \"grep -q pft_journalcap /etc/pft-rulecheck.conf || cat >> /etc/pft-rulecheck.conf; grep -n pft_journalcap /etc/pft-rulecheck.conf\"'"
x "sudo -n grep -c pft_journalcap /etc/pft-rulecheck.conf; R 'sudo -n grep -c pft_journalcap /etc/pft-rulecheck.conf'"
check "rulecheck lines: validator 3, sentry 2" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "3 2 " ] && echo 0 || echo 1)"
x "sleep 30; curl -s $PROM/api/v1/query --data-urlencode 'query=count by (host) (pft_journalcap_up)' | jq -r '.data.result[] | \"\(.metric.host) \(.value[1])\"' | sort"
check "Prometheus scraped pft_journalcap_up for both hosts before the reload" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "sentry 1 validator 1 " ] && echo 0 || echo 1)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && for i in \$(seq 0 10 120); do sleep 10; s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-journalcap\") | .rules[] | [.name, .health, .state] | @tsv'); [ \"\$(grep -c '	ok	' <<<\"\$s\")\" = 3 ] && break; done; curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess; echo \"\$s\""
check "config reload ok, 3 journalcap rules loaded, health ok" "$(grep -qx true <<<"$XOUT" && [ "$(grep -cE '^PFTJournalcap[A-Za-z]+	ok	' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
AMT='sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml'
x "$AMT alertname=PFTJournalcapRetentionShort severity=warning host=validator; $AMT alertname=PFTJournalcapArchiveStale severity=warning host=sentry; $AMT alertname=PFTJournalcapMetricsStale severity=warning host=sentry"
check "routing: all three journalcap alerts -> digest (no page)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "digest digest digest " ] && echo 0 || echo 1)"

echo; echo "== 12. new units/timers + conf: pft-schedaudit accept + collect, jobwatch inventory, then pft-integrity accept, both hosts"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160; R 'sudo -n pft-schedaudit audit' | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-journalcap units + timers' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-journalcap units + timers' | tail -2; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'journalcap|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'journalcap|SUMMARY' | cut -c1-200"
check "jobwatch lists the journalcap timers (validator 3, sentry 2)" "$([ "$(grep -c 'journalcap' <<<"$XOUT")" -ge 5 ] && echo 0 || echo 1)"
x "sudo -n pft-keyescrow escrow 2>&1 | tail -1"
check "pft-keyescrow escrow PASS (apply rewrote the logship conf with DOCKER_NAMESPACE: re-seal both directions)" "$(grep -q '^RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-keyescrow.service'; sudo -n systemctl start pft-keyescrow.service pft-keyescrow-pull.service; grep -h '^pft_keyescrow_drift_items' $TF/pft_keyescrow.prom $TF/pft_keyescrow_sentry.prom"
check "keyescrow inventories re-run on both hosts and the sentry's pulled: drift_items 0 for validator and sentry" "$([ "$(grep -c '} 0$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -60"
x "sudo -n pft-integrity accept --reason '$TASK: journalcap $SHORT applied (journald caps, node namespace, units, ufw 19533, conf, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -60"
x "R \"sudo -n pft-integrity accept --reason '$TASK: journalcap $SHORT applied (journald caps, node namespace, units, ufw 19533, conf, rulecheck.conf, sched items)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 13. fleet skew, aptrust, confinement, rulecheck"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, journalcap + logship + fwaudit CURRENT on both hosts" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *(validator|sentry) +(journalcap|logship|fwaudit) +CURRENT' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail" "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(WARN|FAIL) ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-apparmor audit | grep -E 'denials|RESULT'; sudo -n pft-seccomp audit | grep -E 'RESULT'; R 'sudo -n pft-apparmor audit | grep -E \"denials|RESULT\"; sudo -n pft-seccomp audit | grep -E RESULT'"
check "AppArmor + seccomp audits PASS on both hosts with 0 denials (journalcap never enters a node container)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && [ "$(grep -c ' 0 DENIED events' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |journalcap'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "R 's=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat' | grep -E '^RESULT |journalcap'"
check "sentry pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-rulecheck-pull.service pft-jobwatch.service; R 'sudo -n systemctl start pft-jobwatch.service'; sudo -n systemctl start pft-jobwatch-pull.service; echo pulled"

echo; echo "== 14. AFTER: node continuity over the run, no node restart, no node config change"
DUR=$(( $(date -u +%s) - T0 + 60 ))
x "curl -s $PROM/api/v1/query --data-urlencode 'query=min by (container) (min_over_time(pft_statewatch_server_state{state=\"full\"}[${DUR}s]))' | jq -r '.data.result[] | \"\(.metric.container) min_full=\(.value[1])\"' | sort; curl -s $PROM/api/v1/query --data-urlencode 'query=count_over_time(pft_statewatch_server_state{state=\"full\"}[${DUR}s])' | jq -r '.data.result[] | \"\(.metric.container) samples=\(.value[1])\"' | sort"
check "both nodes full in every statewatch sample of the run (${DUR}s)" "$([ "$(grep -cE '^postfiatd(-sentry)? min_full=1$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^postfiatd(-sentry)? samples=[1-9][0-9]*$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount and config hashes identical to BEFORE on both hosts" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the rollout" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
echo "confhash BEFORE / AFTER (sha256 + mode per managed path; published in data/):"
for h in sentry validator; do for s in before after; do echo "--- $h $s"; red < "$SEC/confhash-$h-$s"; done; done

echo; echo "== 15. end window, restore the real target, keyescrow, read back the throwaway and every operator topic"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n awk -F '\t' -v s=$since '\$1 >= s && \$3 == \"maint\" {print \$1, \$2, \$4}' /var/lib/pft-push/spool.tsv"
check "the [MAINT] start and end lines of this window are in the digest spool (pft-push, no push)" "$(grep -q ' \[MAINT\] start validator$' <<<"$XOUT" && grep -q ' \[MAINT\] end validator$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -c 'select(.event == \"message\")' | wc -l"
check "the throwaway topic received no message either" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
AL='Journalcap|Logship|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp|Privesc|Fwaudit|AuditTrail'
# warm-up: a new node namespace / peer node store has < 1 h of data, so PFTJournalcapRetentionShort is PENDING (for: 2h)
# until the next hourly metrics run grades it; it may be pending here, never firing
WARM='select((.labels.alertname == "PFTJournalcapRetentionShort" and .state == "pending") | not)'
x "for i in \$(seq 0 15 150); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"$AL\")) | $WARM] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"$AL\")) | \"still: \\(.labels.alertname) \\(.labels.host // .labels.instance) \\(.labels.rule // \"-\") \\(.state)\"' | sort | uniq -c; echo \$n"
check "no journalcap/logship/rulecheck/fleet/aptrust/sched/jobwatch/keyescrow/confinement/privesc/fwaudit alert pending or firing (warm-up: PFTJournalcapRetentionShort may be pending, not firing; silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l; R 'systemctl list-units --all --no-legend \"run-u*.service\" \"run-u*.timer\" | wc -l; ls -d ~/pft-journalcap-* 2>/dev/null | wc -l'"
check "no transient run-u services/timers on either host, no copy left on the sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo "markers of this run (the AFTER run looks for them in the archives): run id $RUN_ID"
echo; echo "rollout done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
