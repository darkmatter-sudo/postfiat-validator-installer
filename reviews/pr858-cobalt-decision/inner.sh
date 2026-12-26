#!/usr/bin/env bash
# Runs inside the throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH PHASE [ARG]
#   pr-default      PR tests (cobalt_authority::tests::) at head, default features
#   pr-devnet       PR tests at head with --features new-devnet-accounts
#   related TREE    tests::governance_bft_quorum:: + consensus_artifacts::compact::tests:: in TREE (head or base),
#                   --features new-devnet-accounts, own target dir per tree
#   edge            review-only edge tests (edge_pr858.rs appended to a scratch copy of cobalt_authority.rs)
#   mut NAME        apply mutant NAME (mutants.py), append the edge tests, run every cobalt_authority::tests:: test,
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
F=crates/node/src/cobalt_authority.rs
FEAT=(--features new-devnet-accounts)
quiet() { grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking) |^info: (syncing|latest|downloading|installing)'; }
add_edge() { # append the review-only module inside `mod tests` of the tree's cobalt_authority.rs
  python3 -I - "$H/$F" "$B/edge_pr858.rs" <<'PY' || return 3
import sys
path, edge = sys.argv[1], open(sys.argv[2]).read()
text = open(path).read()
assert text.endswith("    }\n}\n"), "unexpected end of cobalt_authority.rs"
print("edge module appended after line", text.count("\n") - 1)
open(path, "w").write(text[:-2] + edge + "}\n")
PY
}
restored() { git -C "$H" status --porcelain | sed 's/^/dirty /'; echo "STEP restored rc=$(git -C "$H" status --porcelain | wc -l)"; }

case $PHASE in
  pr-default)
    echo "inner: $(cd "$H" && rustc --version), $(cd "$H" && cargo --version)"
    echo "== cargo test --locked -p postfiat-node --lib -- cobalt_authority::tests::"
    (cd "$H" && cargo test --locked -p postfiat-node --lib -- cobalt_authority::tests:: 2>&1 | quiet)
    echo "STEP pr-default rc=${PIPESTATUS[0]}"
    ;;
  pr-devnet)
    echo "== cargo test --locked -p postfiat-node --lib --features new-devnet-accounts -- cobalt_authority::tests::"
    (cd "$H" && cargo test --locked -p postfiat-node --lib "${FEAT[@]}" -- cobalt_authority::tests:: 2>&1 | quiet)
    echo "STEP pr-devnet rc=${PIPESTATUS[0]}"
    ;;
  related)
    export CARGO_TARGET_DIR=$SCR/target-$ARG
    echo "== [$ARG] cargo test --locked -p postfiat-node --lib --features new-devnet-accounts -- tests::governance_bft_quorum:: consensus_artifacts::compact::tests::"
    (cd "$SCR/$ARG" && cargo test --locked -p postfiat-node --lib "${FEAT[@]}" -- \
      tests::governance_bft_quorum:: consensus_artifacts::compact::tests:: 2>&1 | quiet)
    echo "STEP related-$ARG rc=${PIPESTATUS[0]}"
    ;;
  edge)
    add_edge || exit 3
    echo "== cargo test --locked -p postfiat-node --lib --features new-devnet-accounts -- review_pr858 --nocapture --test-threads 1"
    (cd "$H" && cargo test --locked -p postfiat-node --lib "${FEAT[@]}" -- review_pr858 --nocapture --test-threads 1 2>&1 | quiet)
    echo "STEP edge rc=${PIPESTATUS[0]}"
    git -C "$H" checkout -q -- crates
    restored
    ;;
  mut)
    python3 -I "$B/mutants.py" apply "$H" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    add_edge || exit 3
    echo "== cargo test --locked -p postfiat-node --lib --features new-devnet-accounts -- cobalt_authority::tests:: --test-threads 3"
    (cd "$H" && cargo test --locked -p postfiat-node --lib "${FEAT[@]}" -- cobalt_authority::tests:: --test-threads 3 2>&1 | quiet)
    echo "STEP test rc=${PIPESTATUS[0]}"
    git -C "$H" checkout -q -- crates
    restored
    ;;
  *) echo "unknown phase $PHASE"; exit 2 ;;
esac
