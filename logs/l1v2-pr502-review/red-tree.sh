#!/usr/bin/env bash
# Build the red tree for the PR #502 review from a base worktree (review only, never pushed).
#   tests-only: copy the PR's new test file and its one-line include from the head commit
#               (no PR source: the tests then cannot compile, which 3a records)
#   plumbing:   also copy the PR's gate plumbing (nft_escrow_asset_execution.rs: field,
#               builder, fastpay_reveal_pruning_v1_active) and add a NO-OP
#               prune_fastpay_recovery_reveals_v1, then commit with a fixed identity and
#               date so the red commit SHA is the same on every run
# Usage: red-tree.sh <tests-only|plumbing> <red-worktree> <l1v2-clone> <head-sha>
set -euo pipefail
mode=$1 red=$2 repo=$3 head=$4
cd "$red"
show() { git -C "$repo" show "$head:$1" > "$1"; }
case $mode in
  tests-only)
    show crates/execution/src/fastpay_reveal_pruning_tests.rs
    show crates/execution/src/fastpay_recovery_v2_tests.rs
    git status --short ;;
  plumbing)
    show crates/execution/src/nft_escrow_asset_execution.rs
    python3 -I - crates/execution/src/owned_transfer_recovery.rs <<'PY'
import sys
p = sys.argv[1]
s = open(p, newline="").read()
anchor = "pub fn record_fastpay_recovery_reveal_v1("
assert s.count(anchor) == 1, "anchor count"
stub = (
    "/// RED-TREE STUB (review only, not part of PR #502): same signature as the\n"
    "/// PR's pruning function, but prunes nothing, so the PR's tests compile\n"
    "/// against base behaviour and fail by assertion where pruning is required.\n"
    "#[allow(dead_code)]\n"
    "pub(crate) fn prune_fastpay_recovery_reveals_v1(_ledger: &mut LedgerState) {}\n\n"
)
open(p, "w", newline="").write(s.replace(anchor, stub + anchor))
PY
    git add -A
    GIT_AUTHOR_DATE=2026-12-05T00:00:00Z GIT_COMMITTER_DATE=2026-12-05T00:00:00Z \
      git -c user.name=review -c user.email=review@invalid commit -q \
      -m "red tree (review only): base + PR #502 reveal_retention tests + gate plumbing + no-op prune stub"
    git status --short ;;
  *) echo "usage: red-tree.sh <tests-only|plumbing> <red-worktree> <l1v2-clone> <head-sha>" >&2; exit 2 ;;
esac
