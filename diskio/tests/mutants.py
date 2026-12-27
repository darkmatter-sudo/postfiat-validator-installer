#!/usr/bin/env python3
"""Mutation check for pft-diskio: each mutant changes one line of diskio.py (M*) or alerts/diskio.rules.yml (R*)
in a scratch copy; the offline suite (pytest tests/) or promtool test rules diskio.tests.yml must then FAIL
(killed). The unmutated copy must PASS first (control), or nothing is graded.
Usage: python3 -u diskio/tests/mutants.py [OUTDIR]     (from the repo root; needs docker for the R* mutants)
Writes OUTDIR/<id>.log per mutant (the suite output plus its MUTANT_RESULT line) when OUTDIR is given.
Prints one MUTANT_RESULT line per mutant and "RESULT: killed=K survived=S control=ok|FAIL"; exit 0 only if every
mutant is killed and the control passes.
"""

import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
ALERTS = os.path.join(PKG, "..", "alerts")
PROM_IMAGE = "prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"

# id, file, old, new, what it breaks, occurrences of OLD (all are replaced)
NS = 'kind="disk",role="nodestore"'
OT = 'kind="disk",role!="nodestore"'
MUTANTS = [
    ("M01", "diskio.py", "if count is not None and nf != count:", "if False:", "mixed field counts accepted", 1),
    ("M02", "diskio.py", "if nf not in FIELD_COUNTS:", "if nf < 11:", "unknown field counts accepted", 1),
    (
        "M03",
        "diskio.py",
        'todo += ([i["parent"]] if i["partition"] else []) + list(i["slaves"])',
        'todo += list(i["slaves"])',
        "parent disk of a nodestore partition is not role=nodestore",
        1,
    ),
    (
        "M04",
        "diskio.py",
        '(3, "read_time_seconds_total", "counter", 0.001,',
        '(3, "read_time_seconds_total", "counter", 1,',
        "read time exported in ms, not seconds",
        1,
    ),
    ("M05", "diskio.py", "if idx >= kernel_fields:", "if idx > kernel_fields + 2:", "absent kernel fields exported", 1),
    (
        "M06",
        "diskio.py",
        "if any(v < 0 for i, v in enumerate(x) if i != 8):",
        "if False:",
        "--interval: a counter reset is reported as a huge rate",
        1,
    ),
    (
        "M07",
        "diskio.py",
        'r["w_s"] >= min_ops and r["w_await"] > lat',
        'r["w_await"] > lat',
        "--interval: write min-ops guard removed",
        1,
    ),
    (
        "M08",
        "diskio.py",
        'f"pft_diskio_up{{{h}}} {1 if up else 0}"',
        'f"pft_diskio_up{{{h}}} 1"',
        "fail-closed up 1",
        1,
    ),
    ("M09", "diskio.py", "        if m.group(1) != name:", "        if False:", "pull accepts another host's file", 1),
    (
        "R01",
        "diskio.rules.yml",
        'role="nodestore"}[5m]) > 0.1',
        'role="nodestore"}[5m]) > 0.2',
        "page threshold 200 ms",
        1,
    ),
    (
        "R02",
        "diskio.rules.yml",
        f"and rate(pft_diskio_writes_completed_total{{{NS}}}[5m]) >= 0.5",
        f"and rate(pft_diskio_writes_completed_total{{{NS}}}[5m]) >= 0",
        "page min-ops guard removed",
        1,
    ),
    ("R03", "diskio.rules.yml", NS, 'kind=~".+",role="nodestore"', "partitions alert (duplicates of their disk)", 3),
    ("R04", "diskio.rules.yml", NS, 'kind="disk",role=~".+"', "every disk pages, not just the nodestore disk", 3),
    ("R05", "diskio.rules.yml", "for: 5m", "for: 1m", "write latency hold 1 min", 2),
    (
        "R06",
        "diskio.rules.yml",
        'rate(pft_diskio_io_weighted_time_seconds_total{kind="disk"}[5m]) >= 1',
        'rate(pft_diskio_io_weighted_time_seconds_total{kind="disk"}[5m]) >= 0',
        "saturation without the queue-depth condition",
        1,
    ),
    (
        "R07",
        "diskio.rules.yml",
        "(pft_diskio_collect_timestamp_seconds) > 300",
        "(pft_diskio_collect_timestamp_seconds) > 600",
        "stale after 10 min",
        1,
    ),
    (
        "R08",
        "diskio.rules.yml",
        f"rate(pft_diskio_write_time_seconds_total{{{NS}}}[5m])",
        f"delta(pft_diskio_write_time_seconds_total{{{NS}}}[5m]) / 300",
        "write time as delta(): a counter reset reads as negative latency",
        1,
    ),
    (
        "R09",
        "diskio.rules.yml",
        '/ rate(pft_diskio_reads_completed_total{kind="disk"}[5m]) > 0.1',
        '/ rate(pft_diskio_writes_completed_total{kind="disk"}[5m]) > 0.1',
        "read latency divided by writes",
        1,
    ),
    ("R10", "diskio.rules.yml", OT, 'kind="disk",role=~".+"', "digest write rule also fires on the nodestore disk", 3),
    (
        "R11",
        "diskio.rules.yml",
        f"and rate(pft_diskio_writes_completed_total{{{OT}}}[5m]) >= 0.5",
        f"and rate(pft_diskio_writes_completed_total{{{OT}}}[5m]) >= 0",
        "digest write min-ops guard removed",
        1,
    ),
    (
        "R12",
        "diskio.rules.yml",
        'role!="nodestore"}[5m]) > 0.1',
        'role!="nodestore"}[5m]) > 0.2',
        "digest write threshold 200 ms",
        1,
    ),
    (
        "R13",
        "diskio.rules.yml",
        "- alert: PFTDiskWriteLatencyHighOther\n",
        "- alert: PFTDiskWriteLatencyHigh\n",
        "digest rule shares the page rule's name again (rulecheck cannot tell the routes apart)",
        1,
    ),
]


