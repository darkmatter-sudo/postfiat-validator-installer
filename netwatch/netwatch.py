#!/usr/bin/env python3
"""pft-netwatch: read-only kernel TCP health per network namespace (host + postfiatd container) into textfile metrics.

Reads /proc/<pid>/net/{snmp,netstat,sockstat,dev} for the host namespace (pid 1) and for each configured container
(pid from /var/lib/docker/containers/<id>/config.v2.json, checked against /proc/<pid>/cgroup), plus
/proc/sys/net/ipv4/tcp_mem; writes nothing but its textfile. Counters are the kernel's raw monotonic values: retransmit
ratios and overflow increases are computed by Prometheus (../alerts/netwatch.rules.yml), so a missed run loses nothing
and a reset (container re-created) is handled by rate()/increase().
A configured container that is missing, stopped or shares the host namespace gets pft_netwatch_netns_up 0 with the
reason as a label and no counter series; the host namespace and the other containers are still written.
Note: sockstat "TCP mem" and tcp_mem are kernel-wide (pages), not per namespace; they are written once, netns="host".
Exit 0 = every namespace read, 1 = a configured container was not readable (status metric written),
2 = the host namespace could not be read or parsed, or the textfile could not be written (pft_netwatch_up 0).
pull --host NAME (validator): runs PULL_SSH + "cat -- REMOTE_DIR/pft_netwatch_NAME.prom" (timeout PULL_TIMEOUT),
validates the copy and renames it into TEXTFILE_DIR; exit 0 ok, 1 fetch/write failed, 2 validation failed,
3 usage/config. validate FILE NAME: exit 0 if FILE is an acceptable textfile for host NAME, else 2 + the reason.
Settings: KEY=VALUE lines of the root-owned PFT_NETWATCH_CONF (/etc/pft-netwatch.env, never sourced; unknown keys are
refused, see pft-netwatch.env.example); a variable already set in the environment wins.
"""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

VERSION = "1.0.0"
# /proc/net/snmp "Tcp:" fields written as counters (CurrEstab is a gauge, written separately)
TCP = (
    "ActiveOpens",
    "PassiveOpens",
    "AttemptFails",
    "EstabResets",
    "InSegs",
    "OutSegs",
    "RetransSegs",
    "InErrs",
    "OutRsts",
    "InCsumErrors",
)
# /proc/net/netstat "TcpExt:" fields; every one must be present (kernel 4.x+ has all of them)
TCPEXT = (
    "ListenOverflows",
    "ListenDrops",
    "TCPTimeouts",
    "TCPSynRetrans",
    "TCPLostRetransmit",
    "TCPAbortOnData",
    "TCPAbortOnTimeout",
    "TCPAbortOnMemory",
    "TCPMemoryPressures",
    "TCPBacklogDrop",
    "TCPRcvQDrop",
    "TCPOFODrop",
    "PruneCalled",
)
SOCKSTAT_TCP = ("inuse", "orphan", "tw", "alloc")
IFACE = ("bytes", "packets", "errs", "drop")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
CGROUP_ID_RE = re.compile(r"[0-9a-f]{64}")


class InputError(Exception):
    pass


def parse_pairs(text, prefix, what):
    """/proc/net/snmp or netstat: header/value line pairs per prefix -> {field: int} for prefix (e.g. "Tcp")."""
    rows = [line.split() for line in text.splitlines() if line.startswith(prefix + ":")]
    if len(rows) != 2:
        raise InputError(f"{what}: {len(rows)} '{prefix}:' lines (expected a header and a value line)")
    head, vals = rows[0][1:], rows[1][1:]
    if len(head) != len(vals) or not head:
        raise InputError(f"{what}: '{prefix}:' header has {len(head)} fields, values {len(vals)}")
    out = {}
    for k, v in zip(head, vals, strict=True):
        if not re.fullmatch(r"-?[0-9]+", v):
            raise InputError(f"{what}: {prefix} {k}={v!r} is not an integer")
        out[k] = int(v)
    return out


def need(d, keys, what):
    miss = [k for k in keys if k not in d]
    if miss:
        raise InputError(f"{what}: missing {', '.join(miss)}")
    return {k: d[k] for k in keys}


