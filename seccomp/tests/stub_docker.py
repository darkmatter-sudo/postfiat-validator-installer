#!/usr/bin/env python3
"""Stateful docker stub for the apply/rollback tests of pft-seccomp.sh.

State lives in $STUB_DIR: containers/<name>.json (one `docker inspect` object each), image.json (image Config),
compose_base.json (what `docker compose up` creates before the override files are applied), calls (log).
`--security-opt seccomp=FILE` (run) and a compose file line `- "seccomp=FILE"` are stored the way Docker does:
"seccomp=" + json.Compact(FILE) (key order kept, no whitespace); FILE is read under $STUB_ROOT. Every created or
started container gets a new State.Pid and $STUB_ROOT/proc/<pid>/status with "Seccomp: 2".
Knobs (files in $STUB_DIR): rpc_bad_sc (containers whose seccomp option starts with this text, or "default" for
none, answer server_state "connected"), drop_on_recreate (HostConfig key removed from every created container),
label_on_recreate (every created container reports this AppArmor label, whatever its apparmor= option says),
seccomp_ignored (every created container keeps Docker's default: the seccomp= option is dropped), nofilter
(proc status says Seccomp: 0 for containers with a seccomp= option), fail_run, fail_compose_up (one-shot), fail_update, deny_on_exercise (run-parts appends a
type=SECCOMP errno record with subj=<the container's AppArmor label> to $AUDIT_LOG), deny_on_addon (the same for
exercise_addons' `du -sb`), clone3_on_exec (every `curl` exec appends a clone3 errno record of comm postfiatd: the
node's own thread creation, answered ENOSYS by the profile's clone3 rule and logged like any errno action).
`docker run` builds the new container from its ARGUMENTS, so the tests check that apply's run args really
reproduce the old container (a lost flag shows up as a confine signature change).
"""

import hashlib
import json
import os
import sys

D = os.environ["STUB_DIR"]
CD = os.path.join(D, "containers")


def path(n):
    return os.path.join(CD, n + ".json")


def load(n):
    try:
        with open(path(n)) as f:
            return json.load(f)
    except OSError:
        return None


def save(n, c):
    with open(path(n), "w") as f:
        json.dump(c, f)


def knob(n):
    p = os.path.join(D, n)
    return open(p).read().strip() if os.path.exists(p) else None


def tick():
    p = os.path.join(D, "clock")
    t = int(knob("clock") or 0) + 1
    with open(p, "w") as f:
        f.write(str(t))
    return f"2026-11-04T10:{t // 60:02d}:{t % 60:02d}.000000000Z"


def seccomp_opt(o):
    """security_opt value -> what Docker stores (seccomp=FILE becomes seccomp=<compact JSON of FILE>)."""
    if o.startswith("seccomp=") and o != "seccomp=unconfined":
        with open(os.environ["STUB_ROOT"] + o[8:]) as f:
            return "seccomp=" + json.dumps(
                json.load(f), separators=(",", ":"), ensure_ascii=False
            )
    return o


def start(c):
    t = tick()
    pid = 5000 + int(knob("clock"))
    pd = os.path.join(os.environ["STUB_ROOT"], "proc", str(pid))
    os.makedirs(pd, exist_ok=True)
    with open(os.path.join(pd, "status"), "w") as f:
        f.write(
            "Name:\tpostfiatd\nSeccomp:\t%s\nSeccomp_filters:\t1\n"
            % (
                "0"
                if knob("nofilter") is not None
                and any(
                    o.startswith("seccomp=") for o in c["HostConfig"]["SecurityOpt"]
                )
                else "2"
            )
        )
    c["State"] = {"Running": True, "StartedAt": t, "Pid": pid}


def after_create(c):
    c["Id"] = os.urandom(32).hex()  # a new container id per create, as Docker does
    k = knob("drop_on_recreate")
    if k:
        c["HostConfig"].pop(k, None)
    k = knob("label_on_recreate")
    if k:
        c["AppArmorProfile"] = k
    if knob("seccomp_ignored") is not None:
        c["HostConfig"]["SecurityOpt"] = [
            o for o in c["HostConfig"]["SecurityOpt"] if not o.startswith("seccomp=")
        ]
    start(c)
    return c


def image_cfg():
    with open(os.path.join(D, "image.json")) as f:
        return json.load(f)


