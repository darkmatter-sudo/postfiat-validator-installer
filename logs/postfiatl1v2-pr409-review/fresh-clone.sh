#!/usr/bin/env bash
# Recorded fresh public clones for the postfiatl1v2 PR #409 review:
#   1. anonymous clone of darkmatter-sudo/postfiat-validator-installer at a pinned commit:
#      sha256sum -c SHA256SUMS, syntax checks, headline lines of the recorded run
#   2. anonymous clone of postfiatorg/postfiatl1v2 at the PR head: add the published
#      pr409_probe.rs (scratch-only include), build the postfiat-node unit tests in an EMPTY
#      target dir with the published l1v2-cargo.sh, rerun the head tests (validator_catch_up::
#      + the PR's quorum regression) and the four probes; grade the probe lines
#   3. live-container Id/StartedAt/RestartCount before and after (read-only docker inspect)
# Usage: fresh-clone.sh <pinned-commit-sha>
set -uo pipefail
PIN=$1
HEAD_SHA=229934911c3df53be103f6cfa6b05ee6897bc669
REG=quorum_delivery_six_validator_tests::a_peer_cannot_make_catch_up_keep_archives_nobody_asked_for
DIR=logs/postfiatl1v2-pr409-review
WORK=$(mktemp -d "$HOME/.cache/pr409fc.XXXXXX")
chmod 755 "$WORK"
TGT=pr409-fc-$(date -u +%Y%m%dT%H%M%SZ)
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
probe() { grep -o -m1 "PROBE $1 .*" "$WORK/probes.txt" | tr ' ' '\n' | sed -n "s/^$2=//p"; }
INSPECT='{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}'
echo "# task_4649 fresh public clone start $(date -u +%FT%TZ)"
x docker inspect -f "$INSPECT" postfiatd
x ssh relay "docker inspect -f '$INSPECT' postfiatd-sentry"
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")
cd "$WORK" || exit 2

echo "## 1. evidence repo at $PIN"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/darkmatter-sudo/postfiat-validator-installer.git repo
x git -C repo -c advice.detachedHead=false checkout -q "$PIN"
echo "# HEAD=$(git -C repo rev-parse HEAD) pin=$PIN match=$([ "$(git -C repo rev-parse HEAD)" = "$PIN" ] && echo yes || echo NO)"
x git -C repo log -1 --format='%H parent=%P %cI %s'
x git -C repo ls-tree -r --name-only HEAD -- "$DIR"
cd "repo/$DIR" || exit 2
x sha256sum -c SHA256SUMS
for f in review-run.sh l1v2-cargo.sh fresh-clone.sh; do x bash -n "$f"; done
echo "# headline lines of the recorded run (grep -n)"
x grep -n -E 'PROBE |^(CHECK |test result:|# exit=[0-9]+ \(expected|# (head|base) cargo|# (head|base) unit-test binary sha256|# task_4649)' 01-review-run.log
echo "# CHECK FAIL lines in 01-review-run.log: $(grep -c '^CHECK FAIL' 01-review-run.log)"
CARGO="$PWD/l1v2-cargo.sh"
PROBE_RS="$PWD/pr409_probe.rs"
cd "$WORK" || exit 2

echo "## 2. upstream PR head $HEAD_SHA + published probe: build (empty target dir $TGT), head tests, probes"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git l1v2
x git -C l1v2 fetch -q origin pull/409/head
x git -C l1v2 -c advice.detachedHead=false checkout -q "$HEAD_SHA"
echo "# HEAD=$(git -C l1v2 rev-parse HEAD) = PR head: $([ "$(git -C l1v2 rev-parse HEAD)" = "$HEAD_SHA" ] && echo yes || echo NO); worktree clean: $([ -z "$(git -C l1v2 status --porcelain)" ] && echo yes || echo NO)"
cp "$PROBE_RS" l1v2/crates/node/src/pr409_probe.rs
printf '\ninclude!("pr409_probe.rs");\n' >> l1v2/crates/node/src/validator_catch_up.rs
git -C l1v2 add -N .
x git -C l1v2 diff --stat
t0=$(date +%s)
"$CARGO" l1v2 "$TGT" test --locked -p postfiat-node --bin postfiat-node --no-run 2>&1 \
  | grep -vP '^ +(Compiling (?!postfiat)|Downloaded |Downloading )' | tee norun.txt
rc=${PIPESTATUS[0]}; echo "# cargo test --no-run exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
exe=$(sed -n 's|.*Executable unittests src/main.rs (/target/\(.*\))$|\1|p' norun.txt)
echo "# unit-test binary sha256 $(sha256sum "$HOME/.cache/$TGT/$exe" | cut -c1-64)"
run() { local label=$1; shift
  echo "\$ [container, --network none] postfiat_node-<hash> $* --test-threads 1"
  timeout -k 10 2400 docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g --user "$(id -u):$(id -g)" \
    -e HOME=/tmp -e TMPDIR=/tmp --tmpfs /tmp:exec,size=2g -v "$HOME/.cache/$TGT:/target:ro" \
    rust:1.95.0-bookworm "/target/$exe" "$@" --test-threads 1 > "$label.txt" 2>&1
  rc=$?
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$|^test result:|^running |panicked at|PROBE ' "$label.txt"
  echo "# exit=$rc (expected 0)"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
}
run ut-tests validator_catch_up:: "$REG" --skip pr409_probe
check "head tests: test result ok, 0 failed" grep -q '^test result: ok\. .* 0 failed' ut-tests.txt
run ut-probes pr409_probe:: --nocapture
grep -o 'PROBE .*' ut-probes.txt > "$WORK/probes.txt"
check "4 probe tests passed (their controls held)" grep -q '^test result: ok. 4 passed' ut-probes.txt
check "item 1 open: active window folder deleted by a start under pass_lock" [ "$(probe p1 window_dir_after_start)/$(probe p1 control_other_folder_kept)" = 0/1 ]
check "item 2 open: 64 entries kept with payload_bytes=0" [ "$(probe p2 entries)/$(probe p2 payload_bytes)" = 64/0 ]
check "item 3 open: kept > 6400 for 64 heights; honest control 64" [ "$(probe p3 kept)" -gt 6400 -a "$(probe p3-control kept)" = 64 ]
check "item 4 open: folders left after unwind and early return; clear() control" \
  [ "$(probe p4 unwind_dir_left)$(probe p4 early_return_dir_left)$(probe p4 control_clear_removes)" = 111 ]

echo "## 3. live guard"
x docker inspect -f "$INSPECT" postfiatd
x ssh relay "docker inspect -f '$INSPECT' postfiatd-sentry"
check "postfiatd Id/StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry Id/StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]
cd / && rm -rf "$WORK" "$HOME/.cache/$TGT"
echo "# scratch and target dir removed: $([ ! -e "$WORK" ] && [ ! -e "$HOME/.cache/$TGT" ] && echo yes || echo NO)"
echo "# task_4649 fresh public clone end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
