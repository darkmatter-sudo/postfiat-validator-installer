#!/usr/bin/env python3
"""Grade one doctor report against ground truth (PR #583 review, task_3fd9).

usage: grade.py STATE REV REPORT.json TRUTH.json EXPECT

EXPECT (written before the run, see matrix.tsv):
  tip            available, and height/block_id/certificate_id/vote count equal the
                 rpc tip; rpc, status and the file reader must agree on the tip
  at-height:MIN  available, height >= MIN, and the block equals the rpc block at that
                 height (running devnet: the tip moves, truth is read after the stop)
  genesis        available, height 0, block_id "genesis"
  unavail:TEXT   not available and the reason starts with TEXT
  ids-none:H     available, height H, block_id and certificate_id None (old reader on
                 a BlockRecord header)
  crash:TEXT     no report written and the doctor's stderr contains TEXT
Prints the report's latest_committed_block verbatim, one ROW line and one CHECK line.
Exit 0 when the expectation holds.
"""

import json
import sys
from pathlib import Path


def main():
    state, rev, rep_path, truth_path, expect = sys.argv[1:6]
    kind, _, arg = expect.partition(":")
    rep_path = Path(rep_path)
    truth = (
        json.loads(Path(truth_path).read_text()) if Path(truth_path).is_file() else {}
    )
    errors = []
    if kind == "crash":
        stderr = rep_path.with_suffix(".stderr").read_text(errors="replace")
        lb = None
        if rep_path.exists():
            errors.append("a report was written")
        if arg not in stderr:
            errors.append(f"stderr lacks {arg!r}")
    else:
        lb = json.loads(rep_path.read_text())["validators"][0]["latest_committed_block"]
        print(f"LATEST {state} {rev} {json.dumps(lb, sort_keys=True)}")
        rpc = truth.get("rpc", {})

        def same_block(ref, label):
            for mine, theirs in (
                ("height", "height"),
                ("block_id", "block_hash"),
                ("certificate_id", "certificate_id"),
                ("certificate_vote_count", "votes"),
            ):
                if lb.get(mine) != ref.get(theirs):
                    errors.append(
                        f"{mine}={lb.get(mine)!r} != {label} {theirs}={ref.get(theirs)!r}"
                    )

        if kind == "tip":
            if lb.get("available") is not True:
                errors.append("not available")
            same_block(rpc, "rpc")
            for other in ("status", "files"):
                o = truth.get(other, {})
                if (o.get("height"), o.get("block_hash")) != (
                    rpc.get("height"),
                    rpc.get("block_hash"),
                ):
                    errors.append(f"truth disagrees: {other} {o} vs rpc")
        elif kind == "at-height":
            h = lb.get("height")
            if (
                lb.get("available") is not True
                or not isinstance(h, int)
                or h < int(arg)
            ):
                errors.append(f"not available at height >= {arg}")
            else:
                same_block(
                    truth.get("rpc_blocks", {}).get(str(h), {}), f"rpc block {h}"
                )
        elif kind == "genesis":
            if (lb.get("available"), lb.get("height"), lb.get("block_id")) != (
                True,
                0,
                "genesis",
            ):
                errors.append("not genesis")
        elif kind == "unavail":
            if lb.get("available") is not False or not str(
                lb.get("reason", "")
            ).startswith(arg):
                errors.append(f"reason does not start with {arg!r}")
        elif kind == "ids-none":
            if (
                lb.get("available"),
                lb.get("height"),
                lb.get("block_id"),
                lb.get("certificate_id"),
            ) != (True, int(arg), None, None):
                errors.append("not (available, height, None, None)")
        else:
            errors.append(f"unknown expectation {expect}")
    got = (
        "no-report"
        if lb is None
        else (
            f"available={lb.get('available')} height={lb.get('height')} block_id={str(lb.get('block_id'))[:16]} "
            f"certificate_id={str(lb.get('certificate_id'))[:16]} votes={lb.get('certificate_vote_count')} "
            f"reason={str(lb.get('reason'))[:70]!r}"
            if lb.get("available") is False
            else f"available={lb.get('available')} height={lb.get('height')} block_id={str(lb.get('block_id'))[:16]} "
            f"certificate_id={str(lb.get('certificate_id'))[:16]} votes={lb.get('certificate_vote_count')}"
        )
    )
    print(f"ROW {state:<16} {rev:<4} expect={expect:<34} got: {got}")
    if errors:
        print(f"CHECK FAIL {state} {rev} {expect}: " + "; ".join(errors))
        return 1
    print(f"CHECK ok   {state} {rev} {expect}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
