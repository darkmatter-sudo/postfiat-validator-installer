#!/usr/bin/env bash
# Recorded fresh public clone of darkmatter-sudo/postfiat-validator-installer at a pinned
# commit: checks the published PR #53 review files against SHA256SUMS, syntax-checks the
# scripts, reads the headline lines of the recorded logs, and re-checks the byte-identity
# verdict from an anonymous clone of postfiatd and raw files of XRPLF/rippled 2.5.0.
# Usage: fresh-clone.sh <pinned-commit-sha>   (caller tees stdout to 04-fresh-clone.log)
set -uo pipefail
PIN=${1:?pinned commit}
HEAD_SHA=4f7187114ae6c27ef61feddad5cd4ce8c9cfda48
BASE_SHA=0085a1ff885d6a446369cf73a4430f75af22be55
DIR=logs/postfiatd-pr53-review
WORK=$(mktemp -d "$HOME/.cache/pr53fc.XXXXXX")
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_ac62 fresh public clone start $(date -u +%FT%TZ)"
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
x grep -n -E '^(== .*run-build (start|end)|gcc |cmake version|Conan version|nproc=|cmake_build_seconds|conan_install_seconds)' 01-build.log
x grep -n -E '^(UT |FINDING |MUTANT |BYTES |CHECK |# rippled |# task_ac62 PR #53 review run end)' 02-review-run.log
x grep -n -E '^(FINDING |UT |CHECK |# task_ac62 validatorFlapping candidate-fix run end)' 03-flapfix-run.log
echo "# CHECK FAIL lines in 02: $(grep -c '^CHECK FAIL' 02-review-run.log) in 03: $(grep -c '^CHECK FAIL' 03-flapfix-run.log)"
echo "== byte identity re-check from anonymous sources"
cd "$WORK" || exit 2
x git clone -q --filter=blob:none --no-checkout https://github.com/postfiatorg/postfiatd.git pfd
x git -C pfd fetch -q origin pull/53/head "$BASE_SHA"
RSHA=$(git ls-remote https://github.com/XRPLF/rippled.git 'refs/tags/2.5.0^{}' | cut -c1-40)
[ -n "$RSHA" ] || RSHA=$(git ls-remote https://github.com/XRPLF/rippled.git refs/tags/2.5.0 | cut -c1-40)
echo "# rippled 2.5.0 commit=$RSHA"
for f in src/xrpld/app/misc/detail/AmendmentTable.cpp src/xrpld/app/misc/AmendmentTable.h; do
  r=$(curl -fsS "https://raw.githubusercontent.com/XRPLF/rippled/$RSHA/$f" | sha256sum | cut -c1-64)
  b=$(git -C pfd show "$BASE_SHA:$f" | sha256sum | cut -c1-64)
  h=$(git -C pfd show "$HEAD_SHA:$f" | sha256sum | cut -c1-64)
  ok=$([ "$r" = "$b" ] && [ "$b" = "$h" ] && echo yes || echo NO)
  echo "BYTES $f rippled=$r base=$b head=$h identical=$ok"
done
cd / && rm -rf "$WORK"
echo "# task_ac62 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
