#!/usr/bin/env bash
# Install / uninstall pft-rollbackgc: the read-only rollback-copy inventory and its 15-minute textfile.
#   sudo ./install.sh --host validator|sentry   script -> /usr/local/bin/pft-rollbackgc, helper ->
#       /usr/local/lib/pft-rollbackgc/pft_rollbackgc.py, pft-rollbackgc-collect.service/.timer, conf
#       /etc/pft-rollbackgc.env (0644, HOST + CONTAINERS set). Runs one collection through the sandboxed unit (must
#       give up 1), then enables the timer. Removes nothing: retiring copies is the manual `pft-rollbackgc retire`.
#   sudo ./install.sh --uninstall   disables the timer, removes the .prom file and its rulecheck require line,
#       pft-jobwatch forget (keeps code, units and conf; `sudo rm` them by hand for a full removal, see README)
#   sudo ./install.sh --pull NAME   on the host that runs ../alerts: pft-rollbackgc-pull@.service/.timer; needs
#       PULL_SSH in /etc/pft-rollbackgc.env. Runs one pull (must exit 0), then enables pft-rollbackgc-pull@NAME.timer.
#   sudo ./install.sh --pull NAME --uninstall   disables that timer and removes the pulled textfile
# Conf: /etc/pft-rollbackgc.env from pft-rollbackgc.env.example if absent; never overwritten (HOST must match --host).
# Alert rule: ../alerts/rollbackgc.rules.yml, listed in ../alerts/prometheus.yml.
# pft-rulecheck: if /etc/pft-rulecheck.conf exists, the textfile age line (45m) and `require pft_rollbackgc_NAME.prom`
# are appended once (uninstall removes the require line).
# Afterwards: pft-integrity accept, pft-schedaudit accept + collect, pft-jobwatch inventory (new timers).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEXTDIR=/var/lib/pft-exporter/textfile
LIBDIR=/usr/local/lib/pft-rollbackgc
CONF=/etc/pft-rollbackgc.env
RC_CONF=/etc/pft-rulecheck.conf
RC_LINE="textfile pft_rollbackgc_*.prom   45m   pft_rollbackgc_report_timestamp_seconds"
host=""; uninstall=false; pull=""
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host="${2:?}"; shift ;;
    --uninstall) uninstall=true ;;
    --pull) pull="${2:?}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
valid() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "bad host name: $1" >&2; exit 3; }; }
rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}
rc_del() { [ ! -f "$RC_CONF" ] || sed -i "/^require pft_rollbackgc_$1\.prom\$/d" "$RC_CONF"; }
conf_host() { sed -n 's/^HOST=//p' "$CONF" | tail -n 1; }
jw_forget() { # a disabled timer left in pft-jobwatch state raises PFTJobDisabled; drop it and re-collect
  command -v pft-jobwatch >/dev/null || return 0
  pft-jobwatch forget "$1" && pft-jobwatch collect && log "pft-jobwatch: forgot $1"
}

install_bin() {
  install -m 755 "$HERE/pft-rollbackgc.sh" /usr/local/bin/pft-rollbackgc
  install -d -m 755 "$LIBDIR"
  install -m 644 "$HERE/pft_rollbackgc.py" "$LIBDIR/pft_rollbackgc.py"
  log "installed /usr/local/bin/pft-rollbackgc (sha256 $(sha256sum < "$HERE/pft-rollbackgc.sh" | cut -c1-64))"
  log "installed $LIBDIR/pft_rollbackgc.py (sha256 $(sha256sum < "$HERE/pft_rollbackgc.py" | cut -c1-64))"
  mkdir -p "$TEXTDIR"; chmod 755 "$TEXTDIR"
  if [ ! -e "$CONF" ]; then
    [ -n "$host" ] || { echo "$CONF missing: give --host validator|sentry" >&2; exit 3; }
    c=postfiatd; [ "$host" != sentry ] || c=postfiatd-sentry
    sed -e "s/^HOST=.*/HOST=$host/" -e "s/^CONTAINERS=.*/CONTAINERS=$c/" "$HERE/pft-rollbackgc.env.example" > "$CONF.tmp" \
      && chmod 644 "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
    log "created $CONF from pft-rollbackgc.env.example (HOST=$host CONTAINERS=$c)"
  fi
  [ "$(stat -c %u "$CONF")" = 0 ] || { echo "$CONF is not root-owned" >&2; exit 3; }
  python3 -I "$LIBDIR/pft_rollbackgc.py" --conf "$CONF" metrics >/dev/null || { echo "$CONF refused or docker unreadable" >&2; exit 3; }
}

