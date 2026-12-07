#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #406 (one total deadline per
# catch-up request, head 3ae28ce, merge-base 86ce9f3):
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins
#   2. toolchain; rustfmt --check and clippy -D warnings (postfiat-node, bin + tests) at the head
#   3. scratch trees: base = 86ce9f3 + head's quorum_delivery_six_validator_tests.rs
#      (pure additions: the PR's regression tests) + pr406_probe.rs; head = 3ae28ce +
#      pr406_probe.rs. Each tree's diff to its pin is printed.
#   4. build postfiat-node and its unit-test binary for both trees in an EMPTY target
#      dir (throwaway rust:1.95.0-bookworm container, l1v2-cargo.sh)
#   5. touched-module unit tests at base and head; the trickling-peer regression alone
#      with its timing (base must fail with the PR's own assertion, head must pass)
#   6. cases.sh: loopback-only timing cases (--network none) for the validator-transport
#      and the direct rpc-catch-up path at both revisions, with fast controls
#   7. pinned-head file:line reads: the direct path, the deadline-shrinking branch,
#      set_stream_timeout, the non-Linux test item; git merge-tree against main / PR #492
#   8. live-node guard: the live validator/sentry are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
#   9. cleanup: target dir and scratch (devnet keys) removed
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=3ae28ce428537b8a38cec9893d6ea3e9bde9f33d
BASE_SHA=86ce9f3edb85b6fae2ed946b86ed2cb49807de01
PR492_MERGE=ed1ec35fbd22f1d500da93768d41eaa0656779ca
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr406rec.XXXXXX"); chmod 755 "$WORK"
TGT=pr406-rec-$(date -u +%Y%m%dT%H%M%SZ)
CARGO="$HERE/l1v2-cargo.sh"
QT=crates/node/src/main_parts/tests/quorum_delivery_six_validator_tests.rs
TESTS_RS=crates/node/src/main_parts/tests.rs
# unit-test filters: every test in the three touched modules (rpc_cli.rs is include!d into
# main.rs, so its tests are the 12 test modules declared in that file) + the two new quorum tests
FILTERS=(validator_catch_up:: transport_protocol::
  proxy_parent_pin_gate_tests:: proxy_parent_pin_arm_tests:: proxy_parent_wait_param_tests::
  proxy_parent_wait_arm_tests:: remote_method_policy_tests:: fastswap_optional_param_tests::
  child_dispatch_limit_tests:: catch_up_source_not_ahead_tests:: oversized_reply_tests::
  transfer_fee_quote_param_tests:: transfer_fee_quote_arm_tests:: rpc_catch_up_window_tests::
  quorum_delivery_six_validator_tests::a_trickling_peer_cannot_hold_a_catch_up_read_past_its_deadline
  quorum_delivery_six_validator_tests::an_honest_slow_peer_delivers_a_full_catch_up_answer)
REG=quorum_delivery_six_validator_tests::a_trickling_peer_cannot_hold_a_catch_up_read_past_its_deadline
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
quiet() { grep -vP '^ +(Compiling (?!postfiat)|Checking (?!postfiat)|Downloaded |Downloading |Fresh )'; }
# lines PIN PATH FROM TO: line-numbered excerpt of a file at a commit
lines() { echo "# $1:$2 L$3-L$4"; git -C "$WORK/src" show "$1:$2" | awk -v a="$3" -v b="$4" 'NR>=a && NR<=b {printf "%6d  %s\n", NR, $0}'; }
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd
  x ssh relay "docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
echo "# task_a392 PR #406 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh cases.sh pr406_servers.py pr406_probe.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")

echo "## 1. anonymous clone, pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/406/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
echo "# origin/main = $(git -C "$WORK/src" rev-parse origin/main); commits on main since the merge-base: $(git -C "$WORK/src" rev-list --count "$BASE_SHA..origin/main")"
x git -C "$WORK/src" log --format='%h %s' "$BASE_SHA..$HEAD_SHA"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"

