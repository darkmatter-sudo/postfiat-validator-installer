#!/usr/bin/env bash
# redgreen.sh: base-versus-fix verification of the docdrift shell-syntax fix (redirections, heredocs, here-strings,
# separators, pipelines, table-cell pipes, <placeholders>, prose apostrophes).
# Usage: bash docdrift/redgreen.sh [BASE [FIX]]   (defaults: BASE ef5f650, the last commit before the fix; FIX HEAD)
# Exports both commits with `git archive` into a temp dir (nothing in the checkout changes) and runs:
#   1. base checker on the base tree: exit 1 with the diskio/README.md:238 '2>&1' false positive (the regression)
#   2. FIX's tests against the base checker + base READMEs: pytest exit 1, every listed red test fails
#   3. fix checker on the fix tree: exit 0, RESULT CLEAN open=0 (corpus), JSON summary
#   4. FIX's full pytest suite on the fix tree: exit 0, 0 failed
#   5. per-rule mutants: each rule of the fix reverted in turn (MUTANTS in the tests) -> the suite without the
#      mutant self-test turns red
#   6. shellcheck on the changed shell scripts, ruff check + ruff format --check on the changed Python files
# Read-only and offline. Temp paths, $HOME and the user name are redacted. Last line: RESULT fails=N; exit 0 iff 0.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
BASE="$(git rev-parse "${1:-ef5f6506e4c232e6b3bdf13be4bd95e122ebb3a6}^{commit}")" || exit 2
FIX="$(git rev-parse "${2:-HEAD}^{commit}")" || exit 2
parent="${DOCDRIFT_RG_PARENT:-${XDG_CACHE_HOME:-$HOME/.cache}}"
mkdir -p "$parent" || exit 2
work="$(mktemp -d "$parent/docdrift-rg-XXXXXX")"
trap 'rm -rf "$work"' EXIT
red() { sed -e "s#$work#<tmp>#g" -e "s#$HOME#<home>#g" -e "s#$(id -un)#<user>#g"; }
fails=0
check() {   # RC DESCRIPTION
  if [ "$1" = 0 ]; then echo "CHECK ok   $2"; else fails=$((fails + 1)); echo "CHECK FAIL $2"; fi
}
PYTEST=(python3 -m pytest -q -p no:cacheprovider -o console_output_style=classic)
PY_CHANGED=(docdrift/check_docdrift.py docdrift/tests/test_docdrift.py)
SH_CHANGED=(docdrift/redgreen.sh docdrift/fresh-clone.sh)
# Tests that must fail on the base checker (one per requested form + the README regression + corpus checks).
RED=(
  "test_split_commands[fd-dup]" "test_split_commands[fd-dup-before-pipe]" "test_split_commands[out]"
  "test_split_commands[append]" "test_split_commands[fd-to-file]" "test_split_commands[both]"
  "test_split_commands[both-append]" "test_split_commands[dup-to-stderr]" "test_split_commands[fd-dup-1-to-2]"
  "test_split_commands[close-fd]" "test_split_commands[in]" "test_split_commands[fd-in]"
  "test_split_commands[read-write]" "test_split_commands[clobber]" "test_split_commands[dup-in]"
  "test_split_commands[glued]" "test_split_commands[redir-before-args]" "test_split_commands[here-string-quoted]"
  "test_split_commands[here-string-word]" "test_split_commands[heredoc-head]"
  "test_split_commands[heredoc-head-dash-quoted]" "test_split_commands[separators]" "test_split_commands[pipeline]"
  "test_split_commands[readme-regression-diskio-238]" "test_redirection_forms_are_not_arguments"
  "test_heredoc_body_skipped_and_checking_resumes[plain]"
  "test_heredoc_body_skipped_and_checking_resumes[dash-quoted-tabs]"
  "test_heredoc_body_skipped_and_checking_resumes[double-quoted-into-pipe]"
  "test_heredoc_body_skipped_and_checking_resumes[two-bodies]"
  "test_this_repository_is_clean" "test_corpus_no_drift_and_no_line_skipped"
  "test_corpus_injected_unknown_subcommand_is_found"
)

echo "docdrift red-green - $(date -u +%FT%TZ)"
echo "BASE $BASE | $(git log -1 --format='%cI %s' "$BASE" | cut -c1-100)"
echo "FIX  $FIX | $(git log -1 --format='%cI %s' "$FIX" | cut -c1-100)"
echo "python $(python3 -c 'import platform; print(platform.python_version())') | $(ruff --version) | pytest $("${PYTEST[@]}" --version 2>&1 | awk '{print $2}') | $(shellcheck --version | sed -n 's/^version: /shellcheck /p')"
mkdir -p "$work/base" "$work/fix" "$work/red"
git archive "$BASE" | tar -x -C "$work/base" || exit 2
git archive "$FIX" | tar -x -C "$work/fix" || exit 2
# red workspace: base tree (checker, READMEs, allow.tsv) + FIX's tests and fixtures
git archive "$BASE" | tar -x -C "$work/red" || exit 2
rm -rf "$work/red/docdrift/tests"
cp -r "$work/fix/docdrift/tests" "$work/red/docdrift/tests"
for t in base fix red; do echo "  $t: docdrift/check_docdrift.py $(sha256sum < "$work/$t/docdrift/check_docdrift.py" | cut -c1-64)"; done
echo "  tests (red + fix): docdrift/tests/test_docdrift.py $(sha256sum < "$work/fix/docdrift/tests/test_docdrift.py" | cut -c1-64)"

