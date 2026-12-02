#!/usr/bin/env bash
# shellcheck disable=SC2016  # remote commands are single-quoted on purpose (they expand on the sentry)
# task_fa00: recorded two-host DNS resolver migration with pft-resolvers. Never touches postfiatd: no stop/restart/
# exec/config/image change; `docker inspect`, the validator's loopback RPC server_info and Prometheus only.
#   0. preflight (read-only, both hosts)
#   1. window: AM silences (sentry-labelled, then validator; DNS/audit alert names), throwaway [MAINT] target,
#      pft-maint window, wait until the sentry sees it
#   2. install: MODE=final -> ff-merge SHA into main, pft-fleet sync fleet/aptrust/resolvers (both hosts);
#      MODE=dry -> root-owned copy of SHA in DRYDIR on both hosts (outside the offpkg dirs), removed at the end
#   3. sentry: plan -> apply -> verify -> rollback -> verify --expect old -> re-apply -> verify PASS
#      (MODE=dry: ends with a final rollback + verify --expect old, the validator stage is skipped)
#   4. validator: plan -> apply -> verify PASS; server_state full, peers > 0
#   5. MODE=final: dnsaudit accept lines for dnssec:stub/container removed (backed up) -> pft-dnsaudit audit PASS
#      with 0 accepted; pft-integrity accept --reason task_fa00 on both hosts; integrity/privesc/aptrust PASS
#   6. window ends; postfiatd ID + StartedAt unchanged on both hosts; operator topics read back (0 self-caused)
# MODE=revert undoes a final run on both hosts (to re-record it): preflight expects both hosts applied, then inside the
# same silences + window: validator rollback -> verify --expect old, sentry rollback -> verify --expect old, the
# pre-run /etc/pft-dnsaudit.accept restored from its backup, dnsaudit PASS (2 accepted), integrity accept; step 6.
# Runs on the validator as the agent user; `ssh relay` reaches the sentry. The repo this script sits in (a worktree on
# branch BR, pushed at SHA) supplies the tool; LIVE_REPO is the checkout pft-fleet installs from (MODE=final merges
# SHA into its main). TOPIC_ENVS = extra env files holding NTFY_TOPIC= lines to read back (never printed);
# RED_PATHS = extra path prefixes the redactor masks.
#   MODE=dry|final [PREFLIGHT_ONLY=1] LIVE_REPO=DIR bash resolvers/drill/run.sh SHA 2>&1 | tee LOG   (LOG outside the repo)
set -uo pipefail
SHA="${1:?usage: MODE=dry|final LIVE_REPO=DIR run.sh SHA}"; MODE="${MODE:-dry}"
HERE="$(cd "$(dirname "$0")" && pwd)"; WT="$(git -C "$HERE" rev-parse --show-toplevel)"
MAIN="${LIVE_REPO:?LIVE_REPO = the checkout pft-fleet installs from}"
export TZ=UTC
TASK=task_fa00cbe360bc54137178afd1d439856f
SHORT="${SHA:0:7}"; BR=task-fa00-resolvers
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
DRYDIR=/usr/local/lib/pft-resolvers-dry
case "$MODE" in dry) TOOL="$DRYDIR/pft-resolvers" ;; final|revert) TOOL=/usr/local/bin/pft-resolvers ;; *) echo "MODE dry|final|revert"; exit 3 ;; esac
REVERT_FROM="${REVERT_FROM:-}"   # MODE=revert: short SHA of the final run whose dnsaudit.accept backup is restored
ME="$(id -un)"; HN="$(hostname)"
TT="pft-drill-resolvers-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
export RED_USER="$ME" RED_HOSTS="$HN $RHN" RED_HOME="$HOME" RED_TT="$TT"
RED="$(mktemp -p "$HOME/.cache")"; cp "$HERE/red.pl" "$RED"   # a copy: the script must not read repo files that may change
red() { perl "$RED"; }
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
XRC=0; XOUT=""
x() { printf '$ %s\n' "$*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1" | red; else echo "CHECK FAIL $1" | red; FAILS=$((FAILS + 1)); fi; }
stop_if_failed() { [ "$FAILS" = 0 ] || { echo "RESULT: stopped after a failed check ($1) - $FAILS failed -> FAIL"; exit 1; }; }
NE=/etc/pft-maint/ntfy.env; NBK=/etc/pft-maint/ntfy.env.pre-resolvers
SWAPPED=0; MAINT=0; HAD=0; SILS=()
since="$(date -u +%s)"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$NBK \$NE   (real target restored)"; sudo -n mv -f "$NBK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before)"; sudo -n rm -f "$NE"; fi
    echo "\$ sudo -n systemctl start pft-keyescrow.service   (it fingerprints that env file)"; sudo -n systemctl start pft-keyescrow.service
    SWAPPED=0
  fi
  if [ "$MODE" = dry ]; then sudo -n rm -rf -- "$DRYDIR"; R "sudo -n rm -rf -- $DRYDIR"; fi
}
expire_sils() { # expire this run's silences once only the watchdog/digest alerts are active; else leave them to run out
  [ "${#SILS[@]}" -gt 0 ] || return 0
  x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\\(.state) \\(.labels.alertname) notify=\\(.labels.notify // \"-\")\"' | sort | uniq -c"
  if grep -vE 'PFTAlertPipelineWatchdog |notify=digest$' <<<"$XOUT" | grep -q .; then
    echo "an alert other than the watchdog/digest set is active: silences left to expire on their own (${#SILS[@]})"
    check "only the watchdog/digest alerts active before expiring the silences" 1
  else
    ne=0; for id in "${SILS[@]}"; do [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X DELETE "$AM/api/v2/silence/$id")" = 200 ] && ne=$((ne + 1)); done
    echo "silences expired: $ne of ${#SILS[@]}"
    check "every run silence expired (HTTP 200)" "$([ "$ne" = "${#SILS[@]}" ] && echo 0 || echo 1)"
    x "curl -s -m 10 $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'"
    check "no active Alertmanager silence left" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
  fi
  SILS=()
}
trap 'restore; expire_sils; rm -f "$OPS" "$RED"' EXIT
ids() {
  printf 'validator %s\n' "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} restarts={{.RestartCount}}' postfiatd)"
  printf 'sentry %s\n' "$(R "docker inspect -f '{{.Id}} {{.State.StartedAt}} restarts={{.RestartCount}}' postfiatd-sentry")"
}
health() { # server_state + peers: validator from its loopback RPC, sentry from Prometheus (no exec into the sentry)
  printf 'validator %s\n' "$(curl -s -m 10 http://127.0.0.1:5005 -d '{"method":"server_info"}' | jq -r '.result.info | "server_state=\(.server_state) peers=\(.peers) validated=\(.validated_ledger.seq)"')"
  printf 'sentry %s\n' "$(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state{container="postfiatd-sentry"} == 1' | jq -r '.data.result[0].metric.state // "unknown"' | sed 's/^/server_state=/') $(curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_peers{container="postfiatd-sentry"}' | jq -r '"peers=\(.data.result[0].value[1] // "unknown")"')"
}
health_ok() { # HOST-LABEL: server_state full|proposing and peers > 0 in XOUT
  grep -E "^$1 server_state=(full|proposing) peers=[1-9][0-9]*( |$)" <<<"$XOUT" >/dev/null && echo 0 || echo 1
}
on() { if [ "$1" = sentry ]; then R "$2"; else eval "$2"; fi; }
step() { # HOST CMD EXPECT-RC GREP-OK DESCRIPTION
  x "on $1 '$2'"
  check "$1: $5" "$([ "$XRC" = "$3" ] && { [ -z "$4" ] || grep -qE -- "$4" <<<"$XOUT"; } && echo 0 || echo 1)"
}

echo "pft-resolvers two-host migration ($MODE) - $(date -u +%FT%TZ) - $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"') - SHA $SHA"

echo; echo "== 0. preflight (read-only)"
git -C "$WT" fetch -q origin
x "git -C $WT rev-parse HEAD origin/$BR; git -C $WT status --short | wc -l; git -C $MAIN status --short | wc -l; git -C $MAIN merge-base --is-ancestor main $SHA && echo ff-possible"
check "worktree clean at SHA, $BR pushed at SHA, live main clean and fast-forwardable" "$([ "$(sed -n 1p <<<"$XOUT")" = "$SHA" ] && [ "$(sed -n 2p <<<"$XOUT")" = "$SHA" ] && [ "$(sed -n 3p <<<"$XOUT")" = 0 ] && [ "$(sed -n 4p <<<"$XOUT")" = 0 ] && grep -qx ff-possible <<<"$XOUT" && echo 0 || echo 1)"
x "git -C $WT show -s --format='%H %cI %s' $SHA; for f in resolvers/pft-resolvers.sh resolvers/tests/run-tests.sh resolvers/tests/netplan-merge.sh resolvers/drill/run.sh resolvers/drill/red.pl dnsaudit/pft-dnsaudit.sh; do printf '%s  %s:%s\n' \"\$(git -C $WT show $SHA:\$f | sha256sum | cut -c1-64)\" $SHORT \$f; done; sha256sum \$0 | sed 's|  .*|  running resolvers/drill/run.sh|'"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-privesc audit | tail -1; R 'sudo -n pft-privesc audit | tail -1'"
check "pft-privesc PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "health"
check "validator full/proposing with peers > 0" "$(health_ok validator)"
check "sentry full/proposing with peers > 0" "$(health_ok sentry)"
x "ids"; PRE_IDS="$XOUT"
check "both postfiatd container IDs + StartedAt read" "$([ "$(grep -cE '^(validator|sentry) [0-9a-f]{64} 20[0-9-]+T' <<<"$PRE_IDS")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-maint status | head -1; R 'sudo -n pft-maint status | head -1'"
check "no pft-maint window open" "$([ "$(grep -c 'no maintenance window' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '[.[] | select(.status.state == \"active\")] | length'"
check "no active Alertmanager silence" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\\(.state) \\(.labels.alertname) notify=\\(.labels.notify // \"-\")\"' | sort | uniq -c"
check "Prometheus: only the watchdog and digest-only alerts active" "$(grep -q PFTAlertPipelineWatchdog <<<"$XOUT" && ! grep -vE 'PFTAlertPipelineWatchdog |notify=digest$' <<<"$XOUT" | grep -q . && echo 0 || echo 1)"
x "ls /etc/systemd/resolved.conf.d/90-pft-resolvers.conf /etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf /var/lib/pft-resolvers/backup 2>&1 | grep -c 'No such file'; R 'ls /etc/systemd/resolved.conf.d/90-pft-resolvers.conf /etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf /var/lib/pft-resolvers/backup 2>&1 | grep -c \"No such file\"'"
if [ "$MODE" = revert ]; then
  check "applied on both hosts (drop-ins + live backup present)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "0 0 " ] && echo 0 || echo 1)"
  x "sudo -n ls /var/lib/pft-resolvers/pft-dnsaudit.accept.pre-$REVERT_FROM; R 'sudo -n ls /var/lib/pft-resolvers/pft-dnsaudit.accept.pre-$REVERT_FROM'"
  check "dnsaudit acceptance backup of the $REVERT_FROM run present on both hosts" "$([ -n "$REVERT_FROM" ] && [ "$XRC" = 0 ] && echo 0 || echo 1)"
else
  check "not applied on either host (no drop-ins, no live backup)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "3 3 " ] && echo 0 || echo 1)"
  x "sudo -n pft-dnsaudit audit | tail -1; R 'sudo -n pft-dnsaudit audit | tail -1'"
  check "pft-dnsaudit PASS on both hosts (2 accepted before the migration)" "$([ "$(grep -c 'RESULT: PASS.* 2 accepted' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
fi
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  for f in ${TOPIC_ENVS:-}; do sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found (monitor + alert bridge at least)" "$([ "$(wc -l < "$OPS")" -ge 2 ] && echo 0 || echo 1)"
stop_if_failed preflight
[ "${PREFLIGHT_ONLY:-0}" = 1 ] && { echo "RESULT: preflight only - 0 failed -> PASS"; exit 0; }

echo; echo "== 1. silences + throwaway [MAINT] target + pft-maint window"
sil() { # COMMENT MATCHERS-JSON -> silence id (60 min; expired in step 6 unless something fired under it)
  local b
  b="$(jq -nc --arg s "$(date -u +%FT%TZ)" --arg e "$(date -u -d '+60 min' +%FT%TZ)" --arg c "$TASK resolver migration ($MODE): $1" \
    --argjson m "$2" '{matchers: $m, startsAt: $s, endsAt: $e, createdBy: "pft-agent", comment: $c}')"
  echo "silence $1: $(jq -c .matchers <<<"$b")" | red >&2   # stderr: stdout is the captured id
  curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$b" | jq -r '.silenceID // empty'
}
NOWD='{"name":"alertname","value":"PFTAlertPipelineWatchdog","isRegex":false,"isEqual":false}'
for spec in "sentry-host|{\"name\":\"host\",\"value\":\"sentry\",\"isRegex\":false,\"isEqual\":true}" \
            "sentry-container|{\"name\":\"container\",\"value\":\"postfiatd-sentry\",\"isRegex\":false,\"isEqual\":true}" \
            "dns-and-audit-alerts|{\"name\":\"alertname\",\"value\":\"PFTDNSAudit.*|PFTIntegrity.*|PFTAptrust.*|PFTFleet.*|PFTEgress.*|PFTPrivesc.*|PFTTextfileStale|PFTRuleDead|PFTAlertPath.*\",\"isRegex\":true,\"isEqual\":true}"; do
  id="$(sil "${spec%%|*}" "[${spec#*|},$NOWD]")"; SILS+=("$id"); check "silence ${spec%%|*} created" "$([ -n "$id" ] && echo 0 || echo 1)"
done
sudo -n test -e "$NE" && HAD=1
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $NBK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' '$TT' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && SWAPPED=1; check "throwaway [MAINT] target installed" "$XRC"
x "sudo -n pft-maint start --ttl 50m --reason '$TASK resolver migration ($MODE)'"
[ "$XRC" = 0 ] && MAINT=1; check "pft-maint window open on the validator" "$XRC"
w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
stop_if_failed window

echo; echo "== 2. install pft-resolvers ($MODE) at $SHORT"
RS() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; } # stdin passes through (deploy archive)
if [ "$MODE" = revert ]; then
  echo "(revert: the installed tool is used as is)"
elif [ "$MODE" = dry ]; then
  inst="install -d -o root -g root -m 755 $DRYDIR && tar -xO resolvers/pft-resolvers.sh > $DRYDIR/pft-resolvers && chown root:root $DRYDIR/pft-resolvers && chmod 755 $DRYDIR/pft-resolvers"
  x "git -C $WT archive --format=tar $SHA resolvers/pft-resolvers.sh | sudo -n bash -c '$inst'"
  check "validator: root-owned dry copy" "$XRC"
  x "git -C $WT archive --format=tar $SHA resolvers/pft-resolvers.sh | RS \"sudo -n bash -c '$inst'\""
  check "sentry: root-owned dry copy" "$XRC"
else
  x "git -C $MAIN merge --ff-only $SHA | tail -2 && git -C $MAIN push -q origin main && git -C $MAIN rev-parse HEAD origin/main"
  check "main == origin/main == SHA" "$([ "$(grep -cx "$SHA" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  stop_if_failed merge
  for a in fleet aptrust dnsaudit resolvers; do
    x "sudo -n pft-fleet sync --addon $a --to $SHA --apply --reason '$TASK: pft-resolvers install at $SHORT' | tail -4"
    check "pft-fleet sync $a" "$XRC"
  done
fi
want="$(git -C "$WT" show "$SHA:resolvers/pft-resolvers.sh" | sha256sum | cut -c1-64)"
x "echo \"$want  $SHORT:resolvers/pft-resolvers.sh\"; sudo -n sha256sum $TOOL; R 'sudo -n sha256sum $TOOL; stat -c \"%U:%G %a %n\" $TOOL'; stat -c '%U:%G %a %n' $TOOL"
check "installed sha256 == $SHORT on both hosts, root-owned 755" "$([ "$(grep -c "^$want  $TOOL" <<<"$XOUT")" = 2 ] && [ "$(grep -c "^root:root 755 $TOOL" <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "sudo -n pft-privesc audit | tail -1; R 'sudo -n pft-privesc audit | tail -1'"
check "pft-privesc PASS on both hosts after install" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
stop_if_failed install

if [ "$MODE" = revert ]; then
  echo; echo "== 3. revert: validator rollback -> verify --expect old; sentry rollback -> verify --expect old"
  id="$(sil validator "[{\"name\":\"alertname\",\"value\":\".+\",\"isRegex\":true,\"isEqual\":true},$NOWD]")"; SILS+=("$id")
  check "silence validator (all alerts but the watchdog) created" "$([ -n "$id" ] && echo 0 || echo 1)"
  step validator "sudo -n pft-maint active && sudo -n $TOOL rollback --yes" 0 "rollback RESULT: PASS" "rollback inside the pft-maint window: PASS"
  step validator "sudo -n $TOOL verify --expect old" 0 "^RESULT: PASS" "verify --expect old after rollback: PASS"
  step sentry "sudo -n pft-maint active && sudo -n $TOOL rollback --yes" 0 "rollback RESULT: PASS" "rollback inside the pft-maint window: PASS"
  step sentry "sudo -n $TOOL verify --expect old" 0 "^RESULT: PASS" "verify --expect old after rollback: PASS"
  A=/etc/pft-dnsaudit.accept; AB=/var/lib/pft-resolvers/pft-dnsaudit.accept.pre-$REVERT_FROM
  # shellcheck disable=SC2034  # used inside x (eval)
  da="cp -p $AB $A && grep -c \"^dnssec:\" $A; pft-dnsaudit audit | tail -1"
  x "sudo -n bash -s <<<\"\$da\"; RS 'sudo -n bash -s' <<<\"\$da\""
  check "pft-dnsaudit PASS on both hosts with the 2 pre-run acceptances restored" "$([ "$(grep -c 'RESULT: PASS.* 2 accepted' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  sleep 75
  x "health"; check "validator full/proposing with peers > 0" "$(health_ok validator)"; check "sentry full/proposing with peers > 0" "$(health_ok sentry)"
  x "ids"; check "both containers: same ID + StartedAt + RestartCount as preflight" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
  x "sudo -n pft-integrity accept --reason '$TASK: resolver migration reverted for a re-recorded run (drop-ins removed, dnsaudit acceptances restored)' | tail -2; R \"sudo -n pft-integrity accept --reason '$TASK: resolver migration reverted for a re-recorded run' | tail -2\""
  check "pft-integrity accept on both hosts" "$XRC"
  stop_if_failed revert
else
echo; echo "== 3. sentry: plan -> apply -> verify -> rollback -> verify --expect old -> re-apply -> verify"
step sentry "sudo -n $TOOL plan" 0 "not the configured set" "plan (read-only): not yet the configured set"
step sentry "sudo -n pft-maint active && sudo -n $TOOL apply --yes" 0 "apply RESULT: PASS" "apply inside the pft-maint window: PASS"
step sentry "sudo -n $TOOL verify" 0 "^RESULT: PASS" "verify --expect new: PASS"
step sentry "sudo -n pft-maint active && sudo -n $TOOL rollback --yes" 0 "rollback RESULT: PASS" "rollback inside the pft-maint window: PASS"
step sentry "sudo -n $TOOL verify --expect old" 0 "^RESULT: PASS" "verify --expect old after rollback: PASS"
step sentry "sudo -n pft-maint active && sudo -n $TOOL apply --yes" 0 "apply RESULT: PASS" "re-apply: PASS"
step sentry "sudo -n $TOOL verify" 0 "^RESULT: PASS" "verify after re-apply: PASS"
if [ "$MODE" = dry ]; then
  step sentry "sudo -n pft-maint active && sudo -n $TOOL rollback --yes" 0 "rollback RESULT: PASS" "(dry) final rollback: PASS"
  step sentry "sudo -n $TOOL verify --expect old" 0 "^RESULT: PASS" "(dry) verify --expect old: PASS"
fi
sleep 75 # one Prometheus statewatch interval after the last DNS change
x "health"; check "sentry full/proposing with peers > 0 after its stage" "$(health_ok sentry)"
x "ids"; check "both containers: same ID + StartedAt + RestartCount as preflight" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
stop_if_failed sentry
fi

if [ "$MODE" = final ]; then
  echo; echo "== 4. validator: plan -> apply -> verify"
  id="$(sil validator "[{\"name\":\"alertname\",\"value\":\".+\",\"isRegex\":true,\"isEqual\":true},$NOWD]")"; SILS+=("$id")
  check "silence validator (all alerts but the watchdog) created" "$([ -n "$id" ] && echo 0 || echo 1)"
  step validator "sudo -n $TOOL plan" 0 "not the configured set" "plan (read-only): not yet the configured set"
  step validator "sudo -n pft-maint active && sudo -n $TOOL apply --yes" 0 "apply RESULT: PASS" "apply inside the pft-maint window: PASS"
  step validator "sudo -n $TOOL verify" 0 "^RESULT: PASS" "verify --expect new: PASS"
  sleep 30
  x "health"; check "validator full/proposing with peers > 0 after its stage" "$(health_ok validator)"
  x "ids"; check "both containers: same ID + StartedAt + RestartCount as preflight" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
  stop_if_failed validator

  echo; echo "== 5. dnsaudit acceptances removed (found -> fixed -> verified); integrity accept; audits"
  A=/etc/pft-dnsaudit.accept; AB=/var/lib/pft-resolvers/pft-dnsaudit.accept.pre-$SHORT
  # shellcheck disable=SC2034  # used inside x (eval)
  da="cp -p $A $AB && grep -vE \"^dnssec:(stub|container) \" $AB > $A.new; chmod --reference=$AB $A.new && mv -f $A.new $A && grep -c \"^dnssec:\" $A; pft-dnsaudit audit | tail -1"
  x "sudo -n bash -s <<<\"\$da\"; RS 'sudo -n bash -s' <<<\"\$da\""   # script on stdin: no nested quoting
  check "pft-dnsaudit PASS on both hosts with 0 dnssec acceptances left" "$([ "$(grep -c 'RESULT: PASS.* 0 accepted' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  x "sudo -n pft-integrity accept --reason '$TASK: pft-resolvers $SHORT installed + DNS resolver drop-ins (Quad9+Cloudflare) + dnsaudit acceptances removed' | tail -2; R \"sudo -n pft-integrity accept --reason '$TASK: pft-resolvers $SHORT installed + DNS resolver drop-ins + sentry container resolv.conf/egress resolvers + dnsaudit acceptances removed' | tail -2\""
  check "pft-integrity accept on both hosts" "$XRC"
fi
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
if [ "$MODE" != dry ]; then check "pft-integrity PASS on both hosts after accept" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
else echo "(dry: any WARN above must be the dry copy only; it is removed on exit)"; fi
x "sudo -n pft-privesc audit | tail -1; R 'sudo -n pft-privesc audit | tail -1'; sudo -n pft-aptrust audit | tail -1; R 'sudo -n pft-aptrust audit | tail -1'"
check "pft-privesc + pft-aptrust PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 4 ] && echo 0 || echo 1)"

echo; echo "== 6. window ends; containers unchanged; alerts; operator topics"
restore
x "sudo -n pft-maint status | head -1; R 'sudo -n pft-maint status | head -1'"
check "window closed on the validator" "$(grep -q 'no maintenance window' <<<"$(sed -n 1p <<<"$XOUT")" && echo 0 || echo 1)"
x "ids"; check "both containers: same ID + StartedAt + RestartCount as preflight" "$([ "$XOUT" = "$PRE_IDS" ] && echo 0 || echo 1)"
x "health"; check "validator full/proposing, peers > 0" "$(health_ok validator)"; check "sentry full/proposing, peers > 0" "$(health_ok sentry)"
expire_sils
sleep 60
n=0
while read -r t; do
  m="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | "\(.time) \(.title // "-")"')"
  [ -n "$m" ] && { printf '%s\n' "$m" | red | sed 's/^/  operator topic message: /'; n=$((n + $(grep -c . <<<"$m"))); }
done < "$OPS"
echo "operator-topic messages since the start: $n"
check "0 operator alert pages during the run" "$([ "$n" = 0 ] && echo 0 || echo 1)"
x "curl -s -m 20 'https://ntfy.sh/$TT/json?poll=1&since=$since' | jq -r 'select(.event == \"message\") | \"\\(.time) \\(.title // \"-\")\"'"
echo "RESULT: $([ "$FAILS" = 0 ] && echo "PASS - 0 failed" || echo "FAIL - $FAILS failed")"
[ "$FAILS" = 0 ]
