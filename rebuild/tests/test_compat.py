"""Offline tests for rebuild/compat.py (COMPAT.md builder). Run: python3 -B rebuild/tests/test_compat.py"""

import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
COMPAT = os.path.join(os.path.dirname(HERE), "compat.py")
fails = total = 0


def check(name, cond, detail=""):
    global fails, total
    total += 1
    if not cond:
        fails += 1
    print(f"{'PASS' if cond else 'FAIL'} {name}" + ("" if cond else f" -- {detail}"))


def run(d, *args):
    p = subprocess.run(
        [sys.executable, "-B", COMPAT, *args],
        check=False,
        cwd=d,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )
    return p.returncode, p.stdout, p.stderr


def write(d, name, text):
    with open(os.path.join(d, name), "w", encoding="utf-8") as fh:
        fh.write(text)


with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as d:
    write(d, "stack", "10 base - bash install.sh\n20 a base x\n30 b base y\n")
    ok = "STEP  10 base          rc=0     389s  $ bash install.sh\nSTEP  20 a rc=0 1s  $ x\nSTEP  30 b rc=0 2s  $ y\n"
    write(d, "ok.log", "header\n" + ok)
    write(d, "bad.log", "STEP  10 base rc=0 3s  $ i\nSTEP  20 a rc=100 2s  $ x\n")
    rc, out, err = run(
        d, "--stack", "stack", "--log", "22.04=ok.log", "--log", "24.04=ok.log"
    )
    rows = [ln for ln in out.splitlines() if ln.startswith("| ") and ln[2].isdigit()]
    check(
        "all rc=0: exit 0, one row per step", rc == 0 and len(rows) == 3, (rc, out, err)
    )
    check(
        "cell cites log basename + line (STEP with padded ORDER parsed)",
        "rc=0 (ok.log L2)" in rows[0],
        rows[:1],
    )
    check("default status SUPPORTED", all("| SUPPORTED |" in r for r in rows), rows)
    rc, out, err = run(
        d, "--stack", "stack", "--log", "22.04=ok.log", "--log", "24.04=bad.log"
    )
    check(
        "final rc!=0 -> FAIL row, exit 1",
        rc == 1 and "| 20 | a |" in out and "| FAIL |" in out,
        (rc, out),
    )
    check(
        "step absent from a final log -> '-' + FAIL",
        "| 30 | b | rc=0 (ok.log L4) | - | FAIL |" in out,
        out,
    )
    rc, out, err = run(
        d,
        "--stack",
        "stack",
        "--log",
        "24.04 @ x (base)=bad.log",
        "--log",
        "22.04=ok.log",
    )
    check(
        "base-labelled log is shown but not graded",
        rc == 0 and "rc=100 (bad.log L2)" in out,
        (rc, out),
    )
    write(d, "notes", "a\tUNSUPPORTED\tnarrowed: 22.04 only\nb\tFIXED\tfixed in abc\n")
    rc, out, err = run(
        d, "--stack", "stack", "--notes", "notes", "--log", "24.04=bad.log"
    )
    check(
        "UNSUPPORTED note keeps its row + reason; FIXED with a failing final run is still FAIL",
        rc == 1
        and "| UNSUPPORTED | narrowed: 22.04 only |" in out
        and "| 30 | b | - | FAIL |" in out,
        out,
    )
    write(d, "badnotes", "a\tMAYBE\tx\n")
    rc, out, err = run(
        d, "--stack", "stack", "--notes", "badnotes", "--log", "24.04=ok.log"
    )
    check("bad note status -> exit 2", rc == 2 and "need STEP" in err, (rc, err))
    write(d, "ghost", "zz\tFIXED\tx\n")
    rc, out, err = run(
        d, "--stack", "stack", "--notes", "ghost", "--log", "24.04=ok.log"
    )
    check(
        "note for an unknown step -> exit 2",
        rc == 2 and "not in stack.list" in err,
        (rc, err),
    )
    write(d, "empty.log", "no steps here\n")
    rc, out, err = run(d, "--stack", "stack", "--log", "24.04=empty.log")
    check(
        "log without STEP lines -> exit 2",
        rc == 2 and "no STEP lines" in err,
        (rc, err),
    )
    rc, out, err = run(d, "--stack", "stack", "--log", "24.04 (base)=ok.log")
    check("only a base log -> exit 2", rc == 2 and "no final" in err, (rc, err))
    rc, out, err = run(d, "--stack", "stack", "--log", "nolabel")
    check(
        "--log without LABEL=PATH -> exit 2", rc == 2 and "LABEL=PATH" in err, (rc, err)
    )
    rc, out, err = run(d, "--stack", "missing", "--log", "24.04=ok.log")
    check("missing stack file -> exit 2", rc == 2, (rc, err))

print(f"RESULT: {'PASS' if fails == 0 else 'FAIL'} ({total} checks, {fails} failed)")
sys.exit(1 if fails else 0)
