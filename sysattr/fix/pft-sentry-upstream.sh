#!/usr/bin/env bash
# pft-sentry-upstream: drop the docker-proxy hop from the sentry's inbound peer path.
# Before: peers -> nginx stream :2559 -> docker-proxy 127.0.0.1:2560 -> container :2559 (two userspace copies).
# After:  peers -> nginx stream :2559 -> container <bridge-ip>:2559, with 127.0.0.1:2560 kept as nginx
#         `backup` upstream, so a container re-created with a new bridge address still gets peers (nginx
#         falls over to the old path) and `check` reports the drift until `apply` is re-run.
# Only the nginx stream file changes; the node, its container, Docker and the firewall are not touched,
# and nginx is reloaded (existing peer connections stay on the old workers until they close).
#
# Usage: sudo pft-sentry-upstream.sh apply | rollback | check | render
#   apply     back up the current file once (BACKUP_DIR), write the new one, nginx -t, reload; on any
#             failure the previous file is put back byte-identical and nginx reloaded
#   rollback  restore the backup byte-identical (sha256 compared), nginx -t, reload
#   check     0 = applied and the upstream IP matches the container, 1 = drift, 4 = not applied
#   render    print the file `apply` would write (read-only)
# Env: CONF (/etc/nginx/streams.d/postfiat-sentry.conf)  CONTAINER (postfiatd-sentry)  PEER_PORT (2559)
#      FALLBACK (127.0.0.1:2560)  LISTEN_PORT (2559)  BACKUP_DIR (/var/lib/pft-sysattr/backup)
#      DOCKER (docker)  NGINX (nginx)  SYSTEMCTL (systemctl)
# Exit codes: 0 ok, 1 drift (check), 2 error (file restored), 3 usage, 4 not applied (check).
set -uo pipefail
umask 022
CONF="${CONF:-/etc/nginx/streams.d/postfiat-sentry.conf}"
CONTAINER="${CONTAINER:-postfiatd-sentry}"
PEER_PORT="${PEER_PORT:-2559}"
FALLBACK="${FALLBACK:-127.0.0.1:2560}"
LISTEN_PORT="${LISTEN_PORT:-2559}"
BACKUP_DIR="${BACKUP_DIR:-/var/lib/pft-sysattr/backup}"
DOCKER="${DOCKER:-docker}"
NGINX="${NGINX:-nginx}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
MARK="# managed by postfiat-validator-installer/sysattr/fix/pft-sentry-upstream.sh"
BAK="$BACKUP_DIR/$(basename "$CONF").orig"

die() { echo "pft-sentry-upstream: $*" >&2; exit 2; }
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-3}"; }

container_ip() {
  local ips
  ips="$("$DOCKER" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$CONTAINER" 2>/dev/null)" ||
    { echo "cannot inspect container $CONTAINER" >&2; return 1; }
  read -r -a arr <<<"$ips"
  [ "${#arr[@]}" -eq 1 ] || { echo "container $CONTAINER has ${#arr[@]} network addresses (need exactly 1): ${ips:-none}" >&2; return 1; }
  [[ "${arr[0]}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "not an IPv4 address: ${arr[0]}" >&2; return 1; }
  echo "${arr[0]}"
}

render() { # IP
  cat <<CONF
$MARK
# direct upstream = container bridge address (no docker-proxy hop); backup = the docker-proxy path
upstream pft_sentry_peer {
    server $1:$PEER_PORT max_fails=1 fail_timeout=30s;
    server $FALLBACK backup;
}
server {
    listen $LISTEN_PORT;
    proxy_pass pft_sentry_peer;
    proxy_connect_timeout 3s;
    proxy_timeout 1h;
}
CONF
}

conf_ip() { sed -nE "s/^ *server ([0-9.]+):$PEER_PORT max_fails=1 .*/\1/p" "$CONF" 2>/dev/null | head -1; }

reload() { "$NGINX" -t 2>&1 && "$SYSTEMCTL" reload nginx; }

need_root() { [ "$(id -u)" -eq 0 ] || [ -n "${PFT_SENTRY_UPSTREAM_TEST:-}" ] || die "run as root"; }

cmd="${1:-}"
case "$cmd" in
  render)
    ip="$(container_ip)" || exit 2
    render "$ip" ;;
  check)
    [ -r "$CONF" ] || die "cannot read $CONF"
    if ! grep -qxF "$MARK" "$CONF"; then echo "NOT_APPLIED conf=$CONF"; exit 4; fi
    ip="$(container_ip)" || exit 2
    have="$(conf_ip)"
    if [ "$have" = "$ip" ]; then echo "OK upstream=$have:$PEER_PORT container=$CONTAINER backup=$FALLBACK"; exit 0; fi
    echo "DRIFT upstream=${have:-none}:$PEER_PORT container_ip=$ip (re-run apply)"; exit 1 ;;
  apply)
    need_root
    [ -r "$CONF" ] || die "cannot read $CONF"
    ip="$(container_ip)" || exit 2
    mkdir -p "$BACKUP_DIR" || die "cannot create $BACKUP_DIR"
    if [ ! -e "$BAK" ]; then
      grep -qxF "$MARK" "$CONF" && die "$CONF is already managed but no backup exists at $BAK"
      cp -p "$CONF" "$BAK" || die "backup failed"
      echo "backup $BAK sha256=$(sha256sum <"$BAK" | cut -d' ' -f1)"
    elif ! grep -qxF "$MARK" "$CONF" && ! cmp -s "$CONF" "$BAK"; then
      die "$CONF is unmanaged and differs from the backup $BAK; move the old backup away first"
    fi
    prev="$(mktemp -p "$BACKUP_DIR")" || die "mktemp failed"
    cp -p "$CONF" "$prev" || die "cannot save the current file"
    new="$(mktemp -p "$(dirname "$CONF")" .pft-sentry-upstream.XXXXXX)" || die "mktemp failed"
    if ! { render "$ip" >"$new" && chmod 644 "$new" && mv -f "$new" "$CONF"; }; then
      rm -f "$new" "$prev"; die "write failed"
    fi
    if out="$(reload)"; then
      echo "$out"
      rm -f "$prev"
      echo "APPLIED upstream=$ip:$PEER_PORT backup=$FALLBACK sha256=$(sha256sum <"$CONF" | cut -d' ' -f1)"
    else
      echo "$out" >&2
      mv -f "$prev" "$CONF"; reload >&2
      die "nginx rejected the new file; previous file restored (sha256=$(sha256sum <"$CONF" | cut -d' ' -f1))"
    fi ;;
  rollback)
    need_root
    [ -r "$BAK" ] || die "no backup at $BAK"
    want="$(sha256sum <"$BAK" | cut -d' ' -f1)"
    cp -p "$BAK" "$CONF" || die "restore failed"
    have="$(sha256sum <"$CONF" | cut -d' ' -f1)"
    [ "$have" = "$want" ] || die "restored file sha256 $have != backup $want"
    out="$(reload)" || { echo "$out" >&2; die "nginx reload failed after restore"; }
    echo "$out"
    echo "ROLLED_BACK conf=$CONF sha256=$have (= backup)" ;;
  -h|--help) usage 0 ;;
  *) usage 3 ;;
esac
