#!/usr/bin/env python3
"""Review-only mutation probe for postfiatl1v2 PR #502 (reveal pruning).

Applies one mutant at a time to a scratch worktree of the PR head, runs the
PR's reveal_retention tests (plus the 6 fastlane_primary tests) in the
throwaway l1v2-cargo.sh container, and reports CAUGHT (>=1 named FAILED test
and a "test result: FAILED" line) or SURVIVED. A mutant whose pattern does not
match exactly the expected number of times is NOT APPLIED and counts as a
harness failure. An unmutated baseline must pass first.

Usage: mutate.py <worktree> <target-cache-name> <runner> [--only ID,...]
Nothing here is pushed to the PR; mutants are restored with `git checkout`.
"""
import re
import subprocess
import sys
import time

EXEC = "crates/execution/src/"
GATE = "            if compatibility.fastpay_reveal_pruning_v1_active(finalized_height) {\n                crate::prune_fastpay_recovery_reveals_v1(&mut prospective);\n            }\n"
GATE_DEC = "                    if compatibility.fastpay_reveal_pruning_v1_active(finalized_height) {\n                        crate::prune_fastpay_recovery_reveals_v1(&mut prospective);\n                    }\n"

# id, file, old, new, occurrence (0-based) to replace, expected total count, what it models
MUTANTS = [
    ("M1", EXEC + "owned_transfer_recovery.rs",
     "            if let Some(indices) = locks.get(fence.lock_id.as_str()) {",
     "            if let Some(indices) = None::<&Vec<usize>> {", 0, 1,
     "same-lock fences no longer prune"),
    ("M2", EXEC + "owned_transfer_recovery.rs",
     "                if let Some(indices) = inputs.get(&(input.id.as_str(), input.version)) {",
     "                if let Some(indices) = None::<&Vec<usize>> {", 0, 1,
     "cross-lock (input) fences no longer prune"),
    ("M3", EXEC + "owned_transfer_recovery.rs",
     "                if let Some(indices) = inputs.get(&(input.id.as_str(), input.version)) {",
     "                if let Some(indices) = inputs.iter().find(|((id, _), _)| *id == input.id.as_str()).map(|(_, v)| v) {", 0, 1,
     "input match ignores the version (old-version fence prunes a later version)"),
    ("M4", EXEC + "owned_transfer_recovery.rs",
     "        let keep = !obsolete[index];",
     "        let keep = false && !obsolete[index];", 0, 1,
     "prune every reveal once any fence exists"),
    ("M5", EXEC + "fastlane_primary.rs", GATE, "", 0, 2,
     "no cleanup before an ordered reveal"),
    ("M6", EXEC + "fastlane_primary.rs", GATE, "", 1, 2,
     "no cleanup before an ordered decision (historical fences)"),
    ("M7", EXEC + "fastlane_primary.rs", GATE_DEC, "", 0, 1,
     "no cleanup of the new fence after a successful decision"),
    ("M8", EXEC + "nft_escrow_asset_execution.rs",
     "        self.fastpay_reveal_pruning_v1_activation_height\n            .is_some_and(|a| a > 0 && block_height >= a)",
     "        self.fastpay_reveal_pruning_v1_activation_height\n            .is_some_and(|a| a > 0 && block_height > a)", 0, 1,
     "gate off by one (active only after the activation height)"),
    ("M9", EXEC + "nft_escrow_asset_execution.rs",
     "        self.fastpay_reveal_pruning_v1_activation_height\n            .is_some_and(|a| a > 0 && block_height >= a)",
     "        self.fastpay_reveal_pruning_v1_activation_height\n            .map_or(true, |a| block_height >= a)", 0, 1,
     "gate on when unset or zero (pre-activation byte identity)"),
    ("M10", EXEC + "fastlane_primary.rs",
     "                    *ledger = prospective;\n                    match fence.decision {",
     "                    *ledger = prospective;\n                    crate::prune_fastpay_recovery_reveals_v1(ledger);\n                    match fence.decision {", 0, 1,
     "ungated extra cleanup after a decision"),
]

