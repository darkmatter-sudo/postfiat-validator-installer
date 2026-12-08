#!/usr/bin/env bash
# pft-rollbackgc: inventory and safely retire stale node rollback containers (NAME-pre<tag>-<id>) that share the
# live node's volumes. Logic lives in pft_rollbackgc.py; this wrapper adds the textfile write and the peer pull.
#
# Usage: sudo pft-rollbackgc list [--json]      every rollback copy with age, image, shared volumes, findings
#        sudo pft-rollbackgc check              exit 0 clean, 1 unsafe copy or live container missing,
#                                               2 copies eligible for retirement
#        sudo pft-rollbackgc retire [--apply]   dry run by default; --apply = exact-name `docker rm NAME` of the
#                                               eligible copies only, then asserts live mounts/volumes/server_state
#        sudo pft-rollbackgc collect [--stdout] write TEXTFILE_DIR/pft_rollbackgc_HOST.prom
#        sudo pft-rollbackgc pull --host NAME   (validator: copy the peer's textfile through PULL_SSH)
#        pft-rollbackgc validate FILE NAME      exit 0 if FILE is an acceptable textfile for host NAME
#        pft-rollbackgc version
# Exit codes: 0 ok, 1 unsafe/failed, 2 eligible copies (check) / dry run with a plan / validation failed,
#             3 usage/config error, 4 docker unreadable or retirement refused.
# Conf: PFT_RBGC_CONF (/etc/pft-rollbackgc.env, root-owned KEY=VALUE, never sourced): HOST, CONTAINERS,
#       RETENTION_DAYS, KEEP_MAX, REF_GLOBS, DOCKER, STATE_CMD (helper); TEXTFILE_DIR, PULL_SSH, REMOTE_DIR,
#       PULL_TIMEOUT (20), TEXT_MAX_BYTES (16384) (wrapper).
# Test hooks: PFT_RBGC_HELPER (/usr/local/lib/pft-rollbackgc/pft_rollbackgc.py) PFT_RBGC_TEXTFILE_DIR
#             PFT_RBGC_PULL_SSH PFT_RBGC_REMOTE_DIR; the helper's PFT_RBGC_DOCKER, PFT_RBGC_STATE_CMD, PFT_RBGC_TEST.

set -uo pipefail
umask 022
VERSION=1

CONF="${PFT_RBGC_CONF:-/etc/pft-rollbackgc.env}"
HELPER="${PFT_RBGC_HELPER:-/usr/local/lib/pft-rollbackgc/pft_rollbackgc.py}"
conf_get() { # KEY DEFAULT: one KEY=VALUE from the root-owned conf (the test hook PFT_RBGC_TEST=1 skips the owner check)
  local v=""
  if [ -f "$CONF" ] && { [ "$(stat -c %u "$CONF")" = 0 ] || [ "${PFT_RBGC_TEST:-0}" = 1 ]; }; then
    v="$(sed -n "s/^$1=//p" "$CONF" | tail -n 1)"; v="${v%\"}"; v="${v#\"}"
  fi
  printf '%s' "${v:-$2}"
}
HOST="$(conf_get HOST local)"
TEXTFILE_DIR="${PFT_RBGC_TEXTFILE_DIR:-$(conf_get TEXTFILE_DIR /var/lib/pft-exporter/textfile)}"
PULL_SSH="${PFT_RBGC_PULL_SSH:-$(conf_get PULL_SSH "")}"
REMOTE_DIR="${PFT_RBGC_REMOTE_DIR:-$(conf_get REMOTE_DIR /var/lib/pft-exporter/textfile)}"
PULL_TIMEOUT="$(conf_get PULL_TIMEOUT 20)"
TEXT_MAX_BYTES="$(conf_get TEXT_MAX_BYTES 16384)"

die() { printf 'pft-rollbackgc: %s\n' "$1" >&2; exit "${2:-3}"; }
valid_host() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; }
helper() { python3 -I "$HELPER" --conf "$CONF" "$@"; }

write_atomic() { # DIR FILE CONTENT
  local tmp
  tmp="$(mktemp "$1/.$2.XXXXXX")" || return 1
  if printf '%s' "$3" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$1/$2"; then return 0; fi
  rm -f "$tmp"; return 1
}

