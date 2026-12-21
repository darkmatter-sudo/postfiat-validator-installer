#!/usr/bin/python3 -I
"""journalcap_audit: measure and grade journald retention on a Post Fiat node host.

Usage: python3 -I journalcap_audit.py collect [--window-hours H]          (root; prints facts JSON)
       python3 -I journalcap_audit.py grade [--json] FACTS.json            (offline; report + exit code)
       python3 -I journalcap_audit.py audit [--json] [--save-facts FILE]   (collect + grade)
       python3 -I journalcap_audit.py metrics --host NAME [FACTS.json]     (textfile lines; collect when no FACTS)

collect reads only: journal file headers (`journalctl --header`), file sizes, journald config
(`systemd-analyze cat-config`), the vacuum caps of the peer stores, the security archive folder and one window of
entries (`journalctl --since=@T -o json`) counted per identifier. Facts contain numbers only: no file paths, host
names, machine ids or message text. Identifiers outside PUBLIC_IDS are summed into "other".

grade applies the rules in RULES to the facts. Targets come from the facts' "targets" (set at collect time from
/etc/pft-journalcap.env or the defaults below):
  sec_local_days 30   security events kept on this host (live system journal or the compressed archive)
  sec_peer_days 14    the peer's security events kept on this host (received journal or peer archive)
  node_local_days 2   this host's node (postfiatd container) logs
  node_peer_days 2    the peer's node logs
  node_share_max 5    max % of the system journal's window bytes that may come from node identifiers
  fs_use_max 90       max projected filesystem use % when every journal and archive is at its cap

Projected retention of a journal = cap / on-disk rate. The rate is measured from the journal's own files: bytes of
the files whose head is inside the window, over the time those files cover (fallback: whole journal). A journal
that is not at its cap yet is projected forward the same way. An archive's rate comes from its parts in the window
except the oldest part (the apply-time seed while the archive is young). An archive is kept for KEEP_DAYS by its pruner, so
its retention is KEEP_DAYS when CAP >= rate * KEEP_DAYS (else CAP / rate), and it must have a part newer than
archive_max_age_h (default 2 h) or it counts as stopped.

Exit: 0 every rule PASS, 1 at least one rule FAIL, 2 usage error, missing tool or unreadable facts.
"""

import calendar
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

SCHEMA = 1
DAY = 86400
UNITS = {"": 1, "B": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40, "P": 1 << 50, "E": 1 << 60}
DEFAULT_TARGETS = {
    "sec_local_days": 30.0,
    "sec_peer_days": 14.0,
    "node_local_days": 2.0,
    "node_peer_days": 2.0,
    "node_share_max": 5.0,
    "fs_use_max": 90.0,
    "archive_max_age_h": 2.0,
}
# identifiers that may be published by name (all generic system software); every other identifier -> "other"
PUBLIC_IDS = {
    "kernel",
    "audit",
    "sshd",
    "sudo",
    "su",
    "systemd",
    "systemd-logind",
    "systemd-journald",
    "systemd-resolved",
    "systemd-networkd",
    "systemd-timesyncd",
    "systemd-journal-remote",
    "systemd-journal-upload",
    "dockerd",
    "containerd",
    "CRON",
    "cron",
    "ufw",
    "fail2ban-server",
    "auditd",
    "postfiatd",
    "postfiatd-sentry",
    "prometheus",
    "alertmanager",
    "node-exporter",
    "rsyslogd",
    "snapd",
    "apparmor",
    "multipathd",
    "polkitd",
}
SEC_IDS = {"sshd", "sudo", "su", "systemd-logind"}
SEC_TRANSPORTS = {"audit", "kernel"}
ENV_FILE = "/etc/pft-journalcap.env"


# ---------------------------------------------------------------- helpers shared by collect and grade


def parse_size(text):
    """journald size syntax (1024-based K/M/G/T, optional B / iB) -> bytes; None for empty/'infinity'."""
    t = (text or "").strip()
    if not t or t.lower() == "infinity":
        return None
    m = re.fullmatch(r"(\d+(?:\.\d+)?)\s*([KMGTPE]?)(?:i?B)?", t, re.IGNORECASE)
    if not m:
        raise ValueError(f"bad size {text!r}")
    return int(float(m.group(1)) * UNITS[m.group(2).upper()])


def classify(ident, transport, node_ids):
    if ident in node_ids or ident.startswith("pft-logship-dockerlog"):
        return "node"
    if transport in SEC_TRANSPORTS or ident in SEC_IDS:
        return "security"
    return "other"


