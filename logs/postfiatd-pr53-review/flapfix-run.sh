#!/usr/bin/env bash
# Supplementary recorded run for the PR #53 review finding: at head 4f71871 the suite the PR
# adds to CI (ripple.app.AmendmentTable) still fails in the UNCHANGED testValidatorFlapping,
# whose 11-validator / "size() - 2" setup assumes the upstream 80% threshold.
# Tries a test-only candidate fix (10 validators, "size() - 3": 7 of 10 yes > floor(10*67/100)=6
# is a majority, 6 of 9 yes > floor(9*67/100)=6 is not), runs the suite, then restores the
# worktree to the head and rebuilds the head binary. Production code is never edited.
# Same container and helpers as review-run.sh. Usage: flapfix-run.sh <worktree> <conan-cache> [jobs]
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; JOBS=${3:-1}
HEAD_SHA=4f7187114ae6c27ef61feddad5cd4ce8c9cfda48
HERE=$(cd "$(dirname "$0")" && pwd)
RUN=$HERE/pr53-run.sh
TEST=src/test/app/AmendmentTable_test.cpp
OUT=$(mktemp -d "$HOME/.cache/pr53flap.XXXXXX")
FAILS=0
GGC='--param ggc-min-expand=10 --param ggc-min-heapsize=65536'
CXXF=$(sed -n 's/^CXX_FLAGS = //p' "$WT/.build/CMakeFiles/postfiatd.dir/flags.make")
x() { printf '$'; printf ' %q' "$@" | sed "s#$HOME#~#g"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
g() { git -C "$WT" "$@"; }
build() { local t0 rc; t0=$(date +%s)
  echo "\$ [container] cmake --build .build -j $JOBS --target postfiatd -- 'CXX_FLAGS=<flags.make> $GGC'"
  "$RUN" "$WT" "$CC_DIR" cmake --build .build -j "$JOBS" --target postfiatd -- "CXX_FLAGS=$CXXF $GGC" > "$OUT/build-$1.txt" 2>&1; rc=$?
  grep -E '(Building CXX|Linking CXX executable|error:)' "$OUT/build-$1.txt" | sed 's#/src/##'
  echo "# build $1 exit=$rc seconds=$(( $(date +%s) - t0 )) postfiatd_sha256=$(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"
  [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
ut() { local label=$1 rc
  echo "\$ [container] .build/postfiatd --unittest=ripple.app.AmendmentTable   # $label"
  "$RUN" "$WT" "$CC_DIR" .build/postfiatd --unittest=ripple.app.AmendmentTable > "$OUT/ut-$label.txt" 2>&1; rc=$?
  grep -E '^#[0-9]+ failed' "$OUT/ut-$label.txt" | sort | uniq -c | sed 's/^ */  x/'
  echo "UT $label exit=$rc | $(grep -E '[0-9]+ cases?, [0-9]+ tests? total, [0-9]+ failures?' "$OUT/ut-$label.txt" | tail -1)"
  return $rc; }
echo "# task_ac62 PR #53 validatorFlapping candidate-fix run start $(date -u +%FT%TZ)"
for f in flapfix-run.sh pr53-run.sh; do echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"; done
check "worktree at head $HEAD_SHA and clean" test "$(g rev-parse HEAD)" = "$HEAD_SHA" -a -z "$(g status --porcelain --untracked-files=no)"
echo "# head binary sha256 $(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"
echo "== 1. candidate test-only change (testValidatorFlapping)"
n=$(perl -0777 -ne 'my $c = () = /makeValidators\(11, table\)|allValidators\.size\(\) - 2\)|thisHoursValidators\.size\(\) - 2;/g; print $c' "$WT/$TEST")
echo "# anchors matched before edit: $n (expected 3)"
check "exactly 3 anchors" test "$n" = 3
perl -0777 -pi -e 's/makeValidators\(11, table\)/makeValidators(10, table)/; s/allValidators\.size\(\) - 2\)/allValidators.size() - 3)/; s/thisHoursValidators\.size\(\) - 2;/thisHoursValidators.size() - 3;/' "$WT/$TEST"
x g diff -U2 -- "$TEST"
check "only the test file changed" test "$(g status --porcelain --untracked-files=no)" = " M $TEST"
build flapfix
ut flapfix
check "AmendmentTable suite passes with the candidate change (0 failures)" grep -qE ' 19 cases, [0-9]+ tests total, 0 failures' "$OUT/ut-flapfix.txt"
x grep -E '^ripple\.app\.AmendmentTable ' "$OUT/ut-flapfix.txt"
echo "== 2. restore the head"
x g checkout -q -- "$TEST"
check "worktree back at head and clean" test "$(g rev-parse HEAD)" = "$HEAD_SHA" -a -z "$(g status --porcelain --untracked-files=no)"
build restored
ut restored
echo "# restored failing cases: $(awk '/^ripple\.app\.AmendmentTable /{c=$2} /^#[0-9]+ failed/{n[c]++} END{for (k in n) print k ":" n[k]}' "$OUT/ut-restored.txt")"
echo "# task_ac62 validatorFlapping candidate-fix run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
