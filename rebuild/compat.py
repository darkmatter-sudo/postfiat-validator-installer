#!/usr/bin/env python3
"""Build rebuild/COMPAT.md: one row per stack.list step, per Ubuntu release, from recorded drill logs.

Usage (from the repo root):
  python3 -B rebuild/compat.py --stack rebuild/stack.list --notes rebuild/compat-notes.tsv \
      --log "24.04 @ c8ed1b4 (base)=rebuild/logs/42-run-2404-base.log" \
      --log "22.04=rebuild/logs/NN.log" --log "24.04=rebuild/logs/MM.log" > rebuild/COMPAT.md

Each --log is LABEL=PATH of a pft-rebuild-drill.sh log; its `STEP <order> <name> rc=<rc> <secs>s` lines give the
cell `rc=N (L<line>)`. A step a log has no STEP line for is `-` (not in that run's stack.list). --notes is a TSV of
STEP<TAB>STATUS<TAB>REASON; STATUS is SUPPORTED, FIXED or UNSUPPORTED (UNSUPPORTED rows need a narrowed claim in
REASON). Without a note the status is SUPPORTED when every final log has rc=0, else FAIL (the build exits 1 so a
failing final run cannot produce a clean table). Exit 0 = table written, 1 = a final-run FAIL, 2 = input error.
The FIRST --log may be a base-commit run (label containing "base"): it is shown but not graded.
"""

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rebuild_lib as rl

STEP_LINE = re.compile(r"^STEP +(\d+) (\S+)\s+rc=(\d+)\s+(\d+)s\b")
STATUSES = ("SUPPORTED", "FIXED", "UNSUPPORTED")


def read_steps(path):
    out = {}
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            m = STEP_LINE.match(line)
            if m:
                out[m.group(2)] = (int(m.group(3)), n)
    if not out:
        raise rl.InputError(f"{path}: no STEP lines")
    return out


def read_notes(path):
    notes = {}
    if not path:
        return notes
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3 or parts[1] not in STATUSES or not parts[2].strip():
                raise rl.InputError(
                    f"{path}:{n}: need STEP<TAB>{'|'.join(STATUSES)}<TAB>REASON"
                )
            notes[parts[0]] = (parts[1], parts[2])
    return notes


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--stack", required=True)
    ap.add_argument("--notes")
    ap.add_argument("--log", action="append", required=True, help="LABEL=PATH")
    a = ap.parse_args(argv)
    try:
        with open(a.stack, encoding="utf-8") as fh:
            steps = rl.parse_stack(fh.read())
        logs = []
        for spec in a.log:
            label, sep, path = spec.partition("=")
            if not sep or not label or not path:
                raise rl.InputError(f"--log {spec!r}: need LABEL=PATH")
            logs.append((label, path, read_steps(path)))
        notes = read_notes(a.notes)
    except (OSError, rl.InputError) as e:
        print(f"compat: {e}", file=sys.stderr)
        return 2
    unknown = sorted(set(notes) - {s["step"] for s in steps})
    if unknown:
        print(f"compat: notes for steps not in stack.list: {unknown}", file=sys.stderr)
        return 2
    graded = [lg for lg in logs if lg_is_final(lg[0])]
    if not graded:
        print("compat: no final (non-base) log", file=sys.stderr)
        return 2
    print(
        "| Order | Step | " + " | ".join(lg[0] for lg in logs) + " | Status | Reason |"
    )
    print("|---|---|" + "---|" * len(logs) + "---|---|")
    fails = 0
    for s in steps:
        cells, final_ok = [], True
        for label, path, got in logs:
            if s["step"] in got:
                rc, ln = got[s["step"]]
                cells.append(f"rc={rc} ({os.path.basename(path)} L{ln})")
                if lg_is_final(label) and rc != 0:
                    final_ok = False
            else:
                cells.append("-")
                if lg_is_final(label):
                    final_ok = False
        status, reason = notes.get(s["step"], ("SUPPORTED", "rc=0 on every final run"))
        if not final_ok and status != "UNSUPPORTED":
            status, fails = "FAIL", fails + 1
            reason = "a final run has rc != 0 or no STEP line"
        print(
            f"| {s['order']} | {s['step']} | "
            + " | ".join(cells)
            + f" | {status} | {reason} |"
        )
    return 1 if fails else 0


def lg_is_final(label):
    return "base" not in label


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
