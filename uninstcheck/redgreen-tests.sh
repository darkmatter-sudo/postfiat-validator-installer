#!/usr/bin/env bash
# Supplementary recorder (task_ae41): step-1 tests and jobwatch harness, red at a200bc8 / green at PIN, from an anonymous clone.
set -uo pipefail
PIN="$1"; BASE=a200bc88405bc55bc50b228478b5c0110a1e614b
W="$(mktemp -d "$HOME/.cache/ae41rg-XXXXXX")"; ME="$(id -un)"
red() { sed -e "s#$W#<tmp>#g" -e "s#$HOME#<home>#g" -e "s#$ME#<user>#g"; }
x() { echo "\$ $*" | red; eval "$*" 2>&1 | red; local rc=${PIPESTATUS[0]}; echo "(exit $rc)"; return "$rc"; }
cd "$W" || exit 2
echo "uninstcheck task_ae41 red/green tests - $(date -u +%FT%TZ) - PIN $PIN - BASE $BASE"
x "git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo"
cd repo || exit 2
x "git checkout -q $PIN && git rev-parse HEAD"
x "git worktree add -q --detach ../base $BASE && git -C ../base rev-parse HEAD"
echo; echo "== step 1 red: PIN's tests against the a200bc8 checker"
mkdir -p ../redtests/tests; cp ../base/uninstcheck/check_uninst.py ../redtests/; cp uninstcheck/tests/test_uninst.py ../redtests/tests/
x "sha256sum ../redtests/check_uninst.py ../base/uninstcheck/check_uninst.py ../redtests/tests/test_uninst.py uninstcheck/tests/test_uninst.py"
x "cd ../redtests && python3 -m pytest -q -p no:cacheprovider --tb=no -rf --basetemp $W/t1 tests; cd ../repo"
echo; echo "== step 1 red: the logship crash at a200bc8"
x "python3 -I ../base/uninstcheck/check_uninst.py --root ../base --addon logship --quiet 2>&1 | tail -n 1"
echo; echo "== step 1 green: PIN's tests against PIN's checker"
x "python3 -m pytest -q -p no:cacheprovider --tb=short -rf --basetemp $W/t2 uninstcheck/tests"
x "python3 -I uninstcheck/check_uninst.py --addon logship --addon docdrift"
echo; echo "== step 2 rollbackgc forget fix: container harness red at a200bc8, green at PIN"
x "bash uninstcheck/jobwatch/run-harness.sh ../base red"; r1=$?
x "bash uninstcheck/jobwatch/run-harness.sh . green"; r2=$?
echo; echo "REDGREEN-TESTS $(git rev-parse --short HEAD) harness_red_rc=$r1 harness_green_rc=$r2"
cd /; rm -rf "$W"