def parse_sockstat(text):
    """{"TCP": {"inuse": n, ...}, "sockets": {"used": n}}; TCP inuse/orphan/tw/alloc/mem required."""
    out = {}
    for line in text.splitlines():
        proto, sep, rest = line.partition(":")
        if not sep:
            continue
        f = rest.split()
        if len(f) % 2 or not all(x.isdigit() for x in f[1::2]):
            raise InputError(f"sockstat: malformed line {line!r}")
        out[proto.strip()] = {k: int(v) for k, v in zip(f[::2], f[1::2], strict=True)}
    need(out.get("TCP", {}), SOCKSTAT_TCP + ("mem",), "sockstat TCP")
    need(out.get("sockets", {}), ("used",), "sockstat sockets")
    return out


def parse_dev(text):
    """/proc/net/dev -> {iface: {"rx": {bytes, packets, errs, drop}, "tx": {...}}}."""
    out = {}
    for n, line in enumerate(text.splitlines(), 1):
        if n <= 2:
            continue
        name, sep, rest = line.partition(":")
        f = rest.split()
        if not sep or len(f) != 16 or not all(x.isdigit() for x in f):
            raise InputError(f"net/dev line {n}: malformed")
        name = name.strip()
        if not NAME_RE.match(name):
            raise InputError(f"net/dev line {n}: odd interface name")
        v = [int(x) for x in f]
        out[name] = {"rx": dict(zip(IFACE, v[0:4], strict=True)), "tx": dict(zip(IFACE, v[8:12], strict=True))}
    if not out:
        raise InputError("net/dev: no interfaces")
    return out


def parse_tcp_mem(text):
    f = text.split()
    if len(f) != 3 or not all(x.isdigit() for x in f):
        raise InputError(f"tcp_mem: {text.strip()!r} is not three page counts")
    return dict(zip(("low", "pressure", "high"), (int(x) for x in f), strict=True))


class Live:
    def __init__(self, proc="/proc", docker="/var/lib/docker/containers"):
        self.proc, self.docker = proc, docker

    def read(self, pid, name):
        with open(os.path.join(self.proc, str(pid), "net", name)) as fh:
            return fh.read()

    def tcp_mem(self):
        with open(os.path.join(self.proc, "sys/net/ipv4/tcp_mem")) as fh:
            return fh.read()

    def netns(self, pid):
        return os.readlink(os.path.join(self.proc, str(pid), "ns/net"))

    def cgroup(self, pid):
        with open(os.path.join(self.proc, str(pid), "cgroup")) as fh:
            return fh.read()

    def containers(self):
        """[{"id", "name", "running", "pid"}] from docker's on-disk state (no docker socket, no exec)."""
        out = []
        for cid in sorted(os.listdir(self.docker)):
            p = os.path.join(self.docker, cid, "config.v2.json")
            try:
                with open(p) as fh:
                    d = json.load(fh)
            except FileNotFoundError:
                continue
            st = d.get("State") or {}
            out.append(
                {
                    "id": cid,
                    "name": str(d.get("Name", "")).lstrip("/"),
                    "running": bool(st.get("Running")),
                    "pid": int(st.get("Pid") or 0),
                }
            )
        return out


class Fixture:
    """A folder with host/{snmp,netstat,sockstat,dev}, tcp_mem, containers.json [{id, name, running, pid}],
    netns.json {pid: "net:[N]"}, cgroup.json {pid: text} and <pid>/{snmp,netstat,sockstat,dev} per container.
    pid 1 reads from host/. A missing file raises FileNotFoundError like the live source."""

    def __init__(self, folder):
        self.folder = folder
        self.docs = {}
        for name in ("containers", "netns", "cgroup"):
            with open(os.path.join(folder, name + ".json")) as fh:
                self.docs[name] = json.load(fh)

    def read(self, pid, name):
        with open(os.path.join(self.folder, "host" if pid == 1 else str(pid), name)) as fh:
            return fh.read()

    def tcp_mem(self):
        with open(os.path.join(self.folder, "tcp_mem")) as fh:
            return fh.read()

    def netns(self, pid):
        v = self.docs["netns"].get(str(pid))
        if not v:
            raise FileNotFoundError(f"netns of pid {pid}")
        return v

    def cgroup(self, pid):
        v = self.docs["cgroup"].get(str(pid))
        if v is None:
            raise FileNotFoundError(f"cgroup of pid {pid}")
        return v

    def containers(self):
        return self.docs["containers"]


