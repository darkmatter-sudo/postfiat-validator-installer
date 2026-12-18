#!/usr/bin/env python3
"""pft-rollbackgc helper: inventory, check and retire stale node rollback containers.

Several add-ons (confine, seccomp, apparmor, coredump, rpcauthz, cluster drills) re-create the node container and
keep the previous one stopped as NAME-pre<tag>-<id> (restart policy no) so they can roll back. Those copies mount
the SAME volumes as the live node (db, config, logs). Nothing ever removed them, and removing one the wrong way
(`docker rm -v`, `docker volume prune`, `docker system prune`) can delete the live node's anonymous log volume.

Commands (run through /usr/local/bin/pft-rollbackgc, which passes --conf):
  list [--json]     every copy of every live container in CONTAINERS, with age, image, mounts and findings
  check             findings summary; exit 0 clean, 1 unsafe copy (running / restart policy not "no"),
                    2 copies eligible for retirement
  metrics           check as Prometheus textfile lines (the wrapper's `collect` writes them)
  retire [--apply]  dry run by default: print the plan. --apply removes ONLY eligible copies, one by one, with
                    `docker rm NAME` (exact name, never -v/-f, never a volume or prune command), then asserts the
                    live container's mounts, the volume list and server_state are unchanged.

A copy is ELIGIBLE when it is stopped, has restart policy "no", is not named as old_container in any current add-on
state file (REF_GLOBS), and is older than RETENTION_DAYS or beyond the KEEP_MAX newest unreferenced copies.
Referenced copies are an add-on's rollback path and are always kept (retire them through that add-on).

Exit codes: 0 ok, 1 unsafe / failed assertion, 2 eligible copies (check) or nothing applied, 3 usage/config,
4 docker unreadable or a retirement refused.
Test hooks: --inspect-file FILE (a `docker inspect` JSON array instead of calling docker), --now EPOCH,
PFT_RBGC_DOCKER (docker binary), PFT_RBGC_STATE_CMD (command printing server_state).
"""

import argparse
import datetime
import glob
import json
import os
import re
import shlex
import subprocess
import sys

VERSION = 1
DEFAULTS = {
    "HOST": "local",
    "CONTAINERS": "postfiatd",
    "RETENTION_DAYS": "3",
    "KEEP_MAX": "1",
    "REF_GLOBS": "/var/lib/pft-apparmor/apply-*.json /var/lib/pft-seccomp/apply-*.json /var/lib/pft-confine/*.json",
    "DOCKER": "docker",
    "STATE_CMD": "",
}
# read by pft-rollbackgc.sh only (collect/pull/validate)
WRAPPER_KEYS = ("TEXTFILE_DIR", "PULL_SSH", "REMOTE_DIR", "PULL_TIMEOUT", "TEXT_MAX_BYTES")
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$")
HOST_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}$")
# NAME-pre<tag>-<id>: <tag> lowercase letters (sc, aa, confine, net, cd, recreate, shutdown, ...), <id> = the
# add-on's UTC stamp or run id (coredump appends -apply/-rollback)
COPY_TAIL_RE = re.compile(r"^-pre([a-z]{1,16})-([0-9A-Za-z][0-9A-Za-z_.-]{0,63})$")
FINDING_KINDS = (
    "eligible_stale",
    "eligible_over_keep_max",
    "unsafe_running",
    "unsafe_restart_policy",
    "referenced",
    "shared_volume",
    "image_differs",
    "dangling_reference",
    "live_missing",
)
FORBIDDEN_RM_FLAGS = ("-v", "--volumes", "-f", "--force", "-l", "--link")
# docker 29.x prints `error: no such object: ID`, docker 20-28 `Error: No such object: ID`
NO_SUCH_OBJECT_RE = re.compile(r"^error: no such object: ([0-9a-f]{12,64})$", re.IGNORECASE)


class ConfError(Exception):
    pass


