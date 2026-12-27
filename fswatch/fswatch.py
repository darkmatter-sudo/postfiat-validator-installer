#!/usr/bin/env python3
"""pft-fswatch: read-only filesystem health check (read-only remounts, inode use, ext4 error counters) into textfile metrics.

Reads /proc/self/mountinfo, /proc/stat (btime), statvfs() of each mount and /sys/fs/ext4/<dev>/; writes nothing but
its textfile. Must run in the host mount namespace: a unit with ProtectSystem= or PrivateTmp= sees its own read-only view.
An ext4 error with errors=remount-ro shuts the filesystem down (writes fail with EROFS), but kernels with the
"don't set SB_RDONLY after filesystem errors" change (6.7+, backported to Ubuntu 5.15.0-217) leave mountinfo, statvfs
and /proc/fs/ext4/<dev>/options at rw: such a filesystem is reported as error_readonly from its ext4 error counters.
Exit 0 = no findings, 1 = findings (read-only, inodes at or above the threshold, ext4 errors recorded),
2 = an input could not be read (fail closed: pft_fswatch_up 0).
pull --host NAME (validator): runs PULL_SSH + "cat -- REMOTE_DIR/pft_fswatch_NAME.prom" (timeout PULL_TIMEOUT),
validates the copy and renames it into TEXTFILE_DIR; exit 0 ok, 1 fetch/write failed, 2 validation failed,
3 usage/config. validate FILE NAME: exit 0 if FILE is an acceptable textfile for host NAME, else 2 + the reason.
Settings: KEY=VALUE lines of the root-owned PFT_FSWATCH_CONF (/etc/pft-fswatch.env, never sourced; unknown keys are
refused, see pft-fswatch.env.example); a variable already set in the environment wins.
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

FSTYPES = "ext4,ext3,ext2,xfs,btrfs,vfat"
EXT4_FILES = ("errors_count", "first_error_time", "last_error_time")


class InputError(Exception):
    pass


def unescape(field):
    # mountinfo escapes space, tab, newline and backslash as \ooo octal
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), field)


def parse_mountinfo(text):
    """One dict per line: mount_id, majmin, root, mountpoint, mount_opts, fstype, source, super_opts."""
    out = []
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        f = line.split(" ")
        try:
            sep = f.index("-", 6)
        except ValueError as e:
            raise InputError(f"mountinfo line {n}: no ' - ' separator") from e
        if len(f) < sep + 4:
            raise InputError(f"mountinfo line {n}: {len(f)} fields")
        out.append(
            {
                "mount_id": f[0],
                "majmin": f[2],
                "root": unescape(f[3]),
                "mountpoint": unescape(f[4]),
                "mount_opts": f[5].split(","),
                "fstype": f[sep + 1],
                "source": unescape(f[sep + 2]),
                "super_opts": f[sep + 3].split(","),
            }
        )
    return out


class Live:
    def __init__(self, mountinfo, sysfs, stat):
        self.mountinfo_path, self.sysfs, self.stat_path = mountinfo, sysfs, stat

    def mountinfo(self):
        with open(self.mountinfo_path) as fh:
            return fh.read()

    def stat(self):
        with open(self.stat_path) as fh:
            return fh.read()

    def devname(self, majmin):
        return os.path.basename(os.readlink(os.path.join(self.sysfs, "dev/block", majmin)))

    def statvfs(self, path):
        st = os.statvfs(path)
        return {"files": st.f_files, "ffree": st.f_ffree}

    def ext4(self, dev):
        d = os.path.join(self.sysfs, "fs/ext4", dev)
        if not os.path.isdir(d):
            return None
        vals = {}
        for name in EXT4_FILES:
            with open(os.path.join(d, name)) as fh:
                vals[name] = int(fh.read().strip())
        return vals


class Fixture:
    """A folder with mountinfo, stat (btime line), devices.json {majmin: name}, statvfs.json {mountpoint: {files, ffree} | "error"},
    ext4.json {dev: {errors_count, first_error_time, last_error_time} | "error"}."""

    def __init__(self, folder):
        self.folder = folder
        self.docs = {}
        for name in ("devices", "statvfs", "ext4"):
            with open(os.path.join(folder, name + ".json")) as fh:
                self.docs[name] = json.load(fh)

    def mountinfo(self):
        with open(os.path.join(self.folder, "mountinfo")) as fh:
            return fh.read()

    def stat(self):
        with open(os.path.join(self.folder, "stat")) as fh:
            return fh.read()

    def devname(self, majmin):
        if majmin not in self.docs["devices"]:
            raise FileNotFoundError(f"no device {majmin}")
        return self.docs["devices"][majmin]

    def statvfs(self, path):
        v = self.docs["statvfs"].get(path)
        if not isinstance(v, dict):
            raise OSError(f"statvfs {path}: {v}")
        return v

    def ext4(self, dev):
        v = self.docs["ext4"].get(dev)
        if v == "error":
            raise OSError(f"ext4 {dev}: unreadable")
        return v


def boot_time(text):
    for line in text.splitlines():
        if line.startswith("btime "):
            return int(line.split()[1])
    raise InputError("stat: no btime line")


def collect(src, fstypes, expected_ro, inode_threshold):
    """Returns (mounts, filesystems, errors). Never raises for a single bad mount: it is counted in errors."""
    try:
        rows = parse_mountinfo(src.mountinfo())
        btime = boot_time(src.stat())
    except OSError as e:
        raise InputError(f"mountinfo/stat: {type(e).__name__}: {e}") from e
    rows = [r for r in rows if r["fstype"] in fstypes]
    if not rows:
        raise InputError(f"mountinfo: no mount of type {','.join(sorted(fstypes))}")
    errors, mounts, filesystems = [], [], {}
    for r in rows:
        try:
            dev = src.devname(r["majmin"])
        except OSError as e:
            errors.append(f"{r['mountpoint']}: device {r['majmin']}: {e}")
            continue
        ro = "ro" in r["mount_opts"] or "ro" in r["super_opts"]
        expected = bool(expected_ro and re.fullmatch(expected_ro, r["mountpoint"]))
        mounts.append(
            {
                "mountpoint": r["mountpoint"],
                "device": dev,
                "fstype": r["fstype"],
                "readonly": ro,
                "readonly_mount": "ro" in r["mount_opts"],
                "readonly_super": "ro" in r["super_opts"],
                "expected_ro": expected,
            }
        )
        if dev in filesystems:
            continue
        fs = {"device": dev, "fstype": r["fstype"], "mountpoint": r["mountpoint"], "error_readonly": False}
        try:
            st = src.statvfs(r["mountpoint"])
            fs["inodes_total"], fs["inodes_free"] = st["files"], st["ffree"]
        except OSError as e:
            errors.append(f"{r['mountpoint']}: statvfs: {e}")
            continue
        fs["inodes_used_ratio"] = (
            (fs["inodes_total"] - fs["inodes_free"]) / fs["inodes_total"] if fs["inodes_total"] > 0 else None
        )
        if r["fstype"] == "ext4":
            try:
                fs["ext4"] = src.ext4(dev)
            except (OSError, ValueError) as e:
                errors.append(f"{dev}: ext4 sysfs: {e}")
                continue
            if fs["ext4"] is None:
                errors.append(f"{dev}: ext4 sysfs folder missing")
                continue
            # shut down by an error recorded since boot (an older error survives in the superblock until e2fsck)
            fs["error_readonly"] = "errors=remount-ro" in r["super_opts"] and fs["ext4"]["last_error_time"] >= btime
        filesystems[dev] = fs
    for fs in filesystems.values():
        f = []
        if fs["error_readonly"]:
            f.append("ERROR_READONLY")
        if any(m["readonly"] and not m["expected_ro"] for m in mounts if m["device"] == fs["device"]):
            f.append("READONLY")
        if fs["inodes_used_ratio"] is not None and fs["inodes_used_ratio"] >= inode_threshold:
            f.append("INODES")
        if fs.get("ext4") and fs["ext4"]["errors_count"] > 0:
            f.append("EXT4_ERRORS")
        fs["findings"] = f
    return mounts, list(filesystems.values()), errors


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def textfile(mounts, filesystems, errors, host, now, up):
    h = f'host="{esc(host)}"'
    lines = [
        "# HELP pft_fswatch_up 1 if mountinfo, every statvfs() and every ext4 sysfs folder were read",
        "# TYPE pft_fswatch_up gauge",
        f"pft_fswatch_up{{{h}}} {1 if up else 0}",
        "# HELP pft_fswatch_collect_timestamp_seconds Unix time of the last run",
        "# TYPE pft_fswatch_collect_timestamp_seconds gauge",
        f"pft_fswatch_collect_timestamp_seconds{{{h}}} {int(now)}",
        "# HELP pft_fswatch_read_errors Inputs that could not be read in the last run",
        "# TYPE pft_fswatch_read_errors gauge",
        f"pft_fswatch_read_errors{{{h}}} {len(errors)}",
    ]
    if mounts:
        lines += [
            "# HELP pft_fswatch_readonly 1 if the mount or its superblock is read-only (errors=remount-ro sets the superblock)",
            "# TYPE pft_fswatch_readonly gauge",
        ]
        for m in mounts:
            lab = (
                f'{h},mountpoint="{esc(m["mountpoint"])}",device="{esc(m["device"])}",fstype="{esc(m["fstype"])}",'
                f'expected="{"yes" if m["expected_ro"] else "no"}"'
            )
            lines.append(f"pft_fswatch_readonly{{{lab}}} {1 if m['readonly'] else 0}")
    if filesystems:

        def lab(fs):
            return f'{h},device="{esc(fs["device"])}",fstype="{esc(fs["fstype"])}",mountpoint="{esc(fs["mountpoint"])}"'

        lines += ["# HELP pft_fswatch_inodes Inodes of the filesystem (0 = not reported)"]
        lines += ["# TYPE pft_fswatch_inodes gauge"]
        lines += [f"pft_fswatch_inodes{{{lab(fs)}}} {fs['inodes_total']}" for fs in filesystems]
        lines += ["# HELP pft_fswatch_inodes_free Free inodes of the filesystem"]
        lines += ["# TYPE pft_fswatch_inodes_free gauge"]
        lines += [f"pft_fswatch_inodes_free{{{lab(fs)}}} {fs['inodes_free']}" for fs in filesystems]
        lines += ["# HELP pft_fswatch_inodes_used_ratio Used share of the inodes, 0..1 (absent when total is 0)"]
        lines += ["# TYPE pft_fswatch_inodes_used_ratio gauge"]
        lines += [
            f"pft_fswatch_inodes_used_ratio{{{lab(fs)}}} {fs['inodes_used_ratio']:.6f}"
            for fs in filesystems
            if fs["inodes_used_ratio"] is not None
        ]
        ext4 = [fs for fs in filesystems if fs.get("ext4")]
        if ext4:
            for name, metric, text in (
                (
                    "errors_count",
                    "ext4_errors",
                    "Errors recorded in the ext4 superblock (s_error_count, survives reboots)",
                ),
                (
                    "first_error_time",
                    "ext4_first_error_time_seconds",
                    "Unix time of the first recorded ext4 error (0 = none)",
                ),
                (
                    "last_error_time",
                    "ext4_last_error_time_seconds",
                    "Unix time of the last recorded ext4 error (0 = none)",
                ),
            ):
                lines += [f"# HELP pft_fswatch_{metric} {text}", f"# TYPE pft_fswatch_{metric} gauge"]
                lines += [f"pft_fswatch_{metric}{{{lab(fs)}}} {fs['ext4'][name]}" for fs in ext4]
            lines += [
                (
                    "# HELP pft_fswatch_error_readonly 1 if errors=remount-ro and an ext4 error was recorded since boot"
                    " (the filesystem refuses writes even where mountinfo still says rw)"
                ),
                "# TYPE pft_fswatch_error_readonly gauge",
            ]
            lines += [f"pft_fswatch_error_readonly{{{lab(fs)}}} {1 if fs['error_readonly'] else 0}" for fs in ext4]
    return "\n".join(lines) + "\n"


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".fswatch.", dir=d)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def table(mounts, filesystems, errors):
    rows = [f"{'device':12}  {'fstype':6}  {'inodes used':>11}  {'ext4 errors':>11}  findings  mountpoints (ro flag)"]
    for fs in filesystems:
        used = "-" if fs["inodes_used_ratio"] is None else f"{fs['inodes_used_ratio'] * 100:.2f}%"
        errs = str(fs["ext4"]["errors_count"]) if fs.get("ext4") else "-"
        mps = " ".join(
            f"{m['mountpoint']}({'ro' if m['readonly'] else 'rw'}{', expected' if m['expected_ro'] else ''})"
            for m in mounts
            if m["device"] == fs["device"]
        )
        rows.append(
            f"{fs['device']:12}  {fs['fstype']:6}  {used:>11}  {errs:>11}  {','.join(fs['findings']) or 'ok':8}  {mps}"
        )
    for e in errors:
        rows.append(f"READ ERROR: {e}")
    n = sum(1 for fs in filesystems if fs["findings"])
    rc = 2 if errors else (1 if n else 0)
    rows.append(
        f"RESULT: {len(filesystems)} filesystem(s), {n} with findings, {len(errors)} read error(s) -> exit {rc}"
    )
    return "\n".join(rows)


CONF_KEYS = (
    "HOST_LABEL",
    "FSTYPES",
    "EXPECTED_RO",
    "INODE_THRESHOLD",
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
SAMPLE_RE = re.compile(r'^pft_fswatch_[a-z0-9_]+\{host="([^"]*)"(,[^{}]*)?\} -?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$')
META_RE = re.compile(r"^# (HELP|TYPE) pft_fswatch_[a-z0-9_]+ ")


def validate(text, name):
    """None if text is an acceptable pft_fswatch textfile for host name, else the first reason."""
    seen = set()
    for n, line in enumerate(text.split("\n"), 1):
        if not line or META_RE.match(line):
            continue
        m = SAMPLE_RE.match(line)
        if not m:
            return f"line {n}: not a pft_fswatch_ sample"
        if m.group(1) != name:
            return f'line {n}: first label is not host="{name}"'
        seen.add(line.split("{", 1)[0])
    for need in ("pft_fswatch_up", "pft_fswatch_collect_timestamp_seconds"):
        if need not in seen:
            return f"no {need} sample"
    return None


def pull(name, env):
    """Copy host name's textfile from the peer through PULL_SSH; returns the exit code."""
    if not HOST_RE.match(name):
        print("pft-fswatch: pull needs --host NAME (e.g. sentry)", file=sys.stderr)
        return 3
    if name == env.get("HOST_LABEL", "validator"):
        print(f"pft-fswatch: refusing to pull over this host's own textfile ({name})", file=sys.stderr)
        return 3
    cmd = shlex.split(env.get("PULL_SSH", ""))
    timeout, max_bytes = env.get("PULL_TIMEOUT", "20"), env.get("MAX_BYTES", "65536")
    if not cmd or not timeout.isdigit() or int(timeout) < 1 or not max_bytes.isdigit():
        print(
            "pft-fswatch: PULL_SSH not set, or bad PULL_TIMEOUT/MAX_BYTES (see /etc/pft-fswatch.env)", file=sys.stderr
        )
        return 3
    remote = os.path.join(env.get("REMOTE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_fswatch_{name}.prom")
    try:
        r = subprocess.run(cmd + ["cat", "--", remote], capture_output=True, timeout=int(timeout), check=False)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"pft-fswatch: fetch of pft_fswatch_{name}.prom failed: {type(e).__name__}", file=sys.stderr)
        return 1
    if r.returncode != 0:
        print(f"pft-fswatch: fetch of pft_fswatch_{name}.prom failed: rc {r.returncode}", file=sys.stderr)
        return 1
    if len(r.stdout) > int(max_bytes):
        print(f"pft-fswatch: validation failed: too big ({len(r.stdout)} bytes)", file=sys.stderr)
        return 2
    try:
        text = r.stdout.decode("utf-8")
    except UnicodeDecodeError:
        print("pft-fswatch: validation failed: not UTF-8", file=sys.stderr)
        return 2
    why = validate(text, name)
    if why:
        print(f"pft-fswatch: validation failed: {why}", file=sys.stderr)
        return 2
    dest = os.path.join(env.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_fswatch_{name}.prom")
    try:
        write_atomic(dest, text)
    except OSError as e:
        print(f"pft-fswatch: cannot write {dest}: {e}", file=sys.stderr)
        return 1
    print(f"pulled pft_fswatch_{name}.prom ({len(r.stdout)} bytes, valid)")
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    conf = os.environ.get("PFT_FSWATCH_CONF", "/etc/pft-fswatch.env")
    try:
        load_conf(conf, os.environ, require_root=os.environ.get("PFT_FSWATCH_TEST") != "1")
    except (InputError, OSError, UnicodeDecodeError) as e:
        print(f"pft-fswatch: {e}", file=sys.stderr)
        return 3
    if argv[:1] == ["pull"]:
        q = argparse.ArgumentParser(prog="pft-fswatch pull")
        q.add_argument("--host", default="sentry")
        return pull(q.parse_args(argv[1:]).host, os.environ)
    if argv[:1] == ["validate"]:
        if len(argv) != 3 or not HOST_RE.match(argv[2]):
            print("usage: pft-fswatch validate FILE NAME", file=sys.stderr)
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
    p = argparse.ArgumentParser(prog="pft-fswatch", description=__doc__.split("\n")[0])
    p.add_argument("cmd", choices=["check"], help="check; also: pull --host NAME, validate FILE NAME")
    p.add_argument("--format", choices=["table", "json"], default="table")
    p.add_argument("--textfile", help="also write Prometheus textfile metrics here (atomic)")
    p.add_argument(
        "--write", action="store_true", help="same as --textfile TEXTFILE_DIR/pft_fswatch_HOST.prom (the timer's mode)"
    )
    p.add_argument("--host", default=os.environ.get("HOST_LABEL", "validator"))
    p.add_argument("--fstypes", default=os.environ.get("FSTYPES", FSTYPES), help=f"comma list (default {FSTYPES})")
    p.add_argument(
        "--expected-ro",
        default=os.environ.get("EXPECTED_RO", ""),
        help="regex (full match) of mountpoints that are read-only on purpose (default: none)",
    )
    p.add_argument(
        "--inode-threshold", type=float, default=float(os.environ.get("INODE_THRESHOLD", "0.90")), help="0..1"
    )
    p.add_argument("--mountinfo", default="/proc/self/mountinfo")
    p.add_argument("--sysfs", default="/sys")
    p.add_argument("--stat", default="/proc/stat")
    p.add_argument("--fixture", help="read mountinfo, devices.json, statvfs.json, ext4.json from this folder")
    p.add_argument("--now", type=float, help="collection time (epoch seconds; default: now)")
    a = p.parse_args(argv)
    if a.write:
        if a.textfile or not HOST_RE.match(a.host):
            p.error("--write needs a valid --host/HOST_LABEL and no --textfile")
        a.textfile = os.path.join(
            os.environ.get("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile"), f"pft_fswatch_{a.host}.prom"
        )
    now = a.now if a.now is not None else time.time()
    fstypes = {t for t in a.fstypes.split(",") if t}
    try:
        src = Fixture(a.fixture) if a.fixture else Live(a.mountinfo, a.sysfs, a.stat)
        mounts, filesystems, errors = collect(src, fstypes, a.expected_ro, a.inode_threshold)
    except (InputError, OSError, ValueError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        if a.textfile:
            try:
                write_atomic(a.textfile, textfile([], [], [str(e)], a.host, now, False))
            except OSError as w:
                print(f"ERROR: textfile {a.textfile}: {w}", file=sys.stderr)
        return 2
    up = not errors
    if a.textfile:
        try:
            write_atomic(a.textfile, textfile(mounts, filesystems, errors, a.host, now, up))
        except OSError as e:
            # an unwritable textfile is a collector failure (exit 2), never a finding (exit 1)
            print(f"ERROR: textfile {a.textfile}: {e}", file=sys.stderr)
            return 2
    rc = 2 if errors else (1 if any(fs["findings"] for fs in filesystems) else 0)
    if a.format == "json":
        print(json.dumps({"mounts": mounts, "filesystems": filesystems, "errors": errors, "exit": rc}, indent=1))
    else:
        print(table(mounts, filesystems, errors))
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    return rc


if __name__ == "__main__":
    sys.exit(main())