# ---------------------------------------------------------------- collect (live, root)


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)


def load_env(path=ENV_FILE):
    env = {}
    p = Path(os.environ.get("PFT_JC_ENV", path))
    if p.is_file():
        for line in p.read_text().splitlines():
            m = re.fullmatch(r"\s*([A-Z_][A-Z0-9_]*)=(.*)", line)
            if m:
                env[m.group(1)] = m.group(2).strip().strip('"')
    return env


def journald_conf(journalctl_cfg_name):
    """Last value of each key from `systemd-analyze cat-config systemd/<name>` ([Journal] keys only)."""
    r = run(["systemd-analyze", "cat-config", f"systemd/{journalctl_cfg_name}"])
    conf = {}
    if r.returncode != 0:
        return conf, False
    for line in r.stdout.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";", "[")):
            continue
        k, _, v = line.partition("=")
        conf[k.strip()] = v.strip()
    return conf, True


def header_files(dir_args):
    """[(size_bytes, head_usec, tail_usec)] for every journal file `journalctl --header` lists."""
    r = run(["journalctl", "--header", *dir_args])
    files, cur = [], {}

    def flush():
        if "path" in cur and "head" in cur and "tail" in cur:
            try:
                st = os.stat(cur["path"])
                size = st.st_blocks * 512
            except OSError:
                size = 0
            files.append((size, cur["head"], cur["tail"]))

    for line in r.stdout.splitlines():
        if line.startswith("File path:"):
            flush()
            cur = {"path": line.split(":", 1)[1].strip()}
        else:
            m = re.match(r"(Head|Tail) realtime timestamp:.*\(([0-9a-f]+)\)\s*$", line)
            if m:
                cur[m.group(1).lower()] = int(m.group(2), 16)
    flush()
    return files


def journal_facts(files, cap, now_usec, window_s):
    files = [f for f in files if f[2] > 0]
    if not files:
        return {"present": False, "cap_bytes": cap}
    disk = sum(f[0] for f in files)
    oldest, newest = min(f[1] for f in files), max(f[2] for f in files)
    recent = [f for f in files if f[1] >= now_usec - window_s * 1_000_000]
    w_bytes = sum(f[0] for f in recent)
    w_span = (max(f[2] for f in recent) - min(f[1] for f in recent)) / 1e6 if recent else 0.0
    return {
        "present": True,
        "files": len(files),
        "disk_bytes": disk,
        "cap_bytes": cap,
        "oldest_usec": oldest,
        "newest_usec": newest,
        "window_bytes": w_bytes,
        "window_span_s": round(w_span, 1),
    }


def vacuum_cap(unit_path):
    """--vacuum-size=X from a vacuum service unit; None when the unit is absent."""
    try:
        text = Path(unit_path).read_text()
    except OSError:
        return None
    m = re.search(r"--vacuum-size=(\S+)", text)
    return parse_size(m.group(1)) if m else None


def archive_facts(adir, keep_days, cap, now_usec, window_s):
    """Archive parts are <YYYYmmddTHHMMSSZ>.export.zst; part time = the end of the hour it holds."""
    d = Path(adir)
    if not d.is_dir():
        return {"present": False, "keep_days": keep_days, "cap_bytes": cap}
    parts = []
    for p in d.glob("*.export.zst"):
        try:
            t = time.strptime(p.name[:16], "%Y%m%dT%H%M%SZ")
        except ValueError:
            continue
        parts.append((p.stat().st_blocks * 512, calendar.timegm(t) * 1_000_000))
    if not parts:
        return {"present": False, "keep_days": keep_days, "cap_bytes": cap}
    lo = now_usec - window_s * 1_000_000
    # the oldest part never counts toward the rate: while the archive is younger than the window it is the seed
    # (every security entry the journal still held at apply time, not one hour); in an archive older than the window
    # it lies outside the window anyway. One part alone gives no rate (like a journal with < 1 h of data).
    first = min(p[1] for p in parts)
    recent = [p for p in parts if p[1] >= lo and p[1] != first]
    span = (max(p[1] for p in recent) - min(p[1] for p in recent)) / 1e6 + 3600 if recent else 0.0
    return {
        "present": True,
        "parts": len(parts),
        "disk_bytes": sum(p[0] for p in parts),
        "keep_days": keep_days,
        "cap_bytes": cap,
        "oldest_usec": min(p[1] for p in parts),
        "newest_usec": max(p[1] for p in parts),
        "window_bytes": sum(p[0] for p in recent),
        "window_span_s": round(span, 1),
    }


