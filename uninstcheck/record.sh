#!/usr/bin/env bash
# record.sh: one recorded uninstcheck run for the published logs. Run from anywhere inside the checkout.
# Usage: bash uninstcheck/record.sh LABEL [--full]
#   LABEL   name printed in the header and the last line (e.g. 01-baseline); the TSV and Markdown reports are
#           written to logs/uninstcheck/LABEL.tsv and LABEL.md
#   --full  also run pytest, ruff check + format --check, shellcheck and pft-pubscan on HEAD
# Offline and read-only: it reads the checkout only (no host, unit, container or network access).
# Exit: the checker's exit code, or 1 when a --full step fails.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
label="${1:?usage: bash uninstcheck/record.sh LABEL [--full]}"; shift
full=0
[ "${1:-}" = --full ] && full=1
out=logs/uninstcheck
mkdir -p "$out"
step() { echo; echo "\$ $*"; "$@"; local rc=$?; echo "(exit $rc)"; return "$rc"; }

echo "uninstcheck run $label - $(date -u +%FT%TZ)"
echo "checkout HEAD $(git rev-parse HEAD) | working tree: $(git status --porcelain -- . ":!$out" | wc -l) changed/untracked path(s) outside $out"
echo "python $(python3 -c 'import platform; print(platform.python_version())') | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}') | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
sha256sum uninstcheck/check_uninst.py uninstcheck/reasons.tsv uninstcheck/installers.tsv | sed 's/^/  /'
echo "add-ons with install.sh: $(find . -mindepth 2 -maxdepth 2 -name install.sh | wc -l) | top-level directories: $(find . -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l)"

echo; echo "== checker (open rows, then summary)"
step python3 -I uninstcheck/check_uninst.py --tsv "$out/$label.tsv" --md "$out/$label.md"
rc=$?
echo "reports: $out/$label.tsv ($(($(wc -l < "$out/$label.tsv") - 1)) rows), $out/$label.md"
echo; echo "== per-class counts (from the TSV)"
awk -F'\t' 'NR > 1 { n[$2]++ } END { for (c in n) printf "  %-18s %d\n", c, n[c] }' "$out/$label.tsv" | sort

if [ "$full" = 1 ]; then
  echo; echo "== code checks"
  bt="$(mktemp -d /tmp/uninstcheck-XXXXXX)"   # neutral basetemp: no user name in recorded paths
  step python3 -m pytest -q -p no:cacheprovider --basetemp "$bt/t" uninstcheck/tests || rc=1
  rm -rf "$bt"
  step ruff check --no-cache uninstcheck || rc=1
  step ruff format --check --no-cache uninstcheck || rc=1
  step shellcheck uninstcheck/record.sh uninstcheck/fresh-clone.sh uninstcheck/ci-redgreen.sh uninstcheck/live/rollbackgc-cycle.sh \
    uninstcheck/jobwatch/case.sh uninstcheck/jobwatch/run-harness.sh || rc=1
  step "${PUBSCAN:-pubscan/pft-pubscan}" --summary tree --repo . --rev HEAD || rc=1
fi
echo; echo "RECORD $label exit $rc"
exit "$rc"
