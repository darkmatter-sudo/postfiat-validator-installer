#!/usr/bin/env bash
# Install / uninstall the ntfyaudit redactor that pft-push (../quiet-alerts, 1.2.0+) runs on every title and message.
#   sudo ./install.sh [--context FILE]   redact_ntfyaudit.py -> /usr/local/lib/pft-ntfyaudit/ (0755). With --context
#       (the merged output of `context_ntfyaudit.sh --merge`, both hosts), writes /etc/pft-ntfyaudit/context.json
#       (root, 0644) with hostnames and usernames ONLY: the secrets list is dropped, because every sender passes its
#       own topic/token at send time (NTFYAUDIT_SECRETS). Without --context an existing context.json is kept; with
#       none the redactor runs pattern classes only (logged). Self-test through the installed copy: a clean line
#       passes unchanged, a TEST-NET address and the first context host name are redacted (neither value printed).
#   sudo ./install.sh --uninstall        removes context.json and the redactor. Refused while the installed pft-push
#       uses the redactor (it would withhold every message): roll pft-push back first.
# The alert bridge (../alerts/run-stack.sh) mounts the repo copy of the redactor and this context.json (optional).
# Afterwards: pft-integrity accept on each host.
# NTFYAUDIT_PREFIX (tests only): a sandbox root prepended to every path; the root check is skipped.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P="${NTFYAUDIT_PREFIX:-}"
LIBDIR="$P/usr/local/lib/pft-ntfyaudit"
REDACT="$LIBDIR/redact_ntfyaudit.py"
CTXDIR="$P/etc/pft-ntfyaudit"
CTX="$CTXDIR/context.json"
PUSH="$P/usr/local/bin/pft-push"
ctx_in=""; uninstall=false
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { echo "ntfyaudit install: $*" >&2; exit 3; }
[ -n "$P" ] || [ "$(id -u)" -eq 0 ] || die "run as root"
while [ $# -gt 0 ]; do
  case "$1" in
    --context) ctx_in="${2:?--context needs a file}"; shift ;;
    --uninstall) uninstall=true ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

if $uninstall; then
  if [ -f "$PUSH" ] && grep -q 'pft-ntfyaudit/redact_ntfyaudit.py' "$PUSH"; then
    die "$PUSH uses $REDACT (would withhold every message): install a pft-push without it first"
  fi
  rm -f "$CTX" "$REDACT"
  rmdir "$CTXDIR" "$LIBDIR" 2>/dev/null || true
  log "removed $CTX and $REDACT"
  exit 0
fi
for c in python3 jq; do command -v "$c" >/dev/null || die "$c missing"; done
[ -z "$ctx_in" ] || [ -r "$ctx_in" ] || die "cannot read $ctx_in"

install -d -m 755 "$LIBDIR"
install -m 755 "$HERE/redact_ntfyaudit.py" "$REDACT.tmp" && mv -f "$REDACT.tmp" "$REDACT"
log "installed $REDACT (sha256 $(sha256sum < "$REDACT" | cut -c1-64))"
if [ -n "$ctx_in" ]; then
  install -d -m 755 "$CTXDIR"
  jq -e '{hostnames: (.hostnames // [] | map(strings)), usernames: (.usernames // [] | map(strings)), secrets: []}
         | select((.hostnames | length) > 0)' "$ctx_in" > "$CTX.tmp" || { rm -f "$CTX.tmp"; die "$ctx_in: not a context with hostnames"; }
  chmod 644 "$CTX.tmp"; mv -f "$CTX.tmp" "$CTX"
  log "wrote $CTX: hostnames=$(jq '.hostnames | length' "$CTX") usernames=$(jq '.usernames | length' "$CTX") secrets=0 (dropped $(jq '.secrets // [] | length' "$ctx_in"))"
fi

# self-test through the installed copy; the context value itself is never printed. Without a context.json the test
# uses an empty one, so a context elsewhere on the box (the default path, under a sandbox prefix) cannot leak in.
use="$CTX"
if [ ! -f "$CTX" ]; then
  use="$(mktemp)"; trap 'rm -f "$use"' EXIT; echo '{}' > "$use"
fi
run() { # redacted text on stdout; a redactor that cannot run (noexec mount, bad context) stops the install
  local out
  out="$(printf '%s' "$1" | NTFYAUDIT_SECRETS="" NTFYAUDIT_CONTEXT="$use" "$REDACT" --field selftest)" \
    || die "self-test: $REDACT failed to run"
  printf '%s' "$out"
}
if [ -f "$CTX" ]; then
  [ "$(stat -c %a "$CTX")" = 644 ] || die "$CTX is not 0644"
  [ "$(jq '.secrets | length' "$CTX")" = 0 ] || die "$CTX holds secrets (re-run with --context)"
  h="$(jq -r '.hostnames[0]' "$CTX")"
  o="$(run "node $h is down")"
  [ "$o" != "node $h is down" ] || die "self-test: context host name not redacted"
  log "self-test: context host name redacted"
else
  o="$(run x)"
  log "no $CTX: pattern classes only (give --context to add host and user names)"
fi
clean="[FIRING] PFTNodeNotFull validator critical"
o="$(run "$clean")"
[ "$o" = "$clean" ] || die "self-test: clean line changed"
o="$(run "peer 192.0.2.7 dropped")"
[ "$o" != "peer 192.0.2.7 dropped" ] || die "self-test: TEST-NET address not redacted"
log "self-test: clean line unchanged, TEST-NET address redacted -> ok"
