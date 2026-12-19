#!/usr/bin/python3 -I
"""redgreen: every ntfyaudit class through the REAL send paths at the base commit (red) and the fix commit (green).

Usage: redgreen.py --repo DIR --base SHA --fix SHA --scratch DIR

Both commits are extracted with `git archive` into SCRATCH (it must allow exec: pft-push runs the redactor as a
program). Inputs are synthetic and harmless: TEST-NET/documentation addresses, a dummy context (host name
val-test-01, login user opsuser) and a dummy topic; nothing is sent anywhere but a local sink.
  pft-push  `quiet-alerts/pft-push.sh page --key K --priority high TITLE MESSAGE` with NTFY_OUTBOX (the script's own
            drill mode: the line it would POST is appended to a file) and a scratch state dir; the payload text is in
            both TITLE and MESSAGE. The env file names the dummy topic, which counts as a secret (class token).
  bridge    `alerts/ntfy_bridge.py` as a process with NTFY_URL = a local HTTP sink + the dummy topic; one Alertmanager
            webhook per case (alertname PFTDrill<n>, severity critical, host validator|sentry, page yes, summary
            "<role> <payload text>"); the sink records the Title/Priority headers and the body it receives.
Per case and path: RED = at base the received text holds the class (redact_ntfyaudit.detect with the dummy context +
topic); GREEN = at the fix no finding remains, `<redacted:CLASS>` stands in its place, and the fields an operator acts
on are unchanged: bridge title "[FIRING] <alertname>", priority high (severity critical), body starting with the role;
pft-push title prefix "[DRILL] postfiat-monitor <role>:" and priority high. A clean control (a real-looking
PFTNodeNotFull summary) must arrive byte-identical at base and fix.
Output: one CASE line per case, path and commit, then RESULT fails=N. Exit 0 if every check passed, 1 otherwise,
2 on a setup error.
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

TOPIC = "pftdrill-topic-q7w3"
CTX = {"hostnames": ["val-test-01", "val-test-01.example.net"], "usernames": ["opsuser"], "secrets": []}
HEX64 = "3f" * 32
CASES = [  # (class, role, payload text)
    ("ipv4-public", "validator", "peer 203.0.113.9 dropped"),
    ("ipv6-public", "sentry", "peer 2001:db8::7 dropped"),
    ("hostname", "validator", "val-test-01 not full"),
    ("username", "sentry", "ssh login by opsuser"),
    ("home-path", "validator", "backup written to /home/opsuser/db.tar"),  # pubscan:allow=home-path (synthetic fixture)
    ("version-advisory", "sentry", "openssl 3.0.2-0ubuntu1.10 affected by USN-6457-1"),
    ("container-id", "validator", f"container {HEX64} restarted"),
    ("token", "sentry", "env NTFY_TOKEN=tk_abcdefghijklmnopqrstuvwxyz12 leaked"),
    ("token", "validator", f"push to ntfy.sh/{TOPIC} failed"),
]
CONTROL = ("validator", "postfiatd on validator not full for 30m (server_state=syncing)")

FAILS = 0


def check(ok, line):
    global FAILS
    if not ok:
        FAILS += 1
    print(("CHECK ok   " if ok else "CHECK FAIL ") + line, flush=True)


def extract(repo, sha, dest):
    dest.mkdir(parents=True)
    a = subprocess.run(["git", "-C", repo, "archive", sha], capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", str(dest)], input=a.stdout, check=True)


def classes(rd, text):
    ctx = {k: list(v) for k, v in CTX.items()}
    ctx["secrets"] = [TOPIC]
    return sorted({c for c, _, _ in rd.detect(text, ctx)})


def push_case(tree, work, n, role, text):
    """-> (priority, title, message) as pft-push would POST it."""
    env = work / "ntfy.env"
    env.write_text(f"NTFY_SERVER=https://ntfy.invalid\nNTFY_TOPIC={TOPIC}\n")
    outbox = work / f"outbox-{n}"
    e = {k: v for k, v in os.environ.items() if not k.startswith(("NTFY", "PFT_"))}
    e.update(
        PFT_PUSH_ENV=str(env),
        PFT_PUSH_STATE=str(work / "state"),
        NTFY_OUTBOX=str(outbox),
        NTFYAUDIT_CONTEXT=str(work / "ctx.json"),
        PFT_PUSH_HOST=role,
    )
    title = f"[DRILL] postfiat-monitor {role}: {text}"
    p = subprocess.run(
        [
            "bash",
            str(tree / "quiet-alerts/pft-push.sh"),
            "page",
            "--key",
            f"drill{n}",
            "--priority",
            "high",
            title,
            f"{role}: {text}",
        ],
        env=e,
        capture_output=True,
        text=True,
        check=False,
    )
    if p.returncode != 0 or not outbox.exists():
        return None, f"rc={p.returncode} {p.stderr.strip()[:200]}"
    prio, t, m = outbox.read_text().rstrip("\n").split("\t", 2)
    return (prio, t, m), ""


class Sink:
    def __init__(self):
        self.got = []
        sink = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
                sink.got.append((self.path, self.headers.get("Title"), self.headers.get("Priority"), body))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *a):
                pass

        self.srv = HTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def bridge_cases(tree, work, cases):
    """-> list of (title, priority, body) per case, in order, as the bridge POSTed them to ntfy."""
    sink = Sink()
    port = free_port()
    e = {k: v for k, v in os.environ.items() if not k.startswith(("NTFY", "BRIDGE", "PAGE_ONLY"))}
    e.update(
        NTFY_URL=f"http://127.0.0.1:{sink.port}/{TOPIC}",
        BRIDGE_PORT=str(port),
        NTFYAUDIT_CONTEXT=str(work / "ctx.json"),
    )
    with open(work / "bridge.log", "w") as log:
        proc = subprocess.Popen(
            [sys.executable, "-I", str(tree / "alerts/ntfy_bridge.py")], env=e, stdout=log, stderr=log
        )
    try:
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.05)
        out = []
        for n, (role, text) in enumerate(cases):
            alert = {
                "status": "firing",
                "labels": {"alertname": f"PFTDrill{n}", "severity": "critical", "host": role, "page": "yes"},
                "annotations": {"summary": f"{role} {text}"},
                "startsAt": "2026-12-19T00:00:00Z",
            }
            before = len(sink.got)
            req = urllib.request.Request(
                f"http://127.0.0.1:{port}/", data=json.dumps({"alerts": [alert]}).encode(), method="POST"
            )
            urllib.request.urlopen(req, timeout=10).close()
            for _ in range(100):
                if len(sink.got) > before:
                    break
                time.sleep(0.02)
            out.append(sink.got[before][1:] if len(sink.got) > before else None)
        return out
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def main(argv):
    args = dict(zip(argv[::2], argv[1::2]))
    try:
        repo, base, fix, scratch = args["--repo"], args["--base"], args["--fix"], Path(args["--scratch"])
    except KeyError:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    import redact_ntfyaudit as rd  # the detector of the checkout running the drill; same at base and fix

    scratch.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="redgreen.", dir=scratch))
    results = {}
    for label, sha in (("base", base), ("fix", fix)):
        tree = root / label
        extract(repo, sha, tree)
        work = root / f"work-{label}"
        work.mkdir()
        (work / "ctx.json").write_text(json.dumps(CTX))
        has_redactor = (tree / "ntfyaudit/redact_ntfyaudit.py").exists()
        print(f"TREE {label} {sha} redactor={'yes' if has_redactor else 'no'}", flush=True)
        push = [push_case(tree, work, n, role, text) for n, (_, role, text) in enumerate(CASES)]
        push.append(push_case(tree, work, len(CASES), *CONTROL))
        brg = bridge_cases(tree, work, [(r, t) for _, r, t in CASES] + [CONTROL])
        results[label] = (push, brg)

    for label in ("base", "fix"):
        push, brg = results[label]
        for n, (cls, role, text) in enumerate(CASES):
            tag = f"case={n} class={cls} role={role}"
            p, err = push[n]
            if p is None:
                check(False, f"{label} pft-push {tag}: no outbox line ({err})")
            else:
                prio, title, msg = p
                found = classes(rd, title + "\n" + msg)
                if label == "base":
                    check(cls in found, f"RED   pft-push {tag}: received text holds {found}")
                else:
                    check(not found, f"GREEN pft-push {tag}: findings after fix {found}")
                    check(
                        f"<redacted:{cls}>" in title and f"<redacted:{cls}>" in msg,
                        f"GREEN pft-push {tag}: <redacted:{cls}> in title and message",
                    )
                    check(
                        prio == "high" and title.startswith(f"[DRILL] postfiat-monitor {role}:"),
                        f"KEEP  pft-push {tag}: priority={prio} title prefix kept",
                    )
                    print(f"SAMPLE pft-push {tag} title={title!r}", flush=True)
            b = brg[n]
            if b is None:
                check(False, f"{label} bridge {tag}: nothing reached the sink")
                continue
            title, prio, body = b
            found = classes(rd, title + "\n" + body)
            if label == "base":
                check(cls in found, f"RED   bridge {tag}: received text holds {found}")
            else:
                check(not found, f"GREEN bridge {tag}: findings after fix {found}")
                check(f"<redacted:{cls}>" in body, f"GREEN bridge {tag}: <redacted:{cls}> in body")
                check(
                    title == f"[FIRING] PFTDrill{n}" and prio == "high" and body.startswith(f"{role} "),
                    f"KEEP  bridge {tag}: title={title!r} priority={prio} body starts with role",
                )
                print(f"SAMPLE bridge {tag} body={body!r}", flush=True)
    n = len(CASES)
    bp, bb = results["base"][0][n], results["base"][1][n]
    fp, fb = results["fix"][0][n], results["fix"][1][n]
    check(bp[0] is not None and bp[0] == fp[0], f"KEEP  pft-push control identical at base and fix: {fp[0]!r}")
    check(bb is not None and bb == fb, f"KEEP  bridge control identical at base and fix: {fb!r}")
    print(f"RESULT cases={len(CASES)} paths=2 fails={FAILS}", flush=True)
    return 0 if FAILS == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
