#!/usr/bin/env bash
# Install / uninstall pft-memtrend (anon-memory forecast) on the host that runs ../alerts (the validator: its
# Prometheus already holds both containers' pft_resources_* series, the sentry's via pft-resources-pull).
# Idempotent: a re-run with the same files changes nothing.
#   sudo ./install.sh              pft-memtrend.py -> /usr/local/bin/pft-memtrend (root-owned 0755),
#       pft-memtrend.service/.timer -> /etc/systemd/system. Runs the service ONCE through its sandbox (must succeed;
#       the textfile must say up 1 and a state for each container), then enables the 15-minute timer. Read-only
#       towards the nodes: one loopback Prometheus API read per run, no docker call, nothing touches postfiatd.
#   sudo ./install.sh --uninstall  disables the timer, removes the binary, units and the textfile.
# pft-rulecheck: if /etc/pft-rulecheck.conf exists, the textfile age line (45m = 3 runs) and
# `require pft_memtrend.prom` are added once AFTER the first textfile exists (uninstall removes both).
# Alert rules: ../alerts/memtrend.rules.yml, listed in ../alerts/prometheus.yml only after this install has
# written the first textfile (then reload Prometheus). Afterwards: pft-integrity accept, pft-schedaudit accept
# (new timer), pft-jobwatch inventory.
# Tests (tests/test_install.py) set PFT_MT_TEST=1 + PFT_MT_DESTDIR (path prefix) and stub systemctl/journalctl.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
D="${PFT_MT_TEST:+${PFT_MT_DESTDIR:?}}"
SYSTEMCTL="${PFT_MT_SYSTEMCTL:-systemctl}"
JOURNALCTL="${PFT_MT_JOURNALCTL:-journalctl}"
TEXTDIR=$D/var/lib/pft-exporter/textfile
TEXTFILE=$TEXTDIR/pft_memtrend.prom
BIN=$D/usr/local/bin/pft-memtrend
UNITDIR=$D/etc/systemd/system
RC_CONF=$D/etc/pft-rulecheck.conf
RC_LINES=("textfile pft_memtrend.prom      45m  pft_memtrend_write_timestamp_seconds" "require pft_memtrend.prom")
OWN=(-o root -g root); UID0=0
if [ -n "${PFT_MT_TEST:-}" ]; then OWN=(); UID0="$(id -u)"; fi
uninstall=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ -n "${PFT_MT_TEST:-}" ] || [ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
for a in "$@"; do
  case "$a" in
    --uninstall) uninstall=true ;;
    *) echo "unknown argument: $a" >&2; exit 3 ;;
  esac
done

if $uninstall; then
  "$SYSTEMCTL" disable --now pft-memtrend.timer 2>/dev/null || true
  rm -f "$BIN" "$UNITDIR/pft-memtrend.service" "$UNITDIR/pft-memtrend.timer" "$TEXTFILE"
  if [ -f "$RC_CONF" ]; then
    for l in "${RC_LINES[@]}"; do
      grep -vxF "$l" "$RC_CONF" > "$RC_CONF.tmp" || true
      cat "$RC_CONF.tmp" > "$RC_CONF"; rm -f "$RC_CONF.tmp"
    done
  fi
  "$SYSTEMCTL" daemon-reload
  log "pft-memtrend removed (binary, units, textfile, rulecheck lines); remove memtrend.rules.yml from prometheus.yml"
  exit 0
fi

command -v python3 >/dev/null || { echo "python3 missing" >&2; exit 3; }
[ -d "$TEXTDIR" ] || { echo "$TEXTDIR missing: install ../exporter first" >&2; exit 3; }
put() { # SRC DEST MODE: install root-owned only when the bytes or the mode differ
  local src="$1" dst="$2" mode="$3"
  if [ -f "$dst" ] && cmp -s "$src" "$dst" && [ "$(stat -c '%a %u' "$dst")" = "${mode#0} $UID0" ]; then
    log "unchanged $dst"
    return 0
  fi
  install "${OWN[@]}" -m "$mode" "$src" "$dst"
  log "installed $dst (sha256 $(sha256sum < "$dst" | cut -c1-64))"
}
install -d "${OWN[@]}" -m 755 "$(dirname "$BIN")" "$UNITDIR"
put "$HERE/pft-memtrend.py" "$BIN" 0755
put "$HERE/systemd/pft-memtrend.service" "$UNITDIR/pft-memtrend.service" 0644
put "$HERE/systemd/pft-memtrend.timer" "$UNITDIR/pft-memtrend.timer" 0644
"$SYSTEMCTL" daemon-reload
log "first run (through the sandboxed unit):"
"$SYSTEMCTL" start pft-memtrend.service || true
if [ "$("$SYSTEMCTL" show -p Result --value pft-memtrend.service)" != success ]; then
  log "ERROR: first run failed"; "$JOURNALCTL" -u pft-memtrend.service -n 8 --no-pager --utc; exit 1
fi
grep -qx 'pft_memtrend_up 1' "$TEXTFILE" || { log "ERROR: $TEXTFILE does not say up 1"; exit 1; }
grep -E '^pft_memtrend_(up|hours_to_limit)|^pft_memtrend_state.* 1$' "$TEXTFILE"
"$SYSTEMCTL" enable --now pft-memtrend.timer
if [ -f "$RC_CONF" ]; then
  for l in "${RC_LINES[@]}"; do
    grep -qxF "$l" "$RC_CONF" || { echo "$l" >> "$RC_CONF"; log "added to $RC_CONF: $l"; }
  done
fi
log "pft-memtrend.timer enabled ($("$BIN" version)); next: list memtrend.rules.yml in ../alerts/prometheus.yml, reload"
