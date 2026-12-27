#!/usr/bin/env bash
# Install / uninstall pft-diskio: block-device I/O counters (latency, utilization, queue depth) every minute.
#   sudo ./install.sh [--host validator|sentry] [--nodestore PATH]   collector -> /usr/local/lib/pft-diskio/diskio.py,
#       wrapper -> /usr/local/bin/pft-diskio, pft-diskio.service/.timer, conf /etc/pft-diskio.env (0600 root,
#       HOST_LABEL + NODESTORE_PATH set; default PATH: the validator's or the sentry's postfiatd data volume; never
#       overwritten otherwise). Runs one collection through the unit (must give up 1), then enables the timer.
#   sudo ./install.sh --pull NAME   on the host that runs ../alerts: pft-diskio-pull@.service/.timer; needs PULL_SSH
#       in /etc/pft-diskio.env. Runs one pull (must exit 0), then enables pft-diskio-pull@NAME.timer.
#   sudo ./install.sh --uninstall | --pull NAME --uninstall   disable that timer, remove its textfile and rulecheck
#       require line, pft-jobwatch forget (keeps code, units and conf; see README "Uninstall" for a full removal)
# Alert rules: ../alerts/diskio.rules.yml, listed in ../alerts/prometheus.yml.
# pft-rulecheck: if /etc/pft-rulecheck.conf exists, the textfile age line (5m) and `require pft_diskio_NAME.prom`
# are appended once.
# Afterwards: pft-integrity accept, pft-schedaudit accept + collect, pft-jobwatch inventory (new timers).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEXTDIR=/var/lib/pft-exporter/textfile
LIBDIR=/usr/local/lib/pft-diskio
CONF=/etc/pft-diskio.env
RC_CONF=/etc/pft-rulecheck.conf
RC_LINE="textfile pft_diskio_*.prom   5m    pft_diskio_collect_timestamp_seconds"
host=""; uninstall=false; pull=""; nodestore=""
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host="${2:?}"; shift ;;
    --uninstall) uninstall=true ;;
    --pull) pull="${2:?}"; shift ;;
    --nodestore) nodestore="${2:?}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
valid() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "bad host name: $1" >&2; exit 3; }; }
rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}
rc_del() { [ ! -f "$RC_CONF" ] || sed -i "/^require pft_diskio_$1\.prom\$/d" "$RC_CONF"; }
conf_host() { sed -n 's/^HOST_LABEL=//p' "$CONF" | tail -n 1; }
jw_forget() { # a disabled timer left in pft-jobwatch state raises PFTJobDisabled; drop it and re-collect
  command -v pft-jobwatch >/dev/null || return 0
  pft-jobwatch forget "$1" && pft-jobwatch collect && log "pft-jobwatch: forgot $1"
}
first_run() { # UNIT: start it once, show this run's journal, fail if the unit failed
  local t0; t0="$(date -u +%s)"
  systemctl start "$1" || true
  journalctl -u "$1" --since "@$t0" --no-pager --utc -o cat | grep -v 'pam_limits\|pam_unix' || true
  if systemctl is-failed -q "$1"; then log "ERROR: $1 failed"; exit 1; fi
}

install_bin() {
  install -d -m 755 "$LIBDIR"
  install -m 644 "$HERE/diskio.py" "$LIBDIR/diskio.py"
  install -m 755 "$HERE/pft-diskio.sh" /usr/local/bin/pft-diskio
  log "installed $LIBDIR/diskio.py (sha256 $(sha256sum < "$HERE/diskio.py" | cut -c1-64))"
  log "installed /usr/local/bin/pft-diskio (sha256 $(sha256sum < "$HERE/pft-diskio.sh" | cut -c1-64))"
  mkdir -p "$TEXTDIR"; chmod 755 "$TEXTDIR"
  if [ ! -e "$CONF" ]; then
    [ -n "$host" ] || { echo "$CONF missing: give --host validator|sentry" >&2; exit 3; }
    if [ -z "$nodestore" ]; then
      case "$host" in
        validator) nodestore=/var/lib/docker/volumes/postfiatd_postfiatd-data/_data ;;
        sentry) nodestore=/var/lib/docker/volumes/pft-sentry-data/_data ;;
        *) echo "give --nodestore PATH (the postfiatd database folder on this host)" >&2; exit 3 ;;
      esac
    fi
    if ! [[ "$nodestore" =~ ^/[A-Za-z0-9._/-]+$ ]] || [ ! -d "$nodestore" ]; then
      echo "nodestore folder not found: $nodestore" >&2; exit 3
    fi
    sed -e "s/^HOST_LABEL=.*/HOST_LABEL=$host/" -e "s|^NODESTORE_PATH=.*|NODESTORE_PATH=$nodestore|" \
      "$HERE/pft-diskio.env.example" > "$CONF.tmp" && chmod 600 "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
    log "created $CONF from pft-diskio.env.example (HOST_LABEL=$host, NODESTORE_PATH=$nodestore)"
  fi
  [ "$(stat -c %u "$CONF")" = 0 ] || { echo "$CONF is not root-owned" >&2; exit 3; }
}

