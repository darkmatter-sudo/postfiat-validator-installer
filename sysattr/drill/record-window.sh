#!/usr/bin/env bash
# Record one sysattr window for the evidence logs: a header (UTC time, role, commit, sha256 of the tool files,
# node state and peers, the exact command), the full pft-sysattr table, the JSON report, and the exit code.
# Output is redacted (IPv4 addresses, home paths) before it reaches stdout; tee it into logs/.
# Usage: sudo drill/record-window.sh ROLE LABEL [DURATION] [INTERVAL]    (ROLE = validator | sentry)
# Env: RPC_CONTAINER (postfiatd on the validator, postfiatd-sentry on the sentry)  COMMIT (shown in the header)
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
ROLE="${1:?role}"; LABEL="${2:?label}"; DUR="${3:-1800}"; IVL="${4:-2}"
case "$ROLE" in validator) C="${RPC_CONTAINER:-postfiatd}" ;; sentry) C="${RPC_CONTAINER:-postfiatd-sentry}" ;; *) echo "role?" >&2; exit 3 ;; esac
red() { sed -E 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<redacted-ip>/g; s#/home/[^/ ]+#~#g'; }
node() {
  docker exec "$C" curl -s --max-time 10 http://localhost:5005/ -X POST -H 'Content-Type: application/json' \
    -d '{"method":"server_info","params":[{}]}' 2>/dev/null | jq -r '.result.info | "server_state=\(.server_state) peers=\(.peers) build=\(.build_version) uptime_s=\(.uptime)"'
}
out="$(mktemp -d -p "${TMPDIR:-/root}")" || exit 2
trap 'rm -rf "$out"' EXIT
{
  echo "# pft-sysattr recorded window: role=$ROLE label=$LABEL duration=${DUR}s interval=${IVL}s"
  echo "# start_utc=$(date -u +%FT%TZ) commit=${COMMIT:-unknown} kernel_cpus=$(nproc)"
  (cd "$HERE" && sha256sum pft-sysattr.sh sysattr.py | sed 's/^/# sha256 /')
  echo "# node_before $(node)"
  echo "# vmstat_before: $(vmstat 1 2 | tail -1 | awk '{print "us="$13" sy="$14" id="$15" wa="$16}')  psi_cpu: $(head -1 /proc/pressure/cpu)"
  echo "\$ pft-sysattr --duration $DUR --interval $IVL --label $LABEL --json $LABEL.json --textfile $LABEL.prom --top 15"
} | red
"$HERE/pft-sysattr.sh" --duration "$DUR" --interval "$IVL" --label "$LABEL" --json "$out/r.json" --textfile "$out/r.prom" --top 15 2>&1 | red
rc=${PIPESTATUS[0]}
{
  echo "# rc=$rc end_utc=$(date -u +%FT%TZ)"
  echo "# node_after $(node)"
  echo "# --- JSON report ---"
  cat "$out/r.json" 2>/dev/null
  echo "# --- textfile metrics ---"
  cat "$out/r.prom" 2>/dev/null
  echo "# RESULT rc=$rc"
} | red
exit "$rc"
