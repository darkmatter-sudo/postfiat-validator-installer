#!/usr/bin/env python3
"""Alertmanager webhook -> ntfy bridge (stdlib only, listens on 127.0.0.1).

Logs one line per alert in every webhook (status, alertname, severity, startsAt, endsAt).
If NTFY_URL (e.g. https://ntfy.sh/<topic>) is set (directly or via a file named by NTFY_URL_FILE), also posts to ntfy:
critical -> priority high, resolved -> priority low. NTFY_URL is never logged.

One message per state change: Alertmanager re-sends every alert of a group whenever the group changes and again
after repeat_interval, so the bridge remembers the last status it sent per alert fingerprint and forwards only
transitions (firing -> resolved, resolved -> firing, first sight). Transitions of the same alertname + status in one
webhook are folded into ONE message ("[FIRING] PFTJobFailed x27"), so a burst of series cannot fan out into a
burst of phone notifications. The memory lives in the process: after a bridge restart an alert that is still
firing is sent once more.

A RESOLVED is forwarded only for an alert whose FIRING this bridge sent: a resolved-only webhook (an alert that
cleared before it was forwarded, or any alert after a bridge restart) is logged, never pushed.
With PAGE_ONLY=1 only alerts labelled page="yes" are forwarded; the rest are logged as "skip: not a page alert"
(defence in depth behind the Alertmanager page route).

Every title and body passes through ../ntfyaudit/redact_ntfyaudit.py right before the POST (public IPs, host and
login names from /etc/pft-ntfyaudit/context.json, /home and /root paths, versions next to CVE/USN ids, 64-hex ids,
token-like strings and this bridge's own ntfy URL/topic become <redacted:CLASS>). The redactor is found next to this
file (run-stack.sh mounts it at /app), else in ../ntfyaudit, else /usr/local/lib/pft-ntfyaudit, or at the path in
NTFYAUDIT_REDACTOR. Fail closed: if it is missing or raises, the field is sent as a fixed
"[<field> withheld: redactor unavailable]" text, never raw.
"""

import importlib.util
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

ADDR = os.environ.get("BRIDGE_ADDR", "127.0.0.1")
PORT = int(os.environ.get("BRIDGE_PORT", "9095"))
PAGE_ONLY = os.environ.get("PAGE_ONLY", "") == "1"
MAX_LINES = 8  # summaries listed in a folded message
FORGET_S = 24 * 3600  # resolved fingerprints are forgotten after this long


def ntfy_url():
    """NTFY_URL from the file named by NTFY_URL_FILE (a mounted NTFY_URL=... file), else the environment.

    The file keeps the topic out of `docker inspect` output.
    """
    path = os.environ.get("NTFY_URL_FILE", "")
    if path:
        with open(path) as f:
            for line in f:
                if line.startswith("NTFY_URL="):
                    return line.split("=", 1)[1].strip()
        return ""
    return os.environ.get("NTFY_URL", "")


NTFY_URL = ntfy_url()


def load_redactor():
    """The ntfyaudit redactor module, or None if no copy is found or it fails to load."""
    here = os.path.dirname(os.path.abspath(__file__))
    env = os.environ.get("NTFYAUDIT_REDACTOR", "")
    paths = (
        [env]
        if env
        else [
            os.path.join(here, "redact_ntfyaudit.py"),
            os.path.join(here, "..", "ntfyaudit", "redact_ntfyaudit.py"),
            "/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py",
        ]
    )
    for p in paths:
        if os.path.isfile(p):
            try:
                spec = importlib.util.spec_from_file_location("redact_ntfyaudit", p)
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                return mod
            except Exception:  # noqa: BLE001 - a broken redactor means fail closed, not a crash
                return None
    return None


REDACTOR = load_redactor()


def own_secrets():
    """This bridge's ntfy URL and topic: literal secrets that must never appear in a payload."""
    if not NTFY_URL:
        return []
    topic = urllib.parse.urlsplit(NTFY_URL).path.strip("/")
    return [NTFY_URL] + ([topic] if topic else [])


