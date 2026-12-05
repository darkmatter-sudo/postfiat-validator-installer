#!/usr/bin/env python3
"""Compare the harness's VECTOR lines with the Part S section 6 table.

The table values are extracted with the same regex as the spec's own
scripts/test-ledger-state-spec (hex-only second column; 11 rows).
Usage: vectors-compare.py SPEC_MD HARNESS_OUTPUT
"""
import re
import sys

spec = open(sys.argv[1]).read()
want = re.findall(r"^\| ([^|]+) \| ([0-9a-f]+) \|$", spec, re.MULTILINE)
got = re.findall(r"^VECTOR (\d+) (.+?) = ([0-9a-f]+)$", open(sys.argv[2]).read(), re.MULTILINE)
ok = 0
for i, ((label, w), (n, name, g)) in enumerate(zip(want, got), 1):
    same = w == g and int(n) == i
    ok += same
    print(f"VECTOR-CMP {i:2} {'match' if same else 'DIFFERENT'} spec_row=\"{label.strip()}\" harness=\"{name}\" len={len(g) // 2}B sha-prefix={g[:16]}")
print(f"VECTOR-CMP spec rows={len(want)} harness values={len(got)} matched={ok}")
sys.exit(0 if ok == len(want) == len(got) == 11 else 1)
