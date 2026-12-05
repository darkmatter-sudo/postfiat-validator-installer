#!/usr/bin/env python3
"""End-to-end check of postfiatl1v2 PR #532 (`postfiat-node top`) on a throwaway devnet.

Runs inside a throwaway rust:1.95.0-bookworm container started with --network none,
so every address is the container's own loopback. Python 3 stdlib only.

Usage: devnet_review.py BASE_BIN HEAD_BIN SPEC_MD WORKDIR

Stages (each prints its commands, exit codes and results):
  1. init a single-validator devnet (throwaway faucet + validator keys under WORKDIR)
  2. per revision: start that revision's rpc-serve on 127.0.0.1:27650, run
     `top --once --json` and `top --once --no-color` with 0 and 3 idle RPC clients,
     next to ground truth (rpc-serve VmRSS, top's own VmRSS, storage backend,
     established client sockets)
  3. base vs head snapshot diff (timings/ports excluded)
  4. head edge cases: unreachable RPC endpoint; snapshots while blocks are produced
  5. every snapshot validated against the postfiat-node-top-snapshot-v1 table in SPEC_MD
Exit 0 only if every CHECK line is ok.
"""

import json
import os
import re
import shlex
import socket
import subprocess
import sys
import threading
import time

PORT = 27650
DEAD_PORT = 27651
SCHEMA = "postfiat-node-top-snapshot-v1"
TOP_TIMEOUT_S = 60
TOP_OUT = "/tmp/top.out"
TOP_ERR = "/tmp/top.err"
# keys whose values change between two snapshots of the same node by design
VOLATILE = {
    "captured_at_unix",
    "rpc_endpoint",
    "disk_latency.rpc_read_p95_ms",
    "disk_latency.last_status_ms",
    "disk_latency.fs_free_bytes",
}

FAILS = []


def say(msg=""):
    print(msg, flush=True)


def check(name, ok, detail=""):
    say(
        f"CHECK {'ok  ' if ok else 'FAIL'} {name}" + (f" -- {detail}" if detail else "")
    )
    if not ok:
        FAILS.append(name)


def run(argv, show=400, env=None):
    say("$ " + " ".join(shlex.quote(a) for a in argv))
    p = subprocess.run(argv, check=False, capture_output=True, text=True, env=env)
    out = (p.stdout + p.stderr).strip()
    if show and out:
        say(out if len(out) <= show else out[:show] + f" ... [{len(out)} chars]")
    say(f"# exit={p.returncode}")
    return p


def vmrss_mib(pid):
    try:
        with open(f"/proc/{pid}/status") as fh:
            for line in fh:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) / 1024.0
    except OSError:
        return None
    return None


def established_to_port(port):
    """Client sockets connected to PORT, from /proc/net/tcp (state 01 = ESTABLISHED)."""
    n = 0
    with open("/proc/net/tcp") as fh:
        next(fh)
        for line in fh:
            f = line.split()
            rem_port = int(f[2].split(":")[1], 16)
            if f[3] == "01" and rem_port == port:
                n += 1
    return n


def spec_fields(spec_path):
    """Objects and fields of section 4.2.1 of validator-rpc-profiles-v1.md."""
    with open(spec_path) as fh:
        text = fh.read()
    sec = text.split("### 4.2.1 Snapshot (`postfiat-node-top-snapshot-v1`)", 1)[
        1
    ].split("\n### ", 1)[0]
    top = re.findall(r"`([a-z0-9_]+)`", sec.split("and one object per panel", 1)[0])
    objs = {}
    for m in re.finditer(r"^\| `([a-z0-9_]+)` \| (.+) \|$", sec, re.MULTILINE):
        objs[m.group(1)] = re.findall(r"`([a-z0-9_]+)`", m.group(2))
    # the warning item fields {code, severity, message} are inside the top list
    top = [k for k in top if k not in ("code", "severity", "message")]
    return top, objs


