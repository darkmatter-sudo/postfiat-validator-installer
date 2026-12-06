#!/usr/bin/env bash
# Static consumer analysis for postfiatd PR #44 (step 4): prints line-numbered
# quotes from the pinned merge commit and from main for every consumer of
# areAllSourcesAccessible()/isInitialFetchComplete() and the outage branch.
# Usage: consumer-analysis.sh <postfiatd clone> [merge_sha] [main_sha]
set -euo pipefail
repo=${1:?postfiatd clone}
merge=${2:-91be25b71dba3670635b9a4daf3f20e700dbc82c}
main=${3:-0085a1ff885d6a446369cf73a4430f75af22be55}
cd "$repo"
git fetch -q origin "+refs/pull/44/merge:refs/remotes/origin/pr44merge" main || true
git cat-file -e "$merge^{commit}"
git cat-file -e "$main^{commit}"
F=src/xrpld/app/misc/RemoteExclusionListFetcher.cpp
quote() { # commit path from to
  echo "--- $1:$2 L$3-L$4"
  git show "$1:$2" | awk -v a="$3" -v b="$4" 'NR>=a&&NR<=b{printf "%4d %s\n",NR,$0}'
}
echo "== $(date -u +%FT%TZ) consumer-analysis merge=$merge main=$main"
echo "== call sites of the two accessors at merge (src/, excluding tests)"
git grep -n -E 'areAllSourcesAccessible|isInitialFetchComplete' "$merge" -- src/xrpld
echo "== other fetcher consumers at merge (ExclusionManager, LedgerMaster)"
git grep -n -E 'remoteFetcher_->' "$merge" -- src/xrpld/app/misc/ExclusionManager.cpp
echo "== onAllFetchesComplete outage branches: main (before) vs merge (after)"
quote "$main" "$F" 379 413
quote "$merge" "$F" 379 413
echo "== ValidatorExclusionManager consumers at merge"
quote "$merge" src/xrpld/app/misc/ValidatorExclusionManager.cpp 53 67
quote "$merge" src/xrpld/app/misc/ValidatorExclusionManager.cpp 210 242
echo "== ExclusionManager consumer at merge (reasons only, no accessibility gate)"
quote "$merge" src/xrpld/app/misc/ExclusionManager.cpp 299 326
echo "== accessors and modified flag at merge"
quote "$merge" "$F" 712 736
echo "== writers of lastSuccessfulFetchTime_ / combinedExclusions_ / hasModifications_ at merge"
git grep -n -E 'lastSuccessfulFetchTime_ *=|combinedExclusions_(\.clear| *=)|hasModifications_ *=' "$merge" -- src/xrpld
echo "== production diff base..merge restricted to PR files"
git diff "$main" "$merge" --stat
echo "== end"
