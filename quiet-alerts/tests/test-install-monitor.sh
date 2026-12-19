#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016  # `cond && ok .. || bad ..` is safe (ok always returns 0); $1/$@ expand in the shims
# Offline call-site test for monitor/install-monitor.sh (inventory row #22): the install sends exactly ONE low-priority
# test message, and only through `pft-push deliver`; a failed send is a WARN, not an install failure.
# install-monitor.sh writes to fixed paths (/usr/local/bin, /etc, /var/lib, /var/log), so the test runs a copy with
# those prefixes rewritten into a sandbox root (self-checked: no absolute host path left), with PATH shims for id
# (-u = 0) and systemctl (recorded). pft-push is the repo's own; NTFY_OUTBOX catches the message instead of ntfy.
#   bash quiet-alerts/tests/test-install-monitor.sh   (repo root or anywhere; TMPDIR must allow exec)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SB="$(mktemp -d -p "${TMPDIR:-$HOME/.cache}" instmon.XXXXXX)"; trap 'rm -rf "$SB"' EXIT
fails=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fails=$((fails + 1)); }
R="$SB/root"
mkdir -p "$SB/bin" "$SB/repo/monitor" "$SB/repo/quiet-alerts" "$SB/repo/ntfyaudit" "$R/usr/local/bin" "$R/etc/systemd/system" \
  "$R/var/lib" "$R/var/log"
