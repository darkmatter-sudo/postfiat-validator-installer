#!/usr/bin/env bash
# pft-journalcap: journald retention budget for a Post Fiat node host (validator or sentry).
#
# Usage: sudo pft-journalcap audit [--json] [--window-hours H] [--save-facts FILE]
#        pft-journalcap grade [--json] FACTS.json            (offline, no root)
#        pft-journalcap plan | sudo pft-journalcap apply|rollback [--dry-run] [--purge-data] | sudo pft-journalcap confhash
#        sudo pft-journalcap archive | metrics [--textfile] | pull --host NAME | restore PART... --to DIR
#        pft-journalcap version
#
#  audit    read-only. Measures every journal store on this host (system journal, node-log namespace, the peer's
#           received journals, the compressed security archives) and grades them against the retention targets.
#           See journalcap_audit.py for the facts, the rules and the projection method.
#  grade    re-grades a saved facts file (from --save-facts) offline.
#  plan     prints every file body and every step apply would take (= apply --dry-run).
#  apply    caps the system journal, moves the node-log bridges into their own capped namespace, adds the separately
#           capped peer forwarding pair and the hourly security archive. Backs up every file it writes first;
#           idempotent (a second apply changes nothing). See journalcap_apply.sh.
#  rollback restores every backed-up file byte-identically, removes what apply added (units, UFW rule); keeps the
#           data (namespace journal, received node journals, archive) unless --purge-data.
#  confhash sha256 + mode of every path apply manages (ABSENT when missing) and the UFW rule state.
#  archive  one run of the hourly security archive (journalcap_archive.sh); metrics writes the textfile
#           pft_journalcap_<HOST>.prom (--textfile) or prints it; pull copies the peer's textfile (validator).
#
# Exit codes: 0 ok / every rule PASS, 1 at least one rule FAIL or an action failed, 2 usage error / missing tool /
#             unreadable facts, 3 configuration error.
# Conf: /etc/pft-journalcap.env (root-owned, KEY=value, read as text, never sourced): HOST (validator|sentry),
#       targets (SEC_LOCAL_DAYS, SEC_PEER_DAYS, NODE_LOCAL_DAYS, NODE_PEER_DAYS, NODE_SHARE_MAX, FS_USE_MAX,
#       ARCHIVE_MAX_AGE_H), NODE_IDS, NODE_NAMESPACE (pftnode), SYSTEM_MAX_USE (2500M), NODE_MAX_USE (3G),
#       PEER_NODE_CAP (3G), NODE_PORT (19533), PEER_NODE_DIR, ARCHIVE_DIR, KEEP_DAYS_LOCAL (35), KEEP_DAYS_PEER (16),
#       ARCHIVE_CAP_LOCAL (2G), ARCHIVE_CAP_PEER (2G), TEXTFILE_DIR, PULL_SSH (validator).
#       The peer address, the bridge container names and the TLS keys come from pft-logship (/etc/pft-logship.env).
# Test hooks: PFT_JC_TEST=1 (no root/owner checks) PFT_JC_ROOT (path prefix) PFT_JC_ENV PFT_JC_SYSTEMCTL
#             PFT_JC_JOURNALCTL PFT_JC_UFW PFT_JC_ZSTD PFT_JC_JREMOTE PFT_JC_NOW PFT_JC_LOGSHIP_SRC PFT_JC_PY
set -uo pipefail
umask 022
VERSION=0.2.0
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
[ -f "$HERE/journalcap_audit.py" ] || HERE=/usr/local/lib/pft-journalcap
PY="${PFT_JC_PY:-$HERE/journalcap_audit.py}"
TEST="${PFT_JC_TEST:-}"
R="${PFT_JC_ROOT:-}"
CONF="${PFT_JC_ENV:-$R/etc/pft-journalcap.env}"

die() { echo "pft-journalcap: $1" >&2; exit "${2:-3}"; }
usage() { sed -n '4,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
need_root() { [ -n "$TEST" ] || [ "$(id -u)" -eq 0 ] || die "$1 needs root (journal files and config are root-only)" 2; }
conf_from() { # FILE KEY DEFAULT: last KEY=VALUE from a root-owned file (test mode skips the owner check)
  local v=""
  if [ -f "$1" ] && { [ -n "$TEST" ] || [ "$(stat -c %u "$1")" = 0 ]; }; then
    v="$(sed -n "s/^$2=//p" "$1" | tail -n 1)"; v="${v%\"}"; v="${v#\"}"
  fi
  printf '%s' "${v:-$3}"
}
conf_get() { conf_from "$CONF" "$1" "$2"; }
now_s() { echo "${PFT_JC_NOW:-$(date +%s)}"; }

command -v python3 >/dev/null 2>&1 || die "missing tool python3" 2
cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  audit) need_root audit; exec python3 -I "$PY" audit "$@" ;;
  grade) exec python3 -I "$PY" grade "$@" ;;
  version) echo "pft-journalcap $VERSION"; exit 0 ;;
  plan|apply|rollback|confhash|archive|metrics|pull|restore) ;;
  *) usage ;;
esac

