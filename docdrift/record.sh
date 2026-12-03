#!/usr/bin/env bash
# record.sh: one recorded docdrift run from the repo root, for the published logs.
# Usage: bash docdrift/record.sh LABEL [--tests]   (prints only repo-relative paths; nothing on the host changes)
#   1. header: UTC time, HEAD, working-tree status, tool versions, sha256 of checker + allowlist
#   2. raw scan without the allowlist, then the scan with docdrift/allow.tsv (text, then a JSON summary)
#   3. --tests: pytest, ruff check, ruff format --check on the docdrift Python files
# Exit: the allowlisted scan's exit code, or the first failing test/lint step with --tests.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
label="${1:?usage: bash docdrift/record.sh LABEL [--tests]}"; tests="${2:-}"
PY=(docdrift/check_docdrift.py docdrift/tests/test_docdrift.py)
step() { echo; echo "\$ $*"; "$@"; local rc=$?; echo "(exit $rc)"; return "$rc"; }
echo "docdrift run $label - $(date -u +%FT%TZ)"
echo "HEAD $(git rev-parse HEAD)"
echo "working tree: $(git status --porcelain | wc -l) changed/untracked path(s)"; git status --porcelain | sed 's/^/  /'
echo "python $(python3 -c 'import platform; print(platform.python_version())') | $(ruff --version) | pytest $(python3 -m pytest --version 2>&1 | awk '{print $2}')"
sha256sum docdrift/check_docdrift.py docdrift/allow.tsv | sed 's/^/  /'
step python3 -I docdrift/check_docdrift.py --no-allow
step python3 -I docdrift/check_docdrift.py; rc=$?
echo; echo "\$ python3 -I docdrift/check_docdrift.py --json | jq -c .summary"
python3 -I docdrift/check_docdrift.py --json | jq -c .summary
if [ "$tests" = --tests ]; then
  bt="$(mktemp -d /tmp/docdrift-XXXXXX)"   # neutral basetemp: no user name in recorded paths
  step python3 -m pytest -q -p no:cacheprovider --basetemp "$bt/t" docdrift/tests || rc=1
  rm -rf "$bt"
  step ruff check --no-cache "${PY[@]}" || rc=1
  step ruff format --check --no-cache "${PY[@]}" || rc=1
fi
echo; echo "RECORD $label exit $rc"
exit "$rc"
