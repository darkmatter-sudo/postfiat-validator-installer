#!/usr/bin/env python3
"""Capture a redacted netwatch fixture folder from the live host (read-only; run as root).

Usage: sudo python3 -I capture_fixture.py OUTDIR CONTAINER[,CONTAINER...]
Writes OUTDIR/host/{snmp,netstat,sockstat,dev}, OUTDIR/tcp_mem and, per running container, OUTDIR/<fakepid>/...
plus containers.json, netns.json and cgroup.json in the shape netwatch.Fixture reads. Redaction: container ids are
replaced by sha256("netwatch-fixture-" + name) (64 hex), pids by 4242, 4243, ..., netns inodes by 4026530000 + n, and
cgroup files by one synthetic line naming the fake id. Counters and interface names are kept as read (no addresses
exist in these files). The source files are only read, never written.
"""

import hashlib
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import netwatch

FILES = ("snmp", "netstat", "sockstat", "dev")


def main(out, names):
    src = netwatch.Live()
    os.makedirs(os.path.join(out, "host"), exist_ok=False)
    for f in FILES:
        with open(os.path.join(out, "host", f), "w") as fh:
            fh.write(src.read(1, f))
    with open(os.path.join(out, "tcp_mem"), "w") as fh:
        fh.write(src.tcp_mem())
    host_ns = src.netns(1)
    containers, netns, cgroup = [], {"1": "net:[4026530000]"}, {"1": "0::/init.scope\n"}
    live = {c["name"]: c for c in src.containers()}
    for n, name in enumerate(names):
        c = live.get(name)
        if not c or not c["running"]:
            print(f"capture: container {name} not running", file=sys.stderr)
            return 1
        if src.netns(c["pid"]) == host_ns:
            print(f"capture: container {name} shares the host netns", file=sys.stderr)
            return 1
        fid = hashlib.sha256(f"netwatch-fixture-{name}".encode()).hexdigest()
        pid = 4242 + n
        os.makedirs(os.path.join(out, str(pid)))
        for f in FILES:
            with open(os.path.join(out, str(pid), f), "w") as fh:
                fh.write(src.read(c["pid"], f))
        containers.append({"id": fid, "name": name, "running": True, "pid": pid})
        netns[str(pid)] = f"net:[{4026530001 + n}]"
        cgroup[str(pid)] = f"0::/system.slice/docker-{fid}.scope\n"
    for name, doc in (("containers", containers), ("netns", netns), ("cgroup", cgroup)):
        with open(os.path.join(out, name + ".json"), "w") as fh:
            json.dump(doc, fh, indent=1)
            fh.write("\n")
    print(f"capture: {out} host + {len(containers)} container(s)")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__.split("\n")[2], file=sys.stderr)
        sys.exit(3)
    sys.exit(main(sys.argv[1], [c for c in sys.argv[2].split(",") if c]))