def read_conf(path):
    conf = dict(DEFAULTS)
    if path and os.path.exists(path):
        st = os.stat(path)
        if st.st_uid != 0 and os.environ.get("PFT_RBGC_TEST") != "1":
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
    if not HOST_RE.match(conf["HOST"]) and conf["HOST"] != "local":
        raise ConfError(f"bad HOST {conf['HOST']!r}")
    names = conf["CONTAINERS"].split()
    if not names or any(not NAME_RE.match(n) for n in names):
        raise ConfError(f"bad CONTAINERS {conf['CONTAINERS']!r}")
    for k in ("RETENTION_DAYS", "KEEP_MAX"):
        if not re.match(r"^[0-9]{1,3}$", conf[k]):
            raise ConfError(f"bad {k} {conf[k]!r} (0-999)")
    return conf


def parse_ts(s):
    """docker RFC 3339 with nanoseconds -> epoch seconds; None for docker's zero time or junk."""
    if not s or s.startswith("0001-01-01"):
        return None
    m = re.match(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:\d{2})$", s)
    if not m:
        return None
    tz = "+00:00" if m.group(2) == "Z" else m.group(2)
    return datetime.datetime.fromisoformat(m.group(1) + tz).timestamp()


def docker_cmd(conf):
    return shlex.split(os.environ.get("PFT_RBGC_DOCKER") or conf["DOCKER"])


def vanished_ids(stderr, listed):
    """IDs that vanished between `docker ps` and `docker inspect`, or None if stderr holds anything else.

    Accepted only when EVERY non-empty stderr line is Docker's "no such object" error (docker 29: `error: no such
    object: ID`, docker 20-28: `Error: No such object: ID`; matched case-insensitively) for an ID that the
    preceding `docker ps` returned. Any other line (daemon down, permission denied, an unknown ID) -> None.
    """
    lines = [x.strip() for x in stderr.splitlines() if x.strip()]
    if not lines:
        return None
    found = []
    for line in lines:
        m = NO_SUCH_OBJECT_RE.match(line)
        if not m or m.group(1) not in listed:
            return None
        found.append(m.group(1))
    return sorted(set(found))


def load_inspect(conf, inspect_file):
    """-> (containers, vanished): the `docker inspect` array of every container `docker ps -a` listed, and the IDs
    that were removed in between (e.g. `docker run --rm` containers that exited). Any other docker error, output
    that is not a JSON array of objects, or an inspect result that does not account for every listed ID exactly
    once raises (fail closed: the caller reports up 0)."""
    if inspect_file:
        with open(inspect_file, encoding="utf-8") as fh:
            return json.load(fh), []
    d = docker_cmd(conf)
    ids = subprocess.run(d + ["ps", "-aq", "--no-trunc"], capture_output=True, text=True, timeout=60, check=False)
    if ids.returncode != 0:
        raise OSError(f"docker ps failed: {ids.stderr.strip()[:200]}")
    idl = ids.stdout.split()
    if not idl:
        return [], []
    out = subprocess.run(d + ["inspect", *idl], capture_output=True, text=True, timeout=120, check=False)
    vanished = []
    if out.returncode != 0:
        vanished = vanished_ids(out.stderr, set(idl))
        if vanished is None:
            raise OSError(f"docker inspect failed: {out.stderr.strip()[:200]}")
    cs = json.loads(out.stdout)
    if not isinstance(cs, list) or not all(isinstance(c, dict) for c in cs):
        raise ValueError("docker inspect output is not a JSON array of objects")
    got = [c.get("Id") for c in cs]
    if len(set(got)) != len(got) or sorted(got + vanished) != sorted(set(idl)):
        raise OSError(
            f"docker inspect returned {len(got)} container(s) + {len(vanished)} vanished for {len(set(idl))} listed ID(s)"
        )
    return cs, vanished


def mounts_of(c):
    """[(type, name-or-source, destination)] sorted; volumes by name, binds by source."""
    res = []
    for m in c.get("Mounts") or []:
        key = m.get("Name") if m.get("Type") == "volume" else m.get("Source")
        res.append((m.get("Type", ""), key or "", m.get("Destination", "")))
    return sorted(res)


def load_refs(conf, ref_globs=None):
    """{old_container: [state file, ...]} from current add-on state files (rolled-back states do not count)."""
    refs = {}
    pats = (ref_globs if ref_globs is not None else conf["REF_GLOBS"]).split()
    for pat in pats:
        for f in sorted(glob.glob(pat)):
            try:
                with open(f, encoding="utf-8") as fh:
                    st = json.load(fh)
            except (OSError, ValueError):
                continue
            if not isinstance(st, dict) or st.get("rolled_back") is True:
                continue
            old = st.get("old_container")
            if isinstance(old, str) and NAME_RE.match(old):
                refs.setdefault(old, []).append(f)
    return refs


