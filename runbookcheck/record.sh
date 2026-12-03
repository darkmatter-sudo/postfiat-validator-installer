#!/usr/bin/env bash
# record.sh: one recorded runbookcheck run for the published logs. Run from anywhere inside the checkout.
# Usage: bash runbookcheck/record.sh LABEL [--root DIR] [--full]
#   LABEL       name printed in the header and the last line (e.g. 01-baseline)
#   --root DIR  audit another checkout (e.g. a worktree at the base commit); default: this checkout
#   --full      also run, on this checkout: promtool test rules for the internals alerts (their descriptions changed
#               with this task) in a pinned throwaway container, docdrift, pytest, ruff check + format --check,
#               a shellcheck pass on the scripts, pft-pubscan on HEAD
# Offline: only a pinned throwaway container (--rm --network none, files mounted read-only) is started; no host,
# live Prometheus/Alertmanager or network is touched. Printed paths are repo-relative.
# Exit: the allowlisted checker's exit code, or 1 when any --full step fails.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
label="${1:?usage: bash runbookcheck/record.sh LABEL [--root DIR] [--full]}"; shift
root=.; full=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="${2:?--root needs a directory}"; shift 2 ;;
    --full) full=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
CHK=(python3 -I runbookcheck/check_runbook.py --root "$root")
# the echoed command shows checkouts as "." / "<base-worktree>" (no local path or user name in published logs)
show() { local s="$*"; [ "$root" != . ] && s="${s//$root/<base-worktree>}"; echo "${s//$PWD/.}"; }
step() { echo; echo "\$ $(show "$@")"; "$@"; local rc=$?; echo "(exit $rc)"; return "$rc"; }

echo "runbookcheck run $label - $(date -u +%FT%TZ)"
echo "this checkout (checker, allow.tsv; sha256 below): HEAD $(git rev-parse HEAD)"
echo "  working tree: $(git status --porcelain | wc -l) changed/untracked path(s)"; git status --porcelain | sed 's/^/    /'
if [ "$root" != . ]; then
  echo "audited tree: separate checkout at HEAD $(git -C "$root" rev-parse HEAD)"
  echo "  working tree: $(git -C "$root" status --porcelain | wc -l) changed/untracked path(s)"
fi
echo "python $(python3 -c 'import platform; print(platform.python_version())') | PyYAML $(python3 -c 'import yaml; print(yaml.__version__)') | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}') | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
sha256sum runbookcheck/check_runbook.py runbookcheck/allow.tsv | sed 's/^/  /'

step "${CHK[@]}" --no-allow
step "${CHK[@]}" --rows; rc=$?
echo; echo "\$ $(show "${CHK[@]}") --json | jq -c .summary"
"${CHK[@]}" --json | jq -c .summary

if [ "$full" = 1 ]; then
  echo; echo "image: $PROM_IMAGE"
  step docker run --rm --network none --entrypoint promtool -v "$PWD/alerts:/w:ro" -w /w "$PROM_IMAGE" \
    test rules internals.tests.yml || rc=1
  step python3 -I docdrift/check_docdrift.py || rc=1
  bt="$(mktemp -d /tmp/runbookcheck-XXXXXX)"   # neutral basetemp: no user name in recorded paths
  step python3 -m pytest -q -p no:cacheprovider --basetemp "$bt/t" runbookcheck/tests || rc=1
  rm -rf "$bt"
  step ruff check --no-cache runbookcheck || rc=1
  step ruff format --check --no-cache runbookcheck || rc=1
  step shellcheck runbookcheck/record.sh runbookcheck/fresh-clone.sh || rc=1
  step pubscan/pft-pubscan --summary tree --repo . --rev HEAD || rc=1
fi
echo; echo "RECORD $label exit $rc"
exit "$rc"
