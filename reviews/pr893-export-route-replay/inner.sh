#!/usr/bin/env bash
# Runs inside the throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH PHASE [ARG]
#   head-lib        execution_actions::transparent_batch_through_tests (the PR's lib test) at head
#   head-receipt    the PR's ignored export-receipt command (docs/navcoins/pftl-tools.md, debug as documented) at
#                   head, with PFTL_EXPORT_V2_FIXTURE_DIR=SCRATCH/fixture (the chain the edge rows copy)
#   head-rotation   pftl_uniswap_export_rotation_tests:: (ignored, real transport) at head
#   base-red        the PR's test files on a copy of base: lib test build, then bin test build (own target dir)
#   edge            review-only edge rows (edge_pr893.rs) at head, on copies of SCRATCH/fixture
#   mut NAME        apply mutant NAME (mutants.py), add the edge rows, run the PR's lib test + the edge rows,
#                   restore the tree
set -uo pipefail
SCR=$1 PHASE=$2 ARG=${3:-} B=/b
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup CARGO_TARGET_DIR=$SCR/target-head
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0
export PATH=$CARGO_HOME/bin:$PATH
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
H=$SCR/head
T4=crates/node/src/pfusdc_tier4.rs
LIBT=execution_actions::transparent_batch_through_tests::keeps_what_the_block_runs_up_to_the_named_transaction
RCPT=pftl_uniswap_export_receipt_tests::queued_exports_verify_in_the_export_guests_after_the_route_moves_on
quiet() { # cargo progress and the test networks' legacy-format upgrade warnings (one per state file per node)
  grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking) |^info: (syncing|latest|downloading|installing)|^warning: (state file|genesis|node state) .* has no integrity tag'
}
add_edge() { # copy the edge rows next to pfusdc_tier4.rs and include them at its end (test builds only)
  cp "$B/edge_pr893.rs" "$H/crates/node/src/review_pr893_edges.rs" || return 3
  printf '\n#[cfg(test)]\n#[path = "review_pr893_edges.rs"]\nmod review_pr893_edges;\n' >> "$H/$T4"
  echo "edge rows included after line $(($(wc -l < "$H/$T4") - 4)) of $T4"
}
restore() {
  git -C "$H" checkout -q -- crates && rm -f "$H/crates/node/src/review_pr893_edges.rs"
  git -C "$H" status --porcelain | sed 's/^/dirty /'; echo "STEP restored rc=$(git -C "$H" status --porcelain | wc -l)"
}
edge_env() { rm -rf "$SCR/edge-scratch" && mkdir -p "$SCR/edge-scratch"; export PR893_FIXTURE=$SCR/fixture PR893_SCRATCH=$SCR/edge-scratch; }

case $PHASE in
  head-lib)
    echo "inner: $(cd "$H" && rustc --version), $(cd "$H" && cargo --version)"
    echo "== cargo test --locked -p postfiat-node --lib -- --exact $LIBT"
    (cd "$H" && cargo test --locked -p postfiat-node --lib -- --exact "$LIBT" 2>&1 | quiet)
    echo "STEP head-lib rc=${PIPESTATUS[0]}"
    ;;
  head-receipt)
    rm -rf "$SCR/fixture" && mkdir -p "$SCR/fixture"
    echo "== PFTL_EXPORT_V2_FIXTURE_DIR=<scratch>/fixture cargo test --locked -p postfiat-node --bin postfiat-node -- --ignored --exact --nocapture --test-threads=1 $RCPT"
    (cd "$H" && PFTL_EXPORT_V2_FIXTURE_DIR=$SCR/fixture cargo test --locked -p postfiat-node --bin postfiat-node -- \
      --ignored --exact --nocapture --test-threads=1 "$RCPT" 2>&1 | quiet)
    echo "STEP head-receipt rc=${PIPESTATUS[0]}"
    echo "fixture files: $(find "$SCR/fixture" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ')"
    ;;
  head-rotation)
    echo "== cargo test --locked -p postfiat-node --bin postfiat-node -- --ignored --test-threads=1 pftl_uniswap_export_rotation_tests::"
    (cd "$H" && cargo test --locked -p postfiat-node --bin postfiat-node -- --ignored --test-threads=1 \
      pftl_uniswap_export_rotation_tests:: 2>&1 | quiet)
    echo "STEP head-rotation rc=${PIPESTATUS[0]}"
    ;;
  base-red)
    export CARGO_TARGET_DIR=$SCR/target-base
    R=$SCR/base
    for f in crates/node/src/main_parts/tests/pftl_uniswap_export_receipt_tests.rs \
             crates/node/src/main_parts/tests/pftl_uniswap_export_rotation_tests.rs \
             crates/node/src/main_parts/tests.rs; do
      cp "$H/$f" "$R/$f" && echo "base <- head $f"
    done
    # the PR's lib test module: head execution_actions.rs from `mod transparent_batch_through_tests` to its closing brace
    awk '/^mod transparent_batch_through_tests \{$/ {print "#[cfg(test)]"; p = 1} p {print} p && /^\}$/ {exit}' \
      "$H/crates/node/src/execution_actions.rs" > "$SCR/libtest.rs"
    echo "base <- head execution_actions.rs test module ($(wc -l < "$SCR/libtest.rs") lines, sha256 $(sha256sum < "$SCR/libtest.rs" | cut -c1-16)), appended after line $(wc -l < "$R/crates/node/src/execution_actions.rs")"
    { echo; cat "$SCR/libtest.rs"; } >> "$R/crates/node/src/execution_actions.rs"
    git -C "$R" status --porcelain | sed 's/^/base tree /'
    echo "== [base+PR tests] cargo test --locked -p postfiat-node --lib -- --exact $LIBT"
    (cd "$R" && cargo test --locked -p postfiat-node --lib -- --exact "$LIBT" 2>&1 | quiet)
    echo "STEP base-lib rc=${PIPESTATUS[0]}"
    echo "== [base+PR tests] cargo test --locked -p postfiat-node --bin postfiat-node -- --ignored --exact --test-threads=1 $RCPT"
    (cd "$R" && cargo test --locked -p postfiat-node --bin postfiat-node -- --ignored --exact --test-threads=1 "$RCPT" 2>&1 | quiet)
    echo "STEP base-bin rc=${PIPESTATUS[0]}"
    ;;
  edge)
    add_edge || exit 3
    edge_env
    echo "== cargo test --locked -p postfiat-node --lib -- --ignored --show-output --test-threads=1 review_pr893_edges::"
    (cd "$H" && cargo test --locked -p postfiat-node --lib -- --ignored --show-output --test-threads=1 review_pr893_edges:: 2>&1 | quiet)
    echo "STEP edge rc=${PIPESTATUS[0]}"
    restore
    ;;
  mut)
    python3 -I "$B/mutants.py" apply "$H" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    add_edge || exit 3
    edge_env
    # output captured (no --nocapture): a failed test's EDGE lines come in its own ---- section, never on the
    # `test ... FAILED` line
    echo "== cargo test --locked -p postfiat-node --lib -- --include-ignored --test-threads=1 transparent_batch_through_tests:: review_pr893_edges::"
    (cd "$H" && cargo test --locked -p postfiat-node --lib -- --include-ignored --test-threads=1 \
      transparent_batch_through_tests:: review_pr893_edges:: 2>&1 | quiet)
    echo "STEP test rc=${PIPESTATUS[0]}"
    restore
    ;;
  *) echo "unknown phase $PHASE"; exit 2 ;;
esac
