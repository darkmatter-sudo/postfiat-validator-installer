#!/usr/bin/env bash
# live-cap-host.sh: the host half of drill/live-cap.sh (runs on the host under test as the agent user, sudo -n).
# Proves that a journald namespace configured by journalcap's own renderer (render_ns_conf) holds its SystemMaxUse cap
# while a writer sends ~WRITE_MB of incompressible text into it, and that none of it reaches the system journal.
# Uses a throwaway namespace (NS, default jcaptest) that must not exist before; removes its config, instance units
# and journal directory afterwards. postfiatd is never touched (its container start time is compared before/after).
#   bash live-cap-host.sh CONF_FILE        (CONF_FILE = rendered journald@NS.conf body)
# Env: NS (jcaptest)  CAP_MB (64, must match CONF_FILE)  WRITE_MB (200)  CONTAINER (postfiatd)
#      RPC (http://127.0.0.1:5005; on the sentry the container address, read from the host without docker exec)
set -uo pipefail
export TZ=UTC
CONF_SRC="$1"
NS="${NS:-jcaptest}"; CAP_MB="${CAP_MB:-64}"; WRITE_MB="${WRITE_MB:-200}"; CONTAINER="${CONTAINER:-postfiatd}"
RPC="${RPC:-http://127.0.0.1:5005}"
UNIT="pft-jcaptest-writer"
CONF="/etc/systemd/journald@$NS.conf"
DIR="/var/log/journal/$(cat /etc/machine-id).$NS"
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILS=$((FAILS + 1)); fi; }
x() { echo "\$ $*"; bash -c "$*" 2>&1; local rc=$?; echo "[rc=$rc]"; return $rc; }
state() { curl -s -m 5 -d '{"method":"server_info"}' "$RPC" 2>/dev/null | jq -r '.result.info.server_state // "?"'; }
started() { sudo -n docker inspect -f '{{.State.StartedAt}}' "$CONTAINER"; }
# journald enforces SystemMaxUse on the sum of its journal files (du -s would add the directory inode on top)
du_b() { sudo -n find "$DIR" -type f -name '*.journal' -printf '%s\n' 2>/dev/null | awk '{s += $1} END {print s + 0}'; }

cleanup() {
  echo "--- cleanup"
  x "sudo -n systemctl stop $UNIT.service 2>/dev/null; sudo -n systemctl reset-failed $UNIT.service 2>/dev/null; true"
  x "sudo -n systemctl stop systemd-journald@$NS.service systemd-journald@$NS.socket systemd-journald-varlink@$NS.socket systemd-journald-audit@$NS.socket 2>/dev/null; true"
  x "sudo -n rm -f $CONF && sudo -n rm -rf $DIR"
  x "sudo -n systemctl reset-failed 'systemd-journald@$NS.service' 2>/dev/null; true"
}

echo "=== live namespace-cap test: namespace $NS, cap ${CAP_MB}M, writing ~${WRITE_MB} MB ($(date -u +%FT%TZ))"
x "systemctl --version | head -1"
echo "--- preflight"
check "namespace config absent before" "$([ ! -e "$CONF" ]; echo $?)"
check "namespace journal dir absent before" "$(sudo -n test ! -e "$DIR"; echo $?)"
S0="$(state)"; T0="$(started)"
echo "node server_state=$S0  container started=$T0"
check "node full before" "$([ "$S0" = full ]; echo $?)"
[ "$FAILS" = 0 ] || { echo "RESULT fails=$FAILS (preflight stop, nothing changed)"; exit 1; }

echo "--- namespace config (journalcap render_ns_conf, NODE_MAX_USE=${CAP_MB}M)"
x "cat -n $CONF_SRC"
x "sudo -n install -o root -g root -m 0644 $CONF_SRC $CONF"
SYS_BEFORE="$(sudo -n journalctl --show-cursor -n 0 -q 2>/dev/null | sed -n 's/^-- cursor: //p')"