def read_ns(src, pid, what):
    """All counters of one namespace; raises InputError (OSError wrapped) on anything unreadable or malformed."""
    try:
        snmp, netstat, sock, dev = (src.read(pid, n) for n in ("snmp", "netstat", "sockstat", "dev"))
    except OSError as e:
        raise InputError(f"{what}: {type(e).__name__}: {e}") from e
    tcp = parse_pairs(snmp, "Tcp", f"{what} snmp")
    return {
        "tcp": need(tcp, TCP, f"{what} snmp Tcp"),
        "curr_estab": need(tcp, ("CurrEstab",), f"{what} snmp Tcp")["CurrEstab"],
        "tcpext": need(parse_pairs(netstat, "TcpExt", f"{what} netstat"), TCPEXT, f"{what} netstat TcpExt"),
        "sockstat": parse_sockstat(sock),
        "dev": parse_dev(dev),
    }


def find_container(src, name, host_ns):
    """(pid, None) for a running container with its own namespace, else (None, reason)."""
    try:
        cands = [c for c in src.containers() if c["name"] == name]
    except (OSError, ValueError):
        return None, "state_unreadable"
    if not cands:
        return None, "missing"
    run = [c for c in cands if c["running"] and c["pid"] > 0]
    if not run:
        return None, "stopped"
    if len(run) > 1:
        return None, "ambiguous"
    c = run[0]
    try:
        ids = CGROUP_ID_RE.findall(src.cgroup(c["pid"]))
        ns = src.netns(c["pid"])
    except OSError:
        return None, "pid_gone"
    if c["id"] not in ids:
        return None, "pid_mismatch"
    if ns == host_ns:
        return None, "host_netns"
    return c["pid"], None


