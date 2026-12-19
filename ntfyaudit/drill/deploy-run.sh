#!/usr/bin/env bash
# deploy-run: recorded deploy of the ntfyaudit redaction to both hosts through the repo's normal install paths
# (task step 5). Run as the agent user from the LIVE checkout that pft-fleet syncs from (REPO in
# /etc/pft-fleet/fleet.conf), after `git pull` put it at TARGET:
#   bash ntfyaudit/drill/deploy-run.sh TARGET_SHA 2>&1 | tee LOG      (DEPLOY_DRY=1: step 0 only, nothing changed)
# Steps (each gated; the first failure stops the run, the window is ended and nothing later runs):
#   0 preflight  checkout HEAD = TARGET and clean; both nodes full/proposing; pft-integrity PASS on both; no
#                page="yes" alert active in Alertmanager (a bridge re-create would forward it once more); no window
#   1 window     pft-maint start (reaches the sentry over the watchdog channel); wait until the sentry sees it
#   2 manifest   pft-fleet sync --addon fleet, then aptrust (both read an installed copy of fleet/manifest.tsv)
#   3 install    ntfyaudit/install.sh --context on the sentry, then the validator (context = both hosts' host and
#                login names; secrets stripped before it leaves PRIV); pft-integrity accept on each right after
#   4 sync       pft-fleet sync --addon ntfyaudit (must be keep-only: install.sh wrote the same bytes), then
#                --addon quiet-alerts (pft-push 1.2.0), sentry first; pft-fleet accepts its own writes
#   5 bridge     alerts/run-stack.sh bridge (mounts the redactor + context); pft-integrity accept if it flags only
#                the bridge container
#   6 close      pft-maint end; integrity PASS on both, fleet skew 0 drift, both nodes full, pft-push 1.2.0 both
# Nothing here sends a page: no node restart, PAGE_ONLY bridge with no page alert active, maint start/end go to the
# daily digest only. Host and user names are never printed (counts only).
set -uo pipefail
export LC_ALL=C TZ=UTC
TARGET="${1:-}"
[[ "$TARGET" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 TARGET_SHA (40 hex)" >&2; exit 2; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
RELAY="${RELAY:-relay}"
PRIV="${NTFYAUDIT_PRIV:-$HOME/work/private/ntfyaudit-raw/deploy-$(date -u +%Y%m%dT%H%M%SZ)}"
NTFY_ENV_FILE="${NTFY_ENV_FILE:-$HOME/.config/pft-alerts/ntfy.env}"
REASON="task_7029 ntfyaudit deploy"
umask 077
mkdir -p "$PRIV"
ts() { date -u +%FT%TZ; }
step() { echo; echo "== $* ($(ts))"; }
ok() { echo "CHECK ok   $*"; }
WINDOW=0
fail() {
  echo "CHECK FAIL $*"
  if [ "$WINDOW" = 1 ]; then sudo -n pft-maint end --reason "$REASON aborted" 2>&1 | tail -n 2; fi
  echo; echo "RESULT deploy=$TARGET fails=1 ($(ts))"; exit 1
}
R() { ssh -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes "$RELAY" "$@"; }
node_v() { sudo -n postfiat-health 2>/dev/null | grep -o 'server_state: [a-z]*' | head -n 1 | cut -d' ' -f2; }
node_s() { R "sudo -n docker exec postfiatd-sentry curl -s -m 10 -d '{\"method\":\"server_info\"}' http://127.0.0.1:5005" | jq -r '.result.info.server_state // "down"'; }
integ() { # $1 local|sentry -> RESULT line of pft-integrity verify
  if [ "$1" = local ]; then sudo -n pft-integrity verify 2>&1 | grep '^RESULT'; else R 'sudo -n pft-integrity verify 2>&1 | grep "^RESULT"'; fi
}
accept() { # $1 local|sentry, $2 reason -> accept, then require PASS
  if [ "$1" = local ]; then sudo -n pft-integrity accept --reason "$2" 2>&1 | grep -E '^(RESULT|accepted|baseline)' | head -n 3
  else R "sudo -n pft-integrity accept --reason $(printf '%q' "$2") 2>&1 | grep -E '^(RESULT|accepted|baseline)' | head -n 3"; fi
  local r; r="$(integ "$1")"; echo "$1 after accept: $r"
  [[ "$r" == *"RESULT: PASS"* ]] || fail "$1 integrity not PASS after accept"
}

echo "deploy-run start $(ts) target $TARGET"
step "0 preflight"
h="$(git -C "$REPO" rev-parse HEAD)"; d="$(git -C "$REPO" status --porcelain | wc -l)"
if [ "$h" = "$TARGET" ] && [ "$d" = 0 ]; then ok "live checkout at $h, clean"; else fail "live checkout at $h dirty=$d, want $TARGET"; fi
v="$(node_v)"; s="$(node_s)"
if [[ "$v" =~ ^(full|proposing)$ ]]; then ok "validator server_state=$v"; else fail "validator server_state=$v"; fi
if [[ "$s" =~ ^(full|proposing)$ ]]; then ok "sentry server_state=$s"; else fail "sentry server_state=$s"; fi
for t in local sentry; do r="$(integ "$t")"; echo "$t: $r"; [[ "$r" == *"RESULT: PASS"* ]] || fail "$t integrity not PASS"; done
pages="$(curl -s -m 5 'http://127.0.0.1:9093/api/v2/alerts?active=true' | jq '[.[] | select(.labels.page == "yes")] | length')"
if [ "$pages" = 0 ]; then ok "no page=\"yes\" alert active (bridge re-create forwards nothing)"; else fail "$pages page alert(s) active"; fi
if sudo -n pft-maint active; then fail "a maintenance window is already active"; else ok "no window active"; fi
echo "installed before: pft-push validator=$(pft-push version) sentry=$(R 'pft-push version')"
if [ "${DEPLOY_DRY:-0}" = 1 ]; then echo; echo "RESULT deploy=$TARGET dry=1 preflight only, nothing changed ($(ts))"; exit 0; fi

step "1 window"
sudo -n pft-maint start --ttl 1h --reason "$REASON" 2>&1 | tail -n 3
WINDOW=1
if sudo -n pft-maint active; then ok "validator window active"; else fail "validator window not active"; fi
for i in $(seq 1 36); do R 'sudo -n pft-maint active' && break; sleep 5; done
if R 'sudo -n pft-maint active'; then ok "sentry window active after ~$((i * 5))s"; else fail "sentry never saw the window"; fi

step "2 manifest: pft-fleet sync fleet, aptrust"
for a in fleet aptrust; do
  sudo -n pft-fleet sync --addon "$a" --to "$TARGET" --apply --reason "$REASON" 2>&1 | sed "s|$HOME|~|g"
  if rc=${PIPESTATUS[0]}; [ "$rc" = 0 ]; then ok "fleet sync $a exit 0"; else fail "fleet sync $a exit $rc"; fi
done

step "3 install ntfyaudit (context + redactor), sentry first"
# shellcheck disable=SC2024  # written as the agent user into PRIV (0700) on purpose
sudo -n bash "$HERE/context_ntfyaudit.sh" > "$PRIV/ctx-v.json" 2>/dev/null || fail "validator context"
R "sudo -n bash -s" < "$HERE/context_ntfyaudit.sh" > "$PRIV/ctx-s.json" 2>/dev/null || fail "sentry context"
bash "$HERE/context_ntfyaudit.sh" --merge "$PRIV/ctx-v.json" "$PRIV/ctx-s.json" | jq '.secrets = []' > "$PRIV/ctx-install.json" \
  || fail "merge"
ok "install context: $(jq -c '{hostnames: (.hostnames | length), usernames: (.usernames | length), secrets: (.secrets | length)}' "$PRIV/ctx-install.json")"
# shellcheck disable=SC2016  # expands on the sentry
RD="$(R 'mktemp -d -p "$HOME" ntfyaudit-deploy.XXXXXX')" || fail "sentry scratch"
tar -C "$HERE" -cf - install.sh redact_ntfyaudit.py | R "tar -C '$RD' -xf -" || fail "copy to sentry"
R "cat > '$RD/ctx.json'" < "$PRIV/ctx-install.json" || fail "context to sentry"
R "sudo -n bash '$RD/install.sh' --context '$RD/ctx.json'" 2>&1 | sed "s|$RD|SCRATCH|g"
rc=${PIPESTATUS[0]}; R "rm -rf '$RD'"
if [ "$rc" = 0 ]; then ok "sentry install.sh exit 0"; else fail "sentry install.sh exit $rc"; fi
accept sentry "$REASON: ntfyaudit install.sh (redactor + context.json)"
sudo -n bash "$HERE/install.sh" --context "$PRIV/ctx-install.json" 2>&1 | sed "s|$PRIV|PRIV|g"
if rc=${PIPESTATUS[0]}; [ "$rc" = 0 ]; then ok "validator install.sh exit 0"; else fail "validator install.sh exit $rc"; fi
accept local "$REASON: ntfyaudit install.sh (redactor + context.json)"

step "4 pft-fleet sync ntfyaudit (keep-only), quiet-alerts (pft-push 1.2.0)"
for a in ntfyaudit quiet-alerts; do
  sudo -n pft-fleet sync --addon "$a" --to "$TARGET" --apply --reason "$REASON" 2>&1 | sed "s|$HOME|~|g"
  if rc=${PIPESTATUS[0]}; [ "$rc" = 0 ]; then ok "fleet sync $a exit 0"; else fail "fleet sync $a exit $rc"; fi
done
pv="$(pft-push version)"; ps="$(R 'pft-push version')"
if [[ "$pv" == *1.2.0* && "$ps" == *1.2.0* ]]; then ok "pft-push validator=$pv sentry=$ps"; else fail "pft-push validator=$pv sentry=$ps"; fi

step "5 bridge re-create (redactor + context mounted)"
DOCKER="sudo -n docker" NTFY_ENV_FILE="$NTFY_ENV_FILE" bash "$REPO/alerts/run-stack.sh" bridge 2>&1 | sed "s|$HOME|~|g"
if rc=${PIPESTATUS[0]}; [ "$rc" = 0 ]; then ok "run-stack.sh bridge exit 0"; else fail "run-stack.sh bridge exit $rc"; fi
m="$(sudo -n docker inspect pft-alert-bridge --format '{{range .Mounts}}{{.Destination}} {{end}}')"
for x in /app/ntfy_bridge.py /app/redact_ntfyaudit.py /etc/pft-ntfyaudit/context.json /run/secrets/ntfy.env; do
  if [[ " $m " == *" $x "* ]]; then ok "bridge mount $x"; else fail "bridge mount $x missing"; fi
done
if [ "$(sudo -n docker inspect pft-alert-bridge --format '{{.State.Running}}')" = true ]; then ok "bridge running"; else fail "bridge not running"; fi
r="$(integ local)"; echo "validator after bridge: $r"
if [[ "$r" != *"RESULT: PASS"* ]]; then
  sudo -n pft-integrity verify 2>&1 | grep -E '^(WARN|FAIL)' | awk '{print $1, $2}' | sed "s|$HOME|~|g"
  if sudo -n pft-integrity verify 2>&1 | grep -E '^(WARN|FAIL)' | grep -qv 'pft-alert-bridge'; then
    fail "integrity flags something other than the bridge container"
  fi
  accept local "$REASON: pft-alert-bridge re-created with the ntfyaudit redactor"
fi

step "6 close"
sudo -n pft-maint end --reason "$REASON done" 2>&1 | tail -n 2
WINDOW=0
for t in local sentry; do r="$(integ "$t")"; echo "$t: $r"; [[ "$r" == *"RESULT: PASS"* ]] || fail "$t integrity not PASS at close"; done
sudo -n pft-fleet skew 2>&1 | grep -E '^SUMMARY|ntfyaudit|quiet-alerts|fleet |aptrust'
v="$(node_v)"; s="$(node_s)"
if [[ "$v" =~ ^(full|proposing)$ && "$s" =~ ^(full|proposing)$ ]]; then ok "validator=$v sentry=$s"; else fail "validator=$v sentry=$s"; fi
echo
echo "RESULT deploy=$TARGET fails=0 ($(ts))"
