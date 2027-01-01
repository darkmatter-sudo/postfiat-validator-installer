#!/usr/bin/env python3
"""Per-file proposers-minus-quorum margin and count of rounds with converge_s > 4, over distinct validated ledgers.

Reads sampler.py JSONL (first ok sample per validated ledger, as `sampler.py summarize` does). Used for the
README threshold derivations of PFTConsensusProposersLow (margin) and PFTConsensusConvergeSlow (4 s).
  python3 -I consensus/baseline_margin.py FILE [FILE ...]
"""

import json
import sys


def margin(path):
    led = {}
    with open(path) as f:
        for line in f:
            r = json.loads(line)
            if r.get("ok") and r.get("seq") is not None:
                led.setdefault(r["seq"], r)
    m = sorted(
        r["proposers"] - r["quorum"]
        for r in led.values()
        if r.get("proposers") is not None and r.get("quorum") is not None
    )
    slow = sum(1 for r in led.values() if r.get("converge_s") is not None and r["converge_s"] > 4)
    return m, slow


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    for p in argv:
        m, slow = margin(p)
        if not m:
            print(f"{p}: margin n=0 converge_gt_4s={slow}")
            continue
        print(f"{p}: margin n={len(m)} min={m[0]} max={m[-1]} converge_gt_4s={slow}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
