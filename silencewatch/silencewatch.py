#!/usr/bin/env python3
"""pft-silencewatch: read-only audit of the ACTIVE Alertmanager silences on the host that runs ../alerts.

Usage:
  pft-silencewatch check [--format table|json] [--textfile PATH] [--am URL] [--prom URL] [--fixture DIR]
                         [--max-duration 24h] [--min-comment 10] [--broad-rules 5] [--now EPOCH]

Reads three loopback APIs (GET only; nothing is ever created, changed or expired):
  Alertmanager  GET /api/v2/silences, GET /api/v2/alerts  (AM_URL, default http://127.0.0.1:9093)
  Prometheus    GET /api/v1/rules?type=alert              (PROM_URL, default http://127.0.0.1:9090)
--fixture DIR reads silences.json, alerts.json and rules.json from DIR instead (tests, offline re-checks).

Findings per active silence (README "Findings"):
  LONG       endsAt - startsAt > --max-duration
  NO_REASON  comment shorter than --min-comment characters after trimming
  BROAD      may cover >= --broad-rules loaded alerting rules (distinct alertnames)
  PAGE       may cover a rule whose static labels carry page="yes" (the operator's phone set)
  WATCHDOG   matches the live pipeline watchdog alert (or, if it is not active, may cover its rule)
  HIDING     Alertmanager reports >= 1 active alert silenced by it (status.silencedBy)
Matchers use Alertmanager semantics: =, !=, =~, !~; regexes are anchored (^(?:re)$); an absent label is "".
A rule label that is not static (set by the rule's expr) is unknown: a matcher on it MAY match ("may cover").

Exit: 0 no finding, 1 >= 1 finding, 2 an API/fixture could not be read or parsed (textfile: up 0).
"""

import argparse
import json
import os
import re
import sys
import tempfile
import time
import urllib.request
from datetime import datetime

FINDINGS = ("LONG", "NO_REASON", "BROAD", "PAGE", "WATCHDOG", "HIDING")
WATCHDOG_ALERTS = ("PFTAlertPipelineWatchdog",)
YES, NO, MAYBE = "yes", "no", "maybe"


class InputError(Exception):
    pass


def parse_duration(text):
    m = re.fullmatch(r"(\d+)([smhd])", text.strip())
    if not m:
        raise argparse.ArgumentTypeError(f"bad duration {text!r} (use e.g. 90m, 24h, 2d)")
    return int(m.group(1)) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)]


def parse_time(text):
    """RFC 3339 from Alertmanager (fractional seconds, Z or offset) -> epoch seconds."""
    m = re.fullmatch(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)", text or "")
    if not m:
        raise InputError(f"bad timestamp {text!r}")
    tz = "+00:00" if m.group(3) == "Z" else m.group(3)
    return datetime.fromisoformat(m.group(1) + tz).timestamp() + float(m.group(2) or 0)


class Matcher:
    def __init__(self, raw):
        if not isinstance(raw, dict) or not isinstance(raw.get("name"), str) or not isinstance(raw.get("value"), str):
            raise InputError(f"bad matcher {raw!r}")
        self.name = raw["name"]
        self.value = raw["value"]
        self.regex = bool(raw.get("isRegex", False))
        self.equal = bool(raw.get("isEqual", True))  # absent isEqual = true (Alertmanager v2 API)
        self.compiled = None
        if self.regex:
            try:
                self.compiled = re.compile(f"^(?:{self.value})$")
            except re.error as e:
                raise InputError(f"matcher {self} does not compile: {e}") from e

    def op(self):
        return {(False, True): "=", (False, False): "!=", (True, True): "=~", (True, False): "!~"}[
            (self.regex, self.equal)
        ]

    def __str__(self):
        return f"{self.name}{self.op()}{json.dumps(self.value)}"

    def matches(self, labels):
        v = labels.get(self.name, "")
        hit = self.compiled.match(v) is not None if self.regex else v == self.value
        return hit if self.equal else not hit

    def against_rule(self, static):
        """YES/NO when the rule fixes this label statically, else MAYBE (the expr may set any value)."""
        if self.name in static:
            return YES if self.matches(static) else NO
        return MAYBE


def silence_matches(matchers, labels):
    return all(m.matches(labels) for m in matchers)


def silence_covers_rule(matchers, static):
    seen = YES
    for m in matchers:
        r = m.against_rule(static)
        if r == NO:
            return NO
        if r == MAYBE:
            seen = MAYBE
    return seen