printf '#!/bin/bash\necho "systemctl $*" >> "%s/calls"\n' "$SB" > "$SB/bin/systemctl"
printf '#!/bin/bash\n[ "$1" = -u ] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$SB/bin/id"
printf '#!/bin/sh\necho "RESULT: HEALTHY"\n' > "$R/usr/local/bin/postfiat-health"
chmod 755 "$SB"/bin/* "$R/usr/local/bin/postfiat-health"
cp "$REPO"/monitor/postfiat-monitor.{sh,service,timer,env.example} "$SB/repo/monitor/"
cp "$REPO/ntfyaudit/redact_ntfyaudit.py" "$SB/repo/ntfyaudit/"
# pft-push's installed redactor path is rewritten into the sandbox too (the installer puts the module there)
sed -e "s#/usr/local/lib/#$R/usr/local/lib/#g" "$REPO/quiet-alerts/pft-push.sh" > "$SB/repo/quiet-alerts/pft-push.sh"
sed -e "s#/usr/local/bin/#$R/usr/local/bin/#g" -e "s#/usr/local/lib/#$R/usr/local/lib/#g" -e "s#/etc/#$R/etc/#g" \
  -e "s#/var/lib/#$R/var/lib/#g" -e "s#/var/log/#$R/var/log/#g" "$REPO/monitor/install-monitor.sh" \
  > "$SB/repo/monitor/install-monitor.sh"
printf '{"hostnames": ["box-a"], "usernames": ["alice"], "secrets": []}\n' > "$SB/context.json"
INST="$SB/repo/monitor/install-monitor.sh"

# self-checks: the shims are used and the rewritten copy has no host path left outside the sandbox root
[ "$(PATH="$SB/bin:$PATH" command -v systemctl)" = "$SB/bin/systemctl" ] || { echo "ERROR systemctl shim not used"; exit 2; }
[ "$(PATH="$SB/bin:$PATH" id -u)" = 0 ] || { echo "ERROR id shim not used"; exit 2; }
left="$(grep -nE '(^|[^A-Za-z0-9_.-])/(usr/local/bin|usr/local/lib|etc|var/lib|var/log)/' "$INST" | grep -v "$R" || true)"
[ -z "$left" ] || { echo "ERROR host paths left in the rewritten copy: $left"; exit 2; }

run() {  # run the rewritten installer; output in $SB/out, rc in RC
  : > "$SB/calls"
  PATH="$SB/bin:$PATH" NTFY_OUTBOX="$SB/outbox" PFT_PUSH_STATE="$SB/push" NTFY_TOPIC=test-only NODE_LABEL=node-a \
    NTFYAUDIT_CONTEXT="$SB/context.json" \
    bash "$INST" > "$SB/out" 2>&1 </dev/null
  RC=$?
}
lines() { [ -f "$SB/outbox" ] && wc -l < "$SB/outbox" | tr -d ' ' || echo 0; }

# the source: exactly one send, through pft-push deliver, and the raw-ntfy lint finds nothing in it
n_push="$(grep -c 'pft-push deliver' "$REPO/monitor/install-monitor.sh")"
n_curl_ntfy="$(grep -cE 'curl[^|]*(NTFY_SERVER|NTFY_TOPIC|ntfy\.sh)' "$REPO/monitor/install-monitor.sh")"
[ "$n_push" = 1 ] && [ "$n_curl_ntfy" = 0 ] && ok "source: 1 'pft-push deliver', 0 raw curl to ntfy" \
  || bad "source: pft-push deliver=$n_push raw curl=$n_curl_ntfy"

# 1. fresh install: pft-push installed, env 600 created, one low test message in the outbox, nothing spooled
run
mode="$(stat -c %a "$R/etc/postfiat-monitor.env" 2>/dev/null)"
if [ "$RC" = 0 ] && [ -x "$R/usr/local/bin/pft-push" ] && [ "$mode" = 600 ] && [ "$(lines)" = 1 ] \
   && [ "$(cut -f1,2 "$SB/outbox")" = $'low\t[node-a] postfiat-monitor installed' ] \
   && grep -q 'Test notification sent' "$SB/out" && [ ! -s "$SB/push/spool.tsv" ]; then
  ok "fresh install: exactly 1 low test message via pft-push, env mode 600, no digest line"
else bad "fresh install: rc=$RC mode=$mode lines=$(lines) out=$(tail -5 "$SB/out")"; fi
[ -x "$R/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py" ] && ! grep -q withheld "$SB/outbox" \
  && ok "fresh install: redactor installed for pft-push, test message not withheld" \
  || bad "redactor: $(ls -l "$R/usr/local/lib/pft-ntfyaudit" 2>&1) outbox: $(cat "$SB/outbox")"
grep -qx 'NTFY_TOPIC=test-only' "$R/etc/postfiat-monitor.env" && ok "env file carries the given topic" \
  || bad "topic: $(grep NTFY_TOPIC "$R/etc/postfiat-monitor.env")"
grep -q 'systemctl enable --now postfiat-monitor.timer' "$SB/calls" && ok "timer enabled (shim)" || bad "calls: $(cat "$SB/calls")"

# 2. re-run: existing pft-push and env kept, one more message (one per install, never a repeat on its own)
run
if [ "$RC" = 0 ] && [ "$(lines)" = 2 ] && grep -q 'Keeping existing .*pft-push' "$SB/out" \
   && grep -q "Keeping existing $R/etc/postfiat-monitor.env" "$SB/out"; then ok "re-run: keeps pft-push + env, 1 more message"
else bad "re-run: rc=$RC lines=$(lines) out=$(tail -5 "$SB/out")"; fi

# 3. send fails (installed pft-push exits 1): install still exit 0, WARN logged, nothing in the outbox
printf '#!/bin/sh\n[ "$1" = version ] && { echo 0-test; exit 0; }\nexit 1\n' > "$R/usr/local/bin/pft-push"
run
if [ "$RC" = 0 ] && [ "$(lines)" = 2 ] && grep -q 'WARN: test notification failed' "$SB/out"; then
  ok "pft-push send failure: WARN, install exit 0, no message"
else bad "send failure: rc=$RC lines=$(lines) out=$(tail -5 "$SB/out")"; fi

# 4. control: not root -> refused before anything is installed or sent
rm -f "$SB/outbox"
printf '#!/bin/bash\n[ "$1" = -u ] && { echo 1000; exit 0; }\nexec /usr/bin/id "$@"\n' > "$SB/bin/id"
run
[ "$RC" = 1 ] && [ "$(lines)" = 0 ] && grep -q 'Run as root' "$SB/out" && ok "control: non-root refused, no message" \
  || bad "non-root: rc=$RC lines=$(lines)"

echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