def do_run(args):
    img = image_cfg()
    hc = {
        "CapAdd": [],
        "CapDrop": [],
        "SecurityOpt": [],
        "Tmpfs": {},
        "PortBindings": {},
        "LogConfig": {"Config": {}},
        "RestartPolicy": {"Name": "no", "MaximumRetryCount": 0},
        "NetworkMode": "default",
    }
    cfg = {
        "Env": list(img.get("Env", [])),
        "Entrypoint": img.get("Entrypoint"),
        "User": "",
        "Labels": {},
    }
    mounts = []
    name = None
    rest = []
    for a in args:
        if a == "-d" and not rest:
            continue
        if rest or not a.startswith("--"):
            rest.append(a)
            continue
        k, _, v = a[2:].partition("=")
        if k == "name":
            name = v
        elif k == "restart":
            hc["RestartPolicy"]["Name"] = v.split(":")[0]
        elif k == "user":
            cfg["User"] = v
        elif k == "stop-timeout":
            cfg["StopTimeout"] = int(v)
        elif k == "log-driver":
            hc["LogConfig"]["Type"] = v
        elif k == "log-opt":
            ok, _, ov = v.partition("=")
            hc["LogConfig"]["Config"][ok] = ov
        elif k == "network":
            hc["NetworkMode"] = v
        elif k == "publish":
            parts = v.split(":")
            ip, hp, cp = parts if len(parts) == 3 else [""] + parts
            hc["PortBindings"].setdefault(cp + "/tcp", []).append(
                {"HostIp": ip, "HostPort": hp}
            )
        elif k == "volume":
            parts = v.split(":")
            src, dst = parts[0], parts[1]
            rw = not (len(parts) > 2 and parts[2] == "ro")
            if src.startswith("/"):
                mounts.append(
                    {"Type": "bind", "Source": src, "Destination": dst, "RW": rw}
                )
            else:
                mounts.append(
                    {
                        "Type": "volume",
                        "Name": src,
                        "Source": f"/var/lib/docker/volumes/{src}/_data",
                        "Destination": dst,
                        "RW": rw,
                    }
                )
        elif k == "env":
            cfg["Env"].append(v)
        elif k == "cap-drop":
            hc["CapDrop"].append(v)
        elif k == "cap-add":
            hc["CapAdd"].append(v)
        elif k == "read-only":
            hc["ReadonlyRootfs"] = True
        elif k == "tmpfs":
            tp, _, to = v.partition(":")
            hc["Tmpfs"][tp] = to
        elif k == "pids-limit":
            hc["PidsLimit"] = int(v)
        elif k == "memory":
            hc["Memory"] = int(v)
        elif k == "memory-swap":
            hc["MemorySwap"] = int(v)
        elif k == "cpu-shares":
            hc["CpuShares"] = int(v)
        elif k == "memory-reservation":
            hc["MemoryReservation"] = int(v)
        elif k == "security-opt":
            hc["SecurityOpt"].append(seccomp_opt(v))
        else:
            sys.stderr.write(f"stub docker run: unknown flag {a}\n")
            return 125
    if name is None or load(name) is not None:
        sys.stderr.write("stub docker run: name missing or in use\n")
        return 125
    if knob("fail_run") is not None:
        return 125
    cfg["Image"], cfg["Cmd"] = rest[0], rest[1:]
    prof = "docker-default"  # AppArmor label from apparmor=, as Docker sets it
    for o in hc["SecurityOpt"]:
        if o.startswith("apparmor="):
            prof = o.split("=", 1)[1]
    c = {
        "Name": "/" + name,
        "AppArmorProfile": prof,
        "Config": cfg,
        "HostConfig": hc,
        "Mounts": mounts,
    }
    save(name, after_create(c))
    print("0123456789ab")
    return 0