FILTERS = ["reveal_retention", "fastlane_primary::tests"]


def sh(args, **kw):
    return subprocess.run(args, text=True, capture_output=True, **kw)


def run_tests(wt, tgt, runner):
    out = []
    rcs = []
    for flt in FILTERS:
        p = sh([runner, wt, tgt, "test", "--locked", "-p", "postfiat-execution", "--lib", flt],
               stdin=subprocess.DEVNULL, timeout=1800)
        out.append(p.stdout + p.stderr)
        rcs.append(p.returncode)
    return rcs, "\n".join(out)


def summarize(text):
    results = re.findall(r"^test result: (\w+)\. (\d+) passed; (\d+) failed", text, re.M)
    failed = sorted(set(re.findall(r"^test (\S+) \.\.\. FAILED$", text, re.M)))
    return results, failed


def apply(wt, m):
    mid, path, old, new, occ, total, _ = m
    full = f"{wt}/{path}"
    with open(full, newline="") as fh:
        src = fh.read()
    n = src.count(old)
    if n != total:
        return f"NOT APPLIED (pattern count {n}, expected {total})"
    pos = -1
    for _ in range(occ + 1):
        pos = src.index(old, pos + 1)
    src = src[:pos] + new + src[pos + len(old):]
    with open(full, "w", newline="") as fh:
        fh.write(src)
    return None


def main():
    wt, tgt, runner = sys.argv[1:4]
    only = None
    if "--only" in sys.argv:
        only = set(sys.argv[sys.argv.index("--only") + 1].split(","))
    head = sh(["git", "-C", wt, "rev-parse", "HEAD"]).stdout.strip()
    dirty = sh(["git", "-C", wt, "status", "--short"]).stdout.strip()
    print(f"# worktree HEAD {head} clean={'yes' if not dirty else 'NO'}", flush=True)
    if dirty:
        print("RESULT harness FAIL: worktree not clean", flush=True)
        return 2
    t0 = time.time()
    rcs, text = run_tests(wt, tgt, runner)
    results, failed = summarize(text)
    ok = rcs == [0, 0] and len(results) == 2 and all(r[0] == "ok" for r in results) and int(results[0][1]) == 9
    print(f"BASELINE rc={rcs} results={results} ({time.time() - t0:.0f}s) -> {'PASS' if ok else 'BROKEN'}", flush=True)
    if not ok:
        print(text[-3000:])
        print("RESULT harness FAIL: baseline broken", flush=True)
        return 2
    caught = survived = harness = 0
    for m in MUTANTS:
        if only and m[0] not in only:
            continue
        mid, path, *_rest, what = m
        err = apply(wt, m)
        if err:
            print(f"{mid} {err} [{what}]", flush=True)
            harness += 1
            continue
        diff = sh(["git", "-C", wt, "diff", "--numstat"]).stdout.strip()
        t0 = time.time()
        rcs, text = run_tests(wt, tgt, runner)
        results, failed = summarize(text)
        sh(["git", "-C", wt, "checkout", "--", path])
        compiled = len(results) == 2
        if not compiled:
            print(f"{mid} BROKEN (did not compile/run, rc={rcs}) [{what}] diff={diff}", flush=True)
            harness += 1
            continue
        if failed and any(r[0] == "FAILED" for r in results):
            caught += 1
            print(f"{mid} CAUGHT ({time.time() - t0:.0f}s) [{what}] diff={diff} results={results}", flush=True)
            for f in failed:
                print(f"    FAILED {f}", flush=True)
        else:
            survived += 1
            print(f"{mid} SURVIVED ({time.time() - t0:.0f}s) [{what}] diff={diff} results={results}", flush=True)
    clean = not sh(["git", "-C", wt, "status", "--short"]).stdout.strip()
    print(f"RESULT caught={caught} survived={survived} harness_fail={harness} worktree_restored={'yes' if clean else 'NO'}", flush=True)
    return 0 if harness == 0 and clean else 2


if __name__ == "__main__":
    sys.exit(main())