def load_rules(doc):
    """Prometheus /api/v1/rules -> {alertname: [static label dict per rule]} (alerting rules only)."""
    if not isinstance(doc, dict) or doc.get("status") != "success":
        raise InputError("rules API did not return status success")
    rules = {}
    for g in doc.get("data", {}).get("groups", []):
        for r in g.get("rules", []):
            if r.get("type") != "alerting":
                continue
            static = {k: v for k, v in (r.get("labels") or {}).items()}
            static["alertname"] = r["name"]
            rules.setdefault(r["name"], []).append(static)
    if not rules:
        raise InputError("rules API returned no alerting rule")
    return rules


def analyze(silences, alerts, rules, now, max_duration, min_comment, broad_rules, page_label=("page", "yes")):
    if not isinstance(silences, list) or not isinstance(alerts, list):
        raise InputError("silences/alerts API did not return a list")
    live_watchdogs = [a.get("labels", {}) for a in alerts if a.get("labels", {}).get("alertname") in WATCHDOG_ALERTS]
    out = []
    for s in silences:
        if s.get("status", {}).get("state") != "active":
            continue
        sid = s.get("id", "")
        matchers = [Matcher(m) for m in s.get("matchers") or []]
        if not matchers:
            raise InputError(f"silence {sid} has no matcher")
        starts, ends = parse_time(s.get("startsAt")), parse_time(s.get("endsAt"))
        covered = sorted(
            n for n, statics in rules.items() if any(silence_covers_rule(matchers, st) != NO for st in statics)
        )
        page = sorted(
            n
            for n, statics in rules.items()
            if any(st.get(page_label[0]) == page_label[1] and silence_covers_rule(matchers, st) != NO for st in statics)
        )
        if live_watchdogs:
            watchdog = [w.get("alertname") for w in live_watchdogs if silence_matches(matchers, w)]
        else:
            watchdog = [n for n in WATCHDOG_ALERTS if n in covered]
        hidden = [a for a in alerts if sid in (a.get("status", {}).get("silencedBy") or [])]
        own = [
            a
            for a in alerts
            if a.get("status", {}).get("state") != "unprocessed" and silence_matches(matchers, a.get("labels", {}))
        ]
        # Alertmanager's own verdict vs ours: alerts AM lists as silenced by sid that we do not match, and the reverse
        hid_fp = {json.dumps(a.get("labels", {}), sort_keys=True) for a in hidden}
        own_fp = {json.dumps(a.get("labels", {}), sort_keys=True) for a in own}
        comment = (s.get("comment") or "").strip()
        f = []
        if ends - starts > max_duration:
            f.append("LONG")
        if len(comment) < min_comment:
            f.append("NO_REASON")
        if len(covered) >= broad_rules:
            f.append("BROAD")
        if page:
            f.append("PAGE")
        if watchdog:
            f.append("WATCHDOG")
        if hidden:
            f.append("HIDING")
        out.append(
            {
                "id": sid,
                "matchers": [str(m) for m in matchers],
                "created_by": s.get("createdBy", ""),
                "comment": comment,
                "duration_seconds": round(ends - starts),
                "remaining_seconds": max(0, round(ends - now)),
                "rules_covered": len(covered),
                "page_rules_covered": page,
                "watchdog": watchdog,
                "hidden_alerts": sorted(json.dumps(a.get("labels", {}), sort_keys=True) for a in hidden),
                "hidden_page_alerts": sum(1 for a in hidden if a.get("labels", {}).get(page_label[0]) == page_label[1]),
                "matcher_disagreements": len(hid_fp ^ own_fp),
                "findings": f,
            }
        )
    return out


