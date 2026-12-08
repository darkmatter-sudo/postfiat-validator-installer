#!/usr/bin/env python3
"""pft-dockerdisk helper: read-only Docker storage breakdown as node_exporter textfile metrics.

The host disk-fill alerts say THAT the disk is filling; this says WHERE inside Docker: unused and dangling images,
stopped containers' writable layers, dangling volumes, build cache, what of it is reclaimable, and how big the node's
own data volume is. It never changes anything: the only calls are HTTP GETs on three Docker Engine API endpoints
over the local socket (GET_ALLOW), each with a timeout. It never prunes, removes, execs or restarts.

Commands (run through /usr/local/bin/pft-dockerdisk, which passes --conf):
  report [--json]     the breakdown, human-readable (or the raw JSON summary)
  metrics             the breakdown as Prometheus textfile lines on stdout
  collect [--stdout]  metrics written atomically to TEXTFILE_DIR/pft_dockerdisk_HOST.prom (temp file + rename,
                      mode 0644); on any query failure or a text over TEXT_MAX_BYTES, a file with up 0 is written
                      instead and the exit code is 1

Classification (one state per object, so the states of a kind add up to its total):
  images      used = a container (any state) references the image id; dangling = no container and no tag;
              unused = no container, tagged. reclaimable = unique bytes (Size - SharedSize) of unused + dangling.
  containers  running = State running/restarting/paused; stopped = anything else.
              reclaimable = writable-layer bytes (SizeRw) of stopped containers.
  volumes     in_use = RefCount > 0 (a stopped container counts: rollback copies keep the node's volumes);
              dangling = RefCount 0. reclaimable = dangling bytes. Size -1 (not computed) is counted as unknown.
  build cache in_use = InUse; idle = otherwise. reclaimable = idle and not Shared.
  node        the node container (CONTAINER) mounts by destination: data /var/lib/postfiatd/db, config
              /etc/postfiatd, log /var/log/postfiatd; a volume mount reports its size, a bind mount only is_volume 0.

Exit codes: 0 ok, 1 collect wrote up 0, 3 usage/config, 4 docker unreadable.
Test hooks: --df-file / --info-file / --inspect-file FILE (API JSON instead of the socket), --statvfs SIZE:AVAIL,
--now EPOCH; PFT_DD_TEST=1 (conf need not be root-owned), PFT_DD_TEXTFILE_DIR (overrides TEXTFILE_DIR).
"""

import argparse
import http.client
import json
import os
import re
import socket
import sys
import tempfile
import time
import urllib.parse

VERSION = 1
DEFAULTS = {
    "HOST": "local",
    "CONTAINER": "postfiatd",
    "DOCKER_SOCK": "/var/run/docker.sock",
    "DOCKER_TIMEOUT": "60",
    "TEXTFILE_DIR": "/var/lib/pft-exporter/textfile",
    "TEXT_MAX_BYTES": "32768",
}
# read by pft-dockerdisk.sh only (pull/validate)
WRAPPER_KEYS = ("PULL_SSH", "REMOTE_DIR", "PULL_TIMEOUT")
HOST_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$")
TEXT_HARD_MAX = 65000  # the exporter refuses textfiles of 64 KiB and more
# The ONLY requests this tool makes. Anything else is refused before a byte is sent (tested).
GET_ALLOW = (
    re.compile(r"^/system/df$"),
    re.compile(r"^/info$"),
    re.compile(r"^/containers/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}/json$"),
)
NODE_ROLES = (("data", "/var/lib/postfiatd/db"), ("config", "/etc/postfiatd"), ("log", "/var/log/postfiatd"))
RUNNING_STATES = ("running", "restarting", "paused")
KINDS = ("images", "containers", "volumes", "build_cache")


class ConfError(Exception):
    pass


class DockerError(Exception):
    pass


