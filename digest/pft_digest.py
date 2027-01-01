#!/usr/bin/python3 -I
"""pft-digest: ONE low-priority ntfy message per UTC day with everything that is not allowed to page.

Usage (host running ../alerts, root for the unit):
  pft-digest send [--dry-run] [--force]
    --dry-run  print title + body, send nothing, write no day stamp, no textfile
    --force    send even if today's stamp exists (the stamp is still written after a successful send)
  pft-digest ack check   validate ACK_FILE (read-only): exit 0 valid or absent, 1 invalid (every error printed)
  pft-digest ack list    the acknowledgements with state active / expiring / expired (read-only; exit 1 if invalid)
  pft-digest metrics [--stdout]  write the ack textfile metrics (TEXTFILE_DIR/pft_digest_ack.prom); send does it too

Acknowledgements (ACK_FILE, /etc/pft-digest/ack.tsv): one line per chronic digest-only alert, 4 TAB-separated fields
  ALERTNAME  HOST  EXPIRES(YYYY-MM-DDTHH:MMZ, at most ACK_MAX_DAYS ahead)  REASON
matched exactly against the alertname and the host shown in the digest (no wildcards). An active ack moves the alert
out of section 1 into the "Acknowledged" section at the end, unless the alert started again in the window (it then
stays in section 1, marked as changed). page="yes" alerts are never acknowledged: an ack naming a PAGE_SET alertname
is an error. Fail-open: any error (bad field, duplicate, page-set name, expiry too far ahead, unreadable file or page
set, file not owned by the running uid or writable by group/other) rejects the WHOLE file: no ack is applied and the
digest starts with one "Acknowledgements IGNORED" line. A missing file = no acks, not an error.

Sections, in order:
  0. "Acknowledgements IGNORED ..." if ACK_FILE is invalid.
  1. Digest-only alerts of the last 24 h from Prometheus ALERTS (every alert without page="yes", the heartbeat
     PFTAlertPipelineWatchdog excluded) that no active ack covers: episodes started, minutes firing, "now" if still
     firing, per alertname+host.
  2. Paged alerts of the last 24 h (page="yes"), same columns, for completeness (they were pushed already).
  3. Script events spooled with `pft-push digest` (quiet-alerts part 2) on this host and, if SPOOL_PULL_SSH is set,
     on the peer host (`sudo -n pft-push spool show` over that ssh command), up to one second before the run.
     After a successful send each spool is trimmed to that time (`pft-push spool trim`), so a failed send keeps
     them for the next day and a line spooled during the run is never lost.
  4. The bodies of `pft-authwatch digest --dry-run`, `pft-valwatch digest --dry-run`, `pft-upstreamwatch digest
     --dry-run` (their own timers are disabled by ../digest/install.sh; their stamps are never written by a dry run).
  5. Acknowledged alerts (hidden from section 1; expiry, days left, "EXPIRES SOON" within ACK_SOON_DAYS, reason),
     expired acks (their alerts are back in section 1), stale acks (active, matched no alert in 24 h).
Nothing to report still sends one short line, so a quiet day is distinguishable from a dead digest.
The body is capped at MAX_BYTES (ntfy turns longer messages into attachments); the ack sections come last, so they
are the first lines cut.
The message is sent with `pft-push deliver` (pft-push is the only code that talks to ntfy).

Exit codes: 0 sent / dry-run / already sent today; 1 sent but a section was unavailable (Prometheus down, a
sub-digest or spool failed, a spool trim failed, the ack textfile not written), or the send failed (no stamp, no trim then); 2 config error
(ntfy env missing keys or not owned by the running uid; nothing sent).

Environment: PROM_URL (http://127.0.0.1:9090), NTFY_ENV (/etc/postfiat-monitor.env: NTFY_SERVER, NTFY_TOPIC,
NTFY_TOKEN; checked here, passed to pft-push --env), STATE_DIR (/var/lib/pft-digest; day stamp digest-last),
SUBDIGESTS (space-separated commands, default "pft-authwatch pft-valwatch pft-upstreamwatch"), SUB_TIMEOUT (60 s per
sub-digest and spool read), MAX_BYTES (3800), PFT_PUSH_BIN (/usr/local/bin/pft-push), SPOOL_PULL_SSH (ssh command
prefix for the peer's spool, e.g. "runuser -u ADMIN -- ssh -o BatchMode=yes relay"; empty = this host only),
SPOOL_PEER_LABEL (peer, label for its spool section), NTFY_OUTBOX (tests: passed through to pft-push), DIGEST_NOW
(tests: epoch seconds used for the UTC day and the spool cut), ACK_FILE (/etc/pft-digest/ack.tsv), PAGE_SET
(/etc/pft-digest/page-set.txt, copy of ../quiet-alerts/page-set.txt), ACK_MAX_DAYS (30), ACK_SOON_DAYS (3),
TEXTFILE_DIR (/var/lib/pft-exporter/textfile).
"""

