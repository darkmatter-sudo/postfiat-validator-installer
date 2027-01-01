#!/usr/bin/env python3
"""Guarded renewal of /etc/pft-imagescan.accept lines (stdlib only; reuses imagescan_lib's accept parser).

  status [--public]                    read-only: one row per accept line (days left, due, guard results)
  renew [--dry-run] [--days N] [--window-days W]
                                       renew every DUE line (days left <= W, lapsed lines included) whose five
                                       guards all pass, to today + N days (UTC); refuse the others
  metrics                              textfile series (days left, last renew result) for the host

Guards (all must pass; a missing or stale input fails closed):
  G1 scan_fresh       last-scan.json is at most --max-input-age-hours old
  G2 image_in_use     the line's image prefix matches exactly one scanned image, and a container runs it
  G3 finding_present  the finding ID is still reported for that image (gone: delete the line, do not renew it)
  G4 not_critical     no finding with that ID on that image is critical
  G5 tag_current      pft-upstreamwatch's last report (same age limit) lists that image ID with digest_state
                      current: the registry tag names no newer image

Cap: N is 1..90 and the new date never exceeds the 90-day limit load_accept enforces; a renewal never shortens a
line. The rewrite keeps every other byte (comments, other lines, line endings), takes a backup, re-parses the result,
keeps mode/owner and replaces the file by rename. Each due line gets one JSONL decision record. Records, metrics and
--public output name a line by an HMAC of its image prefix + finding ID keyed with --keyfile (/etc/machine-id), never
by advisory ID or image ID.
Exit: 0 = no line refused, 1 = at least one due line refused, 2 = usage / malformed input / I/O error / busy.
"""
import argparse
import fcntl
import hashlib
import hmac
import json
import os
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import imagescan_lib as L

DAY = 86400
CAP_DAYS = 90
GUARDS = ("scan_fresh", "image_in_use", "finding_present", "not_critical", "tag_current")


class Bad(Exception):
    pass


def line_key(secret, img, fid):
    return hmac.new(secret, f"{img}\0{fid}".encode(), hashlib.sha256).hexdigest()[:12]


def read_secret(path):
    try:
        with open(path, "rb") as f:
            s = f.read().strip()
    except OSError as ex:
        raise Bad(f"keyfile {path}: {ex.strerror}") from None
    if len(s) < 16:
        raise Bad(f"keyfile {path}: fewer than 16 bytes")
    return s


def until_epoch(date):
    return int(datetime.strptime(date, "%Y-%m-%d").replace(tzinfo=timezone.utc).timestamp())


def parse_accept(path, now):
    """-> (raw lines keepends, [entry]); raises Bad on anything load_accept would refuse."""
    try:
        L.load_accept(path, now)
    except L.Bad as ex:
        raise Bad(str(ex)) from None
    with open(path, newline="") as f:
        raw = f.readlines()
    entries = []
    for i, line in enumerate(raw):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = L.ACCEPT_RE.match(s)
        off = line.index(s) + m.start("until")
        entries.append({"idx": i, "line": i + 1, "img": m.group("img"), "id": m.group("id"),
                        "until": m.group("until"), "date_at": off,
                        "days_left": round((until_epoch(m.group("until")) + DAY - now) / DAY, 2)})
    return raw, entries


def load_json(path):
    if not path:
        return None, "not configured"
    try:
        with open(path) as f:
            return json.load(f), ""
    except FileNotFoundError:
        return None, f"{os.path.basename(path)} absent"
    except (OSError, ValueError) as ex:
        return None, f"{os.path.basename(path)} unreadable ({type(ex).__name__})"


def releases(report):
    r = (report or {}).get("release")
    return r if isinstance(r, list) else [r] if isinstance(r, dict) else []


