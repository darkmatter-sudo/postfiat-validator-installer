#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host install of netwatch at the current HEAD (task_9e23e395bcfca9336a0e19e26d8e4c1f). Built from
# ../../dockerdisk/drill/install-run.sh (PASS). Installing changes NO node config, restarts nothing, removes nothing in
# Docker and never enters a node container (no `docker exec`; the collector only reads /proc and docker's on-disk
# config.v2.json): node state comes from the validator's host RPC port and Prometheus (pft_statewatch_server_state),
# node identity from host-side `docker inspect`.
#   0. preflight: HEAD = pushed main in the live checkout, integrity PASS, nodes full, not installed, HEAD carries the
#      manifest/prometheus/rulecheck lines, tools, jobwatch textfile room, the pull's ssh source, operator topics,
#      Prometheus/Alertmanager, alerts; then the BEFORE snapshot of both nodes and both Docker object lists.
#   1. rollout silence.  2. pft-maint window (notices spooled to the digest; ntfy target swapped to a throwaway topic).
#   3. pft-fleet writes the manifest copy (fleet), the netwatch files on both hosts, then aptrust's allowlist copy.
#   4. sentry: install.sh --host sentry.  5. validator: install.sh --host validator, PULL_SSH, install.sh --pull.
#   6. live textfiles + `pft-netwatch status` on both hosts.  7. rulecheck lines (written by install.sh, after the
#      first textfile exists).  8. Prometheus reload: 4 netwatch rules loaded (series exist BEFORE the reload).
#   9. unitguard drop-ins (../unitguard/profiles), then schedaudit + jobwatch + integrity accept, both hosts.  10. VERIFIED: textfiles, Prometheus series for
#      host=validator and host=sentry, rules ok + inactive, aptrust, confinement.  11. skew, rulecheck, timers, jobwatch.
#  12. AFTER snapshot = BEFORE (no node restart, no config change, no Docker object created/removed).
#  13. restore + read-back of the throwaway and every operator topic (must be 0 messages).
# The rollout silence names only the netwatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow alerts (never the
# pipeline watchdog) and is left to run out.
#   bash netwatch/drill/install-run.sh 2>&1 | tee LOG    (from the live checkout's root, as the agent user)
#   PREFLIGHT_ONLY=1 bash netwatch/drill/install-run.sh  (step 0 only; changes nothing; any branch/checkout)
# KNOWN_PENDING: alert names already pending/firing before the run that the preflight accepts (each is printed).
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TASK=task_9e23e395
KNOWN_PENDING="${KNOWN_PENDING:-}"
TT="pft-drill-nw-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#@LOOPBACK@#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#@LOOPBACK@#127.0.0.1#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-netwatch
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
  R "rm -rf ~/pft-netwatch-$SHORT" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() { # validator: host RPC port (public server_info); both: Prometheus pft_statewatch_server_state (no exec)
  printf 'validator-rpc %s\n' "$(curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state)"
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state == 1' \
    | jq -r '.data.result[] | "prometheus \(.metric.container) \(.metric.state)"' | sort
}
STATE_OK='^validator-rpc full$|^prometheus postfiatd full$|^prometheus postfiatd-sentry full$'
node_snap() { # per host: node container id/StartedAt/RestartCount/status, sha256 of every config-volume file
  # (+ compose/.env on the validator), counts + sha256 of the sorted container/image/volume id lists
  local f='{{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} status={{.State.Status}}'
  local cv='{{range .Mounts}}{{if eq .Destination "/etc/postfiatd"}}{{.Source}}{{end}}{{end}}'
  local objs='for k in "ps -aq --no-trunc" "images -q --no-trunc" "volume ls -q"; do l=$(sudo -n docker $k | sort -u); echo "$k: $(grep -c . <<<"$l") sha256 $(sha256sum <<<"$l" | cut -c1-16)"; done'
  echo "validator node: $(sudo -n docker inspect -f "$f" postfiatd | cut -c1-12,65-)"
  echo "validator config: $(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16") ($(sudo -n bash -c "find \"\$(docker inspect -f '$cv' postfiatd)\" /opt/postfiatd -maxdepth 1 -type f \( -path '*/_data/*' -o -name '*.yml' -o -name .env \) | wc -l") files)"
  bash -c "$objs" | sed 's/^/validator docker /'
  echo "sentry node: $(R "sudo -n docker inspect -f $(printf %q "$f") postfiatd-sentry" | cut -c1-12,65-)"
  echo "sentry config: $(R "sudo -n bash -c $(printf %q "find \"\$(docker inspect -f '$cv' postfiatd-sentry)\" -maxdepth 1 -type f -exec sha256sum {} + | sort -k2 | sha256sum | cut -c1-16")") ($(R "sudo -n bash -c $(printf %q "find \"\$(docker inspect -f '$cv' postfiatd-sentry)\" -maxdepth 1 -type f | wc -l")") files)"
  R "bash -c $(printf %q "$objs")" | sed 's/^/sentry docker /'
}
tf_check() { # NAME BYTES SAMPLES valid, per textfile on the validator (local + pulled sentry copy)
  local n f
  for n in validator sentry; do
    f="$TF/pft_netwatch_$n.prom"
    echo "$n $(stat -c %s "$f") $(grep -vc '^#' "$f") $(pft-netwatch validate "$f" "$n" >/dev/null && echo valid)"
  done
}
prom_check() { # the card's series, per host
  curl -s "$PROM/api/v1/query" --data-urlencode 'query={__name__=~"pft_netwatch_(up|netns_up)"} or pft_netwatch_tcpext_total{counter="ListenOverflows"}' \
    | jq -r '.data.result[] | "\(.metric.host) \(.metric.__name__){\(.metric | del(.__name__, .host, .job, .instance) | to_entries | map("\(.key)=\(.value)") | join(","))} \(.value[1])"' | sort
}
echo "netwatch two-host install - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO))"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
if [ "${PREFLIGHT_ONLY:-0}" != 1 ]; then
  [ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed main - stopping"; exit 3; }
  [ "$REPO" = "$HOME/work/postfiat-validator-installer" ] || { echo "not the live checkout (Prometheus mounts its alerts/) - stopping"; exit 3; }
fi

echo; echo "== 0. preflight (read-only)"
x "sha256sum netwatch/pft-netwatch.sh netwatch/netwatch.py netwatch/install.sh netwatch/drill/install-run.sh netwatch/systemd/* alerts/netwatch.rules.yml alerts/netwatch.tests.yml alerts/alertstats.rules.yml fleet/manifest.tsv"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts before install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full (validator host RPC + Prometheus for both containers)" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
x "ls /usr/local/bin/pft-netwatch /etc/pft-netwatch.env /usr/local/lib/pft-netwatch 2>&1; R 'ls /usr/local/bin/pft-netwatch /etc/pft-netwatch.env /usr/local/lib/pft-netwatch 2>&1'"
check "not installed yet on either host" "$([ "$(grep -c 'No such file' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
x "grep -c '^netwatch ' fleet/manifest.tsv; grep -c netwatch.rules.yml alerts/prometheus.yml; grep -c pft_netwatch rulecheck/pft-rulecheck.conf.example; grep -c pft_netwatch rulecheck/pft-rulecheck.sentry.conf.example"
check "HEAD lists 6 netwatch manifest lines, the rule file and 3 + 2 rulecheck lines" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 1 3 2 " ] && echo 0 || echo 1)"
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
echo "known pending/firing before the run (accepted by the preflight): ${KNOWN_PENDING:-none}"
UNK="$(sed 1d <<<"$XOUT" | awk '{print $2}' | grep -vx PFTAlertPipelineWatchdog | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | wc -l)"
check "no active silence; only the pipeline watchdog (+ KNOWN_PENDING) pending/firing in Prometheus" "$([ "$(head -1 <<<"$XOUT")" = 0 ] && [ "$UNK" = 0 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == \"firing\" and .labels.alertname != \"PFTAlertPipelineWatchdog\" and (.labels.notify // \"\") != \"digest\") | \"\\(.labels.alertname) \\(.labels.severity // \"-\")\"' | sort | uniq -c"
UNKF="$(awk '{print $2}' <<<"$XOUT" | while read -r a; do case " $KNOWN_PENDING " in *" $a "*) ;; *) echo "$a" ;; esac; done | grep -c . || true)"
check "nothing FIRING but the watchdog, digest-only alerts and KNOWN_PENDING" "$([ "$UNKF" = 0 ] && echo 0 || echo 1)"
x "node_snap"
BEFORE_SNAP="$XOUT"
check "BEFORE snapshot complete (2 nodes running, 2 config hashes, 6 object lists)" "$([ "$(grep -c 'status=running' <<<"$XOUT")" = 2 ] && [ "$(grep -cE 'config: [0-9a-f]{16} \([1-9][0-9]* files\)' <<<"$XOUT")" = 2 ] && [ "$(grep -cE ' docker .*: [0-9]+ sha256 [0-9a-f]{16}$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change"; exit 3; }
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "PREFLIGHT_ONLY: stopping before any change ($FAILS failed)"; exit 0; }

echo; echo "== 1. rollout silence (new rules; rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow see new files and timers; not the watchdog)"
ends="$(date -u -d '+75 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK netwatch rollout $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTNet.*|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTAptrust.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTKeyEscrow.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "netwatch-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager silence created (netwatch rules, rulecheck, fleet, aptrust, schedaudit, jobwatch, keyescrow; not the watchdog) until $ends" "$([ -n "$SIL" ] && echo 0 || echo 1)"

echo; echo "== 2. pft-maint window, [MAINT] messages to a throwaway topic (real file kept as \$BK)"
ORIG_SHA=absent
if sudo -n test -e "$NE"; then HAD=1; ORIG_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
echo "real $NE present before: $HAD"
x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
[ "$XRC" = 0 ] && SWAPPED=1
check "throwaway target installed" "$XRC"
x "sudo -n pft-maint start --ttl 45m --reason '$TASK netwatch install'"
[ "$XRC" = 0 ] && MAINT=1
check "pft-maint window open" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window (via the watchdog channel) after ${w}s" "$?"

echo; echo "== 3. pft-fleet: manifest (fleet add-on), netwatch, then aptrust's allowlist copy"
x "sudo -n pft-fleet sync --addon fleet --to $SHA --apply --reason '$TASK netwatch manifest lines'"
check "fleet manifest sync exit 0" "$XRC"
x "sudo -n pft-fleet sync --addon netwatch --to $SHA --apply --reason '$TASK netwatch $SHORT first install'"
check "netwatch sync exit 0 (files written + integrity accepted by pft-fleet)" "$XRC"
x "sudo -n pft-fleet sync --addon aptrust --to $SHA --apply --reason '$TASK aptrust allowlist copy += netwatch rows'"
check "aptrust sync exit 0 (its manifest copy follows the new rows)" "$XRC"
x "sha256sum netwatch/pft-netwatch.sh netwatch/netwatch.py netwatch/systemd/pft-netwatch.service netwatch/systemd/pft-netwatch.timer | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-netwatch /usr/local/lib/pft-netwatch/netwatch.py /etc/systemd/system/pft-netwatch.service /etc/systemd/system/pft-netwatch.timer | cut -c1-64; R 'sha256sum /usr/local/bin/pft-netwatch /usr/local/lib/pft-netwatch/netwatch.py /etc/systemd/system/pft-netwatch.service /etc/systemd/system/pft-netwatch.timer | cut -c1-64'"
check "installed script + helper + units = repo bytes on both hosts" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 3' | wc -l)" = 4 ] && echo 0 || echo 1)"
x "sha256sum netwatch/systemd/pft-netwatch-pull@.service netwatch/systemd/pft-netwatch-pull@.timer | cut -c1-64; sudo -n sha256sum /etc/systemd/system/pft-netwatch-pull@.service /etc/systemd/system/pft-netwatch-pull@.timer | cut -c1-64; R 'ls /etc/systemd/system/pft-netwatch-pull@.service 2>&1'"
check "pull units = repo bytes on the validator, absent on the sentry (role validator)" "$([ "$(sort <<<"$XOUT" | uniq -c | awk '$1 == 2' | wc -l)" = 2 ] && grep -q 'No such file' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 4. sentry: install.sh --host sentry"
x "git archive $SHA netwatch unitguard | R 'rm -rf ~/pft-netwatch-$SHORT && mkdir -m 700 ~/pft-netwatch-$SHORT && tar -x -C ~/pft-netwatch-$SHORT'"
x "R 'sudo -n bash ~/pft-netwatch-$SHORT/netwatch/install.sh --host sentry'"
check "sentry install exit 0, first collection up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_netwatch_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'enabled pft-netwatch.timer' <<<"$XOUT" && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 5. validator: install.sh --host validator, then PULL_SSH and install.sh --pull sentry"
x "sudo -n bash netwatch/install.sh --host validator"
check "validator install exit 0, first collection up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_netwatch_up{host="validator"} 1' <<<"$XOUT" && grep -q 'enabled pft-netwatch.timer' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash -c 'grep -q \"^PULL_SSH=\" /etc/pft-netwatch.env || grep \"^PULL_SSH=\" /etc/pft-statewatch.env >> /etc/pft-netwatch.env; grep -c \"^PULL_SSH=\" /etc/pft-netwatch.env; stat -c \"%a %U\" /etc/pft-netwatch.env'"
check "validator conf: one PULL_SSH (copied, not printed), root-owned 600 (install.sh creates it 0600)" "$(grep -qx 1 <<<"$XOUT" && grep -qx '600 root' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash netwatch/install.sh --pull sentry"
check "validator --pull exit 0, pulled sentry textfile has up 1, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_netwatch_up{host="sentry"} 1' <<<"$XOUT" && grep -q 'enabled pft-netwatch-pull@sentry.timer' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash netwatch/install.sh --host validator 2>&1 | grep -E 'added to|ERROR|created'"
check "second install run adds no rulecheck line, creates nothing and reports no error" "$([ "$(grep -cE 'added to|ERROR|created' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

[ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next host change (restore runs)"; exit 1; }
echo; echo "== 6. live textfiles and reports on both hosts"
x "sudo -n pft-netwatch status"
check "validator status exit 0 (host + postfiatd read)" "$XRC"
x "R 'sudo -n pft-netwatch status'"
check "sentry status exit 0 (host + postfiatd-sentry read)" "$XRC"
x "R 'cat $TF/pft_netwatch_sentry.prom' | grep -v '^#'"
check "sentry textfile (on the sentry): up 1, host + postfiatd-sentry namespaces read" "$(grep -qx 'pft_netwatch_up{host="sentry"} 1' <<<"$XOUT" && grep -qx 'pft_netwatch_netns_up{host="sentry",netns="host",container="",reason="ok"} 1' <<<"$XOUT" && grep -qx 'pft_netwatch_netns_up{host="sentry",netns="container",container="postfiatd-sentry",reason="ok"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "grep -v '^#' $TF/pft_netwatch_validator.prom"
check "validator textfile: up 1, host + postfiatd namespaces read" "$(grep -qx 'pft_netwatch_up{host="validator"} 1' <<<"$XOUT" && grep -qx 'pft_netwatch_netns_up{host="validator",netns="host",container="",reason="ok"} 1' <<<"$XOUT" && grep -qx 'pft_netwatch_netns_up{host="validator",netns="container",container="postfiatd",reason="ok"} 1' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 7. rulecheck inputs (written by install.sh after the first textfile existed)"
x "sudo -n grep -n pft_netwatch /etc/pft-rulecheck.conf; R 'sudo -n grep -n pft_netwatch /etc/pft-rulecheck.conf'"
check "validator 3 + sentry 2 pft_netwatch rulecheck lines" "$([ "$(grep -c pft_netwatch <<<"$XOUT")" = 5 ] && [ "$(grep -c 'require pft_netwatch_sentry.prom' <<<"$XOUT")" = 2 ] && grep -q 'require pft_netwatch_validator.prom' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 8. load the alert rules (alerts/ is mounted at /etc/pft-alerts); every series they select exists already"
x "sleep 30; curl -s $PROM/api/v1/query --data-urlencode 'query=count by (host) (pft_netwatch_up)' | jq -r '.data.result[] | \"\(.metric.host) \(.value[1])\"' | sort"
check "Prometheus scraped pft_netwatch_up for both hosts before the reload" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "sentry 1 validator 1 " ] && echo 0 || echo 1)"
x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && for i in \$(seq 0 10 120); do sleep 10; s=\$(curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-netwatch\") | .rules[] | [.name, .health, .state] | @tsv'); [ \"\$(grep -c '	ok	' <<<\"\$s\")\" = 4 ] && break; done; curl -s $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess; echo \"\$s\""
check "config reload ok, 4 netwatch rules loaded, health ok, inactive" "$(grep -qx true <<<"$XOUT" && [ "$(grep -cE '^PFTNet[A-Za-z]+	ok	inactive$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-alertstats\") | .rules[] | select(.name == \"PFTAlertFlapping\") | .query' | grep -oE 'PFTNet[A-Za-z]*' | sort -u"
check "PFTAlertFlapping digest list now carries the 4 netwatch alerts" "$([ "$(grep -c . <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"

echo; echo "== 9. unitguard drop-ins first (they change the units schedaudit fingerprints), then pft-schedaudit accept + collect, jobwatch inventory, pft-integrity accept, both hosts"
x "sudo -n bash unitguard/pft-unitguard.sh apply pft-netwatch.service 2>&1 | tail -4; sudo -n bash unitguard/pft-unitguard.sh apply pft-netwatch-pull@sentry.service 2>&1 | tail -4"
check "unitguard drop-ins applied on the validator (collector + pull@sentry: unit and check pass, target met)" "$XRC"
x "R 'sudo -n bash ~/pft-netwatch-$SHORT/unitguard/pft-unitguard.sh apply pft-netwatch.service 2>&1 | tail -4'"
check "unitguard drop-in applied on the sentry (collector)" "$XRC"
x "sudo -n bash unitguard/pft-unitguard.sh audit --units 'pft-netwatch.service pft-netwatch-pull@sentry.service' 2>&1 | tail -4; R 'sudo -n bash ~/pft-netwatch-$SHORT/unitguard/pft-unitguard.sh audit --units pft-netwatch.service 2>&1 | tail -3'"
x "sudo -n pft-schedaudit audit | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160; R 'sudo -n pft-schedaudit audit' | grep -E '^(NEW|REMOVED|SUMMARY)' | cut -c1-160"
x "sudo -n pft-schedaudit accept --reason '$TASK: pft-netwatch + pft-netwatch-pull@sentry installed' | tail -2; sudo -n pft-schedaudit collect | tail -1"
x "R \"sudo -n pft-schedaudit accept --reason '$TASK: pft-netwatch installed' | tail -2; sudo -n pft-schedaudit collect | tail -1\""
x "sudo -n pft-jobwatch inventory 2>&1 | grep -E 'netwatch|SUMMARY' | cut -c1-200; R 'sudo -n pft-jobwatch inventory 2>&1' | grep -E 'netwatch|SUMMARY' | cut -c1-200"
check "jobwatch learns a 300 s interval for the 3 netwatch timers (validator 2, sentry 1)" "$([ "$(grep -E 'netwatch' <<<"$XOUT" | grep -cw 300)" = 3 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "sudo -n pft-integrity accept --reason '$TASK: netwatch $SHORT installed (conf, units, timers, unitguard drop-ins, rulecheck.conf, sched items)' | tail -2"
x "R 'sudo -n pft-integrity verify' | grep -E '^(WARN|FAIL|RESULT)|\[(WARN|FAIL)\]' | sed -E 's/ +sha256.*//' | cut -c1-140 | head -40"
x "R \"sudo -n pft-integrity accept --reason '$TASK: netwatch $SHORT installed (conf, units, timer, unitguard drop-in, rulecheck.conf, sched items)'\" | tail -2"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-schedaudit audit | grep -E '^SUMMARY'; R 'sudo -n pft-schedaudit audit' | grep -E '^SUMMARY'"
check "schedaudit on both hosts: 0 unexpected, 0 new/removed" "$([ "$(grep -c '^SUMMARY .* unexpected_findings=0 new=0 removed=0 ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-schedaudit-pull.service; grep -h '^pft_schedaudit_unexpected' $TF/pft_schedaudit_*.prom | grep -vc ' 0$'"
check "schedaudit textfiles: every pft_schedaudit_unexpected series 0 (validator + pulled sentry copy)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo; echo "== 10. VERIFIED: textfiles on both hosts, Prometheus series per host, rules inactive, aptrust, confinement"
x "sudo -n systemctl start pft-netwatch.service; R 'sudo -n systemctl start pft-netwatch.service'; sudo -n systemctl start pft-netwatch-pull@sentry.service; tf_check"
check "both textfiles valid and under 32768 bytes (exporter cap 64 KiB)" "$([ "$(awk '$2 < 32768 && $3 > 30 && $4 == "valid"' <<<"$XOUT" | wc -l)" = 2 ] && echo 0 || echo 1)"
x "sleep 45; prom_check"
check "Prometheus: up 1, host + container netns_up 1 and ListenOverflows series for host=validator and host=sentry" "$(r=0; for h in validator sentry; do grep -qE "^$h pft_netwatch_up\{\} 1$" <<<"$XOUT" || r=1; [ "$(grep -cE "^$h pft_netwatch_netns_up\{(container=[a-z-]+,)?netns=(host|container),reason=ok\} 1$" <<<"$XOUT")" = 2 ] || r=1; [ "$(grep -cE "^$h pft_netwatch_tcpext_total\{(container=[a-z-]+,)?counter=ListenOverflows,netns=(host|container)\} [0-9]+$" <<<"$XOUT")" = 2 ] || r=1; done; echo $r)"
x "curl -s $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-netwatch\") | .rules[] | \"\(.name) \(.health) \(.state)\"'"
check "4 netwatch rules health ok, inactive" "$([ "$(grep -cE '^PFTNet[A-Za-z]+ ok inactive$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL) |^RESULT'; R 'sudo -n pft-aptrust audit' | grep -E '^(WARN|FAIL) |^RESULT'"
check "aptrust audit on both hosts: 0 warn, 0 fail (new binaries are in its allowlist copy)" "$([ "$(grep -c ' 0 warn, 0 fail -> exit 0' <<<"$XOUT")" = 2 ] && [ "$(grep -cE '^(WARN|FAIL) ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-aptrust.service; R 'sudo -n systemctl start pft-aptrust.service'; sudo -n systemctl start pft-aptrust-pull.service; grep -hE '^pft_aptrust_checks\{.*result=\"(warn|fail)\"' $TF/pft_aptrust_*.prom"
check "aptrust textfiles (validator + pulled sentry): warn 0, fail 0" "$([ "$(grep -c '} 0$' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"
x "sudo -n pft-apparmor audit | grep -E 'denials|RESULT'; sudo -n pft-seccomp audit | grep -E 'RESULT'; R 'sudo -n pft-apparmor audit | grep -E \"denials|RESULT\"; sudo -n pft-seccomp audit | grep -E RESULT'"
check "AppArmor + seccomp audits PASS on both hosts with 0 denials (netwatch never enters a node container; it reads /proc only)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && [ "$(grep -c ' 0 DENIED events' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "TZ=UTC systemctl show -p User -p ProtectSystem -p ProtectHome -p NoNewPrivileges -p CapabilityBoundingSet -p RestrictAddressFamilies -p IPAddressDeny -p ReadWritePaths -p MemoryMax pft-netwatch.service"
check "collect unit sandbox: ProtectSystem=strict, NoNewPrivileges, capabilities dac_read_search + sys_ptrace only, AF_UNIX only, IPAddressDeny any" "$(grep -qx 'ProtectSystem=strict' <<<"$XOUT" && grep -qx 'NoNewPrivileges=yes' <<<"$XOUT" && grep -qx 'CapabilityBoundingSet=cap_dac_read_search cap_sys_ptrace' <<<"$XOUT" && grep -qx 'RestrictAddressFamilies=AF_UNIX' <<<"$XOUT" && grep -qE '^IPAddressDeny=(0\.0\.0\.0/0 ::/0|any)$' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 11. fleet skew, rulecheck, timers, jobwatch"
x "sudo -n pft-fleet skew"
check "pft-fleet skew exit 0, netwatch CURRENT on both hosts, nothing BEHIND/MODIFIED/MISSING/UNEXPECTED/DIVERGED" "$([ "$XRC" = 0 ] && [ "$(grep -cE '^ *(validator|sentry) +netwatch +CURRENT' <<<"$XOUT")" = 2 ] && grep -qE '^ *SUMMARY CURRENT=[0-9]+ BEHIND=0 MODIFIED=0 MISSING=0 UNEXPECTED=0 DIVERGED=0$' <<<"$XOUT" && echo 0 || echo 1)"
x "R 'sudo -n systemctl start pft-jobwatch.service'; sudo -n systemctl start pft-jobwatch-pull.service; echo pulled"
x "s=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat | grep -E '^RESULT |netwatch'"
check "validator pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "R 's=\$(date +%s); sudo -n systemctl start pft-rulecheck.service; sudo -n journalctl -u pft-rulecheck.service --since @\$s --no-pager -o cat' | grep -E '^RESULT |netwatch'"
check "sentry pft-rulecheck RESULT OK" "$(grep -q '^RESULT OK ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n systemctl start pft-rulecheck-pull.service; echo pulled"
x "systemctl is-active pft-netwatch.timer pft-netwatch-pull@sentry.timer; R 'systemctl is-active pft-netwatch.timer'; systemctl is-failed pft-netwatch.service pft-netwatch-pull@sentry.service; R 'systemctl is-failed pft-netwatch.service'"
check "timers active and services not failed on both hosts" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && [ "$(grep -cx failed <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "TZ=UTC systemctl list-timers --all --no-pager pft-netwatch.timer pft-netwatch-pull@sentry.timer; TZ=UTC systemctl show -p TimersCalendar pft-netwatch.timer pft-netwatch-pull@sentry.timer; TZ=UTC systemctl show -p Result -p ExecMainStatus pft-netwatch.service pft-netwatch-pull@sentry.service"
check "timer calendars: collect every five minutes at :25, pull at :55; last results success" "$(grep -q 'OnCalendar=\*-\*-\* \*:00/5:25' <<<"$XOUT" && grep -q 'OnCalendar=\*-\*-\* \*:00/5:55' <<<"$XOUT" && [ "$(grep -cx 'Result=success' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n systemctl start pft-jobwatch.service; grep -E '^pft_jobwatch_job_(failed|missed|disabled)\{.*netwatch' $TF/pft_jobwatch_validator.prom; wc -c < $TF/pft_jobwatch_validator.prom"
check "jobwatch sees both validator netwatch timers: not failed, missed or disabled" "$([ "$(grep -cE 'netwatch.* 0$' <<<"$XOUT")" = 6 ] && echo 0 || echo 1)"

echo; echo "== 12. AFTER snapshot = BEFORE: no node restart, no config change, no Docker object created or removed"
x "node_snap"
check "AFTER node ids/StartedAt/RestartCount, config hashes and Docker object lists identical to BEFORE on both hosts" "$([ "$XOUT" = "$BEFORE_SNAP" ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full after the install" "$([ "$(grep -cE "$STATE_OK" <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"

echo; echo "== 13. end window, restore the real target, compare, keyescrow, read back the throwaway and every operator topic"
restore
NOW_SHA=absent; if sudo -n test -e "$NE"; then NOW_SHA="$(sudo -n sha256sum "$NE" | cut -c1-64)"; fi
check "pft-maint target back to its pre-run state ($NE: $([ "$HAD" = 1 ] && echo 'sha256 equal, not printed' || echo 'absent again'))" "$([ "$ORIG_SHA" = "$NOW_SHA" ] && echo 0 || echo 1)"
x "sudo -n test ! -e \$BK && echo backup gone"
x "sudo -n systemctl start pft-keyescrow.service; grep -h '^pft_keyescrow_drift_items{node=\"validator\"}' $TF/pft_keyescrow.prom"
check "pft-keyescrow re-run after the ntfy.env restore: validator drift_items 0" "$(grep -q '} 0$' <<<"$XOUT" && echo 0 || echo 1)"
x "sleep 5; curl -s --max-time 15 \"https://ntfy.sh/\$TT/json?poll=1&since=$since\" | jq -r '.title'"
# since quiet-alerts, pft-maint spools its start/end notices to the daily digest ("spooled ..., nothing sent"); the
# throwaway target stays installed for the window anyway, so nothing could have reached the operator's topic
check "pft-maint pushed nothing: its notices were spooled to the digest, the throwaway topic is empty" "$([ -z "$(tr -d '[:space:]' <<<"$XOUT")" ] && echo 0 || echo 1)"
x "for i in \$(seq 0 15 150); do n=\$(curl -s $PROM/api/v1/alerts | jq -r '[.data.alerts[] | select(.labels.alertname | test(\"PFTNet|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp\"))] | length'); echo \"+\${i}s: \$n\"; [ \"\$n\" = 0 ] && break; sleep 15; done; curl -s $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test(\"PFTNet|RuleDead|TextfileStale|Rulecheck|Fleet|Aptrust|Sched|PFTJob|KeyEscrow|Integrity|AppArmor|Seccomp\")) | \"still: \\(.labels.alertname) \\(.labels.host // .labels.instance) \\(.state)\"'; echo \$n"
check "no netwatch/rulecheck/fleet/aptrust/schedaudit/jobwatch/keyescrow/confinement alert pending or firing (silence left to run out)" "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts at the end" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "systemctl list-units --all --no-legend 'run-u*.service' 'run-u*.timer' | wc -l; R 'ls -d ~/pft-netwatch-* 2>/dev/null | wc -l'"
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
