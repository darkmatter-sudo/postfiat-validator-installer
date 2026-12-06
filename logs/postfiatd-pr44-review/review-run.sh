#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatd PR #44 ("Mark remote exclusion sources
# inaccessible after total outage"): GitHub test-merge 91be25b (main 0085a1f + PR head 36e1a08).
# Runs after the full merge build (run-build.sh, 01-build.log) against the same worktree and
# Conan cache:
#   1. pins: merge parents, PR files, main's commits since the PR base touch none of the PR files
#   2. merge: the new ripple.app.RemoteExclusionListFetcher suite + every suite pr-check.yml runs
#   3. red control: main's unchanged RemoteExclusionListFetcher.cpp + the PR test file (the PR
#      header adds only the test friend declaration) -> the new suite must fail
#   4. temporary mutants of RemoteExclusionListFetcher.cpp (never committed), each CAUGHT/SURVIVED
#   5. main 0085a1f: worktree content = main's tree (PR files reverted, new test removed), every
#      pr-check.yml suite again; each suite classified as same-as-main or new
#   6. worktree restored to the merge commit, clean
#   7. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
# git HEAD stays at the merge commit for the whole run: postfiatd's CMakeLists.txt puts
# `git rev-parse HEAD` into every target's compile definitions (GIT_COMMIT_HASH), so a checkout of
# another commit would force a full ~6 h rebuild. Steps 3-5 therefore swap file CONTENTS only and
# prove the tree content with git diff against the commit they stand for.
# All compiles and test runs happen in the throwaway container (pr44-run.sh).
# Usage: review-run.sh <worktree> <conan-cache-dir> [jobs]   (stdout; the caller tees it to a log)
set -uo pipefail
WT=${1:?worktree}; CC_DIR=${2:?conan cache}; JOBS=${3:-1}
MERGE_SHA=91be25b71dba3670635b9a4daf3f20e700dbc82c
MAIN_SHA=0085a1ff885d6a446369cf73a4430f75af22be55
HEAD_SHA=36e1a080c651d812786791aa516d0de6fc7e5d23
PRBASE_SHA=e395f28259ba8174c56fb2956683fb1ed4b952ba
HERE=$(cd "$(dirname "$0")" && pwd)
RUN=$HERE/pr44-run.sh
SUITE=ripple.app.RemoteExclusionListFetcher
TEST=src/test/app/RemoteExclusionListFetcher_test.cpp
PROD=src/xrpld/app/misc/RemoteExclusionListFetcher.cpp
PRODH=src/xrpld/app/misc/RemoteExclusionListFetcher.h
OUT=$(mktemp -d "$HOME/.cache/pr44rec.XXXXXX")
FAILS=0
UT_TIMEOUT=${UT_TIMEOUT:-300}  # per suite run; the slowest pr-check.yml suite takes ~47 s
x() { printf '$'; printf ' %q' "$@" | sed "s#$HOME#~#g"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
g() { git -C "$WT" "$@"; }
# build <label>: incremental rebuild of the postfiatd target in the container (compile flags as
# configured by 01-build: CMAKE_CXX_FLAGS = GCC ggc params, garbage-collector tuning only)
build() { local t0 rc n; t0=$(date +%s)
  echo "\$ [container] cmake --build .build -j $JOBS --target postfiatd   # $1"
  "$RUN" "$WT" "$CC_DIR" cmake --build .build -j "$JOBS" --target postfiatd > "$OUT/build-$1.txt" 2>&1; rc=$?
  grep -E '(Re-running CMake|Building CXX|Linking CXX executable|error:)' "$OUT/build-$1.txt" | sed 's#/src/##'
  n=$(grep -c 'Building CXX' "$OUT/build-$1.txt")
  echo "# build $1 exit=$rc compiled_tus=$n seconds=$(( $(date +%s) - t0 )) postfiatd_sha256=$(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"
  [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
# ut <label> <suite> [expect]: run one suite in the container; expect = pass (default), fail,
# or any (a measurement: reported, never counted as a recorder failure)
ut() { local label=$1 suite=$2 want=${3:-pass} rc sum got
  echo "\$ [container] .build/postfiatd --unittest=$suite   # $label"
  "$RUN" "$WT" "$CC_DIR" timeout -k 10 "$UT_TIMEOUT" .build/postfiatd --unittest="$suite" > "$OUT/ut-$label.txt" 2>&1; rc=$?
  grep -E '^#[0-9]+ failed' "$OUT/ut-$label.txt" | sort | uniq -c | sed 's/^ */  x/'
  sum=$(grep -E '[0-9]+ cases?, [0-9]+ tests? total, [0-9]+ failures?' "$OUT/ut-$label.txt" | tail -1)
  # 124/137 = killed by the timeout (e.g. the teardown hang measured in hangs()); no summary line then
  if [ $rc = 124 ] || [ $rc = 137 ]; then sum="TIMEOUT after ${UT_TIMEOUT}s (no summary line); failed assertions printed: $(grep -cE '^#[0-9]+ failed' "$OUT/ut-$label.txt")"; fi
  got=$( [ $rc = 0 ] && echo pass || echo fail )
  echo "UT $label suite=$suite exit=$rc result=$got expected=$want | $sum"
  [ "$want" = any ] || [ "$got" = "$want" ] || FAILS=$((FAILS + 1)); return 0; }
# failures <label>: the failure count of a run's summary line
# (a run killed by the timeout has no summary line: count its printed "#N failed" lines instead)
failures() { local n; n=$(grep -oE '[0-9]+ failures?' "$OUT/ut-$1.txt" | tail -1 | grep -oE '[0-9]+')
  if [ -n "$n" ]; then echo "$n"; else grep -cE '^#[0-9]+ failed' "$OUT/ut-$1.txt"; fi; }
# fcases <label> <suite>: "case:count" for every case with failed assertions (sorted)
fcases() { awk -v s="$2" 'index($0, s " ")==1 {c=substr($0, length(s)+2); gsub(/ /, "_", c)} /^#[0-9]+ failed/{n[c]++} END{for (k in n) print k ":" n[k]}' "$OUT/ut-$1.txt" | sort | tr '\n' ' ' | sed 's/ $//'; }
# flines <label>: failing test-file lines of one new-suite run (unique, sorted)
flines() { grep -oE 'RemoteExclusionListFetcher_test\.cpp\(([0-9]+)\)' "$OUT/ut-$1.txt" | grep -oE '[0-9]+' | sort -nu | tr '\n' ' '; }
# hangs <label> <n>: run the new suite n times in ONE container, each under a 20 s timeout, and
# count runs that never exit. Measures the teardown hang seen in the first (aborted) run: the
# suite's cases finish, then ~Env::AppBundle joins an app thread still waiting in
# ApplicationImp::run() (lost wakeup: signalStop notifies without holding stoppingMutex_).
hangs() { local label=$1 n=$2
  echo "\$ [container] $n x timeout -k 5 20 .build/postfiatd --unittest=$SUITE   # hangs-$label"
  # shellcheck disable=SC2016  # expanded inside the container
  "$RUN" "$WT" "$CC_DIR" bash -c 'h=0; f=0; for i in $(seq "$1"); do timeout -k 5 20 .build/postfiatd --unittest="$2" > /tmp/o 2>&1; rc=$?
      nf=$(grep -cE "^#[0-9]+ failed" /tmp/o); printf "run%02d rc=%s failed_assertions=%s\n" "$i" "$rc" "$nf"
      case $rc in 124|137) h=$((h + 1));; esac; [ "$nf" -gt 0 ] && f=$((f + 1)); done
    echo "HANGS label=$3 runs=$1 hung=$h runs_with_failed_assertions=$f"' _ "$n" "$SUITE" "$label" > "$OUT/hangs-$label.txt" 2>&1
  tail -1 "$OUT/hangs-$label.txt"
  grep -E 'rc=(124|137)' "$OUT/hangs-$label.txt" | tr '\n' ' ' | sed 's/^/# hung runs: /;s/$/\n/'; }
# mutate <name> <perl-substitution>: apply exactly one edit to the fetcher .cpp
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
echo "# task_21e7 PR #44 review run start $(date -u +%FT%TZ)"
for f in review-run.sh pr44-run.sh run-build.sh build.sh Dockerfile; do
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
x g fetch -q https://github.com/postfiatorg/postfiatd.git pull/44/head main
echo "# worktree HEAD=$(g rev-parse HEAD) expected=$MERGE_SHA match=$([ "$(g rev-parse HEAD)" = "$MERGE_SHA" ] && echo yes || echo NO)"
echo "# current PR head (FETCH_HEAD line 1)=$(head -1 "$WT/.git/FETCH_HEAD" | cut -c1-40) expected=$HEAD_SHA"
echo "# current upstream main (FETCH_HEAD line 2)=$(sed -n 2p "$WT/.git/FETCH_HEAD" | cut -c1-40) expected=$MAIN_SHA"
x g log -1 --format='merge %H parents %P' "$MERGE_SHA"
check "merge parents = main + PR head" test "$(g log -1 --format=%P "$MERGE_SHA")" = "$MAIN_SHA $HEAD_SHA"
x g diff --name-status "$MAIN_SHA" "$MERGE_SHA"
x g diff --name-status "$PRBASE_SHA" "$HEAD_SHA"
echo "# main's commits since the PR base, and the files they touch"
x g log --format='%H %s' "$PRBASE_SHA..$MAIN_SHA"
x g diff --name-only "$PRBASE_SHA" "$MAIN_SHA"
check "main's commits since the PR base touch none of the PR files" \
  test -z "$(comm -12 <(g diff --name-only "$PRBASE_SHA" "$MAIN_SHA" | sort) <(g diff --name-only "$PRBASE_SHA" "$HEAD_SHA" | sort))"
check "merge = main + exactly the PR's changes (merge vs main diff == PR head vs PR base diff)" \
  test "$(g diff "$MAIN_SHA" "$MERGE_SHA" | sha256sum)" = "$(g diff "$PRBASE_SHA" "$HEAD_SHA" | sha256sum)"
check "worktree clean before the run" test -z "$(g status --porcelain)"
check "merge binary exists from the full build (rebuilt incrementally in step 2)" test -x "$WT/.build/postfiatd"
echo "# merge postfiatd sha256 $(sha256sum "$WT/.build/postfiatd" | cut -c1-64)"

echo "== 2. merge $MERGE_SHA: the new suite + every pr-check.yml suite"
# incremental: the first (aborted) run left the red .cpp compiled into .build; recompile the merge file
build merge
x grep -n -- '--unittest=' "$WT/.github/workflows/pr-check.yml"
mapfile -t SUITES < <(grep -oE -- '--unittest=[A-Za-z0-9_.]+' "$WT/.github/workflows/pr-check.yml" | cut -d= -f2)
echo "# pr-check.yml suites: ${#SUITES[@]}"
ut "merge-$SUITE" "$SUITE"
echo "# case list of the new suite at the merge"
x grep -E "^$SUITE " "$OUT/ut-merge-$SUITE.txt"
for s in "${SUITES[@]}"; do ut "merge-$s" "$s" any; done
echo "# teardown hang rate of the new suite at the merge (all cases pass)"
hangs merge 30

echo "== 3. red control: main's $PROD + the PR test file"
echo "# main vs merge for the two production files (the header change = test friend + whitespace)"
x g diff "$MAIN_SHA" "$MERGE_SHA" -- "$PRODH"
x bash -c "git -C '$WT' show '$MAIN_SHA:$PROD' > '$WT/$PROD'"
check "red tree: $PROD byte-identical to main" test "$(sha256sum < "$WT/$PROD")" = "$(g show "$MAIN_SHA:$PROD" | sha256sum)"
x g status --short
check "red tree: only $PROD differs from the merge" test "$(g status --porcelain)" = " M $PROD"
build red
ut red "$SUITE" fail
echo "RED failing cases: $(fcases red "$SUITE")"
echo "# teardown hang rate of the new suite on the red tree (assertions fail)"
hangs red 30
echo "# failing test-file lines (red): $(flines red)"
for l in $(flines red); do echo "#   L$l: $(sed -n "${l}p" "$WT/$TEST" | sed 's/^ *//')"; done
x g checkout -q -- "$PROD"
check "$PROD restored after the red control" test -z "$(g status --porcelain)"

echo "== 4. mutants of $PROD (merge tree; restored after each)"
# shellcheck disable=SC2016  # perl patterns, not shell
{
K='(sources accessible, keeping existing exclusions";\n)(\s*)allSourcesAccessible_ = false;'
M1="s/$K/\$1\$2allSourcesAccessible_ = true;  \\/\\/ MUTANT M1: outage marked accessible/"
M2="s/$K/\$1\$2cachedLists_.clear();  \\/\\/ MUTANT M2: drop last-good lists\\n\$2allSourcesAccessible_ = false;/"
M3="s/$K/\$1\$2lastSuccessfulFetchTime_ = std::chrono::steady_clock::now();  \\/\\/ MUTANT M3\\n\$2allSourcesAccessible_ = false;/"
M4='s/else if \(initialFetchComplete_\)\n/else if (initialFetchComplete_ \&\& successCount > 0)  \/\/ MUTANT M4: old condition\n/'
M5="s/$K/\$1\$2combinedExclusions_.clear();  \\/\\/ MUTANT M5: drop combined exclusions\\n\$2allSourcesAccessible_ = false;/"
}
for m in M1 M2 M3 M4 M5; do
  echo "-- mutant $m"
  case $m in M1) e=$M1;; M2) e=$M2;; M3) e=$M3;; M4) e=$M4;; M5) e=$M5;; esac
  if mutate "$m" "$e" && build "mut-$m"; then
    ut "mut-$m" "$SUITE" any
    mf=$(fcases "mut-$m" "$SUITE")
    echo "MUTANT $m verdict=$([ -n "$mf" ] && echo CAUGHT || echo SURVIVED) failures=$(failures "mut-$m") failing_cases=[${mf:-none}] failing_lines=$(flines "mut-$m")"
    for l in $(flines "mut-$m"); do echo "#   L$l: $(sed -n "${l}p" "$WT/$TEST" | sed 's/^ *//')"; done
  fi
  x g checkout -q -- "$PROD"
  check "$PROD restored after $m" test -z "$(g status --porcelain)"
