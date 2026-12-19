#!/usr/bin/env bash
# Diagnostics d1/d2 (fence-status read vs anchor index, one block after anchoring) at the merge base AND at the
# PR head, same test code on both sides, so "the read goes stale at the merge base too" is traceable to a log.
# Usage: diag-d1d2.sh <postfiatl1v2 clone> <scratch dir>   (same arguments and containers as review-run.sh)
# Trees: dbase = red tree of review-run.sh (merge base + head copies of both test files, minus the PR-only
#   helper/tests, red-port.py) + scratch.patch; dhead = PR head + scratch.patch. On both, d-only.py then drops
#   e1-e7 and their helpers (they call PR-only code), so only d1, d2 and the helpers they use remain.
# Prints every EDGE d line per tree and CHECK lines; ends with "RESULT fails=N"; exit 0 only if N=0.
set -uo pipefail
export TZ=UTC

BASE=fbc39a3cdec6399b097ab17874debcaf1df3f4fb   # merge base (card pin)
HEAD_=a74a33d32c7d6a79690d91a2fd215bc37bb442dd  # PR #815 head (card pin)
IMG=rust:1.95.0-bookworm
MEM=${MEM:-5500m}; CPUS=${CPUS:-2}; BUILD_JOBS=${BUILD_JOBS:-2}
CACHE=${PR815_CACHE:-$HOME/.cache/pr815}
RUSTUP_DIR=$CACHE/rustup; CARGO_DIR=$CACHE/cargo; TARGET_DIR=$CACHE/target
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=postfiat-node
TD=crates/node/src/tests
FENCE=$TD/fastpay_fence_status_tests.rs
SAFETY=$TD/fastpay_payment_safety.rs
FILTER=tests::fastpay_payment_safety::edge_d
RED_DROP="carried_over_locks a_carried_over_fastpay_step_whose_input_was_spent_is_never_offered
a_carried_over_fastpay_step_is_not_offered_after_its_order_window_closed
a_failing_carried_over_fastpay_step_does_not_keep_a_valid_one_out"
D_DROP="edge_anchor_heights edge_log_status edge_e1_window_boundary_pair_at_expires_and_expires_plus_one
edge_e2_input_spent_before_next_proposal_stays_out_after_restart
edge_e3_fence_absent_from_ledger_but_anchored_is_not_offered
edge_e4_second_step_on_one_input_never_offered_after_first_anchors
edge_e7_all_validators_restart_before_offer_and_after_anchor edge_try_sign
edge_e5_per_block_cap_holds_for_carried_over_steps edge_e6_case edge_e6_last_free_lock_slot_with_an_owned_deposit"

