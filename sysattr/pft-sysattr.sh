#!/usr/bin/env bash
# pft-sysattr: read-only attribution of kernel (system) CPU on a Post Fiat validator or sentry host.
# Samples /proc and the cgroup v2 tree for --duration seconds and prints a ranked table: host sys%/user%,
# CPU PSI, clone and NET_RX/NET_TX softirq rates, the top system-CPU processes (by comm + unit), per-unit
# cgroup CPU, observed process spawns per unit and per parent, and the docker-proxy vs postfiatd split.
# It changes nothing on the host; the only files it writes are the optional JSON report and textfile.
#
# Usage: pft-sysattr [--duration SEC] [--interval SEC] [--label NAME] [--json FILE] [--textfile FILE]
#                    [--top N] [--exclude-pid PID] [--replay DIR]
#   --duration  sampling window (default 1800)          --interval  seconds between frames (default 5)
#   --json      write the full report as JSON            --textfile  write pft_sysattr_* metrics (atomic);
#                                                                    default none, the node exporter dir is
#                                                                    /var/lib/pft-exporter/textfile
#   --replay    read recorded frames DIR/frame-NNNN/{proc,cgroup} instead of the live host (tests)
#   --exclude-pid  leave PID out of the rankings; the analyzer and this wrapper are always left out
#                  (their cost is printed once on the SELF line)
# Exit codes: 0 report written, 2 error, 3 usage.
# Env: SYSATTR_PY (analyzer, default: sysattr.py next to this script)  DOCKER (docker; container id -> name
#      map, skipped if docker is not usable)
set -uo pipefail
umask 022

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PY="${SYSATTR_PY:-$HERE/sysattr.py}"
DOCKER="${DOCKER:-docker}"

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-3}"; }

args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --duration|--interval|--label|--json|--textfile|--top|--replay|--exclude-pid)
      [ $# -ge 2 ] || { echo "pft-sysattr: $1 needs a value" >&2; exit 3; }
      args+=("$1" "$2"); shift 2 ;;
    *) echo "pft-sysattr: unknown argument: $1" >&2; usage 3 ;;
  esac
done

[ -r "$PY" ] || { echo "pft-sysattr: analyzer not found: $PY" >&2; exit 2; }
command -v python3 >/dev/null || { echo "pft-sysattr: python3 is required" >&2; exit 2; }
[ -r /sys/fs/cgroup/cgroup.controllers ] || { echo "pft-sysattr: cgroup v2 not mounted at /sys/fs/cgroup" >&2; exit 2; }

names="$(mktemp)" || exit 2
trap 'rm -f "$names"' EXIT
if command -v "$DOCKER" >/dev/null 2>&1; then
  "$DOCKER" ps --no-trunc --format '{{.ID}} {{.Names}}' >"$names" 2>/dev/null || : >"$names"
fi

python3 -I "$PY" --names "$names" --exclude-pid "$$" "${args[@]}"
rc=$?
case "$rc" in
  0) exit 0 ;;
  2) exit 3 ;;   # argparse usage error
  *) exit 2 ;;
esac
