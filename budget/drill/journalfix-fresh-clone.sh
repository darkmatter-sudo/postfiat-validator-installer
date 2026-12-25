#!/usr/bin/env bash
# journalfix-fresh-clone: anonymous public clone at PIN for the journal result fallback (task_8b07125c), then:
# sha256sum -c of budget/logs/journalfix-SHA256SUMS (published logs + fixtures), the code at PIN = the code at FREEZE
# (only budget/logs and the README's result rows differ; the README diff stat is printed), shellcheck, ruff, the full
# budget test suite and its journal tests by name, the mutant summary + the new/retargeted mutant lines of the published
# mutants log, and the GATE/RESULT lines of the published run log.
# Reads and changes nothing on the host.
#   bash budget/drill/journalfix-fresh-clone.sh PIN FREEZE 2>&1 | tee LOG
# The work dir is a new mktemp dir under ~/.cache, mode 755 (/tmp is noexec here), removed at the end.
set -uo pipefail
PIN="${1:?usage: journalfix-fresh-clone.sh PIN FREEZE}"; FREEZE="${2:?usage: journalfix-fresh-clone.sh PIN FREEZE}"
export TZ=UTC
W="$(mktemp -d -p "$HOME/.cache")"; chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
red() { sed -u -E "s#$HOME#~#g; s#\b$(id -un)\b#<user>#g"; }
x() { echo "\$ $*" | red; ( eval "$*" ) 2>&1 | red; rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
FAILS=0; must() { x "$@" || FAILS=$((FAILS + 1)); }
echo "OS: $(lsb_release -ds) | $(date -u +%FT%TZ) | budget journal-fallback fresh clone at $PIN (freeze $FREEZE) | $(shellcheck --version | sed -n 's/^version: /shellcheck /p') | $(python3 --version) | ruff $(ruff --version | cut -d' ' -f2)"
cd "$W" || exit 3
must "env -u GH_TOKEN -u GITHUB_TOKEN GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 3
must "git checkout -q $PIN && git rev-parse HEAD && test \"\$(git rev-parse HEAD)\" = \"\$(git rev-parse $PIN^{commit})\""
must "test \"\$(git status --short | wc -l)\" = 0 && echo 'worktree clean'"
echo "== published logs + fixtures: sha256"
must "cd budget/logs && sha256sum -c journalfix-SHA256SUMS"
echo "== the code at the pin is the frozen code (only budget/logs + budget/README.md changed since the freeze)"
must "git log -1 --format='freeze %H %cI' $FREEZE; git log -1 --format='pin    %H %cI' $PIN"
must "git diff --name-only $FREEZE $PIN | tee $W/changed.txt; test -s $W/changed.txt && ! grep -qvE '^budget/(logs/|README\\.md\$)' $W/changed.txt && echo 'only budget/logs/ and budget/README.md changed'"
must "git diff --stat $FREEZE $PIN -- budget/README.md"
must "sha256sum budget/budget.py budget/systemd/pft-budget-sampler.service budget/tests/test_budget.py budget/tests/mutate.py budget/drill/journal-fix-run.sh budget/drill/journal-fix-probe.sh budget/drill/journal-fixtures.sh budget/tests/fixtures/journal-*.jsonl"
echo "== static checks"
must "shellcheck budget/*.sh budget/drill/*.sh && echo shellcheck-clean"
must "cd budget && ruff check . && ruff format --check . && echo ruff-clean"
echo "== test suite"
must "cd budget && TMPDIR=$W timeout 900 python3 -m pytest -q -p no:cacheprovider tests -rA </dev/null 2>&1 | grep -E '^(PASSED|FAILED|ERROR) .*(TestJournal|TestTrackerJournal|failed_and_unknown|journal_unprivileged|bad_values|result_of_other)|passed|failed'"
must "cd budget && TMPDIR=$W timeout 900 python3 -m pytest -q -p no:cacheprovider tests </dev/null 2>&1 | tail -n 1 | grep -E '^[0-9]+ passed in'"
echo "== published mutants log (recorded at the freeze) and run log"
must "grep -E '^control|^RESULT' budget/logs/23-mutants.log; grep -E '^J[0-9]+ |^B14 |^B25 |^B34 |^B35 |^B36 |^B43 |^U03 ' budget/logs/23-mutants.log; grep -q '^RESULT: [0-9]* caught, 0 survived, 0 not applied, 0 broken' budget/logs/23-mutants.log"
must "grep -E '^(GATE|journal-fix-run done)' budget/logs/24-journal-fix-rerun.log; ! grep -q '^GATE FAIL' budget/logs/24-journal-fix-rerun.log && grep -q 'RESULT: 0 gate(s) failed -> PASS' budget/logs/24-journal-fix-rerun.log"
echo; echo "journalfix-fresh-clone done $(date -u +%FT%TZ): $FAILS check(s) failed -> $([ "$FAILS" = 0 ] && echo PASS || echo FAIL)"
[ "$FAILS" = 0 ]
