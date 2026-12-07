#!/usr/bin/env bash
# Recorded Linux review of postfiatorg/postfiatl1v2 PR #409 (catch-up archive byte budget,
# head 2299349, merge-base 86ce9f3):
#   1. anonymous clone of upstream; PR head and merge-base checked against the pins
#   2. toolchain; rustfmt --check and clippy -D warnings (postfiat-node, bin + tests) at the
#      unmodified head
#   3. scratch trees: base = 86ce9f3 + head's quorum_delivery_six_validator_tests.rs (pure
#      additions: the PR's regression test); head = 2299349 + pr409_probe.rs included at the
#      end of validator_catch_up.rs (test-only, scratch-only). Each tree's diff is printed.
#   4. build postfiat-node and its unit-test binary for both trees (throwaway
#      rust:1.95.0-bookworm container, l1v2-cargo.sh, empty target dir; every .rs of a tree is
#      touched before its build and the build must print `Compiling postfiat-node`)
#   5. touched-module unit tests at head and base; the PR's quorum regression alone
#      (red at base with the PR's own assertion, green at head)
#   6. probes for the four maintainer items at head (`--network none` container)
#   7. pinned-head file:line reads for each item
#   8. live-node guard: the live validator/sentry containers are only read (docker inspect,
#      pft-integrity verify) before and after; no exec, stop or restart
#   9. cleanup: target dir and scratch removed
# Usage: review-run.sh   (prints to stdout; the caller tees it to a log)
set -uo pipefail
HEAD_SHA=229934911c3df53be103f6cfa6b05ee6897bc669
BASE_SHA=86ce9f3edb85b6fae2ed946b86ed2cb49807de01
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "$HOME/.cache/pr409rec.XXXXXX"); chmod 755 "$WORK"
TGT=pr409-rec-$(date -u +%Y%m%dT%H%M%SZ)
CARGO="$HERE/l1v2-cargo.sh"
QT=crates/node/src/main_parts/tests/quorum_delivery_six_validator_tests.rs
VCU=crates/node/src/validator_catch_up.rs
REG=quorum_delivery_six_validator_tests::a_peer_cannot_make_catch_up_keep_archives_nobody_asked_for
FAILS=0
x() { printf '$'; printf ' %q' "$@"; printf '\n'; "$@"; rc=$?; echo "# exit=$rc"; [ $rc = 0 ] || FAILS=$((FAILS + 1)); return $rc; }
check() { local what=$1; shift
  if "$@"; then echo "CHECK ok   $what"; else echo "CHECK FAIL $what"; FAILS=$((FAILS + 1)); fi; }
quiet() { grep -vP '^ +(Compiling (?!postfiat)|Checking (?!postfiat)|Downloaded |Downloading |Fresh )'; }
# lines PIN PATH FROM TO: line-numbered excerpt of a file at a commit
lines() { echo "# $1:$2 L$3-L$4"; git -C "$WORK/src" show "$1:$2" | awk -v a="$3" -v b="$4" 'NR>=a && NR<=b {printf "%6d  %s\n", NR, $0}'; }
INSPECT='{{.Name}} id={{.Id}} started={{.State.StartedAt}} restarts={{.RestartCount}} running={{.State.Running}}'
live() {
  echo "# live node containers ($1): read-only docker inspect + pft-integrity verify"
  x docker inspect -f "$INSPECT" postfiatd
  x ssh relay "docker inspect -f '$INSPECT' postfiatd-sentry"
  x sudo -n pft-integrity verify
  x ssh relay "sudo -n pft-integrity verify"
}
# probe KEY NAME: value of key=value on the PROBE NAME line
probe() { grep -o -m1 "PROBE $1 .*" "$WORK/probes.txt" | tr ' ' '\n' | sed -n "s/^$2=//p"; }

echo "# task_4649 PR #409 review run start $(date -u +%FT%TZ)"
for f in review-run.sh l1v2-cargo.sh pr409_probe.rs; do
  echo "# script sha256 $(sha256sum "$HERE/$f" | cut -c1-64) $f"
done
x uname -srm
x grep PRETTY_NAME /etc/os-release
live before
L1=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)
L2=$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")

