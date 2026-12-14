#!/usr/bin/env bash
# pft-limitwatch: read-only counters of the TCP 2559 peer-port rate limits (DOCKER-USER connlimit/limit rules and
# the UFW `limit` rule), IPv4 and IPv6, as a Prometheus textfile. Shows whether the limits drop traffic, and pages
# when a limit rule disappears. It never changes a rule: it only runs `iptables-save -c` / `ip6tables-save -c`.
#
# Usage: sudo pft-limitwatch collect [--textfile]   read both families, print the textfile (or write it), exit
#                                                    0 all expected rules present once and in order, 1 not (the
#                                                    textfile says which), 2 missing tool / read or usage error
#        sudo pft-limitwatch status                  human table per family/layer/rule, same exit codes
#        sudo pft-limitwatch pull                    validator: copy the peer's textfile (PULL_SSH in the env file)
#        pft-limitwatch validate FILE HOST           the check pull applies to a fetched textfile
#        pft-limitwatch version
#
#  collect  runs `iptables-save -c -t filter` and `ip6tables-save -c -t filter` (timeout CMD_TIMEOUT each) and
#           limitwatch_lib.py render; rules are matched by shape, never by position (README "Rule shapes"). A
#           family that cannot be read gives pft_limitwatch_up{family} 0 and exit 1. --textfile writes
#           TEXTFILE_DIR/pft_limitwatch_HOST.prom by atomic rename; output over MAX_BYTES (65536) is refused (exit 2,
#           previous file kept). Counter resets (rule flushed/re-added, ufw reload) are counted in STATE_DIR.
#  pull     runs "$PULL_SSH cat -- REMOTE_DIR/pft_limitwatch_PEER.prom" (timeout PULL_TIMEOUT), validates it (only
#           pft_limitwatch_ samples whose first label is host="PEER", up + timestamp present, <= MAX_BYTES) and
#           renames it into TEXTFILE_DIR; a failed fetch or validation leaves the previous copy (it then goes stale).
# Conf: PFT_LW_CONF (/etc/pft-limitwatch.env, root-owned): HOST_LABEL (validator), TEXTFILE_DIR
#       (/var/lib/pft-exporter/textfile), STATE_DIR (/var/lib/pft-limitwatch), CMD_TIMEOUT (20); pull: PEER_LABEL
#       (sentry), PULL_SSH (command line that runs `cat` on the peer), PULL_TIMEOUT (30), REMOTE_DIR
#       (/var/lib/pft-exporter/textfile)
# Test hooks: PFT_LW_LIB (/usr/local/lib/pft-limitwatch/limitwatch_lib.py), PFT_LW_TEST=1 (no root check),
#       PFT_LW_NOW (fake clock), PATH (stub iptables-save / ip6tables-save)

set -uo pipefail
umask 022
VERSION=1

CONF="${PFT_LW_CONF:-/etc/pft-limitwatch.env}"
# shellcheck disable=SC1090
[ -f "$CONF" ] && [ "$(stat -c %u "$CONF")" = 0 ] && . "$CONF"
HOST_LABEL="${HOST_LABEL:-validator}"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/pft-exporter/textfile}"
STATE_DIR="${STATE_DIR:-/var/lib/pft-limitwatch}"
CMD_TIMEOUT="${CMD_TIMEOUT:-20}"
PEER_LABEL="${PEER_LABEL:-sentry}"
PULL_SSH="${PULL_SSH:-}"
PULL_TIMEOUT="${PULL_TIMEOUT:-30}"
REMOTE_DIR="${REMOTE_DIR:-/var/lib/pft-exporter/textfile}"
MAX_BYTES=65536
LIB="${PFT_LW_LIB:-/usr/local/lib/pft-limitwatch/limitwatch_lib.py}"

