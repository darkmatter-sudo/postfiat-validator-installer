#!/usr/bin/python3 -I
"""pft-digest: ONE low-priority ntfy message per UTC day with everything that is not allowed to page.

Usage (host running ../alerts, root for the unit):
  pft-digest send [--dry-run] [--force]
    --dry-run  print title + body, send nothing, write no day stamp
    --force    send even if today's stamp exists (the stamp is still written after a successful send)

Sections, in order:
  1. Digest-only alerts of the last 24 h from Prometheus ALERTS (every alert without page="yes", the heartbeat
     PFTAlertPipelineWatchdog excluded): episodes started, minutes firing, "now" if still firing, per alertname+host.
  2. Paged alerts of the last 24 h (page="yes"), same columns, for completeness (they were pushed already).
  3. Script events spooled with `pft-push digest` (quiet-alerts part 2) on this host and, if SPOOL_PULL_SSH is set,
     on the peer host (`sudo -n pft-push spool show` over that ssh command), up to one second before the run.
     After a successful send each spool is trimmed to that time (`pft-push spool trim`), so a failed send keeps
     them for the next day and a line spooled during the run is never lost.
  4. The bodies of `pft-authwatch digest --dry-run`, `pft-valwatch digest --dry-run`, `pft-upstreamwatch digest
     --dry-run` (their own timers are disabled by ../digest/install.sh; their stamps are never written by a dry run).
Nothing to report still sends one short line, so a quiet day is distinguishable from a dead digest.
The body is capped at MAX_BYTES (ntfy turns longer messages into attachments).
The message is sent with `pft-push deliver` (pft-push is the only code that talks to ntfy).

Exit codes: 0 sent / dry-run / already sent today; 1 sent but a section was unavailable (Prometheus down, a
sub-digest or spool failed, a spool trim failed), or the send failed (no stamp, no trim then); 2 config error
(ntfy env missing keys or not owned by the running uid; nothing sent).

Environment: PROM_URL (http://127.0.0.1:9090), NTFY_ENV (/etc/postfiat-monitor.env: NTFY_SERVER, NTFY_TOPIC,
NTFY_TOKEN; checked here, passed to pft-push --env), STATE_DIR (/var/lib/pft-digest; day stamp digest-last),
SUBDIGESTS (space-separated commands, default "pft-authwatch pft-valwatch pft-upstreamwatch"), SUB_TIMEOUT (60 s per
sub-digest and spool read), MAX_BYTES (3800), PFT_PUSH_BIN (/usr/local/bin/pft-push), SPOOL_PULL_SSH (ssh command
prefix for the peer's spool, e.g. "runuser -u ADMIN -- ssh -o BatchMode=yes relay"; empty = this host only),
SPOOL_PEER_LABEL (peer, label for its spool section), NTFY_OUTBOX (tests: passed through to pft-push), DIGEST_NOW
(tests: epoch seconds used for the UTC day and the spool cut).
"""

import json
import math
import os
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
        return rows.setdefault(key, {"episodes": 0, "minutes": 0, "now": False})

    for labels, v in minutes:
        row(labels)["minutes"] += int(v)
    for labels, v in starts:
        row(labels)["episodes"] += int(v)
    for labels, _ in now:
        row(labels)["now"] = True
    # an alert already firing 24 h ago has no start inside the window: count it as one episode
    for r in rows.values():
        if r["episodes"] == 0 and r["minutes"] > 0:
            r["episodes"] = 1
    return rows


def fmt_rows(rows, page):
    keys = sorted((k for k in rows if k[0] == page), key=lambda k: (-rows[k]["minutes"], k[1], k[2]))
    lines = []
    for k in keys:
        r = rows[k]
        lines.append(f"{k[1]} on {k[2]}: {r['episodes']}x, {r['minutes']} min" + (", firing now" if r["now"] else ""))
    return lines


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


def build(prom, subs, max_bytes, sub_timeout=60, spools=None, until=0):
    """-> (body lines, ok)."""
    ok = True
    lines = []
    try:
        rows = alert_rows(prom)
    except RuntimeError as e:
        ok = False
        rows = None
        lines.append(f"Alert history: UNAVAILABLE (Prometheus {e})")
    if rows is not None:
        digest = fmt_rows(rows, False)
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
    # set but empty = no add-on sections (tests); unset = the three add-ons
    subs = os.environ.get("SUBDIGESTS", "pft-authwatch pft-valwatch pft-upstreamwatch").split()
    push = env("PFT_PUSH_BIN", "/usr/local/bin/pft-push")
    spools = spool_cmds(push, os.environ.get("SPOOL_PULL_SSH", ""), env("SPOOL_PEER_LABEL", "peer"))
    until = int(now) - 1  # a line spooled in this second is left for tomorrow, never trimmed unseen
    lines, ok = build(env("PROM_URL", "http://127.0.0.1:9090").rstrip("/"), subs, max_bytes, sub_timeout, spools, until)
    title = f"Daily digest {day}"
    body = "\n".join(lines)
    if dry:
        print(title)
        print(body)
        return 0 if ok else 1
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
    if argv == ["version"]:
        print("pft-digest 1")
        return 0
    print("usage: pft-digest send [--dry-run] [--force] | version", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