HOST_LABEL="$(conf_get HOST "")"
NODE_NAMESPACE="$(conf_get NODE_NAMESPACE pftnode)"
SYSTEM_MAX_USE="$(conf_get SYSTEM_MAX_USE 2500M)"
NODE_MAX_USE="$(conf_get NODE_MAX_USE 3G)"
PEER_NODE_CAP="$(conf_get PEER_NODE_CAP 3G)"
NODE_PORT="$(conf_get NODE_PORT 19533)"
JOURNAL_ROOT="$(conf_get JOURNAL_ROOT /var/log/journal)"
PEER_NODE_DIR="$JOURNAL_ROOT/$(conf_get PEER_NODE_DIR remote-pftnode)"
PEER_SYS_DIR="$JOURNAL_ROOT/remote"
ARCHIVE_DIR="$(conf_get ARCHIVE_DIR /var/lib/pft-journalcap/archive)"
KEEP_DAYS_LOCAL="$(conf_get KEEP_DAYS_LOCAL 35)"
KEEP_DAYS_PEER="$(conf_get KEEP_DAYS_PEER 16)"
ARCHIVE_CAP_LOCAL="$(conf_get ARCHIVE_CAP_LOCAL 2G)"
ARCHIVE_CAP_PEER="$(conf_get ARCHIVE_CAP_PEER 2G)"
TEXTFILE_DIR="$(conf_get TEXTFILE_DIR /var/lib/pft-exporter/textfile)"
PULL_SSH="$(conf_get PULL_SSH "")"
LS_CONF="$R/etc/pft-logship.env"
PEER_ADDR="$(conf_from "$LS_CONF" PEER_ADDR "")"
SELF_ADDR="$(conf_from "$LS_CONF" SELF_ADDR "")"
BRIDGES="$(conf_from "$LS_CONF" DOCKER_CONTAINERS "")"
LOGSHIP_SRC="${PFT_JC_LOGSHIP_SRC:-$HERE/../logship/pft-logship.sh}"
SYSTEMCTL="${PFT_JC_SYSTEMCTL:-systemctl}"
JOURNALCTL="${PFT_JC_JOURNALCTL:-journalctl}"
UFW="${PFT_JC_UFW:-ufw}"
ZSTD="${PFT_JC_ZSTD:-$(command -v zstd || true)}"
JREMOTE="${PFT_JC_JREMOTE:-/lib/systemd/systemd-journal-remote}"
DRY=0; PURGE_DATA=0; TXT=0; PULL_HOST=""
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --purge-data) PURGE_DATA=1 ;;
    --textfile) TXT=1 ;;
    --host) PULL_HOST="${2:-}"; shift ;;
    *) args+=("$1") ;;
  esac
  shift
done

# shellcheck source=journalcap_apply.sh
. "$HERE/journalcap_apply.sh"
# shellcheck source=journalcap_archive.sh
. "$HERE/journalcap_archive.sh"

write_textfile() { # BODY NAME: atomic replace, the exporter never sees a half-written file
  local d="$R$TEXTFILE_DIR" tmp
  [ -d "$d" ] || die "textfile dir $TEXTFILE_DIR missing (is the pft exporter installed?)" 3
  tmp="$(mktemp "$d/.$2.XXXXXX")" || die "cannot write in $TEXTFILE_DIR" 1
  printf '%s' "$1" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$d/$2"
}
valid_textfile() { # FILE NAME -> 0, or 1 with the reason on stdout
  [ -f "$1" ] || { echo "not a file"; return 1; }
  [ "$(stat -c %s "$1")" -le 32768 ] || { echo "too big"; return 1; }
  awk -v n="$2" 'BEGIN { pre = "{host=\"" n "\"" }
    /^# (HELP|TYPE) pft_journalcap_[a-z_]+ / || /^$/ { next }
    { if (match($0, /^pft_journalcap_[a-z_]+/) == 0 || index(substr($0, RLENGTH + 1), pre) != 1) { print "line " NR ": bad sample"; bad = 1; exit }
      if ($0 !~ /\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/) { print "line " NR ": bad value"; bad = 1; exit }
      if ($0 ~ /^pft_journalcap_up\{/) up = 1 }
    END { if (bad) exit 1; if (!up) { print "no pft_journalcap_up sample"; exit 1 } }' "$1"
}

case "$cmd" in
  plan) do_plan ;;
  apply) [ "$DRY" -eq 1 ] || need_root apply; do_apply ;;
  rollback) [ "$DRY" -eq 1 ] || need_root rollback; do_rollback ;;
  confhash) need_root confhash; do_confhash ;;
  archive) need_root archive; do_archive ;;
  restore) do_restore "${args[@]}" ;;
  metrics)
    need_root metrics
    [[ "$HOST_LABEL" =~ ^(validator|sentry)$ ]] || die "HOST must be validator or sentry ($CONF)" 3
    body="$(python3 -I "$PY" metrics --host "$HOST_LABEL" "${args[@]}")" || {
      body="$(printf '# pft-journalcap: collect failed\npft_journalcap_up{host="%s"} 0' "$HOST_LABEL")"; mrc=1; }
    if [ "$TXT" -eq 1 ]; then write_textfile "$body"$'\n' "pft_journalcap_$HOST_LABEL.prom"; else printf '%s\n' "$body"; fi
    exit "${mrc:-0}" ;;
  pull)
    need_root pull
    [[ "$PULL_HOST" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || die "pull needs --host NAME (e.g. sentry)" 2
    [ -n "$PULL_SSH" ] || die "PULL_SSH not set in $CONF" 3
    tmp="$(mktemp "$R$TEXTFILE_DIR/.pull-journalcap-$PULL_HOST.XXXXXX")" || die "cannot write in $TEXTFILE_DIR" 1
    # shellcheck disable=SC2086 # PULL_SSH is a command line from the root-owned conf
    if ! timeout 30 $PULL_SSH cat -- "$TEXTFILE_DIR/pft_journalcap_$PULL_HOST.prom" > "$tmp" 2>/dev/null </dev/null; then
      rm -f "$tmp"; die "fetch of pft_journalcap_$PULL_HOST.prom failed" 1
    fi
    why="$(valid_textfile "$tmp" "$PULL_HOST")" || { rm -f "$tmp"; die "validation failed: $why" 1; }
    chmod 644 "$tmp" && mv -f "$tmp" "$R$TEXTFILE_DIR/pft_journalcap_$PULL_HOST.prom" ;;
esac
