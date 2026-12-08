#!/usr/bin/env python3
"""Fake docker CLI for the rollbackgc tests, backed by STUB/state.json (a `docker inspect` array + volume list).

Allowed: ps -aq --no-trunc | inspect ID-or-NAME... | volume ls -q | exec C curl ... (prints server_info with
STUB/server_state) | rm NAME (exact name, no flags). Everything else is FORBIDDEN: logged and exit 99.
Every call is appended to STUB/calls. Fault hooks: STUB/rm-drops-volume (rm also deletes that volume name),
STUB/rm-rc (exit code for rm), STUB/flip-restart (inspect NAME reports restart policy always for that name).
"""

import json
import os
import sys

stub = os.environ["STUB"]
a = sys.argv[1:]
with open(os.path.join(stub, "calls"), "a", encoding="utf-8") as fh:
    fh.write(" ".join(a) + "\n")
with open(os.path.join(stub, "state.json"), encoding="utf-8") as fh:
    st = json.load(fh)


def save():
    with open(os.path.join(stub, "state.json"), "w", encoding="utf-8") as f:
        json.dump(st, f)


def read(name, default=""):
    p = os.path.join(stub, name)
    return open(p, encoding="utf-8").read().strip() if os.path.exists(p) else default


def find(key):
    for c in st["containers"]:
        if c["Id"] == key or c["Name"].lstrip("/") == key:
            return c
    return None


if a == ["ps", "-aq", "--no-trunc"]:
    print("\n".join(c["Id"] for c in st["containers"]))
elif a[:1] == ["inspect"] and len(a) > 1 and not any(x.startswith("-") for x in a[1:]):
    out = []
    for k in a[1:]:
        c = find(k)
        if c is None:
            print(f"Error: No such object: {k}", file=sys.stderr)
            print(json.dumps(out))
            sys.exit(1)
        c = json.loads(json.dumps(c))
        if read("flip-restart") == k:
            c["HostConfig"]["RestartPolicy"]["Name"] = "always"
        out.append(c)
    print(json.dumps(out))
elif a == ["volume", "ls", "-q"]:
    print("\n".join(st["volumes"]))
elif a[:1] == ["exec"] and len(a) > 2 and a[2] == "curl":
    print(json.dumps({"result": {"info": {"server_state": read("server_state", "full")}}}))
elif len(a) == 2 and a[0] == "rm" and not a[1].startswith("-"):
    c = find(a[1])
    rc = int(read("rm-rc", "0"))
    if c is None:
        print(f"Error: No such container: {a[1]}", file=sys.stderr)
        sys.exit(1)
    if rc:
        print("Error: simulated failure", file=sys.stderr)
        sys.exit(rc)
    st["containers"].remove(c)
    drop = read("rm-drops-volume")
    if drop in st["volumes"]:
        st["volumes"].remove(drop)
    save()
    print(a[1])
else:
    with open(os.path.join(stub, "calls"), "a", encoding="utf-8") as fh:
        fh.write("FORBIDDEN " + " ".join(a) + "\n")
    print("fake docker: FORBIDDEN call", file=sys.stderr)
    sys.exit(99)