def window_counts(since_s, node_ids, journalctl_args=()):
    """Entries and JSON bytes per identifier and per class over the window (system journal unless args given)."""
    p = subprocess.Popen(
        ["journalctl", "--no-pager", f"--since=@{since_s}", "-o", "json", *journalctl_args],
        stdout=subprocess.PIPE,
        stdin=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    ids, classes = {}, {"node": [0, 0], "security": [0, 0], "other": [0, 0]}
    for raw in p.stdout:
        try:
            e = json.loads(raw)
        except ValueError:
            continue
        ident = e.get("SYSLOG_IDENTIFIER") or e.get("_COMM") or "-"
        if not isinstance(ident, str):
            ident = "-"
        cls = classify(ident, e.get("_TRANSPORT", ""), node_ids)
        name = ident if ident in PUBLIC_IDS or cls == "node" else "other"
        rec = ids.setdefault((name, cls), [0, 0])
        rec[0] += 1
        rec[1] += len(raw)
        classes[cls][0] += 1
        classes[cls][1] += len(raw)
    p.wait()
    rows = [{"id": k[0], "class": k[1], "entries": v[0], "bytes": v[1]} for k, v in ids.items()]
    rows.sort(key=lambda r: -r["bytes"])
    return rows, {k: {"entries": v[0], "bytes": v[1]} for k, v in classes.items()}


def collect(window_hours, ids_window_s=3600):
    for tool in ("journalctl", "systemd-analyze"):
        if not shutil.which(tool):
            raise SystemExit(f"journalcap: missing tool {tool}")
    env = load_env()
    root = Path(env.get("JOURNAL_ROOT", "/var/log/journal"))
    ns = env.get("NODE_NAMESPACE", "pftnode")
    node_ids = set(env.get("NODE_IDS", "postfiatd postfiatd-sentry").split())
    now = time.time()
    now_usec = int(now * 1_000_000)
    window_s = int(window_hours * 3600)
    vfs = os.statvfs(root)
    fs_size, fs_avail = vfs.f_blocks * vfs.f_frsize, vfs.f_bavail * vfs.f_frsize

    sysconf, ok = journald_conf("journald.conf")
    if not ok:
        raise SystemExit("journalcap: systemd-analyze cat-config failed")
    nsconf, _ = journald_conf(f"journald@{ns}.conf")

    def eff_cap(conf, disk):
        max_use = parse_size(conf.get("SystemMaxUse", ""))
        keep_free = parse_size(conf.get("SystemKeepFree", ""))
        explicit = max_use is not None
        if max_use is None:
            max_use = min(fs_size // 10, 4 << 30)
        if keep_free is None:
            keep_free = min(fs_size * 15 // 100, 4 << 30)
        return min(max_use, max(disk + fs_avail - keep_free, 0)), explicit

    mid = Path("/etc/machine-id").read_text().strip()
    sys_files = header_files(["--directory", str(root / mid)])
    ns_dir = root / f"{mid}.{ns}"
    ns_files = header_files(["--directory", str(ns_dir)]) if ns_dir.is_dir() else []
    rem_files = header_files(["--directory", str(root / "remote")]) if (root / "remote").is_dir() else []
    remn_dir = root / env.get("PEER_NODE_DIR", "remote-pftnode")
    remn_files = header_files(["--directory", str(remn_dir)]) if remn_dir.is_dir() else []

    sys_cap, sys_explicit = eff_cap(sysconf, sum(f[0] for f in sys_files))
    ns_cap, ns_explicit = eff_cap(nsconf, sum(f[0] for f in ns_files))
    rem_cap = vacuum_cap(env.get("PEER_VACUUM_UNIT", "/etc/systemd/system/pft-logship-vacuum.service"))
    remn_cap = vacuum_cap(env.get("PEER_NODE_VACUUM_UNIT", "/etc/systemd/system/pft-journalcap-vacuum-node.service"))

    adir = Path(env.get("ARCHIVE_DIR", "/var/lib/pft-journalcap/archive"))
    keep_l, keep_p = float(env.get("KEEP_DAYS_LOCAL", 35)), float(env.get("KEEP_DAYS_PEER", 16))
    cap_l = parse_size(env.get("ARCHIVE_CAP_LOCAL", "2G"))
    cap_p = parse_size(env.get("ARCHIVE_CAP_PEER", "2G"))

    ids, classes = window_counts(int(now) - min(window_s, ids_window_s), node_ids, ["--directory", str(root / mid)])
    targets = dict(DEFAULT_TARGETS)
    for k in targets:
        if k.upper() in env:
            targets[k] = float(env[k.upper()])
    return {
        "schema": SCHEMA,
        "captured_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
        "now_usec": now_usec,
        "window_hours": window_hours,
        "targets": targets,
        "fs": {"size_bytes": fs_size, "avail_bytes": fs_avail},
        "journald": {
            "Storage": sysconf.get("Storage", "auto"),
            "Seal": sysconf.get("Seal", "yes"),
            "system_cap_explicit": sys_explicit,
            "node_ns": ns,
            "node_ns_cap_explicit": ns_explicit,
        },
        "journals": {
            "system": journal_facts(sys_files, sys_cap, now_usec, window_s),
            "node": journal_facts(ns_files, ns_cap if ns_files else None, now_usec, window_s),
            "peer_system": journal_facts(rem_files, rem_cap, now_usec, window_s),
            "peer_node": journal_facts(remn_files, remn_cap, now_usec, window_s),
        },
        "archives": {
            "local": archive_facts(adir / "local", keep_l, cap_l, now_usec, window_s),
            "peer": archive_facts(adir / "peer", keep_p, cap_p, now_usec, window_s),
        },
        "identifiers_last_hour": ids,
        "classes_last_hour": classes,
    }


# ---------------------------------------------------------------- grade (offline, pure)


def rate_per_day(j):
    """On-disk bytes/day from the window files, else from the whole journal; None if < 1 h of data."""
    if j.get("window_span_s", 0) >= 3600 and j.get("window_bytes", 0) > 0:
        return j["window_bytes"] / j["window_span_s"] * DAY
    span = (j["newest_usec"] - j["oldest_usec"]) / 1e6
    if span >= 3600 and j["disk_bytes"] > 0:
        return j["disk_bytes"] / span * DAY
    return None


def journal_days(j):
    """Projected retention in days of a live journal, None when absent/uncapped/too little data."""
    if not j.get("present") or not j.get("cap_bytes"):
        return None
    r = rate_per_day(j)
    return None if r is None else j["cap_bytes"] / r


def archive_days(a, now_usec, max_age_h):
    """Retention in days of an archive, None when absent or stopped (newest part older than max_age_h)."""
    if not a.get("present") or not a.get("cap_bytes"):
        return None
    if (now_usec - a["newest_usec"]) / 3.6e9 > max_age_h:
        return None
    r = rate_per_day(a)
    if r is None or r <= 0:
        return None
    return a["keep_days"] if a["cap_bytes"] >= r * a["keep_days"] else a["cap_bytes"] / r


def fmt_days(d):
    return "n/a" if d is None else f"{d:.1f} d"


def grade(f):
    if f.get("schema") != SCHEMA:
        raise ValueError(f"unsupported facts schema {f.get('schema')!r}")
    t = {**DEFAULT_TARGETS, **f.get("targets", {})}
    J, A, now = f["journals"], f["archives"], f["now_usec"]
    node_ns_used = J["node"].get("present", False)
    d_sys, d_node = journal_days(J["system"]), journal_days(J["node"])
    d_psys, d_pnode = journal_days(J["peer_system"]), journal_days(J["peer_node"])
    d_al = archive_days(A["local"], now, t["archive_max_age_h"])
    d_ap = archive_days(A["peer"], now, t["archive_max_age_h"])
    cls = f["classes_last_hour"]
    tot = sum(c["bytes"] for c in cls.values())
    share = 100.0 * cls["node"]["bytes"] / tot if tot else 0.0

    def best(*xs):
        xs = [x for x in xs if x is not None]
        return max(xs) if xs else None

    def ge(v, target):
        return v is not None and v >= target - 1e-9

    rules = []

    def rule(rid, ok, measured, need):
        rules.append({"rule": rid, "result": "PASS" if ok else "FAIL", "measured": measured, "need": need})

    jd = f["journald"]
    rule("storage_persistent", jd["Storage"] == "persistent", jd["Storage"], "persistent")
    rule("seal_on", jd["Seal"].lower() in ("yes", "true", "1", "on"), jd["Seal"], "yes")
    rule("system_cap_explicit", bool(jd["system_cap_explicit"]), str(jd["system_cap_explicit"]).lower(), "true")
    rule("node_share_system", share <= t["node_share_max"], f"{share:.1f}%", f"<= {t['node_share_max']:g}%")
    sec_l = best(d_sys, d_al)
    rule("sec_local_days", ge(sec_l, t["sec_local_days"]), fmt_days(sec_l), f">= {t['sec_local_days']:g} d")
    sec_p = best(d_psys, d_ap)
    rule("sec_peer_days", ge(sec_p, t["sec_peer_days"]), fmt_days(sec_p), f">= {t['sec_peer_days']:g} d")
    node_l = d_node if node_ns_used else d_sys
    rule("node_local_days", ge(node_l, t["node_local_days"]), fmt_days(node_l), f">= {t['node_local_days']:g} d")
    node_p = d_pnode if J["peer_node"].get("present") else d_psys
    rule("node_peer_days", ge(node_p, t["node_peer_days"]), fmt_days(node_p), f">= {t['node_peer_days']:g} d")
    if node_ns_used:
        rule(
            "node_ns_cap_explicit",
            bool(jd["node_ns_cap_explicit"]),
            "true" if jd["node_ns_cap_explicit"] else "false",
            "true",
        )
    # worst case: every store at its cap, every archive at its cap
    fs = f["fs"]
    used_now = fs["size_bytes"] - fs["avail_bytes"]
    extra = 0
    for x in (*J.values(), *A.values()):
        if x.get("cap_bytes"):
            extra += max(x["cap_bytes"] - x.get("disk_bytes", 0), 0)
    fs_pct = 100.0 * (used_now + extra) / fs["size_bytes"]
    rule("fs_use_at_caps", fs_pct <= t["fs_use_max"], f"{fs_pct:.1f}%", f"<= {t['fs_use_max']:g}%")

    stores = {
        k: {"days": None if v is None else round(v, 2)}
        for k, v in {
            "system": d_sys,
            "node": d_node,
            "peer_system": d_psys,
            "peer_node": d_pnode,
            "archive_local": d_al,
            "archive_peer": d_ap,
        }.items()
    }
    for k, j in (*J.items(), *(("archive_" + k, a) for k, a in A.items())):
        if j.get("present"):
            r = rate_per_day(j)
            stores[k].update(
                disk_bytes=j["disk_bytes"],
                cap_bytes=j.get("cap_bytes"),
                oldest_age_h=round((now - j["oldest_usec"]) / 3.6e9, 2),
                rate_bytes_per_day=None if r is None else int(r),
            )
    fails = sum(r["result"] == "FAIL" for r in rules)
    return {
        "captured_utc": f.get("captured_utc"),
        "result": "PASS" if fails == 0 else "FAIL",
        "fails": fails,
        "rules": rules,
        "stores": stores,
        "node_share_pct": round(share, 2),
    }


def text_report(rep, facts):
    out = [f"pft-journalcap audit - captured {rep['captured_utc']}"]
    out.append(f"{'store':<15} {'disk':>9} {'cap':>9} {'rate/day':>10} {'oldest':>9} {'projected':>10}")

    def h(n):
        if n is None:
            return "-"
        for u in ("B", "K", "M", "G", "T"):
            if abs(n) < 1024 or u == "T":
                return f"{n:.0f}{u}" if u == "B" else f"{n:.1f}{u}"
            n /= 1024
        return str(n)

    for k, s in rep["stores"].items():
        if "disk_bytes" not in s:
            out.append(f"{k:<15} {'absent':>9}")
            continue
        out.append(
            f"{k:<15} {h(s['disk_bytes']):>9} {h(s['cap_bytes']):>9} {h(s['rate_bytes_per_day']):>10} "
            f"{s['oldest_age_h']:>8.1f}h {fmt_days(s['days']):>10}"
        )
    out.append("identifiers, last hour of the system journal (bytes as JSON):")
    for r in facts["identifiers_last_hour"][:12]:
        out.append(f"  {r['id']:<24} {r['class']:<9} {r['entries']:>8} {h(r['bytes']):>9}")
    for r in rep["rules"]:
        out.append(f"{r['result']:<4} {r['rule']:<22} measured {r['measured']:<10} need {r['need']}")
    out.append(f"RESULT: {rep['result']} fails={rep['fails']}")
    return "\n".join(out)


def metrics_text(rep, facts, host):
    """Prometheus textfile lines (pft_journalcap_*{host=...}); numbers only, every store and rule always present."""
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,31}", host):
        raise ValueError(f"bad host label {host!r}")
    now = facts["now_usec"]
    stores = {**facts["journals"], **{"archive_" + k: v for k, v in facts["archives"].items()}}
    out = []

    def m(name, help_, rows):
        out.append(f"# HELP pft_journalcap_{name} {help_}")
        out.append(f"# TYPE pft_journalcap_{name} gauge")
        for labels, v in rows:
            lab = ",".join([f'host="{host}"'] + [f'{k}="{x}"' for k, x in labels])
            out.append(f"pft_journalcap_{name}{{{lab}}} {v}")

    m("up", "1 if the collector measured every store.", [((), 1)])
    m(
        "store_present",
        "1 if the journal store or archive exists.",
        [((("store", k),), int(bool(v.get("present")))) for k, v in stores.items()],
    )
    m(
        "store_oldest_age_seconds",
        "Age of the oldest entry (journal) or part (archive).",
        [((("store", k),), round((now - v["oldest_usec"]) / 1e6)) for k, v in stores.items() if v.get("present")],
    )
    m(
        "store_newest_age_seconds",
        "Age of the newest entry (journal) or part (archive).",
        [((("store", k),), round((now - v["newest_usec"]) / 1e6)) for k, v in stores.items() if v.get("present")],
    )
    m(
        "store_disk_bytes",
        "Bytes on disk.",
        [((("store", k),), v["disk_bytes"]) for k, v in stores.items() if v.get("present")],
    )
    m(
        "store_cap_bytes",
        "Effective cap in bytes.",
        [((("store", k),), v["cap_bytes"]) for k, v in stores.items() if v.get("cap_bytes")],
    )
    m(
        "store_projected_days",
        "Projected retention in days (cap / measured rate; archives: keep days unless the cap is smaller).",
        [((("store", k),), s["days"]) for k, s in rep["stores"].items() if s["days"] is not None],
    )
    m(
        "rule_ok",
        "1 if the retention rule passes (pft-journalcap audit rules).",
        [((("rule", r["rule"]),), int(r["result"] == "PASS")) for r in rep["rules"]],
    )
    m(
        "node_share_percent",
        "Share of node identifiers in the system journal (recent window).",
        [((), rep["node_share_pct"])],
    )
    return "\n".join(out) + "\n"


def main(argv):
    args = argv[1:]
    if not args or args[0] not in ("collect", "grade", "audit", "metrics"):
        print(__doc__, file=sys.stderr)
        return 2
    mode, rest = args[0], args[1:]
    as_json = "--json" in rest
    rest = [a for a in rest if a != "--json"]
    window, save, path, host = 24.0, None, None, None
    while rest:
        a = rest.pop(0)
        if a == "--window-hours" and rest:
            window = float(rest.pop(0))
        elif a == "--save-facts" and rest:
            save = rest.pop(0)
        elif a == "--host" and rest and mode == "metrics":
            host = rest.pop(0)
        elif mode in ("grade", "metrics") and path is None and not a.startswith("-"):
            path = a
        else:
            print(f"journalcap: bad argument {a!r}", file=sys.stderr)
            return 2
    try:
        if mode == "metrics":
            if host is None:
                print("journalcap: metrics needs --host NAME", file=sys.stderr)
                return 2
            facts = json.loads(Path(path).read_text()) if path else collect(window, ids_window_s=600)
            print(metrics_text(grade(facts), facts, host), end="")
            return 0
        if mode == "grade":
            if path is None:
                print("journalcap: grade needs FACTS.json", file=sys.stderr)
                return 2
            facts = json.loads(Path(path).read_text())
        else:
            facts = collect(window)
            if mode == "collect":
                print(json.dumps(facts, indent=1, sort_keys=True))
                return 0
            if save:
                Path(save).write_text(json.dumps(facts, indent=1, sort_keys=True) + "\n")
        rep = grade(facts)
    except SystemExit as e:
        print(e, file=sys.stderr)
        return 2
    except (OSError, ValueError, KeyError, TypeError) as e:
        print(f"journalcap: cannot grade: {type(e).__name__}: {e}", file=sys.stderr)
        return 2
    print(json.dumps(rep, indent=1, sort_keys=True) if as_json else text_report(rep, facts))
    return 0 if rep["result"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
