"""Doctor end-to-end on a throwaway devnet for postfiatl1v2 PR #592 (task_0a4d).

Runs scripts/testnet-validator-doctor from the base tree and from the head tree against three
data folders made by e2e.sh, and grades the report against EXPECT (declared before running):
  v0   untouched 1-validator devnet: `postfiat-node status` works, the fallback is not used
  v0r  `cp v0/* v0r/` (the glob skips .integrity.key): status fails with an integrity MAC
       mismatch, so the doctor falls back to node_state.json (tagged, as the node wrote it)
  v0t  v0r with the node_state.json trailer hex upper-cased (a trailer the PR's rule rejects):
       shows what the doctor does when the fallback cannot parse the file
Usage: python3 -u doctor_e2e.py <base-tree> <head-tree> <node-bin> <work-dir> <log-file>
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

NOT_IN_REG = "local_validator_not_in_active_registry"
UNIT = "postfiat-validator-0.service"
# (rev, dir) -> expected values
OK_V0 = dict(
    node_id="validator-0",
    status_unavailable=False,
    not_in_registry=False,
    member=True,
    unit=UNIT,
    log_available=True,
)
EXPECT = {
    ("base", "v0"): OK_V0,
    ("head", "v0"): OK_V0,
    ("base", "v0r"): dict(
        node_id=None,
        status_unavailable=True,
        not_in_registry=True,
        member=False,
        unit=None,
        log_available=False,
    ),
    ("head", "v0r"): dict(
        node_id="validator-0",
        status_unavailable=True,
        not_in_registry=False,
        member=True,
        unit=UNIT,
        log_available=True,
    ),
    ("base", "v0t"): dict(
        node_id=None,
        status_unavailable=True,
        not_in_registry=True,
        member=False,
        unit=None,
        log_available=False,
    ),
    ("head", "v0t"): dict(
        node_id=None,
        status_unavailable=True,
        not_in_registry=True,
        member=False,
        unit=None,
        log_available=False,
    ),
}


def run(
    tree: Path, node_bin: str, work: Path, data: str, log_file: str
) -> tuple[int, dict]:
    rev = tree.name
    out = work / f"report-{rev}-{data}.json"
    cmd = [
        sys.executable,
        "-I",
        str(tree / "scripts" / "testnet-validator-doctor"),
        "--data-dir",
        str(work / data),
        "--no-build",
        "--node-bin",
        node_bin,
        "--log-dir",
        str(work / f"doctor-logs-{rev}-{data}"),
        "--output",
        str(out),
        "--command-timeout-seconds",
        "60",
        "--validator-service-template",
        "postfiat-{node_id}.service",
        "--log-file",
        f"validator-0={log_file}",
    ]
    print("$ " + " ".join(cmd))
    done = subprocess.run(cmd, capture_output=True, text=True, timeout=600, check=False)
    print(f"# doctor exit={done.returncode} (1 = the report has criticals)")
    return done.returncode, json.loads(out.read_text(encoding="utf-8"))["validators"][0]


def main(argv: list[str]) -> int:
    base, head, node_bin, work, log_file = (
        Path(argv[0]),
        Path(argv[1]),
        argv[2],
        Path(argv[3]),
        argv[4],
    )
    print("EXPECT (declared before running):")
    for key, want in EXPECT.items():
        print(f"  {key[0]} {key[1]}: {want}")
    unexpected = 0
    reports = {}
    for data in ("v0", "v0r", "v0t"):
        for tree in (base, head):
            _rc, v = run(tree, node_bin, work, data, log_file)
            reports[(tree.name, data)] = v
            svc = v["services"]["validator"]
            got = dict(
                node_id=v["node_id"],
                status_unavailable="status_unavailable" in v["criticals"],
                not_in_registry=NOT_IN_REG in v["criticals"],
                member=v["validator_identity"]["member"],
                unit=svc["unit"],
                log_available=v["recent_logs"]["file"]["available"],
            )
            want = EXPECT[(tree.name, data)]
            bad = [k for k in want if got[k] != want[k]]
            unexpected += len(bad)
            print(
                f"DOCTOR {tree.name} {data} node_id={v['node_id']!r} member={got['member']} unit={svc['unit']!r} "
                f"service_state={svc['state']!r} log_file_available={got['log_available']} "
                f"{'ok' if not bad else 'UNEXPECTED ' + ','.join(bad)}"
            )
            print(f"  criticals={v['criticals']}")
            print(f"  warnings={v['warnings']}")
    same = {
        k: reports[("base", "v0")][k] == reports[("head", "v0")][k]
        for k in ("node_id", "criticals", "warnings", "services", "validator_identity")
    }
    print(f"CONTROL v0 base vs head equal fields: {same}")
    unexpected += sum(1 for ok in same.values() if not ok)
    print(f"E2E reports=6 unexpected={unexpected}")
    return 1 if unexpected else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
