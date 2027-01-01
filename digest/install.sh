#!/usr/bin/env bash
# Install / uninstall pft-digest: ONE daily low-priority ntfy message for everything that may not page (quiet-alerts).
#   sudo ./install.sh              on the host that runs ../alerts: pft_digest.py -> /usr/local/bin/pft-digest,
#       pft-digest.service/.timer (07:00 UTC, Persistent=false: installing sends nothing), one `pft-digest send
#       --dry-run` (printed, nothing sent, no stamp), then enables pft-digest.timer and DISABLES the three per-add-on
#       digest timers it replaces (pft-authwatch-, pft-valwatch-, pft-upstreamwatch-digest.timer; their unit files
#       stay, so an uninstall can bring them back).
#       Acknowledgements: /etc/pft-digest/page-set.txt is refreshed from ../quiet-alerts/page-set.txt on every install;
#       /etc/pft-digest/ack.tsv is created from ack.tsv.example only if absent (an existing file is never touched),
#       then `pft-digest ack check` and `pft-digest metrics` (textfile pft_digest_ack.prom) run once; if
#       /etc/pft-rulecheck.conf exists, its textfile age line (26h: written by the daily send) and
#       `require pft_digest_ack.prom` are appended once.
#   sudo ./install.sh --uninstall  disables pft-digest.timer and removes the ack textfile and its rulecheck require
#       line (keeps the stamp in
#       /var/lib/pft-digest and /etc/pft-digest). It does not
#       re-enable the old timers: run `sudo LEGACY_DIGEST=1 ./install.sh --digest` in ../valwatch and ../upstreamwatch
#       and `sudo LEGACY_DIGEST=1 ./install.sh --pull --host sentry` in ../authwatch for that.
# NTFY_ENV: /etc/postfiat-monitor.env (root 600), as the add-on digests.
# Afterwards (the install runner does it): pft-integrity accept, pft-schedaudit accept + collect, pft-jobwatch
# inventory, pft-fleet sync (manifest rows), as for every add-on with a timer.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OLD_TIMERS=(pft-authwatch-digest.timer pft-valwatch-digest.timer pft-upstreamwatch-digest.timer)
TEXTFILE_DIR=/var/lib/pft-exporter/textfile
RC_CONF=/etc/pft-rulecheck.conf
RC_LINES=("textfile pft_digest_ack.prom     26h   pft_digest_ack_last_check_timestamp_seconds" "require pft_digest_ack.prom")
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
  rm -f "$TEXTFILE_DIR/pft_digest_ack.prom"
  [ ! -f "$RC_CONF" ] || sed -i '/^require pft_digest_ack\.prom$/d' "$RC_CONF"
  log "disabled pft-digest.timer, removed $TEXTFILE_DIR/pft_digest_ack.prom (old per-add-on digest timers NOT re-enabled; see the header)"
  exit 0
fi

install -m 755 "$HERE/pft_digest.py" /usr/local/bin/pft-digest
log "installed /usr/local/bin/pft-digest (sha256 $(sha256sum < "$HERE/pft_digest.py" | cut -c1-64))"
install -m 644 "$HERE/systemd/pft-digest.service" "$HERE/systemd/pft-digest.timer" /etc/systemd/system/
install -d -m 755 /var/lib/pft-digest
install -d -m 755 /etc/pft-digest
install -m 644 "$HERE/../quiet-alerts/page-set.txt" /etc/pft-digest/page-set.txt
log "installed /etc/pft-digest/page-set.txt ($(grep -cv '^#' /etc/pft-digest/page-set.txt) page alertnames, never acknowledgeable)"
if [ -e /etc/pft-digest/ack.tsv ] || [ -L /etc/pft-digest/ack.tsv ]; then
  log "kept existing /etc/pft-digest/ack.tsv"
else
  install -m 644 "$HERE/ack.tsv.example" /etc/pft-digest/ack.tsv
  log "created /etc/pft-digest/ack.tsv from ack.tsv.example (no entries)"
fi
systemctl daemon-reload
log "digest dry run (nothing sent, no stamp):"
rc=0; /usr/local/bin/pft-digest send --dry-run | sed 's/^/  /' || rc=$?
[ "$rc" -eq 0 ] || log "WARN: dry run exit $rc (a section is UNAVAILABLE; see above)"
rc=0; /usr/local/bin/pft-digest ack check | sed 's/^/  /' || rc=$?
[ "$rc" -eq 0 ] || log "WARN: /etc/pft-digest/ack.tsv is INVALID: no acknowledgement is applied until it is fixed"
if [ -d "$TEXTFILE_DIR" ]; then
  /usr/local/bin/pft-digest metrics | sed 's/^/  /'
  if [ -f "$RC_CONF" ]; then
    for l in "${RC_LINES[@]}"; do
      grep -qxF "$l" "$RC_CONF" || { echo "$l" >> "$RC_CONF"; log "added to $RC_CONF: $l"; }
    done
  fi
else
  log "WARN: $TEXTFILE_DIR missing (../alerts exporter not installed): no ack metrics"
fi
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
