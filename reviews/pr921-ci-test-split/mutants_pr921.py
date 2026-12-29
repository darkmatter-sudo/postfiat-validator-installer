#!/usr/bin/env python3
"""Write the four workflow mutants of PR #921's rust-ci.yml used by review-run.sh.

  mutants_pr921.py <head rust-ci.yml> <out dir>

Each mutant is one text edit whose anchor must occur exactly once in the head workflow; the script prints the
unified diff of every mutant and exits 1 if an anchor is missing or repeated.
  M1 omitted root-only test   test-node-root skips a test that exists only with new-devnet-accounts
  M2 duplicate in one build   test-node-root runs that test a second time in the same (debug, root) build
  M3 root job masks default   the default `test` job skips a test that both builds have; test-node-root still runs it
  M4 -p feature mismatch      test-node-root's timing step drops --features new-devnet-accounts
"""

import difflib
import sys
from pathlib import Path

ROOT_ONLY = "tests::fastpay_account_epoch::owned_deposit_settlement_window_boundary"
SHARED = "storage_migration::storage_migration_tests::missing_manifest_keeps_its_reason"
I = " " * 10
ROOT_MAIN = f"{I}cargo test -p postfiat-node --features new-devnet-accounts --locked --no-fail-fast -- --skip orchard \\\n"
ROOT_TIMING = f"{I}cargo test -p postfiat-node --features new-devnet-accounts --locked -- --exact --test-threads=1 \\\n"
DEFAULT_MAIN = (
    f"{I}cargo test -p postfiat-node --locked --no-fail-fast -- --skip orchard \\\n"
)

MUTANTS = {
    "M1": (
        ROOT_MAIN,
        ROOT_MAIN.replace(
            "--skip orchard", f"--skip orchard --skip {ROOT_ONLY.rsplit('::', 1)[1]}"
        ),
    ),
    "M2": (
        ROOT_TIMING,
        f"{I}cargo test -p postfiat-node --features new-devnet-accounts --locked -- --exact {ROOT_ONLY}\n"
        + ROOT_TIMING,
    ),
    "M3": (
        DEFAULT_MAIN,
        DEFAULT_MAIN.replace("--skip orchard", f"--skip orchard --skip {SHARED}"),
    ),
    "M4": (ROOT_TIMING, ROOT_TIMING.replace(" --features new-devnet-accounts", "")),
}


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    head = Path(sys.argv[1]).read_text()
    out = Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    bad = 0
    for name, (old, new) in MUTANTS.items():
        n = head.count(old)
        if n != 1:
            print(f"{name}: anchor occurs {n} times: {old.strip()}")
            bad += 1
            continue
        text = head.replace(old, new)
        (out / f"{name}.yml").write_text(text)
        diff = difflib.unified_diff(
            head.splitlines(True),
            text.splitlines(True),
            "head/rust-ci.yml",
            f"{name}/rust-ci.yml",
            n=0,
        )
        sys.stdout.writelines(diff)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
