#!/usr/bin/env bash
# install.sh: fixture installer (never run).
set -euo pipefail
PULL=0
case "${1:-}" in --pull) PULL=1 ;; "") ;; *) exit 3 ;; esac
echo "install pft-demo.timer (pull=$PULL)"