def analyse(conf, containers, refs, now, vanished=()):
    by_name = {c.get("Name", "").lstrip("/"): c for c in containers}
    keep_max = int(conf["KEEP_MAX"])
    retention = int(conf["RETENTION_DAYS"]) * 86400
    report = {
        "host": conf["HOST"],
        "now": int(now),
        "retention_days": int(conf["RETENTION_DAYS"]),
        "keep_max": keep_max,
        "live": [],
        "copies": [],
        "dangling": [],
        "vanished": sorted(v[:12] for v in vanished),
    }
    for live in conf["CONTAINERS"].split():
        lc = by_name.get(live)
        lv = {"name": live, "present": lc is not None}
        if lc is not None:
            lv.update(image=lc.get("Image", ""), running=bool(lc.get("State", {}).get("Running")), mounts=mounts_of(lc))
        report["live"].append(lv)
        live_vols = {m[1] for m in lv.get("mounts", []) if m[0] == "volume"}
        copies = []
        for name, c in by_name.items():
            if not name.startswith(live + "-"):
                continue
            m = COPY_TAIL_RE.match(name[len(live) :])
            if not m or any(name.startswith(o + "-") and len(o) > len(live) for o in conf["CONTAINERS"].split()):
                continue
            st = c.get("State", {})
            stopped_at = parse_ts(st.get("FinishedAt")) or parse_ts(c.get("Created")) or now
            mts = mounts_of(c)
            copies.append(
                {
                    "name": name,
                    "live": live,
                    "tag": m.group(1),
                    "id": c.get("Id", "")[:12],
                    "status": st.get("Status", "?"),
                    "running": bool(st.get("Running")),
                    "restart_policy": (c.get("HostConfig", {}).get("RestartPolicy") or {}).get("Name") or "no",
                    "image": c.get("Image", ""),
                    "stopped_at": int(stopped_at),
                    "age_sec": int(max(0, now - stopped_at)),
                    "mounts": mts,
                    "shared_volumes": sorted({x[1] for x in mts if x[0] == "volume"} & live_vols),
                    "referenced_by": refs.get(name, []),
                }
            )
        copies.sort(key=lambda x: (-x["stopped_at"], x["name"]))
        rank = 0
        for cp in copies:
            f = []
            if cp["running"]:
                f.append("unsafe_running")
            if cp["restart_policy"] not in ("no", ""):
                f.append("unsafe_restart_policy")
            if cp["referenced_by"]:
                f.append("referenced")
            if cp["shared_volumes"]:
                f.append("shared_volume")
            if lc is not None and cp["image"] and cp["image"] != lv["image"]:
                f.append("image_differs")
            candidate = not cp["running"] and cp["restart_policy"] in ("no", "") and not cp["referenced_by"]
            if candidate:
                if cp["age_sec"] > retention:
                    f.append("eligible_stale")
                elif rank >= keep_max:
                    f.append("eligible_over_keep_max")
                rank += 1
            cp["findings"] = f
            cp["eligible"] = any(x.startswith("eligible_") for x in f)
            cp["unsafe"] = any(x.startswith("unsafe_") for x in f)
            cp["decision"] = (
                "RETIRE"
                if cp["eligible"]
                else "UNSAFE"
                if cp["unsafe"]
                else "KEEP-referenced"
                if cp["referenced_by"]
                else "KEEP-recent"
            )
        report["copies"].extend(copies)
    for name, files in sorted(refs.items()):
        live = next((lv for lv in conf["CONTAINERS"].split() if name.startswith(lv + "-")), None)
        if live and name not in by_name:
            report["dangling"].append({"name": name, "referenced_by": files})
    report["summary"] = summarise(report)
    return report


def summarise(report):
    s = {k: 0 for k in FINDING_KINDS}
    for cp in report["copies"]:
        for f in cp["findings"]:
            s[f] += 1
    s["dangling_reference"] = len(report["dangling"])
    s["live_missing"] = sum(1 for lv in report["live"] if not lv["present"])
    s["copies"] = len(report["copies"])
    s["eligible"] = sum(1 for cp in report["copies"] if cp["eligible"])
    s["unsafe"] = sum(1 for cp in report["copies"] if cp["unsafe"])
    return s


