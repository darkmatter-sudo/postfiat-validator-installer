#!/usr/bin/env bash
# Recorded fresh public clone of darkmatter-sudo/postfiat-validator-installer at a pinned
# commit: checks the published PR #44 review files against SHA256SUMS, syntax-checks the
# scripts, reads the headline lines of the recorded logs, and re-checks the pins from an
# anonymous clone of postfiatd (merge parents = main + PR head; the PR files are
# byte-identical at the PR head and the merge, so head-pinned blob URLs show the tested code).
# Usage: fresh-clone.sh <pinned-commit-sha>   (caller tees stdout to 04-fresh-clone.log)
set -uo pipefail
PIN=${1:?pinned commit}
MERGE_SHA=91be25b71dba3670635b9a4daf3f20e700dbc82c
MAIN_SHA=0085a1ff885d6a446369cf73a4430f75af22be55
HEAD_SHA=36e1a080c651d812786791aa516d0de6fc7e5d23
DIR=logs/postfiatd-pr44-review
WORK=$(mktemp -d "$HOME/.cache/pr44fc.XXXXXX")
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_21e7 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
x git clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
cd repo || exit 2
x git checkout -q "$PIN"
echo "# HEAD=$(git rev-parse HEAD) pin=$PIN match=$([ "$(git rev-parse HEAD)" = "$PIN" ] && echo yes || echo NO)"
x git log -1 --format='%H parent=%P %cI %s'
x git ls-tree -r --name-only HEAD -- "$DIR"
cd "$DIR" || exit 2
x cat SHA256SUMS
x sha256sum -c SHA256SUMS
for f in *.sh; do x bash -n "$f"; done
echo "# headline lines of the recorded logs (grep -n)"
x grep -n -E '^(== .*run-build (start|end)|gcc |cmake version|Conan version|nproc=|cmake_build_seconds|conan_install_seconds|exit=)' 01-build.log
x grep -n -E '^(UT |RED |MUTANT |CHECK |# worktree HEAD|# task_21e7 PR #44 review run end)' 02-review-run.log
echo "# CHECK FAIL lines in 02: $(grep -c '^CHECK FAIL' 02-review-run.log)"
echo "== pin re-check from an anonymous postfiatd clone"
cd "$WORK" || exit 2
x git clone -q --filter=blob:none --no-checkout https://github.com/postfiatorg/postfiatd.git pfd
x git -C pfd fetch -q origin pull/44/head pull/44/merge "$MAIN_SHA"
echo "# current PR head=$(git ls-remote https://github.com/postfiatorg/postfiatd.git refs/pull/44/head | cut -c1-40) reviewed=$HEAD_SHA"
if git -C pfd cat-file -e "$MERGE_SHA^{commit}" 2>/dev/null; then
  p=$(git -C pfd rev-parse "$MERGE_SHA^1" "$MERGE_SHA^2" | tr '\n' ' ')
  echo "PARENTS $MERGE_SHA = $p expected=$MAIN_SHA $HEAD_SHA match=$([ "$p" = "$MAIN_SHA $HEAD_SHA " ] && echo yes || echo NO)"
  for f in $(git -C pfd diff --name-only "$MAIN_SHA" "$HEAD_SHA" -- src/xrpld/app/misc/RemoteExclusionListFetcher.cpp src/xrpld/app/misc/RemoteExclusionListFetcher.h src/test/app/RemoteExclusionListFetcher_test.cpp); do
    h=$(git -C pfd rev-parse "$HEAD_SHA:$f"); m=$(git -C pfd rev-parse "$MERGE_SHA:$f")
    echo "BLOB $f head=$h merge=$m identical=$([ "$h" = "$m" ] && echo yes || echo NO)"
  done
else
  echo "# merge $MERGE_SHA no longer served by GitHub (refs/pull/44/merge moved); parents recorded in 02-review-run.log"
fi
cd / && rm -rf "$WORK"
echo "# task_21e7 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