def compose(args):
    if args[0] == "config":
        return 1 if knob("fail_compose_config") is not None else 0
    if args[0] != "up":
        return 0
    if knob("fail_compose_up") is not None:  # one-shot: the rollback's compose up works
        os.remove(os.path.join(D, "fail_compose_up"))
        print("Error response from daemon: stub compose up failure")
        return 1
    cwd = os.getcwd()
    force = "--force-recreate" in args
    files = []
    with open(os.path.join(cwd, ".env")) as f:
        for line in f:
            if line.startswith("COMPOSE_FILE="):
                files = line.strip().split("=", 1)[1].split(":")
    with open(os.path.join(D, "compose_base.json")) as f:
        c = json.load(f)
    opts = []
    for fn in files:
        p = os.path.join(cwd, fn)
        if not os.path.exists(p):
            print(f"open {p}: no such file or directory")
            return 1
        with open(p) as f:
            for line in f:
                s = line.strip().strip("-").strip().strip('"')
                if s.startswith("seccomp="):
                    opts.append(s)
                    try:
                        c["HostConfig"]["SecurityOpt"].append(seccomp_opt(s))
                    except OSError:
                        print(
                            f"opening seccomp profile ({s[8:]}) failed: no such file or directory"
                        )
                        return 1
    c["Config"]["Labels"]["com.docker.compose.project.config_files"] = ",".join(
        os.path.join(
            c["Config"]["Labels"]["com.docker.compose.project.working_dir"], fn
        )
        for fn in files
    )
    name = c["Name"][1:]
    # like Compose: the config hash covers the compose model (files, "seccomp=PATH" strings), not the bytes of the
    # profile file Docker reads at create time -> an unchanged model + running container is left as it is
    h = hashlib.sha256(json.dumps([files, opts]).encode()).hexdigest()
    c["Config"]["Labels"]["com.docker.compose.config-hash"] = h
    old = load(name)
    if (
        not force
        and old is not None
        and old["State"]["Running"]
        and old["Config"]["Labels"].get("com.docker.compose.config-hash") == h
    ):
        print(f" Container {name}  Running")
        return 0
    print(f" Container {name}  Recreated")
    save(name, after_create(c))
    return 0


def do_exec(args):
    c = load(args[0])
    if c is None or not c["State"]["Running"]:
        return 1
    cmd = " ".join(args[1:])
    for trig, kn, comm, exe, nr in (
        ("run-parts", "deny_on_exercise", "run-parts", "/usr/bin/run-parts", 101),
        ("du -sb", "deny_on_addon", "du", "/usr/bin/du", 165),
        ("curl", "clone3_on_exec", "postfiatd", "/usr/local/bin/postfiatd", 435),
    ):
        if trig in cmd and knob(kn) is not None:
            with open(os.environ["AUDIT_LOG"], "a") as f:
                now, prof = os.environ.get("PFT_SC_NOW", "0"), c["AppArmorProfile"]
                f.write(
                    f"type=SECCOMP msg=audit({now}.500:9): auid=4294967295 uid=0 gid=0 ses=4294967295 "
                    f'subj={prof} (enforce) pid=9 comm="{comm}" exe="{exe}" sig=0 arch=c000003e '
                    f"syscall={nr} compat=0 ip=0x7f0000000000 code=0x50000\n"
                )
    if "server_info" in cmd and "-w" not in args:
        sc = [o for o in c["HostConfig"]["SecurityOpt"] if o.startswith("seccomp=")]
        bad = knob("rpc_bad_sc")
        st = (
            "connected"
            if bad and ((sc and sc[0].startswith(bad)) or (bad == "default" and not sc))
            else "full"
        )
        print(json.dumps({"result": {"info": {"server_state": st, "peers": 5}}}))
    elif "-w" in args:
        print("200")
    else:
        print("ok")
    return 0


def main(a):
    with open(os.path.join(D, "calls"), "a") as f:
        f.write("docker " + " ".join(a) + "\n")
    if a[0] == "inspect":
        c = load(a[-1])
        if c is None:
            print("[]")
            return 1
        print(json.dumps([c]))
        return 0
    if a[0] == "image":
        print(json.dumps([{"Config": image_cfg()}]))
        return 0
    if a[0] == "run":
        return do_run(a[1:])
    if a[0] == "compose":
        return compose(a[1:])
    if a[0] == "exec":
        return do_exec(a[1:])
    if a[0] == "stop":
        c = load(a[-1])
        if c is None:
            return 1
        c["State"]["Running"] = False
        save(a[-1], c)
        return 0
    if a[0] == "start":
        c = load(a[-1])
        if c is None:
            return 1
        start(c)
        save(a[-1], c)
        return 0
    if a[0] == "rename":
        c = load(a[1])
        if c is None or load(a[2]) is not None:
            return 1
        c["Name"] = "/" + a[2]
        os.remove(path(a[1]))
        save(a[2], c)
        return 0
    if a[0] == "update":
        c = load(a[-1])
        if c is None:
            return 1
        if knob("fail_update") is not None:
            return 1
        for o in a[1:-1]:
            k, _, v = o[2:].partition("=")
            if k == "restart":
                c["HostConfig"]["RestartPolicy"]["Name"] = v
            elif k == "cpu-shares":
                c["HostConfig"]["CpuShares"] = int(v)
            elif k == "memory-reservation":
                c["HostConfig"]["MemoryReservation"] = int(v)
            else:
                sys.stderr.write(f"stub docker update: unknown flag {o}\n")
                return 125
        save(a[-1], c)
        return 0
    if a[0] == "rm":
        if os.path.exists(path(a[-1])):
            os.remove(path(a[-1]))
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