def check_rc(report):
    s = report["summary"]
    if s["unsafe"] or s["live_missing"]:
        return 1
    if s["eligible"]:
        return 2
    return 0


def fmt_age(sec):
    return f"{sec / 86400:.1f}d"


def print_list(report, out=sys.stdout):
    print(
        f"pft-rollbackgc list - host {report['host']} - RETENTION_DAYS {report['retention_days']} "
        f"KEEP_MAX {report['keep_max']}",
        file=out,
    )
    for lv in report["live"]:
        if not lv["present"]:
            print(f"LIVE {lv['name']} MISSING", file=out)
            continue
        vols = ",".join(m[1][:12] if len(m[1]) == 64 else m[1] for m in lv["mounts"] if m[0] == "volume")
        print(
            f"LIVE {lv['name']} running={str(lv['running']).lower()} image={lv['image'][7:19]} volumes={vols}", file=out
        )
    for cp in report["copies"]:
        refs = ",".join(cp["referenced_by"]) or "-"
        print(
            f"COPY {cp['name']} {cp['decision']} status={cp['status']} restart={cp['restart_policy']} "
            f"age={fmt_age(cp['age_sec'])} image={cp['image'][7:19]} shared_volumes={len(cp['shared_volumes'])} "
            f"ref={refs} findings={','.join(cp['findings']) or '-'}",
            file=out,
        )
    for d in report["dangling"]:
        print(
            f"DANGLING {d['name']} referenced by {','.join(d['referenced_by'])} (container gone: that add-on "
            "cannot roll back)",
            file=out,
        )
    s = report["summary"]
    print(
        f"SUMMARY copies={s['copies']} eligible={s['eligible']} unsafe={s['unsafe']} "
        f"referenced={s['referenced']} dangling={s['dangling_reference']} live_missing={s['live_missing']}",
        file=out,
    )
    if report["vanished"]:
        print(
            f"VANISHED {len(report['vanished'])} container(s) removed between docker ps and docker inspect: "
            + " ".join(report["vanished"]),
            file=out,
        )


def metrics(report):
    h = report["host"]
    lines = []

    def m(name, help_, typ, samples):
        lines.append(f"# HELP pft_rollbackgc_{name} {help_}")
        lines.append(f"# TYPE pft_rollbackgc_{name} {typ}")
        for labels, v in samples:
            lab = ",".join([f'host="{h}"'] + [f'{k}="{val}"' for k, val in labels])
            lines.append(f"pft_rollbackgc_{name}{{{lab}}} {v}")

    m("up", "1 when docker and the state files were read", "gauge", [((), 1)])
    per = []
    for lv in report["live"]:
        cps = [c for c in report["copies"] if c["live"] == lv["name"]]
        per.append((lv["name"], lv["present"], cps))
    m(
        "live_present",
        "1 when the configured live container exists",
        "gauge",
        [((("container", n),), int(p)) for n, p, _ in per],
    )
    m(
        "copies",
        "rollback copies kept for the live container",
        "gauge",
        [((("container", n),), len(c)) for n, _, c in per],
    )
    m(
        "eligible_copies",
        "copies eligible for retirement (stale or over KEEP_MAX, unreferenced, stopped)",
        "gauge",
        [((("container", n),), sum(x["eligible"] for x in c)) for n, _, c in per],
    )
    m(
        "unsafe_copies",
        "copies running or with a restart policy other than no",
        "gauge",
        [((("container", n),), sum(x["unsafe"] for x in c)) for n, _, c in per],
    )
    m(
        "referenced_copies",
        "copies named as old_container in a current add-on state file",
        "gauge",
        [((("container", n),), sum(bool(x["referenced_by"]) for x in c)) for n, _, c in per],
    )
    m(
        "oldest_copy_age_seconds",
        "age of the oldest copy (0 without copies)",
        "gauge",
        [((("container", n),), max([x["age_sec"] for x in c] or [0])) for n, _, c in per],
    )
    s = report["summary"]
    m("findings", "findings by kind", "gauge", [((("kind", k),), s[k]) for k in FINDING_KINDS])
    m(
        "vanished_containers",
        "containers listed by docker ps that were gone at docker inspect (removed in between; not an error)",
        "gauge",
        [((), len(report["vanished"]))],
    )
    m("report_timestamp_seconds", "when the check ran", "gauge", [((), report["now"])])
    return "\n".join(lines) + "\n"


