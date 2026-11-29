#!/usr/bin/env bash
# pft-roundwatch: ledger-close cadence monitor for one postfiatd container (see README.md).
#   pft-roundwatch run [--container NAME]       pft-roundwatch@NAME.service: enters ONLY the container's network
#        namespace (nsenter -n; nothing is executed inside the container, no docker exec), drops every capability
#        (setpriv: empty bounding + inheritable sets, no_new_privs), then execs roundwatch.py run, which follows the
#        ledger stream on the node's PUBLIC WebSocket port (wss://127.0.0.1:6005/, self-signed TLS; admin ports are
#        refused) and writes TEXTFILE_DIR/pft_roundwatch_NAME.prom every 15 s.
#   pft-roundwatch status [--container NAME]    human summary of that textfile (pulled copy for the sentry)
#   pft-roundwatch pull [--container NAME]      validator: "$PULL_SSH cat -- REMOTE_DIR/pft_roundwatch_NAME.prom",
#        validated all-or-nothing, renamed into TEXTFILE_DIR (pft-roundwatch-pull@NAME.timer, every minute)
#   pft-roundwatch validate FILE NAME           exit 0 if FILE is a well-formed roundwatch textfile for NAME
#   pft-roundwatch version
# Conf: /etc/pft-roundwatch.env (root-owned, not group/other-writable; KEY=VALUE shell lines, no secrets).
# Exit codes: run = the collector's (0 stopped by signal, 3 repeated connect failures -> systemd restarts it),
#   1 container not running / fetch failed, 2 validation failed, 3 usage/config error.
set -uo pipefail
VERSION=1
CONF="${PFT_RW_CONF:-/etc/pft-roundwatch.env}"
LIB="${PFT_RW_LIB:-/usr/local/lib/pft-roundwatch}"
DOCKER="${PFT_RW_DOCKER:-docker}"
CONTAINER=postfiatd
TEXTFILE_DIR=/var/lib/pft-exporter/textfile
STATE_DIR=/var/lib/pft-roundwatch
URL=wss://127.0.0.1:6005/
PULL_SSH=""
REMOTE_DIR=/var/lib/pft-exporter/textfile
PULL_TIMEOUT=20
MAX_BYTES=16384

die() { echo "pft-roundwatch: $1" >&2; exit "${2:-3}"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; }

if [ -e "$CONF" ]; then
  if [ -z "${PFT_RW_TEST:-}" ]; then
    [ "$(stat -c %u -- "$CONF")" = 0 ] || die "$CONF is not owned by root"
  fi
  [ $(( 8#$(stat -c %a -- "$CONF") & 8#022 )) -eq 0 ] || die "$CONF is group/other-writable"
  # shellcheck disable=SC1090 # root-owned conf
  . "$CONF"
fi

name_arg() { # parses [--container NAME] into $name (default CONTAINER)
  name="$CONTAINER"
  while [ $# -gt 0 ]; do
    case "$1" in
      --container) name="${2:?}"; shift ;;
      *) die "unknown argument: $1" ;;
    esac
    shift
  done
  valid_name "$name" || die "bad container name"
}

run() {
  local name pid
  name_arg "$@"
  [[ "$URL" =~ ^wss?://127\.0\.0\.1:[0-9]+/$ ]] || die "URL must be wss://127.0.0.1:PORT/ (the node's own loopback)"
  case "${URL##*:}" in 5005/|6006/|50051/) die "URL is an admin port; use the node's PUBLIC WebSocket port (6005)" ;; esac
  pid="$("$DOCKER" inspect -f '{{.State.Pid}}' -- "$name" 2>/dev/null)" || die "container $name not found" 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || die "container $name not running" 1
  mkdir -p -- "$STATE_DIR/$name" || die "cannot create $STATE_DIR/$name" 1
  exec nsenter -t "$pid" -n -- \
    setpriv --inh-caps=-all --bounding-set=-all --no-new-privs -- \
    /usr/bin/python3 -I -u "$LIB/roundwatch.py" run --container "$name" --url "$URL" \
    --state-dir "$STATE_DIR/$name" --textfile "$TEXTFILE_DIR/pft_roundwatch_$name.prom"
}

validate() { # FILE NAME -> prints the reason and returns 1 when the file is not acceptable
  local f="$1" name="$2" size
  size="$(stat -c %s -- "$f" 2>/dev/null)" || { echo "unreadable"; return 1; }
  [ "$size" -gt 0 ] || { echo "empty"; return 1; }
  [ "$size" -le "$MAX_BYTES" ] || { echo "larger than $MAX_BYTES bytes"; return 1; }
  awk -v pre="{container=\"$name\"" '
    /^#/ { next }
    {
      if (!match($0, /^pft_roundwatch_[a-z_]+/)) { printf "line %d: not a pft_roundwatch_ sample\n", NR; bad = 1; exit }
      rest = substr($0, RLENGTH + 1)
      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\n", NR, pre; bad = 1; exit }
      if (rest !~ /^\{[^{}]*\} (-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?)$/) { printf "line %d: malformed sample\n", NR; bad = 1; exit }
      if ($0 ~ /^pft_roundwatch_up\{/) up = 1
      if ($0 ~ /^pft_roundwatch_write_timestamp_seconds\{/) ts = 1
    }
    END {
      if (bad) exit 1
      if (!up) { print "no pft_roundwatch_up sample"; exit 1 }
      if (!ts) { print "no pft_roundwatch_write_timestamp_seconds sample"; exit 1 }
    }' "$f"
}

pull() {
  local name tmp why
  CONTAINER=postfiatd-sentry
  name_arg "$@"
  [ -n "$PULL_SSH" ] || die "PULL_SSH not set (see $CONF)"
  [[ "$PULL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "bad PULL_TIMEOUT"
  tmp="$(mktemp "$TEXTFILE_DIR/.pull-roundwatch-$name.XXXXXX")" || die "cannot create a temp file in $TEXTFILE_DIR" 1
  # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned conf
  if ! timeout "$PULL_TIMEOUT" $PULL_SSH cat -- "$REMOTE_DIR/pft_roundwatch_$name.prom" > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"; die "fetch of pft_roundwatch_$name.prom failed" 1
  fi
  if ! why="$(validate "$tmp" "$name")"; then
    rm -f -- "$tmp"; die "validation failed: $why" 2
  fi
  if ! { chmod 644 -- "$tmp" && mv -f -- "$tmp" "$TEXTFILE_DIR/pft_roundwatch_$name.prom"; }; then
    rm -f -- "$tmp"; die "rename failed" 1
  fi
}

status() {
  local name
  name_arg "$@"
  /usr/bin/python3 -I "$LIB/roundwatch.py" status "$TEXTFILE_DIR/pft_roundwatch_$name.prom"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  run) run "$@" ;;
  status) status "$@" ;;
  pull) pull "$@" ;;
  validate) [ $# -eq 2 ] || die "usage: pft-roundwatch validate FILE NAME"; valid_name "$2" || die "bad container name"
            why="$(validate "$1" "$2")" && exit 0; echo "$why"; exit 2 ;;
  version) echo "pft-roundwatch $VERSION" ;;
  *) die "usage: pft-roundwatch run|status|pull|validate|version (see the header of this script)" ;;
esac
