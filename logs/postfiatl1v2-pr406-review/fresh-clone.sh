#!/usr/bin/env bash
# Recorded fresh public clones for the postfiatl1v2 PR #406 review:
#   1. anonymous clone of darkmatter-sudo/postfiat-validator-installer at a pinned commit:
#      sha256sum -c SHA256SUMS, syntax checks, headline lines of the recorded run
#   2. anonymous clone of postfiatorg/postfiatl1v2 at the PR head (no review harness):
#      build the postfiat-node unit tests in an EMPTY target dir with the published
#      l1v2-cargo.sh and rerun the PR's trickling-peer regression test
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
HEAD_SHA=3ae28ce428537b8a38cec9893d6ea3e9bde9f33d
REG=quorum_delivery_six_validator_tests::a_trickling_peer_cannot_hold_a_catch_up_read_past_its_deadline
DIR=logs/postfiatl1v2-pr406-review
WORK=$(mktemp -d "$HOME/.cache/pr406fc.XXXXXX")
chmod 755 "$WORK"
TGT=pr406-fc-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
echo "# task_a392 fresh public clone start $(date -u +%FT%TZ)"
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
x python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read()); print("pr406_servers.py parses")' pr406_servers.py
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E '^(CHECK |CASE |SUMMARY |test result:|# exit=[0-9]+ \(expected|# (head|base) cargo|# (head|base) postfiat-node sha256|# task_a392)' 01-review-run.log
echo "# CHECK FAIL lines: $(grep -c '^CHECK FAIL' 01-review-run.log); CASE MISMATCH lines: $(grep -c '^CASE .* MISMATCH$' 01-review-run.log)"
CARGO="$PWD/l1v2-cargo.sh"
cd "$WORK" || exit 2

echo "## 2. upstream PR head $HEAD_SHA: build unit tests (empty target dir $TGT) and rerun the trickling-peer test"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
x git -C l1v2 fetch -q origin pull/406/head
x git -C l1v2 -c advice.detachedHead=false checkout -q "$HEAD_SHA"
echo "# HEAD=$(git -C l1v2 rev-parse HEAD) = PR head: $([ "$(git -C l1v2 rev-parse HEAD)" = "$HEAD_SHA" ] && echo yes || echo NO); worktree clean: $([ -z "$(git -C l1v2 status --porcelain)" ] && echo yes || echo NO)"
t0=$(date +%s)
"$CARGO" l1v2 "$TGT" test --locked -p postfiat-node --bin postfiat-node --no-run 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )' | tee norun.txt
rc=${PIPESTATUS[0]}; echo "# cargo test --no-run exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
exe=$(sed -n 's|.*Executable unittests src/main.rs (/target/\(.*\))$|\1|p' norun.txt)
echo "# unit-test binary sha256 $(sha256sum "$HOME/.cache/$TGT/$exe" | cut -c1-64)"
echo "\$ [container, --network none] postfiat_node-<hash> $REG --exact --nocapture"
docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g --user "$(id -u):$(id -g)" \
  -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=1g -v "$HOME/.cache/$TGT:/target:ro" \
  rust:1.95.0-bookworm "/target/$exe" "$REG" --exact --nocapture 2>&1 | tee reg.txt
rc=${PIPESTATUS[0]}; echo "# exit=$rc (expected 0)"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
grep -q '^test result: ok. 1 passed' reg.txt || { echo "# FAIL: expected 'test result: ok. 1 passed'"; FAILS=$((FAILS + 1)); }
cd / && rm -rf "$WORK" "$HOME/.cache/$TGT"
echo "# scratch and target dir removed: $([ ! -e "$WORK" ] && [ ! -e "$HOME/.cache/$TGT" ] && echo yes || echo NO)"
echo "# task_a392 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