import calendar
import json
import math
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HEARTBEAT = "PFTAlertPipelineWatchdog"
HTTP_TIMEOUT = 15
ACK_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
ACK_HOST_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]*\Z")
ACK_TIME_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})Z\Z")
ACK_MAX_FILE = 65536
ACK_MAX_ENTRIES = 200
ACK_MAX_REASON = 120
TEXTFILE_NAME = "pft_digest_ack.prom"


class ConfigError(Exception):
    pass


def env(name, default):
    return os.environ.get(name) or default


def prom_query(prom, query):
    """Instant query -> list of (labels, float value). Raises RuntimeError on anything but a success vector."""
    url = f"{prom}/api/v1/query?{urllib.parse.urlencode({'query': query})}"
    try:
        with urllib.request.urlopen(url, timeout=HTTP_TIMEOUT) as r:
            raw = r.read()
    except (urllib.error.URLError, OSError) as e:
        raise RuntimeError(f"query failed: {e}") from e
    try:
        doc = json.loads(raw)
    except ValueError as e:
        raise RuntimeError("answer is not JSON") from e
    if not isinstance(doc, dict) or doc.get("status") != "success":
        raise RuntimeError("answer status is not success")
    data = doc.get("data")
    if not isinstance(data, dict) or data.get("resultType") != "vector" or not isinstance(data.get("result"), list):
        raise RuntimeError("answer is not a vector")
    out = []
    for s in data["result"]:
        try:
            labels, v = s["metric"], float(s["value"][1])
        except (KeyError, IndexError, TypeError, ValueError) as e:
            raise RuntimeError("malformed sample in answer") from e
        if not isinstance(labels, dict) or not math.isfinite(v) or v < 0:
            raise RuntimeError("malformed sample in answer")
        out.append((labels, v))
    return out


def where(labels):
    return labels.get("host") or labels.get("instance") or "-"


def alert_rows(prom):
    """-> {(page, alertname, where): {"episodes": n, "minutes": n, "now": bool}} for the last 24 h."""
    sel = f'ALERTS{{alertstate="firing",alertname!="{HEARTBEAT}"}}'
    by = "alertname, host, instance, page"
    minutes = prom_query(prom, f"sum by ({by}) (count_over_time({sel}[24h:1m]))")
    starts = prom_query(prom, f"sum by ({by}) (count_over_time(({sel} unless {sel} offset 1m)[24h:1m]))")
    now = prom_query(prom, f"count by ({by}) ({sel})")
    rows = {}

    def row(labels):
        key = (labels.get("page") == "yes", labels.get("alertname", "?"), where(labels))
        return rows.setdefault(key, {"episodes": 0, "minutes": 0, "now": False, "started": False})

    for labels, v in minutes:
        row(labels)["minutes"] += int(v)
    for labels, v in starts:
        row(labels)["episodes"] += int(v)
        if int(v) > 0:
            row(labels)["started"] = True
    for labels, _ in now:
        row(labels)["now"] = True
    # an alert already firing 24 h ago has no start inside the window: count it as one episode
    for r in rows.values():
        if r["episodes"] == 0 and r["minutes"] > 0:
            r["episodes"] = 1
    return rows


def row_text(k, r):
    return f"{k[1]} on {k[2]}: {r['episodes']}x, {r['minutes']} min" + (", firing now" if r["now"] else "")


def fmt_rows(rows, page, acked=()):
    """Lines for the rows with this page flag, minus the keys in acked; an acked key that started again is kept."""
    keys = sorted((k for k in rows if k[0] == page and k not in acked), key=lambda k: (-rows[k]["minutes"], k[1], k[2]))
    return [row_text(k, rows[k]) for k in keys]