def collect(src, containers):
    """Returns (namespaces, tcp_mem, errors). namespaces: [{"netns", "container", "up", "reason", "data"}].
    Raises InputError when the host namespace or tcp_mem cannot be read (fail closed)."""
    host = read_ns(src, 1, "host")
    try:
        host_ns = src.netns(1)
        mem = parse_tcp_mem(src.tcp_mem())
    except OSError as e:
        raise InputError(f"host: {type(e).__name__}: {e}") from e
    out = [{"netns": "host", "container": "", "up": True, "reason": "ok", "data": host}]
    errors = []
    for name in containers:
        pid, reason = find_container(src, name, host_ns)
        data = None
        if pid is not None:
            try:
                data, reason = read_ns(src, pid, f"container {name}"), "ok"
            except InputError as e:
                reason = "unreadable"
                errors.append(str(e))
        else:
            errors.append(f"container {name}: {reason}")
        out.append({"netns": "container", "container": name, "up": data is not None, "reason": reason, "data": data})
    return out, mem, errors


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def textfile(spaces, mem, host, now, up, error=""):
    h = f'host="{esc(host)}"'
    lines = [
        "# HELP pft_netwatch_up 1 if the host namespace and tcp_mem were read and parsed",
        "# TYPE pft_netwatch_up gauge",
        f"pft_netwatch_up{{{h}}} {1 if up else 0}",
        "# HELP pft_netwatch_collect_timestamp_seconds Unix time of the last run",
        "# TYPE pft_netwatch_collect_timestamp_seconds gauge",
        f"pft_netwatch_collect_timestamp_seconds{{{h}}} {int(now)}",
        "# HELP pft_netwatch_read_errors Host inputs that could not be read or parsed in the last run (0 or 1)",
        "# TYPE pft_netwatch_read_errors gauge",
        f"pft_netwatch_read_errors{{{h}}} {1 if error else 0}",
        "# HELP pft_netwatch_version_info Collector version",
        "# TYPE pft_netwatch_version_info gauge",
        f'pft_netwatch_version_info{{{h},version="{VERSION}"}} 1',
    ]
    if not up:
        return "\n".join(lines) + "\n"

    def lab(s):
        return f'{h},netns="{s["netns"]}",container="{esc(s["container"])}"'

    lines += [
        (
            "# HELP pft_netwatch_netns_up 1 if this namespace's counters were read (reason: ok, missing, stopped,"
            " host_netns, pid_gone, pid_mismatch, ambiguous, state_unreadable, unreadable)"
        ),
        "# TYPE pft_netwatch_netns_up gauge",
    ]
    lines += [f'pft_netwatch_netns_up{{{lab(s)},reason="{s["reason"]}"}} {1 if s["up"] else 0}' for s in spaces]
    ok = [s for s in spaces if s["up"]]
    lines += ["# HELP pft_netwatch_tcp_total /proc/net/snmp Tcp counters", "# TYPE pft_netwatch_tcp_total counter"]
    lines += [f'pft_netwatch_tcp_total{{{lab(s)},counter="{k}"}} {s["data"]["tcp"][k]}' for s in ok for k in TCP]
    lines += ["# HELP pft_netwatch_tcp_curr_estab TCP connections in ESTABLISHED or CLOSE-WAIT"]
    lines += ["# TYPE pft_netwatch_tcp_curr_estab gauge"]
    lines += [f"pft_netwatch_tcp_curr_estab{{{lab(s)}}} {s['data']['curr_estab']}" for s in ok]
    lines += ["# HELP pft_netwatch_tcpext_total /proc/net/netstat TcpExt counters"]
    lines += ["# TYPE pft_netwatch_tcpext_total counter"]
    lines += [
        f'pft_netwatch_tcpext_total{{{lab(s)},counter="{k}"}} {s["data"]["tcpext"][k]}' for s in ok for k in TCPEXT
    ]
    lines += ["# HELP pft_netwatch_sockstat_tcp /proc/net/sockstat TCP sockets (inuse, orphan, tw, alloc)"]
    lines += ["# TYPE pft_netwatch_sockstat_tcp gauge"]
    lines += [
        f'pft_netwatch_sockstat_tcp{{{lab(s)},state="{k}"}} {s["data"]["sockstat"]["TCP"][k]}'
        for s in ok
        for k in SOCKSTAT_TCP
    ]
    lines += [
        "# HELP pft_netwatch_sockets_used /proc/net/sockstat sockets used",
        "# TYPE pft_netwatch_sockets_used gauge",
    ]
    lines += [f"pft_netwatch_sockets_used{{{lab(s)}}} {s['data']['sockstat']['sockets']['used']}" for s in ok]
    lines += ["# HELP pft_netwatch_iface_total /proc/net/dev counters per interface and direction"]
    lines += ["# TYPE pft_netwatch_iface_total counter"]
    lines += [
        f'pft_netwatch_iface_total{{{lab(s)},iface="{esc(i)}",dir="{d}",counter="{k}"}} {v[d][k]}'
        for s in ok
        for i, v in sorted(s["data"]["dev"].items())
        for d in ("rx", "tx")
        for k in IFACE
    ]
    hostns = spaces[0]
    lines += [
        "# HELP pft_netwatch_tcp_mem_pages Kernel-wide TCP memory in use (sockstat TCP mem, pages)",
        "# TYPE pft_netwatch_tcp_mem_pages gauge",
        f"pft_netwatch_tcp_mem_pages{{{lab(hostns)}}} {hostns['data']['sockstat']['TCP']['mem']}",
        "# HELP pft_netwatch_tcp_mem_limit_pages net.ipv4.tcp_mem thresholds (low, pressure, high; pages)",
        "# TYPE pft_netwatch_tcp_mem_limit_pages gauge",
    ]
    lines += [f'pft_netwatch_tcp_mem_limit_pages{{{lab(hostns)},level="{k}"}} {v}' for k, v in mem.items()]
    return "\n".join(lines) + "\n"


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".netwatch.", dir=d)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def status_table(spaces, mem):
    out = [
        (
            f"{'netns':9}  {'container':16}  {'state':12}  {'estab':>6}  {'retrans/out':>12}  {'overflows':>9}  "
            f"{'orphan':>6}  {'tw':>6}  {'drops rx/tx':>12}"
        )
    ]
    for s in spaces:
        if not s["up"]:
            out.append(f"{s['netns']:9}  {s['container'] or '-':16}  {s['reason']:12}")
            continue
        d = s["data"]
        ratio = d["tcp"]["RetransSegs"] / d["tcp"]["OutSegs"] if d["tcp"]["OutSegs"] else 0.0
        rx = sum(v["rx"]["drop"] for v in d["dev"].values())
        tx = sum(v["tx"]["drop"] for v in d["dev"].values())
        out.append(
            f"{s['netns']:9}  {s['container'] or '-':16}  {'ok':12}  {d['curr_estab']:>6}  {ratio:>12.5f}  "
            f"{d['tcpext']['ListenOverflows']:>9}  {d['sockstat']['TCP']['orphan']:>6}  {d['sockstat']['TCP']['tw']:>6}"
            f"  {f'{rx}/{tx}':>12}"
        )
    down = [s for s in spaces if not s["up"]]
    rc = 1 if down else 0
    out.append(
        f"RESULT: {len(spaces)} namespace(s), {len(down)} not readable; tcp_mem pages in use "
        f"{spaces[0]['data']['sockstat']['TCP']['mem']} (pressure {mem['pressure']}); counters since boot -> exit {rc}"
    )
    return "\n".join(out), rc


