#!/usr/bin/env python3
"""Points per series of a fetch-baseline.sh folder: exit 0 only if every series of the 4 data files has EXPECT points.

python3 -I evalwatch/drill/points.py DIR [EXPECT]      (EXPECT default 1441 = 24 h at 60 s, both ends included)
"""

import json
import os
import sys


def main(argv):
    if len(argv) not in (1, 2):
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    want = int(argv[1]) if len(argv) == 2 else 1441
    ok = True
    for n in ("rule_duration", "rule_age", "scrape_duration", "scrape_samples"):
        with open(os.path.join(argv[0], n + ".json")) as f:
            r = json.load(f)["data"]["result"]
        counts = sorted({len(s["values"]) for s in r})
        print(f"{n}: {len(r)} series, points per series {counts}")
        ok = ok and bool(r) and counts == [want]
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