echo "## 1. anonymous clone, pins"
x env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone -q https://github.com/postfiatorg/postfiatl1v2.git "$WORK/src"
x git -C "$WORK/src" fetch -q origin pull/409/head
check "PR head = $HEAD_SHA" [ "$(git -C "$WORK/src" rev-parse FETCH_HEAD)" = "$HEAD_SHA" ]
check "merge-base(head, origin/main) = $BASE_SHA" [ "$(git -C "$WORK/src" merge-base "$HEAD_SHA" origin/main)" = "$BASE_SHA" ]
echo "# origin/main = $(git -C "$WORK/src" rev-parse origin/main); commits on main since the merge-base: $(git -C "$WORK/src" rev-list --count "$BASE_SHA..origin/main")"
x git -C "$WORK/src" log --format='%h %s' "$BASE_SHA..$HEAD_SHA"
x git -C "$WORK/src" diff --stat "$BASE_SHA" "$HEAD_SHA"

echo "## 2. toolchain, rustfmt, clippy (unmodified head)"
x git -C "$WORK/src" worktree add -q --detach "$WORK/head" "$HEAD_SHA"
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
cp "$HERE/pr409_probe.rs" "$WORK/head/crates/node/src/pr409_probe.rs"
printf '\ninclude!("pr409_probe.rs");\n' >> "$WORK/head/$VCU"
for v in base head; do
  echo "# $v tree vs its pin:"; git -C "$WORK/$v" add -N . ; git -C "$WORK/$v" diff --stat
done
check "base tree: head's quorum test file only adds lines" [ "$(git -C "$WORK/base" diff --numstat -- "$QT" | cut -f2)" = 0 ]
check "base tree: quorum test file = head's" [ "$(git -C "$WORK/base" hash-object "$QT")" = "$(git -C "$WORK/src" rev-parse "$HEAD_SHA:$QT")" ]
check "head tree: only the include line + probe file differ" [ "$(git -C "$WORK/head" diff --numstat | awk '{print $1"/"$2" "$3}' | sort | tr '\n' ' ')" = "2/0 crates/node/src/validator_catch_up.rs $(wc -l < "$HERE/pr409_probe.rs")/0 crates/node/src/pr409_probe.rs " ]