die() { echo "pft-limitwatch: $1" >&2; exit "${2:-2}"; }
need_root() { [ "${PFT_LW_TEST:-0}" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (sudo)"; }
need_tools() { local t; for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done; }
valid_label() { [[ "$1" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; }

TMP=""
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT

capture() { # -> $TMP/v4 and $TMP/v6, or "-" names when a family cannot be read
  local fam cmd
  for fam in v4 v6; do
    if [ "$fam" = v4 ]; then cmd=iptables-save; else cmd=ip6tables-save; fi
    if ! timeout "$CMD_TIMEOUT" "$cmd" -c -t filter >"$TMP/$fam" 2>"$TMP/$fam.err" </dev/null; then
      echo "pft-limitwatch: $cmd failed: $(head -c 200 "$TMP/$fam.err")" >&2
      rm -f "$TMP/$fam"
    fi
  done
}
fam_file() { if [ -s "$TMP/$1" ]; then echo "$TMP/$1"; else echo -; fi; }

collect() { # TF(0|1)
  local rc body t
  capture
  body="$(python3 -I "$LIB" render "$HOST_LABEL" "$(fam_file v4)" "$(fam_file v6)" "$STATE_DIR/state.json" \
    "${PFT_LW_NOW:-$(date +%s)}")"
  rc=$?
  [ "$rc" -le 1 ] || die "render failed (rc=$rc); previous textfile kept"
  if [ "$1" = 0 ]; then printf '%s\n' "$body"; return "$rc"; fi
  t="$(mktemp "$TEXTFILE_DIR/.pft_limitwatch_$HOST_LABEL.XXXXXX" 2>/dev/null)" || die "cannot write $TEXTFILE_DIR"
  if ! { printf '%s\n' "$body" >"$t" && chmod 644 "$t" && mv -f "$t" "$TEXTFILE_DIR/pft_limitwatch_$HOST_LABEL.prom"; }; then
    rm -f "$t"; die "cannot write $TEXTFILE_DIR"
  fi
  return "$rc"
}

validate() { # FILE HOST -> rc 0, or rc 1 with the first reason on stdout
  local f="$1" h="$2" size
  [ -f "$f" ] || { echo "not a file"; return 1; }
  size="$(stat -c %s "$f")"; [ "$size" -le "$MAX_BYTES" ] || { echo "too big ($size bytes)"; return 1; }
  awk -v h="$h" '
    BEGIN { pre = "host=\"" h "\"" }
    /^# (HELP|TYPE) pft_limitwatch_[a-z_]+ / || /^$/ { next }
    {
      if (match($0, /^pft_limitwatch_[a-z_]+\{/) == 0) { printf "line %d: not a pft_limitwatch_ sample\n", NR; bad = 1; exit }
      rest = substr($0, RLENGTH + 1)
      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\n", NR, pre; bad = 1; exit }
      if (rest !~ /^[^{}]*\} [0-9]+$/) { printf "line %d: malformed sample\n", NR; bad = 1; exit }
      if ($0 ~ /^pft_limitwatch_up\{/) up = 1
      if ($0 ~ /^pft_limitwatch_last_run_timestamp_seconds\{/) ts = 1
    }
    END {
      if (bad) exit 1
      if (!up) { print "no pft_limitwatch_up sample"; exit 1 }
      if (!ts) { print "no pft_limitwatch_last_run_timestamp_seconds sample"; exit 1 }
    }' "$f"
}

pull() {
  local tmp why
  valid_label "$PEER_LABEL" || die "bad PEER_LABEL"
  [ "$PEER_LABEL" != "$HOST_LABEL" ] || die "refusing to pull over this host's own textfile ($PEER_LABEL)"
  [ -n "$PULL_SSH" ] || die "PULL_SSH not set (see $CONF)"
  [[ "$PULL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "bad PULL_TIMEOUT"
  tmp="$(mktemp "$TEXTFILE_DIR/.pull-limitwatch-$PEER_LABEL.XXXXXX")" || die "cannot create a temp file in $TEXTFILE_DIR" 1
  # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned env file
  if ! timeout "$PULL_TIMEOUT" $PULL_SSH cat -- "$REMOTE_DIR/pft_limitwatch_$PEER_LABEL.prom" >"$tmp" 2>/dev/null </dev/null; then
    rm -f "$tmp"; die "fetch of pft_limitwatch_$PEER_LABEL.prom failed" 1
  fi
  if ! why="$(validate "$tmp" "$PEER_LABEL")"; then rm -f "$tmp"; die "validation failed: $why" 1; fi
  if ! { chmod 644 "$tmp" && mv -f "$tmp" "$TEXTFILE_DIR/pft_limitwatch_$PEER_LABEL.prom"; }; then rm -f "$tmp"; die "rename failed" 1; fi
}

cmd="${1:-}"; shift || true
case "$cmd" in
  validate)
    [ $# -eq 2 ] || die "usage: pft-limitwatch validate FILE HOST"
    valid_label "$2" || die "bad host label $2"
    why="$(validate "$1" "$2")" || { echo "INVALID: $why"; exit 1; }
    echo "OK"
    ;;
  collect|status)
    tf=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --textfile) [ "$cmd" = collect ] || die "--textfile is a collect option"; tf=1; shift ;;
        *) die "unknown option $1" ;;
      esac
    done
    need_root
    need_tools iptables-save ip6tables-save python3 timeout mktemp
    valid_label "$HOST_LABEL" || die "bad HOST_LABEL $HOST_LABEL"
    [[ "$CMD_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "bad CMD_TIMEOUT"
    [ -f "$LIB" ] || die "missing $LIB"
    TMP="$(mktemp -d)" || die "mktemp failed"
    if [ "$cmd" = status ]; then
      capture
      python3 -I "$LIB" status "$(fam_file v4)" "$(fam_file v6)"; exit $?
    fi
    mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
    collect "$tf"; exit $?
    ;;
  pull) [ $# -eq 0 ] || die "usage: pft-limitwatch pull"; need_root; need_tools timeout mktemp awk; pull ;;
  version) echo "pft-limitwatch $VERSION" ;;
  *) sed -n '6,13p' "$0" >&2; exit 2 ;;
esac
