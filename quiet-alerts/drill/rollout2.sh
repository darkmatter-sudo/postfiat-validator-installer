#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016  # os-release; jq programs and remote commands are single-quoted on purpose
# quiet-alerts part 2, steps 4: install pft-push and the migrated script pushers on both hosts in ONE pft-maint
# window, then drill page, digest and a sub-15-minute blip on both hosts against throwaway ntfy topics, without
# touching postfiatd. Built from ./rollout.sh (part 1: silence, window, [MAINT] notices to a throwaway, restore,
# drain, read-back of every operator topic).
#   0. preflight (read-only): this copy clean at TO, TO == origin/main and a fast-forward of the live checkout,
#      integrity PASS + full on both hosts, no window/lock, no page-set alert firing, not near the 07:00 UTC digest,
#      operator topics found.
#   1. [MAINT] notices -> throwaway TM (the installed pft-maint still pushes the start notice itself); one
#      Alertmanager silence for every PFT* alert except the watchdog; pft-maint window on both hosts.
#   2. live checkout fast-forwarded to TO; pft-fleet sync fleet (manifest with pft-push), quiet-alerts (pft-push,
#      both hosts) and every add-on whose script now calls pft-push; /var/lib/pft-push on both hosts;
#      /etc/pft-digest.env (peer spool over ssh); pft-unitguard re-applied for the four units that write the spool;
#      each migrated unit run once (not failed); pft-integrity accept on both hosts.
#   3. drill per host, installed /usr/local/bin/pft-push, page env = that host's own throwaway topic TV / TS:
#      page (hold 0) -> 1 message; the same key again -> nothing; digest -> spooled, nothing sent; a key with a
#      900 s hold cleared after a few seconds (blip) -> nothing; the page key resolved to a third throwaway TR.
#      Then the digest preview (pft-digest send --dry-run, both spools) must show both drill digest lines.
#      TV and TS must hold exactly one message each, TR the two RECOVERED messages.
#   4. window end, envs restored, integrity PASS + full on both hosts, fleet skew rc 0, keyescrow drift 0, drain,
#      silence expired, operator topics read back (0 messages).
#   Re-runnable: when an earlier run already installed pft-push (state dirs, /etc/pft-digest.env), the preflight
#   requires the installed helper == TO on both hosts, step 2 re-syncs (no-op for CURRENT files) and re-applies only
#   unitguard drop-ins that differ from their profile (pft-integrity accept right after each apply, so the next
#   unit's check sees no unaccepted drop-in). A pft-integrity.service drop-in that differs stops the run in the
#   preflight: its own check treats a changed own drop-in as FAIL by design, so it is applied outside this runner.
#   With pft-push installed, pft-maint's [MAINT] start goes to the digest spool: the throwaway [MAINT] topic must stay empty.
#   TO=<sha> RUN=01 bash quiet-alerts/drill/rollout2.sh 2>&1 | tee LOG     (from a clean checkout of TO, not the live one)
#   DRY=1 RUN=dry1 ...   installs nothing: pft-fleet/pft-unitguard print plans, the drill runs this copy's pft-push with
#                        a scratch state dir on both hosts, the preview reads the validator's scratch spool only.
set -uo pipefail
export TZ=UTC
HERE_REPO="$(git rev-parse --show-toplevel)"; cd "$HERE_REPO" || exit 3
LIVE="${LIVE:-$HOME/work/postfiat-validator-installer}"
TASK=task_eceaacec4c23730fae8d227eea2948db
RUN="${RUN:?set RUN}"; DRY="${DRY:-0}"; TO="${TO:-$(git rev-parse HEAD)}"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090; RPC=http://127.0.0.1:5005
ME="$(id -un)"; HN="$(hostname)"
rnd() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
TM="pft-drill-qa2-m-$(rnd)"   # [MAINT] start (old pft-maint)
TV="pft-drill-qa2-v-$(rnd)"   # validator page
TS="pft-drill-qa2-s-$(rnd)"   # sentry page
TR="pft-drill-qa2-r-$(rnd)"   # RECOVERED of both drill pages
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@" </dev/null; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"; RME="$(R id -un 2>/dev/null)"; RME="${RME:-$ME}"; [ "$RME" = root ] && RME="$ME"
red() { sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#/home/$RME#~#g; s#\b$ME\b#<user>#g; s#\b$RME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b127\.0\.0\.1\b#LOOPBACK#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#LOOPBACK#127.0.0.1#g; s#$TM#<throwaway-maint-topic>#g; s#$TV#<throwaway-validator-topic>#g; s#$TS#<throwaway-sentry-topic>#g; s#$TR#<throwaway-resolve-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
info() { echo "INFO (dry, not graded) $1"; }
gate() { [ "$FAILS" = 0 ] || { echo "a step failed - stopping before the next change (restore runs)"; exit 1; }; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-quietalerts2
DE=/etc/pft-digest.env
DDIR="/var/lib/pft-qa2-drill-$RUN"   # root 0700 on both hosts: drill ntfy envs (+ scratch pft-push state when DRY)
UGS=".cache/qa2-unitguard-$RUN"      # sentry: copy of unitguard/ (relative to the ssh user's home)
HAD=0; MADE=0; MSTART=0; SIL=""; DDIR_V=0; DDIR_S=0; UGS_MADE=0
since="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
SIL_MIN="${SIL_MIN:-90}"; TTL_MIN="${TTL_MIN:-60}"; DRAIN_MAX_S="${DRAIN_MAX_S:-900}"
ADDONS="fleet aptrust quiet-alerts integrity maint monitor alertpath watchdog authwatch valwatch upstreamwatch digest"
# aptrust ships a copy of fleet/manifest.tsv (the pft-push line), so it is re-synced with the manifest
# units whose unitguard profile gained /var/lib/pft-push, per host
UG_V="postfiat-monitor.service pft-integrity.service pft-maint-tick.service"
UG_S="pft-integrity.service pft-maint-tick.service pft-watchdog.service"
# migrated units run once after the install (rc + not failed)
RUN_V="postfiat-monitor.service pft-integrity.service"
RUN_S="pft-watchdog.service pft-alertpath-check.service pft-integrity.service"

UGD=/etc/systemd/system; PRE=0
ug_want() { sudo -n bash unitguard/pft-unitguard.sh plan "$1" | sed -n '/^--- drop-in content$/,$p' | tail -n +2 | sha256sum | cut -c1-64; }
ug_have() { # HOST UNIT -> sha256 of the live drop-in ("none" when absent)
  local o
  if [ "$1" = validator ]; then o="$(sudo -n cat "$UGD/$2.d/50-unitguard.conf" 2>/dev/null | sha256sum | cut -c1-64)"; sudo -n test -f "$UGD/$2.d/50-unitguard.conf" || o=none
  else o="$(R "sudo -n cat $UGD/$2.d/50-unitguard.conf 2>/dev/null" | sha256sum | cut -c1-64)"; R "sudo -n test -f $UGD/$2.d/50-unitguard.conf" || o=none; fi
  echo "$o"; }
ug_state() { # HOST UNIT -> "HOST UNIT same|differs"
  [ "$(ug_have "$1" "$2")" = "$(ug_want "$2")" ] && echo "$1 $2 same" || echo "$1 $2 differs"; }
state_v() { curl -s -m 10 -d '{"method":"server_info"}' "$RPC" | jq -r '.result.info.server_state // "?"'; }
state_s() { # sentry state from Prometheus (pft-statewatch), never by exec into the node container
  curl -s -m 10 "$PROM/api/v1/query" --data-urlencode 'query=pft_statewatch_server_state{container="postfiatd-sentry"} == 1' \
    | jq -r '.data.result[0].metric.state // "?"'; }
others() { # page="yes" Prometheus alerts (pending included) not covered by an active silence other than this run's
  local d out
  d="$(mktemp -d -p "$HOME/.cache")"
  if curl -s -m 15 "$PROM/api/v1/alerts" >"$d/p" && curl -s -m 15 "$AM/api/v2/silences" >"$d/s" \
    && [ -s "$d/p" ] && [ -s "$d/s" ] && jq -e '.data.alerts | type == "array"' "$d/p" >/dev/null 2>&1 && jq -e 'type == "array"' "$d/s" >/dev/null 2>&1; then
    out="$(jq -rn --slurpfile p "$d/p" --slurpfile s "$d/s" --arg sil "$SIL" --arg own "$TASK quiet-alerts part 2 rollout " '
      [$s[0][] | select(.status.state == "active" and .id != $sil and ((.comment // "") | startswith($own) | not)) | .matchers] as $ms
      | $p[0].data.alerts[] | select(.labels.alertname != "PFTAlertPipelineWatchdog") | select((.labels.page // "") == "yes")
      | .labels as $l
      | select(any($ms[]; all(.[]; . as $m | ($l[$m.name] // "") as $v
          | (if $m.isRegex then ($v | test("^(?:" + $m.value + ")$")) else $v == $m.value end) == ($m.isEqual != false))) | not)
      | "\(.labels.alertname) \(.labels.host // .labels.node // .labels.instance // "-") \(.state)"')" || out=query-error
  else out=query-error; fi
  rm -rf "$d"; [ -z "$out" ] || printf '%s\n' "$out"
}
titles() { curl -s -m 15 "https://ntfy.sh/$1/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .title // ""'; }
envfile() { printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' "$1"; }
mkenv() { # HOST NAME TOPIC: root 0600 env file in DDIR on that host
  if [ "$1" = validator ]; then
    sudo -n install -d -m 700 "$DDIR" && envfile "$3" | sudo -n tee "$DDIR/$2.env" >/dev/null && sudo -n chmod 600 "$DDIR/$2.env" \
      && sudo -n stat -c '%a %U %n' "$DDIR/$2.env"
  else
    envfile "$3" | ssh -o LogLevel=ERROR -o BatchMode=yes relay "sudo -n install -d -m 700 $DDIR && sudo -n tee $DDIR/$2.env >/dev/null && sudo -n chmod 600 $DDIR/$2.env && sudo -n stat -c '%a %U %n' $DDIR/$2.env"
  fi
}
push_on() { # HOST pft-push ARGS...: the installed helper as root (DRY: this copy's helper, scratch state in DDIR)
  local h="$1"; shift
  if [ "$DRY" = 1 ]; then
    if [ "$h" = validator ]; then sudo -n env PFT_PUSH_HOST=validator PFT_PUSH_STATE="$DDIR/state" bash "$HERE_REPO/quiet-alerts/pft-push.sh" "$@"
    else R "sudo -n env PFT_PUSH_HOST=sentry PFT_PUSH_STATE=$DDIR/state bash $DDIR/pft-push.sh $(printf '%q ' "$@")"; fi
  else
    if [ "$h" = validator ]; then sudo -n env PFT_PUSH_HOST=validator /usr/local/bin/pft-push "$@"
    else R "sudo -n env PFT_PUSH_HOST=sentry /usr/local/bin/pft-push $(printf '%q ' "$@")"; fi
  fi
}
preview() { # the next daily digest, printed only (both spools in real mode)
  if [ "$DRY" = 1 ]; then
    sudo -n env PFT_PUSH_BIN="$DDIR/pft-push-dry" python3 -I "$HERE_REPO/digest/pft_digest.py" send --dry-run
  else
    sudo -n systemd-run --quiet --collect --wait --pipe -p EnvironmentFile="$DE" /usr/local/bin/pft-digest send --dry-run
  fi
}
restore() {
  echo; echo "== restore (trap)"
  if [ "$MSTART" = 1 ] && sudo -n pft-maint active >/dev/null 2>&1; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; fi
  MSTART=0
  if [ "$MADE" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE"; sudo -n mv -f "$BK" "$NE"; else echo "\$ sudo -n rm -f \$NE"; sudo -n rm -f "$NE"; fi
    MADE=0
    echo "\$ sudo -n systemctl start pft-keyescrow.service"; sudo -n systemctl start pft-keyescrow.service; echo "  (exit $?)"
  fi
  [ "$DDIR_V" = 1 ] && { echo "\$ sudo -n rm -rf \$DDIR"; sudo -n rm -rf "$DDIR"; DDIR_V=0; }
  [ "$DDIR_S" = 1 ] && { echo "\$ R sudo -n rm -rf \$DDIR"; R "sudo -n rm -rf $DDIR"; DDIR_S=0; }
  [ "$UGS_MADE" = 1 ] && { echo "\$ R rm -rf ~/$UGS" | red; R "rm -rf ~/$UGS"; UGS_MADE=0; }
  [ -z "$SIL" ] || echo "silence ${SIL:0:8} left active until its end (expired only after a clean drain)"
  rm -f "$OPS"
}
trap restore EXIT

echo "quiet-alerts part 2 rollout $RUN - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - runner copy HEAD $(git rev-parse HEAD) (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - TO $TO - dry=$DRY"
[ -z "$(git status --short)" ] || { echo "dirty runner copy - stopping"; exit 3; }
[ "$(git rev-parse HEAD)" = "$TO" ] || { echo "runner copy is not at TO - stopping"; exit 3; }
echo "sha256 at TO: $(sha256sum quiet-alerts/pft-push.sh quiet-alerts/drill/rollout2.sh | awk '{printf "%s %s  ", $2, substr($1, 1, 16)}')"

echo; echo "== 0. preflight (read-only)"
x "git -C $LIVE fetch -q origin && git -C $LIVE rev-parse origin/main HEAD && git -C $LIVE status --short | wc -l"
LHEAD="$(sed -n 2p <<<"$XOUT")"
if [ "$DRY" = 1 ]; then info "TO pushed to origin/main: $([ "$(head -1 <<<"$XOUT")" = "$TO" ] && echo yes || echo no)"
else check "TO is origin/main" "$(ok "$([ "$(head -1 <<<"$XOUT")" = "$TO" ] && echo 0)")"; fi
check "live checkout clean" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = 0 ] && echo 0)")"
x "git -C $LIVE merge-base --is-ancestor $LHEAD $TO && echo fast-forward"
check "TO is a fast-forward of the live checkout ($(git rev-parse --short "$LHEAD" 2>/dev/null))" "$XRC"
x "shellcheck quiet-alerts/drill/rollout2.sh quiet-alerts/pft-push.sh unitguard/pft-unitguard.sh && echo shellcheck clean"
check "shellcheck clean" "$XRC"
m=$((10#$(date -u +%H) * 60 + 10#$(date -u +%M)))
x "echo minute of day $m; systemctl show pft-digest.timer -p NextElapseUSecRealtime --value"
check "start not between 06:25 and 07:10 UTC (the 07:00 real digest would land in the operator read-back)" "$(ok "$([ "$m" -lt 385 ] || [ "$m" -gt 430 ] && echo 0)")"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
x "state_v; state_s"
check "both nodes full or proposing" "$(ok "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd '; R \"docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd-sentry '\""
PRE_PS="$(sed -E 's/Up [^ ]+ [a-z]+$//' <<<"$XOUT")"
x "sudo -n pft-maint status | head -1; sudo -n pft-maint lock list; R 'sudo -n pft-maint status | head -1'"
check "no maintenance window on either host, no lock" "$(ok "$([ "$(grep -c '^no maintenance window' <<<"$XOUT")" = 2 ] && grep -q '^no data-collection locks' <<<"$XOUT" && echo 0)")"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | select(.state == \"firing\") | .labels.alertname' | sort -u | grep -Fxf <(grep -v '^#' quiet-alerts/page-set.txt) | sed 's/^/page-set alert firing: /'"
check "no page-set alert firing" "$(ok "$([ -z "$XOUT" ] && echo 0)")"
x "curl -s -m 10 $AM/api/v2/silences | jq -r '.[] | select(.status.state == \"active\") | \"\(.id[0:8]) until \(.endsAt) \(.comment)\"'"
x "curl -s -m 10 $PROM/api/v1/alerts | jq -r '.data.alerts[] | \"\(.state) \(.labels.alertname) \(.labels.host // .labels.instance // \"-\") page=\(.labels.page // \"-\")\"' | sort"
x "command -v pft-push; R 'command -v pft-push'; sudo -n test -d /var/lib/pft-push && echo validator state dir present; R 'sudo -n test -d /var/lib/pft-push && echo sentry state dir present'; sudo -n test -e $DE && echo $DE present; true"
if [ -z "$XOUT" ]; then echo "fresh install: pft-push not installed yet, no state dir, no $DE"
else
  PRE=1; INST="$XOUT"
  x "sha256sum quiet-alerts/pft-push.sh | cut -c1-64; sudo -n sha256sum /usr/local/bin/pft-push | cut -c1-64; R 'sha256sum /usr/local/bin/pft-push' | cut -c1-64"
  check "re-run: pft-push, both state dirs and $DE present, installed pft-push == TO on both hosts" "$(ok "$([ "$(grep -c . <<<"$INST")" = 5 ] && [ "$(grep -cE '^[0-9a-f]{64}$' <<<"$XOUT")" = 3 ] && [ "$(sort -u <<<"$XOUT" | grep -c .)" = 1 ] && echo 0)")"
fi
x "for u in $UG_V; do ug_state validator \$u; done; for u in $UG_S; do ug_state sentry \$u; done"
UGST="$XOUT"
check "pft-integrity.service drop-in == profile on both hosts (a changed one cannot pass its own check in this runner)" "$(ok "$(! grep -q 'pft-integrity.service differs' <<<"$UGST" && echo 0)")"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env /etc/postfiat-monitor.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null; sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$(ok "$([ -s "$OPS" ] && echo 0)")"
gate

echo; echo "== 1. throwaway [MAINT] target, silence, maintenance window on both hosts"
sudo -n test -e "$NE" && HAD=1; echo "real \$NE present before: $HAD"
x "{ [ $HAD = 0 ] || sudo -n cp -p $NE $BK; } && envfile '$TM' | sudo -n tee $NE >/dev/null && sudo -n chmod 600 $NE && sudo -n stat -c '%a %U' $NE"
[ "$XRC" = 0 ] && MADE=1; check "pft-maint target is the throwaway [MAINT] topic" "$(ok "$([ "$MADE" = 1 ] && echo 0)")"
gate
ends="$(date -u -d "+${SIL_MIN} min" +%FT%TZ)"
SBODY="$(jq -nc --arg e "$ends" --arg s "$(date -u +%FT%TZ)" --arg c "$TASK quiet-alerts part 2 rollout $RUN" '{startsAt:$s, endsAt:$e, createdBy:"pft-agent", comment:$c, matchers:[
  {name:"alertname",value:"PFT.+",isRegex:true,isEqual:true},
  {name:"alertname",value:"PFTAlertPipelineWatchdog",isRegex:false,isEqual:false}]}')"
SIL="$(curl -s -m 10 -H 'Content-Type: application/json' -X POST "$AM/api/v2/silences" -d "$SBODY" | jq -r '.silenceID // empty')"
echo "silence (every PFT* alert but the watchdog) until $ends id ${SIL:0:8}"
check "Alertmanager silence created" "$(ok "$([ -n "$SIL" ] && echo 0)")"
gate
x "sudo -n pft-maint start --ttl ${TTL_MIN}m --reason '$TASK quiet-alerts part 2 rollout $RUN'"
[ "$XRC" = 0 ] && MSTART=1; check "maintenance window started" "$(ok "$([ "$MSTART" = 1 ] && echo 0)")"
gate
x "for i in \$(seq 1 30); do R 'sudo -n pft-maint active' >/dev/null && { echo active after \$((i * 10))s; break; }; sleep 10; done"
check "window valid on the sentry" "$(ok "$(grep -q '^active after' <<<"$XOUT" && echo 0)")"
gate

echo; echo "== 2. live checkout -> TO, pft-push + migrated scripts, state dir, digest peer spool, unitguard, accept"
x "tar -C unitguard -cf - pft-unitguard.sh profiles | ssh -o LogLevel=ERROR -o BatchMode=yes relay 'mkdir -p ~/$UGS && tar -C ~/$UGS -xf - && cd ~/$UGS && sha256sum pft-unitguard.sh profiles/*.conf | sha256sum'; (cd unitguard && sha256sum pft-unitguard.sh profiles/*.conf | sha256sum)"
UGS_MADE=1; check "unitguard copy on the sentry == this copy" "$(ok "$([ "$(grep -c . <<<"$XOUT")" = 2 ] && [ "$(sort -u <<<"$XOUT" | grep -c .)" = 1 ] && echo 0)")"
gate
if [ "$DRY" = 1 ]; then
  info "skipped: fast-forward, pft-fleet sync --apply, state dir, $DE, unitguard apply (plans only)"
  for a in $ADDONS; do x "sudo -n pft-fleet sync --addon $a --to $LHEAD | tail -3"; done
  for u in $UG_V; do x "sudo -n bash unitguard/pft-unitguard.sh plan $u | grep -E 'ReadWritePaths|class'"; done
  for u in $UG_S; do x "R 'cd ~/$UGS && sudo -n bash pft-unitguard.sh plan $u' | grep -E 'ReadWritePaths|class'"; done
else
  x "git -C $LIVE merge --ff-only $TO && git -C $LIVE rev-parse HEAD"
  check "live checkout at TO" "$(ok "$([ "$(tail -1 <<<"$XOUT")" = "$TO" ] && echo 0)")"; gate
  for a in $ADDONS; do
    x "sudo -n pft-fleet sync --addon $a --to $TO --apply --reason '$TASK quiet-alerts part 2 rollout $RUN' | tail -8"
    check "pft-fleet sync $a" "$XRC"; gate
  done
  x "sudo -n install -d -m 750 -o root -g root /var/lib/pft-push && sudo -n stat -c '%a %U %n' /var/lib/pft-push; R 'sudo -n install -d -m 750 -o root -g root /var/lib/pft-push && sudo -n stat -c \"%a %U %n\" /var/lib/pft-push'"
  check "/var/lib/pft-push 750 root on both hosts" "$(ok "$([ "$(grep -c '^750 root /var/lib/pft-push$' <<<"$XOUT")" = 2 ] && echo 0)")"; gate
  x "sudo -n sed -n 's/^PULL_SSH=//p' /etc/pft-statewatch.env | { read -r s; printf 'SPOOL_PULL_SSH=%s\nSPOOL_PEER_LABEL=sentry\n' \"\$s\"; } | sudo -n tee $DE >/dev/null && sudo -n chmod 600 $DE && sudo -n stat -c '%a %U %n' $DE && sudo -n cat $DE"
  check "$DE written (the statewatch pull's ssh command, root 0600)" "$(ok "$(grep -q "^600 root $DE$" <<<"$XOUT" && grep -q '^SPOOL_PULL_SSH=.*ssh ' <<<"$XOUT" && echo 0)")"; gate
  ugacc() { if [ "$1" = validator ]; then sudo -n pft-integrity accept --reason "$TASK: unitguard drop-in $2 (rollout $RUN)" | tail -1
    else R "sudo -n pft-integrity accept --reason '$TASK: unitguard drop-in $2 (rollout $RUN)' | tail -1"; fi; }
  for u in $UG_V; do
    if grep -qx "validator $u same" <<<"$UGST"; then echo "unitguard $u (validator): drop-in == profile, not re-applied"; continue; fi
    x "set -o pipefail; sudo -n bash unitguard/pft-unitguard.sh apply $u 2>&1 | tail -4 && ugacc validator $u"; check "unitguard apply $u + integrity accept (validator)" "$XRC"; gate
  done
  for u in $UG_S; do
    if grep -qx "sentry $u same" <<<"$UGST"; then echo "unitguard $u (sentry): drop-in == profile, not re-applied"; continue; fi
    x "R 'set -o pipefail; cd ~/$UGS && sudo -n bash pft-unitguard.sh apply $u 2>&1 | tail -4' && ugacc sentry $u"; check "unitguard apply $u + integrity accept (sentry)" "$XRC"; gate
  done
  x "for u in $UG_V; do ug_state validator \$u; done; for u in $UG_S; do ug_state sentry \$u; done"
  check "all 6 unitguard drop-ins == their profile" "$(ok "$([ "$(grep -c ' same$' <<<"$XOUT")" = 6 ] && echo 0)")"; gate
  x "for u in $UG_V; do echo \"\$u \$(systemctl show \$u -p ReadWritePaths --value)\"; done; R 'for u in $UG_S; do echo \"\$u \$(systemctl show \$u -p ReadWritePaths --value)\"; done'"
  check "the 6 unit sandboxes may write /var/lib/pft-push" "$(ok "$([ "$(grep -c '/var/lib/pft-push' <<<"$XOUT")" = 6 ] && echo 0)")"; gate
  x "for u in $RUN_V; do sudo -n systemctl start \$u; echo \"\$u start rc=\$? \$(systemctl is-failed \$u)\"; done; R 'for u in $RUN_S; do sudo -n systemctl start \$u; echo \"\$u start rc=\$? \$(systemctl is-failed \$u)\"; done'"
  check "migrated units ran once, none failed" "$(ok "$([ "$(grep -cE ' start rc=0 (inactive|active)$' <<<"$XOUT")" = 5 ] && echo 0)")"
  x "sudo -n pft-integrity verify | grep -E '\[(WARN|FAIL)\]' | head -20; R 'sudo -n pft-integrity verify | grep -E \"\[(WARN|FAIL)\]\" | head -20'"
  x "sudo -n pft-integrity accept --reason '$TASK: quiet-alerts part 2 rollout $RUN (pft-push, migrated pushers, unitguard drop-ins, $DE)' | tail -1; R \"sudo -n pft-integrity accept --reason '$TASK: quiet-alerts part 2 rollout $RUN (pft-push, migrated pushers, unitguard drop-ins)' | tail -1\"; sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
  check "integrity accepted + PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"; gate
  x "sudo -n pft-push version; R 'sudo -n pft-push version'; sha256sum quiet-alerts/pft-push.sh /usr/local/bin/pft-push | awk '{print \$1}'; R 'sha256sum /usr/local/bin/pft-push' | awk '{print \$1}'"
  check "installed pft-push == TO on both hosts" "$(ok "$([ "$(grep -E '^[0-9a-f]{64}$' <<<"$XOUT" | sort -u | grep -c .)" = 1 ] && [ "$(grep -cE '^[0-9a-f]{64}$' <<<"$XOUT")" = 3 ] && echo 0)")"
fi

echo; echo "== 3. drill on both hosts (throwaway topics only)"
DDIR_V=1; DDIR_S=1   # set here, not inside x (a subshell): the restore removes DDIR on both hosts
for h in validator sentry; do
  t="$TV"; [ "$h" = sentry ] && t="$TS"
  x "mkenv $h page $t && mkenv $h resolve $TR"
  check "$h: drill env files (root 0600)" "$(ok "$([ "$(grep -c '^600 root ' <<<"$XOUT")" = 2 ] && echo 0)")"
done
if [ "$DRY" = 1 ]; then
  x "cat quiet-alerts/pft-push.sh | ssh -o LogLevel=ERROR -o BatchMode=yes relay 'sudo -n tee $DDIR/pft-push.sh >/dev/null && sudo -n install -d -m 750 $DDIR/state && echo copied'"
  x "printf '#!/bin/sh\nexec env PFT_PUSH_STATE=%s/state PFT_PUSH_HOST=validator bash %s \"\$@\"\n' $DDIR $HERE_REPO/quiet-alerts/pft-push.sh | sudo -n tee $DDIR/pft-push-dry >/dev/null && sudo -n chmod 755 $DDIR/pft-push-dry && sudo -n install -d -m 750 $DDIR/state && echo wrapper"
fi
gate
K="qa2-drill-$RUN"
for h in validator sentry; do
  echo; echo "-- $h"
  x "push_on $h page --key $K-page --hold 0 --priority high --env $DDIR/page.env '[DRILL] quiet-alerts page ($h)' 'pft-push drill $RUN: page event, sent once'"
  check "$h: page sent at once" "$(ok "$([ "$XRC" = 0 ] && grep -q "page $K-page: PAGE sent" <<<"$XOUT" && echo 0)")"
  x "push_on $h page --key $K-page --hold 0 --priority high --env $DDIR/page.env '[DRILL] quiet-alerts page ($h)' 'pft-push drill $RUN: the same incident again'"
  check "$h: same incident again -> nothing sent" "$(ok "$([ "$XRC" = 0 ] && grep -q "page $K-page: already paged" <<<"$XOUT" && echo 0)")"
  x "push_on $h digest --source qa-drill '[DRILL] quiet-alerts digest event ($h)' 'pft-push drill $RUN: digest event, spooled only'"
  check "$h: digest event spooled, nothing sent" "$(ok "$([ "$XRC" = 0 ] && grep -q 'digest qa-drill: spooled' <<<"$XOUT" && echo 0)")"
  x "push_on $h page --key $K-blip --hold 900 --env $DDIR/page.env '[DRILL] quiet-alerts blip ($h)' 'pft-push drill $RUN: must never be sent'; sleep 5; push_on $h page --key $K-blip --hold 900 --env $DDIR/page.env '[DRILL] quiet-alerts blip ($h)' 'pft-push drill $RUN: must never be sent'; sleep 5; push_on $h page --resolve $K-blip --env $DDIR/resolve.env '[DRILL] quiet-alerts blip RECOVERED ($h)' 'must never be sent'"
  check "$h: blip held twice, cleared inside the 900 s hold -> nothing sent" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -c "page $K-blip: held" <<<"$XOUT")" = 2 ] && grep -q "resolve $K-blip: cleared after .* without a page (blip), nothing sent" <<<"$XOUT" && echo 0)")"
  x "push_on $h page --resolve $K-page --env $DDIR/resolve.env '[DRILL] quiet-alerts RECOVERED ($h)' 'pft-push drill $RUN: resolve of the paged incident'"
  check "$h: paged incident resolved -> RECOVERED to the resolve topic" "$(ok "$([ "$XRC" = 0 ] && grep -q "resolve $K-page: RESOLVED sent" <<<"$XOUT" && echo 0)")"
  x "push_on $h status; push_on $h spool show | grep -c 'qa-drill'"
  check "$h: no drill key left active, 1 drill line in the spool" "$(ok "$(! grep -q "$K" <<<"$XOUT" && [ "$(tail -1 <<<"$XOUT")" = 1 ] && echo 0)")"
done
echo; echo "-- the next daily digest (preview, nothing sent)"
x "preview"
PRV="$XOUT"
if [ "$DRY" = 1 ]; then
  check "preview shows the validator drill digest line" "$(ok "$(grep -q 'DRILL\] quiet-alerts digest event (validator)' <<<"$PRV" && echo 0)")"
  info "sentry spool not in a DRY preview (no pft-push on the sentry yet)"
else
  check "preview shows both hosts' drill digest lines" "$(ok "$(grep -q 'DRILL\] quiet-alerts digest event (validator)' <<<"$PRV" && grep -q 'DRILL\] quiet-alerts digest event (sentry)' <<<"$PRV" && echo 0)")"
  check "preview has no UNAVAILABLE section (both spools and every part read)" "$(ok "$(! grep -q 'UNAVAILABLE' <<<"$PRV" && echo 0)")"
fi
sleep 45
x "echo validator-topic; titles $TV; echo sentry-topic; titles $TS; echo resolve-topic; titles $TR | sort"
check "validator drill topic: exactly 1 message, the page" "$(ok "$([ "$(titles "$TV" | tr '\n' '|')" = '[DRILL] quiet-alerts page (validator)|' ] && echo 0)")"
check "sentry drill topic: exactly 1 message, the page" "$(ok "$([ "$(titles "$TS" | tr '\n' '|')" = '[DRILL] quiet-alerts page (sentry)|' ] && echo 0)")"
check "resolve topic: exactly the 2 RECOVERED (no blip, no digest)" "$(ok "$([ "$(titles "$TR" | sort | tr '\n' '|')" = '[DRILL] quiet-alerts RECOVERED (sentry)|[DRILL] quiet-alerts RECOVERED (validator)|' ] && echo 0)")"
TTALL="$(for t in "$TV" "$TS" "$TR"; do titles "$t"; done | sort)"

echo; echo "== 4. end window, restore, checks, drain, read back"
x "sudo -n pft-maint end"; MSTART=0; check "window ended" "$XRC"
x "for i in \$(seq 1 30); do R 'sudo -n pft-maint active' >/dev/null || { echo sentry window closed after \$((i * 10))s; break; }; sleep 10; done"
check "sentry window closed too" "$(ok "$(grep -q '^sentry window closed' <<<"$XOUT" && echo 0)")"
if [ "$HAD" = 1 ]; then x "sudo -n mv -f $BK $NE"; else x "sudo -n rm -f $NE"; fi; MADE=0
x "sudo -n rm -rf $DDIR; R 'sudo -n rm -rf $DDIR; rm -rf ~/$UGS'; sudo -n test -e $DDIR || R 'test -e $DDIR || test -e ~/$UGS' || echo drill dirs removed"
DDIR_V=0; DDIR_S=0; UGS_MADE=0; check "drill env dirs removed on both hosts" "$(ok "$(grep -q '^drill dirs removed$' <<<"$XOUT" && echo 0)")"
[ "$DRY" = 1 ] || { x "push_on validator spool show | grep -c 'maint'"; check "window end went to the validator spool (digest), not to a push" "$(ok "$([ "$(tail -1 <<<"$XOUT")" -ge 1 ] 2>/dev/null && echo 0)")"; }
x "sudo -n systemctl start pft-keyescrow.service; sudo -n pft-keyescrow inventory | tail -1"
check "keyescrow drift 0 after the env restore" "$(ok "$(grep -q 'escrow drift 0, new 0,' <<<"$XOUT" && echo 0)")"
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$(ok "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0)")"
x "state_v; state_s"
check "server_state full on both hosts" "$(ok "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0)")"
x "sudo -n docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd '; R \"docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | grep -E '^postfiatd-sentry '\""
check "postfiatd containers untouched (same name/image, still up)" "$(ok "$([ "$(sed -E 's/Up [^ ]+ [a-z]+$//' <<<"$XOUT")" = "$PRE_PS" ] && echo 0)")"
x "sudo -n pft-fleet skew > \"\$HOME/.cache/qa2-skew-$RUN\"; rc=\$?; grep -E 'quiet-alerts|DIVERGED|^SUMMARY' \"\$HOME/.cache/qa2-skew-$RUN\"; rm -f \"\$HOME/.cache/qa2-skew-$RUN\"; echo skew_rc=\$rc"
[ "$DRY" = 1 ] || check "fleet skew rc 0 (every add-on CURRENT on both hosts)" "$(ok "$(grep -q 'skew_rc=0' <<<"$XOUT" && echo 0)")"
x "systemctl list-units --all --no-legend 'run-u*' | grep -c . || true"
t=0; while :; do o="$(others)"; [ -z "$o" ] && break; [ "$t" -ge "$DRAIN_MAX_S" ] && break; sleep 30; t=$((t + 30)); done
echo "drain after ${t}s:"; printf '%s\n' "${o:-  (nothing that could page)}" | red | sed 's/^/  /'
if [ -z "$o" ]; then
  x "curl -s -m 10 -o /dev/null -w '%{http_code}' -X DELETE $AM/api/v2/silence/$SIL"
  check "silence expired after a clean drain" "$(ok "$([ "$XOUT" = 200 ] && echo 0)")"; SIL=""
else check "drained within ${DRAIN_MAX_S}s" 1; fi
sleep 90
x "titles $TM"
if [ "$PRE" = 1 ]; then check "throwaway [MAINT] topic empty (installed pft-maint already sends start/end to the digest spool)" "$(ok "$([ -z "$XOUT" ] && echo 0)")"
else check "[MAINT] start reached the throwaway [MAINT] topic (installed pft-maint before the sync)" "$(ok "$([ "$(grep -c '^\[MAINT\]' <<<"$XOUT")" -ge 1 ] && echo 0)")"; fi
x "for t in $TV $TS $TR; do titles \$t; done | sort"
check "drill topics unchanged after the restore" "$(ok "$([ "$XOUT" = "$TTALL" ] && echo 0)")"
i=0; OPN=0
while read -r t; do
  i=$((i + 1)); mm="$(curl -s -m 20 "https://ntfy.sh/$t/json?poll=1&since=$since" | jq -r 'select(.event == "message") | .title // ""')"
  n=0; [ -n "$mm" ] && n="$(grep -c . <<<"$mm")"
  echo "  operator #$i topic: $n message(s)"; [ "$n" = 0 ] || { OPN=$((OPN + 1)); printf '%s\n' "$mm" | red | sed 's/^/    /'; }
done < "$OPS"
check "operator topics got no message during the run" "$(ok "$([ "$OPN" = 0 ] && echo 0)")" "$i topic(s)"
echo; echo "quiet-alerts part 2 rollout $RUN done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
