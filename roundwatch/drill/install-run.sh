#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host install of ../roundwatch at the pushed HEAD, sentry first, inside ONE pft-maint window whose
# [MAINT] notices go to a throwaway topic, under an Alertmanager rollout silence that names only the audit alerts a
# new unit/timer/textfile can trip (rulecheck, schedaudit, jobwatch, fleet, integrity, privesc; never the pipeline
# watchdog) and is left to run out. Never touches postfiatd: no stop/restart/exec; `docker inspect` and the
# validator's host RPC server_info only.
#   0. preflight (read-only): tree clean + pushed, integrity/privesc PASS both hosts, validator full, no window, no
#      silence, only watchdog/digest alerts, PULL_SSH available, not installed (live) / prometheus.yml lists the rules.
#   1. silence + window.   2. live: pft-fleet sync fleet + aptrust (installed manifest + off-package allowlist).
#   3. sentry: HEAD's roundwatch/ extracted root-owned, install.sh --container postfiatd-sentry, then again
#      (idempotent: every file unchanged, collector not restarted).   4. validator: same for postfiatd, PULL_SSH
#      copied from /etc/pft-valwatch.env, install.sh --pull postfiatd-sentry.   5. installed sha256 == HEAD (both).
#   6. no sandbox denials, collectors run with no capabilities.   7. live: Prometheus reload, 3 rules health ok,
#      pft_roundwatch_up 1 for both containers, rulecheck clean.   8. window ends; schedaudit/integrity accept,
#      privesc/integrity PASS, fleet skew, aptrust, jobwatch.   9. postfiatd IDs + StartedAt unchanged, validator
#      full, both operator topics 0 messages since the start.
# MODE=dry (default): same steps without 2 and 7, then `install.sh --uninstall --purge` on both hosts and the conf /
# state dir removed, so both hosts end at their baseline (integrity PASS without an accept). MODE=live: recorded.
#   MODE=live bash roundwatch/drill/install-run.sh 2>&1 | tee LOG     (repo root, agent user, on the validator)
#   PREFLIGHT_ONLY=1 bash roundwatch/drill/install-run.sh             (step 0 only; changes nothing)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
MODE="${MODE:-dry}"; case "$MODE" in dry|live) ;; *) echo "MODE must be dry or live" >&2; exit 3 ;; esac
TASK=task_04e3d3e16a1594244b191076c13a51ae
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
REASON="$TASK: pft-roundwatch install at $SHORT"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
TF=/var/lib/pft-exporter/textfile; RC_CONF=/etc/pft-rulecheck.conf
SRC=/usr/local/src/pft-roundwatch-$SHORT        # root-owned copy of HEAD's roundwatch/ on each host
FILES="/usr/local/bin/pft-roundwatch /usr/local/lib/pft-roundwatch/roundwatch.py /usr/local/lib/pft-roundwatch/wsclient.py /etc/systemd/system/pft-roundwatch@.service"
PULLFILES="/etc/systemd/system/pft-roundwatch-pull@.service /etc/systemd/system/pft-roundwatch-pull@.timer"
ME="$(id -un)"; HN="$(hostname)"
TT="pft-drill-roundwatch-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }       # sentry, root login; no stdin
RIN() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }                # same, passes stdin (archives)
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
OPS="$(mktemp)"; chmod 600 "$OPS"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#@LOOP@#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#@LOOP@#127.0.0.1#g; s#$TT#<throwaway-topic>#g; s#runuser -u [a-z0-9_-]+#runuser -u <operator>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1" | red; else echo "CHECK FAIL $1" | red; FAILS=$((FAILS + 1)); fi; }
stop_if_failed() { [ "$FAILS" = 0 ] || { echo "RESULT: stopped after a failed check ($1) - $FAILS failed -> FAIL"; exit 1; }; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-roundwatch
SWAPPED=0; MAINT=0; HAD=0
since="$(date -u +%s)"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (real target restored)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    echo "\$ sudo -n systemctl start pft-keyescrow.service   (it fingerprints that env file)"; sudo -n systemctl start pft-keyescrow.service
    SWAPPED=0
  fi
  sudo -n rm -rf -- "$SRC"; R "rm -rf -- $SRC" || true
}
trap 'restore; rm -f "$OPS"' EXIT
ids() {
  printf 'validator %s\n' "$(docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd)"
  printf 'sentry %s\n' "$(R "docker inspect -f '{{.Id}} {{.State.StartedAt}}' postfiatd-sentry")"
}
state() { curl -s -m 10 http://127.0.0.1:5005 -d '{"method":"server_info"}' | jq -r .result.info.server_state; }

echo "roundwatch two-host install MODE=$MODE - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - HEAD $SHA"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }
git fetch -q origin
[ "$(git rev-parse origin/main)" = "$SHA" ] || { echo "HEAD is not pushed - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "git show -s --format='%H %ad %s' --date=iso-strict HEAD; sha256sum roundwatch/pft-roundwatch.sh roundwatch/roundwatch.py roundwatch/wsclient.py roundwatch/install.sh roundwatch/systemd/* roundwatch/drill/install-run.sh alerts/roundwatch.rules.yml"
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-privesc audit | tail -1; R 'pft-privesc audit | tail -1'"
check "pft-privesc PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "state"
check "validator server_state full or proposing" "$(grep -qxE 'full|proposing' <<<"$XOUT" && echo 0 || echo 1)"
x "ids"; PRE_IDS="$XOUT"
check "both postfiatd container IDs + StartedAt read" "$([ "$(grep -cE '^(validator|sentry) [0-9a-f]{64} 20[0-9-]+T' <<<"$PRE_IDS")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-maint status | head -1; R 'pft-maint status | head -1'"
check "no pft-maint window open" "$([ "$(grep -c 'no maintenance window' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'"
check "no active Alertmanager silence" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\\(.state) \\(.labels.alertname) notify=\\(.labels.notify // \"-\")\"' | sort | uniq -c"
check "Prometheus: only the watchdog and digest-only alerts active" "$(grep -q PFTAlertPipelineWatchdog <<<"$XOUT" && ! grep -vE 'PFTAlertPipelineWatchdog |notify=digest$' <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
x "ls $FILES $PULLFILES /etc/pft-roundwatch.env 2>&1 | grep -c 'No such file'; R \"ls $FILES /etc/pft-roundwatch.env 2>&1 | grep -c 'No such file'\"; ls $TF | grep -c roundwatch; R 'ls $TF | grep -c roundwatch'"
check "not installed on either host (no files, no textfile)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "7 5 0 0 " ] && echo 0 || echo 1)"
x "sudo -n grep -c '^PULL_SSH=.' /etc/pft-valwatch.env; sudo -n bash -c 'c=\"\$(sed -n \"s/^PULL_SSH=//p\" /etc/pft-valwatch.env | tr -d \"\\\"\")\"; \$c true' && echo pull-ssh-ok"
check "PULL_SSH from /etc/pft-valwatch.env reaches the sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 pull-ssh-ok " ] && echo 0 || echo 1)"
x "R 'command -v nsenter setpriv python3 | wc -l'; command -v nsenter setpriv python3 | wc -l"
check "nsenter, setpriv, python3 on both hosts" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "3 3 " ] && echo 0 || echo 1)"
x "grep -c '^roundwatch ' fleet/manifest.tsv; grep -c roundwatch.rules.yml alerts/prometheus.yml"
if [ "$MODE" = live ]; then
  check "HEAD: 6 manifest rows, prometheus.yml lists the rules" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 1 " ] && echo 0 || echo 1)"
else
  check "HEAD: 6 manifest rows; dry: rules not listed (nothing is loaded)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "6 0 " ] && echo 0 || echo 1)"
fi
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found (monitor + alert bridge at least)" "$([ "$(wc -l < "$OPS")" -ge 2 ] && echo 0 || echo 1)"
stop_if_failed preflight
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "RESULT: preflight only - 0 failed -> PASS"; exit 0; }

echo; echo "== 1. rollout silence + pft-maint window ([MAINT] to a throwaway topic)"
ends="$(date -u -d '+45 min' +%FT%TZ)"
SBODY="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$ends" --arg c "$TASK roundwatch rollout ($MODE) $SHORT" \
  '{matchers: [{name: "alertname", value: "PFTRoundSlow|PFTLedgerStreamStall|PFTRoundwatchDown|PFTRuleDead|PFTTextfileStale|PFTRulecheck.*|PFTFleet.*|PFTSchedEntryUnexpected|PFTSchedFinding.*|PFTJob.*|PFTIntegrity.*|PFTPrivesc.*|PFTAptrust.*", isRegex: true, isEqual: true}],
    startsAt: $s, endsAt: $e, createdBy: "roundwatch-install", comment: $c}')"
SIL="$(curl -s --max-time 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
check "Alertmanager rollout silence until $ends (not the watchdog)" "$([ -n "$SIL" ] && echo 0 || echo 1)"
sudo -n test -e "$NE" && HAD=1
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && SWAPPED=1; check "throwaway [MAINT] target installed" "$XRC"
x "sudo -n pft-maint start --ttl 40m --reason '$TASK roundwatch install ($MODE)'"
[ "$XRC" = 0 ] && MAINT=1; check "pft-maint window open" "$XRC"
w=0; until R "pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
stop_if_failed window

if [ "$MODE" = live ]; then
  echo; echo "== 2. pft-fleet: installed manifest (fleet) + off-package allowlist copy (aptrust) at HEAD"
  for a in fleet aptrust; do
    x "sudo -n pft-fleet sync --addon $a --to $SHA --apply --reason '$REASON (manifest rows)' | tail -4"
    check "pft-fleet sync $a" "$XRC"
  done
  stop_if_failed "fleet sync"
fi

echo; echo "== 3. sentry: install.sh --container postfiatd-sentry from a root-owned copy of HEAD, twice"
x "git archive --format=tar $SHA roundwatch | RIN 'rm -rf -- $SRC && install -d -o root -g root -m 755 $SRC && tar -x --no-same-owner -C $SRC && chown -R root:root $SRC && chmod -R go-w $SRC'"
x "R 'stat -c \"%U %a\" $SRC $SRC/roundwatch/install.sh; cd $SRC/roundwatch && sha256sum pft-roundwatch.sh roundwatch.py wsclient.py install.sh'"
x "R 'bash $SRC/roundwatch/install.sh --container postfiatd-sentry'"
check "sentry: install exit 0, subscribed textfile" "$([ "$XRC" = 0 ] && grep -q 'pft_roundwatch_up{container="postfiatd-sentry"} 1' <<<"$XOUT" && echo 0 || echo 1)"
stop_if_failed "sentry install"
x "R 'bash $SRC/roundwatch/install.sh --container postfiatd-sentry'"
check "sentry: re-run is a no-op (4 x unchanged, already running, no install)" "$([ "$XRC" = 0 ] && [ "$(grep -c ' unchanged ' <<<"$XOUT")" = 4 ] && grep -q 'already running, files unchanged' <<<"$XOUT" && ! grep -q ' installed ' <<<"$XOUT" && echo 0 || echo 1)"

echo; echo "== 4. validator: install.sh (postfiatd) twice, then the sentry pull"
x "git archive --format=tar $SHA roundwatch | sudo -n bash -c 'rm -rf -- $SRC && install -d -o root -g root -m 755 $SRC && tar -x --no-same-owner -C $SRC && chown -R root:root $SRC && chmod -R go-w $SRC' && sudo -n stat -c '%U %a' $SRC $SRC/roundwatch/install.sh"
x "sudo -n bash $SRC/roundwatch/install.sh"
check "validator: install exit 0, subscribed textfile" "$([ "$XRC" = 0 ] && grep -q 'pft_roundwatch_up{container="postfiatd"} 1' <<<"$XOUT" && echo 0 || echo 1)"
stop_if_failed "validator install"
x "sudo -n bash $SRC/roundwatch/install.sh"
check "validator: re-run is a no-op (4 x unchanged, already running, no install)" "$([ "$XRC" = 0 ] && [ "$(grep -c ' unchanged ' <<<"$XOUT")" = 4 ] && grep -q 'already running, files unchanged' <<<"$XOUT" && ! grep -q ' installed ' <<<"$XOUT" && echo 0 || echo 1)"
x "sudo -n bash -c 'grep -q \"^PULL_SSH=.\" /etc/pft-roundwatch.env || { echo \"# validator: pull the sentry textfile (same access path as pft-valwatch)\"; grep \"^PULL_SSH=\" /etc/pft-valwatch.env; } >> /etc/pft-roundwatch.env'; sudo -n stat -c '%a %U' /etc/pft-roundwatch.env; sudo -n grep -c '^PULL_SSH=.' /etc/pft-roundwatch.env"
x "sudo -n bash $SRC/roundwatch/install.sh --pull postfiatd-sentry"
check "validator: first pull through the unit, timer enabled" "$([ "$XRC" = 0 ] && grep -q 'pft_roundwatch_up{container="postfiatd-sentry"} 1' <<<"$XOUT" && echo 0 || echo 1)"
x "systemctl is-active pft-roundwatch@postfiatd.service pft-roundwatch-pull@postfiatd-sentry.timer; R 'systemctl is-active pft-roundwatch@postfiatd-sentry.service'"
check "collector active on both hosts, pull timer active" "$([ "$(grep -cx active <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
stop_if_failed "pull"

echo; echo "== 5. installed bytes == HEAD (both hosts)"
x "for f in pft-roundwatch.sh roundwatch.py wsclient.py systemd/pft-roundwatch@.service systemd/pft-roundwatch-pull@.service systemd/pft-roundwatch-pull@.timer; do printf '%s  HEAD:roundwatch/%s\n' \"\$(git show $SHA:roundwatch/\$f | sha256sum | cut -c1-64)\" \"\$f\"; done"
HEADSUMS="$XOUT"
x "sudo -n sha256sum $FILES $PULLFILES | sed 's/^/validator /'; R 'sha256sum $FILES' | sed 's/^/sentry /'"
n=0; for f in pft-roundwatch.sh roundwatch.py wsclient.py systemd/pft-roundwatch@.service; do
  h="$(grep "HEAD:roundwatch/$f\$" <<<"$HEADSUMS" | cut -c1-64)"; n=$((n + $(grep -c "^[a-z]* $h " <<<"$XOUT")))
done
for f in systemd/pft-roundwatch-pull@.service systemd/pft-roundwatch-pull@.timer; do
  h="$(grep "HEAD:roundwatch/$f\$" <<<"$HEADSUMS" | cut -c1-64)"; n=$((n + $(grep -c "^validator $h " <<<"$XOUT")))
done
check "installed sha256 == HEAD: 6 files validator + 4 sentry ($n/10)" "$([ "$n" = 10 ] && echo 0 || echo 1)"
x "stat -c '%U:%G %a %n' $FILES $PULLFILES /usr/local/lib/pft-roundwatch /var/lib/pft-roundwatch; R 'stat -c \"%U:%G %a %n\" $FILES /usr/local/lib/pft-roundwatch /var/lib/pft-roundwatch'"
check "every installed file and dir root-owned" "$([ "$(grep -vc '^root:root ' <<<"$XOUT")" = 0 ] && echo 0 || echo 1)"

echo; echo "== 6. sandbox: no denials, collector without capabilities, one subscribe per connection"
sleep 20
x "sudo -n journalctl --utc -u pft-roundwatch@postfiatd.service -u pft-roundwatch-pull@postfiatd-sentry.service --since @$since --no-pager | grep -cE 'Permission denied|Operation not permitted|Could not set|denied|Traceback'; R \"journalctl --utc -u pft-roundwatch@postfiatd-sentry.service --since @$since --no-pager | grep -cE 'Permission denied|Operation not permitted|Could not set|denied|Traceback'\""
check "no sandbox denial or traceback in either unit's journal" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
x "p=\$(systemctl show -p MainPID --value pft-roundwatch@postfiatd.service); grep -E '^(Cap(Inh|Prm|Eff|Bnd|Amb)|NoNewPrivs):' /proc/\$p/status; tr '\\0' ' ' < /proc/\$p/cmdline; echo; R 'p=\$(systemctl show -p MainPID --value pft-roundwatch@postfiatd-sentry.service); grep -E \"^(CapEff|CapBnd|NoNewPrivs):\" /proc/\$p/status'"
check "collector processes: CapEff/CapBnd 0, NoNewPrivs 1 (both hosts)" "$([ "$(grep -cE '^(CapEff|CapBnd):[[:space:]]+0+$' <<<"$XOUT")" = 4 ] && [ "$(grep -cE '^NoNewPrivs:[[:space:]]+1$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n journalctl --utc -u pft-roundwatch@postfiatd.service --since @$since --no-pager -o cat | grep -cE '^20[0-9-]+T[0-9:]+Z connected #'; R \"journalctl --utc -u pft-roundwatch@postfiatd-sentry.service --since @$since --no-pager -o cat | grep -cE '^20[0-9-]+T[0-9:]+Z connected #'\""
check "one connection (one subscribe) per collector so far" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "1 1 " ] && echo 0 || echo 1)"

if [ "$MODE" = live ]; then
  echo; echo "== 7. Prometheus: rules loaded now that both series exist; rulecheck clean"
  x "sudo -n docker kill -s HUP pft-prometheus >/dev/null && sleep 5 && curl -s -m 10 $PROM/api/v1/status/runtimeinfo | jq -r .data.reloadConfigSuccess && for i in \$(seq 24); do r=\"\$(curl -s -m 10 $PROM/api/v1/rules | jq -r '.data.groups[] | select(.name == \"pft-roundwatch\") | .rules[] | \"\\(.name) for=\\(.duration) notify=\\(.labels.notify // \"-\") health=\\(.health)\"')\"; [ \"\$(grep -c health=ok <<<\"\$r\")\" = 3 ] && break; sleep 5; done; echo \"\$r\"; echo \"after \$((i * 5)) s\""
  check "reload ok; PFTRoundSlow (900 s, digest), PFTLedgerStreamStall (120 s), PFTRoundwatchDown (300 s) health ok" "$(grep -qx true <<<"$XOUT" && grep -q 'PFTRoundSlow for=900 notify=digest health=ok' <<<"$XOUT" && grep -q 'PFTLedgerStreamStall for=120 notify=- health=ok' <<<"$XOUT" && grep -q 'PFTRoundwatchDown for=300 notify=- health=ok' <<<"$XOUT" && echo 0 || echo 1)"
  sleep 45
  x "curl -s -m 10 $PROM/api/v1/query --data-urlencode 'query=pft_roundwatch_up' | jq -r '.data.result[] | \"\\(.metric.container) \\(.value[1])\"' | sort"
  check "Prometheus scrapes pft_roundwatch_up 1 for postfiatd and postfiatd-sentry" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "postfiatd 1 postfiatd-sentry 1 " ] && echo 0 || echo 1)"
  x "sudo -n systemctl start pft-rulecheck.service; systemctl show -p Result --value pft-rulecheck.service; sudo -n pft-rulecheck check 2>&1 | grep -E 'roundwatch|^RESULT'"
  check "rulecheck: 3 roundwatch rules LIVE, nothing DEAD/STALE/MISSING/UNCONFIGURED" "$(grep -qx success <<<"$XOUT" && [ "$(grep -cE '^LIVE +pft-roundwatch/' <<<"$XOUT")" = 3 ] && grep -q 'DEAD 0 ERROR 0' <<<"$XOUT" && grep -q 'STALE 0 MISSING 0 LEFTOVER 0 UNCONFIGURED 0' <<<"$XOUT" && echo 0 || echo 1)"
  x "R 'systemctl start pft-rulecheck.service; pft-rulecheck check 2>&1 | grep -E \"roundwatch|^RESULT\"'"
  check "rulecheck clean on the sentry" "$(grep -q 'STALE 0 MISSING 0 LEFTOVER 0 UNCONFIGURED 0' <<<"$XOUT" && echo 0 || echo 1)"
else
  echo; echo "== 7. dry: uninstall --purge on both hosts, conf + state removed (hosts back to baseline)"
  x "sudo -n bash $SRC/roundwatch/install.sh --pull postfiatd-sentry --uninstall; sudo -n bash $SRC/roundwatch/install.sh --uninstall --purge; sudo -n rm -f /etc/pft-roundwatch.env; sudo -n rmdir /var/lib/pft-roundwatch; sudo -n systemctl daemon-reload"
  check "validator uninstalled" "$([ "$XRC" = 0 ] && grep -q 'no instance left' <<<"$XOUT" && echo 0 || echo 1)"
  x "R 'bash $SRC/roundwatch/install.sh --uninstall --container postfiatd-sentry --purge; rm -f /etc/pft-roundwatch.env; rmdir /var/lib/pft-roundwatch; systemctl daemon-reload'"
  check "sentry uninstalled" "$([ "$XRC" = 0 ] && grep -q 'no instance left' <<<"$XOUT" && echo 0 || echo 1)"
  x "sudo -n grep -c roundwatch $RC_CONF; R 'grep -c roundwatch $RC_CONF'; ls $FILES $PULLFILES 2>&1 | grep -c 'No such file'; ls $TF | grep -c roundwatch"
  check "no rulecheck line, no file, no textfile left" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 6 0 " ] && echo 0 || echo 1)"
fi

echo; echo "== 8. window ends; baselines"
restore
if [ "$MODE" = live ]; then
  x "sudo -n pft-schedaudit audit | grep ^SUMMARY; R 'pft-schedaudit audit | grep ^SUMMARY'"
  if [ "$(grep -c 'unexpected_findings=0 new=0 removed=0' <<<"$XOUT")" != 2 ]; then
    x "sudo -n pft-schedaudit accept --reason '$REASON' && sudo -n pft-schedaudit collect; R \"pft-schedaudit accept --reason '$TASK roundwatch collector' && pft-schedaudit collect\""
    x "sudo -n pft-schedaudit audit | grep ^SUMMARY; R 'pft-schedaudit audit | grep ^SUMMARY'"
  fi
  check "schedaudit: no unexpected, new or removed entry (both hosts)" "$([ "$(grep -c 'unexpected_findings=0 new=0 removed=0' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  x "sudo -n pft-integrity verify | grep -E '^(WARN|FAIL)' | head -20; R 'pft-integrity verify | grep -E \"^(WARN|FAIL)\" | head -20'"
  x "sudo -n pft-integrity accept --reason '$REASON' | tail -1; R \"pft-integrity accept --reason '$TASK: pft-roundwatch install at $SHORT' | tail -1\""
fi
x "sudo -n pft-integrity verify | tail -1; R 'pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-privesc audit | tail -1; R 'pft-privesc audit | tail -1'"
check "pft-privesc PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
if [ "$MODE" = live ]; then
  x "sudo -n pft-fleet skew | grep -E ' roundwatch |^SUMMARY'; echo skew_rc=\${PIPESTATUS[0]}"
  check "pft-fleet skew rc 0 (roundwatch files = a committed version)" "$(grep -qx 'skew_rc=0' <<<"$XOUT" && echo 0 || echo 1)"
  x "sudo -n pft-aptrust audit | grep -E '^(WARN|FAIL)' | grep -c roundwatch; R 'pft-aptrust audit | grep -E \"^(WARN|FAIL)\" | grep -c roundwatch'"
  check "aptrust: no WARN/FAIL for roundwatch files (both hosts)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
  x "sudo -n pft-jobwatch collect >/dev/null && sudo -n pft-jobwatch inventory | grep roundwatch"
  check "jobwatch lists the pull timer" "$(grep -q 'pft-roundwatch-pull@postfiatd-sentry.timer' <<<"$XOUT" && echo 0 || echo 1)"
fi

echo; echo "== 9. postfiatd untouched, operator topics quiet"
x "ids"
check "postfiatd container IDs + StartedAt unchanged (both hosts)" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
x "state"
check "validator server_state full or proposing" "$(grep -qxE 'full|proposing' <<<"$XOUT" && echo 0 || echo 1)"
sleep 30
x "curl -s -m 15 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | .title'"
check "throwaway topic got the [MAINT] notices" "$(grep -q 'MAINT' <<<"$XOUT" && echo 0 || echo 1)"
tot=0; while read -r t; do n="$(curl -s -m 15 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .id' | wc -l)"; tot=$((tot + n)); done < "$OPS"
echo "operator topics read back: $(wc -l < "$OPS"), messages since the start: $tot"
check "0 messages on every operator topic since the run started" "$([ "$tot" = 0 ] && echo 0 || echo 1)"
echo "RESULT: MODE=$MODE - $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