def textfile(result, host, now, up):
    def esc(v):
        return v.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")

    h = f'host="{esc(host)}"'
    lines = [
        "# HELP pft_silencewatch_up 1 if the last run read every API and parsed every silence",
        "# TYPE pft_silencewatch_up gauge",
        f"pft_silencewatch_up{{{h}}} {1 if up else 0}",
        "# HELP pft_silencewatch_collect_timestamp_seconds Unix time of the last run",
        "# TYPE pft_silencewatch_collect_timestamp_seconds gauge",
        f"pft_silencewatch_collect_timestamp_seconds{{{h}}} {int(now)}",
    ]
    if up:
        lines += [
            "# HELP pft_silencewatch_active_silences Active Alertmanager silences",
            "# TYPE pft_silencewatch_active_silences gauge",
            f"pft_silencewatch_active_silences{{{h}}} {len(result)}",
            "# HELP pft_silencewatch_findings Active silences with this finding",
            "# TYPE pft_silencewatch_findings gauge",
        ]
        for name in FINDINGS:
            lines.append(
                f'pft_silencewatch_findings{{{h},finding="{name}"}} {sum(name in r["findings"] for r in result)}'
            )
        lines += [
            "# HELP pft_silencewatch_hidden_alerts Active alerts Alertmanager reports as silenced",
            "# TYPE pft_silencewatch_hidden_alerts gauge",
            f"pft_silencewatch_hidden_alerts{{{h}}} {len({a for r in result for a in r['hidden_alerts']})}",
            "# HELP pft_silencewatch_matcher_disagreements Alerts where Alertmanager's silencedBy and this check differ",
            "# TYPE pft_silencewatch_matcher_disagreements gauge",
            f"pft_silencewatch_matcher_disagreements{{{h}}} {sum(r['matcher_disagreements'] for r in result)}",
            "# HELP pft_silencewatch_max_remaining_seconds Longest time an active silence still runs (0 = none)",
            "# TYPE pft_silencewatch_max_remaining_seconds gauge",
            f"pft_silencewatch_max_remaining_seconds{{{h}}} {max([r['remaining_seconds'] for r in result] or [0])}",
        ]
    return "\n".join(lines) + "\n"


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".silencewatch.", dir=d)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def fetch(url, timeout):
    req = urllib.request.Request(url, headers={"Accept": "application/json"})  # GET only
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def read_inputs(a):
    try:
        if a.fixture:
            docs = []
            for name in ("silences.json", "alerts.json", "rules.json"):
                with open(os.path.join(a.fixture, name)) as fh:
                    docs.append(json.load(fh))
            return docs
        return [
            fetch(a.am.rstrip("/") + "/api/v2/silences", a.timeout),
            fetch(
                a.am.rstrip("/") + "/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=true", a.timeout
            ),
            fetch(a.prom.rstrip("/") + "/api/v1/rules?type=alert", a.timeout),
        ]
    except (OSError, ValueError) as e:
        raise InputError(f"read failed: {type(e).__name__}: {e}") from e


def fmt_secs(s):
    return f"{s // 3600}h{s % 3600 // 60:02d}m"


def table(result):
    rows = [f"{'silence':8}  {'duration':>8}  {'left':>8}  {'rules':>5}  {'hides':>5}  findings / matchers / comment"]
    for r in result:
        rows.append(
            f"{r['id'][:8]:8}  {fmt_secs(r['duration_seconds']):>8}  {fmt_secs(r['remaining_seconds']):>8}  "
            f"{r['rules_covered']:>5}  {len(r['hidden_alerts']):>5}  {','.join(r['findings']) or 'ok'}"
            f"  {{{', '.join(r['matchers'])}}}  {json.dumps(r['comment'])}"
        )
    n = sum(1 for r in result if r["findings"])
    rows.append(f"RESULT: {len(result)} active silence(s), {n} with findings -> exit {1 if n else 0}")
    return "\n".join(rows)


def main(argv=None):
    p = argparse.ArgumentParser(prog="pft-silencewatch", description=__doc__.split("\n")[0])
    p.add_argument("cmd", choices=["check"])
    p.add_argument("--format", choices=["table", "json"], default="table")
    p.add_argument("--textfile", help="also write Prometheus textfile metrics here (atomic)")
    p.add_argument("--host", default=os.environ.get("HOST_LABEL", "validator"))
    p.add_argument("--am", default=os.environ.get("AM_URL", "http://127.0.0.1:9093"))
    p.add_argument("--prom", default=os.environ.get("PROM_URL", "http://127.0.0.1:9090"))
    p.add_argument("--fixture", help="read silences.json, alerts.json, rules.json from this folder")
    p.add_argument("--max-duration", type=parse_duration, default=parse_duration(os.environ.get("MAX_DURATION", "24h")))
    p.add_argument("--min-comment", type=int, default=int(os.environ.get("MIN_COMMENT", "10")))
    p.add_argument("--broad-rules", type=int, default=int(os.environ.get("BROAD_RULES", "5")))
    p.add_argument("--timeout", type=float, default=10.0)
    p.add_argument("--now", type=float, help="evaluation time (epoch seconds; default: now)")
    a = p.parse_args(argv)
    now = a.now if a.now is not None else time.time()
    try:
        silences, alerts, rules_doc = read_inputs(a)
        result = analyze(silences, alerts, load_rules(rules_doc), now, a.max_duration, a.min_comment, a.broad_rules)
    except (InputError, KeyError, TypeError, AttributeError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        if a.textfile:
            write_atomic(a.textfile, textfile([], a.host, now, False))
        return 2
    if a.textfile:
        write_atomic(a.textfile, textfile(result, a.host, now, True))
    if a.format == "json":
        print(json.dumps({"silences": result, "exit": 1 if any(r["findings"] for r in result) else 0}, indent=1))
    else:
        print(table(result))
    return 1 if any(r["findings"] for r in result) else 0


if __name__ == "__main__":
    sys.exit(main())
