#!/usr/bin/env python3
"""Mutants for the PR #870 review, run through the PR's own altered_copies.py machinery.

Usage: review_mutants.py <spending-meter dir> list
       review_mutants.py <spending-meter dir> run ID [ID ...]     (IDs: the PR's 0-10, this review's M1-M6)
       review_mutants.py <spending-meter dir> lean ID             (this review's Lean statement mutants L1-L2)

run: each copy changes crates/types/src/root_accounts.rs (text that must occur exactly once), Aeneas translates the
changed copy, and the PR's proofs are compiled against it (altered_copies.run). A copy passes only if the proof fails in
after_debit_exact (copy 0: all proofs pass) and, where a debit is given, the unedited and the changed translation answer
differently. This wrapper adds the exact first Lean error (LEAN line) and the source line it points at (KILL line).

lean: the Rust is unchanged; one theorem statement in SpendExtraction/Limit.lean is made stronger than what the Rust
guarantees, `lake build --wfail` must fail, and the first error must fall in the expected theorem. The file is restored
afterwards in every case.
"""

import importlib.util
import re
import subprocess
import sys
from pathlib import Path

MAX = 2**128 - 1
# id: (family, what changes, old text, new text, debit (window, used, block, amount) or None, expected theorem)
OWN = {
    "M1": (
        "limit",
        "reaching the limit exactly is refused",
        "used > u128::from(limit)",
        "used >= u128::from(limit)",
        (0, 60, 10, 40),
        "after_debit_exact",
    ),
    "M2": (
        "limit",
        "the limit is compared before adding the debit",
        "used > u128::from(limit)",
        "prior > u128::from(limit)",
        (0, 60, 10, 41),
        "after_debit_exact",
    ),
    "M3": (
        "window",
        "height 0 is read as block 1",
        "            .checked_sub(1)\n",
        "            .saturating_sub(1).checked_add(0)\n",
        (0, 60, 0, 40),
        "after_debit_exact",
    ),
    "M4": (
        "window",
        "width 0 is read as width 1",
        ".and_then(|h| h.checked_div(width))",
        ".and_then(|h| h.checked_div(if width == 0 { 1 } else { width }))",
        None,
        "after_debit_exact",
    ),
    "M5": (
        "overflow",
        "the total saturates at u128::MAX instead of refusing",
        'prior.checked_add(debit).ok_or("guard_meter_overflow")?',
        "prior.saturating_add(debit)",
        (0, MAX, 10, 41),
        "after_debit_exact",
    ),
    "M6": (
        "zero-debit",
        "a debit of 1 over the limit is let through like a zero debit",
        "&& debit != 0 {",
        "&& debit > 1 {",
        (0, 100, 10, 1),
        "after_debit_exact",
    ),
}
# id: (what is claimed, old text, new text, expected theorem); file SpendExtraction/Limit.lean
LEAN = {
    "L1": (
        "the window total stays strictly below the limit",
        "(hl : m.limit = some L) (ha : Accepts w m ds) : spent w k ds ≤ L.val := by",
        "(hl : m.limit = some L) (ha : Accepts w m ds) : spent w k ds < L.val := by",
        "spending_limit_holds",
    ),
    "L2": (
        "the limit bounds the total over all windows, not one window",
        "  | (h, d) :: rest => (if (h.val - 1) / w.val = k then d.val else 0) + spent w k rest",
        "  | (h, d) :: rest => d.val + spent w k rest",
        "spent_inv",
    ),
}
LIMIT = "SpendExtraction/Limit.lean"


def load(here):
    spec = importlib.util.spec_from_file_location(
        "altered_copies", here / "altered_copies.py"
    )
    ac = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ac)
    return ac


def first_error(text):
    return next(
        (
            ln
            for ln in text.splitlines()
            # lean: "F.lean:L:C: error: ..."; lake: "error: F.lean:L:C: ..."
            if re.search(r"\.lean:\d+:\d+: error|^error: \S*\.lean:\d+:\d+:", ln)
        ),
        "",
    )