def scratch():
    d = tempfile.mkdtemp(prefix="diskio-mut.", dir=os.environ.get("TMPDIR"))
    shutil.copytree(PKG, os.path.join(d, "diskio"), ignore=shutil.ignore_patterns("__pycache__", "logs", ".*cache"))
    os.mkdir(os.path.join(d, "alerts"))
    for f in ("diskio.rules.yml", "diskio.tests.yml"):
        shutil.copy(os.path.join(ALERTS, f), os.path.join(d, "alerts", f))
    return d


def suite(d, kind):
    if kind == "py":
        cmd = [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", "tests"]
        cwd = os.path.join(d, "diskio")
    else:
        cmd = ["docker", "run", "--rm", "--network", "none", "--entrypoint", "promtool"]
        cmd += [
            "-v",
            os.path.join(d, "alerts") + ":/w:ro",
            "-w",
            "/w",
            PROM_IMAGE,
            "test",
            "rules",
            "diskio.tests.yml",
        ]
        cwd = d
    p = subprocess.run(
        cmd, check=False, cwd=cwd, capture_output=True, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    )
    return p.returncode, p.stdout + p.stderr


def target(d, f):
    return os.path.join(d, "diskio", f) if f.endswith(".py") else os.path.join(d, "alerts", f)


def failed_tests(out, kind):
    if kind == "py":
        names = [line.split(" ")[1].split("::")[-1] for line in out.splitlines() if line.startswith("FAILED ")]
    else:
        names = [
            line.strip()[len("name: ") :].rstrip(",") for line in out.splitlines() if line.strip().startswith("name: ")
        ]
        names = list(dict.fromkeys(names))  # promtool prints the test name once per failed check
    return names


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else None
    if outdir:
        os.makedirs(outdir, exist_ok=True)
    ok = True
    for kind in ("py", "rules"):
        d = scratch()
        rc, out = suite(d, kind)
        shutil.rmtree(d)
        line = f"CONTROL {kind}: rc={rc} -> {'ok (unmutated suite passes)' if rc == 0 else 'FAIL'}"
        print(line)
        if outdir:
            with open(os.path.join(outdir, f"control-{kind}.log"), "w") as fh:
                fh.write(out + line + "\n")
        ok = ok and rc == 0
    if not ok:
        print("RESULT: killed=0 survived=0 control=FAIL")
        return 2
    killed = survived = 0
    for mid, f, old, new, what, count in MUTANTS:
        kind = "py" if f.endswith(".py") else "rules"
        d = scratch()
        path = target(d, f)
        with open(path) as fh:
            src = fh.read()
        n = src.count(old)
        if n != count:
            shutil.rmtree(d)
            print(f"MUTANT_RESULT {mid} ERROR: pattern found {n} times in {f}, expected {count}")
            return 2
        with open(path, "w") as fh:
            fh.write(src.replace(old, new))
        rc, out = suite(d, kind)
        shutil.rmtree(d)
        names = failed_tests(out, kind)
        if rc != 0 and names:
            killed += 1
            verdict = f"killed (rc={rc}; failing: {', '.join(names)})"
        else:
            survived += 1
            verdict = f"SURVIVED (rc={rc})"
        line = f"MUTANT_RESULT {mid} {f}: {what} -> {verdict}"
        print(line)
        if outdir:
            with open(os.path.join(outdir, f"{mid}.log"), "w") as fh:
                fh.write(f"mutant {mid} on {f}\n- {old!r}\n+ {new!r}\n\n{out}\n{line}\n")
    print(f"RESULT: killed={killed} survived={survived} control=ok")
    return 0 if survived == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
