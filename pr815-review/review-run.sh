#!/usr/bin/env bash
# Independent Linux review of postfiatorg/postfiatl1v2 PR #815 (DRavlic, "Let a later block carry a FastPay
# step that a certified block left out"): a proposer offers FastPay steps that every signer took but an
# earlier certified block omitted (carried_over_fastpay_effects, offer_carried_over_effects).
# Files: crates/node/src/account_block_budget.rs, fastpay_recovery_node.rs, tests/fastpay_fence_status_tests.rs,
# tests/fastpay_payment_safety.rs, docs/status/payment-performance-tracker.md.
# Usage: review-run.sh <postfiatl1v2 clone> <scratch dir>
#   <postfiatl1v2 clone>  any clone of postfiatorg/postfiatl1v2 (missing pinned commits are fetched)
#   <scratch dir>         new or empty dir; a private clone is made there and every tree state is a
#                         checkout of it (the clone given as $1 is never modified)
# Cargo runs only in throwaway rust:1.95.0-bookworm containers (--rm, memory-capped, nice 15). Only the
# dependency fetch of step 1 uses the network; every build and test runs with --network none --offline.
# Live postfiatd containers are only read (docker inspect).
# Trees: base = merge base; head = PR head; red = base + the head copies of both test files, minus the
#   helper carried_over_locks() and the 3 tests that call the PR's new crate::carried_over_fastpay_effects
#   (red-port.py prints every removed line); merged = PR head trial-merged onto MAIN in the scratch clone
#   (never pushed); scratch = head + scratch.patch (review-only edge tests e1-e7, diagnostics d1-d2 that only
#   print fence-status reads, and one test-only journal reader), reverted as the last tree step.
# Test selection: the lib unittests under tests::fastpay_payment_safety:: (fastpay_fence_status_tests.rs is
#   include!d into fastpay_payment_safety.rs at base and head, so this one filter runs both files); each test
#   is attributed to its file by its fn name.
# Prints CHECK ok/FAIL lines and ends with "RESULT fails=N" (N counts failed CHECK lines; the red tree's
# failures are expected and asserted by exact match, RED_FAIL below); exit 0 only if N=0.
set -uo pipefail
export TZ=UTC