def validate(snap, top, objs):
    errs = []
    if snap.get("schema") != SCHEMA:
        errs.append(f"schema={snap.get('schema')!r}")
    want = set(top) | set(objs)
    got = set(snap)
    if want - got:
        errs.append(f"missing top-level {sorted(want - got)}")
    if got - want:
        errs.append(f"extra top-level {sorted(got - want)}")
    for obj, fields in objs.items():
        o = snap.get(obj)
        if not isinstance(o, dict):
            errs.append(f"{obj} not an object")
            continue
        if set(fields) - set(o):
            errs.append(f"{obj} missing {sorted(set(fields) - set(o))}")
        if set(o) - set(fields):
            errs.append(f"{obj} extra {sorted(set(o) - set(fields))}")
    if not isinstance(snap.get("warnings"), list):
        errs.append("warnings not a list")
    else:
        for w in snap["warnings"]:
            if set(w) != {"code", "severity", "message"}:
                errs.append(f"warning keys {sorted(w)}")
    return errs


def flatten(d, prefix=""):
    out = {}
    for k, v in d.items():
        key = f"{prefix}{k}"
        if isinstance(v, dict):
            out.update(flatten(v, key + "."))
        else:
            out[key] = v
    return out


RPC_METHODS = (
    "status",
    "server_info",
    "metrics",
    "private_readiness",
    "validators",
    "fastpay_recovery_committee",
)
REPLAY_PORT = 27652


def rpc_raw(method, port=PORT, timeout=10.0):
    """One request the way `top` sends it (one JSON line, then write shutdown); raw reply bytes."""
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.settimeout(timeout)
    req = {
        "version": "postfiat-local-rpc-v1",
        "id": f"top-{method}",
        "method": method,
        "params": {},
    }
    s.sendall((json.dumps(req) + "\n").encode())
    s.shutdown(socket.SHUT_WR)
    raw = b""
    while True:
        c = s.recv(65536)
        if not c:
            break
        raw += c
    s.close()
    return raw


class Replay:
    """Loopback server that replays captured rpc-serve replies; methods in `drop` get the
    connection closed without a reply (what `top` sees on a read timeout or a refused child)."""

    def __init__(self, captured, drop):
        self.captured, self.drop, self.seen = captured, set(drop), []
        self.srv = socket.socket()
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", REPLAY_PORT))
        self.srv.listen(16)
        self.stop_flag = False
        self.th = threading.Thread(target=self.loop, daemon=True)
        self.th.start()

    def loop(self):
        self.srv.settimeout(0.2)
        while not self.stop_flag:
            try:
                c, _ = self.srv.accept()
            except OSError:
                continue
            c.settimeout(5)
            buf = b""
            try:
                while b"\n" not in buf:
                    chunk = c.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                method = json.loads(buf.split(b"\n")[0])["method"]
                self.seen.append(method)
                if method not in self.drop and method in self.captured:
                    c.sendall(self.captured[method])
            except (OSError, ValueError, KeyError):
                pass
            finally:
                c.close()

    def stop(self):
        self.stop_flag = True
        self.th.join()
        self.srv.close()


