#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1091  # remote commands are single-quoted on purpose (expand on the sentry)
# Recorded two-host vanished-container race drill for pft-rollbackgc (task_a8c87cd5687f32bd59ad8479d2ee1b1c).
#   0. preflight (read-only): clean pushed HEAD, integrity PASS, nodes full, installed rollbackgc = the base commit's
#      bytes (OLD) on both hosts, churn image present, Prometheus/Alertmanager answer, operator topics found.
#   1. OLD: race-collect.sh on the validator and the sentry with the installed (pre-fix) code: N collects against
#      CHURN loops of `docker run --rm --network none IMAGE true`. Expect >= 1 failed collect per host.
#   2. install the fix: pft-maint window ([MAINT] to a throwaway topic), pft-fleet sync --addon rollbackgc --to HEAD
#      (both hosts, sentry first; pft-fleet accepts the pft-integrity change), installed bytes = HEAD, window ended.
#   3. NEW: the same race with the installed fix. Expect 0 failed collects, every textfile fresh with up 1, and the
#      race actually exercised (>= 1 collect with pft_rollbackgc_vanished_containers > 0) on both hosts.
#   4. the next timer collect on both hosts (and the validator's pull of the sentry file) succeeds with the fix:
#      unit Result=success, live textfile up 1 + vanished_containers, Prometheus series for both hosts.
#   5. no operator alert: no rollbackgc/textfile alert pending or firing, every operator topic 0 messages since the
#      start; a [DRILL] result message is sent to the throwaway topic and read back.
# Race phases write only to private scratch textfile dirs and are started in a gap between the rollbackgc/dockerdisk
# timer slots, so the live textfiles never see the race. DRY=1: steps 0, 1, 3 (NEW = the repo helper via
# PFT_RBGC_HELPER, nothing installed), 5; changes nothing on either host.
#   bash rollbackgc/drill/race-run.sh 2>&1 | tee LOG      (from the repo root, as the agent user)
set -uo pipefail
REPO="$(git rev-parse --show-toplevel)"; cd "$REPO" || exit 3
export TZ=UTC
SHA="$(git rev-parse HEAD)"; SHORT="$(git rev-parse --short HEAD)"
BASE=3c4d24f0d7df080b94084fe848016d7c6dded87e
TASK=task_a8c87cd5
N="${N:-40}"; CHURN="${CHURN:-4}"; IMAGE="${IMAGE:-python:3.12-slim}"; DRY="${DRY:-0}"
AM=http://127.0.0.1:9093; PROM=http://127.0.0.1:9090
ME="$(id -un)"; HN="$(hostname)"
TT="pft-drill-rbgc-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
TF=/var/lib/pft-exporter/textfile
R() { ssh -o LogLevel=ERROR -o BatchMode=yes relay "$@"; }
RHN="$(R hostname 2>/dev/null)"; RHN="${RHN:-$HN}"
red() { sed -E "s#$HOME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g; s#$RHN#<host>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g; s#$TT#<throwaway-topic>#g; s#/opt/pft-agent/[^[:space:]]*#<operator-agent-path>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(eval "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
sumv() { sed -n "s/.*RACE_SUMMARY.* $1=\([0-9]*\).*/\1/p" <<<"$XOUT" | tail -1; }
NE=/etc/pft-maint/ntfy.env; BK=/etc/pft-maint/ntfy.env.pre-rbgc-race
SWAPPED=0; MAINT=0; HAD=0
START="$(date -u +%s)"
OPS="$(mktemp -p "$HOME/.cache")"; chmod 600 "$OPS"
RDIR="pft-rbgc-race-$SHORT"
restore() {
  if [ "$MAINT" = 1 ]; then echo "\$ sudo -n pft-maint end"; sudo -n pft-maint end 2>&1 | red | sed 's/^/  /'; MAINT=0; fi
  if [ "$SWAPPED" = 1 ]; then
    if [ "$HAD" = 1 ]; then echo "\$ sudo -n mv -f \$BK \$NE   (restore the real target)"; sudo -n mv -f "$BK" "$NE"
    else echo "\$ sudo -n rm -f \$NE   (no ntfy.env before: pft-maint falls back to the real target again)"; sudo -n rm -f "$NE"; fi
    SWAPPED=0
  fi
  R "rm -rf ~/$RDIR" || true
}
trap 'restore; rm -f "$OPS"' EXIT
srv_state() {
  sudo -n docker exec postfiatd curl -s -m 10 -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq -r .result.info.server_state
  R "sudo -n docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005 | jq -r .result.info.server_state"
}
inst_sha() { # installed wrapper + helper sha256 on both hosts (validator first)
  sudo -n sha256sum /usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py | cut -c1-64
  R 'sha256sum /usr/local/bin/pft-rollbackgc /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py | cut -c1-64'
}
repo_sha() { # $1 = commit: wrapper + helper sha256 at that commit
  for f in rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py; do git show "$1:$f" | sha256sum | cut -c1-64; done
}
gap_wait() { # $1 = seconds needed: start only inside the gap after the :07:30 collect / :08:30 pull and before the
  # next :x2:40 dockerdisk collect (epoch mod 900: busy 160, 450, 510; free 530 .. 1050)
  local now off
  now="$(date -u +%s)"; off=$((now % 900)); [ "$off" -ge 160 ] || off=$((off + 900))
  if [ "$off" -lt 530 ] || [ $((off + $1)) -gt 1050 ]; then
    local w=$(( (530 - off + 900) % 900 )); [ "$w" -gt 0 ] || w=900
    echo "waiting ${w}s for the next gap between timer slots (need ${1}s)"; sleep "$w"
  fi
  echo "phase start $(date -u +%FT%TZ)"
}
race() { # $1 = label, $2 = helper override for the validator, $3 = for the sentry ("" = installed code)
  gap_wait 420
  x "sudo -n bash rollbackgc/drill/race-collect.sh $N $CHURN $IMAGE $2"
  V_OUT="$XOUT"
  x "R 'sudo -n bash ~/$RDIR/rollbackgc/drill/race-collect.sh $N $CHURN $IMAGE $3'"
  S_OUT="$XOUT"
}
topic_count() { # $1 topic: messages (event=message) since START
  curl -s --max-time 15 "https://ntfy.sh/$1/json?poll=1&since=$START" | jq -c 'select(.event == "message")' | wc -l
}
echo "rollbackgc vanished-container race drill - $(date -u +%FT%TZ) - $(. /etc/os-release; echo "$PRETTY_NAME") - repo HEAD $SHA (clean: $([ -z "$(git status --short)" ] && echo yes || echo NO)) - DRY=$DRY N=$N CHURN=$CHURN IMAGE=$IMAGE"
[ -z "$(git status --short)" ] || { echo "dirty tree - stopping"; exit 3; }

echo; echo "== 0. preflight (read-only)"
x "sha256sum rollbackgc/pft-rollbackgc.sh rollbackgc/pft_rollbackgc.py rollbackgc/drill/race-collect.sh rollbackgc/drill/race-run.sh"
if [ "$DRY" != 1 ]; then
  git fetch -q origin
  check "HEAD is origin/main (pft-fleet syncs only commits on main)" "$([ "$(git rev-parse origin/main)" = "$SHA" ] && echo 0 || echo 1)"
  x "sudo -n sed -n 's/^REPO=//p' /etc/pft-fleet/fleet.conf | xargs -I{} git -C {} rev-parse main"
  check "pft-fleet's checkout has HEAD on main" "$([ "$XOUT" = "$SHA" ] && echo 0 || echo 1)"
fi
x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "pft-integrity PASS on both hosts" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "srv_state"
check "both nodes full or proposing" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "inst_sha; echo base; repo_sha $BASE"
check "installed wrapper + helper = base $BASE bytes on both hosts (OLD code)" "$([ "$(sed -n 1,4p <<<"$XOUT" | tr '\n' ' ')" = "$(sed -n 6,7p <<<"$XOUT" | tr '\n' ' ')$(sed -n 6,7p <<<"$XOUT" | tr '\n' ' ')" ] && echo 0 || echo 1)"
x "repo_sha HEAD"
check "HEAD helper differs from base (the fix)" "$([ "$(sed -n 2p <<<"$XOUT")" != "$(git show "$BASE:rollbackgc/pft_rollbackgc.py" | sha256sum | cut -c1-64)" ] && echo 0 || echo 1)"
x "sudo -n docker image inspect -f '{{.Id}}' $IMAGE | cut -c1-19; R 'sudo -n docker image inspect -f \"{{.Id}}\" $IMAGE | cut -c1-19'"
check "churn image $IMAGE already present on both hosts (nothing is pulled)" "$([ "$(grep -c '^sha256:' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
x "git archive HEAD rollbackgc | R 'rm -rf ~/$RDIR && mkdir -m 700 ~/$RDIR && tar -x -C ~/$RDIR && sha256sum ~/$RDIR/rollbackgc/drill/race-collect.sh ~/$RDIR/rollbackgc/pft_rollbackgc.py | cut -c1-64'"
check "HEAD's rollbackgc/ copied to the sentry (race-collect.sh + helper bytes = HEAD)" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "$(git show HEAD:rollbackgc/drill/race-collect.sh | sha256sum | cut -c1-64) $(git show HEAD:rollbackgc/pft_rollbackgc.py | sha256sum | cut -c1-64) " ] && echo 0 || echo 1)"
{ for f in /etc/postfiat-monitor.env /etc/pft-integrity.env; do sudo -n sed -n 's/^NTFY_TOPIC=//p' "$f" 2>/dev/null; done
  sudo -n sed -n 's/^NTFY_TOPIC=//p' "$NE" 2>/dev/null
  R 'for f in /etc/pft-watchdog/ntfy.env /etc/pft-integrity.env /etc/pft-alertpath/ntfy.env; do sudo -n sed -n "s/^NTFY_TOPIC=//p" $f 2>/dev/null; done'
  sed -n 's|^NTFY_URL=.*/||p' "$HOME/.config/pft-alerts/ntfy.env" 2>/dev/null
  sed -n 's/^NTFY_TOPIC=//p' /opt/pft-agent/config.env 2>/dev/null
} | tr -d "\"'\r" | grep -E '^[A-Za-z0-9_-]{8,}$' | sort -u > "$OPS"
echo "operator topics to read back: $(wc -l < "$OPS") (not printed)"
check "operator topics found" "$([ -s "$OPS" ] && echo 0 || echo 1)"
x "curl -s --max-time 10 $PROM/api/v1/alerts | jq -r .status; curl -s --max-time 10 $AM/api/v2/status | jq -r 'if (.uptime // \"\") != \"\" then \"up\" else \"down\" end'"
check "Prometheus and Alertmanager answer" "$([ "$(tr '\n' ' ' <<<"$XOUT")" = "success up " ] && echo 0 || echo 1)"
ALQ='[.data.alerts[] | select(.labels.alertname == "PFTRollbackCopies" or (.labels.alertname == "PFTTextfileStale" and ((.labels.file // "") | test("rollbackgc"))))] | length'
x "curl -s $PROM/api/v1/alerts | jq -r '$ALQ'"
check "no rollbackgc or rollbackgc-textfile alert pending/firing before the drill" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
[ "$FAILS" = 0 ] || { echo "preflight failed - stopping before any change ($FAILS failed)"; exit 3; }