down_text() {
  printf '# HELP pft_rollbackgc_up 1 when docker and the state files were read\n# TYPE pft_rollbackgc_up gauge\n'
  printf 'pft_rollbackgc_up{host="%s"} 0\n' "$HOST"
}

collect() {
  local stdout=0 text rc size
  while [ $# -gt 0 ]; do
    case "$1" in
      --stdout) stdout=1 ;;
      *) die "unknown argument: $1" ;;
    esac
    shift
  done
  valid_host "$HOST" || die "bad HOST in $CONF"
  if ! [[ "$TEXT_MAX_BYTES" =~ ^[1-9][0-9]{3,4}$ ]] || [ "$TEXT_MAX_BYTES" -gt 65000 ]; then die "bad TEXT_MAX_BYTES (<= 65000)"; fi
  text="$(helper metrics)"; rc=$?
  text+=$'\n'
  [ "$rc" = 0 ] || text="$(down_text)"$'\n'
  size="$(printf '%s' "$text" | wc -c)"
  if [ "$size" -gt "$TEXT_MAX_BYTES" ]; then
    rc=1; text="$(down_text)"$'\n'
    printf 'pft-rollbackgc: textfile %s B is over TEXT_MAX_BYTES %s: up 0\n' "$size" "$TEXT_MAX_BYTES" >&2
  fi
  if [ "$stdout" = 1 ]; then printf '%s' "$text"
  else write_atomic "$TEXTFILE_DIR" "pft_rollbackgc_$HOST.prom" "$text" || die "cannot write $TEXTFILE_DIR" 1
  fi
  [ "$rc" = 0 ] || return 1
}

# validate FILE NAME -> rc 0, or rc 1 with the first reason on stdout
validate() {
  local f="$1" name="$2" size
  [ -f "$f" ] || { echo "not a file"; return 1; }
  size="$(stat -c %s "$f")"
  [ "$size" -le "$TEXT_MAX_BYTES" ] || { echo "too big ($size bytes)"; return 1; }
  awk -v n="$name" '
    BEGIN { pre = "host=\"" n "\"" }
    /^# (HELP|TYPE) pft_rollbackgc_[a-z0-9_]+ / { next }
    /^$/ { next }
    {
      if (match($0, /^pft_rollbackgc_[a-z0-9_]+\{/) == 0) { printf "line %d: not a pft_rollbackgc_ sample\n", NR; bad = 1; exit }
      rest = substr($0, RLENGTH + 1)
      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\n", NR, pre; bad = 1; exit }
      if (rest !~ /^[^{}]*\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/) { printf "line %d: malformed sample\n", NR; bad = 1; exit }
      if ($0 ~ /^pft_rollbackgc_up\{/) up = 1
    }
    END {
      if (bad) exit 1
      if (!up) { print "no pft_rollbackgc_up sample"; exit 1 }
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
  tmp="$(mktemp "$TEXTFILE_DIR/.pull-rollbackgc-$name.XXXXXX")" || die "cannot create a temp file in $TEXTFILE_DIR" 1
  # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned conf
  if ! timeout "$PULL_TIMEOUT" $PULL_SSH cat -- "$REMOTE_DIR/pft_rollbackgc_$name.prom" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"; die "fetch of pft_rollbackgc_$name.prom failed" 1
  fi
  if ! why="$(validate "$tmp" "$name")"; then
    rm -f "$tmp"; die "validation failed: $why" 2
  fi
  if ! { chmod 644 "$tmp" && mv -f "$tmp" "$TEXTFILE_DIR/pft_rollbackgc_$name.prom"; }; then
    rm -f "$tmp"; die "rename failed" 1
  fi
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  list|check|retire|metrics) [ -r "$HELPER" ] || die "helper not found: $HELPER"; helper "$cmd" "$@" ;;
  collect) [ -r "$HELPER" ] || die "helper not found: $HELPER"; collect "$@" ;;
  pull) pull "$@" ;;
  validate) [ $# -eq 2 ] || die "usage: pft-rollbackgc validate FILE NAME"; valid_host "$2" || die "bad host name"
            why="$(validate "$1" "$2")" && exit 0; echo "$why"; exit 2 ;;
  version) echo "pft-rollbackgc $VERSION" ;;
  *) die "usage: pft-rollbackgc list|check|retire|collect|pull|validate|version (see the header)" ;;
esac
