#!/usr/bin/env python3
"""Build the fixed probe set for one devnet: every read_only_public method with empty
params (its error/default contract), plus parameterized probes for the core reads.
Only the faucet ADDRESS is read from the devnet (never its key).
Usage: probes.py INVENTORY FAUCET_ACCOUNT_JSON OUT"""
import json
import sys

inv, faucet_file, out = sys.argv[1:4]
allowed = sorted(r["method"] for r in json.load(open(inv, encoding="utf-8"))["methods"]
                 if r["posture"] == "read_only_public")
addr = json.load(open(faucet_file, encoding="utf-8"))["address"]
unknown_tx = "00" * 32
p = {m: {m + "-empty": {}} for m in allowed}
extra = {
    "account": {"account-faucet": {"address": addr}},
    "account_tx": {"account_tx-faucet": {"address": addr, "limit": 5}},
    "account_lines": {"account_lines-faucet": {"account": addr}},
    "account_assets": {"account_assets-faucet": {"account": addr}},
    "account_escrows": {"account_escrows-faucet": {"account": addr}},
    "account_nfts": {"account_nfts-faucet": {"account": addr}},
    "account_offers": {"account_offers-faucet": {"account": addr}},
    "account_bridge_holds": {"account_bridge_holds-faucet": {"recipient": addr}},
    "issuer_assets": {"issuer_assets-faucet": {"issuer": addr}},
    "issuer_nfts": {"issuer_nfts-faucet": {"issuer": addr}},
    "shield_scan": {"shield_scan-faucet": {"owner": addr}},
    "blocks": {"blocks-1-3": {"from_height": 1, "limit": 3}},
    "archive_window": {"archive_window-1-2": {"from_height": 1, "to_height": 2}},
    "block_attendance": {"block_attendance-1-3": {"from_height": 1, "to_height": 3}},
    "block_vote_records": {"block_vote_records-1-3": {"from_height": 1, "limit": 3}},
    "receipts": {"receipts-limit-2": {"limit": 2}},
    "ledger": {"ledger-latest": {"limit": 1}},
    "tx": {"tx-unknown": {"tx_id": unknown_tx}},
    "transfer_fee_quote": {"transfer_fee_quote-faucet": {"from": addr, "to": addr, "amount": 1}},
}
for m, probes in extra.items():
    assert m in p, m
    p[m].update(probes)
with open(out, "w", encoding="utf-8") as f:
    json.dump(p, f, indent=1, sort_keys=True)
    f.write("\n")
print(f"probes: {len(p)} methods, {sum(len(v) for v in p.values())} probes -> {out}")
