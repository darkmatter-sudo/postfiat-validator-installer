#!/usr/bin/env bash
# Install / uninstall pft-digest: ONE daily low-priority ntfy message for everything that may not page (quiet-alerts).
#   sudo ./install.sh              on the host that runs ../alerts: pft_digest.py -> /usr/local/bin/pft-digest,
#       pft-digest.service/.timer (07:00 UTC, Persistent=false: installing sends nothing), one `pft-digest send
#       --dry-run` (printed, nothing sent, no stamp), then enables pft-digest.timer and DISABLES the three per-add-on
#       digest timers it replaces (pft-authwatch-, pft-valwatch-, pft-upstreamwatch-digest.timer; their unit files
#       stay, so an uninstall can bring them back).
#   sudo ./install.sh --uninstall  disables pft-digest.timer (keeps the stamp in /var/lib/pft-digest). It does not
#       re-enable the old timers: run `sudo LEGACY_DIGEST=1 ./install.sh --digest` in ../valwatch and ../upstreamwatch
#       and `sudo LEGACY_DIGEST=1 ./install.sh --pull --host sentry` in ../authwatch for that.
# NTFY_ENV: /etc/postfiat-monitor.env (root 600), as the add-on digests.
# Afterwards (the install runner does it): pft-integrity accept, pft-schedaudit accept + collect, pft-jobwatch
# inventory, pft-fleet sync (manifest rows), as for every add-on with a timer.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OLD_TIMERS=(pft-authwatch-digest.timer pft-valwatch-digest.timer pft-upstreamwatch-digest.timer)
uninstall=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
for t in python3 systemctl install sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
while [ $# -gt 0 ]; do
  case "$1" in
    --uninstall) uninstall=true ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done

if $uninstall; then
  systemctl disable --now pft-digest.timer 2>/dev/null || true
  log "disabled pft-digest.timer (old per-add-on digest timers NOT re-enabled; see the header)"
  exit 0
fi

install -m 755 "$HERE/pft_digest.py" /usr/local/bin/pft-digest
log "installed /usr/local/bin/pft-digest (sha256 $(sha256sum < "$HERE/pft_digest.py" | cut -c1-64))"
install -m 644 "$HERE/systemd/pft-digest.service" "$HERE/systemd/pft-digest.timer" /etc/systemd/system/
install -d -m 755 /var/lib/pft-digest
systemctl daemon-reload
log "digest dry run (nothing sent, no stamp):"
rc=0; /usr/local/bin/pft-digest send --dry-run | sed 's/^/  /' || rc=$?
[ "$rc" -eq 0 ] || log "WARN: dry run exit $rc (a section is UNAVAILABLE; see above)"
systemctl enable --now pft-digest.timer 2>&1 | sed 's/^/  /'
log "enabled pft-digest.timer (07:00 UTC; next $(TZ=UTC systemctl show pft-digest.timer -p NextElapseUSecRealtime --value))"
for t in "${OLD_TIMERS[@]}"; do
  if systemctl cat "$t" >/dev/null 2>&1; then
    systemctl disable --now "$t" 2>&1 | sed 's/^/  /'
    log "disabled $t (replaced by pft-digest): $(systemctl is-enabled "$t" 2>/dev/null || true)/$(systemctl is-active "$t" 2>/dev/null || true)"
  else
    log "$t not installed"
  fi
done
