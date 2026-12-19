#!/usr/bin/python3 -I
"""capture_push_ntfyaudit: stand-in for pft-push that records what a script pusher would send, and sends nothing.

Use: PFT_PUSH_BIN=/path/capture_push_ntfyaudit.py NTFYAUDIT_CAPTURE=FILE.jsonl <installed pusher script ...>

Every pusher in this repo reaches ntfy only through pft-push (quiet-alerts/pft-push.sh), and every one of them
takes the binary from PFT_PUSH_BIN (inventory_ntfyaudit.py lists the call sites). This shim parses the same
command line as pft-push (page / page --resolve / digest / deliver) and appends one capture record (format of
classify_ntfyaudit.py) per call to NTFYAUDIT_CAPTURE:
  {"sender": <--source, --key/--resolve key, or "deliver">, "mode": page|resolve|digest|deliver,
   "source": NTFYAUDIT_SOURCE or "-", "host": PFT_PUSH_HOST / HOST_LABEL / NTFYAUDIT_HOST or "local",
   "fields": {"title", "message", "priority", "tags"}}
It records the payload at the point it is handed to pft-push, i.e. before any hold/dedup: a page that pft-push
would hold back is still recorded, so the audit sees every payload a script can produce on that path.
`spool show|trim`, `status` and `version` print nothing and exit 0 (pft-digest calls spool show/trim).
Dry-run outputs: `capture_push_ntfyaudit.py dryrun --source NAME --mode digest|deliver < OUT` records the
`--dry-run` output of a digest sender (first line = title, the rest = message, as pft-digest / pft-authwatch /
pft-valwatch / pft-upstreamwatch print it) as one record, so their payloads are captured without writing any stamp.
No network, no ntfy env read, nothing written but the capture file.
Exit: 0 recorded, 2 usage error or NTFYAUDIT_CAPTURE unset (the caller sees a failed push, as with pft-push).
"""

import json
import os
import sys

VALUE_OPTS = {"--key", "--resolve", "--hold", "--priority", "--tags", "--env", "--source", "--until"}


def parse(argv):
    if not argv:
        raise ValueError("no command")
    cmd, rest = argv[0], argv[1:]
    if cmd in ("spool", "status", "version"):
        return None
    if cmd not in ("page", "digest", "deliver"):
        raise ValueError(f"unknown command {cmd}")
    opts, pos = {}, []
    while rest:
        a = rest.pop(0)
        if a in VALUE_OPTS:
            if not rest:
                raise ValueError(f"{a} needs a value")
            opts[a] = rest.pop(0)
        elif a.startswith("--"):
            raise ValueError(f"unknown option {a}")
        else:
            pos.append(a)
    if len(pos) != 2:
        raise ValueError(f"{cmd}: TITLE and MESSAGE are required ({len(pos)} positional args)")
    if cmd == "page":
        if ("--key" in opts) == ("--resolve" in opts):
            raise ValueError("page needs exactly one of --key / --resolve")
        mode = "resolve" if "--resolve" in opts else "page"
        sender = opts.get("--key") or opts["--resolve"]
        prio = opts.get("--priority", "high")
    elif cmd == "digest":
        if "--source" not in opts:
            raise ValueError("digest needs --source")
        mode, sender, prio = "digest", opts["--source"], "-"
    else:
        mode, sender, prio = "deliver", "deliver", opts.get("--priority", "low")
    return {
        "sender": sender,
        "mode": mode,
        "fields": {"title": pos[0], "message": pos[1], "priority": prio, "tags": opts.get("--tags", "")},
    }


def parse_dryrun(argv, text):
    opts = {}
    rest = list(argv)
    while rest:
        a = rest.pop(0)
        if a not in ("--source", "--mode") or not rest:
            raise ValueError(f"dryrun: bad argument {a}")
        opts[a] = rest.pop(0)
    if "--source" not in opts or opts.get("--mode") not in ("digest", "deliver"):
        raise ValueError("dryrun needs --source NAME and --mode digest|deliver")
    lines = text.splitlines()
    if not lines or not lines[0].strip():
        raise ValueError("dryrun: empty input (no title line)")
    prio = "-" if opts["--mode"] == "digest" else "low"
    sender = opts["--source"] if opts["--mode"] == "digest" else "deliver"
    return {
        "sender": sender,
        "mode": opts["--mode"],
        "fields": {"title": lines[0], "message": "\n".join(lines[1:]), "priority": prio, "tags": ""},
    }


def main(argv):
    try:
        if argv and argv[0] == "dryrun":
            rec = parse_dryrun(argv[1:], sys.stdin.read())
        else:
            rec = parse(list(argv))
    except ValueError as e:
        print(f"capture_push_ntfyaudit: {e}", file=sys.stderr)
        return 2
    if rec is None:
        return 0
    out = os.environ.get("NTFYAUDIT_CAPTURE", "")
    if not out:
        print("capture_push_ntfyaudit: NTFYAUDIT_CAPTURE is not set", file=sys.stderr)
        return 2
    env = os.environ
    rec["source"] = env.get("NTFYAUDIT_SOURCE", "-")
    rec["host"] = env.get("PFT_PUSH_HOST") or env.get("HOST_LABEL") or env.get("NTFYAUDIT_HOST") or "local"
    with open(out, "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")
    print(f"capture_push_ntfyaudit: recorded {rec['mode']} {rec['sender']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