BASE=fbc39a3cdec6399b097ab17874debcaf1df3f4fb   # merge base (card pin)
HEAD_=a74a33d32c7d6a79690d91a2fd215bc37bb442dd  # PR #815 head (card pin)
MAIN=276b64cbdb77b1e8acfc6445669561dc461f0d20   # postfiatl1v2 main for the trial merge (card pin)
IMG=rust:1.95.0-bookworm
MEM=${MEM:-5500m}; CPUS=${CPUS:-2}; BUILD_JOBS=${BUILD_JOBS:-2}; THREADS=${THREADS:-2}
CACHE=${PR815_CACHE:-$HOME/.cache/pr815}
RUSTUP_DIR=$CACHE/rustup; CARGO_DIR=$CACHE/cargo; TARGET_DIR=$CACHE/target
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=postfiat-node
TD=crates/node/src/tests
FENCE=$TD/fastpay_fence_status_tests.rs
SAFETY=$TD/fastpay_payment_safety.rs
FILTER=tests::fastpay_payment_safety::
HEADLINE=fastpay_step_taken_by_every_signer_after_the_next_block_was_checked_is_anchored_later
HEADLINE_MSG="the next block must carry the step every signer took"
RED_DROP="carried_over_locks a_carried_over_fastpay_step_whose_input_was_spent_is_never_offered
a_carried_over_fastpay_step_is_not_offered_after_its_order_window_closed
a_failing_carried_over_fastpay_step_does_not_keep_a_valid_one_out"
# expected on red (base + ported tests): the carried-over behaviours the PR adds (dev run, see README)
RED_FAIL=${RED_FAIL-"a_carried_over_fastpay_step_and_a_step_of_the_current_tip_share_one_block
a_carried_over_fastpay_step_is_anchored_on_the_last_parent_inside_its_window
a_carried_over_fastpay_step_stays_a_candidate_across_a_restart
a_minority_fastpay_step_is_never_demanded_and_is_anchored_when_a_holder_proposes
$HEADLINE"}
EDGE_IDS="e1 e2 e3 e4 e5 e6 e7"
STOP_AFTER=${STOP_AFTER:-}   # rehearsal only: stop after step N, exit 3 (never a PASS)

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 sha256sum grep awk sed sort wc; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
mkdir -p "$RUSTUP_DIR" "$CARGO_DIR" "$TARGET_DIR/tmp" "$SCR/out"
SRC=$SCR/src; OUT=$SCR/out

fails=0
check() { # <0|1> <text>
  if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi
}
step() {
  local n=${1%%.*}
  if [ -n "$STOP_AFTER" ] && [ "$n" -gt "$STOP_AFTER" ]; then
    echo; echo "RESULT fails=$fails PARTIAL (STOP_AFTER=$STOP_AFTER, rehearsal only)"; exit 3
  fi
  echo; echo "## $*  ($(date -u +%FT%TZ))"
}
cargo_c() { # <network: bridge|none> <args...> : cargo in the pinned image, workspace root at /src
  local net=$1; shift
  docker run --rm --network "$net" --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e RUSTUP_HOME=/rustup -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target -e TMPDIR=/target/tmp \
    -e CARGO_BUILD_JOBS="$BUILD_JOBS" -e CARGO_INCREMENTAL=0 -e CARGO_TERM_COLOR=never \
    -e CARGO_PROFILE_DEV_DEBUG=0 -e CARGO_PROFILE_TEST_DEBUG=0 \
    -e PATH=/usr/local/cargo/bin:/usr/bin:/bin \
    -v "$RUSTUP_DIR:/rustup" -v "$CARGO_DIR:/cargo" -v "$TARGET_DIR:/target" -v "$SRC:/src" -w /src \
    "$IMG" nice -n 15 "$@"
}
lib_test() { # <log> <libtest args...> : offline lib unittest run of $PKG; prints the run's rc
  local log=$1; shift
  cargo_c none cargo test --locked --offline -p "$PKG" --lib -- "$@" >"$log" 2>&1
  echo $?
}
results() { # <log> : "<status> <short test name>" per test line, sorted by name
  sed -n -E 's/^test (.+) \.\.\. (ok|FAILED|ignored)$/\2 \1/p' "$1" | sed -E 's/ [^ ]*::/ /' | sort -k2
}
totals() { # <log> : passed failed ignored result_lines
  awk '/^test result:/ { for (i = 1; i <= NF; i++) { if ($(i) ~ /^passed;?$/) p += $(i-1);
         if ($(i) ~ /^failed;?$/) f += $(i-1); if ($(i) ~ /^ignored;?$/) g += $(i-1) } b++ }
       END { printf "%d %d %d %d\n", p, f, g, b }' "$1"
}
panics() { # <log> <short test name> : the panic text block cargo printed for a failed test,
  # minus the fixture's per-file "has no integrity tag (legacy format)" warnings (counted on one line)
  awk -v t="$2" '$0 ~ "^---- .*::" t " stdout ----$" {on = 1; next} on && (/^---- / || /^failures:$/) {exit}
    on && /has no integrity tag \(legacy format\)/ {w++; next} on && NF
    END {if (w) print "(" w " legacy-format integrity-tag warning lines omitted)"}' "$1"
}
compile_errors() { grep -E -m 12 -A3 '^error(\[E[0-9]+\])?:' "$1"; }
fns_in() { # <file> : test fn names defined in a test file (#[test] followed by fn)
  awk '/^#\[test\]/ {t = 1; next} t && /^fn / {sub(/^fn /, ""); sub(/\(.*/, ""); print} {if (!/^#\[/) t = 0}' "$1" | sort
}
per_file() { # <label> <res file> : counts per test file, by fn name
  local label=$1 res=$2 f
  for f in "$FENCE" "$SAFETY"; do
    fns_in "$SRC/$f" >"$OUT/fns.tmp"
    awk 'NR == FNR {want[$1] = 1; next} ($2 in want) {n[$1]++; tot++}
         END {printf "%d %d %d %d\n", tot, n["ok"], n["FAILED"], n["ignored"]}' "$OUT/fns.tmp" "$res" |
      { read -r tot ok fl ig; echo "COUNT $label $(basename "$f") tests=$tot passed=$ok failed=$fl ignored=$ig defined=$(wc -l <"$OUT/fns.tmp")"; }
  done
}
state() { # <base|head|red|merged|scratch> : reset the scratch clone to a tree state
  git -C "$SRC" checkout -q -f --detach "$HEAD_" && git -C "$SRC" clean -q -fdx -- crates || return 1
  case $1 in
    head) ;;
    base) git -C "$SRC" checkout -q -f --detach "$BASE" ;;
    red)
      git -C "$SRC" checkout -q -f --detach "$BASE" || return 1
      git -C "$SRC" show "$HEAD_:$FENCE" >"$SRC/$FENCE" && git -C "$SRC" show "$HEAD_:$SAFETY" >"$SRC/$SAFETY" || return 1
      # shellcheck disable=SC2086
      python3 -I "$HERE/red-port.py" "$SRC/$FENCE" $RED_DROP ;;
    merged) git -C "$SRC" checkout -q -f --detach "$MAIN" &&
      git -C "$SRC" -c user.name=pr815-review -c user.email=review@invalid merge -q --no-ff --no-edit "$HEAD_" ;;
    scratch) git -C "$SRC" apply --whitespace=nowarn "$HERE/scratch.patch" ;;
    *) return 1 ;;
  esac
}
live_nodes() { # read-only: name, state, start time of local postfiatd containers (no exec)
  docker ps -a --filter name=postfiatd --format '{{.Names}}' | sort | while read -r c; do
    docker inspect -f '{{.Name}} {{.State.Status}} {{.State.StartedAt}} restarts={{.RestartCount}}' "$c"
  done
}
run_tree() { # <tree> : build + run the selected tests, print totals, per-file counts and every failure
  local t=$1 rc P F G B
  rc=$(lib_test "$OUT/run-$t.log" "$FILTER" --test-threads "$THREADS"); echo "cargo test -p $PKG --lib -- $FILTER ($t) rc=$rc"
  read -r P F G B < <(totals "$OUT/run-$t.log")
  echo "RUN $t passed=$P failed=$F ignored=$G result_lines=$B"
  [ "$B" = 0 ] && compile_errors "$OUT/run-$t.log" | sed "s/^/  BUILD $t /"
  results "$OUT/run-$t.log" >"$OUT/run-$t.res"
  per_file "$t" "$OUT/run-$t.res"
  awk '$1 == "FAILED" {print $2}' "$OUT/run-$t.res" | while read -r n; do
    echo "FAILED $t $n"; panics "$OUT/run-$t.log" "$n" | head -6 | sed "s/^/  PANIC $t /"
  done
  awk '$1 == "ignored" {print "IGNORED '"$t"' " $2}' "$OUT/run-$t.res"
}

