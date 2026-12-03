#!/usr/bin/env bash
# compose-drill.sh: run install.sh's own compose step (pinned download, sha256 gate, loopback port rewrite and the
# `docker compose config` check) in a scratch directory, once as shipped and once with a wrong COMPOSE_SHA256.
# Nothing is started: no `docker compose pull/up`, no root, no change to any running node.
# Usage: bash repoguard/compose-drill.sh   (run from inside the checkout)
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
log() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }
export -f log die
# The pinned values and the compose step, cut from install.sh itself (not retyped).
vars="$(grep -E '^(COMPOSE_REF|COMPOSE_SHA256|COMPOSE_URL)=' install.sh)"
body="$(sed -n '/^if \[ -f docker-compose.yml \]; then$/,/^'"'"'$/p' install.sh)"
grep -q 'sha256sum -c' <<<"$body" || die "compose step not found in install.sh"
echo "$vars"
echo "compose step: $(wc -l <<<"$body") lines of install.sh (from 'if [ -f docker-compose.yml ]' to the end of the config check)"
scratch="$(mktemp -d "${HOME}/.cache/compose-drill-XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
run_case() {  # $1 label, $2 optional COMPOSE_SHA256 override
  local dir="$scratch/$1"; mkdir -p "$dir"
  echo; echo "== case $1"
  (cd "$dir" && NETWORK=testnet ADMIN_PORTS="5005 6005 6006 50051" OVERRIDE="${2:-}" bash -c '
    set -euo pipefail
    eval "$1"; [ -n "$OVERRIDE" ] && COMPOSE_SHA256="$OVERRIDE"
    read -r -a ADMIN_PORTS <<<"$ADMIN_PORTS"
    hostname() { echo drill-host; }
    eval "$2"' _ "$vars" "$body" 2>&1 | sed "s|$scratch|<scratch>|g")
  local rc=${PIPESTATUS[0]}
  echo "(exit $rc) files left: $(find "$dir" -mindepth 1 -maxdepth 1 ! -name .env -printf '%f ')"
  return "$rc"
}
run_case shipped; ok=$?
run_case wrong-sha256 "$(printf '0%.0s' {1..64})"; bad=$?
up="$(curl -fsS https://raw.githubusercontent.com/postfiatorg/postfiatd/main/scripts/docker-compose-external-validator.yml | sha256sum | cut -c1-64)"
pin="$(sed -n 's/^COMPOSE_SHA256="\(.*\)"$/\1/p' <<<"$vars")"
echo; echo "upstream main compose sha256 now: $up -> $([ "$up" = "$pin" ] && echo 'same as pin' || echo 'DIFFERS from pin (review upstream change, then update COMPOSE_REF + COMPOSE_SHA256)')"
echo; echo "RESULT: shipped exit $ok (want 0), wrong-sha256 exit $bad (want 1) -> $([ "$ok" = 0 ] && [ "$bad" = 1 ] && echo PASS || echo FAIL)"
[ "$ok" = 0 ] && [ "$bad" = 1 ]