def guards(e, scan, scan_why, upstream, up_why, now, max_age):
    """-> [(guard, ok, reason)] in GUARDS order; every guard is evaluated (the record shows all of them)."""
    out = []
    ts = (scan or {}).get("generated_at")
    if scan is None:
        out.append(("scan_fresh", False, scan_why))
    elif not isinstance(ts, int) or now - ts > max_age or ts > now + 300:
        out.append(("scan_fresh", False, f"scan age {'?' if not isinstance(ts, int) else now - ts} s > {max_age} s"))
    else:
        out.append(("scan_fresh", True, f"scan age {now - ts} s"))
    ims = [im for im in (scan or {}).get("images", []) if im["image_id"].removeprefix("sha256:").startswith(e["img"])]
    im = ims[0] if len(ims) == 1 else None
    if im is None:
        out.append(("image_in_use", False, f"prefix matches {len(ims)} scanned image(s), need 1"))
    elif not im.get("in_use"):
        out.append(("image_in_use", False, "image not run by any container"))
    else:
        out.append(("image_in_use", True, "one image, in use"))
    hits = [f for f in (im or {}).get("findings", []) if f["id"] == e["id"]]
    out.append(("finding_present", bool(hits), f"{len(hits)} finding(s) with this ID" if hits else
                "finding no longer reported: delete the line"))
    crit = [f for f in hits if f.get("severity") == "critical"]
    out.append(("not_critical", bool(hits) and not crit,
                "critical: operator decision needed" if crit else "no finding to rate" if not hits else
                "severity " + ",".join(sorted({f.get("severity", "?") for f in hits}))))
    up_ts = (upstream or {}).get("generated_epoch")
    if upstream is None:
        out.append(("tag_current", False, up_why))
    elif not isinstance(up_ts, int) or now - up_ts > max_age or up_ts > now + 300:
        out.append(("tag_current", False,
                    f"upstream report age {'?' if not isinstance(up_ts, int) else now - up_ts} s > {max_age} s"))
    else:
        rel = [r for r in releases(upstream) if im and r.get("image_id") == im["image_id"]]
        states = sorted({r.get("digest_state", "?") for r in rel})
        ok = bool(rel) and states == ["current"]
        out.append(("tag_current", ok, "registry tag names this image" if ok else
                    f"digest_state {','.join(states)}" if rel else "image not in the upstream release list"))
    return out


def decide(entries, scan, scan_why, upstream, up_why, now, days, window, max_age):
    today = datetime.fromtimestamp(now, timezone.utc).date()
    new = (today + timedelta(days=days)).isoformat()
    for e in entries:
        e["due"] = e["days_left"] <= window
        e["guards"] = guards(e, scan, scan_why, upstream, up_why, now, max_age)
        if not e["due"]:
            e["decision"] = "not_due"
        elif until_epoch(new) <= until_epoch(e["until"]):
            e["decision"] = "no_extension"
        elif all(ok for _, ok, _ in e["guards"]):
            e["decision"] = "renew"
            e["new_until"] = new
        else:
            e["decision"] = "refused"
    return entries


