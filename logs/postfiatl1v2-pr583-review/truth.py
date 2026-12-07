#!/usr/bin/env python3
"""Ground truth for one data dir (PR #583 review, task_3fd9).

usage: truth.py NODE DATADIR OUT.json

Three independent views of the last committed block:
  rpc    `NODE rpc --data-dir D --method blocks --limit 512`, last element
  status `NODE status --data-dir D` block_height / block_tip_hash
  files  blocks.json (trailing `pftmac1:` line removed) merged with
         blocks.append.jsonl (`record` of each MAC-chained line) by height,
         read with plain Python (no MAC check: the node's views do that)
Prints one TRUTH line per view and writes all of them (plus every block's
height -> hash/certificate/votes from rpc) to OUT.json.
"""

import json
import subprocess
import sys
from pathlib import Path


def summary(block):
    h = block["header"]
    cert = h.get("certificate") or {}
    return {
        "height": h["height"],
        "block_hash": h["block_hash"],
        "certificate_id": h.get("certificate_id"),
        "votes": len(cert.get("votes") or []),
    }


def node(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=120, check=False)
    try:
        return p.returncode, json.loads(p.stdout)
    except json.JSONDecodeError:
        return p.returncode, None


def main():
    nodebin, d, out = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    t = {"data_dir": str(d)}
    rc, reply = node(
        [nodebin, "rpc", "--data-dir", str(d), "--method", "blocks", "--limit", "512"]
    )
    if (
        rc == 0
        and reply
        and reply.get("ok") is True
        and isinstance(reply.get("result"), list)
    ):
        blocks = [summary(b) for b in reply["result"]]
        t["rpc"] = blocks[-1] if blocks else {"height": 0, "block_hash": "genesis"}
        t["rpc_blocks"] = {str(b["height"]): b for b in blocks}
    else:
        msg = (reply or {}).get("error") or {}
        t["rpc"] = {
            "error": f"rc={rc} {msg.get('message', 'no JSON reply') if isinstance(msg, dict) else msg}"
        }
    rc, st = node([nodebin, "status", "--data-dir", str(d)])
    t["status"] = (
        {"height": st.get("block_height"), "block_hash": st.get("block_tip_hash")}
        if rc == 0 and st
        else {"error": f"rc={rc}"}
    )
    files = {}
    bj = d / "blocks.json"
    if bj.is_file():
        text = bj.read_text(encoding="utf-8")
        lines = text.rstrip("\n").split("\n")
        tagged = lines[-1].startswith("pftmac1:")
        if tagged:
            lines = lines[:-1]
        for b in json.loads("\n".join(lines))["blocks"]:
            files[b["header"]["height"]] = summary(b)
        t["files_blocks_json"] = {"tagged": tagged, "count": len(files)}
    ap = d / "blocks.append.jsonl"
    n_append = 0
    if ap.is_file():
        for line in ap.read_text(encoding="utf-8").splitlines():
            if line.strip():
                rec = json.loads(line)
                # each line is a MAC-chained envelope {pftmac, chain, record, mac}
                b = summary(rec.get("record", rec))
                files[b["height"]] = b
                n_append += 1
    t["files_append"] = {"present": ap.is_file(), "count": n_append}
    t["files"] = files[max(files)] if files else {"height": 0, "block_hash": "genesis"}
    out.write_text(json.dumps(t, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    for k in ("rpc", "status", "files"):
        print(f"TRUTH {d} {k}: {json.dumps(t[k], sort_keys=True)}")
    print(
        f"TRUTH {d} file layout: blocks.json={json.dumps(t.get('files_blocks_json'))} "
        f"blocks.append.jsonl={json.dumps(t['files_append'])}"
    )


if __name__ == "__main__":
    main()