def read_conf(path):
    conf = dict(DEFAULTS)
    if path and os.path.exists(path):
        st = os.stat(path)
        if st.st_uid != 0 and os.environ.get("PFT_DD_TEST") != "1":
            raise ConfError(f"{path} is not root-owned")
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                if k not in DEFAULTS and k not in WRAPPER_KEYS:
                    raise ConfError(f"unknown key {k} in {path}")
                conf[k] = v.strip().strip('"')
    if os.environ.get("PFT_DD_TEXTFILE_DIR"):
        conf["TEXTFILE_DIR"] = os.environ["PFT_DD_TEXTFILE_DIR"]
    if not HOST_RE.match(conf["HOST"]) and conf["HOST"] != "local":
        raise ConfError(f"bad HOST {conf['HOST']!r}")
    if not NAME_RE.match(conf["CONTAINER"]):
        raise ConfError(f"bad CONTAINER {conf['CONTAINER']!r}")
    if not conf["DOCKER_SOCK"].startswith("/"):
        raise ConfError(f"bad DOCKER_SOCK {conf['DOCKER_SOCK']!r} (absolute path)")
    if not re.match(r"^[1-9][0-9]{0,2}$", conf["DOCKER_TIMEOUT"]):
        raise ConfError(f"bad DOCKER_TIMEOUT {conf['DOCKER_TIMEOUT']!r} (1-999 s)")
    if not re.match(r"^[1-9][0-9]{3,4}$", conf["TEXT_MAX_BYTES"]) or int(conf["TEXT_MAX_BYTES"]) > TEXT_HARD_MAX:
        raise ConfError(f"bad TEXT_MAX_BYTES {conf['TEXT_MAX_BYTES']!r} (1000-{TEXT_HARD_MAX})")
    return conf


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("localhost", timeout=timeout)
        self.sock_path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        try:
            s.connect(self.sock_path)
        except OSError:
            s.close()
            raise
        self.sock = s


def allowed(path):
    return any(r.match(path) for r in GET_ALLOW)


def api_get(conf, path):
    """One GET on the Docker socket -> parsed JSON. Refuses any path outside GET_ALLOW; raises DockerError."""
    if not allowed(path):
        raise DockerError(f"refused request outside the read-only allowlist: GET {path}")
    timeout = int(conf["DOCKER_TIMEOUT"])
    conn = UnixHTTPConnection(conf["DOCKER_SOCK"], timeout)
    try:
        conn.request("GET", urllib.parse.quote(path), headers={"Accept": "application/json"})
        r = conn.getresponse()
        body = r.read()
    except (OSError, http.client.HTTPException) as e:
        raise DockerError(f"GET {path}: {type(e).__name__}: {e}") from None
    finally:
        conn.close()
    if r.status != 200:
        raise DockerError(f"GET {path}: HTTP {r.status}")
    try:
        return json.loads(body)
    except ValueError:
        raise DockerError(f"GET {path}: not JSON") from None


def load_file(path):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def gather(conf, args):
    """-> (df, info, inspect-or-None, (fs_size, fs_avail), query seconds). Raises DockerError."""
    t0 = time.monotonic()
    df = load_file(args.df_file) if args.df_file else api_get(conf, "/system/df")
    info = load_file(args.info_file) if args.info_file else api_get(conf, "/info")
    if args.inspect_file:
        insp = load_file(args.inspect_file)
    else:
        try:
            insp = api_get(conf, f"/containers/{conf['CONTAINER']}/json")
        except DockerError as e:
            if "HTTP 404" not in str(e):
                raise
            insp = None
    took = time.monotonic() - t0
    if not isinstance(df, dict) or not isinstance(info, dict):
        raise DockerError("unexpected API answer shape")
    root = info.get("DockerRootDir") or ""
    if args.statvfs:
        size, avail = (int(x) for x in args.statvfs.split(":"))
    else:
        if not root.startswith("/"):
            raise DockerError("no DockerRootDir in /info")
        try:
            sv = os.statvfs(root)
        except OSError as e:
            raise DockerError(f"statvfs {root}: {e}") from None
        size, avail = sv.f_blocks * sv.f_frsize, sv.f_bavail * sv.f_frsize
    return df, info, insp, (size, avail), took