def sub_digest(cmd, timeout):
    """-> (lines, ok). A sub-digest prints 'digest: ...' when it has nothing (or already sent), else title + body."""
    name = os.path.basename(cmd)
    if not shutil.which(cmd):
        return [f"{name}: not installed"], True
    # own process group: on timeout the whole group is killed, so a grandchild cannot hold the pipes open
    p = subprocess.Popen(
        [cmd, "digest", "--dry-run"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        stdin=subprocess.DEVNULL,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, _ = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return [f"{name}: UNAVAILABLE (timed out after {timeout:g} s)"], False
    out = [ln for ln in stdout.splitlines() if ln.strip()]
    if p.returncode != 0:
        return [f"{name}: UNAVAILABLE (exit {p.returncode})"], False
    if out and out[0].startswith("digest: already sent"):
        return [f"{name}: its own digest was already sent today"], True
    if not out or out[0].startswith("digest: "):
        return [], True
    return [f"[{out[0]}]"] + out[1:], True


def cap(lines, max_bytes):
    """Keep whole lines until the body would pass max_bytes; the last line then says how many were dropped."""
    kept, size = [], 0
    for i, ln in enumerate(lines):
        n = len(ln.encode()) + 1
        if size + n > max_bytes:
            # make room for the marker line
            more = len(lines) - i
            marker = f"... {more} more line(s) cut (limit {max_bytes} bytes)"
            while kept and size + len(marker.encode()) + 1 > max_bytes:
                size -= len(kept.pop().encode()) + 1
                more += 1
                marker = f"... {more} more line(s) cut (limit {max_bytes} bytes)"
            kept.append(marker)
            return kept
        kept.append(ln)
        size += n
    return kept


class AckError(Exception):
    pass


def parse_time(txt):
    """YYYY-MM-DDTHH:MMZ -> epoch seconds; None if not exactly that shape or not a real UTC time."""
    m = ACK_TIME_RE.match(txt)
    if not m:
        return None
    y, mo, d, h, mi = (int(x) for x in m.groups())
    if not (1 <= mo <= 12 and 1 <= d <= calendar.monthrange(y, mo)[1] and h <= 23 and mi <= 59):
        return None
    return calendar.timegm((y, mo, d, h, mi, 0))


def fmt_time(t):
    return time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(t))


def read_owned(path, what, limit):
    """Text of a file that must be owned by the running uid and not writable by group/other. Raises AckError."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as e:
        raise AckError(f"{what} {path}: {e.strerror}") from e
    try:
        st = os.fstat(fd)
        if st.st_uid != os.getuid():
            raise AckError(f"{what} {path} is not owned by uid {os.getuid()}")
        if st.st_mode & 0o022:
            raise AckError(f"{what} {path} is writable by group or other (mode {st.st_mode & 0o777:o})")
        with os.fdopen(fd, "rb") as fh:
            fd = None
            raw = fh.read(limit + 1)
    finally:
        if fd is not None:
            os.close(fd)
    if len(raw) > limit:
        raise AckError(f"{what} {path} is larger than {limit} bytes")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError as e:
        raise AckError(f"{what} {path} is not UTF-8") from e


def read_page_set(path):
    names = set()
    for ln in read_owned(path, "page set", ACK_MAX_FILE).splitlines():
        ln = ln.strip()
        if ln and not ln.startswith("#"):
            names.add(ln)
    if not names:
        raise AckError(f"page set {path} lists no alertname")
    return names


def parse_acks(path, page_path, now, max_days):
    """-> (entries, errors, present). entries: dicts line/alertname/host/expires/reason. Strict: every problem is an
    error, and the caller applies no ack at all when errors is not empty (fail-open)."""
    try:
        text = read_owned(path, "ack file", ACK_MAX_FILE)
    except AckError as e:
        if not os.path.lexists(path):
            return [], [], False
        return [], [str(e)], True
    errors, entries, seen = [], [], {}
    try:
        page = read_page_set(page_path)
    except AckError as e:
        errors.append(f"{e} (needed to keep page alerts out of acks)")
        page = set()
    for n, raw in enumerate(text.split("\n"), 1):
        if raw == "" or raw.startswith("#"):
            continue
        f = raw.split("\t")
        if len(f) != 4:
            errors.append(f"line {n}: {len(f)} TAB-separated field(s), need 4 (alertname, host, expires, reason)")
            continue
        name, host, exp_txt, reason = f
        bad = []
        if not ACK_NAME_RE.match(name):
            bad.append(f"alertname {name!r} is not a plain alertname")
        elif name in page:
            bad.append(f"{name} is in the page set: page alerts cannot be acknowledged")
        elif name == HEARTBEAT:
            bad.append(f"{name} is the pipeline heartbeat, never shown")
        if not ACK_HOST_RE.match(host):
            bad.append(f"host {host!r} is not an exact host (no wildcards, no spaces)")
        exp = parse_time(exp_txt)
        if exp is None:
            bad.append(f"expires {exp_txt!r} is not YYYY-MM-DDTHH:MMZ")
        elif exp > now + max_days * 86400:
            bad.append(f"expires {exp_txt} is more than {max_days:g} days ahead")
        if not reason.strip() or reason != reason.strip():
            bad.append("reason is empty or has leading/trailing spaces")
        elif len(reason) > ACK_MAX_REASON or not reason.isprintable():
            bad.append(f"reason is longer than {ACK_MAX_REASON} characters or has control characters")
        if not bad and (name, host) in seen:
            bad.append(f"duplicate of line {seen[(name, host)]}")
        if bad:
            errors.append(f"line {n}: " + "; ".join(bad))
            continue
        seen[(name, host)] = n
        entries.append({"line": n, "alertname": name, "host": host, "expires": exp, "reason": reason})
    if len(entries) > ACK_MAX_ENTRIES:
        errors.append(f"{len(entries)} entries, at most {ACK_MAX_ENTRIES}")
    return entries, errors, True


def ack_sections(rows, entries, now, soon_days):
    """-> (acked keys to hide from section 1, lines for the end of the body). rows None = Prometheus unavailable."""
    hidden, acked, expired, stale = set(), [], [], []
    for e in sorted(entries, key=lambda e: (e["expires"], e["alertname"], e["host"])):
        key = (False, e["alertname"], e["host"])
        if e["expires"] <= now:
            expired.append(f"{e['alertname']} on {e['host']}: expired {fmt_time(e['expires'])} ({e['reason']})")
            continue
        left = (e["expires"] - now) / 86400
        until = f"until {fmt_time(e['expires'])} ({left:.1f} d{', EXPIRES SOON' if left <= soon_days else ''})"
        if rows is None:
            continue
        r = rows.get(key)
        if r is None:
            stale.append(f"{e['alertname']} on {e['host']}: {until}")
        elif r["started"]:
            continue  # changed: it started again in the window, so it stays in section 1
        else:
            hidden.add(key)
            acked.append(f"{row_text(key, r)} - ack {until}: {e['reason']}")
    lines = []
    if acked:
        lines.append(f"Acknowledged chronic alerts ({len(acked)}, not listed above; ack.tsv):")
        lines += acked
    if expired:
        lines.append(
            f"Expired acknowledgements ({len(expired)}; their alerts are listed in full again, renew or remove):"
        )
        lines += expired
    if stale:
        lines.append(f"Stale acknowledgements ({len(stale)}; matched no alert in 24 h, remove them):")
        lines += stale
    return hidden, lines


def ack_conf():
    """-> (path, page set path, max days, soon days). Raises ValueError on a bad number."""
    max_days = float(env("ACK_MAX_DAYS", "30"))
    soon = float(env("ACK_SOON_DAYS", "3"))
    if not (math.isfinite(max_days) and math.isfinite(soon)) or max_days <= 0 or soon < 0:
        raise ValueError("ACK_MAX_DAYS / ACK_SOON_DAYS out of range")
    return env("ACK_FILE", "/etc/pft-digest/ack.tsv"), env("PAGE_SET", "/etc/pft-digest/page-set.txt"), max_days, soon


def load_acks(now):
    """-> (entries to apply, errors, present, all parsed entries)."""
    path, page, max_days, _ = ack_conf()
    entries, errors, present = parse_acks(path, page, now, max_days)
    return ([] if errors else entries), errors, present, entries


def ack_metrics(now, errors, present, entries):
    active = sum(1 for e in entries if e["expires"] > now) if not errors else 0
    expired = sum(1 for e in entries if e["expires"] <= now) if not errors else 0
    out = [
        "# HELP pft_digest_ack_file_valid 1 if the ack file parsed cleanly or is absent, 0 if rejected (no ack applied).",
        "# TYPE pft_digest_ack_file_valid gauge",
        f"pft_digest_ack_file_valid {0 if errors else 1}",
        "# HELP pft_digest_ack_file_present 1 if the ack file exists.",
        "# TYPE pft_digest_ack_file_present gauge",
        f"pft_digest_ack_file_present {1 if present else 0}",
        "# HELP pft_digest_ack_errors Problems found in the ack file by the last check.",
        "# TYPE pft_digest_ack_errors gauge",
        f"pft_digest_ack_errors {len(errors)}",
        "# HELP pft_digest_ack_entries Acknowledgements by state (0 while the file is rejected).",
        "# TYPE pft_digest_ack_entries gauge",
        f'pft_digest_ack_entries{{state="active"}} {active}',
        f'pft_digest_ack_entries{{state="expired"}} {expired}',
        "# HELP pft_digest_ack_last_check_timestamp_seconds When the ack file was last checked.",
        "# TYPE pft_digest_ack_last_check_timestamp_seconds gauge",
        f"pft_digest_ack_last_check_timestamp_seconds {int(now)}",
    ]
    return "\n".join(out) + "\n"


def write_textfile(text):
    d = env("TEXTFILE_DIR", "/var/lib/pft-exporter/textfile")
    tmp = os.path.join(d, f".{TEXTFILE_NAME}.{os.getpid()}.tmp")
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(d, TEXTFILE_NAME))


def cmd_ack(args):
    if args not in (["check"], ["list"]):
        print("usage: pft-digest ack check | ack list", file=sys.stderr)
        return 2
    now = float(env("DIGEST_NOW", str(time.time())))
    try:
        path, page, max_days, soon = ack_conf()
    except ValueError as e:
        print(f"pft-digest: {e}", file=sys.stderr)
        return 2
    entries, errors, present = parse_acks(path, page, now, max_days)
    if not present:
        print(f"{path}: absent (no acknowledgements, OK)")
        return 0
    if args == ["list"] and not errors:
        for e in sorted(entries, key=lambda e: (e["expires"], e["alertname"], e["host"])):
            left = (e["expires"] - now) / 86400
            state = "expired" if left <= 0 else ("expiring" if left <= soon else "active")
            print(f"{state:8} {e['alertname']}\t{e['host']}\t{fmt_time(e['expires'])}\t{left:.1f} d\t{e['reason']}")
    for err in errors:
        print(f"ERROR {err}")
    if errors:
        print(f"{path}: INVALID ({len(errors)} error(s)); the digest applies NO acknowledgement until it is fixed")
        return 1
    act = sum(1 for e in entries if e["expires"] > now)
    print(f"{path}: OK ({len(entries)} entries: {act} active, {len(entries) - act} expired)")
    return 0


def cmd_metrics(args):
    if args not in ([], ["--stdout"]):
        print("usage: pft-digest metrics [--stdout]", file=sys.stderr)
        return 2
    now = float(env("DIGEST_NOW", str(time.time())))
    try:
        _, errors, present, entries = load_acks(now)
    except ValueError as e:
        print(f"pft-digest: {e}", file=sys.stderr)
        return 2
    text = ack_metrics(now, errors, present, entries)
    if args:
        sys.stdout.write(text)
        return 0
    try:
        write_textfile(text)
    except OSError as e:
        print(f"pft-digest: textfile: {e}", file=sys.stderr)
        return 1
    print(f"metrics: ack file {'valid' if not errors else 'INVALID'}, {len(errors)} error(s)")
    return 0


def spool_cmds(push, pull_ssh, peer):
    """-> [(label, argv prefix)]: this host's pft-push, then the peer's over SPOOL_PULL_SSH if set."""
    cmds = [("this host", [push])]
    if pull_ssh:
        cmds.append((peer, shlex.split(pull_ssh) + ["sudo", "-n", "pft-push"]))
    return cmds


def spool_section(cmds, until, timeout):
    """-> (lines, ok). Reads `pft-push spool show --until UNTIL` from each host; rows are time, host, source, title,
    message (TSV)."""
    ok = True
    rows = []
    for label, argv in cmds:
        try:
            p = subprocess.run(
                argv + ["spool", "show", "--until", str(until)],
                capture_output=True,
                text=True,
                timeout=timeout,
                stdin=subprocess.DEVNULL,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as e:
            ok = False
            rows.append((None, f"Spooled events ({label}): UNAVAILABLE ({type(e).__name__})"))
            continue
        if p.returncode != 0:
            ok = False
            rows.append((None, f"Spooled events ({label}): UNAVAILABLE (pft-push spool show exit {p.returncode})"))
            continue
        for ln in p.stdout.splitlines():
            f = ln.split("\t")
            if len(f) != 5 or not f[0].isdigit():
                continue
            t = int(f[0])
            rows.append((t, f"{time.strftime('%m-%d %H:%MZ', time.gmtime(t))} {f[1]} {f[2]}: {f[3]} - {f[4]}"))
    events = sorted((r for r in rows if r[0] is not None), key=lambda r: r[0])
    lines = [txt for t, txt in rows if t is None]
    if events:
        lines.append(f"Spooled script events ({len(events)}, not pushed):")
        lines += ["  " + txt for _, txt in events]
    return lines, ok


def spool_trim(cmds, until, timeout):
    """-> list of error strings (empty = every spool trimmed)."""
    errs = []
    for label, argv in cmds:
        try:
            p = subprocess.run(
                argv + ["spool", "trim", "--until", str(until)],
                capture_output=True,
                text=True,
                timeout=timeout,
                stdin=subprocess.DEVNULL,
                check=False,
            )
            if p.returncode != 0:
                errs.append(f"{label}: exit {p.returncode}")
        except (OSError, subprocess.TimeoutExpired) as e:
            errs.append(f"{label}: {type(e).__name__}")
    return errs


def build(prom, subs, max_bytes, sub_timeout=60, spools=None, until=0, acks=None):
    """-> (body lines, ok). acks: (entries to apply, errors, now, soon days) or None."""
    ok = True
    lines = []
    entries, errors, now, soon = acks or ([], [], 0, 0)
    if errors:
        more = f"; +{len(errors) - 1} more" if len(errors) > 1 else ""
        lines.append(
            f"Acknowledgements IGNORED, ack file invalid ({errors[0]}{more}): every alert is listed in full;"
            " see `pft-digest ack check`"
        )
    try:
        rows = alert_rows(prom)
    except RuntimeError as e:
        ok = False
        rows = None
        lines.append(f"Alert history: UNAVAILABLE (Prometheus {e})")
    hidden, tail = ack_sections(rows, entries, now, soon)
    if rows is not None:
        digest = fmt_rows(rows, False, hidden)
        paged = fmt_rows(rows, True)
        if digest:
            lines.append("Digest-only alerts, last 24 h (episodes, minutes firing):")
            lines += digest
        if paged:
            lines.append("Paged alerts, last 24 h (already pushed):")
            lines += paged
    if spools:
        sp, sp_ok = spool_section(spools, until, sub_timeout)
        ok = ok and sp_ok
        lines += sp
    for cmd in subs:
        sub, sub_ok = sub_digest(cmd, sub_timeout)
        ok = ok and sub_ok
        lines += sub
    lines += tail
    if not lines:
        lines.append(
            "Nothing to report: no alert fired in the last 24 h, no script event was spooled and no add-on digest has content."
        )
    return cap(lines, max_bytes), ok


def read_ntfy_env(path):
    try:
        st = os.stat(path)
    except FileNotFoundError as e:
        raise ConfigError(f"{path} not found") from e
    if st.st_uid != os.getuid():
        raise ConfigError(f"{path} is not owned by uid {os.getuid()}")
    conf = {}
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            ln = raw.strip()
            if not ln or ln.startswith("#") or "=" not in ln:
                continue
            k, v = ln.split("=", 1)
            v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            conf[k.strip()] = v
    if not conf.get("NTFY_SERVER") or not conf.get("NTFY_TOPIC"):
        raise ConfigError(f"NTFY_SERVER/NTFY_TOPIC not set in {path}")
    return conf


def send(push, env_path, title, body):
    """Deliver through pft-push (the only code that talks to ntfy). Raises RuntimeError on failure."""
    try:
        p = subprocess.run(
            [push, "deliver", "--env", env_path, "--priority", "low", "--tags", "newspaper", title, body],
            capture_output=True,
            text=True,
            timeout=60,
            stdin=subprocess.DEVNULL,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise RuntimeError(f"pft-push deliver: {type(e).__name__}: {e}") from e
    if p.returncode != 0:
        raise RuntimeError(f"pft-push deliver exit {p.returncode}: {p.stderr.strip()}")


def cmd_send(args):
    dry = "--dry-run" in args
    force = "--force" in args
    bad = [a for a in args if a not in ("--dry-run", "--force")]
    if bad:
        print(f"pft-digest: unknown argument: {bad[0]}", file=sys.stderr)
        return 2
    now = float(env("DIGEST_NOW", str(time.time())))
    day = time.strftime("%Y-%m-%d", time.gmtime(now))
    state = env("STATE_DIR", "/var/lib/pft-digest")
    stamp = os.path.join(state, "digest-last")
    if not dry and not force:
        try:
            with open(stamp, encoding="utf-8") as fh:
                if fh.read().strip() == day:
                    print(f"digest: already sent for {day}")
                    return 0
        except FileNotFoundError:
            pass
    env_path = env("NTFY_ENV", "/etc/postfiat-monitor.env")
    if not dry:
        try:
            read_ntfy_env(env_path)
        except ConfigError as e:
            print(f"pft-digest: {e}", file=sys.stderr)
            return 2
    try:
        max_bytes = int(env("MAX_BYTES", "3800"))
    except ValueError:
        print("pft-digest: MAX_BYTES is not an integer", file=sys.stderr)
        return 2
    try:
        sub_timeout = float(env("SUB_TIMEOUT", "60"))
    except ValueError:
        print("pft-digest: SUB_TIMEOUT is not a number", file=sys.stderr)
        return 2
    try:
        _, _, _, soon = ack_conf()
        apply, errors, present, parsed = load_acks(now)
    except ValueError as e:
        print(f"pft-digest: {e}", file=sys.stderr)
        return 2
    # set but empty = no add-on sections (tests); unset = the three add-ons
    subs = os.environ.get("SUBDIGESTS", "pft-authwatch pft-valwatch pft-upstreamwatch").split()
    push = env("PFT_PUSH_BIN", "/usr/local/bin/pft-push")
    spools = spool_cmds(push, os.environ.get("SPOOL_PULL_SSH", ""), env("SPOOL_PEER_LABEL", "peer"))
    until = int(now) - 1  # a line spooled in this second is left for tomorrow, never trimmed unseen
    prom = env("PROM_URL", "http://127.0.0.1:9090").rstrip("/")
    lines, ok = build(prom, subs, max_bytes, sub_timeout, spools, until, (apply, errors, now, soon))
    title = f"Daily digest {day}"
    body = "\n".join(lines)
    if dry:
        print(title)
        print(body)
        return 0 if ok else 1
    try:
        write_textfile(ack_metrics(now, errors, present, parsed))
    except OSError as e:
        ok = False
        print(f"pft-digest: ack textfile not written: {e}", file=sys.stderr)
    try:
        send(push, env_path, title, body)
    except RuntimeError as e:
        print(f"pft-digest: ntfy send failed: {e}", file=sys.stderr)
        return 1
    os.makedirs(state, exist_ok=True)
    tmp = stamp + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(day + "\n")
    os.replace(tmp, stamp)
    errs = spool_trim(spools, until, sub_timeout)
    if errs:
        ok = False
        print(f"pft-digest: spool trim failed ({'; '.join(errs)}): those lines repeat tomorrow", file=sys.stderr)
    print(
        f"digest: sent for {day} ({len(lines)} lines, {len(body.encode())} bytes){'' if ok else ', with UNAVAILABLE sections'}"
    )
    return 0 if ok else 1


def main(argv):
    if len(argv) >= 1 and argv[0] == "send":
        return cmd_send(argv[1:])
    if len(argv) >= 1 and argv[0] == "ack":
        return cmd_ack(argv[1:])
    if len(argv) >= 1 and argv[0] == "metrics":
        return cmd_metrics(argv[1:])
    if argv == ["version"]:
        print("pft-digest 2")
        return 0
    print(
        "usage: pft-digest send [--dry-run] [--force] | ack check | ack list | metrics [--stdout] | version",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
