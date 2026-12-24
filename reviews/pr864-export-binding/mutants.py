#!/usr/bin/env python3
"""Production-code mutants for the PR #864 review (postfiatl1v2 crates/pftl_uniswap_proofs/src/lib.rs,
the three refusals of the receipt proof that bind the finalized receipt, the route's export record and
the mint packet). Line numbers refer to lib.rs at the PR head 6526b8be (the PR does not change lib.rs).

K01-K29 are the card's knock-outs: each replaces one clause condition with `false`, so only that clause
stops refusing. KIND "kill" expects the PR test named in TEST to fail (and only the PR's bindings tests
may fail). X01-X04 are extra mutants of my own; EXPECT "survive" marks a mutant predicted to survive
the PR's tests (a disclosed gap; the reason is in its description).

Usage:
  mutants.py list                  print "ID<TAB>EXPECT<TAB>TEST<TAB>description" per mutant
  mutants.py apply ID FILE         apply mutant ID to FILE in place (old text must occur exactly once)
  mutants.py show ID FILE          print the changed line(s) of mutant ID (FILE is not modified)
  mutants.py check FILE            every mutant's old text occurs exactly once in FILE (exit 1 if not)
Exit 0 on success; 1 on a missing/ambiguous match; 2 on usage errors.
"""

import sys

# (id, line(s) at head, PR test expected to kill it ("-" = none / many), old text, new text)
# A clause that opens an `if` becomes `if false`; a continuation clause `|| X` becomes `|| false`.
I8, I12 = " " * 8, " " * 12


def cont(expr: str) -> tuple[str, str]:
    return f"{I8}|| {expr}\n", f"{I8}|| false\n"


KNOCKOUTS = [
    (
        "K01",
        "L305",
        "receipt_transition",
        '    if witness.receipt.transition != "export_debit"\n',
        "    if false\n",
    ),
    (
        "K02",
        "L306",
        "receipt_height_above_block",
        *cont("witness.receipt.block_height > header.height"),
    ),
    (
        "K03",
        "L307-308",
        "receipt_packet_hash",
        f"{I8}|| witness.receipt.packet_hash.as_deref()\n{I12}!= Some(witness.mint_packet.source_packet_hash.as_str())\n",
        f"{I8}|| false\n",
    ),
    (
        "K04",
        "L309",
        "receipt_amount",
        *cont(
            "witness.receipt.amount_atoms != Some(witness.mint_packet.mint_amount_atoms)"
        ),
    ),
    (
        "K05",
        "L316",
        "receipt_route_id",
        "    if witness.receipt.route_id != route.route_id\n",
        "    if false\n",
    ),
    (
        "K06",
        "L356",
        "export_status",
        "    if export.status != PFTL_UNISWAP_EXPORT_STATUS_SOURCE_DEBITED\n",
        "    if false\n",
    ),
    (
        "K07",
        "L357",
        "export_packet_schema",
        *cont(
            "export.ethereum_packet_schema_version != Some(PFTL_UNISWAP_EXTERNAL_PACKET_SCHEMA_V2)"
        ),
    ),
    (
        "K08",
        "L358",
        "export_route_epoch",
        *cont("export.route_epoch != Some(v2.route_epoch)"),
    ),
    (
        "K09",
        "L359",
        "export_policy_hash",
        *cont("export.policy_hash.as_ref() != Some(&policy.policy_hash)"),
    ),
    (
        "K10",
        "L360",
        "export_packet_digest",
        *cont(
            "export.ethereum_packet_digest.as_deref() != Some(expected_digest.as_str())"
        ),
    ),
    (
        "K11",
        "L361",
        "export_reservation",
        *cont(
            "export.reservation_id.as_deref() != Some(witness.mint_packet.reservation_id.as_str())"
        ),
    ),
    ("K12", "L362", "export_nonce", *cont("export.nonce != witness.mint_packet.nonce")),
    (
        "K13",
        "L363",
        "export_recipient",
        *cont("export.ethereum_recipient != witness.mint_packet.ethereum_recipient"),
    ),
    (
        "K14",
        "L364",
        "export_amount",
        *cont("export.amount_atoms != witness.mint_packet.mint_amount_atoms"),
    ),
    (
        "K15",
        "L365",
        "export_settlement_value",
        *cont(
            "export.settlement_value_atoms != Some(witness.mint_packet.settlement_value_atoms)"
        ),
    ),
    (
        "K16",
        "L366",
        "export_source_height",
        *cont("export.source_height != witness.mint_packet_source_height()"),
    ),
    (
        "K17",
        "L367",
        "export_deadline",
        *cont(
            "export.destination_deadline_seconds != witness.mint_packet.deadline_seconds"
        ),
    ),
    (
        "K18",
        "L368",
        "mint_route_config_digest",
        *cont("witness.mint_packet.route_config_digest != route.route_config_digest"),
    ),
    (
        "K19",
        "L369",
        "mint_settlement_asset_id",
        *cont("witness.mint_packet.settlement_asset_id != route.settlement_asset_id"),
    ),
    (
        "K20",
        "L370",
        "mint_native_nav_asset_id",
        *cont("witness.mint_packet.native_nav_asset_id != route.native_nav_asset_id"),
    ),
    (
        "K21",
        "L371",
        "mint_pricing_reserve_packet_hash",
        *cont(
            "witness.mint_packet.pricing_reserve_packet_hash != policy.pricing_reserve_packet_hash"
        ),
    ),
    (
        "K22",
        "L372",
        "mint_policy_hash_commitment",
        *cont(
            "witness.mint_packet.policy_hash_commitment != bytes_to_hex(&policy_commitment)"
        ),
    ),
    (
        "K23",
        "L373",
        "mint_route_epoch",
        *cont("witness.mint_packet.route_epoch != v2.route_epoch"),
    ),
    (
        "K24",
        "L374",
        "mint_pricing_nav_epoch",
        *cont("witness.mint_packet.pricing_nav_epoch != policy.pricing_nav_epoch"),
    ),
    (
        "K25",
        "L375",
        "mint_destination_chain_id",
        *cont("witness.mint_packet.destination_chain_id != route.ethereum_chain_id"),
    ),
    (
        "K26",
        "L376",
        "mint_destination_controller",
        *cont("witness.mint_packet.destination_controller != route.handoff_controller"),
    ),
    (
        "K27",
        "L377",
        "mint_wrapped_token",
        *cont("witness.mint_packet.wrapped_token != route.wrapped_navcoin_token"),
    ),
    (
        "K28",
        "L378",
        "mint_source_receipt_hash",
        *cont(
            "witness.mint_packet.source_receipt_hash != witness.receipt.receipt_hash"
        ),
    ),
    (
        "K29",
        "L379",
        "mint_source_receipt_root",
        *cont("witness.mint_packet.source_receipt_root != *receipt_root"),
    ),
]