class RpcServe:
    def __init__(self, binary, data_dir, workdir, tag):
        self.ready = os.path.join(workdir, f"ready-{tag}")
        if os.path.exists(self.ready):
            os.remove(self.ready)
        argv = [
            binary,
            "rpc-serve",
            "--unsafe-devnet-json-storage",
            "--data-dir",
            data_dir,
            "--port",
            str(PORT),
            "--bind-host",
            "127.0.0.1",
            "--ready-file",
            self.ready,
            # rpc-serve exits after --max-requests (default 100); each top run makes 6
            "--max-requests",
            "100000",
        ]
        say("$ " + " ".join(shlex.quote(a) for a in argv) + " &")
        # held open for the server lifetime, closed in stop()
        self.log = open(os.path.join(workdir, f"rpc-serve-{tag}.out"), "w")  # noqa: SIM115
        self.p = subprocess.Popen(argv, stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(100):
            if os.path.exists(self.ready):
                break
            time.sleep(0.1)
        say(
            f"# rpc-serve pid={self.p.pid} ready={'yes' if os.path.exists(self.ready) else 'NO'}"
        )

    def stop(self):
        self.p.terminate()
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
        self.log.close()
        say(f"# rpc-serve pid={self.p.pid} stopped rc={self.p.returncode}")


def top_once(binary, data_dir, mode, port=PORT):
    """Run `top --once` and sample its own VmRSS until it exits."""
    argv = [binary, "top", "--once", "--data-dir", data_dir, "--rpc-port", str(port)]
    argv.append("--json" if mode == "json" else "--no-color")
    say("$ " + " ".join(shlex.quote(a) for a in argv))
    # files, not pipes: the poll loop below does not drain output while top runs
    with open(TOP_OUT, "w+") as fo, open(TOP_ERR, "w+") as fe:
        p = subprocess.Popen(argv, stdout=fo, stderr=fe, stdin=subprocess.DEVNULL)
        peak, t0 = 0.0, time.time()
        while p.poll() is None:
            r = vmrss_mib(p.pid)
            if r:
                peak = max(peak, r)
            if time.time() - t0 > TOP_TIMEOUT_S:
                p.kill()
                p.wait()
                say(f"# killed after {TOP_TIMEOUT_S}s")
                break
            time.sleep(0.002)
        fo.seek(0)
        fe.seek(0)
        out, err = fo.read(), fe.read()
    say(
        f"# exit={p.returncode} top_vmrss_peak_mib={peak:.1f} stdout_bytes={len(out)} stderr_bytes={len(err)}"
    )
    return p.returncode, out, err, peak


def storage_backend(binary, data_dir):
    p = subprocess.run(
        [binary, "status", "--data-dir", data_dir],
        check=False,
        capture_output=True,
        text=True,
    )
    try:
        return json.loads(p.stdout)["storage"]["backend"]
    except (ValueError, KeyError):
        return None


def token(text, name):
    m = re.search(rf"\b{name}=(\S+)", text)
    return m.group(1) if m else None


def produce_block(binary, data_dir, priv, faucet, addr, height, log):
    steps = [
        [
            binary,
            "mempool-submit-transfer",
            "--data-dir",
            data_dir,
            "--key-file",
            faucet,
            "--to",
            addr,
            "--amount",
            "1",
        ],
        [
            binary,
            "mempool-batch",
            "--data-dir",
            data_dir,
            "--batch-file",
            f"{priv}/b{height}.json",
        ],
        [
            binary,
            "certify-batch",
            "--data-dir",
            data_dir,
            "--batch-kind",
            "transparent",
            "--batch-file",
            f"{priv}/b{height}.json",
            "--validator-key-dir",
            f"{priv}/keys",
            "--proposal-file",
            f"{priv}/prop{height}.json",
            "--vote-dir",
            f"{priv}/votes{height}",
            "--certificate-file",
            f"{priv}/cert{height}.json",
            "--height",
            str(height),
        ],
        [
            binary,
            "apply-batch",
            "--data-dir",
            data_dir,
            "--batch-file",
            f"{priv}/b{height}.json",
            "--certificate-file",
            f"{priv}/cert{height}.json",
        ],
    ]
    for argv in steps:
        t0 = time.time()
        p = subprocess.run(argv, check=False, capture_output=True, text=True)
        log.append((argv[1], height, t0, time.time(), p.returncode))
        if p.returncode != 0:
            return False
    return True


def main():
    base_bin, head_bin, spec, work = sys.argv[1:5]
    bins = {"base": base_bin, "head": head_bin}
    os.umask(0o077)
    data = os.path.join(work, "node0")
    priv = os.path.join(work, "private")
    os.makedirs(os.path.join(priv, "keys"), exist_ok=True)
    faucet = os.path.join(priv, "faucet.json")
    top_keys, objs = spec_fields(spec)
    say(f"# spec {spec}: top-level {top_keys}")
    for o, f in objs.items():
        say(f"# spec {o}: {f}")
    check("spec table parsed (6 panel objects)", len(objs) == 6, ",".join(objs))

    say("\n== 1. throwaway single-validator devnet (test keys only)")
    run(
        [
            head_bin,
            "init",
            "--data-dir",
            data,
            "--chain-id",
            "postfiat-local",
            "--node-id",
            "validator-0",
            "--faucet-key-output",
            faucet,
        ],
        show=0,
    )
    with open(faucet) as fh:
        addr = json.load(fh)["address"]
    with open(os.path.join(data, "validator_keys.json")) as fh:
        vk = json.load(fh)
    with open(os.path.join(priv, "keys", "validator-0.validator_keys.json"), "w") as fh:
        json.dump({"validators": [vk["validators"][0]]}, fh)
    say(f"# validators in genesis: {len(vk['validators'])}")
    blocks = []
    ok = produce_block(head_bin, data, priv, faucet, addr, 1, blocks)
    check(
        "devnet produced certified block 1",
        ok,
        f"steps={[(s, rc) for s, _, _, _, rc in blocks]}",
    )
    backend = storage_backend(head_bin, data)
    say(
        f"# ground truth: storage backend = {backend!r}; validator peers = 0 (single validator, --network none)"
    )

    say("\n== 2. top --once per revision, 0 and 3 idle RPC clients")
    snaps, rows = {}, []
    for rev, b in bins.items():
        srv = RpcServe(b, data, work, rev)
        time.sleep(0.5)
        # warm-up: on a cold debug build private_readiness can take longer than top's
        # 5 s default --timeout-ms; snapshots are compared only once it answers in time
        for i in range(10):
            t0 = time.time()
            try:
                raw = rpc_raw("private_readiness", timeout=5.0)
                say(
                    f"# warm-up {rev} private_readiness try={i} {time.time() - t0:.2f}s bytes={len(raw)}"
                )
                if time.time() - t0 < 2.0:
                    break
            except OSError as e:
                say(
                    f"# warm-up {rev} private_readiness try={i} {time.time() - t0:.2f}s {type(e).__name__}"
                )
        if rev == "head":
            captured = {m: rpc_raw(m) for m in RPC_METHODS}
            say(
                "# captured replies for the replay server: "
                + ", ".join(f"{m}={len(r)}B" for m, r in captured.items())
            )
        for clients in (0, 3):
            socks = []
            for _ in range(clients):
                s = socket.create_connection(("127.0.0.1", PORT))
                socks.append(s)
            time.sleep(0.3)
            idle = established_to_port(PORT)
            rss_srv = vmrss_mib(srv.p.pid)
            rc, out, err, peak = top_once(b, data, "json")
            snap = json.loads(out) if rc == 0 else {}
            rc2, text, _err2, peak2 = top_once(b, data, "text")
            snaps[(rev, clients)] = snap
            rss_srv_after = vmrss_mib(srv.p.pid)
            pv, dl = snap.get("peers_votes", {}), snap.get("disk_latency", {})
            row = {
                "rev": rev,
                "clients": clients,
                "client_sockets_before_top": idle,
                "connected_peers": pv.get("connected_peers"),
                "configured_peers": pv.get("configured_peers"),
                "rss_mib": dl.get("rss_mib"),
                "history_retention_mode": dl.get("history_retention_mode"),
                "text_peers": token(text, "peers"),
                "text_rss": token(text, "rss"),
                "rpc_serve_vmrss_mib": round(rss_srv, 1) if rss_srv else None,
                "rpc_serve_vmrss_after_mib": round(rss_srv_after, 1)
                if rss_srv_after
                else None,
                "top_json_vmrss_peak_mib": round(peak, 1),
                "top_text_vmrss_peak_mib": round(peak2, 1),
                "storage_backend": backend,
                "json_exit": rc,
                "text_exit": rc2,
            }
            rows.append(row)
            say("ROW " + json.dumps(row, sort_keys=True))
            say(f"SNAP {rev} clients={clients} " + json.dumps(snap, sort_keys=True))
            say("TEXT[3] " + next((l for l in text.splitlines() if "[3]" in l), "-"))
            say("TEXT[5] " + next((l for l in text.splitlines() if "[5]" in l), "-"))
            errs = validate(snap, top_keys, objs)
            check(
                f"{rev} clients={clients} JSON matches {SCHEMA} table",
                not errs,
                "; ".join(errs),
            )
            for s in socks:
                s.close()
        srv.stop()
        time.sleep(0.5)

    say("\n== 2b. expected results")
    for r in rows:
        tag = f"{r['rev']} clients={r['clients']}"
        if r["rev"] == "base":
            check(
                f"{tag}: base reports RPC clients as peers (connected_peers >= clients+1)",
                isinstance(r["connected_peers"], int)
                and r["connected_peers"] >= r["clients"] + 1,
                f"connected_peers={r['connected_peers']} real validator peers=0",
            )
            rss = r["rss_mib"]
            check(
                f"{tag}: base rss_mib is top's own RSS, not rpc-serve's",
                isinstance(rss, (int, float))
                and rss <= r["top_json_vmrss_peak_mib"] + 0.1
                and abs(rss - r["rpc_serve_vmrss_mib"]) > 1.0,
                f"rss_mib={rss} top_peak={r['top_json_vmrss_peak_mib']} rpc_serve={r['rpc_serve_vmrss_mib']}",
            )
            check(
                f"{tag}: base history_retention_mode is the storage backend",
                r["history_retention_mode"] == backend,
                f"{r['history_retention_mode']!r} vs backend {backend!r}",
            )
        else:
            check(
                f"{tag}: head connected_peers null, rss_mib null, history_retention_mode null",
                r["connected_peers"] is None
                and r["rss_mib"] is None
                and r["history_retention_mode"] is None,
                f"{r['connected_peers']}/{r['rss_mib']}/{r['history_retention_mode']}",
            )
            check(
                f"{tag}: head text peers=-/N and rss=-MiB",
                r["text_peers"] == f"-/{r['configured_peers']}"
                and r["text_rss"] == "-MiB",
                f"peers={r['text_peers']} rss={r['text_rss']}",
            )
    check(
        "all top runs exited 0",
        all(r["json_exit"] == 0 and r["text_exit"] == 0 for r in rows),
    )

    say(
        "\n== 3. base vs head snapshot diff (same devnet, clients=0; volatile keys excluded)"
    )
    for clients in (0, 3):
        fb, fh = flatten(snaps[("base", clients)]), flatten(snaps[("head", clients)])
        keys = sorted((set(fb) | set(fh)) - VOLATILE)
        diffs = [k for k in keys if fb.get(k, "<absent>") != fh.get(k, "<absent>")]
        say(f"# clients={clients}: excluded {sorted(VOLATILE)}")
        for k in diffs:
            say(
                f"DIFF clients={clients} {k}: base={fb.get(k, '<absent>')!r} head={fh.get(k, '<absent>')!r}"
            )
        expected = {
            "peers_votes.connected_peers",
            "disk_latency.rss_mib",
            "disk_latency.history_retention_mode",
        }
        check(
            f"clients={clients}: only the three PR fields differ",
            set(diffs) == expected,
            f"diffs={diffs}",
        )

    say(
        f"\n== 4a. RPC endpoint unreachable (nothing listens on 127.0.0.1:{DEAD_PORT}), head then base"
    )
    dead = {}
    for rev in ("head", "base"):
        for mode in ("json", "text"):
            rc, out, err, _ = top_once(bins[rev], data, mode, port=DEAD_PORT)
            lines = err.splitlines()
            say(
                f"# {rev} {mode}: stdout_bytes={len(out)} stderr_lines={len(lines)} stderr_first={lines[0] if lines else '<empty>'!r}"
                f" stderr_line2={lines[1] if len(lines) > 1 else '<none>'!r}"
            )
            dead[(rev, mode)] = (rc, out, err)
    for mode in ("json", "text"):
        rc, out, err = dead[("head", mode)]
        check(
            f"unreachable head {mode}: fails closed (exit != 0, nothing on stdout, connect error on stderr)",
            rc != 0 and not out.strip() and "Connection refused" in err.splitlines()[0],
            f"rc={rc}",
        )
        check(
            f"unreachable {mode}: head and base behave the same (exit code and stderr)",
            dead[("base", mode)][0] == rc and dead[("base", mode)][2] == err,
        )
    say("\n== 4b. head: snapshots while blocks are produced (heights 2..6)")
    srv = RpcServe(head_bin, data, work, "head-blocks")
    log, done = [], threading.Event()

    def producer():
        for h in range(2, 7):
            if not produce_block(head_bin, data, priv, faucet, addr, h, log):
                break
        done.set()

    th = threading.Thread(target=producer)
    th.start()
    shots = []
    while not done.is_set() or len(shots) < 3:
        t0 = time.time()
        rc, out, err, _ = top_once(head_bin, data, "json")
        t1 = time.time()
        snap = json.loads(out) if rc == 0 and out.strip() else None
        h = snap["height"]["finalized_height"] if snap else None
        busy = [f"{s}@{bh}" for s, bh, a, b, _ in log if a < t1 and b > t0]
        errs = validate(snap, top_keys, objs) if snap else ["no JSON"]
        nulls = (
            snap
            and snap["peers_votes"]["connected_peers"] is None
            and snap["disk_latency"]["rss_mib"] is None
            and snap["disk_latency"]["history_retention_mode"] is None
        )
        say(
            f"SHOT rc={rc} finalized_height={h} overlapped_steps={busy} schema_ok={not errs} three_null={bool(nulls)}"
        )
        shots.append((rc, h, busy, errs, nulls))
        if len(shots) > 40:
            break
        time.sleep(0.5)
    th.join()
    srv.stop()
    say(
        "# producer steps: "
        + ", ".join(f"{s}@{h} rc={rc} {b - a:.2f}s" for s, h, a, b, rc in log)
    )
    check(
        "producer made blocks 2..6",
        sum(1 for s, _, _, _, rc in log if s == "apply-batch" and rc == 0) == 5,
    )
    check(
        "every snapshot during production exited 0 and matches the schema table",
        all(rc == 0 and not errs for rc, _, _, errs, _ in shots),
        f"{len(shots)} snapshots",
    )
    check(
        "every snapshot during production keeps the three fields null",
        all(n for *_, n in shots),
    )
    check(
        "at least one snapshot overlapped a block step",
        any(b for _, _, b, _, _ in shots),
    )
    hs = [h for _, h, _, _, _ in shots if h is not None]
    check(
        "finalized_height never decreases and advances",
        hs == sorted(hs) and hs[-1] > hs[0],
        f"{hs}",
    )

    say(
        f"\n== 4c. private_readiness unavailable (replay server on 127.0.0.1:{REPLAY_PORT}; outside the PR's lines)"
    )
    panels = {}
    for drop in ((), ("private_readiness",)):
        rp = Replay(captured, drop)
        for rev in ("base", "head"):
            rc, out, err, _ = top_once(bins[rev], data, "json", port=REPLAY_PORT)
            snap = json.loads(out) if rc == 0 and out.strip() else {}
            sig = snap.get("signer")
            codes = sorted(w["code"] for w in snap.get("warnings", []))
            say(
                f"SIGNER drop={list(drop)} {rev} rc={rc} signer={json.dumps(sig, sort_keys=True)} warnings={codes}"
            )
            panels[(drop, rev)] = (sig, codes)
        rp.stop()
        say(f"# replay server saw methods: {sorted(set(rp.seen))}")
    full, gone = panels[((), "head")], panels[(("private_readiness",), "head")]
    check(
        "replay with every method: head signer panel matches the live devnet snapshot",
        full[0] == snaps[("head", 0)].get("signer"),
        json.dumps(full[0])[:200],
    )
    check(
        "readiness dropped: base and head identical (behaviour predates the PR)",
        panels[(("private_readiness",), "base")] == gone,
    )
    new_warnings = sorted(set(gone[1]) - set(full[1]))
    say(
        f"FINDING readiness dropped -> custody_reasons={gone[0]['custody_reasons']} "
        f"signer_mode={gone[0]['signer_mode']!r}, new warnings={new_warnings} "
        f"(with readiness: {len(full[0]['custody_reasons'])} reasons)"
    )

    say(f"\nRESULT {'PASS' if not FAILS else 'FAIL'} fails={len(FAILS)} {FAILS}")
    return 0 if not FAILS else 1


if __name__ == "__main__":
    sys.exit(main())
