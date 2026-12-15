#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # /etc/os-release for the header; remote commands are single-quoted on purpose
# Recorded two-host install of limitwatch at the current HEAD (task_f4e79d1c2f062109a317adc0af49828e). Built from
# ../../dockerdisk/drill/install-run.sh (PASS). Installing changes NO firewall rule, no node config, restarts no node
# and never enters a node container (no `docker exec` into postfiatd*): node state comes from the validator's host
# RPC port and Prometheus (pft_statewatch_server_state). The ruleset of each host is hashed before and after (rules
# only: chain-header counters, per-rule counters and fail2ban's f2b- lines are stripped, they change on their own).
#   0. preflight: HEAD = pushed main in the live checkout, integrity PASS, nodes full, not installed, HEAD carries the
#      manifest/prometheus/rulecheck/page-set lines, tools, jobwatch room, the pull's ssh source, a read-only dry
#      collect of the checkout's collector on both hosts (exit 0), operator topics, alerts, BEFORE snapshot.
#   1. rollout silence.  2. pft-maint window ([MAINT] to a throwaway topic).
#   3. pft-fleet writes the manifest copy (fleet), the limitwatch files on both hosts, then aptrust's allowlist copy.
#   4. sentry: install.sh --role sentry (unitguard drop-in applied + checked).  5. validator: install.sh --role
#      validator, PULL_SSH, install.sh --pull.  6. live textfiles + `pft-limitwatch status` on both hosts.
#   7. rulecheck lines.  8. Prometheus reload: 3 limitwatch rules loaded (series exist BEFORE the reload).
#   9. schedaudit + jobwatch + integrity accept, both hosts.  10. VERIFIED: textfiles, Prometheus series per host,
#      rules ok + inactive, routing read-back (amtool in the live Alertmanager), aptrust, confinement, sandbox.
#  11. skew, rulecheck, timers, jobwatch.  12. AFTER snapshot = BEFORE (nodes, config, rulesets, listeners).
#  13. restore + read-back of the throwaway and every operator topic (must be 0 messages).
# The rollout silence names only the limitwatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow alerts (never
# the pipeline watchdog) and is left to run out.
#   bash limitwatch/drill/install-run.sh 2>&1 | tee LOG    (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash limitwatch/drill/install-run.sh  (step 0 only; changes nothing; any checkout)
#   UPGRADE=1 bash limitwatch/drill/install-run.sh         (re-run on hosts where limitwatch is already installed: the
#      preflight expects the files and the rule group present; every later step is the same and idempotent)
# pft-maint's [MAINT] start/end lines go through pft-push into the daily digest spool (quiet-alerts part 2), never to
# ntfy: step 13 reads them from /var/lib/pft-push/spool.tsv and requires 0 messages on the throwaway topic.
# KNOWN_PENDING: alert names already pending/firing before the run that the preflight accepts (each is printed).
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_f4e79d1c
KNOWN_PENDING="${KNOWN_PENDING:-}"
UPGRADE="${UPGRADE:-0}"; MODE=$([ "$UPGRADE" = 1 ] && echo upgrade || echo "first install")
TT="pft-drill-lw-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<ip:&>#g; s#<ip:(127\.[0-9.]+)>#\1#g; s#<ip:[^>]*>#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-limitwatch
SWAPPED=0; MAINT=0; HAD=0
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
RDIR="pft-limitwatch-$SHORT"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real monitor target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/$RDIR" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() { # validator: host RPC port (public server_info); both: Prometheus pft_statewatch_server_state (no exec)
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
# filter-table rules without counters / chain-header counters / fail2ban lines, both families, as one hash
RS='for c in iptables-save ip6tables-save; do sudo -n $c -t filter | grep -E "^-A " | grep -v -- "-A f2b-" | grep -v -- " -j f2b-"; done | sha256sum | cut -c1-16'
node_snap() { # per host: node container id/StartedAt/RestartCount/status, config-volume hash, ruleset hash, listeners
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  local cv='{{range .Mounts}}{{if eq .Destination "/etc/postfiatd"}}{{.Source}}{{end}}{{end}}'
  local ls='ss -Htln | awk "{print \$4}" | sort -u | sha256sum | cut -c1-16'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "validator config: $(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")"
  echo "validator ruleset: $(bash -c "$RS")"
  echo "validator listeners: $(bash -c "$ls")"
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
  echo "sentry config: $(R "sudo -n bash -c $(printf %q "find \"\$(docker inspect -f '$cv' postfiatd-sentry)\" -maxdepth 1 -type f -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")")"
  echo "sentry ruleset: $(R "bash -c $(printf %q "$RS")")"
  echo "sentry listeners: $(R "bash -c $(printf %q "$ls")")"
}
tf_check() { # NAME BYTES SAMPLES valid, per textfile on the validator (local + pulled sentry copy)
  local n f
  for n in validator sentry; do
    f="$TF/pft_limitwatch_$n.prom"
    echo "$n $(stat -c %s "$f") $(grep -vc '^#' "$f") $(pft-limitwatch validate "$f" "$n" >/dev/null 2>&1 && echo valid)"
  done
}
prom_check() { # layer_expected / layer_ok / up per host, as Prometheus scraped them
  curl -s "$PROM/api/v1/query" --data-urlencode 'query={__name__=~"pft_limitwatch_(up|layer_expected|layer_ok)"}' \
    | jq -r '.data.result[] | "\(.metric.host) \(.metric.__name__){\(.metric | del(.__name__, .host, .job, .instance) | to_entries | map("\(.key)=\(.value)") | join(","))} \(.value[1])"' | sort
}
lw_alerts() { curl -s -m 10 "$PROM/api/v1/alerts" | jq -r '.data.alerts[] | select(.labels.alertname | startswith("PFTLimitwatch")) | "\(.labels.alertname) \(.state)"'; }
echo "limitwatch two-host install - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - mode: $MODE"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum limitwatch/pft-limitwatch.sh limitwatch/limitwatch_lib.py limitwatch/install.sh limitwatch/drill/install-run.sh limitwatch/systemd/* unitguard/profiles/pft-limitwatch*.conf alerts/limitwatch.rules.yml alerts/limitwatch.tests.yml fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "ls /usr/local/bin/pft-limitwatch /etc/pft-limitwatch.env /usr/local/lib/pft-limitwatch 2>&1; R 'ls /usr/local/bin/pft-limitwatch /etc/pft-limitwatch.env /usr/local/lib/pft-limitwatch 2>&1'"
if [ "$UPGRADE" = 1 ]; then
  check "upgrade: script, conf and library present on both hosts" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 0 ] && [ "$(grep -cx '/usr/local/bin/pft-limitwatch' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
else
  check "not installed yet on either host" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
fi
x "curl -s -m 10 $PROM/api/v1/rules | jq -r '[.data.groups[] | select(.name == \"pft-limitwatch\")] | length'"
if [ "$UPGRADE" = 1 ]; then
  check "upgrade: live Prometheus has the pft-limitwatch rule group" "$([ "$XOUT" = 1 ] && echo 0 || echo 1)"
else
  check "live Prometheus has no pft-limitwatch rule group yet" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
fi
x "grep -c '^limitwatch ' fleet/manifest.tsv; grep -c limitwatch.rules.yml alerts/prometheus.yml; grep -c pft_limitwatch rulecheck/pft-rulecheck.conf.example; grep -c pft_limitwatch rulecheck/pft-rulecheck.sentry.conf.example; grep -cx PFTLimitwatchRuleMissing quiet-alerts/page-set.txt"
check "HEAD lists 6 limitwatch manifest lines, the rule file, 3 + 2 rulecheck lines and the page-set entry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 1 3 2 1 " ] && echo 0 || echo 1)"
TOOLS='for c in python3 iptables-save ip6tables-save timeout systemd-analyze; do command -v $c >/dev/null && echo y; done | wc -l; sudo -n test -f /etc/pft-rulecheck.conf && echo rc-conf'
x "bash -c '$TOOLS'; R 'bash -c $(printf %q "$TOOLS")'"
check "python3 iptables-save ip6tables-save timeout systemd-analyze and a pft-rulecheck conf on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "5 rc-conf 5 rc-conf " ] && echo 0 || echo 1)"
x "sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c; R 'sudo -n env TEXT_BUDGET=999999 pft-jobwatch collect --stdout 2>/dev/null | wc -c'; sudo -n sed -n 's/^TEXT_BUDGET=//p' /etc/pft-jobwatch.env"
JW_V="$(sed -n 1p <<<"$XOUT")"; JW_S="$(sed -n 2p <<<"$XOUT")"; JW_BUDGET="$(sed -n 3p <<<"$XOUT")"; JW_BUDGET="${JW_BUDGET:-61440}"
check "jobwatch textfiles have room for the new timers (validator $JW_V + 2x1200, sentry $JW_S + 1200 <= budget $JW_BUDGET / 61440)" "$([ $((JW_V + 2400)) -le "$JW_BUDGET" ] && [ $((JW_S + 1200)) -le 61440 ] && echo 0 || echo 1)"
pull_probe() { # run pft-statewatch's PULL_SSH (as root, like the unit) with `true`; prints nothing of the command
  sudo -n grep -c '^PULL_SSH=' /etc/pft-statewatch.env
  sudo -n bash -c 'c="$(sed -n "s/^PULL_SSH=//p" /etc/pft-statewatch.env | tr -d "\"")"; [ -n "$c" ] && $c true' >/dev/null 2>&1 && echo pull-ssh-ok
}
x "pull_probe"
check "the pull's ssh command (pft-statewatch's PULL_SSH, non-empty) reaches the sentry when run as root" "$(grep -qx 1 <<<"$XOUT" && grep -qx pull-ssh-ok <<<"$XOUT" && echo 0 || echo 1)"
DRYF="$(mktemp -p "$HOME/.cache")"; trap 'restore; rm -f "$OPS" "$DRYF"' EXIT
cat > "$DRYF" <<'DRYEOF'
# read-only dry collect of a checkout's collector: $1 = checkout root, $2 = host label (no conf, private state dir)
mkdir -p "$HOME/.cache"; d=$(mktemp -d -p "$HOME/.cache")
sudo -n env PFT_LW_LIB="$1/limitwatch/limitwatch_lib.py" PFT_LW_CONF=/nonexistent STATE_DIR="$d/state" HOST_LABEL="$2" bash "$1/limitwatch/pft-limitwatch.sh" collect > "$d/out.prom"; rc=$?
echo "dry collect $2 exit $rc, $(grep -vc "^#" "$d/out.prom") samples, $(wc -c < "$d/out.prom") bytes"
grep -E "^pft_limitwatch_(up|layer_ok|layer_expected)\{" "$d/out.prom"; sudo -n rm -rf "$d"
DRYEOF
x "bash \"\$DRYF\" \"\$REPO\" validator"
check "dry collect of the checkout's collector on the validator: exit 0, both families up" "$(grep -q 'dry collect validator exit 0,' <<<"$XOUT" && [ "$(grep -c '^pft_limitwatch_up{.*} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "git archive $SHA limitwatch unitguard | R 'rm -rf ~/$RDIR && mkdir -m 700 ~/$RDIR && tar -x -C ~/$RDIR'; R 'bash -s -- ~/$RDIR sentry' < \"\$DRYF\""
check "dry collect of the same collector on the sentry: exit 0, both families up" "$(grep -q 'dry collect sentry exit 0,' <<<"$XOUT" && [ "$(grep -c '^pft_limitwatch_up{.*} 1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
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
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot complete (2 nodes running, 2 config, 2 ruleset, 2 listener hashes)" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && [ "$(grep -cE ' (config|ruleset|listeners): [0-9a-f]{16}$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (new rules; rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow see new files and timers; not the watchdog)"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK limitwatch rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTLimitwatch.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTKeyEscrow.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "limitwatch-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
x "curl -s -m 10 $AM/api/v2/silence/$SIL | jq -r '\"\(.id[0:8]) \(.status.state) ends \(.endsAt)\"'"
check "Alertmanager silence created and active until $ends (read back; never the watchdog)" "$(grep -q ' active ends ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] messages to a throwaway topic (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK limitwatch install'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

echo; echo "== 3. pft-fleet: manifest (fleet add-on), limitwatch, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK limitwatch manifest lines'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon limitwatch --to $SHA --apply --reason '$TASK limitwatch $SHORT first install'"
check "limitwatch sync exit 0 (files written + integrity accepted by pft-fleet)" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += limitwatch rows'"
check "aptrust sync exit 0 (its manifest copy follows the new rows)" "$XRC"
x "sha256sum limitwatch/pft-limitwatch.sh limitwatch/limitwatch_lib.py limitwatch/systemd/pft-limitwatch.service limitwatch/systemd/pft-limitwatch.timer | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-limitwatch /usr/local/lib/pft-limitwatch/limitwatch_lib.py /etc/systemd/system/pft-limitwatch.service /etc/systemd/system/pft-limitwatch.timer | cut -c1-64; R 'sha256sum /usr/local/bin/pft-limitwatch /usr/local/lib/pft-limitwatch/limitwatch_lib.py /etc/systemd/system/pft-limitwatch.service /etc/systemd/system/pft-limitwatch.timer | cut -c1-64'"
check "installed script + library + units = repo bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 4 ] && echo 0 || echo 1)"
x "sha256sum limitwatch/systemd/pft-limitwatch-pull.service limitwatch/systemd/pft-limitwatch-pull.timer | cut -c1-64; sudo -n sha256sum /etc/systemd/system/pft-limitwatch-pull.service /etc/systemd/system/pft-limitwatch-pull.timer | cut -c1-64; R 'ls /etc/systemd/system/pft-limitwatch-pull.service 2>&1'"
check "pull units = repo bytes on the validator, absent on the sentry (role validator)" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 2' | wc -l)" = 2 ] && grep -q 'No such file' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 4. sentry: install.sh --role sentry (from the git-archive copy of HEAD made in the preflight)"
x "R 'sudo -n bash ~/$RDIR/limitwatch/install.sh --role sentry'"
check "sentry install exit 0, unitguard drop-in applied, first collection up 1 on v4 and v6, timer enabled" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^pft_limitwatch_up\{host="sentry",family="v[46]"\} 1$' <<<"$XOUT")" = 2 ] && grep -q 'enabled pft-limitwatch.timer' <<<"$XOUT" && ! grep -q 'ERROR' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 5. validator: install.sh --role validator, then PULL_SSH and install.sh --pull"
x "sudo -n bash limitwatch/install.sh --role validator"
check "validator install exit 0, unitguard drop-in applied, first collection up 1 on v4 and v6, timer enabled" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^pft_limitwatch_up\{host="validator",family="v[46]"\} 1$' <<<"$XOUT")" = 2 ] && grep -q 'enabled pft-limitwatch.timer' <<<"$XOUT" && ! grep -q 'ERROR' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash -c 'grep -q \"^PULL_SSH=\" /etc/pft-limitwatch.env || grep \"^PULL_SSH=\" /etc/pft-statewatch.env >> /etc/pft-limitwatch.env; grep -c \"^PULL_SSH=\" /etc/pft-limitwatch.env; stat -c \"%a %U\" /etc/pft-limitwatch.env'"
check "validator conf: one PULL_SSH (copied, not printed), root-owned 600" "$(grep -qx 1 <<<"$XOUT" && grep -qx '600 root' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash limitwatch/install.sh --pull"
check "validator --pull exit 0, pulled sentry textfile has up 1 on v4 and v6, timer enabled" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^pft_limitwatch_up\{host="sentry",family="v[46]"\} 1$' <<<"$XOUT")" = 2 ] && grep -q 'pft-limitwatch-pull.timer copies' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 6. live textfiles and status on both hosts"
x "sudo -n pft-limitwatch status"
check "validator status exit 0 (every expected layer OK)" "$XRC"
x "R 'sudo -n pft-limitwatch status'"
check "sentry status exit 0 (every expected layer OK)" "$XRC"
x "R 'cat $TF/pft_limitwatch_sentry.prom' | grep -E '^pft_limitwatch_(up|layer_expected|layer_ok|rule_matches|rule_packets_total)\{'"
check "sentry textfile (on the sentry): up 1 x2, every expected layer ok" "$([ "$(grep -cE '^pft_limitwatch_up\{host="sentry",family="v[46]"\} 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^pft_limitwatch_layer_expected{.*} 1$' <<<"$XOUT")" -ge 2 ] && [ "$(grep -c '^pft_limitwatch_layer_expected{.*} 1$' <<<"$XOUT")" = "$(grep -c '^pft_limitwatch_layer_ok{.*} 1$' <<<"$XOUT")" ] && echo 0 || echo 1)"
x "grep -E '^pft_limitwatch_(up|layer_expected|layer_ok|rule_matches|rule_packets_total)\{' $TF/pft_limitwatch_validator.prom"
check "validator textfile: up 1 x2, every expected layer ok" "$([ "$(grep -cE '^pft_limitwatch_up\{host="validator",family="v[46]"\} 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^pft_limitwatch_layer_expected{.*} 1$' <<<"$XOUT")" -ge 2 ] && [ "$(grep -c '^pft_limitwatch_layer_expected{.*} 1$' <<<"$XOUT")" = "$(grep -c '^pft_limitwatch_layer_ok{.*} 1$' <<<"$XOUT")" ] && echo 0 || echo 1)"
x "grep -hcE 'addr|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|[0-9a-f]+:[0-9a-f:]+:' $TF/pft_limitwatch_validator.prom $TF/pft_limitwatch_sentry.prom"
check "no address in either textfile (fixed label vocabulary)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"

echo; echo "== 7. rulecheck inputs (written by install.sh after the first textfile existed)"
x "sudo -n grep -n pft_limitwatch /etc/pft-rulecheck.conf; R 'sudo -n grep -n pft_limitwatch /etc/pft-rulecheck.conf'"
check "validator 3 + sentry 2 pft_limitwatch rulecheck lines" "$([ "$(grep -c pft_limitwatch <<<"$XOUT")" = 5 ] && [ "$(grep -c 'require pft_limitwatch_sentry.prom' <<<"$XOUT")" = 2 ] && grep -q 'require pft_limitwatch_validator.prom' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. load the alert rules (alerts/ is mounted at /etc/pft-alerts); every series they select exists already"
x "sleep 30; curl -s $PROM/api/v1/query --data-urlencode 'query=count by (host) (pft_limitwatch_up)' | jq -r '.data.result[] | \"\(.metric.host) \(.value[1])\"' | sort"
check "Prometheus scraped pft_limitwatch_up (v4 + v6) for both hosts before the reload" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "sentry 2 validator 2 " ] && echo 0 || echo 1)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && for i in \$(seq 0 10 120); do sleep 10; s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-limitwatch\") | .rules[] | [.name, .health, .state] | @tsv'); [ \"\$(grep -c '	ok	' <<<\"\$s\")\" = 3 ] && break; done; curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess; echo \"\$s\""
check "config reload ok, 3 limitwatch rules loaded, health ok, inactive" "$(grep -qx true <<<"$XOUT" && [ "$(grep -cE '^PFTLimitwatch[A-Za-z]+	ok	inactive$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 9. new units/timers + conf: pft-schedaudit accept + collect, jobwatch inventory, then pft-integrity accept, both hosts"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160; R 'sudo -n pft-schedaudit audit' | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-limitwatch + pft-limitwatch-pull installed' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-limitwatch installed' | tail -2; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'limitwatch|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'limitwatch|SUMMARY' | cut -c1-200"
check "jobwatch learns a 300 s interval for the 3 limitwatch timers (validator 2, sentry 1)" "$([ "$(grep -E 'limitwatch' <<<"$XOUT" | grep -cw 300)" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "sudo -n pft-integrity accept --reason '$TASK: limitwatch $SHORT installed (conf, units, timers, unitguard drop-ins, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "R \"sudo -n pft-integrity accept --reason '$TASK: limitwatch $SHORT installed (conf, unit, timer, unitguard drop-in, rulecheck.conf, sched items)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-schedaudit-pull.service; grep -h '^pft_schedaudit_unexpected' $TF/pft_schedaudit_*.prom | grep -vc ' 0$'"
check "schedaudit textfiles: every pft_schedaudit_unexpected series 0 (validator + pulled sentry copy)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo; echo "== 10. VERIFIED: textfiles, Prometheus series per host, rules inactive, routing, aptrust, confinement, sandbox"
x "sudo -n systemctl start pft-limitwatch.service; R 'sudo -n systemctl start pft-limitwatch.service'; sudo -n systemctl start pft-limitwatch-pull.service; tf_check"
check "both textfiles valid and under 65536 bytes (exporter cap 64 KiB)" "$([ "$(awk '$2 < 65536 && $3 > 30 && $4 == "valid"' <<<"$XOUT" | wc -l)" = 2 ] && echo 0 || echo 1)"
x "sleep 45; prom_check"
check "Prometheus: up 1 for v4+v6 and layer_ok == layer_expected on every expected layer, for host=validator and host=sentry" "$(r=0; for h in validator sentry; do [ "$(grep -cE "^$h pft_limitwatch_up\{family=v[46]\} 1$" <<<"$XOUT")" = 2 ] || r=1; e="$(grep -E "^$h pft_limitwatch_layer_expected\{" <<<"$XOUT" | awk '$3 == 1 {print $2}' | sed 's/layer_expected/L/' | sort)"; o="$(grep -E "^$h pft_limitwatch_layer_ok\{" <<<"$XOUT" | awk '$3 == 1 {print $2}' | sed 's/layer_ok/L/' | sort)"; [ -n "$e" ] && [ "$e" = "$o" ] || r=1; done; echo $r)"
x "curl -s $PROM/api/v1/query --data-urlencode 'query=pft_limitwatch_rule_packets_total{action=\"drop\"}' | jq -r '.data.result[] | \"\(.metric.host) \(.metric.family) \(.metric.layer) \(.metric.rule) \(.value[1])\"' | sort"
check "drop-rule packet counters scraped for both hosts (the series PFTLimitwatchDropping reads)" "$([ "$(grep -c '^validator ' <<<"$XOUT")" -ge 3 ] && [ "$(grep -c '^sentry ' <<<"$XOUT")" -ge 3 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-limitwatch\") | .rules[] | \"\(.name) \(.health) \(.state) \(.labels.severity)\"'"
check "3 limitwatch rules health ok, inactive" "$([ "$(grep -cE '^PFTLimitwatch[A-Za-z]+ ok inactive ' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "sha256sum alerts/alertmanager.yml | cut -c1-64; sudo -n docker exec pft-alertmanager sha256sum /etc/pft-alerts/alertmanager.yml | cut -c1-64"
check "live Alertmanager config = repo alerts/alertmanager.yml" "$([ "$(sort -u <<<"$XOUT" | wc -l)" = 1 ] && echo 0 || echo 1)"
AMT='sudo -n docker exec pft-alertmanager amtool config routes test --config.file=/etc/pft-alerts/alertmanager.yml'
x "$AMT alertname=PFTLimitwatchRuleMissing severity=critical page=yes host=validator; $AMT alertname=PFTLimitwatchRuleMissing severity=critical page=yes host=sentry; $AMT alertname=PFTLimitwatchCollectorError severity=warning host=validator; $AMT alertname=PFTLimitwatchDropping severity=warning host=sentry; $AMT alertname=PFTLimitwatchRuleMissing severity=critical host=validator"
check "routing: RuleMissing (page=yes, both hosts) -> page; CollectorError + Dropping -> digest; control RuleMissing WITHOUT page=yes -> digest" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "page page digest digest digest " ] && echo 0 || echo 1)"
x "lw_alerts | sort | uniq -c; echo pending/firing: \$(lw_alerts | grep -c .)"
check "no limitwatch alert pending or firing after the reload" "$(grep -q 'pending/firing: 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail (new files are in its allowlist copy)" "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(WARN|FAIL) ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-apparmor audit | grep -E 'denials|RESULT'; sudo -n pft-seccomp audit | grep -E 'RESULT'; R 'sudo -n pft-apparmor audit | grep -E \"denials|RESULT\"; sudo -n pft-seccomp audit | grep -E RESULT'"
check "AppArmor + seccomp audits PASS on both hosts with 0 denials (limitwatch never enters a node container)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && [ "$(grep -c ' 0 DENIED events' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
SB='TZ=UTC systemctl show -p ProtectSystem -p NoNewPrivileges -p PrivateNetwork -p DropInPaths pft-limitwatch.service | sed -E "s#DropInPaths=.*(50-unitguard.conf).*#DropInPaths=...\1#"'
x "bash -c '$SB'; R 'bash -c $(printf %q "$SB")'"
check "collector unit sandbox on both hosts: unitguard drop-in loaded, ProtectSystem=strict, NoNewPrivileges" "$([ "$(grep -cx 'DropInPaths=...50-unitguard.conf' <<<"$XOUT")" = 2 ] && [ "$(grep -cx 'ProtectSystem=strict' <<<"$XOUT")" = 2 ] && [ "$(grep -cx 'NoNewPrivileges=yes' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "== 11. fleet skew, rulecheck, timers, jobwatch"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, limitwatch CURRENT on both hosts, nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *(validator|sentry) +limitwatch +CURRENT' <<<"$XOUT")" = 2 ] && grep -qE '^ *SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-jobwatch.service'; sudo -n systemctl start pft-jobwatch-pull.service; echo pulled"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |limitwatch'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "R 's=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat' | grep -E '^RESULT |limitwatch'"
check "sentry pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-rulecheck-pull.service; echo pulled"
x "systemctl is-active pft-limitwatch.timer pft-limitwatch-pull.timer; R 'systemctl is-active pft-limitwatch.timer'; systemctl is-failed pft-limitwatch.service pft-limitwatch-pull.service; R 'systemctl is-failed pft-limitwatch.service'"
check "timers active and services not failed on both hosts" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && [ "$(grep -cx failed <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "TZ=UTC systemctl show -p TimersCalendar pft-limitwatch.timer pft-limitwatch-pull.timer; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-limitwatch.service pft-limitwatch-pull.service"
check "timer calendars: collect every 5 minutes at :00:30, pull at :02:30; last results success" "$(grep -q 'OnCalendar=\*-\*-\* \*:00/5:30' <<<"$XOUT" && grep -q 'OnCalendar=\*-\*-\* \*:02/5:30' <<<"$XOUT" && [ "$(grep -cx 'Result=success' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-jobwatch.service; grep -E '^pft_jobwatch_job_(failed|missed|disabled)\{.*limitwatch' $TF/pft_jobwatch_validator.prom; wc -c < $TF/pft_jobwatch_validator.prom"
check "jobwatch sees both validator limitwatch timers: not failed, missed or disabled" "$([ "$(grep -cE 'limitwatch.* 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"

echo; echo "== 12. AFTER snapshot = BEFORE: no node restart, no config change, no firewall rule changed, no new listener"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount, config, ruleset and listener hashes identical to BEFORE on both hosts" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the install" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 13. end window, restore the real target, compare, keyescrow, read back the throwaway and every operator topic"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n test ! -e \$BK && echo backup gone"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n awk -F '\t' -v s=$since '\$1 >= s && \$3 == \"maint\" {print \$1, \$2, \$4}' /var/lib/pft-push/spool.tsv"
check "the [MAINT] start and end lines of this window are in the digest spool (pft-push, no push)" "$(grep -q ' \[MAINT\] start validator$' <<<"$XOUT" && grep -q ' \[MAINT\] end validator$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -c 'select(.event == \"message\")' | wc -l"
check "the throwaway topic received no message either (pft-maint pushes nothing)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 150); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"Limitwatch|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp|Privesc\"))] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"Limitwatch|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp|Privesc\")) | \"still: \\(.labels.alertname) \\(.labels.host // .labels.instance) \\(.state)\"'; echo \$n"
check "no limitwatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow/confinement/privesc alert pending or firing (silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l; R 'ls -d ~/pft-limitwatch-* 2>/dev/null | wc -l'"
check "no transient run-u services/timers, no install copy left on the sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
echo "operator topic read-back waits 90 s (>= group_interval + 30 s after the last change)"; sleep 90
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); n="$(curl -s --max-time 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -c 'select(.event == "message")' | wc -l)"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || OPN=$((OPN + 1))
done < "$OPS"
check "operator topics received nothing during the run" "$([ "$OPN" = 0 ] && echo 0 || echo 1)" "$i topic(s), $OPN with messages"
echo; echo "install-run done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL) fails=$FAILS"
[ "$FAILS" = 0 ]
