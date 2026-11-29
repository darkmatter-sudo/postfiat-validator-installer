#!/usr/bin/env bash
# pft-pubscan full suite: lint (shellcheck, ruff check, ruff format --check), pytest, mutation controls, hook demo.
# Run from anywhere; exit 0 only if every stage passes.
set -uo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." || exit 2
export PYTHONDONTWRITEBYTECODE=1
fails=0
stage() { # stage <name> <cmd...>
  echo "== $1: ${*:2}"
  "${@:2}"
  local rc=$?
  echo "-- $1 rc=$rc"
  [[ $rc -eq 0 ]] || fails=$((fails + 1))
}
echo "pubscan suite: $(python3 --version), $(ruff --version), $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
sha256sum pft_pubscan.py pft-pubscan hooks/pre-commit tests/test_pubscan.py tests/mutate.py tests/hook-demo.sh tests/run-tests.sh
stage shellcheck shellcheck pft-pubscan hooks/pre-commit tests/hook-demo.sh tests/run-tests.sh
stage ruff-check ruff check .
stage ruff-format ruff format --check .
stage pytest python3 -m pytest -q -p no:cacheprovider tests/test_pubscan.py
stage mutants python3 -I tests/mutate.py
stage hook-demo bash tests/hook-demo.sh
echo "RESULT: $([[ $fails -eq 0 ]] && echo PASS || echo FAIL) - $fails stage(s) failed"
[[ $fails -eq 0 ]]
