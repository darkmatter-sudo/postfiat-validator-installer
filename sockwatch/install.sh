#!/usr/bin/env bash
# Install / uninstall pft-sockwatch (+ 10-minute read-only drift check). Installing changes no socket, firewall or
# service; it records the current sockets as the baseline if there is none.
#   sudo ./install.sh --host LABEL   pft-sockwatch.sh -> /usr/local/bin/pft-sockwatch, pft-sockwatch.service/.timer,
#       HOST_LABEL into /etc/pft-sockwatch.env, pft-sockwatch.allow.example -> /etc/pft-sockwatch.allow if there is no
#       allowlist yet, `pft-sockwatch snapshot` if there is no baseline (an existing baseline is kept), adds
#       `textfile pft_sockwatch_*.prom 30m pft_sockwatch_last_run_timestamp_seconds` + `require pft_sockwatch_LABEL.prom`
#       to /etc/pft-rulecheck.conf if pft-rulecheck is installed, runs one check through the sandboxed unit (must
#       write up 1), then enables the timer.
#   sudo ./install.sh --pull         on the host that runs ../alerts (after the line above): pft-sockwatch-pull.service/
#       .timer (:06/10 UTC, 3 min after the peer's check) and `require pft_sockwatch_PEER.prom`. Needs PULL_SSH (and
#       PEER_LABEL, default sentry) in /etc/pft-sockwatch.env. Runs the pull unit once (must succeed).
#   sudo ./install.sh --uninstall [--purge]   disables the timers, stops a running check/pull, removes the units, the binary, this host's (and
#       the pulled) textfile and the pft_sockwatch lines in /etc/pft-rulecheck.conf. --purge also removes the
#       baseline + salt (/var/lib/pft-sockwatch), /etc/pft-sockwatch.env and /etc/pft-sockwatch.allow.
#   sudo ./install.sh --verify-uninstalled    lists every artefact above; exit 0 only if none is left.
# Alert rule: ../alerts/sockwatch.rules.yml (PFTSockwatchDrift, digest-only), listed in ../alerts/prometheus.yml.
# Afterwards: sudo pft-integrity accept --reason "<why>" (new binary + units), pft-schedaudit accept + collect,
#   pft-jobwatch inventory.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEXTDIR=/var/lib/pft-exporter/textfile
CONF=/etc/pft-sockwatch.env
ALLOWF=/etc/pft-sockwatch.allow
STATE=/var/lib/pft-sockwatch
BIN=/usr/local/bin/pft-sockwatch
UNITDIR=/etc/systemd/system
UNITS="pft-sockwatch.service pft-sockwatch.timer pft-sockwatch-pull.service pft-sockwatch-pull.timer"
RC_CONF=/etc/pft-rulecheck.conf
RC_LINE='textfile pft_sockwatch_*.prom   30m   pft_sockwatch_last_run_timestamp_seconds'
host=""; mode=install; purge=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --host) host="${2:?}"; shift ;;
    --uninstall) mode=uninstall ;;
    --purge) purge=true ;;
    --pull) mode=pull ;;
    --verify-uninstalled) mode=verify ;;
    *) echo "unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done
conf_get() { [ -f "$CONF" ] || return 0; sed -n "s/^$1=//p" "$CONF" | tail -1 | tr -d '"'; }
[ -n "$host" ] || host="$(conf_get HOST_LABEL)"
peer="$(conf_get PEER_LABEL)"; peer="${peer:-sentry}"

rc_add() { # $1 = exact line; appended once to the pft-rulecheck conf if pft-rulecheck is installed
  [ -f "$RC_CONF" ] || return 0
  grep -qxF "$1" "$RC_CONF" || { echo "$1" >> "$RC_CONF"; log "added to $RC_CONF: $1"; }
}
run_unit() { # UNIT: one run through the sandboxed unit; must not fail
  systemctl start "$1" || true
  if systemctl is-failed -q "$1"; then
    log "ERROR: $1 failed"; journalctl -u "$1" -n 8 --no-pager --utc; exit 1
  fi
}
artefacts() { # every path install.sh can create; --purge ones last
  echo "$BIN"
  for u in $UNITS; do echo "$UNITDIR/$u"; done
  for f in "$TEXTDIR"/pft_sockwatch_*.prom; do [ -e "$f" ] && echo "$f"; done
  echo "$STATE"; echo "$CONF"; echo "$ALLOWF"
}