echo "## 2. toolchain, rustfmt, clippy (head)"
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
# the stock image has no rustfmt/clippy: every version is read from the toolchain l1v2-cargo.sh mounts
x docker run --rm -e RUSTUP_HOME=/rustup -v "$HOME/.cache/l1v2-rustup:/rustup:ro" rust:1.95.0-bookworm rustc --version
x "$CARGO" "$WORK/head" "$TGT" --version
x "$CARGO" "$WORK/head" "$TGT" fmt --version
x "$CARGO" "$WORK/head" "$TGT" clippy --version
"$CARGO" "$WORK/head" "$TGT" fmt --all -- --check > "$WORK/fmt.txt" 2>&1; rc=$?
echo "# cargo fmt --all -- --check exit=$rc; 'Diff in' lines: $(grep -c '^Diff in' "$WORK/fmt.txt"); nightly-option warnings: $(grep -c '^Warning: can.t set' "$WORK/fmt.txt")"
check "rustfmt: no 'Diff in' at head" [ "$(grep -c '^Diff in' "$WORK/fmt.txt")" = 0 ]
t0=$(date +%s)
# scoped to the touched package (CI runs --workspace --all-targets); -j 1 because two
# parallel postfiat-node check jobs exceed the 4 GiB container cap on this 7.7 GiB host
"$CARGO" "$WORK/head" "$TGT" clippy -j 1 --locked -p postfiat-node --bin postfiat-node --tests -- -D warnings 2>&1 | quiet
rc=${PIPESTATUS[0]}; echo "# cargo clippy -j 1 -p postfiat-node --bin postfiat-node --tests -- -D warnings exit=$rc seconds=$(( $(date +%s) - t0 ))"
[ "$rc" = 0 ] || FAILS=$((FAILS + 1))

echo "## 3. scratch trees"
x git -C "$WORK/src" worktree add -q --detach "$WORK/base" "$BASE_SHA"
git -C "$WORK/src" show "$HEAD_SHA:$QT" > "$WORK/base/$QT"
for v in base head; do
  cp "$HERE/pr406_probe.rs" "$WORK/$v/crates/node/src/main_parts/tests/pr406_probe.rs"
  echo 'include!("tests/pr406_probe.rs");' >> "$WORK/$v/$TESTS_RS"
  echo "# $v tree vs its pin:"; git -C "$WORK/$v" add -N . ; git -C "$WORK/$v" diff --stat
done
check "base tree: head's quorum test file only adds lines" [ "$(git -C "$WORK/base" diff --numstat -- "$QT" | cut -f2)" = 0 ]

echo "## 4. builds (empty target dir $TGT)"
mkdir -p "$WORK/pr/base" "$WORK/pr/head"
for v in head base; do
  t0=$(date +%s)
  "$CARGO" "$WORK/$v" "$TGT" build --locked -p postfiat-node --bin postfiat-node 2>&1 | quiet
  rc=${PIPESTATUS[0]}; echo "# $v cargo build exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  cp "$HOME/.cache/$TGT/debug/postfiat-node" "$WORK/pr/$v/postfiat-node"
  t0=$(date +%s)
  "$CARGO" "$WORK/$v" "$TGT" test --locked -p postfiat-node --bin postfiat-node --no-run 2>&1 | quiet | tee "$WORK/norun-$v.txt"
  rc=${PIPESTATUS[0]}; echo "# $v cargo test --no-run exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  exe=$(sed -n 's|.*Executable unittests src/main.rs (/target/\(.*\))$|\1|p' "$WORK/norun-$v.txt")
  cp "$HOME/.cache/$TGT/$exe" "$WORK/pr/$v/probe"
  echo "# $v postfiat-node sha256 $(sha256sum "$WORK/pr/$v/postfiat-node" | cut -c1-64); unit-test binary sha256 $(sha256sum "$WORK/pr/$v/probe" | cut -c1-64)"
done
chmod -R a+rX "$WORK/pr"

# utest LABEL REV EXPECT-RC ARGS...: run the copied unit-test binary in a --network none container
utest() {
  local label=$1 v=$2 want=$3; shift 3
  echo "## unit tests $label ($v, expect exit $want)"
  echo "\$ [container, --network none] probe $* --test-threads 1"
  t0=$(date +%s)
  timeout -k 10 2400 docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e TMPDIR=/tmp -v "$WORK/pr/$v:/pr:ro" --tmpfs /tmp:exec,size=2g \
    rust:1.95.0-bookworm /pr/probe "$@" --test-threads 1 > "$WORK/ut-$label.txt" 2>&1
  rc=$?
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$|^test result:|^running |panicked at|^    [a-z_:]+$|completed after|took ' "$WORK/ut-$label.txt"
  echo "# exit=$rc (expected $want) seconds=$(( $(date +%s) - t0 ))"
  [ "$rc" = "$want" ] || FAILS=$((FAILS + 1))
}
echo "## 5. unit tests"
utest head-modules head 0 "${FILTERS[@]}"
utest base-modules base 101 "${FILTERS[@]}"
check "base: the only failing test is the trickling-peer regression" \
  [ "$(grep -E '^test .* \.\.\. FAILED$' "$WORK/ut-base-modules.txt" | awk '{print $2}')" = "$REG" ]
