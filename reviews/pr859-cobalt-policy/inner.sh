#!/usr/bin/env bash
# Runs inside a throwaway rust:1.95.0-bookworm container started by review-run.sh, as the calling user.
# Usage: inner.sh SCRATCH PHASE [ARG]
#   fetch           cargo fetch --locked in the head and base trees (the only phase with network)
#   focus TREE      the PR's focused filters in TREE (head or base), --features new-devnet-accounts, own target dir
#   edge            unmutated control: edge_pr859.rs appended inside `mod tests` of the head's cobalt_authority.rs, then
#                   the mutant filter (cobalt_authority::tests:: = the PR's 3 cobalt tests + the 3 review_pr859 tests)
#   mut NAME        apply mutant NAME (mutants.py), append the edge tests, run the mutant filter, restore the tree
# Tests run with the default output capture plus --show-output, so every "test X ... ok|FAILED" result line stays on
# its own line and the EDGE rows of passing tests are printed in their own "successes:" section.
set -uo pipefail
SCR=$1 PHASE=$2 ARG=${3:-} B=/b
export HOME=$SCR/home CARGO_HOME=$SCR/cargo RUSTUP_HOME=$SCR/rustup
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0
export PATH=$CARGO_HOME/bin:$PATH
mkdir -p "$HOME"
[ -d "$CARGO_HOME/bin" ] || cp -a /usr/local/cargo/. "$CARGO_HOME/"
[ -d "$RUSTUP_HOME/toolchains" ] || cp -a /usr/local/rustup/. "$RUSTUP_HOME/"
H=$SCR/head
F=crates/node/src/cobalt_authority.rs
FEAT=(--features new-devnet-accounts)
FILTERS=(cobalt_authority::tests:: tests::governance_bft_quorum:: solana_exit_testnet)
MFILTER=(cobalt_authority::tests::)   # mutant/control filter; the bft_quorum + solana filters add ~7 min per run
quiet() { grep -vE '^\s*(Compiling|Downloaded|Downloading|Updating|Locking|Adding|Fresh|Blocking) |^info: (syncing|latest|downloading|installing)'; }
add_edge() { # append the review-only module inside `mod tests` of the head's cobalt_authority.rs
  python3 -I - "$H/$F" "$B/edge_pr859.rs" <<'PY' || return 3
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
  fetch)
    echo "inner: $(cd "$H" && rustc --version), $(cd "$H" && cargo --version)"
    for t in head base; do
      (cd "$SCR/$t" && cargo fetch --locked 2>&1 | quiet | tail -5; exit "${PIPESTATUS[0]}")
      echo "STEP fetch-$t rc=$?"
    done
    ;;
  focus)
    export CARGO_TARGET_DIR=$SCR/target-$ARG
    echo "inner: $(cd "$SCR/$ARG" && rustc --version), $(cd "$SCR/$ARG" && cargo --version), tree $(git -C "$SCR/$ARG" rev-parse HEAD)"
    echo "== [$ARG] cargo test --offline --locked -p postfiat-node --lib --features new-devnet-accounts -- ${FILTERS[*]} --show-output"
    (cd "$SCR/$ARG" && cargo test --offline --locked -p postfiat-node --lib "${FEAT[@]}" -- "${FILTERS[@]}" --show-output 2>&1 | quiet; exit "${PIPESTATUS[0]}")
    echo "STEP focus-$ARG rc=$?"
    ;;
  edge)
    export CARGO_TARGET_DIR=$SCR/target-head
    add_edge || exit 3
    echo "== cargo test --offline --locked -p postfiat-node --lib --features new-devnet-accounts -- ${MFILTER[*]} --test-threads 3 --show-output"
    (cd "$H" && cargo test --offline --locked -p postfiat-node --lib "${FEAT[@]}" -- "${MFILTER[@]}" --test-threads 3 --show-output 2>&1 | quiet; exit "${PIPESTATUS[0]}")
    echo "STEP edge rc=$?"
    git -C "$H" checkout -q -- crates
    restored
    ;;
  mut)
    export CARGO_TARGET_DIR=$SCR/target-head
    python3 -I "$B/mutants.py" apply "$H" "$ARG"; rc=$?
    echo "STEP apply rc=$rc"
    [ "$rc" -eq 0 ] || exit 3
    add_edge || exit 3
    echo "== cargo test --offline --locked -p postfiat-node --lib --features new-devnet-accounts -- ${MFILTER[*]} --test-threads 3 --show-output"
    (cd "$H" && cargo test --offline --locked -p postfiat-node --lib "${FEAT[@]}" -- "${MFILTER[@]}" --test-threads 3 --show-output 2>&1 | quiet; exit "${PIPESTATUS[0]}")
    echo "STEP test rc=$?"
    git -C "$H" checkout -q -- crates
    restored
    ;;
  *) echo "unknown phase $PHASE"; exit 2 ;;
esac