case "$mode" in
  verify)
    left=0
    while read -r p; do
      if [ -e "$p" ]; then echo "LEFT    $p"; left=$((left + 1)); else echo "absent  $p"; fi
    done < <(artefacts)
    for u in pft-sockwatch.timer pft-sockwatch-pull.timer; do
      if systemctl list-unit-files "$u" --no-legend 2>/dev/null | grep -q .; then echo "LEFT    unit $u (loaded)"; left=$((left + 1)); else echo "absent  unit $u"; fi
    done
    if [ -f "$RC_CONF" ] && grep -q pft_sockwatch "$RC_CONF"; then echo "LEFT    pft_sockwatch lines in $RC_CONF"; left=$((left + 1)); else echo "absent  pft_sockwatch lines in rulecheck conf"; fi
    log "verify-uninstalled: $left artefact(s) left"
    [ "$left" = 0 ]; exit
    ;;
  uninstall)
    for u in pft-sockwatch-pull.timer pft-sockwatch.timer; do systemctl disable --now "$u" 2>/dev/null || true; done
    # a check or pull already started by its timer would write its textfile after the rm below (run 03 of the
    # drill: the sentry's :33 check finished after --purge and left pft_sockwatch_sentry.prom): stop waits for it
    systemctl stop pft-sockwatch.service pft-sockwatch-pull.service 2>/dev/null || true
    rm -f /etc/systemd/system/pft-sockwatch.service /etc/systemd/system/pft-sockwatch.timer \
      /etc/systemd/system/pft-sockwatch-pull.service /etc/systemd/system/pft-sockwatch-pull.timer
    systemctl daemon-reload
    systemctl reset-failed pft-sockwatch.service pft-sockwatch-pull.service 2>/dev/null || true
    rm -f "$BIN" "$TEXTDIR"/pft_sockwatch_*.prom
    [ ! -f "$RC_CONF" ] || sed -i '/pft_sockwatch/d' "$RC_CONF"
    if $purge; then
      rm -rf "$STATE"; rm -f "$CONF" "$ALLOWF"
      log "removed the pft-sockwatch timers, units, binary, textfiles, rulecheck lines, baseline, env and allowlist"
    else
      log "removed the pft-sockwatch timers, units, binary, textfiles and rulecheck lines (kept $STATE, $CONF, $ALLOWF; --purge removes them)"
    fi
    exit 0
    ;;
  pull)
    if ! { [ -f "$CONF" ] && [ "$(stat -c %u "$CONF")" = 0 ] && grep -q '^PULL_SSH=' "$CONF"; }; then
      echo "$CONF missing, not root-owned or without PULL_SSH" >&2; exit 3
    fi
    [ -x "$BIN" ] || { echo "run ./install.sh --host ... first" >&2; exit 3; }
    install -m 644 "$HERE/systemd/pft-sockwatch-pull.service" "$HERE/systemd/pft-sockwatch-pull.timer" "$UNITDIR/"
    systemctl daemon-reload
    log "pull (through the sandboxed pull unit):"
    run_unit pft-sockwatch-pull.service
    grep -E "^pft_sockwatch_(up|findings)\{" "$TEXTDIR/pft_sockwatch_$peer.prom"
    rc_add "require pft_sockwatch_$peer.prom"
    systemctl enable --now pft-sockwatch-pull.timer
    log "pft-sockwatch-pull.timer copies pft_sockwatch_$peer.prom every 10 min (:06/10 UTC)"
    exit 0
    ;;
esac

[[ "$host" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "--host LABEL (e.g. validator or sentry) is required" >&2; exit 3; }
for c in ss jq nsenter docker sha256sum; do command -v "$c" >/dev/null || { echo "$c is required" >&2; exit 3; }; done
install -m 755 "$HERE/pft-sockwatch.sh" "$BIN"
log "installed pft-sockwatch.sh (sha256 $(sha256sum < "$HERE/pft-sockwatch.sh" | cut -c1-64))"
if [ -f "$CONF" ]; then
  if grep -q '^HOST_LABEL=' "$CONF"; then sed -i "s/^HOST_LABEL=.*/HOST_LABEL=$host/" "$CONF"; else echo "HOST_LABEL=$host" >> "$CONF"; fi
else
  printf '# pft-sockwatch config (keys: see the header of pft-sockwatch)\nHOST_LABEL=%s\n' "$host" > "$CONF"
fi
chown root:root "$CONF"; chmod 600 "$CONF"
if [ ! -e "$ALLOWF" ]; then
  install -m 644 -o root -g root "$HERE/pft-sockwatch.allow.example" "$ALLOWF"
  log "installed the example allowlist as $ALLOWF"
fi
if [ -f "$STATE/baseline.json" ]; then
  log "baseline kept ($(sha256sum < "$STATE/baseline.json" | cut -c1-64)); re-record with: sudo pft-sockwatch snapshot"
else
  log "no baseline: recording the current sockets"
  "$BIN" snapshot
fi
install -m 644 "$HERE/systemd/pft-sockwatch.service" "$HERE/systemd/pft-sockwatch.timer" "$UNITDIR/"
systemctl daemon-reload
mkdir -p "$TEXTDIR"; chmod 755 "$TEXTDIR"
grep -qF 'pft_sockwatch_*.prom' "$RC_CONF" 2>/dev/null || rc_add "$RC_LINE"
rc_add "require pft_sockwatch_$host.prom"
log "first check (through the sandboxed unit, HOST_LABEL=$host):"
run_unit pft-sockwatch.service
grep -E "^pft_sockwatch_(up|findings)\{" "$TEXTDIR/pft_sockwatch_$host.prom"
grep -qx "pft_sockwatch_up{host=\"$host\"} 1" "$TEXTDIR/pft_sockwatch_$host.prom" || { log "ERROR: up != 1"; exit 1; }
systemctl enable --now pft-sockwatch.timer
log "enabled pft-sockwatch.timer (every 10 min at :03/10 UTC + up to 30 s)"
log "remember: sudo pft-integrity accept --reason 'pft-sockwatch installed'; pft-schedaudit accept + collect; pft-jobwatch inventory"
