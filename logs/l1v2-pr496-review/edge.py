#!/usr/bin/env python3
"""Edge cases for postfiatl1v2 PR #496 `rpc-catch-up --checkpoint-history`.

Throwaway local devnet only: a fresh `init` + 4 local blocks served by
`rpc-serve --unsafe-devnet-json-storage` on 127.0.0.1, every case on its own
copy of the genesis data dir inside a temp dir. Python stdlib only.
Prints one CASE line per case: expected vs actual, exit code, ledger and
checkpoint before/after. Exit 0 only if every case matched its expectation.
Usage: edge.py --node HEAD_BINARY [--base-node BASE_BINARY]
"""
import argparse
import fcntl
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path

CK = "ledger-history-checkpoint.json"
LOCK = "ledger-history-checkpoint.lock"
RESULTS = []


def run(binary, *args, timeout=120):
    cmd = [str(binary), *map(str, args)]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


def ok_json(binary, *args):
    rc, out, err = run(binary, *args)
    if rc:
        raise RuntimeError(f"{args[0]} rc={rc}: {err.strip()}")
    return json.loads(out)


def status(binary, d):
    s = ok_json(binary, "status", "--data-dir", d)
    return {k: s[k] for k in ("block_height", "block_tip_hash", "state_root")}


def ckpt(d):
    p = Path(d) / CK
    if p.is_dir():
        return "<directory>"
    if not p.exists():
        return None
    try:
        c = json.loads(p.read_text())
        if not isinstance(c, dict):
            return f"<json {type(c).__name__}>"
        return f"h={c.get('height')} hash={str(c.get('block_hash'))[:12]}"
    except ValueError:
        return "<unparseable>"


BANNER = "Direct state mutation commands require"  # debug-build notice printed by every command


def first_line(text):
    """The CLI prints `error: ...` and then the usage text; return the error line."""
    lines = [ln for ln in text.strip().splitlines() if ln.strip() and not ln.startswith(BANNER)]
    errs = [ln for ln in lines if ln.startswith("error")]
    return (errs or lines or [""])[0][:200]