def server_state(conf, live):
    cmd = os.environ.get("PFT_RBGC_STATE_CMD") or conf["STATE_CMD"]
    if cmd:
        argv = shlex.split(cmd)
    else:
        argv = docker_cmd(conf) + [
            "exec",
            live,
            "curl",
            "-s",
            "-m",
            "10",
            "-d",
            '{"method":"server_info"}',
            "http://127.0.0.1:5005",
        ]
    r = subprocess.run(argv, capture_output=True, text=True, timeout=30, check=False)
    try:
        return json.loads(r.stdout)["result"]["info"]["server_state"]
    except (ValueError, KeyError, TypeError):
        return "unknown"


def volume_list(conf):
    r = subprocess.run(
        docker_cmd(conf) + ["volume", "ls", "-q"], capture_output=True, text=True, timeout=60, check=False
    )
    if r.returncode != 0:
        raise OSError("docker volume ls failed")
    return sorted(r.stdout.split())


def snapshot(conf, inspect_file):
    cs, _vanished = load_inspect(conf, inspect_file)
    by = {c.get("Name", "").lstrip("/"): c for c in cs}
    snap = {"volumes": volume_list(conf), "live": {}}
    for live in conf["CONTAINERS"].split():
        c = by.get(live)
        snap["live"][live] = {
            "id": c.get("Id") if c else None,
            "mounts": mounts_of(c) if c else None,
            "running": bool(c and c.get("State", {}).get("Running")),
            "server_state": server_state(conf, live) if c and c.get("State", {}).get("Running") else "stopped",
        }
    return cs, snap


def print_snap(tag, snap, out=sys.stdout):
    print(f"{tag} volumes ({len(snap['volumes'])}): {' '.join(snap['volumes'])}", file=out)
    for live, s in snap["live"].items():
        ms = " ".join(f"{t}:{k}->{d}" for t, k, d in (s["mounts"] or []))
        print(
            f"{tag} live {live} id={(s['id'] or '-')[:12]} running={str(s['running']).lower()} "
            f"server_state={s['server_state']} mounts: {ms}",
            file=out,
        )