echo; echo "== 1. base checker on the base tree"
echo "\$ python3 -I docdrift/check_docdrift.py   (in <tmp>/base)"
out="$(cd "$work/base" && python3 -I docdrift/check_docdrift.py 2>&1)"; rc=$?
grep -E '^DRIFT|^      \||^RESULT' <<<"$out" | red; echo "(exit $rc)"
[ "$rc" = 1 ] && grep -q "^DRIFT diskio/README.md:238: unknown-subcommand \[diskio/drill/dead-rule-fix.sh\] '2'" <<<"$out"
check $? "base: exit 1 with the diskio/README.md:238 unknown-subcommand '2' false positive"

echo; echo "== 2. fix tests against the base checker (expected red)"
echo "\$ ${PYTEST[*]} -rf docdrift/tests   (in <tmp>/red)"
out="$(cd "$work/red" && "${PYTEST[@]}" -rf --basetemp "$work/pt-red" docdrift/tests 2>&1)"; rc=$?
grep -E '^FAILED|passed|failed' <<<"$out" | sed 's/ - .*//' | red; echo "(exit $rc)"
[ "$rc" = 1 ]; check $? "base: pytest exit 1 ($(tail -1 <<<"$out" | red))"
missing=0
for t in "${RED[@]}"; do
  grep -qF "FAILED docdrift/tests/test_docdrift.py::$t" <<<"$out" || { echo "  not red on base: $t"; missing=$((missing + 1)); }
done
check "$missing" "base: all ${#RED[@]} required red tests fail ($missing did not)"

echo; echo "== 3. fix checker on the fix tree (corpus)"
echo "\$ python3 -I docdrift/check_docdrift.py   (in <tmp>/fix)"
out="$(cd "$work/fix" && python3 -I docdrift/check_docdrift.py 2>&1)"; rc=$?
grep -E '^DRIFT|^      \||^RESULT' <<<"$out" | red; echo "(exit $rc)"
[ "$rc" = 0 ] && grep -q '^RESULT CLEAN: .* open=0 ' <<<"$out"; check $? "fix: exit 0, RESULT CLEAN open=0"
echo "\$ python3 -I docdrift/check_docdrift.py --json | jq -c .summary"
(cd "$work/fix" && python3 -I docdrift/check_docdrift.py --json | jq -c .summary)
echo "\$ python3 -I docdrift/check_docdrift.py --no-allow   (raw findings = the allowlisted ones)"
(cd "$work/fix" && python3 -I docdrift/check_docdrift.py --no-allow) | grep -E '^DRIFT|^RESULT' | red

echo; echo "== 4. fix tests on the fix tree (expected green)"
echo "\$ ${PYTEST[*]} -rf docdrift/tests   (in <tmp>/fix)"
out="$(cd "$work/fix" && "${PYTEST[@]}" -rf --basetemp "$work/pt-fix" docdrift/tests 2>&1)"; rc=$?
grep -E '^FAILED|^ERROR|passed|failed' <<<"$out" | red; echo "(exit $rc)"
[ "$rc" = 0 ] && ! grep -qE '[0-9]+ (failed|error)' <<<"$out"; check $? "fix: pytest exit 0 ($(tail -1 <<<"$out" | red))"

echo; echo "== 5. per-rule mutants: revert one rule, run the suite (without the mutant self-test)"
mapfile -t names < <(cd "$work/fix/docdrift/tests" && python3 -c 'import test_docdrift as t; print("\n".join(sorted(t.MUTANTS)))')
for name in "${names[@]}"; do
  m="$work/mut-$name"
  cp -r "$work/fix" "$m"
  (cd "$m/docdrift/tests" && python3 - "$name" <<'PY'
import sys
from pathlib import Path

import test_docdrift as t

src = Path("../check_docdrift.py")
s = src.read_text()
for old, new in t.MUTANTS[sys.argv[1]]:
    assert s.count(old) == 1, old
    s = s.replace(old, new)
src.write_text(s)
PY
  ) || { check 1 "mutant $name: could not apply"; continue; }
  out="$(cd "$m" && "${PYTEST[@]}" --basetemp "$m.pt" -k 'not reverting and not scenario' docdrift/tests 2>&1)"; rc=$?
  echo "MUTANT $name: diff $(diff "$work/fix/docdrift/check_docdrift.py" "$m/docdrift/check_docdrift.py" | grep -c '^[<>]') lines; pytest exit $rc: $(tail -1 <<<"$out" | red)"
  grep -E '^FAILED' <<<"$out" | sed 's/ - .*//; s/^/    /' | head -6 | red
  [ "$rc" = 1 ]; check $? "mutant $name killed (suite red)"
done

echo; echo "== 6. lint on changed files (fix tree)"
echo "\$ shellcheck -x ${SH_CHANGED[*]}"
(cd "$work/fix" && shellcheck -x "${SH_CHANGED[@]}"); check $? "shellcheck ${#SH_CHANGED[@]} scripts"
echo "\$ ruff check --no-cache ${PY_CHANGED[*]}"
(cd "$work/fix" && ruff check --no-cache "${PY_CHANGED[@]}"); check $? "ruff check"
echo "\$ ruff format --check --no-cache ${PY_CHANGED[*]}"
(cd "$work/fix" && ruff format --check --no-cache "${PY_CHANGED[@]}"); check $? "ruff format --check"

echo; echo "RESULT fails=$fails"
[ "$fails" = 0 ]
