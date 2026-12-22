#!/usr/bin/env bash
# CI gate fresh public clone check: clone the public repo anonymously at PIN and run what the gate runs, plus the
# red/green proof of every fix the gate needed.
#   1. HEAD is PIN; sha256 of the gate's files
#   2. the 22 findings: shellcheck 0.8.0 -S warning WITHOUT -x on every tracked script = 22 x SC2034, all in
#      journalcap/pft-journalcap.sh; the gate's own call (-x -P SCRIPTDIR, follows its source directives) = 0
#   3. all three jobs: ci/run-local.sh all -> RESULT: fails=0
#   4. red/green per fix: put the fix's files back to the fix's parent (red: the named test fails), restore PIN
#      (green: the folder passes), tree clean again
#   5. red/green per folder that needed a runner change, not a code change: script-style suites under plain pytest
#      (red: collection error) vs ci/run-local.sh; suites with temp dirs on this host's noexec /tmp
#      (CI_TMPDIR=/tmp, red: the stubs cannot execute) vs the default CI_TMPDIR
# Needs docker, sudo (run-local's offline namespace), python3 with ci/requirements.txt. Network only for the clone and
# the pinned images if not cached. Prints one CHECK line per check and ends with fails=N; exit 0 only when fails=0.
# usage: ci/fresh-clone.sh PIN [REPO_URL]
set -uo pipefail
pin=${1:?pin sha}
url=${2:-https://github.com/darkmatter-sudo/postfiat-validator-installer.git}
for t in git python3 sha256sum docker sudo mktemp findmnt; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
SC="koalaman/shellcheck:v0.8.0@sha256:4c4427336d2b4bdb054a1e97396fa2e9ca0c329a1f43f831b99bcaae4ac24fcd"
fails=0
# inner tool output is quoted with a "    | " prefix, so only this script's own CHECK lines start a line
q() { sed 's/^/    | /'; }
check() { local name=$1; shift; if "$@"; then echo "CHECK ok   $name"; else echo "CHECK FAIL $name"; fails=$((fails + 1)); fi; }
# scratch under ~/.cache (/tmp is noexec on the hosts), readable for the pinned containers
mkdir -p "$HOME/.cache"
w=$(mktemp -d -p "$HOME/.cache" ci-clone.XXXXXX) || exit 2
chmod 755 "$w"
trap 'rm -rf "$w"' EXIT
echo "FRESH_CLONE_START $(date -u +%FT%TZ) url=$url pin=$pin"
GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q "$url" "$w/repo" || { echo "CHECK FAIL clone"; exit 1; }
cd "$w/repo" || exit 1
git -c advice.detachedHead=false checkout -q "$pin" || { echo "CHECK FAIL checkout"; exit 1; }
echo "HEAD $(git rev-parse HEAD) $(git log -1 --format=%cI)"
check head-is-pin test "$(git rev-parse HEAD)" = "$(git rev-parse "$pin^{commit}")"
echo "--- sha256"
git ls-files ci .github/workflows | LC_ALL=C sort | grep -v '^ci/logs/' | xargs sha256sum | q

echo "--- 2. the 22 shellcheck findings (0.8.0, -S warning, no -x) and the gate's -x call"
ci/list-suites.sh shell > "$w/shell.txt"
echo "tracked shell scripts: $(wc -l < "$w/shell.txt")"
noX="$(tr '\n' '\0' < "$w/shell.txt" | xargs -0 -n 40 docker run --rm --network none -v "$PWD:/mnt:ro" -w /mnt \
  "$SC" -S warning -f gcc 2>&1)"
printf '%s\n' "$noX" | grep -E ': (warning|error): ' > "$w/noX.txt"
q < "$w/noX.txt"
n=$(wc -l < "$w/noX.txt")
echo "findings without -x: $n"
check "without -x: exactly 22 findings" test "$n" -eq 22
check "without -x: all 22 are SC2034 in journalcap/pft-journalcap.sh" \
  test "$(grep -c '^journalcap/pft-journalcap\.sh:[0-9]*:[0-9]*: warning: .*\[SC2034\]$' "$w/noX.txt")" -eq 22
x="$(docker run --rm --network none -v "$PWD:/mnt:ro" -w /mnt "$SC" -S warning -x -P SCRIPTDIR -f gcc \
  journalcap/pft-journalcap.sh 2>&1)"; rc=$?
echo "with -x -P SCRIPTDIR: rc=$rc findings=$(printf '%s' "$x" | grep -cE ': (warning|error): ')"
check "with -x -P SCRIPTDIR: journalcap/pft-journalcap.sh has 0 findings (rc 0)" test "$rc" -eq 0 -a -z "$x"

echo "--- 3. all three jobs: ci/run-local.sh all"
ci/run-local.sh all > "$w/all.txt" 2>&1; rc=$?
q < "$w/all.txt"
check "ci/run-local.sh all exit 0" test "$rc" -eq 0
check "ci/run-local.sh all RESULT: fails=0" grep -qE '^RESULT: fails=0 checks=[0-9]+$' "$w/all.txt"

redgreen() {   # NAME FIX FOLDER EXPECT PATHS...: parent of FIX on PATHS -> red with EXPECT; PIN -> green
  local name=$1 fix=$2 dir=$3 expect=$4; shift 4
  echo "--- 4. red/green $name: $* back to $(git rev-parse --short "$fix^") (parent of $(git rev-parse --short "$fix"))"
  git checkout -q "$fix^" -- "$@"
  ci/run-local.sh pytest "$dir" > "$w/red.txt" 2>&1; rc=$?
  grep -E '^(FAIL|FAILED|ERROR|CHECK|RESULT)' "$w/red.txt" | q
  check "$name red: ci/run-local.sh pytest $dir exit != 0" test "$rc" -ne 0
  check "$name red: reason '$expect'" grep -qF -- "$expect" "$w/red.txt"
  git checkout -q "$pin" -- "$@"
  check "$name: tree clean after restore" test -z "$(git status --porcelain)"
  ci/run-local.sh pytest "$dir" > "$w/green.txt" 2>&1; rc=$?
  grep -E '^(CHECK|RESULT)' "$w/green.txt" | q
  check "$name green: ci/run-local.sh pytest $dir exit 0" test "$rc" -eq 0
}
redgreen roundwatch 2f399a0 roundwatch \
  "FAILED roundwatch/tests/test_roundwatch.py::test_promtool_tests_file_is_generated_from_current_rules" \
  alerts/roundwatch.tests.yml roundwatch/tests/gen_rule_tests.py
redgreen docdrift 8044691 docdrift \
  "FAILED docdrift/tests/test_docdrift.py::test_case_dispatch_inside_main_counts_but_helper_case_does_not" \
  docdrift/check_docdrift.py docdrift/allow.tsv
redgreen runbookcheck 47d182e runbookcheck \
  "FAILED runbookcheck/tests/test_runbook.py::test_real_repo_is_clean" \
  dockerdisk/README.md journalcap/README.md limitwatch/README.md statewatch/README.md
redgreen rebuild f9ff959 rebuild \
  "FAIL stack.list (repo): every fleet add-on has a step -- ['journalcap', 'limitwatch', 'metamon', 'ntfyaudit']" \
  rebuild/stack.list rebuild/exceptions.list

echo "--- 5a. script-style suites: plain pytest (red) vs ci/run-local.sh (green)"
mkdir -p "$w/tmp"
for d in feewatch sysattr; do
  TMPDIR="$w/tmp" python3 -m pytest -q -p no:cacheprovider "$d" > "$w/red.txt" 2>&1; rc=$?
  grep -E '^(ERROR|[0-9]+ error)' "$w/red.txt" | q
  check "$d red: plain pytest exit 2 (collection error)" test "$rc" -eq 2
  check "$d red: reason 'AttributeError: 'NoneType'' at collection" grep -qE "^ERROR $d/tests/test_[a-z_]+\.py - AttributeError: 'NoneType'" "$w/red.txt"
  ci/run-local.sh pytest "$d" > "$w/green.txt" 2>&1; rc=$?
  grep -E '^(CHECK|RESULT)' "$w/green.txt" | q
  check "$d green: ci/run-local.sh pytest $d exit 0" test "$rc" -eq 0
done

echo "--- 5b. temp dirs on a noexec /tmp (CI_TMPDIR=/tmp, red) vs the default CI_TMPDIR (green)"
echo "/tmp mount options: $(findmnt -no OPTIONS /tmp)"
check "/tmp is mounted noexec on this host" grep -qw noexec <<<"$(findmnt -no OPTIONS /tmp)"
# peertls: its pft-maint stub cannot execute, so apply sees no window and refuses; uninstfix: PermissionError on
# its docker stub
for spec in "peertls|REFUSED - no active pft-maint window" "uninstfix|Permission denied"; do
  d=${spec%%|*}; why=${spec#*|}
  CI_TMPDIR=/tmp ci/run-local.sh pytest "$d" > "$w/red.txt" 2>&1; rc=$?
  grep -E '^(FAILED|CHECK|RESULT)' "$w/red.txt" | q
  echo "$d red: lines with '$why': $(grep -cF -- "$why" "$w/red.txt")"
  check "$d red: CI_TMPDIR=/tmp exit != 0" test "$rc" -ne 0
  check "$d red: reason '$why'" grep -qF -- "$why" "$w/red.txt"
  ci/run-local.sh pytest "$d" > "$w/green.txt" 2>&1; rc=$?
  grep -E '^(CHECK|RESULT)' "$w/green.txt" | q
  check "$d green: default CI_TMPDIR exit 0" test "$rc" -eq 0
done
check "tree clean at the end" test -z "$(git status --porcelain)"

echo "FRESH_CLONE_END $(date -u +%FT%TZ)"
echo "CLONE_RESULT fails=$fails"
[ "$fails" -eq 0 ]