def rewrite(path, raw, entries, backup_dir, now):
    """Atomic in-place replacement of the renewed lines' date token; -> backup path."""
    out = list(raw)
    for e in entries:
        if e["decision"] == "renew":
            line, at = out[e["idx"]], e["date_at"]
            assert line[at:at + 10] == e["until"], "date token moved"
            out[e["idx"]] = line[:at] + e["new_until"] + line[at + 10:]
    st = os.stat(path)
    os.makedirs(backup_dir, mode=0o700, exist_ok=True)
    backup = os.path.join(backup_dir, f"accept.{now}")
    with open(backup, "x", newline="") as f:
        f.writelines(raw)
    os.chmod(backup, 0o600)
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".pft-imagescan.accept.", dir=d)
    try:
        with os.fdopen(fd, "w", newline="") as f:
            f.writelines(out)
            f.flush()
            os.fsync(f.fileno())
        _, check = parse_accept(tmp, now)
        before = [(e["img"], e["id"]) for e in entries]
        if [(c["img"], c["id"]) for c in check] != before:
            raise Bad("rewrite changed the set of accepted findings")
        os.chmod(tmp, st.st_mode & 0o7777)
        if os.geteuid() == 0:
            os.chown(tmp, st.st_uid, st.st_gid)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    dfd = os.open(d, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
    return backup


def row(e, secret, public):
    name = f"key={line_key(secret, e['img'], e['id'])}" if public else f"{e['img'][:12]} {e['id']}"
    failed = [g for g, ok, _ in e["guards"] if not ok]
    gs = "guards ok" if not failed else "guards FAIL " + ",".join(failed)
    tail = f" -> {e['new_until']}" if e.get("new_until") else ""
    return f"line {e['line']:>3} {name} until {e['until']} days_left {e['days_left']:g} {e['decision']}{tail} ({gs})"


def record(e, secret, now, dry, host):
    return {"ts": now, "host": host, "dry_run": dry, "line": e["line"], "key": line_key(secret, e["img"], e["id"]),
            "until": e["until"], "new_until": e.get("new_until", ""), "days_left": e["days_left"],
            "decision": e["decision"], "guards": {g: {"ok": ok, "why": why} for g, ok, why in e["guards"]}}


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def metrics(entries, secret, host, last):
    h = esc(host)
    out = ["# HELP pft_imagescan_accept_days_left Days until an accept line lapses (negative: lapsed).",
           "# TYPE pft_imagescan_accept_days_left gauge"]
    out += [f'pft_imagescan_accept_days_left{{host="{h}",key="{line_key(secret, e["img"], e["id"])}"}} '
            f'{e["days_left"]:g}' for e in entries]
    out += ["# HELP pft_imagescan_accept_lines Lines in the accept file.",
            "# TYPE pft_imagescan_accept_lines gauge", f'pft_imagescan_accept_lines{{host="{h}"}} {len(entries)}']
    if entries:
        out += ["# HELP pft_imagescan_accept_min_days_left Smallest days_left of all accept lines.",
                "# TYPE pft_imagescan_accept_min_days_left gauge",
                f'pft_imagescan_accept_min_days_left{{host="{h}"}} {min(e["days_left"] for e in entries):g}']
    if last:
        for n, help_ in (("renewed", "Lines renewed by the last non-dry renew run."),
                         ("refused", "Due lines refused by the last non-dry renew run."),
                         ("last_run_timestamp_seconds", "End of the last non-dry renew run.")):
            out += [f"# HELP pft_imagescan_accept_renew_{n} {help_}", f"# TYPE pft_imagescan_accept_renew_{n} gauge",
                    f'pft_imagescan_accept_renew_{n}{{host="{h}"}} {int(last[n])}']
    return "\n".join(out) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(prog="accept_renew")
    ap.add_argument("cmd", choices=("status", "renew", "metrics"))
    ap.add_argument("--accept", default="/etc/pft-imagescan.accept")
    ap.add_argument("--scan", default="/var/cache/pft-imagescan/last-scan.json")
    ap.add_argument("--upstream", default="/var/lib/pft-upstreamwatch/last-report.json")
    ap.add_argument("--state", default="/var/lib/pft-imagescan")
    ap.add_argument("--keyfile", default="/etc/machine-id")
    ap.add_argument("--host", default="local")
    ap.add_argument("--now", type=int)
    ap.add_argument("--days", type=int, default=30)
    ap.add_argument("--window-days", type=int, default=7)
    ap.add_argument("--max-input-age-hours", type=int, default=26)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--public", action="store_true")
    a = ap.parse_args(argv)
    now = a.now if a.now is not None else int(time.time())
    lock = None
    try:
        if not 1 <= a.days <= CAP_DAYS:
            raise Bad(f"--days must be 1..{CAP_DAYS}")
        if not 0 <= a.window_days <= 30:
            raise Bad("--window-days must be 0..30")
        if not 1 <= a.max_input_age_hours <= 168:
            raise Bad("--max-input-age-hours must be 1..168")
        secret = read_secret(a.keyfile)
        if a.cmd == "renew":  # status and metrics never write
            os.makedirs(a.state, mode=0o755, exist_ok=True)
            lock = os.open(os.path.join(a.state, "accept-renew.lock"), os.O_WRONLY | os.O_CREAT, 0o644)
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Bad("another accept run holds the lock") from None
        raw, entries = parse_accept(a.accept, now) if os.path.exists(a.accept) else ([], [])
        last_path = os.path.join(a.state, "accept-renew-last.json")
        last, _ = load_json(last_path)
        if a.cmd == "metrics":
            sys.stdout.write(metrics(entries, secret, a.host, last))
            return 0
        scan, scan_why = load_json(a.scan)
        upstream, up_why = load_json(a.upstream)
        decide(entries, scan, scan_why, upstream, up_why, now, a.days, a.window_days, a.max_input_age_hours * 3600)
        if a.cmd == "status":
            for e in entries:
                if e["decision"] == "renew":
                    e["decision"], e["new_until"] = "due_renewable", ""
                print(row(e, secret, a.public))
            print(f"RESULT: {len(entries)} line(s), {sum(e['due'] for e in entries)} due "
                  f"(window {a.window_days} d) -> exit 0")
            return 0
        due = [e for e in entries if e["due"]]
        renew = [e for e in due if e["decision"] == "renew"]
        refused = [e for e in due if e["decision"] == "refused"]
        backup = ""
        if renew and not a.dry_run:
            backup = rewrite(a.accept, raw, entries, os.path.join(a.state, "accept-backups"), now)
        with open(os.path.join(a.state, "accept-decisions.jsonl"), "a") as f:
            for e in due:
                f.write(json.dumps(record(e, secret, now, a.dry_run, a.host), sort_keys=True) + "\n")
        for e in entries:
            print(row(e, secret, a.public))
        if not a.dry_run:
            res = {"renewed": len(renew), "refused": len(refused), "last_run_timestamp_seconds": now}
            fd, tmp = tempfile.mkstemp(dir=a.state)
            with os.fdopen(fd, "w") as f:
                json.dump(res, f)
            os.chmod(tmp, 0o644)
            os.replace(tmp, last_path)
        verb = "would renew" if a.dry_run else "renewed"
        print(f"RESULT: {len(due)} due, {len(renew)} {verb}, {len(refused)} refused"
              f"{' (dry run, file unchanged)' if a.dry_run else ''}{', backup kept' if backup else ''}"
              f" -> exit {1 if refused else 0}")
        return 1 if refused else 0
    except (Bad, OSError, ValueError, AssertionError) as ex:
        print(f"accept_renew: {a.cmd}: {ex}", file=sys.stderr)
        return 2
    finally:
        if lock is not None:
            os.close(lock)


if __name__ == "__main__":
    sys.exit(main())
