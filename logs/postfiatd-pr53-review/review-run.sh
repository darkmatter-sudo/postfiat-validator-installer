#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatd PR #53 ("amendment vote replay order
# regression test"): head 4f71871 vs base 0085a1f. Runs after the full head build
# (run-build.sh, 01-build.log) against the same worktree and Conan cache:
#   1. pins: head/base SHAs, base..head name-status, production code identical outside the test
#   2. head: ripple.app.AmendmentTable + every suite pr-check.yml runs, per-suite case/test/failure counts
#   3. base 0085a1f with its own test file ("before"), then only the PR test file swapped onto
#      base ("after"); the three re-thresholded boundary tests with their assertion lines
#   4. temporary mutants of AmendmentTable.cpp (never committed): M1 threshold 67 -> 80,
#      M2 order-dependent tally (drop the last validation in arrival order), M3 '>' -> '>='
#   5. byte identity of AmendmentTable.cpp/.h vs XRPLF/rippled 2.5.0 (1e01cd34)
#   6. worktree restored to the head, clean
#   7. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# All compiles and test runs happen in the throwaway pr53-build:24.04 container (pr53-run.sh).
# Usage: review-run.sh <worktree> <conan-cache-dir> [jobs]   (stdout; the caller tees it to a log)
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; JOBS=${3:-3}
HEAD_SHA=4f7187114ae6c27ef61feddad5cd4ce8c9cfda48
BASE_SHA=0085a1ff885d6a446369cf73a4430f75af22be55
RIPPLED_TAG=2.5.0
HERE=$(cd "$(dirname "$0")" && pwd)
RUN=$HERE/pr53-run.sh
TEST=src/test/app/AmendmentTable_test.cpp
PROD=src/xrpld/app/misc/detail/AmendmentTable.cpp
PRODH=src/xrpld/app/misc/AmendmentTable.h
OUT=$(mktemp -d "$HOME/.cache/pr53rec.XXXXXX")
FAILS=0
GGC='--param ggc-min-expand=10 --param ggc-min-heapsize=65536'
CXXF=$(sed -n 's/^CXX_FLAGS = //p' "$WT/.build/CMakeFiles/postfiatd.dir/flags.make")
x() { printf '$'; printf ' %q' "$@" | sed "s#$HOME#~#g"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
g() { git -C "$WT" "$@"; }
# build: incremental rebuild of the postfiatd target in the container
# (CXX_FLAGS = the configured flags.make value + GCC ggc params: garbage-collector tuning only,
# generated code unchanged; keeps one TU under the 4.5 GiB container cap)
build() { local t0 rc; t0=$(date +%s)
  echo "\$ [container] cmake --build .build -j $JOBS --target postfiatd -- 'CXX_FLAGS=<flags.make> $GGC'"
  "$RUN" "$WT" "$CC_DIR" cmake --build .build -j "$JOBS" --target postfiatd -- "CXX_FLAGS=$CXXF $GGC" > "$OUT/build-$1.txt" 2>&1; rc=$?
  grep -E '(Building CXX|Linking CXX executable|error:)' "$OUT/build-$1.txt" | sed 's#/src/##'
  echo "# build $1 exit=$rc seconds=$(( $(date +%s) - t0 )) postfiatd_sha256=$(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"
  [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# ut <label> <suite> [expect]: run one suite in the container; expect = pass (default), fail,
# or any (a measurement: the result is reported but never counted as a recorder failure)
ut() { local label=$1 suite=$2 want=${3:-pass} rc sum got
  echo "\$ [container] .build/postfiatd --unittest=$suite   # $label"
  "$RUN" "$WT" "$CC_DIR" .build/postfiatd --unittest="$suite" > "$OUT/ut-$label.txt" 2>&1; rc=$?
  grep -E '^#[0-9]+ failed' "$OUT/ut-$label.txt" | sort | uniq -c | sed 's/^ */  x/'
  sum=$(grep -E '[0-9]+ cases?, [0-9]+ tests? total, [0-9]+ failures?' "$OUT/ut-$label.txt" | tail -1)
  got=$( [ $rc = 0 ] && echo pass || echo fail )
  echo "UT $label suite=$suite exit=$rc result=$got expected=$want | $sum"
  [ "$want" = any ] || [ "$got" = "$want" ] || FAILS=$((FAILS + 1)); return 0; }
# failing test-file lines of one run (unique, sorted)
flines() { grep -oE 'AmendmentTable_test\.cpp\(([0-9]+)\)' "$OUT/ut-$1.txt" | grep -oE '[0-9]+' | sort -nu | tr '\n' ' '; }
# fcases <label>: "case:count" for every case with failed assertions (sorted)
fcases() { awk '/^ripple\.app\.AmendmentTable /{c=$2} /^#[0-9]+ failed/{n[c]++} END{for (k in n) print k ":" n[k]}' "$OUT/ut-$1.txt" | sort | tr '\n' ' ' | sed 's/ $//'; }
# mutate <name> <perl-substitution>: apply exactly one edit to AmendmentTable.cpp
mutate() { local name=$1 expr=$2 n
  n=$(perl -0777 -ne "my \$c = $expr; print \$c + 0" "$WT/$PROD")
  echo "# mutant $name: perl -0777 -pi -e '$expr' $PROD  (matches before edit: $n)"
  [ "$n" = 1 ] || { echo "CHECK FAIL mutant $name pattern"; FAILS=$((FAILS + 1)); return 1; }
  perl -0777 -pi -e "$expr" "$WT/$PROD"
  x g diff -U1 -- "$PROD"; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} image={{.Image}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} image={{.Image}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_ac62 PR #53 review run start $(date -u +%FT%TZ)"
for f in review-run.sh pr53-run.sh run-build.sh build.sh Dockerfile; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
echo "== 0. host and container"
x uname -m
x grep PRETTY_NAME /etc/os-release
x bash -c "lscpu | grep -E '^(Model name|CPU\\(s\\)|Thread|Core|Socket)'; free -b | head -2"
x docker image inspect pr53-build:24.04 --format 'pr53-build:24.04 id={{.Id}}'
# shellcheck disable=SC2016  # expanded inside the container
x "$RUN" "$WT" "$CC_DIR" bash -c 'gcc --version | head -1; cmake --version | head -1; conan --version; echo nproc=$(nproc) mem_limit_bytes=$(cat /sys/fs/cgroup/memory.max)'
live before

echo "== 1. pins"
x git -C "$WT" fetch -q https://github.com/postfiatorg/postfiatd.git pull/53/head main
echo "# worktree HEAD=$(g rev-parse HEAD) expected=$HEAD_SHA match=$([ "$(g rev-parse HEAD)" = "$HEAD_SHA" ] && echo yes || echo NO)"
echo "# current PR head (FETCH_HEAD line 1)=$(head -1 "$WT/.git/FETCH_HEAD" | cut -c1-40)"
echo "# merge-base(HEAD, upstream main)=$(g merge-base HEAD "$(sed -n 2p "$WT/.git/FETCH_HEAD" | cut -c1-40)") expected base=$BASE_SHA"
x g log --format='%H %s' "$BASE_SHA..$HEAD_SHA"
x g diff --name-status "$BASE_SHA" "$HEAD_SHA"
check "production code identical at base and head (diff outside $TEST and .github is empty)" \
  g diff --quiet "$BASE_SHA" "$HEAD_SHA" -- . ":!$TEST" ":!.github"
check "worktree clean before the run" test -z "$(g status --porcelain --untracked-files=no)"
check "head binary exists from the full build" test -x "$WT/.build/postfiatd"
echo "# head postfiatd sha256 $(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"

echo "== 2. head $HEAD_SHA: AmendmentTable + every pr-check.yml suite"
x grep -n -- '--unittest=' "$WT/.github/workflows/pr-check.yml"
mapfile -t SUITES < <(grep -oE -- '--unittest=[A-Za-z0-9_.]+' "$WT/.github/workflows/pr-check.yml" | cut -d= -f2)
echo "# pr-check.yml suites: ${#SUITES[@]}"
for s in "${SUITES[@]}"; do
  case $s in ripple.app.AmendmentTable) ut "head-$s" "$s" any;; *) ut "head-$s" "$s";; esac
done
# Finding (dry run 2026-12-06): at the head the suite the PR adds to CI fails only in the
# UNCHANGED testValidatorFlapping (written for the 80% threshold). Assert exactly that shape.
HEADF=$(fcases head-ripple.app.AmendmentTable)
echo "FINDING head AmendmentTable failing cases: ${HEADF:-none}"
check "head AmendmentTable failures confined to validatorFlapping" bash -c "[[ '$HEADF' =~ ^validatorFlapping:[0-9]+\$ ]]"
echo "# validatorFlapping failing lines at head: $(flines head-ripple.app.AmendmentTable)"
for l in $(flines head-ripple.app.AmendmentTable); do echo "#   L$l: $(sed -n "${l}p" "$WT/$TEST" | sed 's/^ *//')"; done
x grep -n -E 'testValidatorFlapping|flapRateHours : \{|size\(\) - 2\);|expectMajority' "$WT/$TEST"
x grep -n -E 'voteReplayOrderIndependent|detectMajority|lostMajority|changedUNL' "$OUT/ut-head-ripple.app.AmendmentTable.txt"

echo "== 3. base $BASE_SHA: own test file (before), then only the PR test file swapped in (after)"
x g checkout -q --detach "$BASE_SHA"
echo "# worktree HEAD=$(g rev-parse HEAD)"
x g diff --stat "$HEAD_SHA" HEAD
echo "# base test file sha256 $(sha256sum "$WT/$TEST" | cut -c1-64)"
echo "# boundary assertions in the BASE test file (grep -n)"
x grep -n -E 'i < 13\)|i < 15\)|i == 15\)|i < 4\)|validators.size\(\) - 2' "$WT/$TEST"
echo "# threshold constants in the BASE production include (grep -n)"
x grep -n -E 'AmendmentMajorityCalcThreshold' "$WT/include/xrpl/protocol/SystemParameters.h"
build base-own
ut base-own ripple.app.AmendmentTable any
echo "# failing BASE test-file lines: $(flines base-own)"
for l in $(flines base-own); do echo "#   L$l: $(sed -n "${l}p" "$WT/$TEST" | sed 's/^ *//')"; done
x grep -E '^ripple\.app\.AmendmentTable ' "$OUT/ut-base-own.txt"
echo "# case -> failing lines (case header followed by its '#N failed' lines)"
awk '/^ripple\.app\.AmendmentTable /{c=$0} /^#[0-9]+ failed/{print c " :: " $0}' "$OUT/ut-base-own.txt" | sort | uniq -c | sed 's/^ */  x/'
x bash -c "git -C '$WT' show '$HEAD_SHA:$TEST' > '$WT/$TEST'"
echo "# swapped test file sha256 $(sha256sum "$WT/$TEST" | cut -c1-64) (PR head blob)"
x g status --short --untracked-files=no
check "only the test file differs from base" test "$(g status --porcelain --untracked-files=no)" = " M $TEST"
echo "# re-thresholded boundary assertions in the PR test file (grep -n)"
x grep -n -E 'majorityWeek|enableWeek|lostWeek|validators.size\(\) - 4' "$WT/$TEST"
build base-pr
ut base-pr ripple.app.AmendmentTable any
echo "FINDING base+PR-test AmendmentTable failing cases: $(fcases base-pr)"
check "base+PR test: same failing cases as head (production code identical)" test "$(fcases base-pr)" = "$HEADF"
echo "# base+PR test binary vs head binary: production sources identical (CHECK above), see sha256 lines"

echo "== 4. mutants of $PROD (base production + PR test file; restored after each)"
M1='s/postFixAmendmentMajorityCalcThreshold\.num\) \/\s*postFixAmendmentMajorityCalcThreshold\.den\)/80) \/ 100)/g'
# shellcheck disable=SC2016  # perl replacement, not shell
M2='s/(for \(auto const& val : valSet\)\n(\s*)\{\n)/$1$2    if (&val == &valSet.back()) continue;  \/\/ MUTANT M2: drop the last-arriving validation\n/g'
M3='s/return it->second > threshold_;/return it->second >= threshold_;/g'
for m in M1 M2 M3; do
  echo "-- mutant $m"
  case $m in M1) e=$M1;; M2) e=$M2;; M3) e=$M3;; esac
  if mutate "$m" "$e" && build "mut-$m"; then
    ut "mut-$m" ripple.app.AmendmentTable any
    n=$(grep -cE '^#[0-9]+ failed' "$OUT/ut-mut-$m.txt")
    mf=$(fcases "mut-$m")
    # baseline = the unmutated head/base+PR failing cases (validatorFlapping); a mutant is CAUGHT
    # only if its failing-case set differs from that baseline
    echo "MUTANT $m verdict=$([ "$mf" != "$HEADF" ] && echo CAUGHT || echo SURVIVED) failed_assertions=$n failing_cases=[${mf:-none}] baseline=[$HEADF] failing_lines=$(flines "mut-$m")"
    awk '/^ripple\.app\.AmendmentTable /{c=$0} /^#[0-9]+ failed/{print c}' "$OUT/ut-mut-$m.txt" | sort | uniq -c | sed 's/^ */  x/'
  fi
  x g checkout -q -- "$PROD"
  check "$PROD restored after $m" g diff --quiet -- "$PROD"