if [ -n "$pull" ]; then
  valid "$pull"
  if $uninstall; then
    systemctl disable --now "pft-diskio-pull@$pull.timer" 2>/dev/null || true
    rm -f "$TEXTDIR/pft_diskio_$pull.prom"; rc_del "$pull"; jw_forget "pft-diskio-pull@$pull.timer" || true
    log "disabled pft-diskio-pull@$pull.timer, removed the pulled textfile"
    exit 0
  fi
  install_bin
  grep -q '^PULL_SSH=' "$CONF" || { echo "no PULL_SSH= line in $CONF (see pft-diskio.env.example)" >&2; exit 3; }
  [ "$(conf_host)" != "$pull" ] || { echo "--pull $pull is this host's own label" >&2; exit 3; }
  install -m 644 "$HERE/systemd/pft-diskio-pull@.service" "$HERE/systemd/pft-diskio-pull@.timer" /etc/systemd/system/
  systemctl daemon-reload
  log "first pull (through the sandboxed unit):"
  first_run "pft-diskio-pull@$pull.service"
  grep -E "^pft_diskio_(up|collect_timestamp_seconds)\{" "$TEXTDIR/pft_diskio_$pull.prom"
  systemctl enable --now "pft-diskio-pull@$pull.timer"
  rc_add "$RC_LINE"; rc_add "require pft_diskio_$pull.prom"
  log "enabled pft-diskio-pull@$pull.timer (every minute at :45)"
  exit 0
fi
if $uninstall; then
  systemctl disable --now pft-diskio.timer 2>/dev/null || true
  h=""; [ ! -f "$CONF" ] || h="$(conf_host)"
  if [ -n "$h" ]; then rm -f "$TEXTDIR/pft_diskio_$h.prom"; rc_del "$h"; fi
  jw_forget pft-diskio.timer || true
  log "disabled pft-diskio.timer, removed the textfile (kept code, units and $CONF)"
  exit 0
fi
[ -n "$host" ] || { echo "give --host validator|sentry" >&2; exit 3; }
valid "$host"
command -v python3 >/dev/null || { echo "python3 missing" >&2; exit 3; }
install_bin
[ "$(conf_host)" = "$host" ] || { echo "$CONF has HOST_LABEL=$(conf_host), not $host" >&2; exit 3; }
install -m 644 "$HERE/systemd/pft-diskio.service" "$HERE/systemd/pft-diskio.timer" /etc/systemd/system/
systemctl daemon-reload
log "first collection (through the unit):"
first_run pft-diskio.service
f="$TEXTDIR/pft_diskio_$host.prom"
grep -E "^pft_diskio_(up|read_errors|collect_timestamp_seconds)\{" "$f"
grep -qx "pft_diskio_up{host=\"$host\"} 1" "$f" || { log "ERROR: up != 1"; exit 1; }
grep -q '^pft_diskio_device_info{.*role="nodestore"' "$f" || { log "ERROR: no nodestore device"; exit 1; }
grep -E '^pft_diskio_device_info\{' "$f"
systemctl enable --now pft-diskio.timer
rc_add "$RC_LINE"; rc_add "require pft_diskio_$host.prom"
log "enabled pft-diskio.timer (every minute at :20)"
log "remember: sudo pft-integrity accept --reason 'pft-diskio installed'"
