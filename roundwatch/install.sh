#!/usr/bin/env bash
# Install / uninstall pft-roundwatch (ledger-close cadence monitor). Idempotent: a re-run with the same files changes
# nothing and leaves a running collector alone; a re-run with changed files restarts it once.
#   sudo ./install.sh [--container NAME]   script -> /usr/local/bin/pft-roundwatch, helpers ->
#       /usr/local/lib/pft-roundwatch/{roundwatch,wsclient}.py (root-owned), pft-roundwatch@.service, state dir
#       /var/lib/pft-roundwatch (0750), conf /etc/pft-roundwatch.env from pft-roundwatch.env.example if absent (never
#       overwritten). Starts pft-roundwatch@NAME.service and waits up to 90 s for a textfile with up 1 and a ledger.
#       NAME defaults to postfiatd (postfiatd-sentry on a sentry from ../sentry). No `docker exec` into the node.
#   sudo ./install.sh --uninstall [--container NAME] [--purge]   stops + disables the collector and removes its
#       textfile; --purge also removes its saved state. Shared files are removed once no instance or pull remains.
#   sudo ./install.sh --pull NAME   on the host that runs ../alerts: pft-roundwatch-pull@.service/.timer; needs
#       PULL_SSH in /etc/pft-roundwatch.env. Runs one pull through the unit (must succeed), then enables the timer.
#   sudo ./install.sh --pull NAME --uninstall   disables that timer and removes the pulled textfile
# pft-rulecheck: if /etc/pft-rulecheck.conf exists, the textfile age line (2m) and `require pft_roundwatch_NAME.prom`
# are appended once, only AFTER the first textfile exists (uninstall removes the require line).
# Alert rules: ../alerts/roundwatch.rules.yml, listed in ../alerts/prometheus.yml once both textfiles exist.
# Afterwards: pft-integrity accept, pft-schedaudit accept (new timer), pft-jobwatch inventory.
# Tests (tests/test_install.py) set PFT_RW_TEST=1 + PFT_RW_DESTDIR (path prefix) and stub systemctl/docker/journalctl.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
D="${PFT_RW_TEST:+${PFT_RW_DESTDIR:?}}"
SYSTEMCTL="${PFT_RW_SYSTEMCTL:-systemctl}"
JOURNALCTL="${PFT_RW_JOURNALCTL:-journalctl}"
DOCKER="${PFT_RW_DOCKER:-docker}"
WAIT_S="${PFT_RW_WAIT_S:-5}"
TEXTDIR=$D/var/lib/pft-exporter/textfile
STATEDIR=$D/var/lib/pft-roundwatch
LIBDIR=$D/usr/local/lib/pft-roundwatch
BIN=$D/usr/local/bin/pft-roundwatch
UNITDIR=$D/etc/systemd/system
CONF=$D/etc/pft-roundwatch.env
RC_CONF=$D/etc/pft-rulecheck.conf
OWN=(-o root -g root); UID0=0
if [ -n "${PFT_RW_TEST:-}" ]; then OWN=(); UID0="$(id -u)"; export PFT_RW_CONF="$CONF"; fi
RC_LINE="textfile pft_roundwatch_*.prom   2m   pft_roundwatch_write_timestamp_seconds"
name=postfiatd; uninstall=false; purge=false; pull=""
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ -n "${PFT_RW_TEST:-}" ] || [ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --container) name="${2:?}"; shift ;;
    --uninstall) uninstall=true ;;
    --purge) purge=true ;;
    --pull) pull="${2:?}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
valid() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || { echo "bad container name" >&2; exit 3; }; }
valid "$name"
[ -z "$pull" ] || valid "$pull"

changed=0
put() { # SRC DEST MODE: install root-owned only when the bytes or the mode differ
  local src="$1" dst="$2" mode="$3"
  if [ -f "$dst" ] && cmp -s "$src" "$dst" && [ "$(stat -c '%a %u' "$dst")" = "${mode#0} $UID0" ]; then
    log "unchanged $dst"
    return 0
  fi
  install "${OWN[@]}" -m "$mode" "$src" "$dst"
  changed=1
  log "installed $dst (sha256 $(sha256sum < "$dst" | cut -c1-64))"
}

rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}
rc_del() { # $1 = container: drop its require line (the shared textfile line stays while any instance remains)
  [ ! -f "$RC_CONF" ] || sed -i "/^require pft_roundwatch_$1\.prom\$/d" "$RC_CONF"
}

install_common() {
  command -v python3 >/dev/null || { echo "python3 missing" >&2; exit 3; }
  for t in nsenter setpriv; do command -v "$t" >/dev/null || { echo "$t missing" >&2; exit 3; }; done
  install -d "${OWN[@]}" -m 755 "$LIBDIR" "$(dirname "$BIN")" "$UNITDIR"
  put "$HERE/pft-roundwatch.sh" "$BIN" 0755
  put "$HERE/roundwatch.py" "$LIBDIR/roundwatch.py" 0644
  put "$HERE/wsclient.py" "$LIBDIR/wsclient.py" 0644
  install -d -m 755 "$TEXTDIR"
  install -d "${OWN[@]}" -m 750 "$STATEDIR"
  if [ ! -e "$CONF" ]; then
    install "${OWN[@]}" -m 644 "$HERE/pft-roundwatch.env.example" "$CONF"
    log "created $CONF from pft-roundwatch.env.example"
  fi
  [ "$(stat -c %u "$CONF")" = "$UID0" ] || { echo "$CONF is not root-owned" >&2; exit 3; }
}

