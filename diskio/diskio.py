#!/usr/bin/env python3
"""pft-diskio: read-only block-device I/O counters (latency, utilization, queue depth, in-flight) into textfile metrics.

Reads /proc/diskstats, /sys/class/block/<dev>/ (partition, parent, dm/name, slaves/) and stat() of the postfiatd
nodestore folder; writes nothing but its textfile. The textfile carries the kernel's raw counters (seconds and bytes,
monotonic): latency, utilization and queue depth are rates computed by Prometheus (../alerts/diskio.rules.yml), so a
missed run loses no I/O and a counter reset (reboot, device re-created) is handled by rate().
The device holding NODESTORE_PATH (and its parent disk, and the slaves of a dm/md device, recursively) gets
role="nodestore"; every other device matching DEVICES gets role="other".
check --interval N: also sample twice N seconds apart and print per-device r_await/w_await/util/aqu-sz.
Exit 0 = ok, 1 = (--interval only) a device over a latency/saturation threshold with enough I/O,
2 = an input could not be read or parsed (fail closed: pft_diskio_up 0, no device series).
pull --host NAME (validator): runs PULL_SSH + "cat -- REMOTE_DIR/pft_diskio_NAME.prom" (timeout PULL_TIMEOUT),
validates the copy and renames it into TEXTFILE_DIR; exit 0 ok, 1 fetch/write failed, 2 validation failed,
3 usage/config. validate FILE NAME: exit 0 if FILE is an acceptable textfile for host NAME, else 2 + the reason.
Settings: KEY=VALUE lines of the root-owned PFT_DISKIO_CONF (/etc/pft-diskio.env, never sourced; unknown keys are
refused, see pft-diskio.env.example); a variable already set in the environment wins.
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

DEVICES = r"(sd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+)([0-9]+|p[0-9]+)?|dm-[0-9]+|md[0-9]+"
NODESTORE = "/var/lib/docker/volumes/postfiatd_postfiatd-data/_data"
SECTOR = 512
# /proc/diskstats: major minor name + 11 fields (< 4.18), 15 (4.18+, discards) or 17 (5.5+, flushes)
FIELD_COUNTS = (11, 15, 17)
# (index into the fields after the name, metric, kind, scale, help); counters only exist for kernels that have them
FIELDS = (
    (0, "reads_completed_total", "counter", 1, "Reads completed"),
    (1, "reads_merged_total", "counter", 1, "Adjacent reads merged by the block layer"),
    (2, "read_bytes_total", "counter", SECTOR, "Bytes read (sectors x 512)"),
    (3, "read_time_seconds_total", "counter", 0.001, "Time spent by all reads (sum of per-request waits)"),
    (4, "writes_completed_total", "counter", 1, "Writes completed"),
    (5, "writes_merged_total", "counter", 1, "Adjacent writes merged by the block layer"),
    (6, "written_bytes_total", "counter", SECTOR, "Bytes written (sectors x 512)"),
    (7, "write_time_seconds_total", "counter", 0.001, "Time spent by all writes (sum of per-request waits)"),
    (8, "io_in_progress", "gauge", 1, "Requests issued to the device and not yet completed (in flight)"),
    (9, "io_time_seconds_total", "counter", 0.001, "Time the device had I/O in flight (rate = utilization 0..1)"),
    (
        10,
        "io_weighted_time_seconds_total",
        "counter",
        0.001,
        "In-flight count integrated over time (rate = average queue depth, iostat aqu-sz)",
    ),
    (11, "discards_completed_total", "counter", 1, "Discards completed (kernel 4.18+)"),
    (13, "discarded_bytes_total", "counter", SECTOR, "Bytes discarded (kernel 4.18+)"),
    (14, "discard_time_seconds_total", "counter", 0.001, "Time spent by all discards (kernel 4.18+)"),
    (15, "flushes_completed_total", "counter", 1, "Flush requests completed (kernel 5.5+)"),
    (16, "flush_time_seconds_total", "counter", 0.001, "Time spent by all flushes (kernel 5.5+)"),
)


class InputError(Exception):
    pass


def parse_diskstats(text):
    """{name: {"majmin": "M:m", "fields": [int, ...]}}; every line must have the same, known field count."""
    out, count = {}, None
    for n, line in enumerate(text.splitlines(), 1):
        f = line.split()
        if not f:
            continue
        nf = len(f) - 3
        if nf not in FIELD_COUNTS:
            raise InputError(f"diskstats line {n}: {nf} fields after the name (expected one of {FIELD_COUNTS})")
        if count is not None and nf != count:
            raise InputError(f"diskstats line {n}: {nf} fields, earlier lines have {count}")
        count = nf
        if not all(x.isdigit() for x in f[:2] + f[3:]):
            raise InputError(f"diskstats line {n}: a number field is not a non-negative integer")
        if f[2] in out:
            raise InputError(f"diskstats line {n}: device {f[2]} listed twice")
        out[f[2]] = {"majmin": f"{int(f[0])}:{int(f[1])}", "fields": [int(x) for x in f[3:]]}
    if not out:
        raise InputError("diskstats: no device lines")
    return out


class Live:
    def __init__(self, diskstats, sysfs):
        self.diskstats_path, self.sysfs = diskstats, sysfs

    def diskstats(self):
        with open(self.diskstats_path) as fh:
            return fh.read()

    def sysinfo(self, dev):
        # sysfs writes "/" in a device name (cciss/c0d0) as "!"
        d = os.path.join(self.sysfs, "class/block", dev.replace("/", "!"))
        if not os.path.isdir(d):
            raise FileNotFoundError(f"no {d}")
        info = {"partition": os.path.exists(os.path.join(d, "partition")), "parent": None, "dm_name": "", "slaves": []}
        if info["partition"]:
            info["parent"] = os.path.basename(os.path.dirname(os.path.realpath(d))).replace("!", "/")
        if os.path.exists(os.path.join(d, "dm/name")):
            with open(os.path.join(d, "dm/name")) as fh:
                info["dm_name"] = fh.read().strip()
        if os.path.isdir(os.path.join(d, "slaves")):
            info["slaves"] = sorted(s.replace("!", "/") for s in os.listdir(os.path.join(d, "slaves")))
        return info

    def majmin(self, path):
        st = os.stat(path)
        return f"{os.major(st.st_dev)}:{os.minor(st.st_dev)}"


class Fixture:
    """A folder with diskstats, sysfs.json {dev: {partition, parent, dm_name, slaves} | "error"} and
    nodestore.json {path: "M:m" | "error"}."""

    def __init__(self, folder):
        self.folder = folder
        self.docs = {}
        for name in ("sysfs", "nodestore"):
            with open(os.path.join(folder, name + ".json")) as fh:
                self.docs[name] = json.load(fh)

    def diskstats(self):
        with open(os.path.join(self.folder, "diskstats")) as fh:
            return fh.read()

    def sysinfo(self, dev):
        v = self.docs["sysfs"].get(dev)
        if not isinstance(v, dict):
            raise FileNotFoundError(f"sysfs {dev}: {v or 'missing'}")
        return v

    def majmin(self, path):
        v = self.docs["nodestore"].get(path)
        if not isinstance(v, str) or v == "error":
            raise FileNotFoundError(f"stat {path}: {v or 'missing'}")
        return v


def collect(src, devices_re, nodestore_path):
    """Returns (devices, kernel_fields). Raises InputError for anything unreadable or inconsistent (fail closed:
    a partial device list would hide the very disk that is slow)."""
    try:
        stats = parse_diskstats(src.diskstats())
    except OSError as e:
        raise InputError(f"diskstats: {type(e).__name__}: {e}") from e
    by_majmin = {v["majmin"]: k for k, v in stats.items()}
    try:
        ns_majmin = src.majmin(nodestore_path)
    except OSError as e:
        raise InputError(f"nodestore {nodestore_path}: {type(e).__name__}: {e}") from e
    if ns_majmin not in by_majmin:
        raise InputError(f"nodestore {nodestore_path} is on device {ns_majmin}, which is not in /proc/diskstats")
    pick = re.compile(devices_re)
    info, nodestore, todo = {}, set(), [by_majmin[ns_majmin]]

    def sysinfo(dev):
        if dev not in info:
            try:
                info[dev] = src.sysinfo(dev)
            except OSError as e:
                raise InputError(f"device {dev}: sysfs: {e}") from e
        return info[dev]

    while todo:  # the nodestore device, its parent disk, the slaves of a dm/md device, their parents
        dev = todo.pop()
        if dev in nodestore:
            continue
        if dev not in stats:
            raise InputError(f"nodestore chain: device {dev} is not in /proc/diskstats")
        nodestore.add(dev)
        i = sysinfo(dev)
        todo += ([i["parent"]] if i["partition"] else []) + list(i["slaves"])
    out = []
    for dev in sorted(stats):
        if dev not in nodestore and not pick.fullmatch(dev):
            continue
        i = sysinfo(dev)
        out.append(
            {
                "device": dev,
                "majmin": stats[dev]["majmin"],
                "kind": "partition" if i["partition"] else "disk",
                "role": "nodestore" if dev in nodestore else "other",
                "dm_name": i.get("dm_name") or "",
                "fields": stats[dev]["fields"],
            }
        )
    return out, len(next(iter(stats.values()))["fields"])


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def num(v):
    return str(v) if isinstance(v, int) else f"{v:.3f}"


def textfile(devices, kernel_fields, host, now, up, error=""):
    h = f'host="{esc(host)}"'
    lines = [
        "# HELP pft_diskio_up 1 if /proc/diskstats, sysfs and the nodestore device were read and parsed",
        "# TYPE pft_diskio_up gauge",
        f"pft_diskio_up{{{h}}} {1 if up else 0}",
        "# HELP pft_diskio_collect_timestamp_seconds Unix time of the last run",
        "# TYPE pft_diskio_collect_timestamp_seconds gauge",
        f"pft_diskio_collect_timestamp_seconds{{{h}}} {int(now)}",
        "# HELP pft_diskio_read_errors Inputs that could not be read or parsed in the last run (0 or 1)",
        "# TYPE pft_diskio_read_errors gauge",
        f"pft_diskio_read_errors{{{h}}} {1 if error else 0}",
    ]
    if not up:
        return "\n".join(lines) + "\n"
    lines += [
        "# HELP pft_diskio_kernel_fields Fields per /proc/diskstats line (11, 15 with discards, 17 with flushes)",
        "# TYPE pft_diskio_kernel_fields gauge",
        f"pft_diskio_kernel_fields{{{h}}} {kernel_fields}",
        "# HELP pft_diskio_device_info One series per watched device (dm_name = device-mapper name, empty otherwise)",
        "# TYPE pft_diskio_device_info gauge",
    ]

    def lab(d):
        return f'{h},device="{esc(d["device"])}",majmin="{d["majmin"]}",kind="{d["kind"]}",role="{d["role"]}"'

    lines += [f'pft_diskio_device_info{{{lab(d)},dm_name="{esc(d["dm_name"])}"}} 1' for d in devices]
    for idx, metric, kind, scale, text in FIELDS:
        if idx >= kernel_fields:
            continue
        lines += [f"# HELP pft_diskio_{metric} {text}", f"# TYPE pft_diskio_{metric} {kind}"]
        lines += [f"pft_diskio_{metric}{{{lab(d)}}} {num(d['fields'][idx] * scale)}" for d in devices]
    return "\n".join(lines) + "\n"


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".diskio.", dir=d)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def rates(a, b, seconds):
    """iostat-style figures between two samples of the same device list; None where a counter went backwards."""
    out = []
    old = {d["device"]: d for d in a}
    for d in b:
        p = old.get(d["device"])
        if p is None or p["majmin"] != d["majmin"]:
            continue
        x = [n - o for n, o in zip(d["fields"], p["fields"], strict=True)]
        if any(v < 0 for i, v in enumerate(x) if i != 8):
            out.append(dict(d, reset=True))
            continue
        r, w = x[0] / seconds, x[4] / seconds
        out.append(
            dict(
                d,
                reset=False,
                r_s=r,
                w_s=w,
                r_await=(x[3] / 1000 / x[0]) if x[0] else None,
                w_await=(x[7] / 1000 / x[4]) if x[4] else None,
                util=x[9] / 1000 / seconds,
                aqu=x[10] / 1000 / seconds,
            )
        )
    return out


def findings(r, lat, min_ops, util):
    f = []
    if not r["reset"]:
        if r["w_await"] is not None and r["w_s"] >= min_ops and r["w_await"] > lat:
            f.append("WRITE_LATENCY")
        if r["r_await"] is not None and r["r_s"] >= min_ops and r["r_await"] > lat:
            f.append("READ_LATENCY")
        if r["util"] >= util:
            f.append("SATURATED")
    return f


def table(devices, kernel_fields, rows=None, lat=0.1, min_ops=0.5, util=0.9):
    if rows is None:
        out = [f"{'device':10}  {'majmin':7}  {'kind':9}  {'role':9}  {'reads':>12}  {'writes':>12}  inflight  dm_name"]
        for d in devices:
            f = d["fields"]
            out.append(
                f"{d['device']:10}  {d['majmin']:7}  {d['kind']:9}  {d['role']:9}  {f[0]:>12}  {f[4]:>12}  {f[8]:>8}"
                f"  {d['dm_name']}"
            )
        out.append(f"RESULT: {len(devices)} device(s), {kernel_fields} diskstats fields, counters only -> exit 0")
        return "\n".join(out), 0

    def ms(v):
        return "-" if v is None else f"{v * 1000:.1f}"

    head = (
        f"{'device':10}  {'role':9}  {'r/s':>8}  {'w/s':>8}  {'r_await':>8}  {'w_await':>8}  {'util':>6}  {'aqu-sz':>6}"
    )
    out = [head + "  findings"]
    n = 0
    for r in rows:
        if r["reset"]:
            out.append(f"{r['device']:10}  {r['role']:9}  counters went backwards between the samples (reset)")
            continue
        f = findings(r, lat, min_ops, util)
        n += bool(f)
        out.append(
            f"{r['device']:10}  {r['role']:9}  {r['r_s']:8.1f}  {r['w_s']:8.1f}  {ms(r['r_await']):>8}"
            f"  {ms(r['w_await']):>8}  {r['util'] * 100:5.1f}%  {r['aqu']:6.2f}  {','.join(f) or 'ok'}"
        )
    rc = 1 if n else 0
    out.append(
        f"RESULT: {len(rows)} device(s), {n} over a threshold (await > {lat * 1000:g} ms with >= {min_ops:g} ops/s,"
        f" util >= {util * 100:g}%) -> exit {rc}"
    )
    return "\n".join(out), rc


CONF_KEYS = (
    "HOST_LABEL",
    "NODESTORE_PATH",
    "DEVICES",
    "TEXTFILE_DIR",
    "PULL_SSH",
    "PULL_TIMEOUT",
    "REMOTE_DIR",
    "MAX_BYTES",
)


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
SAMPLE_RE = re.compile(r'^pft_diskio_[a-z0-9_]+\{host="([^"]*)"(,[^{}]*)?\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$')
META_RE = re.compile(r"^# (HELP|TYPE) pft_diskio_[a-z0-9_]+ ")


def validate(text, name):
    """None if text is an acceptable pft_diskio textfile for host name, else the first reason."""
    seen = set()
    for n, line in enumerate(text.split("\n"), 1):
        if not line or META_RE.match(line):
            continue
        m = SAMPLE_RE.match(line)
        if not m:
            return f"line {n}: not a pft_diskio_ sample"
        if m.group(1) != name:
            return f'line {n}: first label is not host="{name}"'
        seen.add(line.split("{", 1)[0])
    for need in ("pft_diskio_up", "pft_diskio_collect_timestamp_seconds"):
        if need not in seen:
            return f"no {need} sample"
    return None


def pull(name, env):
    """Copy host name's textfile from the peer through PULL_SSH; returns the exit code."""
    if not HOST_RE.match(name):
        print("pft-diskio: pull needs --host NAME (e.g. sentry)", file=sys.stderr)
        return 3
    if name == env.get("HOST_LABEL", "validator"):
        print(f"pft-diskio: refusing to pull over this host's own textfile ({name})", file=sys.stderr)
        return 3
    cmd = shlex.split(env.get("PULL_SSH", ""))
    timeout, max_bytes = env.get("PULL_TIMEOUT", "20"), env.get("MAX_BYTES", "65536")
    if not cmd or not timeout.isdigit() or int(timeout) < 1 or not max_bytes.isdigit():
        print("pft-diskio: PULL_SSH not set, or bad PULL_TIMEOUT/MAX_BYTES (see /etc/pft-diskio.env)", file=sys.stderr)
        return 3
    remote = os.path.join(env.get("REMOTE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_diskio_{name}.prom")
    try:
        r = subprocess.run(cmd + ["cat", "--", remote], capture_output=True, timeout=int(timeout), check=False)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"pft-diskio: fetch of pft_diskio_{name}.prom failed: {type(e).__name__}", file=sys.stderr)
        return 1
    if r.returncode != 0:
        print(f"pft-diskio: fetch of pft_diskio_{name}.prom failed: rc {r.returncode}", file=sys.stderr)
        return 1
    if len(r.stdout) > int(max_bytes):
        print(f"pft-diskio: validation failed: too big ({len(r.stdout)} bytes)", file=sys.stderr)
        return 2
    try:
        text = r.stdout.decode("utf-8")
    except UnicodeDecodeError:
        print("pft-diskio: validation failed: not UTF-8", file=sys.stderr)
        return 2
    why = validate(text, name)
    if why:
        print(f"pft-diskio: validation failed: {why}", file=sys.stderr)
        return 2
    dest = os.path.join(env.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_diskio_{name}.prom")
    try:
        write_atomic(dest, text)
    except OSError as e:
        print(f"pft-diskio: cannot write {dest}: {e}", file=sys.stderr)
        return 1
    print(f"pulled pft_diskio_{name}.prom ({len(r.stdout)} bytes, valid)")
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    conf = os.environ.get("PFT_DISKIO_CONF", "/etc/pft-diskio.env")
    try:
        load_conf(conf, os.environ, require_root=os.environ.get("PFT_DISKIO_TEST") != "1")
    except (InputError, OSError, UnicodeDecodeError) as e:
        print(f"pft-diskio: {e}", file=sys.stderr)
        return 3
    if argv[:1] == ["pull"]:
        q = argparse.ArgumentParser(prog="pft-diskio pull")
        q.add_argument("--host", default="sentry")
        return pull(q.parse_args(argv[1:]).host, os.environ)
    if argv[:1] == ["validate"]:
        if len(argv) != 3 or not HOST_RE.match(argv[2]):
            print("usage: pft-diskio validate FILE NAME", file=sys.stderr)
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
    p = argparse.ArgumentParser(prog="pft-diskio", description=__doc__.split("\n")[0])
    p.add_argument("cmd", choices=["check"], help="check; also: pull --host NAME, validate FILE NAME")
    p.add_argument("--format", choices=["table", "json"], default="table")
    p.add_argument("--textfile", help="also write Prometheus textfile metrics here (atomic)")
    p.add_argument(
        "--write", action="store_true", help="same as --textfile TEXTFILE_DIR/pft_diskio_HOST.prom (the timer's mode)"
    )
    p.add_argument("--host", default=os.environ.get("HOST_LABEL", "validator"))
    p.add_argument("--nodestore", default=os.environ.get("NODESTORE_PATH", NODESTORE), help="postfiatd db folder")
    p.add_argument("--devices", default=os.environ.get("DEVICES", DEVICES), help="regex (full match) of devices")
    p.add_argument("--interval", type=float, help="sample twice, N seconds apart, and print iostat-style rates")
    p.add_argument("--latency", type=float, default=0.1, help="--interval: await threshold in seconds (0.1)")
    p.add_argument("--min-ops", type=float, default=0.5, help="--interval: ops/s below which await is ignored (0.5)")
    p.add_argument("--util", type=float, default=0.9, help="--interval: utilization threshold 0..1 (0.9)")
    p.add_argument("--diskstats", default="/proc/diskstats")
    p.add_argument("--sysfs", default="/sys")
    p.add_argument("--fixture", help="read diskstats, sysfs.json, nodestore.json from this folder")
    p.add_argument("--now", type=float, help="collection time (epoch seconds; default: now)")
    a = p.parse_args(argv)
    if a.write:
        if a.textfile or not HOST_RE.match(a.host):
            p.error("--write needs a valid --host/HOST_LABEL and no --textfile")
        a.textfile = os.path.join(
            os.environ.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_diskio_{a.host}.prom"
        )
    if a.interval is not None and (a.fixture or not 0 < a.interval <= 300):
        p.error("--interval needs live inputs and 0 < N <= 300")
    now = a.now if a.now is not None else time.time()
    try:
        re.compile(a.devices)
        src = Fixture(a.fixture) if a.fixture else Live(a.diskstats, a.sysfs)
        devices, kfields = collect(src, a.devices, a.nodestore)
    except (InputError, OSError, ValueError, re.error) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        if a.textfile:
            try:
                write_atomic(a.textfile, textfile([], 0, a.host, now, False, str(e)))
            except OSError as w:
                print(f"ERROR: textfile {a.textfile}: {w}", file=sys.stderr)
        return 2
    if a.textfile:
        try:
            write_atomic(a.textfile, textfile(devices, kfields, a.host, now, True))
        except OSError as e:
            # an unwritable textfile is a collector failure (exit 2)
            print(f"ERROR: textfile {a.textfile}: {e}", file=sys.stderr)
            return 2
    rows = None
    if a.interval is not None:
        t0 = time.monotonic()
        time.sleep(a.interval)
        try:
            second, _ = collect(src, a.devices, a.nodestore)
        except (InputError, OSError) as e:
            print(f"ERROR: second sample: {e}", file=sys.stderr)
            return 2
        rows = rates(devices, second, time.monotonic() - t0)
    text, rc = table(devices, kfields, rows, a.latency, a.min_ops, a.util)
    if a.format == "json":
        print(json.dumps({"kernel_fields": kfields, "devices": devices, "rates": rows, "exit": rc}, indent=1))
    else:
        print(text)
    return rc


if __name__ == "__main__":
    sys.exit(main())
