#!/usr/bin/env python3
"""Production-code mutants for the PR #863 review (postfiatl1v2 crates/pftl_uniswap_proofs/src/lib.rs, the
refusal clauses of the receipt/checkpoint witness bounds, the receipt hash check and the route checks).
Line numbers refer to lib.rs at the PR head 5d4ec17b (the PR does not change lib.rs).

Each spec is a separate (ID, FILE, LINES, EXPECT, TEST, OLD, NEW[, DESC]) tuple. OLD is a literal block of
whole lines (with as many neighbour lines as needed to be unique) and must occur exactly once in FILE.
  K01-K25  EXPECT kill:    the PR's 25 covered clauses, each knocked out (`if X` -> `if false`,
                           `|| X` -> `|| false`); TEST is the PR test (mod refusals) expected to fail,
                           and it must be the ONLY PR test that fails.
  E01-E09  EXPECT earlier: the PR's nine "always refused by an earlier check" clauses, knocked out the
                           same way; predicted to fail NO test. TEST is the review-only witness test
                           (review_tests.rs) that shows the earlier check refusing the same witness.
  X01-X05  EXPECT review:  my own mutants that no PR test kills (one direction of L519, and >= for >
                           at four size bounds); TEST is the review-only test expected to kill it.

Usage:
  mutants.py list           print "ID<TAB>EXPECT<TAB>TEST<TAB>LINES<TAB>FILE" per mutant
  mutants.py check FILE     every OLD occurs exactly once in FILE (exit 1 if not)
  mutants.py show ID FILE   print the removed/added lines of mutant ID (FILE is not modified)
  mutants.py dry FILE       `show` for every mutant, after `check` (nothing is modified)
  mutants.py apply ID FILE  apply mutant ID to FILE in place
Exit 0 on success; 1 on a missing/ambiguous match; 2 on usage errors.
"""

import difflib
import sys

LIB = "crates/pftl_uniswap_proofs/src/lib.rs"

