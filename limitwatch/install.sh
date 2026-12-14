#!/usr/bin/env bash
# Install / uninstall pft-limitwatch (read-only TCP 2559 rate-limit counters, every 5 min). Installing changes NO
# firewall rule.
#   sudo ./install.sh --role validator|sentry   pft-limitwatch.sh -> /usr/local/bin/pft-limitwatch,
#       limitwatch_lib.py -> /usr/local/lib/pft-limitwatch/, pft-limitwatch.service/.timer, HOST_LABEL=ROLE in
#       /etc/pft-limitwatch.env, the unitguard sandbox drop-in (../unitguard/profiles/pft-limitwatch.service.conf,
#       applied with its functional check, rolled back if it fails), `textfile pft_limitwatch_*.prom 20m
#       pft_limitwatch_last_run_timestamp_seconds` + `require pft_limitwatch_ROLE.prom` in /etc/pft-rulecheck.conf
#       when pft-rulecheck is installed, one collector run through the sandboxed unit (up 1 on both families),
#       then enables the timer.
#   sudo ./install.sh --pull     on the host that runs ../alerts (after the line above): pft-limitwatch-pull.service/
#       .timer (every 5 min, 2 min after the peer's collector), its unitguard drop-in and `require
#       pft_limitwatch_PEER.prom`. Needs PULL_SSH (and PEER_LABEL, default sentry) in /etc/pft-limitwatch.env.
#   sudo ./install.sh --uninstall   disables and removes the timers/units and their unitguard drop-ins, the script,
#       the library, this host's textfile(s), the state dir and the pft_limitwatch lines in /etc/pft-rulecheck.conf
#       (keeps /etc/pft-limitwatch.env). The alert rules stay in ../alerts (remove the limitwatch.rules.yml line from
#       ../alerts/prometheus.yml and HUP pft-prometheus to drop them).
# Afterwards: sudo pft-integrity accept --reason "<why>" (new binary + units + drop-ins), pft-jobwatch inventory.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UG="$HERE/../unitguard/pft-unitguard.sh"
TEXTDIR=/var/lib/pft-exporter/textfile
CONF=/etc/pft-limitwatch.env
LIBDIR=/usr/local/lib/pft-limitwatch
RC_CONF=/etc/pft-rulecheck.conf
RC_LINE='textfile pft_limitwatch_*.prom   20m   pft_limitwatch_last_run_timestamp_seconds'
role=""; uninstall=false; pull=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --role) role="${2:?}"; shift ;;
    --uninstall) uninstall=true ;;
    --pull) pull=true ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
conf_get() { [ -f "$CONF" ] || return 0; sed -n "s/^$1=//p" "$CONF" | tail -1 | tr -d '"'; }
host="$(conf_get HOST_LABEL)"; host="${host:-${role:-validator}}"

rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}

guard() { # UNIT: apply the unitguard drop-in (runs the unit + the profile's check; rolls back on failure)
  PROFILE_DIR="$HERE/../unitguard/profiles" bash "$UG" apply "$1" || { log "ERROR: unitguard apply $1 failed (rolled back)"; exit 1; }
}

if $uninstall; then
  for u in pft-limitwatch-pull pft-limitwatch; do
    systemctl disable --now "$u.timer" 2>/dev/null || true
    PROFILE_DIR="$HERE/../unitguard/profiles" bash "$UG" rollback "$u.service" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$u.service" "/etc/systemd/system/$u.timer"
  done
  systemctl daemon-reload
  peer="$(conf_get PEER_LABEL)"
  rm -f "$TEXTDIR/pft_limitwatch_$host.prom" /usr/local/bin/pft-limitwatch
  [ -z "$(conf_get PULL_SSH)" ] || rm -f "$TEXTDIR/pft_limitwatch_${peer:-sentry}.prom"
  rm -rf "$LIBDIR" /var/lib/pft-limitwatch
  [ ! -f "$RC_CONF" ] || sed -i '/pft_limitwatch_/d' "$RC_CONF"
  log "removed pft-limitwatch (units, drop-ins, script, $LIBDIR, textfile(s), state, rulecheck lines); kept $CONF"
  exit 0
