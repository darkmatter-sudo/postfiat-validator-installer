#!/usr/bin/env bash
# postfiat-monitor: runs postfiat-health and pages through pft-push (quiet-alerts part 2) when the node stays down.
# Installed to /usr/local/bin/postfiat-monitor and run by postfiat-monitor.timer.
#
# Unhealthy = postfiat-health exits non-zero OR server_state is not full/proposing.
# Every unhealthy run calls `pft-push page --key monitor-unhealthy --hold PAGE_HOLD_SEC` (default 1800): the phone
# gets ONE page once the node has been unhealthy for more than 30 min, and nothing for a shorter blip. Recovery calls
# `pft-push page --resolve`, which sends RECOVERED only if the page was sent. Optional REMIND_MINUTES puts a
# "still unhealthy" line into the daily digest (pft-push digest) instead of re-paging. This script never talks to
# ntfy itself; pft-push reads NTFY_* from ENV_FILE.
# Maintenance windows (../maint): while `pft-maint active` reports a valid, unexpired window, an unhealthy
# result is logged and counted but not alerted, and the stored state is left as it was, so the first
# unhealthy run after the window closes alerts. A missing/failing pft-maint means no window (fail-open).
# After a window closes, an unhealthy result is held for POST_MAINT_GRACE_SEC (default 1800) while the
# node resyncs: healthy in that time ends the grace silently, still unhealthy after it pages at once (no second hold).
# POST_MAINT_GRACE_SEC=0 alerts on the first unhealthy run after the window.

set -uo pipefail

ENV_FILE="${POSTFIAT_MONITOR_ENV:-/etc/postfiat-monitor.env}"
# shellcheck source=/dev/null
[ -r "$ENV_FILE" ] && . "$ENV_FILE"

PFT_PUSH_BIN="${PFT_PUSH_BIN:-/usr/local/bin/pft-push}"
PAGE_HOLD_SEC="${PAGE_HOLD_SEC:-1800}"
PAGE_KEY="monitor-unhealthy"
NODE_LABEL="${NODE_LABEL:-postfiat-node}"
HEALTHY_STATES="${HEALTHY_STATES:-full proposing}"
REMIND_MINUTES="${REMIND_MINUTES:-0}"
HEALTH_CMD="${HEALTH_CMD:-/usr/local/bin/postfiat-health}"
STATE_DIR="${STATE_DIR:-/var/lib/postfiat-monitor}"
LOG_FILE="${LOG_FILE:-/var/log/postfiat-monitor.log}"
PFT_MAINT_BIN="${PFT_MAINT_BIN:-/usr/local/bin/pft-maint}"
POST_MAINT_GRACE_SEC="${POST_MAINT_GRACE_SEC:-1800}"

STATE_FILE="$STATE_DIR/state"        # "ok" or "fail"
SINCE_FILE="$STATE_DIR/fail_since"   # epoch of first failure
LAST_ALERT_FILE="$STATE_DIR/last_alert"
MAINT_FILE="$STATE_DIR/in_maint"         # present while a window was seen active
GRACE_FILE="$STATE_DIR/post_maint_until" # epoch when the post-maintenance grace ends

mkdir -p "$STATE_DIR"
touch "$LOG_FILE"

log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE"; }

push() { # pft-push ARGS...: the only way this script reaches ntfy; logs the helper's answer and returns its rc
  local out rc
  out="$(PFT_PUSH_ENV="$ENV_FILE" PFT_PUSH_HOST="$NODE_LABEL" "$PFT_PUSH_BIN" "$@" 2>&1)"; rc=$?
  log "pft-push rc=$rc: ${out//$'\n'/ | }"
  return "$rc"
}

# ---- run health check ----
output="$("$HEALTH_CMD" 2>&1)"
rc=$?
server_state="$(printf '%s\n' "$output" | sed -n 's/.*server_state: \([a-z_]*\).*/\1/p' | head -n1)"
server_state="${server_state:-unknown}"
failed_checks="$(printf '%s\n' "$output" | grep '\[FAIL\]' | sed 's/^ *\[FAIL\] *//' | paste -sd ';' -)"

