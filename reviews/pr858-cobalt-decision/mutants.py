#!/usr/bin/env python3
"""Single-site mutants of crates/node/src/cobalt_authority.rs for the PR #858 review (head 0f5db284).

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
    ("M01-release-zero-allowed",
     "release.is_some_and(|h| h != 0 && height >= h)", "release.is_some_and(|h| height >= h)",
     "selected(): a release pin of 0 selects every height"),
    ("M03-quorum-one-short",
     "if signatures.len() < q\n", "if signatures.len() < q - 1\n",
     "verify(): accepts one signature fewer than max(bft_quorum_threshold(n), minimum)"),
    ("M05-duplicate-positions",
     ".any(|p| p[0].position >= p[1].position)", ".any(|p| p[0].position > p[1].position)",
     "verify(): a repeated position counts twice"),
    ("M06-minimum-ignored",
     ".map_err(invalid_data)?.max(minimum);", ".map_err(invalid_data)?;",
     "verify(): the caller's stricter minimum is ignored"),
    ("M09-parent-unbound",
     "            parent,\n            nonce,", "            nonce,",
     "Statement::new(): the finalized parent is not in the signed tuple"),
    ("M12-epoch-number-unbound",
     "            epoch.number,\n", "",
     "Statement::new(): the epoch number is not in the signed tuple"),
    ("M13-roster-digest-unbound",
     "            bytes_to_hex(&epoch.digest(hash).map_err(invalid_data)?),\n", "",
     "Statement::new(): the roster digest is not in the signed tuple"),
    ("M15-position-not-in-message",
     "        msg.extend(position.to_be_bytes());\n", "",
     "message(): the signer position is not signed"),
    ("M16-validator-id-not-in-message",
     "        msg.extend(member.validator_id.as_bytes());\n", "",
     "message(): the validator id is not signed"),
    ("M17-noncanonical-hex-accepted",
     "            if bytes_to_hex(&signature) != proof.signature {",
     "            if false && bytes_to_hex(&signature) != proof.signature {",
     "verify(): uppercase (non-canonical) signature hex is accepted"),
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
