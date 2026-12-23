#!/usr/bin/env python3
"""Mutants for the PR #886 review. Each mutant is (name, [(file, old, new), ...], expect).

W* = weakened copies of the safe rule (the proofs must reject each one).
L* = other Lean mutants, R* = Rust mutants (test copy or signer code).
Every `old` must occur exactly once in its file; anything else is an error, never a skip.

Usage:
  mutants.py list                      one line per mutant: name, kind, files, expected result
  mutants.py apply TREE NAME           edit TREE in place, print each changed line
"""
import sys
from pathlib import Path

SR = "formal/lean/fastpay-v3/FastPayV3/SignerRecord.lean"
GT = "crates/node/src/validator_signer_guard/tests.rs"
FP = "crates/node/src/validator_signer_guard/fastpay.rs"
PT = "crates/execution/src/fastpay_pruning_tests.rs"

DROP_INPUTS = (GT, '(keep_inputs && key.starts_with("input|"))', '(keep_inputs && key.starts_with("none|"))')

MUTANTS = [
    ("W1-no-tombstone-check",
     [(SR, "!r.tombstones.contains i &&", "")],
     "lean: build fails in SignerRecord.Sound.act"),
    ("W2-any-lock-may-reuse-input",
     [(SR, "e.input != i || e.lock == c.lock", "e.input != i || true")],
     "lean: build fails in SignerRecord.Sound.act"),
    ("W3-prune-without-tombstones",
     [(SR, "| .prune P => r.pruneToTombstones P", "| .prune P => r.pruneByClose P")],
     "lean: build fails in SignerRecord.Sound.act"),
    ("W4-drop-retired-unrecorded",
     [(SR, "retired := gone ++ r.retired }", "retired := r.retired }")],
     "lean: build fails in SignerRecord.Sound.act"),
    ("W5-prune-loses-old-tombstones",
     [(SR, ".map (·.input) ++ r.tombstones }", ".map (·.input) }")],
     "lean: build fails in SignerRecord.Sound.act"),
    ("L1-second-order-closes-before-P",
     [(SR, "recoveryClosesAtHeight := 150 }", "recoveryClosesAtHeight := 120 }")],
     "lean: build fails in close_pruning_two_certificates"),
    ("L2-fixture-prunes-to-tombstones",
     [(SR, ".sign orderA.claim).pruneByClose 125)", ".sign orderA.claim).pruneToTombstones 125)")],
     "lean: build fails in close_pruning_two_certificates"),
    ("L3-theorem-prunes-to-tombstones",
     [(SR, ".sign a).pruneByClose P |>.sign b).signed = [b, a]",
       ".sign a).pruneToTombstones P |>.sign b).signed = [b, a]")],
     "lean: build fails in close_pruning_signs_again"),
    ("R1-copy-drops-input-entries",
     [DROP_INPUTS],
     "rust-node: input_entries_must_outlive_the_recovery_window fails (entry count 2, expected 3)"),
    ("R2-copy-drops-inputs-count-relaxed",
     [DROP_INPUTS, (GT, "if keep_inputs { 3 } else { 2 }", "2")],
     "rust-node: input_entries_must_outlive_the_recovery_window fails at unwrap_err: the key signs the second order"),
    ("R3-signer-ignores-input-conflict",
     [(FP, "Some(existing) if *existing != identity => {", "Some(existing) if false && *existing != identity => {")],
     "rust-node: input_entries_must_outlive_the_recovery_window fails (second order signed before any pruning)"),
    ("R4-no-redemption-v1",
     [(PT, "with_fastpay_redemption_v1_activation_height(Some(96))",
       "with_fastpay_redemption_v1_activation_height(None)")],
     "rust-exec: a_second_certificate_after_the_close_voids_a_payable_first_one fails"),
]


def main() -> int:
    if sys.argv[1:2] == ["list"]:
        for name, edits, expect in MUTANTS:
            print(f"{name}\t{','.join(sorted({e[0] for e in edits}))}\t{expect}")
        return 0
    if len(sys.argv) != 4 or sys.argv[1] != "apply":
        print(__doc__, file=sys.stderr)
        return 2
    tree, name = Path(sys.argv[2]), sys.argv[3]
    found = [m for m in MUTANTS if m[0] == name]
    if len(found) != 1:
        print(f"unknown mutant {name}", file=sys.stderr)
        return 2
    for path, old, new in found[0][1]:
        target = tree / path
        text = target.read_text()
        n = text.count(old)
        if n != 1:
            print(f"NOT APPLIED {name}: old text occurs {n} times in {path}", file=sys.stderr)
            return 3
        target.write_text(text.replace(old, new))
        line = text[: text.index(old)].count("\n") + 1
        print(f"APPLIED {name} {path}:{line}")
        print(f"  - {old}")
        print(f"  + {new}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