# (id, lines at head, expect, test, old, new[, description])
SPECS = [
    (
        "K01",
        "L469",
        "kill",
        "receipt_wrong_schema",
        "    if witness.schema != PFTL_UNISWAP_RECEIPT_PROOF_WITNESS_SCHEMA_V1 {\n",
        "    if false {\n",
    ),
    (
        "K02",
        "L472",
        "kill",
        "receipt_empty_chain_id",
        "    }\n    if witness.chain_id.is_empty()\n",
        "    }\n    if false\n",
    ),
    (
        "K03",
        "L473",
        "kill",
        "receipt_empty_genesis_hash",
        "        || witness.genesis_hash.is_empty()\n",
        "        || false\n",
    ),
    (
        "K04",
        "L474",
        "kill",
        "receipt_zero_protocol_version",
        "        || witness.genesis_hash.is_empty()\n        || witness.protocol_version == 0\n",
        "        || witness.genesis_hash.is_empty()\n        || false\n",
    ),
    (
        "K05",
        "L475",
        "kill",
        "receipt_empty_prior_checkpoint",
        "        || witness.prior_checkpoint_block_id.is_empty()\n",
        "        || false\n",
    ),
    (
        "K06",
        "L476",
        "kill",
        "receipt_zero_committee_epoch",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || false\n",
    ),
    (
        "K07",
        "L477",
        "kill",
        "receipt_empty_committee",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || false\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n",
    ),
    (
        "K08",
        "L478",
        "kill",
        "receipt_oversized_committee",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || false\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
    ),
    (
        "K09",
        "L479",
        "kill",
        "receipt_too_many_ancestry_steps",
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n        return Err("PFTL-Uniswap receipt witness bounds are invalid".to_string());\n',
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || false\n    {\n        return Err("PFTL-Uniswap receipt witness bounds are invalid".to_string());\n',
    ),
    (
        "K10",
        "L490",
        "kill",
        "checkpoint_wrong_schema",
        "    if witness.schema != PFTL_UNISWAP_CHECKPOINT_PROOF_WITNESS_SCHEMA_V1 {\n",
        "    if false {\n",
    ),
    (
        "K11",
        "L498",
        "kill",
        "checkpoint_empty_chain_id",
        "    )?;\n    if witness.chain_id.is_empty()\n",
        "    )?;\n    if false\n",
    ),
    (
        "K12",
        "L499",
        "kill",
        "checkpoint_zero_protocol_version",
        "    if witness.chain_id.is_empty()\n        || witness.protocol_version == 0\n",
        "    if witness.chain_id.is_empty()\n        || false\n",
    ),
    (
        "K13",
        "L500",
        "kill",
        "checkpoint_zero_committee_epoch",
        "        || witness.protocol_version == 0\n        || witness.committee_epoch == 0\n",
        "        || witness.protocol_version == 0\n        || false\n",
    ),
    (
        "K14",
        "L501",
        "kill",
        "checkpoint_empty_committee",
        "        || witness.protocol_version == 0\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n",
        "        || witness.protocol_version == 0\n        || witness.committee_epoch == 0\n        || false\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n",
    ),
    (
        "K15",
        "L502",
        "kill",
        "checkpoint_oversized_committee",
        "        || witness.protocol_version == 0\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
        "        || witness.protocol_version == 0\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || false\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
    ),
    (
        "K16",
        "L503",
        "kill",
        "checkpoint_too_many_ancestry_steps",
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n        return Err("PFTL-Uniswap checkpoint witness bounds are invalid".to_string());\n',
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || false\n    {\n        return Err("PFTL-Uniswap checkpoint witness bounds are invalid".to_string());\n',
    ),
    (
        "K17",
        "L514",
        "kill",
        "ancestry_zero_committee_epoch",
        "        if step.committee_epoch == 0\n",
        "        if false\n",
    ),
    (
        "K18",
        "L515",
        "kill",
        "ancestry_empty_committee",
        "            || step.committee.is_empty()\n",
        "            || false\n",
    ),
    (
        "K19",
        "L516",
        "kill",
        "ancestry_oversized_committee",
        "            || step.committee.len() > MAX_COMMITTEE_MEMBERS\n",
        "            || false\n",
    ),
    (
        "K20",
        "L517",
        "kill",
        "ancestry_oversized_next_committee",
        "            || step.next_committee.len() > MAX_COMMITTEE_MEMBERS\n",
        "            || false\n",
    ),
    (
        "K21",
        "L518",
        "kill",
        "ancestry_oversized_governance_payload",
        "            || step.governance_payload_json.len() > 1_048_576\n",
        "            || false\n",
    ),
    (
        "K22",
        "L519",
        "kill",
        "ancestry_next_epoch_without_next_committee",
        "            || (step.next_committee.is_empty() != (step.next_committee_epoch == 0))\n",
        "            || false\n",
    ),
    (
        "K23",
        "L520",
        "kill",
        "ancestry_next_committee_without_payload",
        "            || (step.governance_payload_json.is_empty() && !step.next_committee.is_empty())\n",
        "            || false\n",
    ),
    (
        "K24",
        "L295-296",
        "kill",
        "receipt_hash_not_recomputed",
        "    if witness.receipt.receipt_hash\n        != pftl_uniswap_consensus_receipt_computed_hash(&witness.receipt)\n    {\n",
        "    if false\n    {\n",
    ),
    (
        "K25",
        "L317",
        "kill",
        "route_state_changed_after_receipt",
        "        || witness.receipt.state_after_hash != pftl_uniswap_route_state_hash(route)\n",
        "        || false\n",
    ),
    (
        "E01",
        "L290",
        "earlier",
        "e290_receipt_root_differs_from_committed_block",
        "    if finalized.committed_block.pftl_uniswap_receipt_root.as_ref() != Some(receipt_root) {\n",
        "    if false {\n",
    ),
    (
        "E02",
        "L326",
        "earlier",
        "e326_route_schema_version",
        "    if v2.route_schema_version != PFTL_UNISWAP_ROUTE_SCHEMA_V2\n",
        "    if false\n",
    ),
    (
        "E03",
        "L327",
        "earlier",
        "e327_outbound_class",
        "        || v2.outbound_verification_class != PFTL_UNISWAP_TRUST_CLASS_TRUSTLESS_FINALITY\n",
        "        || false\n",
    ),
    (
        "E04",
        "L328",
        "earlier",
        "e328_return_class",
        "        || v2.return_verification_class != PFTL_UNISWAP_TRUST_CLASS_BFT_CHECKPOINT\n",
        "        || false\n",
    ),
    (
        "E05",
        "L340",
        "earlier",
        "e340_issue_below_nav",
        "    if policy.issue_multiplier_bps < PFTL_UNISWAP_BPS_DENOMINATOR\n",
        "    if false\n",
    ),
    (
        "E06",
        "L341",
        "earlier",
        "e341_redeem_above_nav",
        "        || policy.redeem_multiplier_bps > PFTL_UNISWAP_BPS_DENOMINATOR\n",
        "        || false\n",
    ),
    (
        "E07",
        "L342",
        "earlier",
        "e342_redeem_zero",
        "        || policy.redeem_multiplier_bps == 0\n",
        "        || false\n",
    ),
    (
        "E08",
        "L343-344",
        "earlier",
        "e343_issue_spread_too_wide",
        "        || policy.issue_multiplier_bps\n            > PFTL_UNISWAP_BPS_DENOMINATOR + PFTL_UNISWAP_MAX_PRIMARY_SPREAD_BPS\n",
        "        || false\n",
    ),
    (
        "E09",
        "L345-346",
        "earlier",
        "e345_redeem_spread_too_wide",
        "        || policy.redeem_multiplier_bps\n            < PFTL_UNISWAP_BPS_DENOMINATOR - PFTL_UNISWAP_MAX_PRIMARY_SPREAD_BPS\n",
        "        || false\n",
    ),
    (
        "X01",
        "L519",
        "review",
        "b5_next_committee_needs_its_epoch_both_directions",
        "            || (step.next_committee.is_empty() != (step.next_committee_epoch == 0))\n",
        "            || (step.next_committee.is_empty() && step.next_committee_epoch != 0)\n",
        "L519 one direction only: refuse an epoch without a committee, accept a committee without an epoch",
    ),
    (
        "X02",
        "L478",
        "review",
        "b1_receipt_committee_max_ok_max_plus_one_refused",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
        "        || witness.prior_checkpoint_block_id.is_empty()\n        || witness.committee_epoch == 0\n        || witness.committee.is_empty()\n        || witness.committee.len() >= MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n",
        "L478 off by one: refuse a receipt committee of exactly MAX_COMMITTEE_MEMBERS",
    ),
    (
        "X03",
        "L503",
        "review",
        "b2_checkpoint_ancestry_max_ok_max_plus_one_refused",
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() > MAX_FINALITY_ANCESTRY_STEPS\n    {\n        return Err("PFTL-Uniswap checkpoint witness bounds are invalid".to_string());\n',
        '        || witness.committee.is_empty()\n        || witness.committee.len() > MAX_COMMITTEE_MEMBERS\n        || witness.finality_ancestry.len() >= MAX_FINALITY_ANCESTRY_STEPS\n    {\n        return Err("PFTL-Uniswap checkpoint witness bounds are invalid".to_string());\n',
        "L503 off by one: refuse a checkpoint ancestry of exactly MAX_FINALITY_ANCESTRY_STEPS",
    ),
    (
        "X04",
        "L518",
        "review",
        "b3_governance_payload_1mib_ok_one_byte_more_refused",
        "            || step.governance_payload_json.len() > 1_048_576\n",
        "            || step.governance_payload_json.len() >= 1_048_576\n",
        "L518 off by one: refuse a governance payload of exactly 1 MiB",
    ),
    (
        "X05",
        "L517",
        "review",
        "b4_next_committee_max_ok_max_plus_one_refused",
        "            || step.next_committee.len() > MAX_COMMITTEE_MEMBERS\n",
        "            || step.next_committee.len() >= MAX_COMMITTEE_MEMBERS\n",
        "L517 off by one: refuse a next committee of exactly MAX_COMMITTEE_MEMBERS",
    ),
]
MUTANTS = [(s[0], LIB) + s[1:] for s in SPECS]


def find(mid):
    for m in MUTANTS:
        if m[0] == mid:
            return m
    print(f"unknown mutant {mid}", file=sys.stderr)
    sys.exit(2)


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def changed(m):
    old, new = m[5].splitlines(), m[6].splitlines()
    return [
        ln
        for ln in difflib.unified_diff(old, new, lineterm="", n=0)
        if ln[:1] in "+-" and ln[:3] not in ("+++", "---")
    ]


def check(text):
    bad = 0
    for m in MUTANTS:
        n = text.count(m[5])
        if n != 1:
            print(f"{m[0]} {m[2]}: old text found {n} times (want 1)")
            bad += 1
    print(f"mutants: {len(MUTANTS)}, old text exactly once: {len(MUTANTS) - bad}")
    return 1 if bad else 0


def main(argv):
    if len(argv) == 2 and argv[1] == "list":
        for m in MUTANTS:
            print("\t".join((m[0], m[3], m[4], m[2], m[1])))
        return 0
    if len(argv) == 3 and argv[1] in ("check", "dry"):
        text = read(argv[2])
        rc = check(text)
        if argv[1] == "dry" and rc == 0:
            for m in MUTANTS:
                print(f"{m[0]} {m[2]} {m[3]} {m[4]}")
                for ln in changed(m):
                    print(f"  {ln}")
                if text.replace(m[5], m[6], 1) == text:
                    print(f"  {m[0]} changes nothing")
                    rc = 1
        return rc
    if len(argv) == 4 and argv[1] in ("show", "apply"):
        m, path = find(argv[2]), argv[3]
        text = read(path)
        if text.count(m[5]) != 1:
            print(
                f"{m[0]}: old text found {text.count(m[5])} times in {path} (want 1)",
                file=sys.stderr,
            )
            return 1
        if argv[1] == "show":
            for ln in changed(m):
                print(ln)
            return 0
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text.replace(m[5], m[6], 1))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
