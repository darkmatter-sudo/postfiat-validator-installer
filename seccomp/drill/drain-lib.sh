# drain-lib.sh: pft-keyescrow drift caused by live-run.sh's own notifier env swap (live-05 2026-12-02: step 1 rewrites
# the notifier env files, which are pft-keyescrow items, so PFTKeyEscrowStale{reason=drift} went pending on both hosts
# 1 h into the run and the step-9 drain timed out on it). The drain may skip that alert only while the swap is live;
# restore() then refreshes the inventory on both hosts (files byte-identical again -> drift 0) and drains once more.
# Sourced by live-run.sh and tests/run-tests.sh (env DRAIN_LIB).
# shellcheck shell=bash

# drain lines "NAME{host=H,group=G} STATE[ reason=R]" on stdin, SWAP(0|1) -> the same lines without
# PFTKeyEscrowStale reason=drift while SWAP=1 (reason=age, every other alert, and every line while SWAP=0 are kept)
drop_swap_drift() {
  if [ "$1" = 1 ]; then grep -vE '^PFTKeyEscrowStale\{[^}]*\} (pending|firing) reason=drift$' || true; else cat; fi
}

# `pft-keyescrow inventory` output -> rc 0 if its RESULT line reports escrow drift 0 and exit 0; anything else rc 1
escrow_clean() {
  grep -E '^RESULT: ' <<<"$1" | tail -1 | grep -qE '; escrow drift 0, .* -> exit 0$'
}
