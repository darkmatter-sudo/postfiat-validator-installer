#!/usr/bin/env python3
"""Expected-result matrix for postfiatorg/postfiatl1v2 PR #594 (testnet-config-bundle runbook setup).

Runs inside a throwaway --network none container with one revision's tree at /src (read-only) and
that revision's debug postfiat-node. Every case prints its full observed values and a graded
CASE line against the EXPECT table below, which is written before any recorded run.

Usage: matrix.py <rev-label: head|base> <tree> <node-binary> <scratch-dir>
Exit status: number of CASE lines whose result differs from EXPECT[<rev>] (0 = all as declared).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

TAGGED = ("genesis.json", "governance.json", "ledger.json", "blocks.json", "batch_archive.json",
          "mempool.json", "ordered_batches.json", "receipts.json", "shielded.json", "bridge.json")
UNTAGGED = ("faucet_account.json", "validator_registry.json", "validator_registry_genesis.json")
TAG_RE = re.compile(r"^pftmac1:[0-9a-f]{96}$")

# Declared expectations per revision. "observed" = recorded, not graded.
EXPECT = {
    "head": {
        "size-2": "pass", "size-12": "pass", "size-25": "pass",
        "runbook-v0": "pass", "runbook-v1": "pass",
        "trailer-lf": "stripped", "trailer-extra-newlines": "stripped", "trailer-blank-line-before": "stripped",
        "trailer-crlf": "kept", "trailer-uppercase": "kept", "trailer-95-hex": "kept",
        "trailer-not-last": "kept", "trailer-only-line": "kept", "trailer-none": "kept",
        "native-lf": "migrate-ok", "native-blank-line-before": "migrate-ok",
        "native-crlf": "refused", "native-uppercase": "refused",
        "tamper-manifest": "detected", "tamper-runbook": "accepted",
    },
    "base": {
        "size-2": "fail", "size-12": "fail", "size-25": "fail",
        "runbook-v0": "fail", "runbook-v1": "fail",
        "tamper-manifest": "detected",
    },
}
results: dict[str, str] = {}


def say(msg: str) -> None:
    print(msg, flush=True)


def case(name: str, got: str, detail: str = "") -> None:
    results[name] = got
    want = EXPECT[REV].get(name, "observed")
    grade = "ok" if want == "observed" or want == got else "UNEXPECTED"
    say(f"CASE {grade:10} {name:28} expected={want:10} got={got:10} {detail}".rstrip())


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(argv: list[str], **kw) -> subprocess.CompletedProcess:
    shown = ["<runbook block above>" if "\n" in str(a) else str(a) for a in argv]
    say("$ " + " ".join(shown))
    res = subprocess.run([str(a) for a in argv], capture_output=True, text=True, check=False, timeout=600, **kw)
    for stream in (res.stdout, res.stderr):
        lines = stream.strip().splitlines()
        if "usage:" in lines:  # the CLI prints its full usage text after an error line
            cut = lines.index("usage:")
            lines = lines[:cut] + [f"(usage text omitted, {len(lines) - cut} lines)"]
        for line in lines[:40]:
            say("  " + line)
        if len(lines) > 40:
            say(f"  ... ({len(lines) - 40} more lines)")
    say(f"# exit={res.returncode}")
    return res


def split_tag(raw: str) -> tuple[str, str | None]:
    """Python copy of crates/storage split_mac_trailer: (body, tag) or (raw, None)."""
    trimmed = raw.rstrip("\n\r")
    last = trimmed.splitlines()[-1] if trimmed else ""
    if not last.startswith("pftmac1:"):
        return raw, None
    return trimmed[: len(trimmed) - len(last)].rstrip("\n\r"), last[len("pftmac1:"):]


def bundle(count: int, work: Path, hosts: list[str] | None = None) -> tuple[Path, Path]:
    env = dict(os.environ, POSTFIAT_NODE_BIN=str(NODE), VALIDATORS=str(count), CHAIN_ID="postfiat-pr594-review",
               BASE_PORT="40000", RPC_BASE_PORT="41000", HOSTS=",".join(hosts or []),
               OUT_DIR=str(work / "bundles"), PRIVATE_OUT_DIR=str(work / "private"), TMPDIR=str(work),
               REMOTE_DATA_ROOT=str(work / "remote"), REMOTE_LOG_ROOT=str(work / "log"), BINARY_PATH=str(NODE))
    res = run([TREE / "scripts/testnet-config-bundle"], cwd=TREE, env=env)
    if res.returncode != 0:
        raise RuntimeError(f"generator exit {res.returncode}")
    out = dict(line.split("=", 1) for line in res.stdout.splitlines() if "=" in line)
    return Path(out["manifest"]), Path(out["local_private_material_dir"])


def size_case(count: int) -> None:
    work = SCRATCH / f"size-{count}"
    hosts = [f"10.20.{i // 200}.{i % 200 + 1}" for i in range(count)]
    manifest_path, private = bundle(count, work, hosts)
    bdir, src = manifest_path.parent, private / "source-node"
    manifest = json.loads(manifest_path.read_text())
    bad = []
    tagged_src = 0
    for name in TAGGED:
        sraw, braw = (src / name).read_bytes().decode(), (bdir / name).read_bytes().decode()
        sbody, stag = split_tag(sraw)
        tagged_src += stag is not None
        _, btag = split_tag(braw)
        if btag is not None:
            bad.append(f"{name}:bundle-still-tagged")
        elif braw != sbody + "\n":
            bad.append(f"{name}:body-differs")
    for name in UNTAGGED:
        if (src / name).read_bytes() != (bdir / name).read_bytes():
            bad.append(f"{name}:not-byte-identical")
    records = manifest["files"]
    on_disk = sorted(str(p.relative_to(bdir)) for p in bdir.rglob("*") if p.is_file() and p.name != "bundle.json")
    if sorted(r["path"] for r in records) != on_disk:
        bad.append("manifest-file-list")
    for r in records:
        p = bdir / r["path"]
        if sha(p) != r["sha256"] or p.stat().st_size != r["bytes"]:
            bad.append(f"{r['path']}:manifest-hash")
    say(f"size {count}: source tagged {tagged_src}/{len(TAGGED)}, bundle files {len(on_disk)}, "
        f"manifest records {len(records)}, genesis_hash {manifest['chain']['genesis_hash']}")
    for name in TAGGED + UNTAGGED:
        say(f"  sha256 source {sha(src / name)} bundle {sha(bdir / name)} {name}")
    case(f"size-{count}", "pass" if not bad else "fail", ",".join(bad[:6]) + (" ..." if len(bad) > 6 else ""))


def runbook_block(bdir: Path, k: int) -> str:
    section = (bdir / "runbook.md").read_text().split("## Per Validator Setup", 1)[1]
    block = section.split("```sh\n", 1)[1].split("```", 1)[0]
    return block.replace("validator-N", f"validator-{k}").replace("sudo ", "")


def status(data: Path) -> dict | None:
    res = run([NODE, "status", "--data-dir", data])
    return json.loads(res.stdout) if res.returncode == 0 else None


def operator_dir(bdir: Path, private: Path, k: int, dest: Path) -> Path:
    shutil.copytree(bdir, dest)
    shutil.copy(private / "validators" / f"validator-{k}" / "validator_keys.json", dest / "validator_keys.json")
    return dest


def runbook_case(bdir: Path, private: Path, manifest: dict, src_status: dict, k: int) -> None:
    work = bdir.parents[1]
    op = operator_dir(bdir, private, k, work / f"operator-{k}")
    block = runbook_block(bdir, k)
    say(f"runbook block for validator-{k} (sudo dropped, run with bash -e -o pipefail):")
    for line in block.strip().splitlines():
        say("  | " + line.replace(str(work), "$W"))
    res = run(["bash", "-e", "-o", "pipefail", "-c", block], cwd=op)
    data = work / "remote" / f"validator-{k}"
    st = status(data) if res.returncode == 0 else None
    ver = run([NODE, "verify-state", "--data-dir", data]) if st else None
    verified = bool(ver and ver.returncode == 0 and json.loads(ver.stdout).get("verified") is True)
    keys = ("node_id", "block_height", "state_root", "genesis_hash")
    if st:
        say(f"  validator-{k}: " + " ".join(f"{key}={st.get(key)}" for key in keys))
        say(f"  source     : " + " ".join(f"{key}={src_status.get(key)}" for key in keys))
    ok = (res.returncode == 0 and st is not None and verified and st["node_id"] == f"validator-{k}"
          and st["state_root"] == src_status["state_root"] and st["genesis_hash"] == src_status["genesis_hash"]
          and st["genesis_hash"] == manifest["chain"]["genesis_hash"])
    case(f"runbook-v{k}", "pass" if ok else "fail", f"block_exit={res.returncode} verified={verified}")


def copy_fn_script() -> str:
    """copy_public_artifact() exactly as the generator under test defines it."""
    text = (TREE / "scripts/testnet-config-bundle").read_text()
    m = re.search(r"^copy_public_artifact\(\) \{\n.*?^\}\n", text, re.S | re.M)
    return m.group(0)


def trailer_cases(bdir: Path, private: Path, k: int) -> None:
    work = SCRATCH / "trailer"
    work.mkdir()
    fn = copy_fn_script()
    say("copy_public_artifact() under test, sha256 " + hashlib.sha256(fn.encode()).hexdigest())
    src_raw = (private / "source-node" / "genesis.json").read_bytes().decode()
    body, tag = split_tag(src_raw)
    assert tag is not None and TAG_RE.match("pftmac1:" + tag), "source genesis.json is not canonically tagged"
    say(f"source genesis.json: {len(src_raw)} bytes, canonical tag line pftmac1:{tag[:12]}... (96 hex)")
    variants = {
        "trailer-lf": body + "\npftmac1:" + tag + "\n",
        "trailer-extra-newlines": body + "\npftmac1:" + tag + "\n\n\n",
        "trailer-blank-line-before": body + "\n\npftmac1:" + tag + "\n",
        "trailer-crlf": body + "\npftmac1:" + tag + "\r\n",
        "trailer-uppercase": body + "\npftmac1:" + tag.upper() + "\n",
        "trailer-95-hex": body + "\npftmac1:" + tag[:95] + "\n",
        "trailer-not-last": body + "\npftmac1:" + tag + "\n{}\n",
        "trailer-only-line": "pftmac1:" + tag + "\n",
        "trailer-none": body + "\n",
    }
    out = {}
    for name, raw in variants.items():
        s, d = work / f"{name}.in", work / f"{name}.out"
        s.write_bytes(raw.encode())
        res = subprocess.run(["bash", "-c", fn + 'copy_public_artifact "$1" "$2"', "-", s, d],
                             capture_output=True, text=True, check=False)
        # bytes, not read_text(): universal-newline reads would turn a CRLF tag line into LF
        got = d.read_bytes().decode() if d.exists() else ""
        out[name] = got
        kept = got == raw
        stripped = got == raw.rstrip("\n")[: raw.rstrip("\n").rfind("\n")] + "\n"
        result = "kept" if kept else "stripped" if stripped else "other"
        case(name, result, f"exit={res.returncode} in={len(raw)}B sha={sha(s)[:12]} out={len(got)}B sha={sha(d)[:12] if d.exists() else '-'}")
    # Native relevance: put the copied genesis.json into validator-k's runbook data dir before the migrate line.
    for name in ("trailer-lf", "trailer-blank-line-before", "trailer-crlf", "trailer-uppercase"):
        nwork = SCRATCH / f"native-{name}"
        op = operator_dir(bdir, private, k, nwork / "operator")
        (op / "genesis.json").write_bytes(out[name].encode())
        block = runbook_block(bdir, k).replace(str(bdir.parents[1] / "remote"), str(nwork / "remote")) \
            .replace(str(bdir.parents[1] / "log"), str(nwork / "log"))
        res = run(["bash", "-e", "-o", "pipefail", "-c", block], cwd=op)
        err = (res.stderr.strip().splitlines() or [""])[0][:160]
        native = "native-" + name.removeprefix("trailer-")
        case(native, "migrate-ok" if res.returncode == 0 else "refused", f"block_exit={res.returncode} {err}".replace(str(nwork), "$N"))


def tamper_cases(bdir: Path, private: Path, manifest: dict, src_status: dict, k: int) -> None:
    twork = SCRATCH / "tamper"
    op = operator_dir(bdir, private, k, twork / "operator")
    ledger = op / "ledger.json"
    raw = ledger.read_bytes().decode()
    m = re.search(r'"balance": ?(\d+)', raw)
    if m is None:
        case("tamper-manifest", "no-target", "no balance field in ledger.json")
        return
    new = str(int(m.group(1)) + 1)
    ledger.write_bytes((raw[: m.start(1)] + new + raw[m.end(1):]).encode())
    say(f"tamper: ledger.json first balance {m.group(1)} -> {new} in the operator copy")
    rec = {r["path"]: r for r in manifest["files"]}
    mism = [p for p, r in rec.items() if sha(op / p) != r["sha256"]]
    case("tamper-manifest", "detected" if mism == ["ledger.json"] else "missed" if not mism else "other",
         f"manifest sha256 mismatches={mism}")
    if REV != "head":
        return
    block = runbook_block(bdir, k).replace(str(bdir.parents[1] / "remote"), str(twork / "remote")) \
        .replace(str(bdir.parents[1] / "log"), str(twork / "log"))
    res = run(["bash", "-e", "-o", "pipefail", "-c", block], cwd=op)
    data = twork / "remote" / f"validator-{k}"
    st = status(data) if res.returncode == 0 else None
    ver = run([NODE, "verify-state", "--data-dir", data]) if st else None
    if st:
        say(f"  tampered validator-{k}: state_root={st.get('state_root')} (source {src_status.get('state_root')})")
    got = "refused" if res.returncode else "accepted"
    case("tamper-runbook", got, f"block_exit={res.returncode} verify_state_exit={ver.returncode if ver else '-'} "
         f"state_root_same={bool(st and st.get('state_root') == src_status.get('state_root'))}")


def main() -> int:
    say(f"# matrix.py rev={REV} tree={TREE} node sha256={sha(NODE)}")
    for count in (2, 12, 25):
        try:
            size_case(count)
        except Exception as exc:  # noqa: BLE001 - a crash is a graded failure, not an abort
            case(f"size-{count}", "fail", f"error: {exc}")
    work = SCRATCH / "rb"
    manifest_path, private = bundle(2, work)
    bdir = manifest_path.parent
    manifest = json.loads(manifest_path.read_text())
    src_status = status(private / "source-node") or {}
    for k in (0, 1):
        runbook_case(bdir, private, manifest, src_status, k)
    if REV == "head":
        trailer_cases(bdir, private, 1)
    tamper_cases(bdir, private, manifest, src_status, 1)
    unexpected = sorted(n for n, got in results.items() if EXPECT[REV].get(n, "observed") not in ("observed", got))
    missing = sorted(set(EXPECT[REV]) - set(results))
    say(f"MATRIX rev={REV} cases={len(results)} unexpected={len(unexpected)} missing={len(missing)} "
        f"{' '.join(unexpected + missing)}".rstrip())
    return len(unexpected) + len(missing)


if __name__ == "__main__":
    REV, TREE, NODE, SCRATCH = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
    sys.exit(main())