def theorem_line(ac, path, line):
    name = ac.theorem_at(path, line)
    src = path.read_text().splitlines()[line - 1].strip()
    return name, f"KILL {path.parent.name}/{path.name}:{line} in {name}: {src[:100]}"


def do_list(ac):
    for k, (what, old, new, debit) in ac.COPIES.items():
        want = "after_debit_exact" if old else "none (all proofs pass)"
        print(f"{k}\tPR copy\t{what}\texpect {want}")
    for k, (fam, what, old, new, debit, want) in OWN.items():
        print(f"{k}\t{fam}\t{what}\texpect {want}")
        print(f"{k}\t-\t{old!r}")
        print(f"{k}\t+\t{new!r}")
    for k, (what, old, new, want) in LEAN.items():
        print(f"{k}\tlean statement\t{what}\texpect {want}")
        print(f"{k}\t-\t{old!r}")
        print(f"{k}\t+\t{new!r}")


def do_run(ac, keys):
    for k in keys:
        if k in OWN:
            fam, what, old, new, debit, _want = OWN[
                k
            ]  # run() expects after_debit_exact
            ac.COPIES[k] = (f"[{fam}] {what}", old, new, debit)
        elif k not in ac.COPIES:
            sys.exit(f"unknown copy {k}")
    orig_theorem_at = ac.theorem_at

    def theorem_at(path, line):
        name = orig_theorem_at(path, line)
        text = path.read_text().splitlines()[line - 1].strip()
        print(
            f"KILL {path.parent.name}/{path.name}:{line} in {name}: {text[:100]}",
            flush=True,
        )
        return name

    ac.theorem_at = theorem_at
    orig_run = ac.subprocess.run

    def run(cmd, *a, **kw):
        p = orig_run(cmd, *a, **kw)
        if isinstance(cmd, list) and cmd[:2] == ["lean", "-o"] and p.returncode:
            print(f"LEAN {cmd[-1]}: {first_error(p.stdout)[:300]}", flush=True)
        return p

    ac.subprocess.run = run
    sys.argv = [sys.argv[0], *keys]
    ac.main()


def do_lean(here, ac, key):
    what, old, new, want = LEAN[key]
    path = here / LIMIT
    original = path.read_text()
    n = original.count(old)
    if n != 1:
        sys.exit(f"{key}: the text to change occurs {n} times, expected 1")
    print(f"APPLIED {key} ({what}) to {LIMIT}", flush=True)
    print(f"  - {old}\n  + {new}", flush=True)
    try:
        path.write_text(original.replace(old, new))
        p = subprocess.run(
            ["lake", "build", "--wfail"],
            check=False,
            cwd=here,
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
    finally:
        path.write_text(original)
    err = first_error(p.stdout + p.stderr)
    print(f"LEAN lake build --wfail rc={p.returncode}: {err[:300]}", flush=True)
    m = re.search(r"(SpendExtraction/\w+\.lean):(\d+):\d+:", err)
    if p.returncode == 0 or not m:
        print("\n".join((p.stdout + p.stderr).splitlines()[-15:]))
        print(f"FAIL  {key}: {what}: the build did not fail on a Lean error")
        return False
    # the reported line is in the mutated file; theorem names do not move (one-line edits)
    name, kill = theorem_line(ac, here / m.group(1), int(m.group(2)))
    print(kill, flush=True)
    ok = name == want
    print(
        f"{'PASS' if ok else 'FAIL'}  {key}: {what}: proof fails at {name} (expected {want})"
    )
    return ok


def main():
    if len(sys.argv) < 3 or sys.argv[2] not in ("list", "run", "lean"):
        sys.exit(__doc__)
    here = Path(sys.argv[1]).resolve()
    ac = load(here)
    if sys.argv[2] == "list":
        do_list(ac)
    elif sys.argv[2] == "run":
        do_run(ac, sys.argv[3:] or sys.exit("run needs IDs"))
    else:
        if len(sys.argv) != 4 or sys.argv[3] not in LEAN:
            sys.exit(f"lean needs one of {' '.join(LEAN)}")
        sys.exit(0 if do_lean(here, ac, sys.argv[3]) else 1)


if __name__ == "__main__":
    main()