fi

if $pull; then
  peer="$(conf_get PEER_LABEL)"; peer="${peer:-sentry}"
  if ! { [ -f "$CONF" ] && [ "$(stat -c %u "$CONF")" = 0 ] && grep -q '^PULL_SSH=' "$CONF"; }; then
    echo "$CONF missing, not root-owned or without PULL_SSH (see pft-limitwatch.env.example)" >&2; exit 3
  fi
  [ -x /usr/local/bin/pft-limitwatch ] || { echo "run ./install.sh --role ... first" >&2; exit 3; }
  install -m 644 "$HERE/systemd/pft-limitwatch-pull.service" "$HERE/systemd/pft-limitwatch-pull.timer" /etc/systemd/system/
  systemctl daemon-reload
  log "pull through the unitguard-sandboxed pull unit:"
  guard pft-limitwatch-pull.service
  grep -E "^pft_limitwatch_(up|layer_ok)\{" "$TEXTDIR/pft_limitwatch_$peer.prom"
  rc_add "require pft_limitwatch_$peer.prom"
  systemctl enable --now pft-limitwatch-pull.timer
  log "pft-limitwatch-pull.timer copies pft_limitwatch_$peer.prom every 5 min (*:02/5:30 UTC)"
  exit 0
fi

[[ "$role" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || { echo "--role validator|sentry is required" >&2; exit 3; }
for c in python3 iptables-save ip6tables-save timeout systemd-analyze; do
  command -v "$c" >/dev/null || { echo "$c is required" >&2; exit 3; }
done
[ -f "$UG" ] || { echo "missing $UG (run from a full checkout)" >&2; exit 3; }
install -m 755 "$HERE/pft-limitwatch.sh" /usr/local/bin/pft-limitwatch
install -d -m 755 "$LIBDIR"
install -m 644 "$HERE/limitwatch_lib.py" "$LIBDIR/limitwatch_lib.py"
for f in pft-limitwatch.sh limitwatch_lib.py systemd/pft-limitwatch.service systemd/pft-limitwatch.timer; do
  log "installed $f (sha256 $(sha256sum < "$HERE/$f" | cut -c1-64))"
done
mkdir -p "$TEXTDIR"; chmod 755 "$TEXTDIR"
if [ -f "$CONF" ]; then
  if grep -q '^HOST_LABEL=' "$CONF"; then sed -i "s/^HOST_LABEL=.*/HOST_LABEL=$role/" "$CONF"; else echo "HOST_LABEL=$role" >> "$CONF"; fi
else
  printf '# pft-limitwatch config (see pft-limitwatch.env.example)\nHOST_LABEL=%s\n' "$role" > "$CONF"
fi
host="$role"
chown root:root "$CONF"; chmod 600 "$CONF"
install -m 644 "$HERE/systemd/pft-limitwatch.service" "$HERE/systemd/pft-limitwatch.timer" /etc/systemd/system/
systemctl daemon-reload
grep -qF 'pft_limitwatch_*.prom' "$RC_CONF" 2>/dev/null || rc_add "$RC_LINE"
rc_add "require pft_limitwatch_$host.prom"
log "first collector run through the unitguard-sandboxed unit (HOST_LABEL=$host):"
guard pft-limitwatch.service
grep -E "^pft_limitwatch_(up|layer_expected|layer_ok)\{" "$TEXTDIR/pft_limitwatch_$host.prom"
systemctl enable --now pft-limitwatch.timer
log "enabled pft-limitwatch.timer (*:00/5:30 UTC)"
log "remember: sudo pft-integrity accept --reason 'pft-limitwatch installed'; pft-jobwatch inventory"