def num(v):
    """API sizes: int >= 0, or None for -1/missing/junk (not computed)."""
    return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else None


def items(df, key):
    v = df.get(key)
    if v is None:
        # API >= 1.52 also nests the lists as <Kind>Usage.Items
        v = (df.get(key[:-1] + "Usage") or {}).get("Items") if key != "BuildCache" else None
    return v if isinstance(v, list) else []


def dangling_tags(tags):
    return not tags or all(t in ("<none>:<none>", "") for t in tags)


def analyse(conf, df, insp, fs):
    rep = {"host": conf["HOST"], "container": conf["CONTAINER"], "fs_size": fs[0], "fs_avail": fs[1]}
    rep["layers_bytes"] = num(df.get("LayersSize")) or 0
    ctrs = items(df, "Containers")
    used_ids = {c.get("ImageID") for c in ctrs if c.get("ImageID")}

    img = {s: {"n": 0, "bytes": 0, "unique": 0} for s in ("used", "unused", "dangling")}
    for i in items(df, "Images"):
        if i.get("Id") in used_ids or (num(i.get("Containers")) or 0) > 0:
            s = "used"
        elif dangling_tags(i.get("RepoTags")):
            s = "dangling"
        else:
            s = "unused"
        size, shared = num(i.get("Size")) or 0, num(i.get("SharedSize")) or 0
        img[s]["n"] += 1
        img[s]["bytes"] += size
        img[s]["unique"] += max(size - shared, 0)
    rep["images"] = img

    ctr = {s: {"n": 0, "rw": 0} for s in ("running", "stopped")}
    for c in ctrs:
        s = "running" if c.get("State") in RUNNING_STATES else "stopped"
        ctr[s]["n"] += 1
        ctr[s]["rw"] += num(c.get("SizeRw")) or 0
    rep["containers"] = ctr

    vol = {s: {"n": 0, "bytes": 0} for s in ("in_use", "dangling")}
    unknown = 0
    sizes = {}
    for v in items(df, "Volumes"):
        u = v.get("UsageData") or {}
        refs = u.get("RefCount")
        s = "in_use" if isinstance(refs, int) and refs > 0 else "dangling"
        size = num(u.get("Size"))
        vol[s]["n"] += 1
        if size is None:
            unknown += 1
        else:
            vol[s]["bytes"] += size
        sizes[v.get("Name")] = size
    rep["volumes"], rep["volume_size_unknown"] = vol, unknown

    bc = {s: {"n": 0, "bytes": 0, "free": 0} for s in ("in_use", "idle")}
    for b in items(df, "BuildCache"):
        s = "in_use" if b.get("InUse") else "idle"
        size = num(b.get("Size")) or 0
        bc[s]["n"] += 1
        bc[s]["bytes"] += size
        if s == "idle" and not b.get("Shared"):
            bc[s]["free"] += size
    rep["build_cache"] = bc

    rec = {
        "images": img["unused"]["unique"] + img["dangling"]["unique"],
        "containers": ctr["stopped"]["rw"],
        "volumes": vol["dangling"]["bytes"],
        "build_cache": bc["idle"]["free"],
    }
    rec["total"] = sum(rec[k] for k in KINDS)
    rep["reclaimable"] = rec

    node = {"present": insp is not None, "mounts": {}}
    if insp is not None:
        by_dest = {m.get("Destination"): m for m in insp.get("Mounts") or []}
        for role, dest in NODE_ROLES:
            m = by_dest.get(dest)
            if m is None:
                continue
            is_vol = m.get("Type") == "volume"
            node["mounts"][role] = {"is_volume": is_vol, "bytes": sizes.get(m.get("Name")) if is_vol else None}
    rep["node"] = node
    return rep


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def metrics(rep, took, now):
    h = esc(rep["host"])
    out = []

    def fam(name, help_, rows):
        out.append(f"# HELP pft_dockerdisk_{name} {help_}")
        out.append(f"# TYPE pft_dockerdisk_{name} gauge")
        for labels, value in rows:
            extra = "".join(f',{k}="{esc(v)}"' for k, v in labels)
            out.append(f'pft_dockerdisk_{name}{{host="{h}"{extra}}} {value}')

    fam("up", "1 when every Docker API query and the statvfs succeeded", [((), 1)])
    fam("query_duration_seconds", "wall time of the Docker API queries", [((), f"{took:.3f}")])
    fam("report_timestamp_seconds", "unix time of this report", [((), int(now))])
    fam("fs_size_bytes", "size of the filesystem holding DockerRootDir", [((), rep["fs_size"])])
    fam("fs_avail_bytes", "bytes available to unprivileged users on that filesystem", [((), rep["fs_avail"])])
    fam("layers_bytes", "LayersSize reported by /system/df (all image layers)", [((), rep["layers_bytes"])])
    img = rep["images"]
    fam("images", "images by state (used/unused/dangling)", [((("state", s),), img[s]["n"]) for s in img])
    fam(
        "image_bytes",
        "sum of image Size by state (shared layers counted per image)",
        [((("state", s),), img[s]["bytes"]) for s in img],
    )
    ctr = rep["containers"]
    fam("containers", "containers by state (running/stopped)", [((("state", s),), ctr[s]["n"]) for s in ctr])
    fam(
        "container_rw_bytes",
        "sum of writable-layer bytes (SizeRw) by state",
        [((("state", s),), ctr[s]["rw"]) for s in ctr],
    )
    vol = rep["volumes"]
    fam(
        "volumes", "volumes by state (in_use: RefCount > 0, dangling: 0)", [((("state", s),), vol[s]["n"]) for s in vol]
    )
    fam("volume_bytes", "sum of known volume sizes by state", [((("state", s),), vol[s]["bytes"]) for s in vol])
    fam("volume_size_unknown", "volumes whose size Docker did not compute (-1)", [((), rep["volume_size_unknown"])])
    bc = rep["build_cache"]
    fam("build_cache_records", "build cache records by state", [((("state", s),), bc[s]["n"]) for s in bc])
    fam("build_cache_bytes", "build cache bytes by state", [((("state", s),), bc[s]["bytes"]) for s in bc])
    rec = rep["reclaimable"]
    fam(
        "reclaimable_bytes",
        "bytes a cleanup of that kind could free (see README for the definitions)",
        [((("kind", k),), rec[k]) for k in (*KINDS, "total")],
    )
    c = (("container", rep["container"]),)
    node = rep["node"]
    fam("node_present", "1 when the node container CONTAINER exists", [(c, int(node["present"]))])
    ms = node["mounts"]
    fam(
        "node_mount_is_volume",
        "1 when the node mount of that role is a Docker volume (sized below), 0 for a bind",
        [((*c, ("role", r)), int(ms[r]["is_volume"])) for r, _ in NODE_ROLES if r in ms],
    )
    fam(
        "node_volume_bytes",
        "size of the node container's volume of that role",
        [((*c, ("role", r)), ms[r]["bytes"]) for r, _ in NODE_ROLES if r in ms and ms[r]["bytes"] is not None],
    )
    return "\n".join(out) + "\n"