[ $# -eq 2 ] || { echo "usage: $0 <postfiatl1v2 clone> <scratch dir>" >&2; exit 2; }
for tool in git docker python3 sha256sum grep awk sed sort; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
REPO=$(cd "$1" && pwd) || exit 2
mkdir -p "$2" && SCR=$(cd "$2" && pwd) || exit 2
[ -z "$(ls -A "$SCR")" ] || { echo "scratch dir not empty" >&2; exit 2; }
mkdir -p "$RUSTUP_DIR" "$CARGO_DIR" "$TARGET_DIR/tmp" "$SCR/out"
SRC=$SCR/src; OUT=$SCR/out

fails=0
check() { if [ "$1" -eq 0 ]; then echo "CHECK ok   $2"; else echo "CHECK FAIL $2"; fails=$((fails + 1)); fi; }
cargo_c() { # <network> <args...> : cargo in the pinned image (same settings as review-run.sh)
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
tree() { # <dbase|dhead>
  git -C "$SRC" checkout -q -f --detach "$HEAD_" && git -C "$SRC" clean -q -fdx -- crates || return 1
  if [ "$1" = dbase ]; then
    git -C "$SRC" checkout -q -f --detach "$BASE" || return 1
    git -C "$SRC" show "$HEAD_:$FENCE" >"$SRC/$FENCE" && git -C "$SRC" show "$HEAD_:$SAFETY" >"$SRC/$SAFETY" || return 1
    # shellcheck disable=SC2086
    python3 -I "$HERE/red-port.py" "$SRC/$FENCE" $RED_DROP >"$OUT/redport-$1.txt" || return 1
  fi
  git -C "$SRC" apply --whitespace=nowarn "$HERE/scratch.patch" || return 1
  # shellcheck disable=SC2086
  python3 -I "$HERE/red-port.py" "$SRC/$FENCE" $D_DROP >"$OUT/donly-$1.txt"
}
shape() { # <log> : the d READ lines with the per-run digests masked (they differ on every run by design)
  grep -E '^EDGE d[12] READ ' "$1" | sed -E 's/(order|certificate)_digest: "[0-9a-f]+"/\1_digest: <digest>/g' | sort
}

echo "## diag-d1d2  ($(date -u +%FT%TZ))"
git clone -q --no-checkout "$REPO" "$SRC" || exit 2
for c in "$BASE" "$HEAD_"; do
  git -C "$SRC" cat-file -e "$c^{commit}" 2>/dev/null ||
    git -C "$SRC" fetch -q https://github.com/postfiatorg/postfiatl1v2.git pull/815/head 2>/dev/null
  git -C "$SRC" cat-file -e "$c^{commit}" 2>/dev/null; check $? "commit $c present"
done
docker image inspect "$IMG" >/dev/null 2>&1; check $? "image $IMG present locally (never pulled by this script)"
for f in red-port.py scratch.patch diag-d1d2.sh; do echo "sha256 review $f $(sha256sum <"$HERE/$f" | cut -d' ' -f1)"; done

for t in dbase dhead; do
  echo; echo "## tree $t  ($(date -u +%FT%TZ))"
  tree "$t"; check $? "tree $t ready (HEAD $(git -C "$SRC" rev-parse HEAD))"
  echo "fns left in $FENCE matching edge_: $(grep -oE '^fn edge_\w+' "$SRC/$FENCE" | sed 's/^fn //' | tr '\n' ' ')"
  for f in crates/node/src/fastpay_recovery_node.rs crates/node/src/account_block_budget.rs; do
    echo "sha256 $t $f $(sha256sum <"$SRC/$f" | cut -d' ' -f1)"
  done
  cargo_c none cargo test --locked --offline -p "$PKG" --lib -- "$FILTER" --show-output --test-threads 1 >"$OUT/$t.log" 2>&1
  rc=$?; echo "cargo test -p $PKG --lib -- $FILTER --show-output --test-threads 1 ($t) rc=$rc"
  grep -E '^test .* \.\.\. (ok|FAILED|ignored)$|^test result:' "$OUT/$t.log" | sed "s/^/  $t /"
  grep -E '^EDGE d[12] ' "$OUT/$t.log" | sed "s/^/$t /"
  [ "$rc" -eq 0 ] && [ "$(grep -cE '^test .*edge_d[12]_.* \.\.\. ok$' "$OUT/$t.log")" -eq 2 ]
  check $? "$t: edge_d1 and edge_d2 ran and passed"
  stale=$(grep -cE '^EDGE d[12] READ after_later_block decision=None digest_some=false anchored=None observed=3 anchor_index=Some\(2\)$' "$OUT/$t.log")
  [ "$stale" -eq 2 ]; check $? "$t: one block after anchoring, fence-status says not anchored while anchor index = Some(2) (d1 and d2: $stale/2)"
  shape "$OUT/$t.log" >"$OUT/$t.shape"
done

echo; echo "## base vs head"
diff "$OUT/dbase.shape" "$OUT/dhead.shape" >"$OUT/shape.diff"; d=$?
sed 's/^/  diff /' "$OUT/shape.diff"
n=$(wc -l <"$OUT/dbase.shape")
[ "$d" -eq 0 ] && [ "$n" -eq 6 ]
check $? "all 6 d1/d2 READ lines identical at base and head once per-run digests are masked (diff rc=$d, lines=$n)"
git -C "$SRC" checkout -q -f --detach "$HEAD_" && git -C "$SRC" clean -q -fdx -- crates
echo; echo "RESULT fails=$fails"
[ "$fails" -eq 0 ]