remove_shared_if_unused() {
  local left
  left="$("$SYSTEMCTL" list-units --all --plain --no-legend 'pft-roundwatch@*.service' 'pft-roundwatch-pull@*.timer' \
    2>/dev/null | awk '$3 != "inactive" || $4 != "dead" {print $1}' | grep -c . || true)"
  if [ "$left" = 0 ]; then
    rm -f "$BIN" "$LIBDIR/roundwatch.py" "$LIBDIR/wsclient.py" "$UNITDIR/pft-roundwatch@.service" \
      "$UNITDIR/pft-roundwatch-pull@.service" "$UNITDIR/pft-roundwatch-pull@.timer"
    rmdir "$LIBDIR" 2>/dev/null || true
    [ ! -f "$RC_CONF" ] || sed -i "/^textfile pft_roundwatch_\*\.prom /d" "$RC_CONF"
    "$SYSTEMCTL" daemon-reload
    log "no instance left: removed $BIN, $LIBDIR and the units (kept $CONF and $STATEDIR)"
  else
    log "$left roundwatch unit(s) still present: shared files kept"
  fi
}

# ---------------------------------------------------------------- pull (validator: copy the peer's textfile)
if [ -n "$pull" ]; then
  if $uninstall; then
    "$SYSTEMCTL" disable --now "pft-roundwatch-pull@$pull.timer" 2>/dev/null || true
    rm -f "$TEXTDIR/pft_roundwatch_$pull.prom"; rc_del "$pull"
    log "disabled pft-roundwatch-pull@$pull.timer, removed the pulled textfile"
    remove_shared_if_unused
    exit 0
  fi
  install_common
  grep -q '^PULL_SSH=.' "$CONF" || { echo "no PULL_SSH= line in $CONF (see pft-roundwatch.env.example)" >&2; exit 3; }
  put "$HERE/systemd/pft-roundwatch-pull@.service" "$UNITDIR/pft-roundwatch-pull@.service" 0644
  put "$HERE/systemd/pft-roundwatch-pull@.timer" "$UNITDIR/pft-roundwatch-pull@.timer" 0644
  "$SYSTEMCTL" daemon-reload
  log "first pull (through the sandboxed unit):"
  "$SYSTEMCTL" start "pft-roundwatch-pull@$pull.service" || true
  if "$SYSTEMCTL" is-failed -q "pft-roundwatch-pull@$pull.service"; then
    log "ERROR: first pull failed"; "$JOURNALCTL" -u "pft-roundwatch-pull@$pull.service" -n 5 --no-pager --utc; exit 1
  fi
  f="$TEXTDIR/pft_roundwatch_$pull.prom"
  grep -E "^pft_roundwatch_(up|last_ledger_index|interval_seconds_count)\{" "$f"
  "$SYSTEMCTL" enable --now "pft-roundwatch-pull@$pull.timer"
  rc_add "$RC_LINE"
  rc_add "require pft_roundwatch_$pull.prom"
  log "enabled pft-roundwatch-pull@$pull.timer (every minute at :22)"
  exit 0
fi

# ---------------------------------------------------------------- collector
if $uninstall; then
  "$SYSTEMCTL" disable --now "pft-roundwatch@$name.service" 2>/dev/null || true
  rm -f "$TEXTDIR/pft_roundwatch_$name.prom"; rc_del "$name"
  if $purge; then rm -rf -- "${STATEDIR:?}/$name"; log "removed $STATEDIR/$name"; fi
  log "stopped and disabled pft-roundwatch@$name, removed its textfile"
  remove_shared_if_unused
  exit 0
fi
"$DOCKER" inspect -f '{{.State.Running}}' "$name" 2>/dev/null | grep -qx true || { echo "container $name not running" >&2; exit 3; }
install_common
put "$HERE/systemd/pft-roundwatch@.service" "$UNITDIR/pft-roundwatch@.service" 0644
"$SYSTEMCTL" daemon-reload
unit="pft-roundwatch@$name.service"
if "$SYSTEMCTL" is-active -q "$unit"; then
  if [ "$changed" = 1 ]; then "$SYSTEMCTL" restart "$unit"; log "restarted $unit (files changed)"; else log "$unit already running, files unchanged"; fi
fi
"$SYSTEMCTL" enable --now "$unit"
f="$TEXTDIR/pft_roundwatch_$name.prom"
log "waiting for $f with up 1 and a ledger (up to 90 s)"
ok=false
for _ in $(seq 1 18); do
  sleep "$WAIT_S"
  if grep -qx "pft_roundwatch_up{container=\"$name\"} 1" "$f" 2>/dev/null \
    && ! grep -qx "pft_roundwatch_last_ledger_index{container=\"$name\"} 0" "$f"; then ok=true; break; fi
done
$ok || { log "ERROR: no subscribed textfile after 90 s"; "$JOURNALCTL" -u "$unit" -n 8 --no-pager --utc; exit 1; }
"$BIN" validate "$f" "$name"
grep -E "^pft_roundwatch_(up|last_ledger_index|interval_seconds_count|reconnects_total)\{" "$f"
rc_add "$RC_LINE"
rc_add "require pft_roundwatch_$name.prom"
log "pft-roundwatch@$name running ($("$BIN" version))"