CONF_KEYS = ("HOST_LABEL", "CONTAINERS", "TEXTFILE_DIR", "PULL_SSH", "PULL_TIMEOUT", "REMOTE_DIR", "MAX_BYTES")


def load_conf(path, env, require_root=True):
    """Copy KEY=VALUE lines of path into env where env has no value yet. A missing file is fine; a file not owned
    by root, or with an unknown key or a malformed line, raises InputError."""
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return
    if require_root and st.st_uid != 0:
        raise InputError(f"{path} is not owned by root")
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            key, sep, val = line.partition("=")
            if not sep or key not in CONF_KEYS:
                raise InputError(f"{path} line {n}: unknown setting {key!r}")
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
                val = val[1:-1]
            env.setdefault(key, val)


HOST_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
SAMPLE_RE = re.compile(r'^pft_netwatch_[a-z0-9_]+\{host="([^"]*)"(,[^{}]*)?\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$')
META_RE = re.compile(r"^# (HELP|TYPE) pft_netwatch_[a-z0-9_]+ ")


def validate(text, name):
    """None if text is an acceptable pft_netwatch textfile for host name, else the first reason."""
    seen = set()
    for n, line in enumerate(text.split("\n"), 1):
        if not line or META_RE.match(line):
            continue
        m = SAMPLE_RE.match(line)
        if not m:
            return f"line {n}: not a pft_netwatch_ sample"
        if m.group(1) != name:
            return f'line {n}: first label is not host="{name}"'
        seen.add(line.split("{", 1)[0])
    for want in ("pft_netwatch_up", "pft_netwatch_collect_timestamp_seconds"):
        if want not in seen:
            return f"no {want} sample"
    return None


