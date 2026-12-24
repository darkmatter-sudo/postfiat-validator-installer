#!/usr/bin/env python3
"""Production-code mutants for the PR #826 review (postfiatl1v2 crates/node/src/lifecycle_queries.rs,
quote_checkpoint and its callers). Line numbers refer to the file at the PR head 976fd841.

Usage:
  mutants.py list                  print "ID<TAB>EXPECT<TAB>description" per mutant; EXPECT is "kill", or
                                   "survive" for a mutant predicted to survive the PR's tests (a disclosed
                                   gap or an equivalent mutant; the reason is in its description)
  mutants.py apply ID FILE         apply mutant ID to FILE in place (old text must occur exactly once)
  mutants.py check FILE            every mutant's old text occurs exactly once in FILE (exit 1 if not)
Exit 0 on success; 1 on a missing/ambiguous match; 2 on usage errors.
"""

import sys

# Filled from the dev pass; a prediction is never changed after the recorded run starts.
SURVIVE: set[str] = {"M4", "M12"}

CODES = '        "bad_sequence" | "bad_key_epoch" | "fee_too_low"\n'

MUTANTS = [
    (
        "M1",
        "L3756: retry trigger bad_sequence removed (committed payment / payment_v2 still listed)",
        CODES,
        '        "bad_key_epoch" | "fee_too_low"\n',
    ),
    (
        "M2",
        "L3756: retry trigger bad_key_epoch removed (committed root control still listed)",
        CODES,
        '        "bad_sequence" | "fee_too_low"\n',
    ),
    (
        "M3",
        "L3756: retry trigger fee_too_low removed (committed prepaid key edit still listed)",
        CODES,
        '        "bad_sequence" | "bad_key_epoch"\n',
    ),
    (
        "M4",
        (
            "L3754-3759: retry on every error code (the trigger filter is skipped). Survives the PR's 13 tests "
            "(no test lists a used entry that fails a check ordered before the sequence check); killed by "
            "review probe T-M4 (probe_m4_test.rs, review-run.sh step 4b)"
        ),
        "    if !matches!(\n        stale.code.as_str(),\n",
        "    if false && !matches!(\n        stale.code.as_str(),\n",
    ),
    (
        "M5",
        "L3775-3778: committed payment_v2 entries no longer removed from the private copy",
        (
            "    pending.pending_payment_v2.retain(|e| {\n        let tx = &e.payment.unsigned;\n"
            "        keep(&tx.from, sequence_used(&tx.from, tx.sequence), true)\n"
        ),
        "    pending.pending_payment_v2.retain(|e| {\n        let _ = &e.payment.unsigned;\n        true\n",
    ),
    (
        "M6",
        (
            "L3800-3801: escrow_fee_quote edits the REAL mempool (prunes the stored list before it reads it) "
            "instead of only a private copy"
        ),
        "    let operation: EscrowTransactionOperation =\n        serde_json::from_str(&options.operation_json).map_err(invalid_data)?;\n",
        (
            "    let operation: EscrowTransactionOperation =\n        serde_json::from_str(&options.operation_json).map_err(invalid_data)?;\n"
            "    crate::mempool_proposals::prune_unexecutable_mempool_entries(&options.data_dir)?;\n"
        ),
    ),
    (
        "M7",
        "L3764: dropped entries of every sender subtracted from the quoted sender's pending count",
        "        if used && counted && from == source {\n",
        "        if used && counted {\n",
    ),
    (
        "M8",
        "L3785: committed key edits also subtracted from the sender's pending count",
        "        keep(&tx.source, used, !tx.operation.is_key_edit())\n",
        "        keep(&tx.source, used, true)\n",
    ),
    (
        "M9",
        "L3761: payment counted as used only below the account sequence (<= -> <)",
        "        |from: &str, sequence: u64| ledger.account(from).is_some_and(|a| sequence <= a.sequence);\n",
        "        |from: &str, sequence: u64| ledger.account(from).is_some_and(|a| sequence < a.sequence);\n",
    ),
    (
        "M10",
        "L3784: root control counted as used only below the root sequence (<= -> <)",
        "                .is_some_and(|auth| tx.sequence <= auth.root_sequence());\n",
        "                .is_some_and(|auth| tx.sequence < auth.root_sequence());\n",
    ),
    (
        "M11",
        "L3784: the next root sequence (root_sequence()+1) is dropped too (<= r -> <= r + 1)",
        "                .is_some_and(|auth| tx.sequence <= auth.root_sequence());\n",
        "                .is_some_and(|auth| tx.sequence <= auth.root_sequence() + 1);\n",
    ),
    (
        "M12",
        (
            "L3787-3789: no early return when nothing was dropped. Equivalent: the retry then re-runs the "
            "identical list via pending_checkpoint and returns the same first error (extra work only)"
        ),
        "    if pending.len() == mempool.len() {\n        return Err(stale);\n    }\n",
        "    if false && pending.len() == mempool.len() {\n        return Err(stale);\n    }\n",
    ),
]


def once(text, old, label):
    n = text.count(old)
    if n != 1:
        print(f"{label}: old text found {n} times (need exactly 1)", file=sys.stderr)
        sys.exit(1)


def rw(path, fn):
    with open(path, encoding="utf-8", newline="") as f:
        text = f.read()
    new = fn(text)
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(new)


def main(argv):
    by_id = {m[0]: m for m in MUTANTS}
    if argv[1:2] == ["list"] and len(argv) == 2:
        for mid, desc, _, _ in MUTANTS:
            print(f"{mid}\t{'survive' if mid in SURVIVE else 'kill'}\t{desc}")
        return 0
    if argv[1:2] == ["check"] and len(argv) == 3:
        with open(argv[2], encoding="utf-8", newline="") as f:
            text = f.read()
        for mid, _, old, _ in MUTANTS:
            once(text, old, mid)
        return 0
    if argv[1:2] == ["apply"] and len(argv) == 4 and argv[2] in by_id:
        mid, _, old, new = by_id[argv[2]]

        def edit(text):
            once(text, old, mid)
            return text.replace(old, new)

        rw(argv[3], edit)
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
