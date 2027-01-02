#!/usr/bin/env python3
"""Check that the committed baseline holds every spike a finer sampling sees (offline, stdlib only).

  python3 -I evalwatch/phase_check.py BASELINE FINE [INSTANT]

BASELINE  the committed fetch-baseline.sh folder (per-step max_over_time, eval age at 1 s)
FINE      a fetch-baseline.sh folder at a 5 s step over an hour INSIDE the baseline window
INSTANT   optional: the same hour fetched with FETCH_MODE=instant at the baseline's step (the old method)

Graded (CHECK): the window of FINE lies inside BASELINE's, the same groups and jobs appear in both, and for every rule
group (duration, eval age) and scrape job (duration, samples) the BASELINE max >= the FINE max. That is what makes
the thresholds safe: they are derived from maxima that no sampling phase exceeds.
Observed only (not graded): how far INSTANT maxima fall short of FINE, i.e. what plain step sampling misses.
Exit 0 = every CHECK ok, 1 = a CHECK failed, 2 = usage or unreadable input.
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from baseline_summary import BaselineError, summarize


def maxima(s):
    m = {}
    for g in s["groups"]:
        m[("group", g["group"], "duration")] = g["dur"]["max"]
        if g["age"]:
            m[("group", g["group"], "eval age")] = g["age"]["max"]
    for j in s["jobs"]:
        m[("job", j["job"], "duration")] = j["dur"]["max"]
        if j["samples"]:
            m[("job", j["job"], "samples")] = j["samples"]["max"]
    return m


def compare(base, fine, instant=None):
    """Lines and failure count; base/fine/instant are summarize() results."""
    out, fails = [], 0

    def check(ok, text):
        nonlocal fails
        out.append(("CHECK ok   " if ok else "CHECK FAIL ") + text)
        fails += 0 if ok else 1

    check(
        base["start"] <= fine["start"] and fine["end"] <= base["end"],
        f"fine window {fine['start']:.0f}..{fine['end']:.0f} inside baseline {base['start']:.0f}..{base['end']:.0f}",
    )
    mb, mf = maxima(base), maxima(fine)
    check(set(mb) == set(mf), f"same series in both: {len(mb)} baseline, {len(mf)} fine")
    common = [k for k in sorted(mf) if k in mb]
    below = [k for k in common if mb[k] < mf[k]]
    # every job series, the group series with the largest fine duration and eval age, and every group below
    top = {
        max((k for k in common if k[0] == "group" and k[2] == m), key=lambda k: mf[k], default=None)
        for m in ("duration", "eval age")
    }
    for k in common:
        if k[0] == "job" or k in top or k in below:
            check(mb[k] >= mf[k], f"{k[0]} {k[1]} {k[2]}: baseline max {mb[k]:g} >= fine max {mf[k]:g}")
    check(not below, f"baseline max >= fine max for all {len(common)} series ({len(below)} below)")
    if instant is not None:
        mi = maxima(instant)
        short = [k for k in sorted(mf) if k in mi and mi[k] < mf[k]]
        out.append(
            f"OBSERVED instant sampling at the baseline step: {len(short)} of {len(mf)} series below the fine max"
        )
        for k in short:
            if k[0] == "job" or k in top:
                out.append(f"OBSERVED   {k[0]} {k[1]} {k[2]}: instant max {mi[k]:g} < fine max {mf[k]:g}")
    return out, fails


def main(argv):
    if len(argv) not in (2, 3):
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    try:
        s = [summarize(d) for d in argv]
    except BaselineError as e:
        print(f"phase_check: {e}", file=sys.stderr)
        return 2
    lines, fails = compare(s[0], s[1], s[2] if len(s) == 3 else None)
    print("\n".join(lines))
    print(f"RESULT {'PASS' if fails == 0 else 'FAIL'} fails={fails}")
    return 0 if fails == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
