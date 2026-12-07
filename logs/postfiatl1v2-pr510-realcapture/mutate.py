#!/usr/bin/env python3
"""Targeted mutations of REAL captures for the PR #510 review (task_59e3).

Each case writes a baseline/candidate pair under OUT/<case>/ (copies; the source
captures are hashed before and after and must not change), runs the PR head's
scripts/rpc-upgrade-audit on it and compares exit, diagnostic code and JSON Pointer
with the expectation. Prints one CASE line per case and a final MUTATE line.
Usage: mutate.py H1_CAPTURE H2_CAPTURE OUT AUDIT_CLI"""
import copy
import hashlib
import json
import pathlib
import subprocess
import sys

h1_path, h2_path, out, cli = sys.argv[1:5]
out = pathlib.Path(out)


def load(p):
    with open(p, encoding="utf-8") as f:
        return json.load(f)


def sha(p):
    return hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()


before = {p: sha(p) for p in (h1_path, h2_path)}
H1, H2 = load(h1_path), load(h2_path)


def probe(doc, method, pid):
    return doc["methods"][method][pid]["response"]


def m1(b, c):  # remove a required key of a single-object result
    del probe(c, "status", "status-empty")["result"]["block_height"]


def m2(b, c):  # retype a field inside an array row
    row = probe(c, "blocks", "blocks-1-3")["result"][0]["header"]
    row["height"] = str(row["height"])


def m3(b, c):  # change a stable error code
    probe(c, "tx", "tx-unknown")["error"]["code"] = "tx_not_found"


def m4(b, c):  # flip an error outcome to a success
    r = probe(c, "fastswap_status", "fastswap_status-empty")
    r.update(ok=True, result={}, error=None)


def m5(b, c):  # benign: additive field, reworded message, optional field absent
    probe(c, "server_info", "server_info-empty")["result"]["review_added_field"] = 1
    probe(c, "account", "account-empty")["error"]["message"] += " (reworded)"
    for blk in probe(c, "ledger", "ledger-latest")["result"]["blocks"]:
        blk["header"]["consensus_v2_commit"].pop("timeout_certificate", None)
        blk["header"]["consensus_v2_commit"]["proposal"].pop("timeout_certificate_id", None)


CASES = [
    ("M1-required-key-removed", "h1", m1, 1, "result_contract_changed",
     "/methods/status/status-empty/response/result/block_height"),
    ("M2-row-field-retyped", "h1", m2, 1, "result_contract_changed",
     "/methods/blocks/blocks-1-3/response/result/0/header/height"),
    ("M3-error-code-changed", "h1", m3, 1, "error_contract_changed",
     "/methods/tx/tx-unknown/response/error/code"),
    ("M4-error-became-success", "h1", m4, 1, "outcome_changed",
     "/methods/fastswap_status/fastswap_status-empty/response/ok"),
    ("M5-benign-additive", "h1", m5, 0, "compatible", ""),
]

fails = 0
for name, base_src, fn, want_rc, want_code, want_path in CASES:
    b = copy.deepcopy(H1 if base_src == "h1" else H2)
    c = copy.deepcopy(H2)
    fn(b, c)
    d = out / name
    d.mkdir(parents=True, exist_ok=True)
    for role, doc in (("baseline", b), ("candidate", c)):
        with open(d / f"{role}.json", "w", encoding="utf-8") as f:
            json.dump(doc, f, indent=1, sort_keys=True)
            f.write("\n")
    run = subprocess.run([sys.executable, cli, str(d / "baseline.json"), str(d / "candidate.json")],
                         capture_output=True, text=True, timeout=60)
    diag = json.loads(run.stdout) if run.stdout.strip() else {}
    ok = (run.returncode, diag.get("code"), diag.get("path")) == (want_rc, want_code, want_path)
    fails += not ok
    print(f"CASE {name} exit={run.returncode} code={diag.get('code')} path={diag.get('path')!r} "
          f"expected={want_rc}/{want_code}/{want_path!r} {'ok' if ok else 'MISMATCH'}")
    if run.stderr:
        print(f"# stderr: {run.stderr.strip()}")
after = {p: sha(p) for p in (h1_path, h2_path)}
src_ok = before == after
fails += not src_ok
print(f"# source captures unchanged (sha256 before == after): {src_ok}")
print(f"MUTATE cases={len(CASES)} fails={fails}")
sys.exit(1 if fails else 0)