echo "## 4. builds (target dir $TGT; deps shared, postfiat-node recompiled per tree)"
mkdir -p "$WORK/pr/base" "$WORK/pr/head"
for v in head base; do
  find "$WORK/$v/crates" -name '*.rs' -exec touch {} +
  t0=$(date +%s)
  "$CARGO" "$WORK/$v" "$TGT" build --locked -p postfiat-node --bin postfiat-node 2>&1 | quiet | tee "$WORK/build-$v.txt"
  rc=${PIPESTATUS[0]}; echo "# $v cargo build exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  check "$v build compiled postfiat-node from this tree" grep -q 'Compiling postfiat-node' "$WORK/build-$v.txt"
  t0=$(date +%s)
  "$CARGO" "$WORK/$v" "$TGT" test --locked -p postfiat-node --bin postfiat-node --no-run 2>&1 | quiet | tee "$WORK/norun-$v.txt"
  rc=${PIPESTATUS[0]}; echo "# $v cargo test --no-run exit=$rc seconds=$(( $(date +%s) - t0 ))"; [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  check "$v test build compiled postfiat-node from this tree" grep -q 'Compiling postfiat-node' "$WORK/norun-$v.txt"
  exe=$(sed -n 's|.*Executable unittests src/main.rs (/target/\(.*\))$|\1|p' "$WORK/norun-$v.txt")
  cp "$HOME/.cache/$TGT/$exe" "$WORK/pr/$v/probe"
  echo "# $v unit-test binary sha256 $(sha256sum "$WORK/pr/$v/probe" | cut -c1-64)"
done
chmod -R a+rX "$WORK/pr"

# utest LABEL REV EXPECT-RC ARGS...: run the copied unit-test binary in a --network none container
utest() {
  local label=$1 v=$2 want=$3; shift 3
  echo "## unit tests $label ($v, expect exit $want)"
  echo "\$ [container, --network none] postfiat_node-<hash> $* --test-threads 1"
  t0=$(date +%s)
  timeout -k 10 2400 docker run --rm --network none --cpus 2 --memory 4g --memory-swap 4g \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e TMPDIR=/tmp -v "$WORK/pr/$v:/pr:ro" --tmpfs /tmp:exec,size=2g \
    rust:1.95.0-bookworm /pr/probe "$@" --test-threads 1 > "$WORK/ut-$label.txt" 2>&1
  rc=$?
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$|^test result:|^running |panicked at|unrequested archives were kept|PROBE ' "$WORK/ut-$label.txt"
  echo "# exit=$rc (expected $want) seconds=$(( $(date +%s) - t0 ))"
  [ "$rc" = "$want" ] || FAILS=$((FAILS + 1))
}
echo "## 5. unit tests (touched modules: validator_catch_up:: + the PR's quorum regression; probes skipped)"
utest head-modules head 0 validator_catch_up:: "$REG" --skip pr409_probe
utest base-modules base 101 validator_catch_up:: "$REG"
check "base: the only failing test is the PR's quorum regression" \
  [ "$(grep -E '^test .* \.\.\. FAILED$' "$WORK/ut-base-modules.txt" | awk '{print $2}')" = "$REG" ]
utest head-regression head 0 "$REG" --exact
utest base-regression base 101 "$REG" --exact
check "base regression fails with the PR's assertion (80 of 80 kept)" grep -q '80 of 80 unrequested archives were kept' "$WORK/ut-base-regression.txt"

echo "## 6. probes for the four maintainer items (head)"
utest probes head 0 pr409_probe:: --nocapture
grep -o 'PROBE .*' "$WORK/ut-probes.txt" > "$WORK/probes.txt"
check "4 probe tests passed (their controls held)" grep -q '^test result: ok. 4 passed' "$WORK/ut-probes.txt"
# item 1: start() does not wait for pass_lock and deletes the active window's folder
check "p1: start returned while pass_lock was held" [ -n "$(probe p1 start_returned_ms)" ]
check "p1: active window folder deleted by start (item 1 open)" [ "$(probe p1 window_dir_after_start)" = 0 ]
check "p1: staged archive of the active window unreadable afterwards" [ "$(probe p1 staged_archive_readable)" = 0 ]
check "p1 control: non-window folder kept" [ "$(probe p1 control_other_folder_kept)" = 1 ]
# item 2: archive bytes outside payload_json are not charged
check "p2 control: honest window charged 2 MiB in 64 entries" [ "$(probe p2-control payload_bytes)" = 2097152 ]
check "p2: 64 archives kept in memory with payload_bytes=0 (item 2 open)" \
  [ "$(probe p2 entries)/$(probe p2 payload_bytes)" = 64/0 ]
check "p2: held entry bytes > 50x the 4 MiB budget" [ "$(probe p2 held_over_budget_x)" -gt 50 ]
# item 3: duplicate heights admitted
check "p3 control: honest window keeps 64 archives" [ "$(probe p3-control kept)" = 64 ]
check "p3: kept archives > 64 distinct heights x 100 (item 3 open)" [ "$(probe p3 kept)" -gt 6400 ]
check "p3: stage files > 1000" [ "$(probe p3 stage_files)" -gt 1000 ]
check "p3b: kept in memory with payload_bytes=0 > 64 x 1000" \
  [ "$(probe p3b in_memory)" -gt 64000 -a "$(probe p3b payload_bytes)" = 0 ]
# item 4: no Drop
check "p4: window folder left after an unwind (item 4 open)" [ "$(probe p4 unwind_dir_left)" = 1 ]
check "p4: window folder left after the early-return drop" [ "$(probe p4 early_return_dir_left)" = 1 ]
check "p4 control: clear() removes the folder" [ "$(probe p4 control_clear_removes)" = 1 ]
check "p4: the next worker start removes both leftovers" [ "$(probe p4 leftovers_after_next_start)" = 0 ]

echo "## 7. pinned-head reads ($HEAD_SHA)"
H=$HEAD_SHA
echo "# item 1: start() clears without pass_lock; the pass loop holds pass_lock"
lines "$H" "$VCU" 1197 1207
lines "$H" "$VCU" 1257 1262
echo "# item 2: admit() charges payload_json only; BatchArchiveEntry fields"
lines "$H" "$VCU" 296 311
x git -C "$WORK/src" grep -n -A6 'pub struct BatchArchiveEntry' "$H" -- crates/types/src/core_chain.rs
echo "# item 3: every entry whose height is in the requested range is admitted"
lines "$H" "$VCU" 622 637
echo "# item 4: no Drop for CatchUpArchiveCache; begin_archive_window before the early ?"
x git -C "$WORK/src" grep -n -e 'impl Drop for' "$H" -- "$VCU"
lines "$H" "$VCU" 1379 1386

echo "## 8. live guard"
live after
check "postfiatd Id/StartedAt/RestartCount unchanged ($L1)" [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd)" = "$L1" ]
check "postfiatd-sentry Id/StartedAt/RestartCount unchanged ($L2)" [ "$(ssh relay "docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' postfiatd-sentry")" = "$L2" ]

echo "## 9. cleanup: target dir and scratch removed"
rm -rf "$HOME/.cache/$TGT" "$WORK"
check "target dir gone" [ ! -e "$HOME/.cache/$TGT" ]
check "scratch gone" [ ! -e "$WORK" ]
echo "# task_4649 review run end $(date -u +%FT%TZ) fails=$FAILS"
[ "$FAILS" = 0 ]
