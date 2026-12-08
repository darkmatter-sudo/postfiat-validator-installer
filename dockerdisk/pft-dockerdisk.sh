#!/usr/bin/env bash
# pft-dockerdisk: read-only Docker storage breakdown (images, containers, volumes, build cache, reclaimable bytes,
# node volumes) as node_exporter textfile metrics. Logic lives in pft_dockerdisk.py; this wrapper adds the peer pull.
#
# Usage: sudo pft-dockerdisk report [--json]    the breakdown, human-readable
#        sudo pft-dockerdisk metrics            the textfile lines on stdout
#        sudo pft-dockerdisk collect [--stdout] write TEXTFILE_DIR/pft_dockerdisk_HOST.prom atomically
#        sudo pft-dockerdisk pull --host NAME   (validator: copy the peer's textfile through PULL_SSH)
#        pft-dockerdisk validate FILE NAME      exit 0 if FILE is an acceptable textfile for host NAME
#        pft-dockerdisk version
# Exit codes: 0 ok, 1 collect wrote up 0 / pull failed, 2 validation failed, 3 usage/config, 4 docker unreadable.
# Conf: PFT_DD_CONF (/etc/pft-dockerdisk.env, root-owned KEY=VALUE, never sourced): HOST, CONTAINER, DOCKER_SOCK,
#       DOCKER_TIMEOUT, TEXTFILE_DIR, TEXT_MAX_BYTES (helper); PULL_SSH, REMOTE_DIR, PULL_TIMEOUT (20) (wrapper).
# Test hooks: PFT_DD_HELPER (/usr/local/lib/pft-dockerdisk/pft_dockerdisk.py) PFT_DD_TEXTFILE_DIR
#             PFT_DD_PULL_SSH PFT_DD_REMOTE_DIR; PFT_DD_TEST=1 (conf need not be root-owned).

set -uo pipefail
umask 022
VERSION=1

CONF="${PFT_DD_CONF:-/etc/pft-dockerdisk.env}"
HELPER="${PFT_DD_HELPER:-/usr/local/lib/pft-dockerdisk/pft_dockerdisk.py}"
conf_get() { # KEY DEFAULT: one KEY=VALUE from the root-owned conf (the test hook PFT_DD_TEST=1 skips the owner check)
  local v=""
  if [ -f "$CONF" ] && { [ "$(stat -c %u "$CONF")" = 0 ] || [ "${PFT_DD_TEST:-0}" = 1 ]; }; then
    v="$(sed -n "s/^$1=//p" "$CONF" | tail -n 1)"; v="${v%\"}"; v="${v#\"}"
  fi
  printf '%s' "${v:-$2}"
}
TEXTFILE_DIR="${PFT_DD_TEXTFILE_DIR:-$(conf_get TEXTFILE_DIR /var/lib/pft-exporter/textfile)}"
PULL_SSH="${PFT_DD_PULL_SSH:-$(conf_get PULL_SSH "")}"
REMOTE_DIR="${PFT_DD_REMOTE_DIR:-$(conf_get REMOTE_DIR /var/lib/pft-exporter/textfile)}"
PULL_TIMEOUT="$(conf_get PULL_TIMEOUT 20)"
TEXT_MAX_BYTES="$(conf_get TEXT_MAX_BYTES 32768)"

die() { printf 'pft-dockerdisk: %s\n' "$1" >&2; exit "${2:-3}"; }
valid_host() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; }
helper() { python3 -I "$HELPER" --conf "$CONF" "$@"; }

# validate FILE NAME -> rc 0, or rc 1 with the first reason on stdout
validate() {
  local f="$1" name="$2" size
  [ -f "$f" ] || { echo "not a file"; return 1; }
  size="$(stat -c %s "$f")"
  [ "$size" -le "$TEXT_MAX_BYTES" ] || { echo "too big ($size bytes)"; return 1; }
  awk -v n="$name" '
    BEGIN { pre = "host=\"" n "\"" }
    /^# (HELP|TYPE) pft_dockerdisk_[a-z0-9_]+ / { next }
    /^$/ { next }
    {
      if (match($0, /^pft_dockerdisk_[a-z0-9_]+\{/) == 0) { printf "line %d: not a pft_dockerdisk_ sample\n", NR; bad = 1; exit }
      rest = substr($0, RLENGTH + 1)
      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\n", NR, pre; bad = 1; exit }
      if (rest !~ /^[^{}]*\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/) { printf "line %d: malformed sample\n", NR; bad = 1; exit }
      if ($0 ~ /^pft_dockerdisk_up\{/) up = 1
    }
    END {
      if (bad) exit 1
      if (!up) { print "no pft_dockerdisk_up sample"; exit 1 }
    }' "$f"
}

pull() {
  local name="" tmp why
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) name="${2:?}"; shift ;;
      *) die "unknown argument: $1" ;;
    esac
    shift
  done
  valid_host "$name" || die "pull needs --host NAME (e.g. sentry)"
  [ -n "$PULL_SSH" ] || die "PULL_SSH not set (see $CONF)"
  [[ "$PULL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "bad PULL_TIMEOUT"
  tmp="$(mktemp "$TEXTFILE_DIR/.pull-dockerdisk-$name.XXXXXX")" || die "cannot create a temp file in $TEXTFILE_DIR" 1
  # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned conf
  if ! timeout "$PULL_TIMEOUT" $PULL_SSH cat -- "$REMOTE_DIR/pft_dockerdisk_$name.prom" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"; die "fetch of pft_dockerdisk_$name.prom failed" 1
  fi
  if ! why="$(validate "$tmp" "$name")"; then
    rm -f "$tmp"; die "validation failed: $why" 2
  fi
  if ! { chmod 644 "$tmp" && mv -f "$tmp" "$TEXTFILE_DIR/pft_dockerdisk_$name.prom"; }; then
    rm -f "$tmp"; die "rename failed" 1
  fi
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  report|metrics|collect) [ -r "$HELPER" ] || die "helper not found: $HELPER"; helper "$cmd" "$@"; exit $? ;;
  pull) pull "$@" ;;
  validate) [ $# -eq 2 ] || die "usage: pft-dockerdisk validate FILE NAME"; valid_host "$2" || die "bad host name"
            why="$(validate "$1" "$2")" && exit 0; echo "$why"; exit 2 ;;
  version) echo "pft-dockerdisk $VERSION" ;;
  *) die "usage: pft-dockerdisk report|metrics|collect|pull|validate|version (see the header)" ;;
esac
