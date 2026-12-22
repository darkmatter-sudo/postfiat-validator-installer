#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; remote commands are single-quoted on purpose
# Recorded AFTER run of journalcap (card step 4, second half, task_75c1d1a3): at least 12 h after the two-host rollout
# (logs/03-rollout.log), (A) read-only retention results on both hosts, then (B) a sentry rollback / re-apply with
# SHA256 equality. Built from ./rollout.sh (same helpers, redaction, silence, pft-maint window and read-backs).
# postfiatd is never restarted or entered (node state from the validator's host RPC port and Prometheus).
#   0. preflight (read-only): HEAD = pushed main in the live checkout, >= 12 h since the rollout ended, integrity PASS,
#      nodes full, journalcap applied on both hosts with HEAD's program bytes, sentry `rollback --dry-run` rc 0,
#      operator topics, alerts, node snapshot.
#   A1. `pft-journalcap audit` on both hosts: text + facts (data/after-<host>.json), rc 0, offline re-grade PASS.
#   A2. the rollout's markers 12 h later: node markers in the namespace + the peer's node store; audit markers in the
#       hourly security archive of the origin host (local) and of the peer (peer).
#   A3. archive continuity (hourly parts since the rollout, SHA256SUMS), no journalcap alert fired in the window.
#   A4. node continuity over the window (Prometheus), node not restarted since before the rollout.
#   A5. sealed journals (pft-audittrail), pft-logship, pft-fwaudit, pft-integrity on both hosts.
#   B1. silence + pft-maint window ([MAINT] to the digest spool, ntfy.env -> throwaway as a guard).
#   B2. sentry confhash APPLIED + the apply manifest (original sha256 recorded before the first write).
#   B3. sentry rollback; confhash ROLLED-BACK == the manifest's original state for every path apply wrote, all other
#       managed paths unchanged, UFW rule gone; rolled-back live state (units off, node lines back in the system journal).
#   B4. sentry re-apply + idempotent re-apply; confhash RE-APPLIED == APPLIED (sha256 of both listings equal).
#   B5. live state again, marker routing, archive + pull, sentry audit PASS.
#   B6. integrity/schedaudit/keyescrow/fwaudit/logship/audittrail on both hosts.  B7. node continuity, restore, read-backs.
#   bash journalcap/drill/after.sh 2>&1 | tee LOG     (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash journalcap/drill/after.sh   (step 0 only; changes nothing)
#   A_ONLY=1 bash journalcap/drill/after.sh           (steps 0 + A only; read-only on both hosts, writes data/after-*.json)
# Env: ROLLOUT_RUN_ID + ROLLOUT_END (UTC, from logs/03-rollout.log), KNOWN_PENDING (alert names accepted by the
#      preflight), RUN_ID (marker id of this run)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
TASK=task_75c1d1a3
KNOWN_PENDING="${KNOWN_PENDING:-}"
ROLLOUT_RUN_ID="${ROLLOUT_RUN_ID:-20261221T173703Z}"
ROLLOUT_END="${ROLLOUT_END:-2026-12-21T17:52:44Z}"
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
srv_state() {
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
node_snap() {
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  local cv='{{range .Mounts}}{{if eq .Destination "/etc/postfiatd"}}{{.Source}}{{end}}{{end}}'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "validator config: $(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")"
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
  echo "sentry config: $(R "sudo -n bash -c $(printf %q "find \"\$(docker inspect -f '$cv' postfiatd-sentry)\" -maxdepth 1 -type f -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")")"
}
on() { if [ "$1" = validator ]; then bash -c "$2"; else R "bash -c $(printf %q "$2")"; fi; }
JC() {
  if [ "$1" = validator ]; then sudo -n bash "$REPO/journalcap/pft-journalcap.sh" "${@:2}"
  else R "sudo -n bash ~/$RDIR/journalcap/pft-journalcap.sh ${*:2}"; fi
}
peer_of() { [ "$1" = sentry ] && echo validator || echo sentry; }