echo; echo "== 1. OLD: installed base code, $N collects per host under $CHURN churn loops"
race OLD "" ""
for h in validator sentry; do
  [ "$h" = validator ] && XOUT="$V_OUT" || XOUT="$S_OUT"
  check "OLD $h: >= 1 failed collect under churn (the race reproduces)" "$([ "$(sumv fails)" -ge 1 ] && echo 0 || echo 1)" "fails=$(sumv fails)/$N up0=$(sumv up0)"
  check "OLD $h: >= 1 failed collect carries docker's 'no such object' error" "$(grep -qiE '^COLLECT .*rc=1 .*no such object' <<<"$XOUT" && echo 0 || echo 1)"
  check "OLD $h: no churn container left over" "$([ "$(sumv leftover)" = 0 ] && echo 0 || echo 1)"
done

if [ "$DRY" = 1 ]; then
  echo; echo "== 2. DRY: nothing installed (NEW uses the HEAD helper through PFT_RBGC_HELPER)"
  VH="$REPO/rollbackgc/pft_rollbackgc.py"; SH="\$HOME/$RDIR/rollbackgc/pft_rollbackgc.py"
else
  echo; echo "== 2. install the fix: pft-maint window ([MAINT] to a throwaway topic), pft-fleet sync rollbackgc@$SHORT"
  if sudo -n test -e "$NE"; then HAD=1; fi
  x "{ [ \$HAD = 0 ] || sudo -n cp -p \$NE \$BK; } && printf 'NTFY_SERVER=https://ntfy.sh\nNTFY_TOPIC=%s\n' \"\$TT\" | sudo -n tee \$NE >/dev/null && sudo -n chmod 600 \$NE && sudo -n stat -c '%a %U' \$NE"
  [ "$XRC" = 0 ] && SWAPPED=1
  check "throwaway pft-maint target installed" "$XRC"
  x "sudo -n pft-maint start --ttl 30m --reason '$TASK rollbackgc vanished-container fix install'"
  [ "$XRC" = 0 ] && MAINT=1
  check "pft-maint window open" "$XRC"
  w=0; until R "sudo -n pft-maint active" >/dev/null 2>&1; do w=$((w + 10)); [ "$w" -le 420 ] || break; sleep 10; done
  R "sudo -n pft-maint active" >/dev/null 2>&1; check "sentry has the window after ${w}s" "$?"
  [ "$FAILS" = 0 ] || { echo "a step failed - stopping before the install (restore runs)"; exit 1; }
  x "sudo -n pft-fleet sync --addon rollbackgc --to $SHA --apply --reason '$TASK vanished-container race fix $SHORT'"
  check "pft-fleet sync rollbackgc exit 0 (both hosts written, gated, pft-integrity accepted)" "$XRC"
  x "inst_sha; echo head; repo_sha HEAD"
  check "installed wrapper + helper = HEAD bytes on both hosts" "$([ "$(sed -n 1,4p <<<"$XOUT" | tr '\n' ' ')" = "$(sed -n 6,7p <<<"$XOUT" | tr '\n' ' ')$(sed -n 6,7p <<<"$XOUT" | tr '\n' ' ')" ] && echo 0 || echo 1)"
  x "sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
  check "pft-integrity PASS on both hosts after the install (change accepted)" "$([ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  restore
  [ "$FAILS" = 0 ] || { echo "install failed - stopping"; exit 1; }
  VH=""; SH=""
