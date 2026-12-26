#!/usr/bin/env bash
# Install / uninstall pft-silencewatch (+ 5-minute sandboxed loopback-only timer) on the host that runs ../alerts.
# Idempotent: a second run changes nothing.
#   sudo ./install.sh              silencewatch.py -> /usr/local/bin/pft-silencewatch, pft-silencewatch.service/.timer,
#       2 lines to /etc/pft-rulecheck.conf if pft-rulecheck is installed. Runs one audit through the sandboxed unit (exit 0 or 1 = findings is fine; exit 2 fails the install), shows
#       the textfile's up/active/findings lines, then enables pft-silencewatch.timer. Optional settings:
#       /etc/pft-silencewatch.env (see pft-silencewatch.env.example; never created here).
#   sudo ./install.sh --uninstall  disable + remove the timer, units, binary, textfile and rulecheck lines
#       (keeps /etc/pft-silencewatch.env)
# Alert rules: ../alerts/silencewatch.rules.yml, listed in ../alerts/prometheus.yml. rulecheck lines: see README.
# Afterwards: sudo pft-integrity accept --reason "<why>" (new binary + units).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEXT=/var/lib/pft-exporter/textfile/pft_silencewatch.prom
BIN=/usr/local/bin/pft-silencewatch
UNITS=(pft-silencewatch.service pft-silencewatch.timer)
RC_CONF=/etc/pft-rulecheck.conf
RC_LINES=('textfile pft_silencewatch.prom    15m  pft_silencewatch_collect_timestamp_seconds' 'require pft_silencewatch.prom')
uninstall=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --uninstall) uninstall=true ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done

if $uninstall; then
  systemctl disable --now pft-silencewatch.timer 2>/dev/null || true
  for u in "${UNITS[@]}"; do rm -f "/etc/systemd/system/$u"; done
  rm -f "$BIN" "$TEXT"
  [ ! -f "$RC_CONF" ] || sed -i '/pft_silencewatch/d' "$RC_CONF"
  systemctl daemon-reload
  log "uninstalled: timer disabled, units, $BIN, the textfile and rulecheck lines removed (kept /etc/pft-silencewatch.env if any)"
  exit 0
fi

for c in python3 systemctl; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 3; }; done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || { echo "python3 >= 3.10 needed" >&2; exit 3; }
[ -d "$(dirname "$TEXT")" ] || { echo "$(dirname "$TEXT") missing: install ../exporter first" >&2; exit 3; }

changed=false
put() { # SRC DST MODE: install only if the bytes or the mode differ, report either way
  if [ -f "$2" ] && cmp -s "$1" "$2" && [ "$(stat -c %a "$2")" = "$3" ]; then log "unchanged $2"; else
    install -D -m "$3" "$1" "$2"; log "installed $2 (sha256 $(sha256sum < "$1" | cut -c1-64))"; changed=true; fi
}
put "$HERE/silencewatch.py" "$BIN" 755
for u in "${UNITS[@]}"; do put "$HERE/systemd/$u" "/etc/systemd/system/$u" 644; done
if $changed; then systemctl daemon-reload; fi
if [ -f "$RC_CONF" ]; then
  for l in "${RC_LINES[@]}"; do grep -qxF "$l" "$RC_CONF" || { echo "$l" >> "$RC_CONF"; log "added to $RC_CONF: $l"; }; done
fi

log "audit through the sandboxed unit:"
t0="$(date -u +%s)"
systemctl start pft-silencewatch.service || true
journalctl -u pft-silencewatch.service --since "@$t0" --no-pager --utc -o cat | grep -v 'pam_limits\|pam_unix' || true
if systemctl is-failed -q pft-silencewatch.service; then log "ERROR: pft-silencewatch.service failed (exit 2: see above)"; exit 1; fi
grep -E '^pft_silencewatch_(up|active_silences|findings)\{' "$TEXT"
grep -qE '^pft_silencewatch_up\{[^}]*\} 1$' "$TEXT" || { log "ERROR: textfile does not report up 1"; exit 1; }
if systemctl is-enabled -q pft-silencewatch.timer && systemctl is-active -q pft-silencewatch.timer; then
  log "unchanged pft-silencewatch.timer (enabled, active)"
else
  systemctl enable --now pft-silencewatch.timer 2>&1 | sed 's/^/  /'; log "enabled pft-silencewatch.timer"
fi
log "done (changed: $changed)"
