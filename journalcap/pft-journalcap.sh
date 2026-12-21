#!/usr/bin/env bash
# pft-journalcap: journald retention budget for a Post Fiat node host (validator or sentry).
#
# Usage: sudo pft-journalcap audit [--json] [--window-hours H] [--save-facts FILE]
#        pft-journalcap grade [--json] FACTS.json            (offline, no root)
#        pft-journalcap version
#
#  audit  read-only. Measures every journal store on this host (system journal, node-log namespace, the peer's
#         received journals, the compressed security archives) and grades them against the retention targets.
#         See journalcap_audit.py for the facts, the rules and the projection method.
#  grade  re-grades a saved facts file (from --save-facts) offline.
#
# Exit codes: 0 every rule PASS, 1 at least one rule FAIL, 2 usage error / missing tool / unreadable facts.
# Conf: /etc/pft-journalcap.env (optional, KEY=value): targets (SEC_LOCAL_DAYS, SEC_PEER_DAYS, NODE_LOCAL_DAYS,
#       NODE_PEER_DAYS, NODE_SHARE_MAX, FS_USE_MAX, ARCHIVE_MAX_AGE_H), NODE_IDS, NODE_NAMESPACE, ARCHIVE_DIR,
#       KEEP_DAYS_LOCAL, KEEP_DAYS_PEER, ARCHIVE_CAP_LOCAL, ARCHIVE_CAP_PEER. Test hook: PFT_JC_ENV.
set -uo pipefail
VERSION=0.1.0
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PY="${PFT_JC_PY:-$HERE/journalcap_audit.py}"
[ -f "$PY" ] || PY=/usr/local/lib/pft-journalcap/journalcap_audit.py

usage() { sed -n '3,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "pft-journalcap: missing tool python3" >&2; exit 2; }

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  audit)
    [ "$(id -u)" -eq 0 ] || { echo "pft-journalcap: audit needs root (journal files are root-only)" >&2; exit 2; }
    exec python3 -I "$PY" audit "$@" ;;
  grade) exec python3 -I "$PY" grade "$@" ;;
  version) echo "pft-journalcap $VERSION"; exit 0 ;;
  *) usage ;;
esac
