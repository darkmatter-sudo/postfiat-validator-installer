#!/usr/bin/env bash
# Recorded fresh public clones for the postfiatl1v2 PR #395 review:
#   1. anonymous clone of darkmatter-sudo/postfiat-validator-installer at a pinned commit:
#      sha256sum -c SHA256SUMS, syntax checks, headline lines of the recorded run
#   2. anonymous clone of postfiatorg/postfiatl1v2 at the PR head (no review harness):
#      build postfiat-node + the upgrade_top_help test binary in an EMPTY target dir with the
#      published l1v2-cargo.sh, rerun the 5 tests and the head column of the published cases
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
HEAD_SHA=67526f72320671c82bd6a344dffedfbf1a2f312e
DIR=logs/postfiatl1v2-pr395-review
WORK=$(mktemp -d "$HOME/.cache/pr395fc.XXXXXX")
chmod 755 "$WORK"
TGT=pr395-fc-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_0b09 fresh public clone start $(date -u +%FT%TZ)"
cd "$WORK" || exit 2
echo "## 1. evidence repo at $PIN"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
x git -C repo -c advice.detachedHead=false checkout -q "$PIN"
echo "# HEAD=$(git -C repo rev-parse HEAD) pin=$PIN match=$([ "$(git -C repo rev-parse HEAD)" = "$PIN" ] && echo yes || echo NO)"
x git -C repo log -1 --format='%H parent=%P %cI %s'
x git -C repo ls-tree -r --name-only HEAD -- "$DIR"
cd "repo/$DIR" || exit 2
x sha256sum -c SHA256SUMS
for f in review-run.sh l1v2-cargo.sh cases.sh fresh-clone.sh; do x bash -n "$f"; done
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E '^(CHECK |SUMMARY |test result:|# exit=[0-9]+ \(expected|# (head|base|first) postfiat-node sha256|# task_0b09)' 01-review-run.log
echo "# CHECK FAIL lines: $(grep -c '^CHECK FAIL' 01-review-run.log); CASE lines: $(grep -c '^CASE ' 01-review-run.log); CASE MISMATCH lines: $(grep -c '^CASE .* MISMATCH' 01-review-run.log)"
EV="$PWD"
CARGO="$EV/l1v2-cargo.sh"
cd "$WORK" || exit 2

echo "## 2. upstream PR head $HEAD_SHA: build (empty target dir $TGT), 5 tests, head cases"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
x git -C l1v2 fetch -q origin pull/395/head
x git -C l1v2 -c advice.detachedHead=false checkout -q "$HEAD_SHA"
echo "# HEAD=$(git -C l1v2 rev-parse HEAD) = PR head: $([ "$(git -C l1v2 rev-parse HEAD)" = "$HEAD_SHA" ] && echo yes || echo NO); worktree clean: $([ -z "$(git -C l1v2 status --porcelain)" ] && echo yes || echo NO)"
t0=$(date +%s)
echo "\$ l1v2-cargo.sh l1v2 $TGT test --locked -p postfiat-node --test upgrade_top_help --no-run"
"$CARGO" l1v2 "$TGT" test --locked -p postfiat-node --test upgrade_top_help --no-run 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )' | tee norun.txt
rc=${PIPESTATUS[0]}; echo "# exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
exe=$(sed -n 's|.*Executable tests/upgrade_top_help.rs (/target/\(.*\))$|\1|p' norun.txt)
echo "# postfiat-node sha256 $(sha256sum "$HOME/.cache/$TGT/debug/postfiat-node" | cut -c1-64); test binary sha256 $(sha256sum "$HOME/.cache/$TGT/$exe" | cut -c1-64)"
echo "\$ [container --network none] /target/$exe --test-threads 1"
docker run --rm --network none --cpus 2 --memory 2g --memory-swap 2g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=512m -v "$HOME/.cache/$TGT:/target:ro" \
  rust:1.95.0-bookworm "/target/$exe" --test-threads 1 > t.txt 2>&1
rc=$?; grep -E '^test |^running ' t.txt; echo "# exit=$rc (expected 0)"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
grep -q '^test result: ok. 5 passed; 0 failed' t.txt || { echo "# FAIL: expected 'test result: ok. 5 passed; 0 failed'"; FAILS=$((FAILS + 1)); }
echo "\$ [container --network none] cases.sh /pr/postfiat-node head /h/expected.tsv"
docker run --rm --network none --cpus 2 --memory 2g --memory-swap 2g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=256m -v "$HOME/.cache/$TGT/debug:/pr:ro" -v "$EV:/h:ro" \
  rust:1.95.0-bookworm bash /h/cases.sh /pr/postfiat-node head /h/expected.tsv
rc=$?; echo "# exit=$rc (expected 0)"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
cd / && rm -rf "$WORK" "$HOME/.cache/$TGT"
echo "# scratch and target dir removed: $([ ! -e "$WORK" ] && [ ! -e "$HOME/.cache/$TGT" ] && echo yes || echo NO)"
echo "# task_0b09 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