done

echo "== 5. main $MAIN_SHA content: every pr-check.yml suite"
for f in "$PROD" "$PRODH"; do x bash -c "git -C '$WT' show '$MAIN_SHA:$f' > '$WT/$f'"; done
x rm "$WT/$TEST"
x g status --short
echo "# tree content vs main (git diff MAIN_SHA against the worktree, tracked files + untracked list)"
check "worktree content == main $MAIN_SHA (no diff, nothing untracked)" \
  bash -c "git -C '$WT' diff --quiet '$MAIN_SHA' && test -z \"\$(git -C '$WT' ls-files --others --exclude-standard)\""
build main
for s in "${SUITES[@]}"; do ut "main-$s" "$s" any; done
echo "# classification: each pr-check.yml suite, merge vs main (failures + failing cases)"
NEW=0
for s in "${SUITES[@]}"; do
  fm=$(failures "merge-$s"); fb=$(failures "main-$s"); cm=$(fcases "merge-$s" "$s"); cb=$(fcases "main-$s" "$s")
  if [ "$fm" = "$fb" ] && [ "$cm" = "$cb" ]; then cls=same-as-main; else cls=NEW; NEW=$((NEW + 1)); fi
  echo "CLASS $s merge_failures=${fm:-?} main_failures=${fb:-?} merge_cases=[${cm:-none}] main_cases=[${cb:-none}] -> $cls"
done
check "no pr-check.yml suite changes result between main and the merge" test "$NEW" = 0

echo "== 6. restore the worktree to the merge"
x g checkout -q -- "$PROD" "$PRODH" "$TEST"
check "worktree back at the merge and clean" test "$(g rev-parse HEAD)" = "$MERGE_SHA" -a -z "$(g status --porcelain)"
live after
echo "# raw per-step outputs kept in ${OUT/#$HOME/~} (build-*.txt, ut-*.txt; published under raw/)"
echo "# task_21e7 PR #44 review run end $(date -u +%FT%TZ) recorder_fails=$FAILS"
[ "$FAILS" = 0 ]