done
build restored
ut restored ripple.app.AmendmentTable any
check "restored: same failing cases as head" test "$(fcases restored)" = "$HEADF"

echo "== 5. byte identity vs XRPLF/rippled $RIPPLED_TAG"
x git ls-remote https://github.com/XRPLF/rippled.git "refs/tags/$RIPPLED_TAG" "refs/tags/$RIPPLED_TAG^{}"
RSHA=$(git ls-remote https://github.com/XRPLF/rippled.git "refs/tags/$RIPPLED_TAG^{}" | cut -c1-40)
[ -n "$RSHA" ] || RSHA=$(git ls-remote https://github.com/XRPLF/rippled.git "refs/tags/$RIPPLED_TAG" | cut -c1-40)
echo "# rippled $RIPPLED_TAG commit=$RSHA starts_with_1e01cd34=$(case $RSHA in 1e01cd34*) echo yes;; *) echo NO;; esac)"
for f in "$PROD" "$PRODH"; do
  x curl -fsS -o "$OUT/rippled-$(basename "$f")" "https://raw.githubusercontent.com/XRPLF/rippled/$RSHA/$f"
  r=$(sha256sum "$OUT/rippled-$(basename "$f")" | cut -c1-64)
  b=$(g show "$BASE_SHA:$f" | sha256sum | cut -c1-64)
  h=$(g show "$HEAD_SHA:$f" | sha256sum | cut -c1-64)
  echo "BYTES $f rippled=$r base=$b head=$h identical=$([ "$r" = "$b" ] && [ "$b" = "$h" ] && echo yes || echo NO)"
done
echo "# the threshold constants live in SystemParameters.h, not in these two files:"
x curl -fsS -o "$OUT/rippled-SystemParameters.h" "https://raw.githubusercontent.com/XRPLF/rippled/$RSHA/include/xrpl/protocol/SystemParameters.h"
x grep -n 'AmendmentMajorityCalcThreshold' "$OUT/rippled-SystemParameters.h"
x bash -c "git -C '$WT' show '$BASE_SHA:include/xrpl/protocol/SystemParameters.h' | grep -n AmendmentMajorityCalcThreshold"

echo "== 6. restore the worktree to the head"
x g checkout -q -- "$TEST"
x g checkout -q --detach "$HEAD_SHA"
check "worktree back at head and clean" test "$(g rev-parse HEAD)" = "$HEAD_SHA" -a -z "$(g status --porcelain --untracked-files=no)"
live after
echo "# raw per-step outputs kept in ${OUT/#$HOME/~} (build-*.txt, ut-*.txt; published under raw/)"
echo "# task_ac62 PR #53 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