step "1. guard, pins, environment"
BEFORE=$(live_nodes); echo "# live node containers (before):"; echo "${BEFORE:-<none>}"
git clone -q --no-checkout "$REPO" "$SRC" || exit 2
for c in "$BASE" "$HEAD_" "$MAIN"; do
  git -C "$SRC" cat-file -e "$c^{commit}" 2>/dev/null ||
    git -C "$SRC" fetch -q https://github.com/postfiatorg/postfiatl1v2.git "$MAIN" pull/815/head 2>/dev/null
  git -C "$SRC" cat-file -e "$c^{commit}" 2>/dev/null; check $? "commit $c present"
done
mb=$(git -C "$SRC" merge-base "$BASE" "$HEAD_")
[ "$mb" = "$BASE" ]; check $? "base $BASE is an ancestor of head (merge-base = $mb)"
echo "main for the trial merge: $MAIN (merge-base with head: $(git -C "$SRC" merge-base "$HEAD_" "$MAIN"))"
nowhead=$(git ls-remote https://github.com/postfiatorg/postfiatl1v2.git refs/pull/815/head | awk '{print $1}')
echo "PR head now: ${nowhead:-unknown}; moved since the card: $([ "$nowhead" = "$HEAD_" ] && echo no || echo yes)"
echo "PR commits (UTC):"
git -C "$SRC" log --reverse --date=iso-strict-local --format='  %H %ad %an %s' "$BASE..$HEAD_"
git -C "$SRC" diff --stat "$BASE" "$HEAD_" | sed 's/^/  /'
nf=$(git -C "$SRC" diff --name-only "$BASE" "$HEAD_" | wc -l)
[ "$nf" -eq 5 ]; check $? "PR diff touches 5 files (got $nf)"
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
echo "image id: $(docker image inspect -f '{{.Id}}' "$IMG" 2>/dev/null)"
state head; check $? "checkout head"
sed 's/^/  rust-toolchain.toml | /' "$SRC/rust-toolchain.toml"
cargo_c bridge cargo fetch --locked >"$OUT/fetch.log" 2>&1; rc=$?; tail -2 "$OUT/fetch.log"
check $rc "cargo fetch --locked (head lockfile; the only networked step)"
cargo_c none cargo --version; cargo_c none rustc --version
for f in crates/node/src/account_block_budget.rs crates/node/src/fastpay_recovery_node.rs "$FENCE" "$SAFETY"; do
  echo "sha256 head $f $(sha256sum <"$SRC/$f" | cut -d' ' -f1)"
done
for f in red-port.py scratch.patch; do echo "sha256 review $f $(sha256sum <"$HERE/$f" | cut -d' ' -f1)"; done
echo "limits: --memory $MEM --cpus $CPUS CARGO_BUILD_JOBS=$BUILD_JOBS --test-threads $THREADS; host nproc $(nproc)"

step "2. base and head: both test files (card step 1)"
for t in base head; do
  state "$t"; check $? "tree $t ready (HEAD $(git -C "$SRC" rev-parse HEAD))"
  grep -n 'include!("fastpay_fence_status_tests.rs")' "$SRC/$SAFETY" | sed "s/^/  $t include | /"
  run_tree "$t"
  read -r P F G B < <(totals "$OUT/run-$t.log")
  [ "$B" = 1 ] && [ "$F" = 0 ] && [ "$P" -gt 0 ]; check $? "$t: passed=$P failed=0 ignored=$G"
done
state base; nb=$(fns_in "$SRC/$FENCE" | wc -l); state head; nh=$(fns_in "$SRC/$FENCE" | wc -l)
echo "fastpay_fence_status_tests.rs #[test] fns: base=$nb head=$nh (PR adds $((nh - nb)))"

step "3. red/green: the PR's tests ported to base (red) vs head"
state red >"$OUT/red-port.out"; rc=$?
grep -v '^RED-REMOVED' "$OUT/red-port.out"; echo "red-port removed lines: $(grep -c '^RED-REMOVED' "$OUT/red-port.out") (printed verbatim:)"
sed 's/^/  /' "$OUT/red-port.out"
check $rc "red tree = base + head $FENCE + head $SAFETY minus 4 fns that need the PR's code"
git -C "$SRC" status --short | sed 's/^/RED_TREE /'
run_tree red
read -r P F G B < <(totals "$OUT/run-red.log")
got=$(awk '$1 == "FAILED" {print $2}' "$OUT/run-red.res" | sort | xargs)
want=$(echo "$RED_FAIL" | xargs -n1 | sort | xargs)
[ "$B" = 1 ] && [ "$got" = "$want" ]; check $? "red: builds and fails exactly the expected carried-over tests (got [$got])"
panics "$OUT/run-red.log" "$HEADLINE" >"$OUT/red-headline.txt"
grep -n '' "$OUT/red-headline.txt" | head -8 | sed 's/^/  HEADLINE red | /'
grep -q "$HEADLINE_MSG" "$OUT/red-headline.txt" && grep -Eq 'left: \[\]' "$OUT/red-headline.txt"
check $? "red: $HEADLINE fails for the stated reason ('$HEADLINE_MSG', left: [])"
hs=$(awk -v n="$HEADLINE" '$2 == n {print $1}' "$OUT/run-head.res")
echo "REDGREEN $HEADLINE red=FAILED head=${hs:-MISSING}"
[ "$hs" = ok ]; check $? "head: $HEADLINE passes"

step "4. trial merge of the PR head into main $MAIN, both test files (card step 2)"
state merged >"$OUT/merge.out" 2>&1; rc=$?
sed 's/^/  merge | /' "$OUT/merge.out"
echo "conflicts: $(git -C "$SRC" diff --name-only --diff-filter=U | wc -l) $(git -C "$SRC" diff --name-only --diff-filter=U | xargs)"
check $rc "git merge --no-ff $HEAD_ onto $MAIN: clean (merge commit $(git -C "$SRC" rev-parse HEAD), never pushed)"
echo "main..head files also changed on main since base: $(comm -12 <(git -C "$SRC" diff --name-only "$BASE" "$MAIN" | sort) <(git -C "$SRC" diff --name-only "$BASE" "$HEAD_" | sort) | xargs)"
run_tree merged
read -r P F G B < <(totals "$OUT/run-merged.log")
[ "$B" = 1 ] && [ "$F" = 0 ] && [ "$P" -gt 0 ]; check $? "merged: passed=$P failed=0 ignored=$G"

step "5. review-only edge cases e1-e7 on scratch = head + scratch.patch (card step 3)"
state scratch; check $? "scratch tree = head + scratch.patch (applies cleanly)"
git -C "$SRC" diff --stat | sed 's/^/  scratch | /'
rc=$(lib_test "$OUT/edge.log" "${FILTER}edge_" --show-output --test-threads 1); echo "cargo test -p $PKG --lib -- ${FILTER}edge_ --show-output --test-threads 1 rc=$rc"
read -r P F G B < <(totals "$OUT/edge.log"); echo "EDGE_RUN passed=$P failed=$F ignored=$G result_lines=$B"
[ "$B" = 0 ] && compile_errors "$OUT/edge.log" | sed 's/^/  BUILD edge /'
results "$OUT/edge.log" | sed 's/^/EDGE_TEST /'
grep -E '^EDGE [ed][0-9]+ ' "$OUT/edge.log"
for id in $EDGE_IDS; do
  e=$(grep -c "^EDGE $id EXPECT " "$OUT/edge.log"); r=$(grep -c "^EDGE $id RESULT .*pass$" "$OUT/edge.log")
  s=$(results "$OUT/edge.log" | awk -v p="edge_${id}_" 'index($2, p) == 1 {print $1}')
  [ "$e" -ge 1 ] && [ "$r" = "$e" ] && [ "$s" = ok ]; check $? "edge $id: $e prestated expectation(s), $r RESULT pass, test $s"
done
[ "$rc" = 0 ] && [ "$F" = 0 ] && [ "$P" = 9 ]; check $? "edge run: 9 passed (e1-e7 + diagnostics d1 d2, which only print reads), 0 failed"
awk '$1 == "FAILED" {print $2}' <(results "$OUT/edge.log") | while read -r n; do
  panics "$OUT/edge.log" "$n" | grep -v '^EDGE ' | head -6 | sed "s/^/  PANIC edge $n /"
done

step "6. revert the scratch tree; live nodes untouched"
git -C "$SRC" checkout -q -f --detach "$HEAD_" && git -C "$SRC" clean -q -fdx -- crates
s=$(git -C "$SRC" status --porcelain --untracked-files=all -- crates); d=$(git -C "$SRC" diff HEAD | wc -l)
echo "after: HEAD=$(git -C "$SRC" rev-parse HEAD) status_lines=$(echo -n "$s" | grep -c .) diff_lines=$d"
[ -z "$s" ] && [ "$d" -eq 0 ]; check $? "scratch edits reverted (tree = head, clean)"
AFTER=$(live_nodes); echo "# live node containers (after):"; echo "${AFTER:-<none>}"
[ "$BEFORE" = "$AFTER" ]; check $? "live node containers unchanged (name, state, start time, restarts)"

echo
echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