utest head-regression head 0 "$REG" --exact
utest base-regression base 101 "$REG" --exact
check "base regression fails with the PR's assertion" grep -q 'an answer completed after the deadline was taken' "$WORK/ut-base-regression.txt"

echo "## 6. loopback timing cases (container --network none)"
mkdir -p "$WORK/w"
echo '$ [container rust:1.95.0-bookworm, --network none, /pr = base+head binaries, /h = scripts] /h/cases.sh'
timeout -k 10 1200 docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$HERE:/h:ro" -v "$WORK/pr:/pr:ro" -v "$WORK/w:/w" -w /w rust:1.95.0-bookworm /h/cases.sh 2>&1
rc=$?; echo "# exit=$rc"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))

echo "## 7. pinned-head reads ($HEAD_SHA)"
H=$HEAD_SHA
lines "$H" crates/node/src/rpc_cli.rs 5769 5807
lines "$H" crates/node/src/rpc_cli.rs 5604 5632
lines "$H" crates/node/src/transport_protocol.rs 780 791
lines "$H" crates/node/src/validator_catch_up.rs 1755 1772
echo "# CATCH_UP_DEADLINE_PASSED producers and consumers at head:"
x git -C "$WORK/src" grep -n CATCH_UP_DEADLINE_PASSED "$H" -- crates/node/src
echo "# direct-path primitives in rpc_catch_up_call at head:"
x git -C "$WORK/src" grep -n -e 'TcpStream::connect((options.source_host' -e 'set_stream_timeout(&stream, options.timeout_ms)' \
  -e 'read_transport_line(&stream, "rpc catch-up response read")' "$H" -- crates/node/src/rpc_cli.rs
echo "## 7b. merge-tree against current main and around PR #492 (merge $PR492_MERGE)"
x docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK/src:/src" -w /src rust:1.95.0-bookworm \
  sh -c 'git config --global --add safe.directory /src; git --version'
mt() { docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK/src:/src" -w /src rust:1.95.0-bookworm \
  sh -c 'git config --global --add safe.directory /src; git merge-tree --write-tree --name-only --messages "$1" "$2"' sh "$1" "$2"; }
echo "\$ git merge-tree --write-tree --name-only --messages origin/main $H"; mt origin/main "$H"; rc=$?
echo "# exit=$rc (1 = conflicts)"; [ "$rc" = 1 ] || FAILS=$((FAILS + 1))
echo "\$ git merge-tree --write-tree --name-only --messages $PR492_MERGE^1 $H"; mt "$PR492_MERGE^1" "$H" > /dev/null; rc=$?
echo "# exit=$rc (0 = clean: main just before PR #492 merges cleanly)"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
echo "\$ git merge-tree --write-tree --name-only --messages $PR492_MERGE $H"; mt "$PR492_MERGE" "$H"; rc=$?
echo "# exit=$rc (1 = conflicts: PR #492's merge introduces them)"; [ "$rc" = 1 ] || FAILS=$((FAILS + 1))
x git -C "$WORK/src" log -1 --format='%H %s' "$PR492_MERGE"
x git -C "$WORK/src" diff --stat "$PR492_MERGE^1" "$PR492_MERGE" -- crates/node/src/validator_catch_up.rs
echo "# conflict hunks in validator_catch_up.rs (origin/main vs head):"
docker run --rm --network none --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$WORK/src:/src" -w /src rust:1.95.0-bookworm \
  sh -c 'git config --global --add safe.directory /src; t=$(git merge-tree --write-tree origin/main "$1" | head -1); git cat-file -p "$t:crates/node/src/validator_catch_up.rs"' sh "$H" \
  | awk '/^<<<<<<< /{on=1} on {printf "%6d  %s\n", NR, $0} /^>>>>>>> /{on=0}'

echo "## 8. live guard"
live after
check "postfiatd StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]

echo "## 9. cleanup: target dir and scratch (throwaway devnet keys) removed"
rm -rf "$HOME/.cache/$TGT" "$WORK"
check "target dir gone" [ ! -e "$HOME/.cache/$TGT" ]
check "scratch gone" [ ! -e "$WORK" ]
echo "# task_a392 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