fi

echo; echo "== 3. NEW: $([ "$DRY" = 1 ] && echo 'HEAD helper (not installed)' || echo 'installed fix'), $N collects per host under $CHURN churn loops"
[ "$DRY" = 1 ] || x "git archive HEAD rollbackgc | R 'rm -rf ~/$RDIR && mkdir -m 700 ~/$RDIR && tar -x -C ~/$RDIR && echo copied'"
race NEW "$VH" "$SH"
for h in validator sentry; do
  [ "$h" = validator ] && XOUT="$V_OUT" || XOUT="$S_OUT"
  check "NEW $h: 0 failed collects, 0 up 0, 0 stale textfiles" "$([ "$(sumv fails)$(sumv up0)$(sumv stale)" = 000 ] && [ "$(grep -c '^COLLECT .*rc=0 up=1 vanished=[0-9]* fresh=yes$' <<<"$XOUT")" = "$N" ] && echo 0 || echo 1)" "fails=$(sumv fails)/$N"
  check "NEW $h: race exercised (>= 1 collect reported vanished containers)" "$([ "$(sumv vanished_collects)" -ge 1 ] && echo 0 || echo 1)" "vanished_collects=$(sumv vanished_collects) vanished_total=$(sumv vanished_total)"
  check "NEW $h: no churn container left over" "$([ "$(sumv leftover)" = 0 ] && echo 0 || echo 1)"