healthy=1
reason=""
if [ "$rc" -ne 0 ]; then
  healthy=0
  reason="health check failed: ${failed_checks:-exit $rc}"
elif ! printf ' %s ' "$HEALTHY_STATES" | grep -q " $server_state "; then
  healthy=0
  reason="server_state is '$server_state' (expected: $HEALTHY_STATES)"
fi

prev="$(cat "$STATE_FILE" 2>/dev/null || echo ok)"
now="$(date +%s)"

if [ -x "$PFT_MAINT_BIN" ] && "$PFT_MAINT_BIN" active >/dev/null 2>&1; then
  touch "$MAINT_FILE"; rm -f "$GRACE_FILE"
  if [ "$healthy" -eq 0 ]; then
    log "MAINT: alert suppressed (maintenance window active): $reason"
    "$PFT_MAINT_BIN" suppressed monitor "$reason" >/dev/null 2>&1 || true
    exit 1
  fi
elif [ -e "$MAINT_FILE" ]; then
  rm -f "$MAINT_FILE"; echo $(( now + POST_MAINT_GRACE_SEC )) > "$GRACE_FILE"
fi
if [ -e "$GRACE_FILE" ]; then
  grace_until="$(cat "$GRACE_FILE" 2>/dev/null)"; [[ "$grace_until" =~ ^[0-9]+$ ]] || grace_until=0
  if [ "$healthy" -eq 1 ]; then rm -f "$GRACE_FILE"
  elif [ "$now" -lt "$grace_until" ] && [ "$prev" != fail ]; then
    log "MAINT: alert held (post-maintenance grace, $(( grace_until - now ))s left): $reason"
    exit 1
  else
    rm -f "$GRACE_FILE"; reason="$reason (maintenance window closed, still unhealthy after ${POST_MAINT_GRACE_SEC}s grace)"
    PAGE_HOLD_SEC=0   # the grace already waited: page now (pft-push still sends one page per incident)
  fi
fi

if [ "$healthy" -eq 1 ]; then
  if [ "$prev" = "fail" ]; then
    since="$(cat "$SINCE_FILE" 2>/dev/null || echo "$now")"
    mins=$(( (now - since) / 60 ))
    log "RECOVERED: server_state=$server_state (down ~${mins}m)"
    push page --resolve "$PAGE_KEY" --priority default "[$NODE_LABEL] Post Fiat node RECOVERED" \
      "Healthy again. server_state=$server_state. Was unhealthy for ~${mins} min."
    rm -f "$SINCE_FILE" "$LAST_ALERT_FILE"
  else
    log "OK: server_state=$server_state"
  fi
  echo ok > "$STATE_FILE"
  exit 0
fi

# ---- unhealthy ----
if [ "$prev" != "fail" ]; then
  log "ALERT: $reason"
  echo "$now" > "$SINCE_FILE"; echo "$now" > "$LAST_ALERT_FILE"
  echo fail > "$STATE_FILE"
else
  # already failing: the page (if due) comes from the hold below; reminders go into the digest
  last="$(cat "$LAST_ALERT_FILE" 2>/dev/null || echo 0)"; [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if [ "$REMIND_MINUTES" -gt 0 ] && [ $(( now - last )) -ge $(( REMIND_MINUTES * 60 )) ]; then
    log "REMINDER: still unhealthy - $reason"
    push digest --source monitor "[$NODE_LABEL] Post Fiat node STILL UNHEALTHY" "$reason" \
      && echo "$now" > "$LAST_ALERT_FILE"
  else
    log "STILL UNHEALTHY: $reason"
  fi
fi
# every unhealthy run: pft-push pages once, after the node has been unhealthy for PAGE_HOLD_SEC
push page --key "$PAGE_KEY" --hold "$PAGE_HOLD_SEC" "[$NODE_LABEL] Post Fiat node UNHEALTHY" \
  "$reason. Unhealthy for more than $(( PAGE_HOLD_SEC / 60 )) min. Check: sudo postfiat-health"
exit 1