if [ -n "$pull" ]; then
  valid "$pull"
  if $uninstall; then
    systemctl disable --now "pft-rollbackgc-pull@$pull.timer" 2>/dev/null || true
    rm -f "$TEXTDIR/pft_rollbackgc_$pull.prom"; rc_del "$pull"; jw_forget "pft-rollbackgc-pull@$pull.timer" || true
    log "disabled pft-rollbackgc-pull@$pull.timer, removed the pulled textfile"
    exit 0
  fi
  install_bin
  c="$(sed -n 's/^PULL_SSH=//p' "$CONF")"
  [ -n "$c" ] || { echo "no PULL_SSH= line in $CONF (see pft-rollbackgc.env.example)" >&2; exit 3; }
  install -m 644 "$HERE/systemd/pft-rollbackgc-pull@.service" "$HERE/systemd/pft-rollbackgc-pull@.timer" /etc/systemd/system/
  systemctl daemon-reload
  log "first pull (through the sandboxed unit):"
  systemctl start "pft-rollbackgc-pull@$pull.service" || true
  if systemctl is-failed -q "pft-rollbackgc-pull@$pull.service"; then
    log "ERROR: first pull failed"; journalctl -u "pft-rollbackgc-pull@$pull.service" -n 5 --no-pager --utc; exit 1
  fi
  grep -E "^pft_rollbackgc_(up|report_timestamp_seconds)\{" "$TEXTDIR/pft_rollbackgc_$pull.prom"
  systemctl enable --now "pft-rollbackgc-pull@$pull.timer"
  rc_add "$RC_LINE"; rc_add "require pft_rollbackgc_$pull.prom"
  log "enabled pft-rollbackgc-pull@$pull.timer (every 15 minutes at :08:30)"
  exit 0
fi
if $uninstall; then
  systemctl disable --now pft-rollbackgc-collect.timer 2>/dev/null || true
  h=""; [ ! -f "$CONF" ] || h="$(conf_host)"
  if [ -n "$h" ]; then rm -f "$TEXTDIR/pft_rollbackgc_$h.prom"; rc_del "$h"; fi
  jw_forget pft-rollbackgc-collect.timer || true
  log "disabled pft-rollbackgc-collect.timer, removed the textfile (kept code, units and $CONF)"
  exit 0
fi
[ -n "$host" ] || { echo "give --host validator|sentry" >&2; exit 3; }
valid "$host"
for c in python3 docker; do command -v "$c" >/dev/null || { echo "$c missing" >&2; exit 3; }; done

install_bin
[ "$(conf_host)" = "$host" ] || { echo "$CONF has HOST=$(conf_host), not $host" >&2; exit 3; }
install -m 644 "$HERE/systemd/pft-rollbackgc-collect.service" "$HERE/systemd/pft-rollbackgc-collect.timer" /etc/systemd/system/
systemctl daemon-reload
log "first collection (through the sandboxed unit):"
systemctl start pft-rollbackgc-collect.service || true
if systemctl is-failed -q pft-rollbackgc-collect.service; then
  log "ERROR: first collection failed"; journalctl -u pft-rollbackgc-collect.service -n 5 --no-pager --utc; exit 1
fi
f="$TEXTDIR/pft_rollbackgc_$host.prom"
grep -E "^pft_rollbackgc_(up|copies|eligible_copies|unsafe_copies)\{" "$f"
grep -qx "pft_rollbackgc_up{host=\"$host\"} 1" "$f" || { log "ERROR: up != 1"; exit 1; }
systemctl enable --now pft-rollbackgc-collect.timer
log "enabled pft-rollbackgc-collect.timer (every 15 minutes at :07:30)"
rc_add "$RC_LINE"; rc_add "require pft_rollbackgc_$host.prom"
