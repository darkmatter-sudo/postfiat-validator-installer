#!/usr/bin/env bash
# Offline record for the guarded accept renewal (task_6de7): lint, every imagescan test, the renewal mutants, the
# alert-rule tests and the repo checks the change touches. No root, no network, no host change.
#   bash imagescan/drill/renew-offline.sh 2>&1 | tee LOG          (repo root, clean tree at the commit under test)
set -uo pipefail
export TZ=UTC
cd "$(git rev-parse --show-toplevel)" || exit 3
ME="$(id -un)"; HN="$(hostname)"
red() { sed -E "s#$HOME#~#g; s#/home/$ME#~#g; s#\b$ME\b#<user>#g; s#$HN#<host>#g"; }
XRC=0; XOUT=""
x() { echo "\$ $*" | red; XOUT="$(bash -o pipefail -c "$*" 2>&1)"; XRC=$?; printf '%s\n' "$XOUT" | red | sed 's/^/  /'; echo "  (exit $XRC)"; }
FAILS=0
check() { if [ "$2" = 0 ]; then echo "CHECK ok   $1${3:+ ($3)}"; else echo "CHECK FAIL $1${3:+ ($3)}"; FAILS=$((FAILS + 1)); fi; }
ok() { [ "$1" = 0 ] && echo 0 || echo 1; }
export TEST_TMPDIR="${TEST_TMPDIR:-$HOME/.cache}"

echo "imagescan accept renewal offline record - $(date -u +%FT%TZ) - HEAD $(git rev-parse HEAD)"
x "git status --short | wc -l"
check "clean tree" "$(ok "$([ "$XOUT" = 0 ] && echo 0)")"
x "python3 --version; python3 -m pytest --version; ruff --version"
x "cd imagescan && sha256sum accept_renew.py pft-imagescan.sh imagescan_lib.py install.sh systemd/pft-imagescan-accept-renew.service systemd/pft-imagescan-accept-renew.timer tests/test_accept_renew.py tests/mutate_renew.py ../alerts/imagescan.rules.yml ../alerts/imagescan.tests.yml ../alerts/alertstats.rules.yml"

echo; echo "== 1. lint"
x "ci/run-local.sh shell | tail -3"
check "shellcheck (CI job 'shell': every shell file in the repo, koalaman/shellcheck v0.8.0 pinned)" "$(ok "$([ "$XRC" = 0 ] && grep -q '^findings: 0$' <<<"$XOUT" && echo 0)")"
x "cd imagescan && ruff check accept_renew.py imagescan_lib.py tests/test_accept_renew.py tests/mutate_renew.py tests/test_imagescan.py"
check "ruff check (imagescan/ruff.toml) on the new and the touched Python files" "$XRC"

echo; echo "== 2. tests"
x "cd imagescan && python3 -m pytest -q -p no:cacheprovider tests/test_accept_renew.py"
check "accept renewal tests: 38 passed" "$(ok "$([ "$XRC" = 0 ] && grep -qE '^38 passed' <<<"$(tail -1 <<<"$XOUT")" && echo 0)")"
x "cd imagescan && python3 -m pytest -q -p no:cacheprovider tests"
check "every imagescan test: 123 passed (85 existing + 38 new)" "$(ok "$([ "$XRC" = 0 ] && grep -qE '^123 passed' <<<"$(tail -1 <<<"$XOUT")" && echo 0)")"
x "cd alertstats && python3 -m pytest -q -p no:cacheprovider tests/test_digest_list.py"
check "alertstats digest list == rules with notify: digest (red on main before this change)" "$XRC"
x "ci/run-local.sh rules | grep -E 'imagescan|alertstats|^RESULT'"
check "CI job 'rules': promtool check + test for every rule file (imagescan + alertstats included)" "$(ok "$([ "$XRC" = 0 ] && grep -q '^RESULT: fails=0 ' <<<"$XOUT" && echo 0)")"
x "ci/run-local.sh uninst | tail -2"
check "CI job 'uninst': uninstcheck open=0 (renewal units documented)" "$(ok "$([ "$XRC" = 0 ] && grep -q 'RESULT: fails=0' <<<"$XOUT" && echo 0)")"
x "for d in fleet docdrift runbookcheck; do ci/run-local.sh pytest \$d | tail -1; done"
check "CI pytest (fleet) + (docdrift) + (runbookcheck): manifest rows, README commands, alert runbook sections" "$(ok "$([ "$XRC" = 0 ] && [ "$(grep -c 'RESULT: fails=0' <<<"$XOUT")" = 3 ] && echo 0)")"

echo; echo "== 3. mutants (accept_renew.py + the accept part of pft-imagescan.sh; a mutant is killed when the suite fails)"
x "cd imagescan && python3 -u tests/mutate_renew.py"
check "renewal mutants: all killed, none missed, none unapplied" "$(ok "$([ "$XRC" = 0 ] && grep -qE '^RESULT: PASS - ([0-9]+)/\1 mutants caught, 0 missed, 0 not applied$' <<<"$XOUT" && echo 0)")"
for a in guard window cap atomic redact; do
  n="$(grep -c "CAUGHT \[$a\]" <<<"$XOUT")"
  check "killed mutants in area '$a': $n" "$(ok "$([ "$n" -ge 1 ] && echo 0)")"
done

echo; echo "RESULT fails=$FAILS"
[ "$FAILS" = 0 ]
