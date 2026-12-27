#!/usr/bin/env python3
"""Single-site mutants of crates/node/src/cobalt_authority.rs for the PR #859 review (head 2292aef3).

Each mutant is (name, old, new, what). `old` must occur exactly once in the file; anything else is an error,
never a skip.

Usage:
  mutants.py list                 one line per mutant: name <TAB> what it breaks
  mutants.py apply TREE NAME      edit TREE in place, print the line number and both versions of the line(s)
"""
import sys
from pathlib import Path

F = "crates/node/src/cobalt_authority.rs"

MUTANTS = [
    ("M01-scope-authority-mode-allowed",
     "a.kind == GOVERNANCE_KIND_AUTHORITY_MODE || a.kind == GOVERNANCE_KIND_VALIDATOR_SET",
     "a.kind == GOVERNANCE_KIND_VALIDATOR_SET",
     "verify_at(): policy scope no longer refuses an authority-mode amendment"),
    ("M02-declared-support-ignored",
     ".is_none_or(|id| !action.support.contains(id))", ".is_none_or(|id| !action.support.contains(id) && false)",
     "verify_at(): a signer outside the action's declared support is accepted (out-of-roster positions still refused)"),
    ("M03-approval-minimum-ignored",
     "minimum = minimum.max(action.quorum);", "minimum = minimum.max(0);",
     "verify_at(): a stronger amendment quorum is dropped, only the BFT floor applies"),
    ("M04-roster-check-off",
     "if ids != active_validator_ids(state)? {", "if false && ids != active_validator_ids(state)? {",
     "verify_at(): the governance active set is not compared with the effective epoch roster"),
    ("M05-permit-nonce-unmatched",
     "&& self.nonce == state.profile_governance_nonce", "&& true",
     "Verified::matches(): a permit minted at an older nonce still matches"),
    ("M06-permit-pointer-unmatched",
     "&& std::ptr::eq(self.batch, batch)", "&& true",
     "Verified::matches(): a permit for one batch matches any other batch"),
    ("M07-permit-height-unmatched",
     "self.height == height\n", "true\n",
     "Verified::matches(): a permit minted for one height matches any height"),
    ("M08-release-off-by-one",
     "if !active(g, height) {", "if !active(g, height + 1) {",
     "verify_at(): the decision path already starts at release - 1"),
    ("M09-policy-checks-skipped",
     "    consensus_artifacts::verify_policy(g, state, &registry, batch, height, true)?;\n", "",
     "verify_at(): verify_policy (fees, bridge, pq quota and per-action checks) is not run on the decision path"),
]


def main() -> int:
    if sys.argv[1:] == ["list"]:
        for name, _, _, what in MUTANTS:
            print(f"{name}\t{what}")
        return 0
    if len(sys.argv) != 4 or sys.argv[1] != "apply":
        print(__doc__, file=sys.stderr)
        return 2
    found = [m for m in MUTANTS if m[0] == sys.argv[3]]
    if len(found) != 1:
        print(f"unknown mutant {sys.argv[3]}", file=sys.stderr)
        return 2
    name, old, new, _ = found[0]
    path = Path(sys.argv[2]) / F
    text = path.read_text()
    n = text.count(old)
    if n != 1:
        print(f"NOT APPLIED {name}: old text occurs {n} times in {F}", file=sys.stderr)
        return 3
    path.write_text(text.replace(old, new, 1))
    line = text[: text.index(old)].count("\n") + 1
    print(f"APPLIED {name} {F}:{line}")
    for part in old.rstrip("\n").split("\n"):
        print(f"  - {part}")
    for part in new.rstrip("\n").split("\n") if new else []:
        print(f"  + {part}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
