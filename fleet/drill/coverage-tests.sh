#!/usr/bin/env bash
# coverage-tests.sh: recorded tests for the manifest-coverage fix. No host is changed (read-only, temp dirs only).
#  1. main-vs-fix: the new test file + fixtures + coverage.tsv from AT, run on a clean checkout of MAIN (expect FAIL
#     naming pft-coredump and postfiat-healthcheck), then on AT itself (expect PASS)
#  2. lint: shellcheck of the changed shell files, ruff check + format --check of the changed python files
#  3. suites: fleet, aptrust and coredump run-tests.sh, all pytest files under fleet/ aptrust/ coredump/
#  4. aptrust mutants O01 + O02 (the default OFFPKG_ALLOW line is the only changed code line)
#   MAIN=<sha> AT=<sha> bash fleet/drill/coverage-tests.sh 2>&1 | tee runlog
set -uo pipefail
MAIN="${MAIN:?}"; AT="${AT:?}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO" || exit 3
W="$(mktemp -d -p "$HOME/.cache" coverage-tests.XXXXXX)"; chmod 755 "$W"; trap 'rm -rf "${W:?}"' EXIT
export TMPDIR="$W/tmp" TEST_TMPDIR="$W/tmp"; mkdir -p "$TMPDIR"
red() { sed -E "s#$W#<scratch>#g; s#/home/[a-z0-9_-]+#~#g; s#$(id -un)#<user>#g; s#\b([0-9]{1,3}\.){3}[0-9]{1,3}\b#<redacted-ip>#g"; }
x() { echo "\$ $*" | red; XOUT="$( (eval "$*") 2>&1 </dev/null)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
gate() { if [ "$1" = 0 ]; then echo "GATE PASS $2"; else echo "GATE FAIL $2"; FAILS=$((FAILS + 1)); fi; }
NEW="fleet/tests/test_manifest_coverage.py fleet/tests/fixtures/inventory-validator.txt fleet/tests/fixtures/inventory-sentry.txt fleet/tests/fixtures/inventory-control-fail.txt fleet/tests/fixtures/inventory-control-pass.txt fleet/coverage.tsv"
echo "coverage tests - $(date -u +%FT%TZ) | MAIN $MAIN | AT $AT | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
x "[ \"\$(git rev-parse HEAD)\" = $AT ] && git status --short -- fleet aptrust coredump | wc -l"
gate "$([ "$XRC" = 0 ] && [ "$XOUT" = 0 ] && echo 0 || echo 1)" "AT checked out, tree clean"
x "git diff --stat $MAIN $AT"

echo "== 1. main vs fix"
x "git worktree add -q --detach $W/main $MAIN && git -C $W/main rev-parse HEAD"
x "cd $W/main && for f in $NEW; do mkdir -p \"\$(dirname \"\$f\")\" && git -C $REPO show $AT:\$f > \$f; done && git status --short"
x "cd $W/main && python3 -m pytest -q -p no:cacheprovider fleet/tests/test_manifest_coverage.py 2>&1 | command grep -E '^(FAILED|E  +(AssertionError|assert|Right|Left|At index))|passed|failed'"
gate "$(command grep -q 'FAILED fleet/tests/test_manifest_coverage.py::test_live_inventories_are_covered' <<< "$XOUT" && command grep -q 'FAILED fleet/tests/test_manifest_coverage.py::test_offpkg_allow_matches_coverage' <<< "$XOUT" && echo 0 || echo 1)" "main + new test: coverage and allowlist tests FAIL"
x "cd $W/main && for r in validator sentry; do python3 fleet/tests/test_manifest_coverage.py \$r fleet/tests/fixtures/inventory-\$r.txt; echo \"\$r rc=\$?\"; done"
gate "$([ "$(command grep -c '^UNCOVERED /usr/local/bin/pft-coredump$' <<< "$XOUT")" = 2 ] && command grep -q '^validator rc=1$' <<< "$XOUT" && command grep -q '^sentry rc=1$' <<< "$XOUT" && echo 0 || echo 1)" "main: pft-coredump UNCOVERED on both hosts (CLI exit 1)"
x "cd $W/main && python3 -c 'import sys; sys.path.insert(0, \"fleet/tests\"); import test_manifest_coverage as t; print(\"missing from OFFPKG_ALLOW:\", sorted({p for p, (k, _r) in t.coverage().items() if t.OFFPKG_DIRS.match(p) and k != \"generated\"} - t.offpkg_allow()))'"
gate "$(command grep -qx "missing from OFFPKG_ALLOW: \['/usr/local/bin/postfiat-healthcheck'\]" <<< "$XOUT" && echo 0 || echo 1)" "main: postfiat-healthcheck missing from aptrust's default OFFPKG_ALLOW"
x "git worktree remove --force $W/main && git worktree prune"
x "python3 -m pytest -q -p no:cacheprovider fleet/tests/test_manifest_coverage.py 2>&1 | tail -1"
gate "$([ "$XRC" = 0 ] && command grep -qE '^[0-9]+ passed' <<< "$XOUT" && echo 0 || echo 1)" "fix: coverage test PASS"
x "for r in validator sentry; do python3 fleet/tests/test_manifest_coverage.py \$r fleet/tests/fixtures/inventory-\$r.txt; echo \"\$r rc=\$?\"; done"
gate "$([ "$(command grep -c ', 0 uncovered$' <<< "$XOUT")" = 2 ] && [ "$(command grep -c ' rc=0$' <<< "$XOUT")" = 2 ] && echo 0 || echo 1)" "fix: both fixtures 0 uncovered (CLI exit 0)"
x "python3 fleet/tests/test_manifest_coverage.py sentry fleet/tests/fixtures/inventory-control-fail.txt"
gate "$([ "$XRC" = 1 ] && [ "$(command grep -c '^UNCOVERED ' <<< "$XOUT")" = 3 ] && echo 0 || echo 1)" "fix: failing control fixture -> 3 UNCOVERED, exit 1"

echo "== 2. lint"
x "shellcheck aptrust/pft-aptrust.sh aptrust/tests/run-tests.sh fleet/drill/coverage-install-run.sh fleet/drill/coverage-tests.sh coredump/pft-coredump.sh && echo shellcheck clean"
gate "$XRC" "shellcheck clean"
x "ruff check fleet/tests/test_manifest_coverage.py aptrust/tests/mutate.py && ruff format --check fleet/tests/test_manifest_coverage.py aptrust/tests/mutate.py"
gate "$XRC" "ruff check + format clean"

echo "== 3. suites"
for s in fleet aptrust coredump; do
  x "bash $s/tests/run-tests.sh 2>&1 | command grep -E '^(FAIL|RESULT)'"
  gate "$([ "$XRC" = 0 ] && command grep -qE '^RESULT: [0-9]+(/[0-9]+)? passed(, 0 failed)?$' <<< "$XOUT" && ! command grep -q '^FAIL' <<< "$XOUT" && echo 0 || echo 1)" "$s suite PASS"
done
x "find fleet aptrust coredump -name 'test_*.py' | sort; python3 -m pytest -q -p no:cacheprovider \$(find fleet aptrust coredump -name 'test_*.py' | sort) 2>&1 | tail -1"
gate "$(command grep -qE '^[0-9]+ passed in' <<< "$XOUT" && echo 0 || echo 1)" "pytest PASS"

echo "== 4. aptrust mutants of the changed default allowlist line"
# mutate.py's documented base (~/.cache): its copies nest two temp levels, and under this script's scratch dir the
# real-gpg tests' agent socket path gets longer than a unix socket allows (3 control FAILs, run 02)
x "TMPDIR=\$HOME/.cache TEST_TMPDIR=\$HOME/.cache python3 -u aptrust/tests/mutate.py --jobs 2 --only O01,O02 2>&1"
gate "$([ "$XRC" = 0 ] && command grep -q '^RESULT: 2 caught, 0 survived, 0 not applied, 0 broken of 2' <<< "$XOUT" && echo 0 || echo 1)" "mutants O01 + O02 caught"
x "sha256sum fleet/manifest.tsv fleet/coverage.tsv fleet/tests/test_manifest_coverage.py fleet/tests/fixtures/*.txt aptrust/pft-aptrust.sh aptrust/tests/run-tests.sh aptrust/tests/mutate.py coredump/pft-coredump.sh fleet/drill/coverage-install-run.sh fleet/drill/coverage-tests.sh"
echo "RESULT: $FAILS gate(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
