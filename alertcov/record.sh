#!/usr/bin/env bash
# record.sh: one recorded alertcov run for the published logs. Run from anywhere inside the checkout.
# Usage: bash alertcov/record.sh LABEL [--root DIR] [--full]
#   LABEL       name printed in the header and the last line (e.g. 01-baseline)
#   --root DIR  audit another checkout (e.g. a worktree at the base commit); default: this checkout
#   --full      also run, on this checkout: promtool test rules for every tests file alertcov found, amtool
#               check-config, pytest, ruff check + format --check, shellcheck on this script, pft-pubscan on HEAD
# Only pinned throwaway containers (--rm --network none, files mounted read-only) are started; no host,
# live Prometheus/Alertmanager or network is touched. Printed paths are repo-relative.
# Exit: the allowlisted checker's exit code, or 1 when any --full step fails.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
PROM_IMAGE="prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"
AM_IMAGE="prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
label="${1:?usage: bash alertcov/record.sh LABEL [--root DIR] [--full]}"; shift
root=.; full=0
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="${2:?--root needs a directory}"; shift 2 ;;
    --full) full=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
CHK=(python3 -I alertcov/check_alertcov.py --root "$root")
# the echoed command shows the checkout as "." (no local path or user name in published logs)
step() { local shown="$*"; echo; echo "\$ ${shown//$PWD/.}"; "$@"; local rc=$?; echo "(exit $rc)"; return "$rc"; }

echo "alertcov run $label - $(date -u +%FT%TZ)"
echo "this checkout (checker, intent.tsv, allow.tsv; sha256 below): HEAD $(git rev-parse HEAD)"
echo "  working tree: $(git status --porcelain | wc -l) changed/untracked path(s)"; git status --porcelain | sed 's/^/    /'
if [ "$root" != . ]; then
  echo "audited tree: separate checkout at HEAD $(git -C "$root" rev-parse HEAD)"
  echo "  working tree: $(git -C "$root" status --porcelain | wc -l) changed/untracked path(s)"
fi
echo "python $(python3 -c 'import platform; print(platform.python_version())') | PyYAML $(python3 -c 'import yaml; print(yaml.__version__)') | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}') | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
echo "images: $PROM_IMAGE"
echo "        $AM_IMAGE"
sha256sum alertcov/check_alertcov.py alertcov/intent.tsv alertcov/allow.tsv | sed 's/^/  /'

step "${CHK[@]}" --no-allow
step "${CHK[@]}" --rows; rc=$?
echo; echo "\$ ${CHK[*]} --json | jq -c .summary"
"${CHK[@]}" --json | jq -c .summary

if [ "$full" = 1 ]; then
  mapfile -t tfiles < <("${CHK[@]}" --json | jq -r '.rows | map(.C5 | split(",")) | add | unique[]')
  mapfile -t tdirs < <(printf '%s\n' "${tfiles[@]}" | xargs -n1 dirname | sort -u)
  echo; echo "promtool: ${#tfiles[@]} tests file(s) in ${#tdirs[@]} dir(s)"
  for d in "${tdirs[@]}"; do
    mapfile -t names < <(printf '%s\n' "${tfiles[@]}" | awk -v d="$d" -F/ '{f=$NF; p=substr($0,1,length($0)-length(f)-1)} p==d {print f}')
    step docker run --rm --network none --entrypoint promtool -v "$PWD/$d:/w:ro" -w /w "$PROM_IMAGE" \
      test rules "${names[@]}" || rc=1
  done
  step docker run --rm --network none --entrypoint amtool -v "$PWD/alerts:/w:ro" "$AM_IMAGE" \
    check-config /w/alertmanager.yml || rc=1
  bt="$(mktemp -d /tmp/alertcov-XXXXXX)"   # neutral basetemp: no user name in recorded paths
  step python3 -m pytest -q -p no:cacheprovider --basetemp "$bt/t" alertcov/tests || rc=1
  rm -rf "$bt"
  step ruff check --no-cache alertcov || rc=1
  step ruff format --check --no-cache alertcov || rc=1
  step shellcheck alertcov/record.sh || rc=1
  step pubscan/pft-pubscan --summary tree --repo . --rev HEAD || rc=1
fi
echo; echo "RECORD $label exit $rc"
exit "$rc"
