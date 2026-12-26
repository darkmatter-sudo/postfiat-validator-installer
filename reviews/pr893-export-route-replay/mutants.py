#!/usr/bin/env python3
"""Single-site mutants of the PR #893 replay code (head b3a75913) for the review.

Each mutant is (name, file, old, new, what). `old` must occur exactly once in the file; anything else is an
error, never a skip.

Usage:
  mutants.py list                 one line per mutant: name <TAB> file <TAB> what it breaks
  mutants.py apply TREE NAME      edit TREE in place, print the line number and both versions of the line(s)
"""
import sys
from pathlib import Path

T4 = "crates/node/src/pfusdc_tier4.rs"
EA = "crates/node/src/execution_actions.rs"

MUTANTS = [
    ("M01-stored-fast-path-inverted", T4,
     "if pftl_uniswap_route_state_hash(&stored) == receipt.state_after_hash {",
     "if pftl_uniswap_route_state_hash(&stored) != receipt.state_after_hash {",
     "route_at_export: returns the stored route only when it does NOT hash to the receipt"),
    ("M02-height-filter-lt", T4,
     "if block.header.height != receipt.block_height {",
     "if block.header.height < receipt.block_height {",
     "route_at_export: the replay callback also acts on blocks after the export's height"),
    ("M03-route-id-clause-dropped", T4,
     "if operation.route_id == receipt.route_id",
     "if true",
     "route_at_export: an attempt on another route with the same packet counts as a candidate"),
    ("M04-packet-clause-dropped", T4,
     "&& Some(&operation.packet_hash) == receipt.packet_hash.as_ref()",
     "&& true",
     "route_at_export: any export debit on the route counts as a candidate"),
    ("M05-hash-compare-dropped", T4,
     "pftl_uniswap_route_state_hash(route) == receipt.state_after_hash",
     "true",
     "route_at_export: the first candidate's route is taken without comparing it to the receipt"),
    ("M06-stop-on-non-match", T4,
     "if matching.is_some() {",
     "if matching.is_none() {",
     "route_at_export: stops at the first candidate that does NOT match"),
    ("M07-minted-not-refused", T4,
     "if status != PFTL_UNISWAP_EXPORT_STATUS_SOURCE_DEBITED {",
     "if status == PFTL_UNISWAP_EXPORT_STATUS_SOURCE_REFUNDED {",
     "receipt witness: only refunded exports are refused as settled (minted passes)"),
    ("M08-receipt-route-unchecked", T4,
     "&& receipt.route_id == stored_route.route_id",
     "&& true",
     "receipt witness: the export receipt is looked up by packet only, not by the stored route's id"),
    ("M09-missing-archive-tolerated", T4,
     "step.governance_payload_json = archived(&step.block)?;",
     "step.governance_payload_json = archived(&step.block).unwrap_or_default();",
     "fill_archived_payloads: a missing interior payload becomes an empty string"),
    ("M10-through-one-past", EA,
     "if index == last {",
     "if index > last {",
     "transparent_batch_through: keeps one input past the named transaction"),
    ("M11-through-no-phase-sort", EA,
     "inputs.sort_by_key(|(_, input)| input.phase(ledger));",
     "let _ = ledger;",
     "transparent_batch_through: list order instead of phase order on a root-account chain"),
]


def main() -> int:
    if sys.argv[1:] == ["list"]:
        for name, path, _, _, what in MUTANTS:
            print(f"{name}\t{path}\t{what}")
        return 0
    if len(sys.argv) != 4 or sys.argv[1] != "apply":
        print(__doc__, file=sys.stderr)
        return 2
    found = [m for m in MUTANTS if m[0] == sys.argv[3]]
    if len(found) != 1:
        print(f"unknown mutant {sys.argv[3]}", file=sys.stderr)
        return 2
    name, rel, old, new, _ = found[0]
    path = Path(sys.argv[2]) / rel
    text = path.read_text()
    n = text.count(old)
    if n != 1:
        print(f"NOT APPLIED {name}: old text occurs {n} times in {rel}", file=sys.stderr)
        return 3
    path.write_text(text.replace(old, new, 1))
    line = text[: text.index(old)].count("\n") + 1
    print(f"APPLIED {name} {rel}:{line}")
    for part in old.rstrip("\n").split("\n"):
        print(f"  - {part}")
    for part in new.rstrip("\n").split("\n") if new else []:
        print(f"  + {part}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