done

if [ "$DRY" != 1 ]; then
  echo; echo "== 4. next timer collects with the installed fix (validator collect + pull of the sentry file, sentry collect)"
  v0="$(systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-collect.timer)"
  p0="$(systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-pull@sentry.timer)"
  s0="$(R 'systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-collect.timer')"
  w=0
  until [ "$(systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-pull@sentry.timer)" != "$p0" ] && \
        [ "$(systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-collect.timer)" != "$v0" ] && \
        [ "$(R 'systemctl show -p LastTriggerUSecMonotonic --value pft-rollbackgc-collect.timer')" != "$s0" ]; do
    w=$((w + 15)); [ "$w" -le 1080 ] || break; sleep 15
  done
  sleep 30
  echo "timers fired (waited ${w}s)"
  x "systemctl show -p Result -p ExecMainStatus -p ExecMainExitTimestamp pft-rollbackgc-collect.service pft-rollbackgc-pull@sentry.service; R 'systemctl show -p Result -p ExecMainStatus -p ExecMainExitTimestamp pft-rollbackgc-collect.service'"
  check "3 timer runs after the install: Result=success, exit 0" "$([ "$(grep -c '^Result=success$' <<<"$XOUT")" = 3 ] && [ "$(grep -c '^ExecMainStatus=0$' <<<"$XOUT")" = 3 ] && echo 0 || echo 1)"
  x "for n in validator sentry; do f=$TF/pft_rollbackgc_\$n.prom; echo \"\$n age_s=\$(( \$(date +%s) - \$(stat -c %Y \$f) ))\"; grep -E '^pft_rollbackgc_(up|vanished_containers)\{' \$f; done"
  check "live textfiles (validator + pulled sentry): fresh (< 900 s), up 1, vanished_containers present" "$([ "$(grep -c '^pft_rollbackgc_up{host="[a-z]*"} 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -c '^pft_rollbackgc_vanished_containers{host=' <<<"$XOUT")" = 2 ] && [ "$(awk -F= '/age_s=/{if ($2 + 0 < 900) n++} END{print n + 0}' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
  sleep 60
  x "curl -s $PROM/api/v1/query --data-urlencode 'query={__name__=~\"pft_rollbackgc_(up|vanished_containers)\"}' | jq -r '.data.result[] | \"\(.metric.host) \(.metric.__name__) \(.value[1])\"' | sort"
  check "Prometheus: up 1 and vanished_containers series for both hosts" "$([ "$(grep -c ' pft_rollbackgc_up 1$' <<<"$XOUT")" = 2 ] && [ "$(grep -c ' pft_rollbackgc_vanished_containers ' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"
fi

echo; echo "== 5. no operator alert; [DRILL] result to the throwaway topic"
x "curl -s $PROM/api/v1/alerts | jq -r '$ALQ'"
check "no rollbackgc or rollbackgc-textfile alert pending/firing after the drill" "$([ "$XOUT" = 0 ] && echo 0 || echo 1)"
n=0; while read -r t; do c="$(topic_count "$t")"; n=$((n + c)); done < "$OPS"
echo "operator topics: $(wc -l < "$OPS") read back, $n message(s) since $(date -u -d "@$START" +%FT%TZ)"
check "every operator topic has 0 messages since the drill started" "$([ "$n" = 0 ] && echo 0 || echo 1)"
x "curl -s --max-time 15 -H 'Title: [DRILL] rollbackgc race $SHORT' -d 'fails so far: $FAILS (DRY=$DRY)' https://ntfy.sh/$TT | jq -r .event; sleep 3; curl -s --max-time 15 \"https://ntfy.sh/$TT/json?poll=1&since=$START\" | jq -r 'select(.event == \"message\") | .title'"
check "throwaway topic received the [DRILL] message (read back)" "$(grep -qx '\[DRILL\] rollbackgc race '"$SHORT" <<<"$XOUT" && echo 0 || echo 1)"
x "srv_state; sudo -n pft-integrity verify | tail -1; R 'sudo -n pft-integrity verify | tail -1'"
check "both nodes still full/proposing, pft-integrity PASS on both hosts" "$([ "$(grep -cE '^(full|proposing)$' <<<"$XOUT")" = 2 ] && [ "$(grep -c 'RESULT: PASS' <<<"$XOUT")" = 2 ] && echo 0 || echo 1)"

echo; echo "RESULT: fails=$FAILS ($(date -u +%FT%TZ))"
[ "$FAILS" = 0 ]
