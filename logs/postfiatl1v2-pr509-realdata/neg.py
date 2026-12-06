"""Five negative controls on COPIES of the real full-history exports.

Usage: python3 neg.py <full-export-dir> <scratch-dir> <auditor-script>
Each case copies blocks.json, chain_tip.json and checkpoint-report.json into its own
directory, changes exactly one value, runs the auditor and expects exit 1 with the
listed code. The original files are hashed before and after.
"""
import hashlib, json, pathlib, shutil, subprocess, sys

src, scratch, auditor = map(pathlib.Path, sys.argv[1:4])
FILES = ("blocks.json", "chain_tip.json", "checkpoint-report.json")


def digest():
    return {f: hashlib.sha256((src / f).read_bytes()).hexdigest() for f in FILES}


def flip(h):  # change the last hex digit, keep the format valid
    return h[:-1] + ("0" if h[-1] != "0" else "1")


def parent(d):
    d["blocks.json"]["blocks"][5]["header"]["parent_hash"] = flip(d["blocks.json"]["blocks"][5]["header"]["parent_hash"])
    return "parent_mismatch"


def tip_root(d):
    d["chain_tip.json"]["state_root"] = flip(d["chain_tip.json"]["state_root"])
    return "tip_root_mismatch"


def report_hash(d):
    d["checkpoint-report.json"]["checkpoint_block_hash"] = flip(d["checkpoint-report.json"]["checkpoint_block_hash"])
    return "checkpoint_hash_mismatch"


def chain_id(d):
    d["checkpoint-report.json"]["chain_id"] = "pr509-devnet-other"
    return "identity_mismatch"


def continuity(d):
    del d["blocks.json"]["blocks"][5]   # drop height 6: heights jump 5 -> 7
    return "height_mismatch"


before = digest()
print("originals before:", json.dumps(before, sort_keys=True))
bad = 0
for case in (parent, tip_root, report_hash, chain_id, continuity):
    d = {f: json.loads((src / f).read_text()) for f in FILES}
    want = case(d)
    out = scratch / case.__name__
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    for f in FILES:
        (out / f).write_text(json.dumps(d[f], indent=2) + "\n")
    p = subprocess.run([sys.executable, str(auditor), "--history", str(out / "blocks.json"),
                        "--tip", str(out / "chain_tip.json"), "--checkpoint", str(out / "checkpoint-report.json")],
                       capture_output=True, text=True, timeout=120)
    code = json.loads(p.stdout).get("code") if p.stdout.strip() else None
    ok = p.returncode == 1 and code == want
    bad += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {case.__name__}: expected exit 1 {want}; got exit {p.returncode} {p.stdout.strip()}")
after = digest()
print("originals after: ", json.dumps(after, sort_keys=True))
print("originals unchanged:", before == after)
sys.exit(1 if bad or before != after else 0)