def scrub(field, text):
    """text with sensitive values redacted; fail closed (a fixed placeholder, never the raw text)."""
    try:
        if REDACTOR is None:
            raise RuntimeError("redactor not found")
        ctx = REDACTOR.load_context()
        ctx["secrets"] += own_secrets()
        return REDACTOR.redact(text, ctx)
    except Exception as e:  # noqa: BLE001 - any redactor failure withholds the field
        log(f"redactor unavailable ({type(e).__name__}) - {field} withheld")
        return f"[{field} withheld: redactor unavailable]"


def log(msg):
    print(msg, flush=True)


def fingerprint(alert):
    """Alertmanager's fingerprint; falls back to the sorted label set."""
    return alert.get("fingerprint") or json.dumps(
        alert.get("labels", {}), sort_keys=True
    )


class Dedup:
    """Last status sent per fingerprint; picks the alerts of a webhook that changed state."""

    def __init__(self, clock=time.time):
        self.clock = clock
        self.sent = {}  # fingerprint -> (status, time)

    def changed(self, alerts):
        now = self.clock()
        for fp, (st, t) in list(self.sent.items()):
            if st == "resolved" and now - t > FORGET_S:
                del self.sent[fp]
        out = []
        for a in alerts:
            st = a.get("status", "?")
            fp = fingerprint(a)
            prev = self.sent.get(fp, (None, 0))[0]
            if prev == st:
                continue
            if st == "resolved" and prev != "firing":
                continue  # never pushed as firing: a RESOLVED would be noise
            self.sent[fp] = (st, now)
            out.append(a)
        return out


def is_page(alert):
    return alert.get("labels", {}).get("page") == "yes"


def messages(alerts):
    """Fold alerts into one message per (status, alertname): [(title, body, priority)], in first-seen order."""
    groups = {}
    for a in alerts:
        lb = a.get("labels", {})
        key = (a.get("status", "?"), lb.get("alertname", "?"))
        groups.setdefault(key, []).append(a)
    out = []
    for (st, name), items in groups.items():
        crit = any(i.get("labels", {}).get("severity") == "critical" for i in items)
        prio = "low" if st == "resolved" else ("high" if crit else "default")
        lines = []
        for i in items:
            s = i.get("annotations", {}).get("summary", name)
            if s not in lines:
                lines.append(s)
        title = f"[{st.upper()}] {name}"
        if len(items) > 1:
            title += f" x{len(items)}"
        body = "\n".join(lines[:MAX_LINES])
        if len(lines) > MAX_LINES:
            body += f"\n... and {len(lines) - MAX_LINES} more"
        out.append((title, body, prio))
    return out


def ntfy(title, body, prio):
    title, body = scrub("title", title), scrub("body", body)
    req = urllib.request.Request(
        NTFY_URL,
        data=body.encode(),
        headers={"Title": title, "Priority": prio, "Tags": "rotating_light"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            log(f"ntfy {title} -> HTTP {r.status}")
    except Exception as e:  # noqa: BLE001 - never crash the webhook on delivery errors
        log(f"ntfy {title} -> ERROR {type(e).__name__}")


DEDUP = Dedup()


class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        try:
            payload = json.loads(self.rfile.read(n))
        except ValueError:
            self.send_response(400)
            self.end_headers()
            return
        alerts = payload.get("alerts", [])
        for a in alerts:
            lb = a.get("labels", {})
            log(
                "webhook status={} alertname={} severity={} startsAt={} endsAt={}".format(
                    a.get("status", "?"),
                    lb.get("alertname"),
                    lb.get("severity"),
                    a.get("startsAt"),
                    a.get("endsAt"),
                )
            )
        if PAGE_ONLY:
            pages = [a for a in alerts if is_page(a)]
            if len(pages) < len(alerts):
                log(
                    f"skip: not a page alert: {len(alerts) - len(pages)} of {len(alerts)} alert(s), not forwarded"
                )
            alerts = pages
        new = DEDUP.changed(alerts)
        if len(new) < len(alerts):
            log(
                f"dedup: {len(alerts) - len(new)} of {len(alerts)} alert(s) unchanged since last send"
                " or resolved without a sent firing, not forwarded"
            )
        if NTFY_URL:
            for title, body, prio in messages(new):
                ntfy(title, body, prio)
        self.send_response(200)
        self.end_headers()

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    log(f"bridge listening on {ADDR}:{PORT} ntfy={'on' if NTFY_URL else 'off'}")
    sys.stdout.flush()
    HTTPServer((ADDR, PORT), H).serve_forever()
