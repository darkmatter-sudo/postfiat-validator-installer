#!/usr/bin/env python3
"""alertcov: per-alert coverage audit of the Prometheus rules, promtool tests and Alertmanager routes in this repo.

Read-only and offline. It reads the repository's YAML files and, for C4, asks a pinned throwaway Alertmanager
container (`docker run --rm --network none`, repo mounted read-only) where each alert's label sets are routed.
It never contacts a live Prometheus/Alertmanager, a host or the network, and never writes a file except the
optional --tsv/--md reports.

Checks (one row per alert, or per rules/tests file for C5):
  C1 firing  some alert_rule_test in a tests file that loads the alert's rules file expects it to fire
  C2 quiet   some alert_rule_test there expects it NOT to fire (exp_alerts: [])
  C3 hold    alerts with a positive `for:`: one test group has a quiet eval at t_q and a firing eval at t_f of the
             same alert with t_q < t_f <= t_q + for (quiet inside the hold, then firing on the same input series)
  C4 route   rule has non-empty summary + description annotations, and every label set it can fire with (rule labels
             plus each firing exp_labels in its tests) is routed by amtool to the receiver intent.tsv names for it,
             which must not be the root (default) receiver
  C5 wiring  every rules file is listed by a tests file, and every rule_files entry of every tests file exists

Exit: 0 when open=0, 1 when open>0 (stale allow entries count as open), 2 on usage/config errors.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import asdict, dataclass, field

import yaml

AM_IMAGE = "prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
CHECKS = ("C1", "C2", "C3", "C4", "C5")
SKIP_DIRS = {".git", "logs", "__pycache__", ".pytest_cache", ".ruff_cache", "fixtures"}
DUR_RE = re.compile(r"^(?:(\d+)y)?(?:(\d+)w)?(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?(?:(\d+)ms)?$")
DUR_UNITS = (365 * 86400, 7 * 86400, 86400, 3600, 60, 1, 0.001)


class UsageError(Exception):
    pass


class Loader(yaml.SafeLoader):
    """SafeLoader that keeps unknown tags (docker compose `!reset`, `!override`) as plain values."""


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def duration(value) -> float:
    """Prometheus duration string (1h30m, 90s, 0s) -> seconds."""
    if isinstance(value, (int, float)):
        return float(value)
    m = DUR_RE.match(str(value).strip())
    if not m or not str(value).strip():
        raise UsageError(f"bad duration {value!r}")
    return sum(int(g) * u for g, u in zip(m.groups(), DUR_UNITS, strict=True) if g)


@dataclass
class Alert:
    name: str
    file: str
    line: int
    hold: float
    labels: dict
    annotations: dict


@dataclass
class Eval:
    tests_file: str
    group: int
    t: float
    alertname: str
    firing: list  # list of exp_labels dicts; [] = quiet expectation


@dataclass
class Finding:
    check: str
    subject: str  # alert name, or a file path for C5
    where: str  # file:line
    detail: str
    allowed: bool = False
    reason: str = ""


@dataclass
class Result:
    alerts: list = field(default_factory=list)
    rules_files: list = field(default_factory=list)
    tests_files: list = field(default_factory=list)
    findings: list = field(default_factory=list)
    stale: list = field(default_factory=list)
    rows: list = field(default_factory=list)


def walk_yaml(root: str):
    for d, dirs, files in os.walk(root):
        dirs[:] = sorted(x for x in dirs if x not in SKIP_DIRS)
        for f in sorted(files):
            if f.endswith((".yml", ".yaml")):
                p = os.path.join(d, f)
                try:
                    with open(p, encoding="utf-8") as fh:
                        doc = yaml.load(fh, Loader=Loader)  # SafeLoader subclass: plain data only
                except yaml.YAMLError as e:
                    raise UsageError(f"{os.path.relpath(p, root)}: YAML error: {e}") from e
                yield os.path.relpath(p, root), doc


def alert_line(text_lines: list, name: str) -> int:
    pat = re.compile(r"^\s*-?\s*alert:\s*['\"]?" + re.escape(name) + r"['\"]?\s*$")
    for i, line in enumerate(text_lines, 1):
        if pat.match(line):
            return i
    return 0


def load(root: str):
    rules, tests, ams = {}, {}, []
    for rel, doc in walk_yaml(root):
        if not isinstance(doc, dict):
            continue
        if isinstance(doc.get("groups"), list):
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                lines = fh.read().splitlines()
            alerts = []
            for g in doc["groups"]:
                for r in (g or {}).get("rules") or []:
                    if isinstance(r, dict) and "alert" in r:
                        alerts.append(
                            Alert(
                                r["alert"],
                                rel,
                                alert_line(lines, r["alert"]),
                                duration(r.get("for", 0)),
                                {k: str(v) for k, v in (r.get("labels") or {}).items()},
                                {k: str(v) for k, v in (r.get("annotations") or {}).items()},
                            )
                        )
            if alerts:
                rules[rel] = alerts
        elif isinstance(doc.get("rule_files"), list) and isinstance(doc.get("tests"), list):
            tests[rel] = doc
        elif isinstance(doc.get("route"), dict) and isinstance(doc.get("receivers"), list):
            ams.append((rel, doc))
    return rules, tests, ams


def resolve_rule_files(root: str, tests_rel: str, doc: dict):
    """-> (existing rules files relative to root, missing entries)."""
    base = os.path.dirname(os.path.join(root, tests_rel))
    found, missing = [], []
    for entry in doc.get("rule_files") or []:
        hits = sorted(glob.glob(os.path.join(base, str(entry))))
        if not hits:
            missing.append(str(entry))
        found += [os.path.relpath(h, root) for h in hits]
    return found, missing


def evals_of(tests_rel: str, doc: dict) -> list:
    out = []
    for gi, g in enumerate(doc.get("tests") or []):
        for a in (g or {}).get("alert_rule_test") or []:
            exp = a.get("exp_alerts") or []
            firing = [{k: str(v) for k, v in (e.get("exp_labels") or {}).items()} for e in exp]
            out.append(Eval(tests_rel, gi, duration(a.get("eval_time", 0)), str(a.get("alertname", "")), firing))
    return out


def read_intent(path: str) -> list:
    """intent.tsv: label<TAB>value<TAB>receiver<TAB>why, first match wins."""
    rows = []
    with open(path, encoding="utf-8") as fh:
        for n, raw in enumerate(fh, 1):
            if not raw.strip() or raw.startswith("#"):
                continue
            cols = raw.rstrip("\n").split("\t")
            if len(cols) != 4 or not all(c.strip() for c in cols):
                raise UsageError(f"{path}:{n}: need label<TAB>value<TAB>receiver<TAB>why")
            rows.append(tuple(c.strip() for c in cols[:3]))
    return rows


def intended(intent: list, labels: dict) -> str:
    for k, v, recv in intent:
        if labels.get(k) == v:
            return recv
    return ""


def esc(value: str) -> str:
    """Escape a label value for a double-quoted Alertmanager (UTF-8 parser) matcher."""
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def amtool_routes(root: str, am_rel: str, label_sets: list, image: str = AM_IMAGE) -> list:
    """Route each label set with `amtool config routes test` in ONE throwaway container -> list of receiver strings."""
    am_dir = os.path.dirname(os.path.abspath(os.path.join(root, am_rel)))
    cfg = "/w/" + os.path.basename(am_rel)
    script = []
    for i, ls in enumerate(label_sets):
        args = " ".join(shlex.quote(f'{k}="{esc(v)}"') for k, v in sorted(ls.items()))
        script.append(f"echo '@@{i}'; amtool config routes test --config.file={cfg} {args} 2>/dev/null")
    cmd = [
        "docker",
        "run",
        "--rm",
        "-i",
        "--network",
        "none",
        "--entrypoint",
        "sh",
        "-v",
        f"{am_dir}:/w:ro",
        image,
        "-s",
    ]
    p = subprocess.run(cmd, input="\n".join(script) + "\n", capture_output=True, text=True, timeout=600)
    if p.returncode != 0 and "@@" not in p.stdout:
        raise UsageError(f"amtool container failed (rc {p.returncode}): {p.stderr.strip()[:300]}")
    out, cur = [""] * len(label_sets), None
    for line in p.stdout.splitlines():
        if line.startswith("@@"):
            cur = int(line[2:])
        elif cur is not None and line.strip():
            out[cur] = (out[cur] + " " + line.strip()).strip()
    return out


def read_allow(path: str) -> list:
    rows = []
    with open(path, encoding="utf-8") as fh:
        for n, raw in enumerate(fh, 1):
            if not raw.strip() or raw.startswith("#"):
                continue
            cols = raw.rstrip("\n").split("\t")
            if len(cols) != 3:
                raise UsageError(f"{path}:{n}: need alert<TAB>check<TAB>reason")
            subject, check, reason = (c.strip() for c in cols)
            if not subject or any(ch in subject for ch in "*?[]|^$") or subject.lower() in {"all", "any", "-"}:
                raise UsageError(f"{path}:{n}: blanket subject {subject!r}; name one alert (or one file for C5)")
            if check not in CHECKS:
                raise UsageError(f"{path}:{n}: check must be one of {', '.join(CHECKS)}")
            if len(reason.split()) < 5:
                raise UsageError(f"{path}:{n}: reason must be specific (at least 5 words)")
            rows.append({"line": n, "subject": subject, "check": check, "reason": reason, "used": False})
    return rows


def audit(root: str, intent_path: str, allow_path: str | None, router=None) -> Result:
    rules, tests, ams = load(root)
    if len(ams) != 1:
        raise UsageError(f"expected exactly one Alertmanager config, found {[a[0] for a in ams]}")
    am_rel, am = ams[0]
    default_recv = am["route"].get("receiver", "")
    intent = read_intent(intent_path)
    res = Result(rules_files=sorted(rules), tests_files=sorted(tests))

    loaded_by: dict[str, list] = {r: [] for r in rules}
    evals_by_tests = {}
    for t_rel, doc in sorted(tests.items()):
        found, missing = resolve_rule_files(root, t_rel, doc)
        for m in missing:
            res.findings.append(Finding("C5", t_rel, f"{t_rel}:0", f"rule_files entry {m!r} does not exist"))
        for f in found:
            loaded_by.setdefault(f, []).append(t_rel)
        evals_by_tests[t_rel] = evals_of(t_rel, doc)
    for r in sorted(rules):
        if not loaded_by[r]:
            res.findings.append(Finding("C5", r, f"{r}:0", "rules file is not loaded by any promtool tests file"))

    # collect label sets for C4 first, route them in one container
    per_alert = []
    route_sets, set_index = [], {}
    for r in sorted(rules):
        for a in rules[r]:
            evs = [e for t in loaded_by[r] for e in evals_by_tests[t] if e.alertname == a.name]
            sets = [dict(a.labels, alertname=a.name)]
            for e in evs:
                for lab in e.firing:
                    sets.append(dict(a.labels, **lab, alertname=a.name))
            keys = []
            for s in sets:
                k = tuple(sorted(s.items()))
                if k not in set_index:
                    set_index[k] = len(route_sets)
                    route_sets.append(s)
                if k not in keys:
                    keys.append(k)
            per_alert.append((a, evs, keys))
            res.alerts.append(a)
    routed = (router or amtool_routes)(root, am_rel, route_sets) if route_sets else []

    for a, evs, keys in per_alert:
        where = f"{a.file}:{a.line}"
        row = {"alert": a.name, "file": a.file, "line": a.line, "for": a.hold}
        fire = [e for e in evs if e.firing]
        quiet = [e for e in evs if not e.firing]
        row["C1"] = f"{len(fire)} firing" if fire else "OPEN"
        if not fire:
            res.findings.append(Finding("C1", a.name, where, "no alert_rule_test expects it to fire"))
        row["C2"] = f"{len(quiet)} quiet" if quiet else "OPEN"
        if not quiet:
            res.findings.append(Finding("C2", a.name, where, "no alert_rule_test expects it to stay quiet"))
        if a.hold > 0:
            ok = any(
                q.tests_file == f.tests_file and q.group == f.group and q.t < f.t <= q.t + a.hold
                for q in quiet
                for f in fire
            )
            row["C3"] = "held" if ok else "OPEN"
            if not ok:
                res.findings.append(
                    Finding(
                        "C3",
                        a.name,
                        where,
                        f"for: {a.hold:g}s but no test group is quiet at t and firing in (t, t+{a.hold:g}s]",
                    )
                )
        else:
            row["C3"] = "n/a (no for:)"
        problems = []
        for ann in ("summary", "description"):
            if not a.annotations.get(ann, "").strip():
                problems.append(f"annotation {ann} missing")
        for k in keys:
            labels = dict(k)
            want = intended(intent, labels)
            got = routed[set_index[k]]
            shown = ",".join(f"{x}={y}" for x, y in k if x != "alertname")
            if not want:
                problems.append(f"no intent.tsv receiver for {{{shown}}}")
            elif want == default_recv:
                problems.append(f"intent receiver {want} is the root default receiver")
            elif got != want:
                problems.append(f"{{{shown}}} routes to {got or '?'} not {want}")
        row["C4"] = "OPEN" if problems else f"{len(keys)} set(s) ok"
        if problems:
            res.findings.append(Finding("C4", a.name, where, "; ".join(problems)))
        row["C5"] = ",".join(loaded_by[a.file]) or "OPEN"
        res.rows.append(row)

    if allow_path:
        allow = read_allow(allow_path)
        for f in res.findings:
            for al in allow:
                if al["subject"] == f.subject and al["check"] == f.check:
                    f.allowed, f.reason, al["used"] = True, al["reason"], True
        res.stale = [al for al in allow if not al["used"]]
        for row in res.rows:
            for c in CHECKS:
                if row[c] == "OPEN" and any(
                    f.allowed and f.subject == row["alert"] and f.check == c for f in res.findings
                ):
                    row[c] = "allowed"
    return res


def summary(res: Result) -> dict:
    open_ = sum(1 for f in res.findings if not f.allowed) + len(res.stale)
    per = {c: sum(1 for f in res.findings if f.check == c and not f.allowed) for c in CHECKS}
    return {
        "rules_files": len(res.rules_files),
        "tests_files": len(res.tests_files),
        "alerts": len(res.alerts),
        "holds": sum(1 for a in res.alerts if a.hold > 0),
        "open": open_,
        "allowed": sum(1 for f in res.findings if f.allowed),
        "stale_allow": len(res.stale),
        "open_by_check": per,
    }


def write_tsv(res: Result, path: str) -> None:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("alert\tfile\tline\tfor_s\t" + "\t".join(CHECKS) + "\n")
        for r in res.rows:
            fh.write(f"{r['alert']}\t{r['file']}\t{r['line']}\t{r['for']:g}\t" + "\t".join(r[c] for c in CHECKS) + "\n")


def write_md(res: Result, path: str) -> None:
    s = summary(res)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(f"# alertcov report\n\nopen={s['open']} allowed={s['allowed']} alerts={s['alerts']}\n\n")
        fh.write(
            "| alert | file:line | for | " + " | ".join(CHECKS) + " |\n|---|---|---|" + "---|" * len(CHECKS) + "\n"
        )
        for r in res.rows:
            cells = " | ".join(r[c] for c in CHECKS)
            fh.write(f"| {r['alert']} | {r['file']}:{r['line']} | {r['for']:g}s | {cells} |\n")


def main(argv=None) -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.dirname(here), help="repository root (default: this checkout)")
    ap.add_argument("--intent", default=os.path.join(here, "intent.tsv"), help="label -> intended receiver table")
    ap.add_argument("--allow", default=os.path.join(here, "allow.tsv"), help="allowlist (alert, check, reason)")
    ap.add_argument("--no-allow", action="store_true", help="ignore the allowlist (raw findings)")
    ap.add_argument("--json", action="store_true", help="JSON output")
    ap.add_argument("--tsv", help="write the per-alert table as TSV to this file")
    ap.add_argument("--md", help="write the per-alert table as Markdown to this file")
    ap.add_argument("--rows", action="store_true", help="also print the per-alert table (TSV) to stdout")
    args = ap.parse_args(argv)
    try:
        res = audit(args.root, args.intent, None if args.no_allow else args.allow)
    except (UsageError, OSError, subprocess.SubprocessError) as e:
        print(f"alertcov: error: {e}", file=sys.stderr)
        return 2
    s = summary(res)
    if args.tsv:
        write_tsv(res, args.tsv)
    if args.md:
        write_md(res, args.md)
    if args.json:
        print(
            json.dumps(
                {"summary": s, "findings": [asdict(f) for f in res.findings], "stale": res.stale, "rows": res.rows},
                indent=1,
            )
        )
    else:
        if args.rows:
            print("alert\tfile:line\tfor_s\t" + "\t".join(CHECKS))
            for r in res.rows:
                print(f"{r['alert']}\t{r['file']}:{r['line']}\t{r['for']:g}\t" + "\t".join(r[c] for c in CHECKS))
        for f in res.findings:
            tag = "ALLOW" if f.allowed else "OPEN "
            extra = f"  [{f.reason}]" if f.allowed else ""
            print(f"{tag} {f.check} {f.where} {f.subject}: {f.detail}{extra}")
        for al in res.stale:
            print(f"OPEN  stale-allow allow.tsv:{al['line']} {al['subject']} {al['check']}: matches no finding")
        print(
            f"SUMMARY rules_files={s['rules_files']} tests_files={s['tests_files']} alerts={s['alerts']} "
            f"holds={s['holds']} " + " ".join(f"{c}={n}" for c, n in s["open_by_check"].items())
        )
        print(f"open={s['open']} allowed={s['allowed']}")
    return 1 if s["open"] else 0


if __name__ == "__main__":
    sys.exit(main())
