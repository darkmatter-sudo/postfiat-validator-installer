#!/usr/bin/env python3
"""Compare the 'uninterrupted baseline' lines of two replay runs with the PR #496 table.
Usage: compare.py REPLAY1_OUTPUT REPLAY2_OUTPUT PR_TABLE"""
import json
import sys


def baseline(path):
    with open(path) as f:
        line = [ln for ln in f if ln.startswith("uninterrupted baseline")][-1]
    return json.loads(line.split(":", 1)[1])


def same(a, b, i):
    return sum(x[i] == y[i] for x, y in zip(a, b))


r1, r2 = baseline(sys.argv[1]), baseline(sys.argv[2])
with open(sys.argv[3]) as f:
    pr = [[int(p[0]), p[1], p[2]] for p in (ln.split() for ln in f if ln.strip() and not ln.startswith("#"))]
for (h, bh, sr), (_, bh2, sr2), (_, pbh, psr) in zip(r1, r2, pr):
    print(f"height {h}: run1 vs PR table hash {'SAME' if bh == pbh else 'DIFF'} root {'SAME' if sr == psr else 'DIFF'};"
          f" run1 vs run2 hash {'SAME' if bh == bh2 else 'DIFF'} root {'SAME' if sr == sr2 else 'DIFF'}")
    print(f"  run1 {bh} {sr}\n  run2 {bh2} {sr2}\n  PR   {pbh} {psr}")
print(f"COMPARE heights={len(r1)} run1_vs_pr same_hash={same(r1, pr, 1)} same_root={same(r1, pr, 2)}"
      f" run1_vs_run2 same_hash={same(r1, r2, 1)} same_root={same(r1, r2, 2)}")