echo "journalcap AFTER run (12 h retention + sentry rollback/re-apply) - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - run id $RUN_ID - rollout run id $ROLLOUT_RUN_ID ended $ROLLOUT_END"
python3 -u "$REDACT" control --literals "$LIT" | tail -1
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum journalcap/pft-journalcap.sh journalcap/journalcap_*.sh journalcap/journalcap_audit.py journalcap/drill/after.sh logship/pft-logship.sh"
x "grep -n 'rollout done' journalcap/logs/03-rollout.log; grep -c 'run id $ROLLOUT_RUN_ID' journalcap/logs/03-rollout.log"
END_S="$(date -u -d "$ROLLOUT_END" +%s 2>/dev/null || echo 0)"; AGE=$(( $(date -u +%s) - END_S ))
check "the rollout (logs/03, run id $ROLLOUT_RUN_ID) ended $ROLLOUT_END, $((AGE / 60)) min ago (>= 12 h)" "$([ "$END_S" -gt 0 ] && [ "$AGE" -ge 43200 ] && grep -q "rollout done ${ROLLOUT_END}: 0 check(s) failed -> PASS" <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
APPLIED='for p in /var/lib/pft-journalcap/manifest /etc/pft-journalcap.env /etc/systemd/journald.conf.d/pft-journalcap.conf /etc/systemd/system/pft-journalcap-upload-node.service; do sudo -n test -e $p && echo "present $p" || echo "absent $p"; done'
x "on validator '$APPLIED'; on sentry '$APPLIED'"
check "journalcap applied on both hosts (manifest, conf, journald drop-in, upload unit)" "$([ "$(grep -c '^present ' <<<"$XOUT")" = 8 ] && echo 0 || echo 1)"
INST='sudo -n sha256sum /usr/local/sbin/pft-journalcap /usr/local/lib/pft-journalcap/journalcap_audit.py /usr/local/lib/pft-journalcap/journalcap_apply.sh /usr/local/lib/pft-journalcap/journalcap_archive.sh /usr/local/sbin/pft-logship | cut -c1-64'
x "sha256sum journalcap/pft-journalcap.sh journalcap/journalcap_audit.py journalcap/journalcap_apply.sh journalcap/journalcap_archive.sh logship/pft-logship.sh | cut -c1-64; $INST; R '$INST'"
check "installed pft-journalcap + library + pft-logship = HEAD bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 5 ] && echo 0 || echo 1)"
x "git archive $SHA journalcap logship | R 'rm -rf ~/$RDIR && mkdir -m 700 ~/$RDIR && tar -x -C ~/$RDIR' && echo copied"
check "git-archive copy of HEAD (journalcap + logship) on the sentry" "$(grep -qx copied <<<"$XOUT" && echo 0 || echo 1)"
x "JC sentry rollback --dry-run; echo rc=\$?"
check "sentry rollback --dry-run rc 0, no address in the output" "$(grep -qx 'rc=0' <<<"$XOUT" && ! grep -qE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' <<<"$XOUT" && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
# names of pre-existing alerts are not printed (some describe open findings, rule: publish counts only)
# shellcheck disable=SC2034  # read by the eval inside x()
KNOWN_RE="^(PFTAlertPipelineWatchdog$(for a in $KNOWN_PENDING; do printf '|%s' "$a"; done))\$"
x "curl -s $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | .labels.alertname' > \$SEC/alerts; echo \"pre-existing (watchdog + KNOWN_PENDING) alerts: \$(grep -cE \"\$KNOWN_RE\" \$SEC/alerts) (names not printed)\"; grep -vE \"\$KNOWN_RE\" \$SEC/alerts | sort | uniq -c | sed 's/^/other: /'"
echo "KNOWN_PENDING: $(wc -w <<<"$KNOWN_PENDING") alert name(s) accepted by the preflight (not printed)"
UNK="$(grep -c '^other: ' <<<"$XOUT")"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "node snapshot complete (2 nodes running, 2 config hashes)" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && [ "$(grep -cE ' config: [0-9a-f]{16}$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before anything else"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping ($FAILS failed)"; exit 0; }

echo; echo "== A1. AFTER audit on both hosts (text; facts saved to journalcap/data/after-<host>.json, re-graded offline)"
for h in validator sentry; do
  x "JC $h audit; echo rc=\$?"
  check "$h: pft-journalcap audit rc 0, RESULT: PASS fails=0" "$(grep -qx 'rc=0' <<<"$XOUT" && grep -qx 'RESULT: PASS fails=0' <<<"$XOUT" && echo 0 || echo 1)"
  # shellcheck disable=SC2088  # the sentry path is expanded by the remote shell
  on "$h" "f=\$(sudo -n mktemp); sudo -n bash $([ $h = validator ] && echo "$REPO" || echo "~/$RDIR")/journalcap/pft-journalcap.sh audit --save-facts \$f >/dev/null 2>&1; sudo -n cat \$f; sudo -n rm -f \$f" > "journalcap/data/after-$h.json"
  x "python3 -I journalcap/journalcap_audit.py grade journalcap/data/after-$h.json | tail -1; sha256sum journalcap/data/after-$h.json | cut -c1-64; jq -r '.captured_utc' journalcap/data/after-$h.json | head -1"
  check "$h: offline re-grade of data/after-$h.json RESULT: PASS fails=0" "$(grep -qx 'RESULT: PASS fails=0' <<<"$XOUT" && echo 0 || echo 1)"
  mid="$(on "$h" 'cat /etc/machine-id')"
  check "$h: facts file has numbers only (no path, no machine id)" "$(! grep -Eq "/|$mid" "journalcap/data/after-$h.json"; echo $?)"
done

echo; echo "== A2. the rollout's markers (run id $ROLLOUT_RUN_ID) >= 12 h later"
for h in sentry validator; do
  p=$(peer_of $h); NM="jcmark-node-$ROLLOUT_RUN_ID-$h"; AMK="jcmark-sec-$ROLLOUT_RUN_ID-$h"
  x "on $h 'echo \"ns \$(sudo -n journalctl --namespace=pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx $NM)\"; echo \"archive-local \$(sudo -n sh -c \"ls /var/lib/pft-journalcap/archive/local/*.export.zst | xargs zstdcat -q | grep -ac $AMK\")\"'"
  check "$h: own node marker once in its namespace; own audit marker in its local security archive" "$([ "$(awk '$1 == "ns" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "archive-local" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
  x "on $p 'echo \"peer-node \$(sudo -n journalctl --directory=/var/log/journal/remote-pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx $NM)\"; echo \"archive-peer \$(sudo -n sh -c \"ls /var/lib/pft-journalcap/archive/peer/*.export.zst | xargs zstdcat -q | grep -ac $AMK\")\"'"
  check "$h -> $p: node marker once in the peer's node store; audit marker in the peer's security archive (peer/)" "$([ "$(awk '$1 == "peer-node" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "archive-peer" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
done

echo; echo "== A3. archive continuity since the rollout, no journalcap alert fired in the window"
ARCQ='for s in local peer; do d=/var/lib/pft-journalcap/archive/$s; echo "$s hourly-parts-since-rollout $(sudo -n ls $d | grep -cE "^[0-9]{8}T[0-9]{6}Z\.export\.zst$" | tr -d " ") newer $(sudo -n find $d -name "*.export.zst" -newermt "@$1" | wc -l) sums $(sudo -n sh -c "cd $d && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1 && echo ok || echo bad")"; done; TZ=UTC systemctl show -p Result pft-journalcap-archive.service'
HOURS=$(( ( $(date -u +%s) - END_S ) / 3600 ))
for h in sentry validator; do
  x "on $h 'bash -c $(printf %q "$ARCQ") _ $END_S'"
  check "$h: >= $HOURS hourly parts written after the rollout for local and peer, SHA256SUMS valid, last archive run Result=success" "$([ "$(awk -v n="$HOURS" '$5 >= n && $7 == "ok"' <<<"$XOUT" | wc -l)" = 2 ] && grep -qx 'Result=success' <<<"$XOUT" && echo 0 || echo 1)"
done
W=$(( $(date -u +%s) - END_S ))
x "curl -s $PROM/api/v1/query --data-urlencode 'query=max_over_time(ALERTS{alertname=~\"PFTJournalcap.*\",alertstate=\"firing\"}[${W}s])' | jq -r '.data.result | length'; curl -s $PROM/api/v1/query --data-urlencode 'query=min by (host) (min_over_time(pft_journalcap_up[${W}s]))' | jq -r '.data.result[] | \"\(.metric.host) up_min=\(.value[1])\"' | sort"
check "no PFTJournalcap* alert firing at any point since the rollout end (${W}s); pft_journalcap_up never 0 for either host" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$(grep -cE '^(sentry|validator) up_min=1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== A4. node continuity over the window (since the rollout end)"
x "curl -s $PROM/api/v1/query --data-urlencode 'query=min by (container) (min_over_time(pft_statewatch_server_state{state=\"full\"}[${W}s]))' | jq -r '.data.result[] | \"\(.metric.container) min_full=\(.value[1])\"' | sort; curl -s $PROM/api/v1/query --data-urlencode 'query=count_over_time(pft_statewatch_server_state{state=\"full\"}[${W}s])' | jq -r '.data.result[] | \"\(.metric.container) samples=\(.value[1])\"' | sort"
check "both nodes full in every statewatch sample since the rollout end" "$([ "$(grep -cE '^postfiatd(-sentry)? min_full=1$' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^postfiatd(-sentry)? samples=[1-9][0-9]*$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
RS="$(date -u -d "${ROLLOUT_RUN_ID:0:8} ${ROLLOUT_RUN_ID:9:2}:${ROLLOUT_RUN_ID:11:2}:${ROLLOUT_RUN_ID:13:2}" +%s)"
NOLD=0
while read -r st; do [ "$(date -u -d "$st" +%s)" -lt "$RS" ] && NOLD=$((NOLD + 1)); done < <(sed -n 's/.* started=\([^ ]*\) .*/\1/p' <<<"$BEFORE_SNAP")
check "both node containers started before the rollout began (no node restart since), restarts unchanged" "$([ "$NOLD" = 2 ] && echo 0 || echo 1)" "$NOLD of 2"

echo; echo "== A5. sealed journals, pft-logship, pft-fwaudit on both hosts"
x "sudo -n pft-audittrail check | tail -2; R 'sudo -n pft-audittrail check | tail -2'"
check "pft-audittrail check PASS on both hosts (sealed system journal, journalctl --verify)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-logship check | tail -1; R 'sudo -n pft-logship check | tail -1'"
check "pft-logship check PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-fwaudit audit | tail -1; R 'sudo -n pft-fwaudit audit | tail -1'"
check "pft-fwaudit audit PASS on both hosts" "$([ "$(grep -c 'PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "a retention check failed - stopping before the sentry rollback"; exit 1; }
[ "${A_ONLY:-0}" = 1 ] && { echo "A_ONLY: stopping before the sentry rollback (read-only part done, fails=$FAILS)"; exit 0; }
T0="$(date -u +%s)"

echo; echo "== B1. silence (rollback/re-apply side effects; never the watchdog) + pft-maint window with a throwaway target"
ends="$(date -u -d '+60 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK journalcap sentry rollback/re-apply $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTJournalcap.*|PFTLogshipBroken|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedauditStale|PFTJob.*|PFTKeyEscrow.*|PFTFwaudit.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "journalcap-after", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r '\"\(.id[0:8]) \(.status.state) ends \(.endsAt)\"'"
check "Alertmanager silence created and active until $ends (read back; never the watchdog)" "$(grep -q ' active ends ' <<<"$XOUT" && echo 0 || echo 1)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK journalcap sentry rollback/re-apply'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"
[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the rollback (restore runs)"; exit 1; }

echo; echo "== B2. sentry confhash APPLIED + the apply manifest (state of each path before apply's first write)"
x "JC sentry confhash"; printf '%s\n' "$XOUT" > "$SEC/applied"
check "sentry confhash APPLIED: exit 0, UFW rule present" "$([ "$XRC" = 0 ] && grep -q 'ufw-rule-present' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n cat /var/lib/pft-journalcap/manifest'"; printf '%s\n' "$XOUT" > "$SEC/manifest"
check "manifest read: every line 'existed PATH SHA256' or 'absent PATH -' (or the ufw marker)" "$([ "$XRC" = 0 ] && [ -s "$SEC/manifest" ] && ! grep -vE '^(existed /[^ ]+ [0-9a-f]{64}|absent (/[^ ]+|ufw:[0-9]+) -)$' "$SEC/manifest" && echo 0 || echo 1)"

echo; echo "== B3. sentry rollback; confhash ROLLED-BACK vs the manifest"
x "JC sentry rollback"
check "sentry rollback exit 0, ends 'rolled back.'" "$([ "$XRC" = 0 ] && grep -q '^rolled back\. ' <<<"$XOUT" && echo 0 || echo 1)"
x "JC sentry confhash"; printf '%s\n' "$XOUT" > "$SEC/rolledback"
cmp_manifest() { # every manifest path: existed -> same sha256 now; absent -> ABSENT now; ufw -> absent; others unchanged
  local kind p sum now ok=0 n=0
  while read -r kind p sum; do
    n=$((n + 1))
    case "$kind:$p" in
      *:ufw:*) if grep -q '^ufw-rule-absent ' "$SEC/rolledback"; then echo "same    $p rule absent again"; else echo "DIFF    $p rule still present"; ok=1; fi ;;
      existed:*) now="$(awk -v p="$p" '$3 == p {print $1}' "$SEC/rolledback")"
        if [ "$now" = "$sum" ]; then echo "same    $p ${sum:0:16}"; else echo "DIFF    $p want ${sum:0:16} got ${now:0:16}"; ok=1; fi ;;
      absent:*) now="$(awk -v p="$p" '$NF == p {print $1}' "$SEC/rolledback")"
        if [ "$now" = ABSENT ]; then echo "same    $p ABSENT"; else echo "DIFF    $p want ABSENT got ${now:0:16}"; ok=1; fi ;;
    esac
  done < "$SEC/manifest"
  # managed paths apply never wrote (programs installed earlier by pft-fleet): untouched by the rollback
  while read -r p; do
    if [ "$(grep -F " $p" "$SEC/applied")" = "$(grep -F " $p" "$SEC/rolledback")" ]; then echo "kept    $p (not written by apply)"; else echo "DIFF    $p changed although apply never wrote it"; ok=1; fi
  done < <(awk '{print $NF}' "$SEC/applied" | grep '^/' | grep -vxF -f <(awk '{print $2}' "$SEC/manifest"))
  echo "manifest lines $n"; return $ok
}
x "cmp_manifest"
check "ROLLED-BACK == original: every path apply wrote has its pre-apply sha256 again (or is absent again), UFW rule gone, every other managed path unchanged" "$XRC"
x "sha256sum $SEC/applied $SEC/rolledback | sed 's#$SEC/##'"
ROLLQ='for u in pft-journalcap-upload-node.service pft-journalcap-remote-node.socket pft-journalcap-archive.timer pft-journalcap-vacuum-node.timer; do echo "enabled: $u $(systemctl is-enabled $u 2>/dev/null || echo no-unit-file)"; done; for u in $(systemctl list-units --plain --no-legend "pft-logship-dockerlog@*" | awk "{print \$1}"); do echo "$(systemctl is-active $u) bridge LogNamespace=$(systemctl show -p LogNamespace --value $u)"; done; sudo -n ufw status | grep -c "^19533/tcp" | sed "s/^/ufw19533 /"'
x "on sentry '$ROLLQ'"
check "sentry rolled back live: the 4 journalcap units have no unit file, bridges active in the system journal (no LogNamespace), no 19533 UFW rule" "$([ "$(grep -cE '^enabled: pft-journalcap-[a-z-]+\.(service|socket|timer) no-unit-file$' <<<"$XOUT")" = 4 ] && [ "$(grep -c '^active bridge LogNamespace=$' <<<"$XOUT")" -ge 1 ] && ! grep -q 'LogNamespace=pftnode' <<<"$XOUT" && grep -qx 'ufw19533 0' <<<"$XOUT" && echo 0 || echo 1)"
# the log bridge resumes with `docker logs --since` and writes nothing for up to ~70 s after a restart (seen on the
# sentry), so wait until the expected store ($1) has node lines from after the mark, at most 180 s, then count both
NODEQ='want=$1; s=$(date +%s); c=$(sudo -n docker ps --format "{{.Names}}" | grep -m1 "^postfiatd"); for i in $(seq 1 18); do sleep 10; sy=$(sudo -n journalctl -t $c --since @$s -q --no-pager | wc -l); ns=$(sudo -n journalctl --namespace=pftnode -t $c --since @$s -q --no-pager 2>/dev/null | wc -l); if [ "$want" = system ]; then [ "$sy" -gt 0 ] && break; else [ "$ns" -gt 0 ] && break; fi; done; echo "waited $((i * 10)) s for $want"; echo "system $sy"; echo "namespace $ns"'
x "on sentry 'bash -c $(printf %q "$NODEQ") _ system'"
check "sentry rolled back: node log lines since the mark are in the system journal again, none in the namespace" "$([ "$(awk '$1 == "system" {print $2}' <<<"$XOUT")" -gt 0 ] && [ "$(awk '$1 == "namespace" {print $2}' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "R 'sudo -n pft-logship check | tail -1'"
check "sentry pft-logship check PASS in the rolled-back state (restored conf, bridge lines in the system journal)" "$(grep -q 'RESULT: PASS' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== B4. sentry re-apply + idempotent re-apply; confhash RE-APPLIED == APPLIED"
x "JC sentry apply"
check "sentry re-apply exit 0, ends 'applied.'" "$([ "$XRC" = 0 ] && grep -q '^applied\. ' <<<"$XOUT" && echo 0 || echo 1)"
x "JC sentry apply"
check "sentry second apply exit 0: 'already applied: nothing changed'" "$([ "$XRC" = 0 ] && grep -q '^already applied: nothing changed$' <<<"$XOUT" && echo 0 || echo 1)"
x "JC sentry confhash"; printf '%s\n' "$XOUT" > "$SEC/reapplied"
x "diff $SEC/applied $SEC/reapplied && echo identical; sha256sum $SEC/applied $SEC/reapplied | sed 's#$SEC/##'"
check "confhash RE-APPLIED byte-identical to APPLIED (diff empty, same sha256 of the listing)" "$([ "$XRC" = 0 ] && [ "$(sha256sum < "$SEC/applied")" = "$(sha256sum < "$SEC/reapplied")" ] && echo 0 || echo 1)"
echo "confhash APPLIED / ROLLED-BACK / RE-APPLIED and the manifest (sha256 + mode per managed path):"
for s in manifest applied rolledback reapplied; do echo "--- sentry $s"; red < "$SEC/$s"; done

echo; echo "== B5. live state after the re-apply: units, node namespace, marker routing, archive + pull, audit"
UNITS='systemctl is-active systemd-journald@pftnode.service pft-journalcap-remote-node.socket pft-journalcap-upload-node.service pft-journalcap-vacuum-node.timer pft-journalcap-archive.timer; for u in $(systemctl list-units --plain --no-legend "pft-logship-dockerlog@*" | awk "{print \$1}"); do echo "$(systemctl is-active $u) bridge LogNamespace=$(systemctl show -p LogNamespace --value $u)"; done'
UNITSOK='[ "$(grep -cx active <<<"$1")" = 5 ] && [ "$(grep -c "^active bridge LogNamespace=pftnode$" <<<"$1")" -ge 1 ] && ! grep -q "bridge LogNamespace=$" <<<"$1"'
for h in sentry validator; do
  for i in $(seq 1 12); do o="$(on "$h" "$UNITS" 2>&1)"; bash -c "$UNITSOK" _ "$o" && break; sleep 5; done
  echo "($h: polled $i x 5 s)"
  x "on $h '$UNITS'"
  check "$h: namespace journald, receiver socket, upload, vacuum + archive timers active; every bridge in namespace pftnode" "$([ "$(grep -cx active <<<"$XOUT")" = 5 ] && [ "$(grep -c '^active bridge LogNamespace=pftnode$' <<<"$XOUT")" -ge 1 ] && ! grep -q 'bridge LogNamespace=$' <<<"$XOUT" && echo 0 || echo 1)"
done
x "on sentry 'bash -c $(printf %q "$NODEQ") _ namespace'"
check "sentry re-applied: node log lines since the mark in the namespace, none in the system journal" "$([ "$(awk '$1 == "system" {print $2}' <<<"$XOUT")" = 0 ] && [ "$(awk '$1 == "namespace" {print $2}' <<<"$XOUT")" -gt 0 ] && echo 0 || echo 1)"
MARKQ='echo "ns $(sudo -n journalctl --namespace=pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx "$1")"; echo "sys-node $(sudo -n journalctl -t pft-jc-marker -q --no-pager -o cat | grep -c "$1")"; echo "sys-sec $(sudo -n journalctl _TRANSPORT=audit -q --no-pager -o cat --since -10min | grep -c "$2")"'
PEERQ='echo "peer-node $(sudo -n journalctl --directory=/var/log/journal/remote-pftnode -t pft-jc-marker -q --no-pager -o cat | grep -cx "$1")"; echo "peer-sec $(sudo -n journalctl --directory=/var/log/journal/remote _TRANSPORT=audit -q --no-pager -o cat --since -10min | grep -c "$2")"'
for h in sentry validator; do
  NM="jcmark-node-$RUN_ID-$h"; AMK="jcmark-sec-$RUN_ID-$h"; p=$(peer_of $h)
  x "on $h 'sudo -n systemd-run --wait -q -p LogNamespace=pftnode -p SyslogIdentifier=pft-jc-marker /bin/echo $NM; sudo -n auditctl -m $AMK; echo sent'"
  check "$h: node marker (transient unit in namespace pftnode) and audit marker (auditctl -m) sent" "$(grep -qx sent <<<"$XOUT" && echo 0 || echo 1)"
  x "on $h 'bash -c $(printf %q "$MARKQ") _ $NM $AMK'"
  check "$h local: node marker once in the namespace, 0x in the system journal; audit marker in the system journal" "$([ "$(awk '$1 == "ns" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "sys-node" {print $2}' <<<"$XOUT")" = 0 ] && [ "$(awk '$1 == "sys-sec" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
  for i in $(seq 1 12); do
    o="$(on "$p" "bash -c $(printf %q "$PEERQ") _ $NM $AMK" 2>&1)"
    [ "$(awk '$1 == "peer-node" {print $2}' <<<"$o")" = 1 ] && [ "$(awk '$1 == "peer-sec" {print $2}' <<<"$o")" -ge 1 ] 2>/dev/null && break
    sleep 10
  done
  x "on $p 'bash -c $(printf %q "$PEERQ") _ $NM $AMK'"
  check "$h -> $p: node marker once in the peer's node store, audit marker in the peer's received system journal" "$([ "$(awk '$1 == "peer-node" {print $2}' <<<"$XOUT")" = 1 ] && [ "$(awk '$1 == "peer-sec" {print $2}' <<<"$XOUT")" -ge 1 ] && echo 0 || echo 1)"
done
x "R 'sudo -n systemctl start pft-journalcap-archive.service; TZ=UTC systemctl show -p Result pft-journalcap-archive.service'; sudo -n systemctl start pft-journalcap-pull@sentry.service; f=$TF/pft_journalcap_sentry.prom; echo \"pulled \$(stat -c %s \$f) \$(grep -c '^pft_journalcap_up{host=\"sentry\"} 1\$' \$f) \$(grep -cE '([0-9]{1,3}\\.){3}[0-9]{1,3}' \$f)\""
check "sentry archive + metrics run Result=success; the validator pulled a fresh sentry textfile (< 32 KiB, up 1, no address)" "$(grep -qx 'Result=success' <<<"$XOUT" && awk '$1 == "pulled" && $2 < 32768 && $3 == 1 && $4 == 0' <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
x "JC sentry audit | tail -1"
check "sentry audit after the re-apply: RESULT: PASS fails=0 (data kept through the rollback)" "$(grep -qx 'RESULT: PASS fails=0' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== B6. integrity, schedaudit, keyescrow, fwaudit, logship, sealed journals on both hosts"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
if ! grep -q 'RESULT: PASS' <<<"$XOUT"; then
  x "R \"sudo -n pft-integrity accept --reason '$TASK: journalcap sentry rollback + re-apply at $SHORT (same bytes; unit links re-created)'\" | tail -2"
fi
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed (same units as before the rollback)" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-keyescrow.service'; sudo -n systemctl start pft-keyescrow.service pft-keyescrow-pull.service; grep -h '^pft_keyescrow_drift_items' $TF/pft_keyescrow.prom $TF/pft_keyescrow_sentry.prom"
# the validator's own inventory differs while this run's throwaway ntfy.env is in place: graded after the restore (B7)
check "keyescrow re-run on the sentry + pulled: sentry drift_items 0 (logship conf restored byte-identically)" "$(grep -qx 'pft_keyescrow_drift_items{node=\"sentry\"} 0' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-fwaudit audit | tail -1; R 'sudo -n pft-fwaudit audit | tail -1'"
check "pft-fwaudit audit PASS on both hosts (19533 back, peer only)" "$([ "$(grep -c 'PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-logship check | tail -1; R 'sudo -n pft-logship check | tail -1'"
check "pft-logship check PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-audittrail check | tail -2; R 'sudo -n pft-audittrail check | tail -2'"
check "pft-audittrail check PASS on both hosts (sealed system journal after two journald restarts on the sentry)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-fwaudit-pull.service pft-schedaudit-pull.service pft-jobwatch.service; R 'sudo -n systemctl start pft-jobwatch.service pft-fwaudit.service pft-schedaudit.service'; sudo -n systemctl start pft-jobwatch-pull.service pft-rulecheck.service; echo refreshed"

echo; echo "== B7. node continuity over the drill, restore, read-backs"
DUR=$(( $(date -u +%s) - T0 + 60 ))
x "curl -s $PROM/api/v1/query --data-urlencode 'query=min by (container) (min_over_time(pft_statewatch_server_state{state=\"full\"}[${DUR}s]))' | jq -r '.data.result[] | \"\(.metric.container) min_full=\(.value[1])\"' | sort"
check "both nodes full in every statewatch sample of the rollback/re-apply (${DUR}s)" "$([ "$(grep -cE '^postfiatd(-sentry)? min_full=1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "node_snap"
check "node ids/StartedAt/RestartCount and config hashes identical to the preflight on both hosts (postfiatd not restarted)" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full at the end" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n awk -F '\t' -v s=$since '\$1 >= s && \$3 == \"maint\" {print \$1, \$2, \$4}' /var/lib/pft-push/spool.tsv"
check "the [MAINT] start and end lines of this window are in the digest spool (no push)" "$(grep -q ' \[MAINT\] start validator$' <<<"$XOUT" && grep -q ' \[MAINT\] end validator$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -c 'select(.event == \"message\")' | wc -l"
check "the throwaway topic received no message either" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
AL='Journalcap|Logship|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp|Privesc|Fwaudit|AuditTrail'
# expected after a rollback: node lines went to the sentry's system journal while it was rolled back, so the last-hour
# node_share_system rule of the sentry may grade FAIL until that hour ages out -> PFTJournalcapRetentionShort (for: 2h,
# digest route) may be PENDING for host=sentry rule=node_share_system only; never firing, never another rule or host
RB='select((.labels.alertname == "PFTJournalcapRetentionShort" and .labels.host == "sentry" and .labels.rule == "node_share_system" and .state == "pending") | not)'
x "for i in \$(seq 0 15 300); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"$AL\")) | $RB] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"$AL\")) | \"still: \\(.labels.alertname) \\(.labels.host // .labels.instance) \\(.labels.rule // \"-\") \\(.state)\"' | sort | uniq -c; echo \$n"
check "no journalcap/logship/rulecheck/fleet/aptrust/sched/jobwatch/keyescrow/integrity/confinement/fwaudit alert pending or firing (allowed: the sentry's node_share_system RetentionShort PENDING after the rollback hour; silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l; R 'systemctl list-units --all --no-legend \"run-u*.service\" \"run-u*.timer\" | wc -l; ls -d ~/pft-journalcap-* 2>/dev/null | wc -l'"
check "no transient run-u services/timers on either host, no copy left on the sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 0 " ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
# the scheduled daily digest (pft-push, once a day) is counted and shown by title + time, not graded: it is sent at a
# fixed hour whether or not a drill runs. Any other message on an operator topic fails the run.
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); m="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | "\(.time | todate) \(.title // "-")"')"
  d="$(grep -c ' Daily digest [0-9-]*$' <<<"$m")"; n="$(grep -c . <<<"$m")"
  echo "  operator #$i topic: $n message(s), $d of them the scheduled daily digest"; grep ' Daily digest [0-9-]*$' <<<"$m" | sed 's/^/    digest: /'
  [ "$((n - d))" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing from the run (the scheduled daily digest is listed above, not graded)" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with other messages"
echo; echo "after done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