echo "--- writer: transient unit with LogNamespace=$NS, base64 of /dev/urandom in 3000-char lines, paced under the 10000/30s rate limit"
ITER=$(( (WRITE_MB + 7) / 8 ))
T_W0="$(date -u +%s)"
# shellcheck disable=SC2016 # the loop is expanded by the transient unit's shell
x "sudo -n systemd-run --quiet --wait --collect --unit=$UNIT -p LogNamespace=$NS -p Nice=15 /bin/sh -c 'i=0; while [ \$i -lt $ITER ]; do head -c 6000000 /dev/urandom | base64 -w 3000; i=\$((i+1)); sleep 10; done'"
WRC=$?
check "writer unit finished rc 0" "$WRC"
WRITTEN=$(( ITER * 8000000 ))
echo "writer: $ITER chunks, $WRITTEN bytes of text written ($(( WRITTEN / 1048576 )) MiB) in $(( $(date -u +%s) - T_W0 )) s"
sleep 3
x "sudo -n journalctl --namespace=$NS --sync 2>/dev/null; true"

echo "--- measurements"
x "sudo -n journalctl --namespace=$NS --disk-usage"
x "sudo -n ls -l $DIR | awk 'NR>1 {print \$5, \$9}' | sed 's/^/  /'"
USED="$(du_b)"; CAP_B=$(( CAP_MB * 1048576 ))
echo "namespace journal files bytes=$USED cap bytes=$CAP_B written bytes=$WRITTEN"
KEPT="$(sudo -n journalctl --namespace="$NS" _SYSTEMD_UNIT="$UNIT.service" -o cat 2>/dev/null | wc -l)"
SENT=$(( WRITTEN / 3001 ))
echo "payload lines kept in namespace=$KEPT of ~$SENT written"
FIRST="$(sudo -n journalctl --namespace="$NS" _SYSTEMD_UNIT="$UNIT.service" -o short-unix 2>/dev/null | head -1 | cut -d' ' -f1 | cut -d. -f1)"
echo "oldest kept payload entry at +$(( ${FIRST:-0} - T_W0 )) s after writer start"
SYS_HITS="$(sudo -n journalctl --after-cursor="$SYS_BEFORE" _SYSTEMD_UNIT="$UNIT.service" -o cat 2>/dev/null | wc -l)"
echo "payload lines in the system journal since the test began=$SYS_HITS"
check "more was written than the cap (written > 2 x cap)" "$([ "$WRITTEN" -gt $(( 2 * CAP_B )) ]; echo $?)"
check "namespace journal within its cap (journal file bytes <= SystemMaxUse)" "$([ "${USED:-0}" -gt 0 ] && [ "$USED" -le "$CAP_B" ]; echo $?)"
check "oldest entries were rotated out (kept lines < written lines)" "$([ "$KEPT" -gt 0 ] && [ "$KEPT" -lt "$SENT" ]; echo $?)"
check "oldest kept entry is newer than the writer start (vacuum dropped the head)" "$([ -n "$FIRST" ] && [ "$FIRST" -gt "$T_W0" ]; echo $?)"
check "nothing of the writer reached the system journal" "$([ "$SYS_HITS" = 0 ]; echo $?)"

cleanup
check "namespace config removed" "$([ ! -e "$CONF" ]; echo $?)"
check "namespace journal dir removed" "$(sudo -n test ! -e "$DIR"; echo $?)"
ACT="$(systemctl is-active "systemd-journald@$NS.service" 2>/dev/null)"
check "namespace journald instance stopped (is-active=$ACT)" "$([ "$ACT" != active ]; echo $?)"
S1="$(state)"; T1="$(started)"
echo "node server_state=$S1  container started=$T1"
check "node full after" "$([ "$S1" = full ]; echo $?)"
check "postfiatd container not restarted (StartedAt unchanged)" "$([ "$T0" = "$T1" ]; echo $?)"
echo "HOST_RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