def down_text(host):
    return (
        "# HELP pft_dockerdisk_up 1 when every Docker API query and the statvfs succeeded\n"
        "# TYPE pft_dockerdisk_up gauge\n"
        f'pft_dockerdisk_up{{host="{esc(host)}"}} 0\n'
    )


def write_atomic(directory, name, text):
    fd, tmp = tempfile.mkstemp(prefix=f".{name}.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, os.path.join(directory, name))
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def gib(b):
    return f"{b / 1073741824:.2f} GiB"


def print_report(rep, took, out=sys.stdout):
    p = lambda s="": print(s, file=out)
    p(f"pft-dockerdisk report  host={rep['host']}  queries {took:.2f} s")
    p(f"filesystem of DockerRootDir: size {gib(rep['fs_size'])}, available {gib(rep['fs_avail'])}")
    p(f"image layers (LayersSize): {gib(rep['layers_bytes'])}")
    for s, v in rep["images"].items():
        p(f"  images {s:9} {v['n']:4}  size {gib(v['bytes'])}  unique {gib(v['unique'])}")
    for s, v in rep["containers"].items():
        p(f"  containers {s:9} {v['n']:4}  writable layers {gib(v['rw'])}")
    for s, v in rep["volumes"].items():
        p(f"  volumes {s:9} {v['n']:4}  size {gib(v['bytes'])}")
    p(f"  volumes with unknown size: {rep['volume_size_unknown']}")
    for s, v in rep["build_cache"].items():
        p(f"  build cache {s:9} {v['n']:4}  size {gib(v['bytes'])}")
    rec = rep["reclaimable"]
    p("reclaimable: " + ", ".join(f"{k} {gib(rec[k])}" for k in (*KINDS, "total")))
    node = rep["node"]
    if not node["present"]:
        p(f"node container {rep['container']}: MISSING")
    for r, m in node["mounts"].items():
        size = gib(m["bytes"]) if m["bytes"] is not None else "-"
        p(f"node {rep['container']} {r}: {'volume' if m['is_volume'] else 'bind'} {size}")


def main(argv=None):
    ap = argparse.ArgumentParser(prog="pft-dockerdisk", description=__doc__.split("\n")[0])
    ap.add_argument("--conf", default=os.environ.get("PFT_DD_CONF", "/etc/pft-dockerdisk.env"))
    ap.add_argument("--df-file")
    ap.add_argument("--info-file")
    ap.add_argument("--inspect-file")
    ap.add_argument("--statvfs", help=argparse.SUPPRESS)
    ap.add_argument("--now", type=float)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("report")
    r.add_argument("--json", action="store_true")
    sub.add_parser("metrics")
    c = sub.add_parser("collect")
    c.add_argument("--stdout", action="store_true")
    sub.add_parser("version")
    args = ap.parse_args(argv)
    if args.cmd == "version":
        print(f"pft-dockerdisk {VERSION}")
        return 0
    if args.statvfs and not re.match(r"^[0-9]+:[0-9]+$", args.statvfs):
        print("pft-dockerdisk: --statvfs SIZE:AVAIL", file=sys.stderr)
        return 3
    try:
        conf = read_conf(args.conf)
    except (ConfError, OSError) as e:
        print(f"pft-dockerdisk: {e}", file=sys.stderr)
        return 3
    now = args.now if args.now is not None else time.time()
    try:
        df, _info, insp, fs, took = gather(conf, args)
        rep = analyse(conf, df, insp, fs)
        text, rc = metrics(rep, took, now), 0
    except (DockerError, OSError, ValueError) as e:
        print(f"pft-dockerdisk: {e}", file=sys.stderr)
        if args.cmd != "collect":
            return 4
        text, rc = down_text(conf["HOST"]), 1
    if args.cmd == "report":
        if args.json:
            print(json.dumps({**rep, "query_seconds": round(took, 3)}, indent=1, sort_keys=True))
        else:
            print_report(rep, took)
        return 0
    if args.cmd == "metrics":
        sys.stdout.write(text)
        return 0
    size = len(text.encode())
    if size > int(conf["TEXT_MAX_BYTES"]):
        print(
            f"pft-dockerdisk: textfile {size} B is over TEXT_MAX_BYTES {conf['TEXT_MAX_BYTES']}: up 0", file=sys.stderr
        )
        text, rc = down_text(conf["HOST"]), 1
    if args.stdout:
        sys.stdout.write(text)
        return rc
    if conf["HOST"] == "local" or not HOST_RE.match(conf["HOST"]):
        print("pft-dockerdisk: collect needs HOST=validator|sentry in the conf", file=sys.stderr)
        return 3
    try:
        write_atomic(conf["TEXTFILE_DIR"], f"pft_dockerdisk_{conf['HOST']}.prom", text)
    except OSError as e:
        print(f"pft-dockerdisk: cannot write {conf['TEXTFILE_DIR']}: {e}", file=sys.stderr)
        return 1
    return rc


if __name__ == "__main__":
    sys.exit(main())