def pull(name, env):
    """Copy host name's textfile from the peer through PULL_SSH; returns the exit code."""
    if not HOST_RE.match(name):
        print("pft-netwatch: pull needs --host NAME (e.g. sentry)", file=sys.stderr)
        return 3
    if name == env.get("HOST_LABEL", "validator"):
        print(f"pft-netwatch: refusing to pull over this host's own textfile ({name})", file=sys.stderr)
        return 3
    cmd = shlex.split(env.get("PULL_SSH", ""))
    timeout, max_bytes = env.get("PULL_TIMEOUT", "20"), env.get("MAX_BYTES", "131072")
    if not cmd or not timeout.isdigit() or int(timeout) < 1 or not max_bytes.isdigit():
        print(
            "pft-netwatch: PULL_SSH not set, or bad PULL_TIMEOUT/MAX_BYTES (see /etc/pft-netwatch.env)", file=sys.stderr
        )
        return 3
    remote = os.path.join(env.get("REMOTE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_netwatch_{name}.prom")
    try:
        r = subprocess.run(cmd + ["cat", "--", remote], capture_output=True, timeout=int(timeout), check=False)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"pft-netwatch: fetch of pft_netwatch_{name}.prom failed: {type(e).__name__}", file=sys.stderr)
        return 1
    if r.returncode != 0:
        print(f"pft-netwatch: fetch of pft_netwatch_{name}.prom failed: rc {r.returncode}", file=sys.stderr)
        return 1
    if len(r.stdout) > int(max_bytes):
        print(f"pft-netwatch: validation failed: too big ({len(r.stdout)} bytes)", file=sys.stderr)
        return 2
    try:
        text = r.stdout.decode("utf-8")
    except UnicodeDecodeError:
        print("pft-netwatch: validation failed: not UTF-8", file=sys.stderr)
        return 2
    why = validate(text, name)
    if why:
        print(f"pft-netwatch: validation failed: {why}", file=sys.stderr)
        return 2
    dest = os.path.join(env.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_netwatch_{name}.prom")
    try:
        write_atomic(dest, text)
    except OSError as e:
        print(f"pft-netwatch: cannot write {dest}: {e}", file=sys.stderr)
        return 1
    print(f"pulled pft_netwatch_{name}.prom ({len(r.stdout)} bytes, valid)")
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    # version and validate need no settings: they run before the root-only (0600) conf is read, so they work
    # without sudo (the install recorder and operators validate a pulled file as an unprivileged user)
    if argv[:1] == ["version"]:
        print(f"pft-netwatch {VERSION}")
        return 0
    if argv[:1] == ["validate"]:
        if len(argv) != 3 or not HOST_RE.match(argv[2]):
            print("usage: pft-netwatch validate FILE NAME", file=sys.stderr)
            return 3
        try:
            with open(argv[1], encoding="utf-8") as fh:
                why = validate(fh.read(), argv[2])
        except (OSError, UnicodeDecodeError) as e:
            why = f"unreadable: {e}"
        if why:
            print(why)
            return 2
        return 0
    conf = os.environ.get("PFT_NETWATCH_CONF", "/etc/pft-netwatch.env")
    try:
        load_conf(conf, os.environ, require_root=os.environ.get("PFT_NETWATCH_TEST") != "1")
    except (InputError, OSError, UnicodeDecodeError) as e:
        print(f"pft-netwatch: {e}", file=sys.stderr)
        return 3
    if argv[:1] == ["pull"]:
        q = argparse.ArgumentParser(prog="pft-netwatch pull")
        q.add_argument("--host", default="sentry")
        return pull(q.parse_args(argv[1:]).host, os.environ)
    p = argparse.ArgumentParser(prog="pft-netwatch", description=__doc__.split("\n")[0])
    p.add_argument(
        "cmd",
        choices=["collect", "status"],
        help="collect, status; also: pull --host NAME, validate FILE NAME, version",
    )
    p.add_argument("--format", choices=["table", "json"], default="table")
    p.add_argument(
        "--textfile",
        nargs="?",
        const="",
        help="collect: write textfile metrics here (atomic); no value = TEXTFILE_DIR/pft_netwatch_HOST.prom",
    )
    p.add_argument("--host", default=os.environ.get("HOST_LABEL", "validator"))
    p.add_argument(
        "--containers",
        default=os.environ.get("CONTAINERS", "postfiatd"),
        help="comma-separated container names (empty = host only)",
    )
    p.add_argument("--proc", default="/proc")
    p.add_argument("--docker", default="/var/lib/docker/containers")
    p.add_argument("--fixture", help="read host/, <pid>/, tcp_mem and the json files from this folder")
    p.add_argument("--now", type=float, help="collection time (epoch seconds; default: now)")
    a = p.parse_args(argv)
    if a.textfile is not None and a.cmd != "collect":
        p.error("--textfile is for collect")
    if a.textfile == "":
        if not HOST_RE.match(a.host):
            p.error("--textfile without a path needs a valid --host/HOST_LABEL")
        a.textfile = os.path.join(
            os.environ.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_netwatch_{a.host}.prom"
        )
    names = [c for c in a.containers.split(",") if c]
    if not all(NAME_RE.match(c) for c in names) or len(set(names)) != len(names):
        p.error("--containers: names must be unique and match " + NAME_RE.pattern)
    now = a.now if a.now is not None else time.time()
    try:
        src = Fixture(a.fixture) if a.fixture else Live(a.proc, a.docker)
        spaces, mem, errors = collect(src, names)
    except (InputError, OSError, ValueError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        if a.textfile:
            try:
                write_atomic(a.textfile, textfile([], {}, a.host, now, False, str(e)))
            except OSError as w:
                print(f"ERROR: textfile {a.textfile}: {w}", file=sys.stderr)
        return 2
    for e in errors:
        print(f"WARN: {e}", file=sys.stderr)
    if a.textfile:
        try:
            write_atomic(a.textfile, textfile(spaces, mem, a.host, now, True))
        except OSError as e:
            print(f"ERROR: textfile {a.textfile}: {e}", file=sys.stderr)
            return 2
    text, rc = status_table(spaces, mem)
    if a.format == "json":
        print(json.dumps({"namespaces": spaces, "tcp_mem": mem, "errors": errors, "exit": rc}, indent=1))
    else:
        print(text)
    return rc


if __name__ == "__main__":
    sys.exit(main())
