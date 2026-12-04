#!/usr/bin/env bash
# Install pft-patch. On the host that runs `pft-patch run` (validator): sudo ./install.sh
# On every other patched host (sentry): sudo ./install.sh --host-only   (only the binary: run calls it over ssh)
# Uninstall (either role): sudo ./install.sh --uninstall   refuses (exit 3, nothing changed) while a run is pending
#   (/var/lib/pft-patch/run/resume.json exists); otherwise disables and removes pft-patch-resume.service and
#   /usr/local/sbin/pft-patch, then daemon-reload. Keeps /etc/pft-patch/hosts.conf and /var/lib/pft-patch/ (run records).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RESUME=/var/lib/pft-patch/run/resume.json
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
if [ "${1:-}" = --uninstall ]; then
  if [ -e "$RESUME" ]; then
    echo "refusing: $RESUME exists (a pft-patch run is pending); finish or abort it first. Nothing changed." >&2
    exit 3
  fi
  systemctl disable --now pft-patch-resume.service 2>/dev/null || true
  rm -f /etc/systemd/system/pft-patch-resume.service /usr/local/sbin/pft-patch
  systemctl daemon-reload
  echo "removed pft-patch-resume.service and /usr/local/sbin/pft-patch (kept /etc/pft-patch/hosts.conf and /var/lib/pft-patch/)"
  exit 0
fi
install -m 0755 "$HERE/pft-patch.sh" /usr/local/sbin/pft-patch
echo "installed /usr/local/sbin/pft-patch sha256 $(sha256sum /usr/local/sbin/pft-patch | cut -c1-64)"
[ "${1:-}" = --host-only ] && exit 0
install -d -m 0755 /etc/pft-patch /var/lib/pft-patch/run
[ -e /etc/pft-patch/hosts.conf ] || { install -m 0644 "$HERE/hosts.conf.example" /etc/pft-patch/hosts.conf; echo "wrote /etc/pft-patch/hosts.conf (edit it)"; }
install -m 0644 "$HERE/pft-patch-resume.service" /etc/systemd/system/pft-patch-resume.service
systemctl daemon-reload
systemctl enable pft-patch-resume.service
echo "enabled pft-patch-resume.service (runs only when /var/lib/pft-patch/run/resume.json exists)"
