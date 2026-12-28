#!/usr/bin/env bash
# Install / uninstall pft-netwatch: per-network-namespace kernel TCP counters (host + postfiatd container), every
# five minutes.
#   sudo ./install.sh [--host validator|sentry] [--containers NAMES]   collector -> /usr/local/lib/pft-netwatch/netwatch.py,
#       wrapper -> /usr/local/bin/pft-netwatch, pft-netwatch.service/.timer, conf /etc/pft-netwatch.env (0600 root,
#       HOST_LABEL + CONTAINERS set; default CONTAINERS: postfiatd on the validator, postfiatd-sentry on the sentry;
#       never overwritten otherwise). Runs one collection through the unit (must give up 1 and every configured
#       container's netns_up 1), then enables the timer.
#   sudo ./install.sh --pull NAME   on the host that runs ../alerts: pft-netwatch-pull@.service/.timer; needs PULL_SSH
#       in /etc/pft-netwatch.env. Runs one pull (must exit 0), then enables pft-netwatch-pull@NAME.timer.
#   sudo ./install.sh --uninstall | --pull NAME --uninstall   disable that timer, remove its textfile and rulecheck
#       require line, pft-jobwatch forget (keeps code, units and conf; see README "Uninstall" for a full removal)
# Alert rules: ../alerts/netwatch.rules.yml, listed in ../alerts/prometheus.yml.
# pft-rulecheck: if /etc/pft-rulecheck.conf exists, the textfile age line (15m) and `require pft_netwatch_NAME.prom`
# are appended once.
# Afterwards: pft-integrity accept, pft-schedaudit accept + collect, pft-jobwatch inventory (new timers).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEXTDIR=/var/lib/pft-exporter/textfile
LIBDIR=/usr/local/lib/pft-netwatch
CONF=/etc/pft-netwatch.env
RC_CONF=/etc/pft-rulecheck.conf
RC_LINE="textfile pft_netwatch_*.prom  15m   pft_netwatch_collect_timestamp_seconds"
host=""; uninstall=false; pull=""; containers=""
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host="${2:?}"; shift ;;
    --uninstall) uninstall=true ;;
    --pull) pull="${2:?}"; shift ;;
    --containers) containers="${2:?}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
valid() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "bad host name: $1" >&2; exit 3; }; }
rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}
rc_del() { [ ! -f "$RC_CONF" ] || sed -i "/^require pft_netwatch_$1\.prom\$/d" "$RC_CONF"; }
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
  install -m 644 "$HERE/netwatch.py" "$LIBDIR/netwatch.py"
  install -m 755 "$HERE/pft-netwatch.sh" /usr/local/bin/pft-netwatch
  log "installed $LIBDIR/netwatch.py (sha256 $(sha256sum < "$HERE/netwatch.py" | cut -c1-64))"
  log "installed /usr/local/bin/pft-netwatch (sha256 $(sha256sum < "$HERE/pft-netwatch.sh" | cut -c1-64))"
  mkdir -p "$TEXTDIR"; chmod 755 "$TEXTDIR"
  if [ ! -e "$CONF" ]; then
    [ -n "$host" ] || { echo "$CONF missing: give --host validator|sentry" >&2; exit 3; }
    if [ -z "$containers" ]; then
      case "$host" in
        validator) containers=postfiatd ;;
        sentry) containers=postfiatd-sentry ;;
        *) echo "give --containers NAMES (comma-separated docker names, or '' for host only)" >&2; exit 3 ;;
      esac
    fi
    if ! [[ "$containers" =~ ^[A-Za-z0-9][A-Za-z0-9_.,-]*$ ]]; then
      echo "bad --containers: $containers" >&2; exit 3
    fi
    sed -e "s/^HOST_LABEL=.*/HOST_LABEL=$host/" -e "s/^CONTAINERS=.*/CONTAINERS=$containers/" \
      "$HERE/pft-netwatch.env.example" > "$CONF.tmp" && chmod 600 "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
    log "created $CONF from pft-netwatch.env.example (HOST_LABEL=$host, CONTAINERS=$containers)"
  fi
  [ "$(stat -c %u "$CONF")" = 0 ] || { echo "$CONF is not root-owned" >&2; exit 3; }
}

if [ -n "$pull" ]; then
  valid "$pull"
  if $uninstall; then
    systemctl disable --now "pft-netwatch-pull@$pull.timer" 2>/dev/null || true
    rm -f "$TEXTDIR/pft_netwatch_$pull.prom"; rc_del "$pull"; jw_forget "pft-netwatch-pull@$pull.timer" || true
    log "disabled pft-netwatch-pull@$pull.timer, removed the pulled textfile"
    exit 0
  fi
  install_bin
  grep -q '^PULL_SSH=' "$CONF" || { echo "no PULL_SSH= line in $CONF (see pft-netwatch.env.example)" >&2; exit 3; }
  [ "$(conf_host)" != "$pull" ] || { echo "--pull $pull is this host's own label" >&2; exit 3; }
  install -m 644 "$HERE/systemd/pft-netwatch-pull@.service" "$HERE/systemd/pft-netwatch-pull@.timer" /etc/systemd/system/
  systemctl daemon-reload
  log "first pull (through the sandboxed unit):"
  first_run "pft-netwatch-pull@$pull.service"
  grep -E "^pft_netwatch_(up|collect_timestamp_seconds)\{" "$TEXTDIR/pft_netwatch_$pull.prom"
  systemctl enable --now "pft-netwatch-pull@$pull.timer"
  rc_add "$RC_LINE"; rc_add "require pft_netwatch_$pull.prom"
  log "enabled pft-netwatch-pull@$pull.timer (every five minutes at :55)"
  exit 0
fi
if $uninstall; then
  systemctl disable --now pft-netwatch.timer 2>/dev/null || true
  h=""; [ ! -f "$CONF" ] || h="$(conf_host)"
  if [ -n "$h" ]; then rm -f "$TEXTDIR/pft_netwatch_$h.prom"; rc_del "$h"; fi
  jw_forget pft-netwatch.timer || true
  log "disabled pft-netwatch.timer, removed the textfile (kept code, units and $CONF)"
  exit 0
fi
[ -n "$host" ] || { echo "give --host validator|sentry" >&2; exit 3; }
valid "$host"
command -v python3 >/dev/null || { echo "python3 missing" >&2; exit 3; }
install_bin
[ "$(conf_host)" = "$host" ] || { echo "$CONF has HOST_LABEL=$(conf_host), not $host" >&2; exit 3; }
install -m 644 "$HERE/systemd/pft-netwatch.service" "$HERE/systemd/pft-netwatch.timer" /etc/systemd/system/
systemctl daemon-reload
log "first collection (through the unit):"
first_run pft-netwatch.service
f="$TEXTDIR/pft_netwatch_$host.prom"
grep -E "^pft_netwatch_(up|read_errors|collect_timestamp_seconds)\{" "$f"
grep -qx "pft_netwatch_up{host=\"$host\"} 1" "$f" || { log "ERROR: up != 1"; exit 1; }
grep -E '^pft_netwatch_netns_up\{' "$f"
if grep -q '^pft_netwatch_netns_up{.*} 0$' "$f"; then log "ERROR: a configured namespace is not readable"; exit 1; fi
systemctl enable --now pft-netwatch.timer
rc_add "$RC_LINE"; rc_add "require pft_netwatch_$host.prom"
log "enabled pft-netwatch.timer (every five minutes at :25)"
log "remember: sudo pft-integrity accept --reason 'pft-netwatch installed'"