class Devnet:
    def __init__(self, binary, root):
        self.bin, self.root = binary, root
        source, self.genesis = root / "source", root / "genesis"
        key = root / "faucet.json"
        ok_json(binary, "init", "--data-dir", source, "--chain-id", "postfiat-local",
                "--node-id", "validator-0", "--validators", 1, "--faucet-key-output", key)
        shutil.copytree(source, self.genesis)
        for h in range(1, 5):
            batch = root / f"batch-{h}.json"
            ok_json(binary, "batch-transfer", "--data-dir", source, "--key-file", key,
                    "--to", "pf" + "1" * 38, "--amount", h, "--batch-file", batch)
            ok_json(binary, "apply-batch", "--data-dir", source, "--batch-file", batch)
        self.source = source
        self.src_status = ok_json(binary, "status", "--data-dir", source)
        self.src_blocks = {b["header"]["height"]: b["header"] for b in
                           ok_json(binary, "blocks", "--data-dir", source, "--from-height", 1, "--limit", 4)}
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        ready = root / "ready.json"
        self.server = subprocess.Popen(
            [str(binary), "rpc-serve", "--unsafe-devnet-json-storage", "--data-dir", str(source),
             "--port", str(self.port), "--ready-file", str(ready),
             "--max-requests", "100000"],  # default 100 accepted connections, then exit
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 30
        while not ready.exists():
            if self.server.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("rpc-serve did not start")
            time.sleep(0.05)

    def fresh(self, name):
        d = self.root / name
        shutil.copytree(self.genesis, d)
        return d

    def catch_up_args(self, d, *extra, command="rpc-catch-up"):
        return (command, "--data-dir", d, "--source-host", "127.0.0.1",
                "--source-rpc-port", self.port, *extra)

    def catch_up(self, d, *extra, binary=None, command="rpc-catch-up"):
        return run(binary or self.bin, *self.catch_up_args(d, *extra, command=command))

    def at_height(self, name, height):
        """Fresh copy caught up to `height` with the checkpoint enabled."""
        d = self.fresh(name)
        if height:
            rc, _, err = self.catch_up(d, "--checkpoint-history", "--max-blocks", height)
            if rc:
                raise RuntimeError(f"setup {name}: {err.strip()}")
        return d


def record(name, expect_fail, expect_text, rc, err, before, after, ck_before, ck_after,
           expect_unchanged=True, note=""):
    failed = rc != 0
    match = failed == expect_fail
    if expect_text:
        match = match and expect_text in err
    if expect_unchanged:
        match = match and before == after
    RESULTS.append(match)
    exp = f"{'refuse' if expect_fail else 'accept'}" + (f" '{expect_text}'" if expect_text else "")
    print(f"CASE {'MATCH' if match else 'DIFF '} {name}")
    print(f"     expected: {exp}{', ledger unchanged' if expect_unchanged else ''}")
    print(f"     actual:   exit={rc} stderr_last={first_line(err)!r}")
    print(f"     ledger:   h{before['block_height']} -> h{after['block_height']}"
          f" root_same={before['state_root'] == after['state_root']}")
    print(f"     cursor:   {ck_before} -> {ck_after}")
    if note:
        print(f"     note:     {note}")


def case(net, name, d, mutate, expect_fail, expect_text, extra=("--checkpoint-history",),
         expect_unchanged=True, note="", command="rpc-catch-up", binary=None):
    if mutate:
        mutate(d)
    before, ck_before = status(net.bin, d), ckpt(d)
    rc, _, err = net.catch_up(d, *extra, command=command, binary=binary)
    record(name, expect_fail, expect_text, rc, err, before, status(net.bin, d), ck_before, ckpt(d),
           expect_unchanged, note)
    return d


def edit(**fields):
    def apply(d):
        p = Path(d) / CK
        c = json.loads(p.read_text())
        for k, v in fields.items():
            if v is None:
                c.pop(k, None)
            else:
                c[k] = v
        p.write_text(json.dumps(c))
    return apply


def raw(text):
    def apply(d):
        (Path(d) / CK).write_text(text)
    return apply


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--node", type=Path, required=True)
    ap.add_argument("--base-node", type=Path)
    a = ap.parse_args()
    print(f"# uid={os.getuid()} node={a.node} base={a.base_node}")
    with tempfile.TemporaryDirectory() as tmp:
        net = Devnet(a.node.resolve(), Path(tmp))
        h = net.src_blocks
        print(f"# devnet source: height={net.src_status['block_height']} chain_id={net.src_status['chain_id']}"
              f" protocol_version={net.src_status['protocol_version']} port={net.port}")
        try:
            print("== a. concurrent cursor writers")
            d = net.at_height("lock-held", 0)
            with open(d / LOCK, "a") as holder:
                fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
                case(net, "a1 lock held by another process (flock), --checkpoint-history", d, None,
                     True, "locking history checkpoint")
                case(net, "a2 lock held, plain rpc-catch-up (no flag) on the same data dir", d, None,
                     False, "", extra=(), expect_unchanged=False,
                     note="plain catch-up does not take the cursor lock (by design: lock is per cursor file)")
            case(net, "a3 after a2: lock released, --checkpoint-history again", d, None, False, "",
                 note="no cursor existed; reconcile saves the local tip without a boundary check")
            d = net.at_height("race", 0)
            procs = [subprocess.Popen([str(net.bin), *map(str, net.catch_up_args(d, "--checkpoint-history"))],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                     for _ in range(2)]
            outs = [p.communicate(timeout=120) for p in procs]
            rcs = [p.returncode for p in procs]
            st = status(net.bin, d)
            c = json.loads((d / CK).read_text())
            lock_errs = sum("locking history checkpoint" in e for _, e in outs)
            good = (0 in rcs and st["block_height"] == 4 and c["height"] == 4
                    and c["block_hash"] == st["block_tip_hash"] and c["state_root"] == st["state_root"]
                    and all(rc == 0 or "locking history checkpoint" in e or "store" in e.lower()
                            for rc, (_, e) in zip(rcs, outs)))
            RESULTS.append(good)
            print(f"CASE {'MATCH' if good else 'DIFF '} a4 two --checkpoint-history processes started together")
            print("     expected: at least one exit 0; any loser refused with a lock error; final cursor == tip h4")
            print(f"     actual:   exits={rcs} lock_errors={lock_errs} stderr_last={[first_line(e) for _, e in outs]}")
            print(f"     final:    ledger h{st['block_height']} cursor h{c['height']}"
                  f" cursor_matches_tip={c['block_hash'] == st['block_tip_hash'] and c['state_root'] == st['state_root']}")

            print("== b. wrong chain / genesis / protocol / schema metadata (local h2)")
            for name, fields in (("b1 chain_id", dict(chain_id="postfiat-other")),
                                 ("b2 genesis_hash", dict(genesis_hash="00" * 48)),
                                 ("b3 protocol_version +1", dict(protocol_version=net.src_status["protocol_version"] + 1)),
                                 ("b4 schema v2", dict(schema="postfiat-ledger-history-checkpoint-v2"))):
                case(net, f"{name} differs", net.at_height(f"b-{name.split()[0]}", 2), edit(**fields),
                     True, "domain or height mismatch")

            print("== c. malformed checkpoints (local h2)")
            for name, mut in (("c1 not JSON", raw("{not json")),
                              ("c2 empty file", raw("")),
                              ("c3 missing state_root", edit(state_root=None)),
                              ("c4 height as string", edit(height="2")),
                              ("c5 negative height", edit(height=-1)),
                              ("c6 JSON array", raw("[]"))):
                case(net, name, net.at_height(f"c-{name.split()[0]}", 2), mut, True, "invalid history checkpoint")
            case(net, "c7 unknown extra field", net.at_height("c-c7", 2), edit(extra_field="x"), False, "",
                 expect_unchanged=False, note="serde ignores unknown fields (no deny_unknown_fields)")
            case(net, "c8 checkpoint path is a directory",
                 net.at_height("c-c8", 2), lambda d: ((d / CK).unlink(), (d / CK).mkdir()),
                 True, "reading history checkpoint")

            print("== d. height beyond the local / source tip")
            case(net, "d1 cursor = real h3 while local is h2 (ahead of local, within source)",
                 net.at_height("d1", 2), edit(height=3, block_hash=h[3]["block_hash"], state_root=h[3]["state_root"]),
                 True, "domain or height mismatch")
            case(net, "d2 cursor h99 (beyond source tip h4)", net.at_height("d2", 2), edit(height=99),
                 True, "domain or height mismatch")
            case(net, "d3 cursor h0", net.at_height("d3", 2), edit(height=0), True, "domain or height mismatch")
            case(net, "d4 cursor h99 on a fully synced dir (local = source = h4)", net.at_height("d4", 4),
                 edit(height=99), True, "domain or height mismatch")

            print("== e. block-hash / root mismatch (local h2)")
            case(net, "e1 equal height, wrong block_hash", net.at_height("e1", 2), edit(block_hash="ab" * 48),
                 True, "differs from local tip")
            case(net, "e2 stale cursor h1 with wrong block_hash", net.at_height("e2", 2),
                 edit(height=1, block_hash="ab" * 48, state_root=h[1]["state_root"]),
                 True, "differs from retained local history")
            case(net, "e3 stale cursor h1 with wrong state_root", net.at_height("e3", 2),
                 edit(height=1, block_hash=h[1]["block_hash"], state_root="cd" * 48),
                 True, "differs from retained local history")
            case(net, "e4 control: stale but correct cursor h1 fast-forwards", net.at_height("e4", 2),
                 edit(height=1, block_hash=h[1]["block_hash"], state_root=h[1]["state_root"]),
                 False, "", expect_unchanged=False)

            print("== f. read-only cursor storage")
            if os.getuid() == 0:
                print("# f skipped: running as root, permission bits are not enforced")
            else:
                d = net.at_height("f1", 2)
                (d / LOCK).unlink()
                os.chmod(d, 0o555)
                try:
                    case(net, "f1 data dir read-only, no lock file yet", d, None, True,
                         "opening history checkpoint lock")
                finally:
                    os.chmod(d, 0o755)
                d = net.at_height("f2", 2)
                os.chmod(d / LOCK, 0o444)
                case(net, "f2 lock file read-only (dir writable)", d, None, True,
                     "opening history checkpoint lock")
                d = net.at_height("f3", 2)
                os.chmod(d / CK, 0o444)
                case(net, "f3 cursor file read-only (dir writable)", d, None, False, "", expect_unchanged=False,
                     note="atomic_write replaces the file by rename, so file mode does not block it")
                print(f"     f3 cursor mode after: {oct((d / CK).stat().st_mode & 0o777)}")

            print("== g. flag combinations")
            case(net, "g1 --checkpoint-history --follow", net.at_height("g1", 2), None, True,
                 "requires full-audit rpc-catch-up", extra=("--checkpoint-history", "--follow"))
            case(net, "g2 rpc-catch-up-certified-delta --checkpoint-history", net.at_height("g2", 2), None, True,
                 "requires full-audit rpc-catch-up", command="rpc-catch-up-certified-delta",
                 extra=("--checkpoint-history", "--expected-height", 4, "--expected-block-hash",
                        h[4]["block_hash"], "--expected-state-root", h[4]["state_root"]))
            if a.base_node:
                print("== base binary: flag absent on base (informational, not counted)")
                d = net.fresh("base-flag")
                before = status(net.bin, d)
                rc, _, err = net.catch_up(d, "--checkpoint-history", binary=a.base_node.resolve())
                after = status(net.bin, d)
                print(f"INFO base rpc-catch-up --checkpoint-history: exit={rc} stderr_last={first_line(err)!r}"
                      f" ledger h{before['block_height']} -> h{after['block_height']} cursor={ckpt(d)}")
        finally:
            net.server.terminate()
            net.server.wait(timeout=30)
    n_ok = sum(RESULTS)
    print(f"RESULT edge cases: {n_ok}/{len(RESULTS)} matched expectation, {len(RESULTS) - n_ok} differed")
    return 0 if n_ok == len(RESULTS) else 1


if __name__ == "__main__":
    raise SystemExit(main())
