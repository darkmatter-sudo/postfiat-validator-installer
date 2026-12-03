#!/usr/bin/env bash
# pft-demo: fixture tool for docdrift tests (never run).
# Usage: pft-demo audit|apply|version [--json] [--yes]
set -euo pipefail
DEMO_DIR="${DEMO_DIR:-/var/lib/pft-demo}"
helper() { if [ "$1" = inner ]; then echo "function argument, not a subcommand"; fi; }
cmd="${1:-}"; shift || true
JSON=0; YES=0
while [ $# -gt 0 ]; do
  case "$1" in --json) JSON=1 ;; --yes) YES=1 ;; *) echo "unknown argument: $1" >&2; exit 3 ;; esac; shift
done
if [ "$cmd" = version ]; then echo "pft-demo 1"; exit 0; fi
case "$cmd" in
  audit) echo "audit $DEMO_DIR $JSON" ;;
  apply) [ "$YES" = 1 ] || exit 4; helper inner ;;
  *) echo "usage: pft-demo audit|apply|version" >&2; exit 3 ;;
esac
