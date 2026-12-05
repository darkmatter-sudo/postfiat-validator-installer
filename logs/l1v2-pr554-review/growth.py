#!/usr/bin/env python3
"""Reduced 1M-entry run of PR #554's storage qualification (1M leg only).

Uses the PR's own scripts/test-state-engine-growth (loaded with runpy, its main() is not
run): the growth example prepares genesis at 1,000,000 entries, then run_mode() executes
the cold, warm, compaction and controls processes exactly as the script does. The 11M and
21M legs are not run, so the script's size-ratio gate cannot be evaluated; each 1M sample
is checked with the script's own violations(), the mixed-cohort root series against
PUBLISHED_ROOT_SERIES[1000000], cold/warm equality and the compaction conditions of gate().
Results are from a shared 2-vCPU container on a virtual disk and are NOT comparable with
the PR's dedicated-hardware numbers.

Usage: growth.py --script SCRIPT --binary GROWTH --scratch DIR --out DIR
"""
import argparse
import csv
import hashlib
import os
import runpy
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

A = argparse.ArgumentParser()
for name in ("script", "binary", "scratch", "out"):
    A.add_argument(f"--{name}", required=True)
ARGS = A.parse_args()
G = runpy.run_path(ARGS.script)
N = 1_000_000
out = Path(ARGS.out)
out.mkdir()
env = dict(os.environ, RAYON_NUM_THREADS=os.environ.get("RAYON_NUM_THREADS", "8"))
fails = []


def pct(values, q):
    v = sorted(values)
    return v[min(len(v) - 1, int(round(q * (len(v) - 1))))]


with tempfile.TemporaryDirectory(dir=ARGS.scratch) as temp:
    fixture = Path(temp)
    t0 = time.monotonic()
    subprocess.run([ARGS.binary, fixture, str(N)], check=True, env=env)
    print(f"GROWTH prepare entries={N} seconds={time.monotonic() - t0:.1f}")
    du = subprocess.run(["du", "-sb", fixture / "base"], capture_output=True, text=True).stdout.split()[0]
    print(f"GROWTH genesis base bytes={du}")
    for mode in ("cold", "warm", "compaction", "controls"):
        t0 = time.monotonic()
        G["run_mode"](ARGS.binary, fixture, N, mode, out, env)
        print(f"GROWTH mode={mode} seconds={time.monotonic() - t0:.1f}")

by = {m: G["load_samples"](out, N, m) for m in ("cold", "warm", "controls")}
for mode in ("cold", "warm"):
    rows = by[mode]
    for cohort in sorted({r["cohort"] for r in rows}):
        ms = [float(r["ms"]) for r in rows if r["cohort"] == cohort]
        rd = [int(r["physical_read"]) for r in rows if r["cohort"] == cohort]
        print(f"GROWTH {mode:4} {cohort:6} n={len(ms)} ms median={statistics.median(ms):.2f} "
              f"p95={pct(ms, 0.95):.2f} worst={max(ms):.2f} physical_read median={statistics.median(rd):.0f}")
    for r in rows:
        errors = G["violations"](r)
        if errors:
            fails.append((mode, r["cohort"], r["block"], errors))
    roots = b"".join(bytes.fromhex(r["root"]) for r in rows if r["cohort"] == "mixed")
    got = hashlib.sha256(roots).hexdigest()
    want = G["PUBLISHED_ROOT_SERIES"][N]
    print(f"GROWTH {mode} mixed root series sha256={got} published={want} match={got == want}")
    if got != want:
        fails.append((mode, "published root series"))
# the PR's "Spec gaps": the published key sequence gives overlapping old-value pages, and the
# gate fails those cold samples; compare which 1M blocks overlap with the PR's own data
pr_csv = Path(ARGS.script).parents[1] / "benchmarks/state-engine/pfchk3-shared-20261205/phase-control.csv"
with pr_csv.open() as f:
    pr = [r for r in csv.DictReader(f) if r["entries"] == str(N) and r["mode"] == "cold"]
for cohort in ("mixed", "exact", "small"):
    ours = sorted(int(r["block"]) for r in by["cold"] if r["cohort"] == cohort and int(r["overlapping_pages"]))
    theirs = sorted(int(r["block"]) for r in pr if r["cohort"] == cohort and int(r["overlapping_pages"]))
    print(f"GROWTH overlap cold {cohort}: ours {len(ours)}/30 blocks {ours} | PR phase-control.csv {len(theirs)}/30 same_blocks={ours == theirs}")
for cold, warm in zip(by["cold"], by["warm"], strict=True):
    if any(cold[f] != warm[f] for f in ("root", "distinct", "net", "journal_bytes", "live_rows")):
        fails.append((cold["block"], "cold/warm mismatch"))
for r in by["controls"]:
    errors = G["violations"](r)
    print(f"GROWTH control {r['cohort']} ms={r['ms']} rejected_by_gate={'foreground tree work' in errors} errors={errors}")
    if "foreground tree work" not in errors:
        fails.append(("controls", r["cohort"], "scan passed"))
cuts = G["load_samples"](out, N, "compaction")
for c in cuts:
    print("GROWTH compaction " + " ".join(f"{k}={v}" for k, v in c.items()))
if len(cuts) != 2 or any(int(c["suffix_blocks"]) < 2 or int(c["leased_readers"]) != 1 or int(c["peak_kib"]) > (48 << 20)
                         or int(c["archive_prefix_events"]) != 0 for c in cuts):
    fails.append(("compaction", "incomplete compaction qualification"))
for f in fails:
    print("GROWTH FAIL", f)
print(f"GROWTH RESULT 1M leg: {len(fails)} gate failures (per-sample violations() incl. 250 ms and overlapping old-value pages; size ratios need 11M/21M and are not evaluated)")