EXTRA = [
    (
        "X01",
        "L306",
        "-",
        (
            "receipt height check off by one (`>` -> `>=`): the fixture's receipt sits in the finalized block itself "
            "(height 52 = 52), so the unchanged export must still verify"
        ),
        *cont("witness.receipt.block_height > header.height"),
        f"{I8}|| witness.receipt.block_height >= header.height\n",
    ),
    (
        "X02",
        "L381",
        "-",
        "mint-binding refusal returns the debit message instead of its own (tests must assert the exact reason)",
        '        return Err("mint packet does not exactly match the finalized route export".to_string());\n',
        None,
        '        return Err("receipt is not the exact finalized export debit".to_string());\n',
    ),
    (
        "X03",
        "L364",
        "export_amount",
        (
            "export amount compared one way only (`!=` -> `<`, an export amount ABOVE the mint amount is accepted). "
            "Predicted SURVIVOR: export_amount only lowers the export amount, so no test exports more than is minted"
        ),
        *cont("export.amount_atoms != witness.mint_packet.mint_amount_atoms"),
        f"{I8}|| export.amount_atoms < witness.mint_packet.mint_amount_atoms\n",
    ),
    (
        "X04",
        "L316",
        "receipt_route_id",
        (
            "route id compared by length only. Predicted SURVIVOR: receipt_route_id appends a character, so a "
            "same-length different route id is never tried"
        ),
        "    if witness.receipt.route_id != route.route_id\n",
        None,
        "    if witness.receipt.route_id.len() != route.route_id.len()\n",
    ),
]

SURVIVE: set[str] = {
    "X03",
    "X04",
}  # fixed before the recorded run; never changed after it starts


def table():
    rows = []
    for mid, line, test, old, new in KNOCKOUTS:
        rows.append(
            (
                mid,
                "kill",
                test,
                f"{line}: clause knocked out (condition -> false)",
                old,
                new,
            )
        )
    for mid, line, test, desc, old, _unused, new in EXTRA:
        rows.append(
            (
                mid,
                "survive" if mid in SURVIVE else "kill",
                test,
                f"{line}: {desc}",
                old,
                new,
            )
        )
    return rows


def find(mid):
    for row in table():
        if row[0] == mid:
            return row
    print(f"unknown mutant {mid}", file=sys.stderr)
    sys.exit(2)


def count(text, old):
    return text.count(old)


def main(argv):
    if len(argv) == 2 and argv[1] == "list":
        for mid, expect, test, desc, _o, _n in table():
            print(f"{mid}\t{expect}\t{test}\t{desc}")
        return 0
    if len(argv) == 3 and argv[1] == "check":
        with open(argv[2]) as fh:
            text = fh.read()
        bad = 0
        for mid, _e, _t, _d, old, _n in table():
            n = count(text, old)
            if n != 1:
                print(f"{mid}: old text occurs {n} times", file=sys.stderr)
                bad += 1
        print(f"checked {len(table())} mutants, {bad} bad")
        return 1 if bad else 0
    if len(argv) == 4 and argv[1] in ("apply", "show"):
        mid, path = argv[2], argv[3]
        _m, _e, _t, _d, old, new = find(mid)
        with open(path) as fh:
            text = fh.read()
        n = count(text, old)
        if n != 1:
            print(f"{mid}: old text occurs {n} times in {path}", file=sys.stderr)
            return 1
        if argv[1] == "show":
            line = text[: text.index(old)].count("\n") + 1
            for i, s in enumerate(old.splitlines()):
                print(f"- L{line + i}: {s}")
            for s in new.splitlines():
                print(f"+ {s}")
            return 0
        with open(path, "w") as fh:
            fh.write(text.replace(old, new, 1))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