def retire(conf, args, out=sys.stdout):
    now = args.now if args.now is not None else datetime.datetime.now(datetime.timezone.utc).timestamp()
    refs = load_refs(conf, args.ref_globs)
    containers, before = snapshot(conf, args.inspect_file)
    report = analyse(conf, containers, refs, now)
    print_snap("BEFORE", before, out)
    plan = [c for c in report["copies"] if c["eligible"]]
    for c in report["copies"]:
        if not c["eligible"]:
            why = (
                "running"
                if c["running"]
                else f"restart policy {c['restart_policy']}"
                if c["unsafe"]
                else f"referenced by {','.join(c['referenced_by'])}"
                if c["referenced_by"]
                else f"within RETENTION_DAYS and KEEP_MAX (age {fmt_age(c['age_sec'])})"
            )
            print(f"REFUSE {c['name']}: {why}", file=out)
    for c in plan:
        print(
            f"PLAN docker rm {c['name']}   ({','.join(x for x in c['findings'] if x.startswith('eligible_'))}, "
            f"age {fmt_age(c['age_sec'])}, shares {len(c['shared_volumes'])} volume(s) with {c['live']})",
            file=out,
        )
    for lv in before["live"].values():
        if lv["running"] and lv["server_state"] not in ("full", "proposing", "validating"):
            print(f"REFUSED: live server_state is {lv['server_state']}, not full/proposing", file=out)
            return 4
    if not plan:
        print("RESULT nothing eligible: no change", file=out)
        return 0
    if not args.apply:
        print(f"RESULT dry run: {len(plan)} copy/copies would be removed (add --apply)", file=out)
        return 2
    d = docker_cmd(conf)
    removed = 0
    for c in plan:
        # re-read the copy right before removing it: same id, still stopped, restart no, still unreferenced
        r = subprocess.run(d + ["inspect", c["name"]], capture_output=True, text=True, timeout=30, check=False)
        try:
            cur = json.loads(r.stdout)[0]
        except (ValueError, IndexError):
            print(f"REFUSED {c['name']}: gone or unreadable before removal", file=out)
            return 4
        cur_refs = load_refs(conf, args.ref_globs)
        if (
            cur.get("Id", "")[:12] != c["id"]
            or cur.get("State", {}).get("Running")
            or ((cur.get("HostConfig", {}).get("RestartPolicy") or {}).get("Name") or "no") != "no"
            or c["name"] in cur_refs
        ):
            print(f"REFUSED {c['name']}: changed since the plan (id/state/restart policy/reference)", file=out)
            return 4
        argv = d + ["rm", c["name"]]
        assert argv[-2] == "rm" and not set(argv[len(d) :]) & set(FORBIDDEN_RM_FLAGS)
        rr = subprocess.run(argv, capture_output=True, text=True, timeout=60, check=False)
        print(f"RM {c['name']} exit={rr.returncode} {rr.stdout.strip()}{rr.stderr.strip()[:200]}", file=out)
        if rr.returncode != 0:
            return 1
        removed += 1
    _, after = snapshot(conf, args.inspect_after_file)
    print_snap("AFTER", after, out)
    ok = True
    if after["volumes"] != before["volumes"]:
        print("ASSERT FAIL volume list changed", file=out)
        ok = False
    for live, b in before["live"].items():
        a = after["live"][live]
        for k in ("id", "mounts", "running", "server_state"):
            if a[k] != b[k]:
                print(f"ASSERT FAIL live {live} {k} changed: {b[k]} -> {a[k]}", file=out)
                ok = False
    if ok:
        print(
            f"ASSERT ok volumes ({len(after['volumes'])}) identical; live id, mounts, running and server_state "
            "unchanged",
            file=out,
        )
    print(f"RESULT removed {removed}/{len(plan)}; assertions {'PASS' if ok else 'FAIL'}", file=out)
    return 0 if ok else 1


def main(argv=None):
    ap = argparse.ArgumentParser(prog="pft-rollbackgc")
    ap.add_argument("--conf", default="/etc/pft-rollbackgc.env")
    ap.add_argument("--inspect-file", help="docker inspect JSON array (tests)")
    ap.add_argument("--inspect-after-file", help="retire: inspect JSON for the AFTER snapshot (tests)")
    ap.add_argument("--ref-globs", help="override REF_GLOBS (tests)")
    ap.add_argument("--now", type=float)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("list")
    p.add_argument("--json", action="store_true")
    sub.add_parser("check")
    sub.add_parser("metrics")
    p = sub.add_parser("retire")
    p.add_argument("--apply", action="store_true")
    sub.add_parser("version")
    args = ap.parse_args(argv)
    if args.cmd == "version":
        print(f"pft-rollbackgc {VERSION}")
        return 0
    try:
        conf = read_conf(args.conf)
    except (ConfError, OSError) as e:
        print(f"pft-rollbackgc: {e}", file=sys.stderr)
        return 3
    if args.cmd == "retire":
        try:
            return retire(conf, args)
        except (OSError, subprocess.TimeoutExpired, ValueError) as e:
            print(f"pft-rollbackgc: {e}", file=sys.stderr)
            return 4
    now = args.now if args.now is not None else datetime.datetime.now(datetime.timezone.utc).timestamp()
    try:
        containers, vanished = load_inspect(conf, args.inspect_file)
        report = analyse(conf, containers, load_refs(conf, args.ref_globs), now, vanished)
    except (OSError, subprocess.TimeoutExpired, ValueError) as e:
        print(f"pft-rollbackgc: {e}", file=sys.stderr)
        return 4
    if args.cmd == "list":
        if args.json:
            print(json.dumps(report, indent=1, sort_keys=True))
        else:
            print_list(report)
        return 0
    if args.cmd == "metrics":
        sys.stdout.write(metrics(report))
        return 0
    print_list(report)
    rc = check_rc(report)
    print(f"RESULT {['OK', 'UNSAFE', 'ELIGIBLE'][rc]} -> exit {rc}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
