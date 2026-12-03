#!/usr/bin/env python3
"""runbookcheck: does every alert's runbook_url lead a paged operator to usable diagnosis steps?

Read-only and offline. It reads the Prometheus rules files and Markdown files tracked in this git checkout
(`git ls-files`); it never fetches a URL, contacts a host, a live Prometheus/Alertmanager or the network, and
never writes a file except the optional --tsv/--md reports.

Rules (one row per alert; R3-R5 are only evaluated when the rule before them passed, otherwise "-"):
  R1 present  the alert has a non-empty runbook_url annotation
  R2 path     the URL is https://github.com/<REPO>/blob/main/<file>.md or .../tree/main/<dir> (rendered README.md),
              and that Markdown file is tracked in this checkout
  R3 anchor   the URL has a #fragment and it equals the GitHub slug of a heading in that file (duplicate headings
              get -1, -2, ...; headings inside code fences do not count) or an explicit <a id/name="..."> anchor
  R4 names    the section the anchor opens (down to the next heading of the same or a higher level) names the
              alert exactly (whole word, case-sensitive)
  R5 command  an entry of that section that names the alert (its table row, list item, paragraph or own sub-heading
              section, plus a code fence directly after the paragraph or list item) contains a command an operator
              can run: a `code span` or fenced line whose first word is a known command (COMMANDS), a pft-* tool or
              a *.sh/*.py script, followed by at least one argument

Exit: 0 when open=0, 1 when open>0 (stale allow entries count as open), 2 on usage/config errors.
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import subprocess
import sys
from dataclasses import asdict, dataclass, field

import yaml

RULES = ("R1", "R2", "R3", "R4", "R5")
REPO_SLUG = "darkmatter-sudo/postfiat-validator-installer"
URL_RE = re.compile(r"^https://github\.com/" + re.escape(REPO_SLUG) + r"/(blob|tree)/main/([^#?\s]+?)/?(?:#(.*))?$")
COMMANDS = {
    "amtool", "apt", "apt-get", "awk", "bash", "cat", "chronyc", "crontab", "curl", "df", "dig", "docker", "du",
    "find", "free", "git", "grep", "ip", "iptables", "journalctl", "jq", "ls", "nft", "openssl", "promtool",
    "python3", "resolvectl", "sed", "sha256sum", "ss", "ssh", "stat", "sudo", "systemctl", "tail", "timedatectl",
    "ufw", "uname",
}  # fmt: skip
CMD_FIRST_RE = re.compile(r"^(?:pft-[a-z0-9-]+|[\w./-]+\.(?:sh|py))$")
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
ATX_RE = re.compile(r"^ {0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$")
SETEXT_RE = re.compile(r"^ {0,3}(=+|-+)[ \t]*$")
HTML_ANCHOR_RE = re.compile(r"<a\s[^>]*\b(?:id|name)\s*=\s*[\"']([^\"']+)[\"']", re.I)
CODE_SPAN_RE = re.compile(r"(`+)(.+?)\1")
LIST_RE = re.compile(r"^ {0,3}(?:[-*+]|\d+[.)])[ \t]+")
SKIP_DIRS = ("logs/", "fixtures/")


class UsageError(Exception):
    pass


class Loader(yaml.SafeLoader):
    """SafeLoader that keeps unknown tags (docker compose `!reset`, `!override`) as plain values."""


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


@dataclass
class Alert:
    name: str
    file: str
    line: int
    url: str


@dataclass
class Heading:
    level: int
    text: str
    slug: str
    line: int  # 1-based
    end: int  # last line of the section (1-based, inclusive)


@dataclass
class Finding:
    rule: str
    subject: str
    where: str  # rules file:line of the alert
    detail: str
    allowed: bool = False
    reason: str = ""


@dataclass
class Result:
    alerts: list = field(default_factory=list)
    rules_files: list = field(default_factory=list)
    targets: list = field(default_factory=list)
    findings: list = field(default_factory=list)
    stale: list = field(default_factory=list)
    rows: list = field(default_factory=list)


# --- Markdown -------------------------------------------------------------------------------------------------


def heading_text(raw: str) -> str:
    """Plain text of a heading as GitHub renders it (inline code, links, emphasis markers and HTML dropped)."""
    t = re.sub(r"<[^>]+>", "", raw)
    t = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", t)
    t = t.replace("`", "")
    t = re.sub(r"(\*\*|__|\*)(.+?)\1", r"\2", t)
    return html.unescape(t).strip()


def slugify(text: str) -> str:
    """GitHub heading slug: lower-case, drop everything but letters, digits, '_', '-' and spaces, spaces -> '-'."""
    s = text.strip().lower()
    s = "".join(ch for ch in s if ch.isalnum() or ch in "_- ")
    return s.replace(" ", "-")


def fenced_mask(lines: list) -> list:
    """mask[i] is True when lines[i] is inside (or is a delimiter of) a fenced code block."""
    mask, fence = [False] * len(lines), None
    for i, line in enumerate(lines):
        m = FENCE_RE.match(line)
        if fence is None:
            if m:
                fence = m.group(1)
                mask[i] = True
        else:
            mask[i] = True
            if (
                m
                and m.group(1)[0] == fence[0]
                and len(m.group(1)) >= len(fence)
                and not line.strip()[len(m.group(1)) :]
            ):
                fence = None
    return mask


def parse_headings(lines: list) -> list:
    mask = fenced_mask(lines)
    found = []
    for i, line in enumerate(lines):
        if mask[i]:
            continue
        m = ATX_RE.match(line)
        if m and not line.lstrip().startswith("#" * 7):
            found.append((len(m.group(1)), heading_text(m.group(2) or ""), i + 1))
            continue
        s = SETEXT_RE.match(line)
        if s and i > 0 and not mask[i - 1] and lines[i - 1].strip() and not ATX_RE.match(lines[i - 1]):
            prev = lines[i - 1]
            if not LIST_RE.match(prev) and not prev.lstrip().startswith(("|", ">")) and not prev.startswith("    "):
                found.append((1 if s.group(1)[0] == "=" else 2, heading_text(prev), i))
    seen, heads = {}, []
    for level, text, ln in found:
        base = slugify(text)
        n = seen.get(base, 0)
        seen[base] = n + 1
        heads.append(Heading(level, text, base if n == 0 else f"{base}-{n}", ln, len(lines)))
    for k, h in enumerate(heads):
        for later in heads[k + 1 :]:
            if later.level <= h.level:
                h.end = later.line - 1
                break
    return heads


def html_anchors(lines: list) -> dict:
    """explicit <a id=..> / <a name=..> anchors -> line (outside code fences)."""
    mask, out = fenced_mask(lines), {}
    for i, line in enumerate(lines):
        if not mask[i]:
            for m in HTML_ANCHOR_RE.finditer(line):
                out.setdefault(m.group(1), i + 1)
    return out


def is_command(text: str) -> bool:
    words = text.strip().lstrip("$#").split()
    if len(words) < 2:
        return False
    first = words[1] if words[0] == "sudo" and len(words) > 2 else words[0]
    return first in COMMANDS or bool(CMD_FIRST_RE.match(first))


def entries(lines: list, start: int, end: int, name: str, heads: list) -> list:
    """Entries (list of (first_line, last_line), 1-based) of section lines start..end that name the alert."""
    word = re.compile(r"(?<![\w-])" + re.escape(name) + r"(?![\w-])")
    mask = fenced_mask(lines)
    out = []
    i = start
    while i <= end:
        line = lines[i - 1]
        if mask[i - 1] or not line.strip():
            i += 1
            continue
        h = next((x for x in heads if x.line == i), None)
        if h is not None:
            if word.search(h.text):  # a heading that names the alert: its whole section is the entry
                out.append((i, min(h.end, end)))
            i += 1
            continue
        # one block: a table row, or a list item / paragraph up to a blank line, next item or heading
        j = i
        if not line.lstrip().startswith("|"):
            while j + 1 <= end:
                nxt = lines[j]
                if not nxt.strip() or mask[j] or LIST_RE.match(nxt) or any(x.line == j + 1 for x in heads):
                    break
                if nxt.lstrip().startswith("|"):
                    break
                j += 1
        if any(word.search(lines[k - 1]) for k in range(i, j + 1)):
            last = j
            if not line.lstrip().startswith("|"):  # a code fence right after the paragraph / list item belongs to it
                k = j + 1
                while k <= end and not lines[k - 1].strip():
                    k += 1
                if k <= end and FENCE_RE.match(lines[k - 1]):
                    last = k
                    while last + 1 <= end and mask[last]:
                        last += 1
            out.append((i, last))
        i = j + 1
    return out


def has_command(lines: list, first: int, last: int) -> bool:
    """True when lines first..last hold a command: a fenced line, or a code span (which may wrap across lines)."""
    mask, text = fenced_mask(lines), []
    for k in range(first, last + 1):
        line = lines[k - 1]
        if mask[k - 1]:
            if not FENCE_RE.match(line) and is_command(line):
                return True
            text.append("\n")  # a fence ends any open code span
            continue
        text.append(line.strip())
    return any(is_command(m.group(2)) for m in CODE_SPAN_RE.finditer(" ".join(text)))


# --- repository -----------------------------------------------------------------------------------------------


def tracked(root: str) -> list:
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z"], check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError) as e:
        raise UsageError(f"{root}: not a git checkout ({e})") from e
    return sorted(p for p in out.split("\0") if p)


def alert_line(lines: list, name: str) -> int:
    pat = re.compile(r"^\s*-?\s*alert:\s*['\"]?" + re.escape(name) + r"['\"]?\s*$")
    return next((i for i, line in enumerate(lines, 1) if pat.match(line)), 0)


def load_alerts(root: str, files: list) -> tuple:
    alerts, rules_files = [], []
    for rel in files:
        if not rel.endswith((".yml", ".yaml")) or any(f"/{d}" in f"/{rel}" for d in SKIP_DIRS):
            continue
        with open(os.path.join(root, rel), encoding="utf-8") as fh:
            text = fh.read()
        try:
            doc = yaml.load(text, Loader=Loader)  # SafeLoader subclass: plain data only
        except yaml.YAMLError as e:
            raise UsageError(f"{rel}: YAML error: {e}") from e
        if not isinstance(doc, dict) or not isinstance(doc.get("groups"), list):
            continue
        lines, found = text.splitlines(), []
        for g in doc["groups"]:
            for r in (g or {}).get("rules") or []:
                if isinstance(r, dict) and "alert" in r:
                    ann = r.get("annotations") or {}
                    url = ann.get("runbook_url")
                    found.append(
                        Alert(str(r["alert"]), rel, alert_line(lines, str(r["alert"])), str(url or "").strip())
                    )
        if found:
            rules_files.append(rel)
            alerts += found
    return alerts, rules_files


def read_allow(path: str) -> list:
    """allow.tsv: alert<TAB>rule<TAB>reason; one alert, one rule per row, no wildcards, reason >= 20 chars."""
    rows = []
    with open(path, encoding="utf-8") as fh:
        for n, raw in enumerate(fh, 1):
            if not raw.strip() or raw.startswith("#"):
                continue
            cols = raw.rstrip("\n").split("\t")
            if len(cols) != 3 or cols[1].strip() not in RULES or len(cols[2].strip()) < 20:
                raise UsageError(f"{path}:{n}: need alert<TAB>R1..R5<TAB>reason (>= 20 characters)")
            if any(c in cols[0] for c in "*?[]") or not cols[0].strip():
                raise UsageError(f"{path}:{n}: one exact alert name per row, no wildcards")
            rows.append({"line": n, "subject": cols[0].strip(), "rule": cols[1].strip(), "reason": cols[2].strip()})
    return rows


def audit(root: str, allow_path: str | None) -> Result:
    files = tracked(root)
    fileset = set(files)
    res = Result()
    res.alerts, res.rules_files = load_alerts(root, files)
    if not res.alerts:
        raise UsageError(f"{root}: no alerting rules found")
    md_cache: dict = {}

    def markdown(rel: str):
        if rel not in md_cache:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                lines = fh.read().splitlines()
            md_cache[rel] = (lines, parse_headings(lines), html_anchors(lines))
        return md_cache[rel]

    for a in res.alerts:
        where = f"{a.file}:{a.line}"
        row = {"alert": a.name, "file": a.file, "line": a.line, "target": "", "section": ""}
        row.update({r: "-" for r in RULES})
        res.rows.append(row)

        def fail(rule, detail, a=a, where=where, row=row):
            res.findings.append(Finding(rule, a.name, where, detail))
            row[rule] = "FAIL"

        if not a.url:
            fail("R1", "no runbook_url annotation")
            continue
        row["R1"] = "ok"
        m = URL_RE.match(a.url)
        if not m:
            fail("R2", f"not a {REPO_SLUG} blob/main or tree/main URL: {a.url}")
            continue
        kind, path, frag = m.group(1), m.group(2), m.group(3)
        target = path if kind == "blob" else f"{path}/README.md"
        if not target.endswith(".md") or target not in fileset:
            fail("R2", f"{target} is not a tracked Markdown file")
            continue
        row["R2"], row["target"] = "ok", target
        lines, heads, anchors = markdown(target)
        if not frag:
            fail("R3", f"no #anchor: the link opens the top of {target}, not the alert's section")
            continue
        head = next((h for h in heads if h.slug == frag), None)
        if head is None:
            if frag in anchors:
                ln = anchors[frag]
                prev = [h for h in heads if h.line <= ln]
                after = [h for h in heads if h.line > ln]
                head = Heading(7, frag, frag, ln, after[0].line - 1 if after else len(lines))
                if prev and prev[-1].line == ln:
                    head = prev[-1]
            else:
                near = sorted(h.slug for h in heads if h.slug.split("-")[0] == frag.split("-")[0])[:3]
                hint = f" (headings with that stem: {', '.join(near)})" if near else ""
                fail("R3", f"#{frag} matches no heading or anchor in {target}{hint}")
                continue
        row["R3"], row["section"] = "ok", f"{target}:{head.line}-{head.end}"
        word = re.compile(r"(?<![\w-])" + re.escape(a.name) + r"(?![\w-])")
        if not any(word.search(lines[k - 1]) for k in range(head.line, head.end + 1)):
            fail("R4", f"section #{frag} ({target}:{head.line}-{head.end}) never names {a.name}")
            continue
        row["R4"] = "ok"
        ents = entries(lines, head.line, head.end, a.name, heads)
        if not any(has_command(lines, s, e) for s, e in ents):
            spots = ", ".join(f"{target}:{s}" if s == e else f"{target}:{s}-{e}" for s, e in ents) or "heading only"
            fail("R5", f"no runnable command next to {a.name} in #{frag} (entries: {spots})")
            continue
        row["R5"] = "ok"

    res.targets = sorted(md_cache)
    if allow_path:
        allow = read_allow(allow_path)
        for al in allow:
            hits = [f for f in res.findings if f.subject == al["subject"] and f.rule == al["rule"]]
            for f in hits:
                f.allowed, f.reason = True, al["reason"]
                for row in res.rows:
                    if row["alert"] == f.subject and row[f.rule] == "FAIL":
                        row[f.rule] = "ALLOW"
            if not hits:
                res.stale.append(al)
    return res


def summary(res: Result) -> dict:
    open_ = [f for f in res.findings if not f.allowed]
    return {
        "rules_files": len(res.rules_files),
        "alerts": len(res.alerts),
        "runbook_targets": len(res.targets),
        "unique_urls": len({a.url for a in res.alerts if a.url}),
        "pass_all": sum(all(r[c] == "ok" for c in RULES) for r in res.rows),
        "open_by_rule": {c: sum(f.rule == c for f in open_) for c in RULES},
        "open": len(open_) + len(res.stale),
        "allowed": sum(f.allowed for f in res.findings),
        "stale_allow": len(res.stale),
    }


def write_tsv(res: Result, path: str) -> None:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("alert\trules_file:line\ttarget\tsection\t" + "\t".join(RULES) + "\n")
        for r in res.rows:
            fh.write(f"{r['alert']}\t{r['file']}:{r['line']}\t{r['target']}\t{r['section']}\t")
            fh.write("\t".join(r[c] for c in RULES) + "\n")


def write_md(res: Result, path: str) -> None:
    s = summary(res)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(f"# runbookcheck report\n\nalerts={s['alerts']} open={s['open']} allowed={s['allowed']}\n\n")
        fh.write("| alert | rules file:line | section | " + " | ".join(RULES) + " |\n")
        fh.write("|---|---|---|" + "---|" * len(RULES) + "\n")
        for r in res.rows:
            fh.write(f"| {r['alert']} | {r['file']}:{r['line']} | {r['section']} | ")
            fh.write(" | ".join(r[c] for c in RULES) + " |\n")
        if res.findings or res.stale:
            fh.write("\n## Findings\n\n")
            for f in res.findings:
                fh.write(f"- {'ALLOW' if f.allowed else 'OPEN'} {f.rule} `{f.where}` {f.subject}: {f.detail}\n")
            for al in res.stale:
                fh.write(f"- OPEN stale-allow allow.tsv:{al['line']} {al['subject']} {al['rule']}\n")


def main(argv=None) -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.dirname(here), help="repository root (default: this checkout)")
    ap.add_argument("--allow", default=os.path.join(here, "allow.tsv"), help="allowlist (alert, rule, reason)")
    ap.add_argument("--no-allow", action="store_true", help="ignore the allowlist (raw findings)")
    ap.add_argument("--json", action="store_true", help="JSON output")
    ap.add_argument("--tsv", help="write the per-alert table as TSV to this file")
    ap.add_argument("--md", help="write the per-alert table and findings as Markdown to this file")
    ap.add_argument("--rows", action="store_true", help="also print the per-alert table (TSV) to stdout")
    args = ap.parse_args(argv)
    try:
        res = audit(args.root, None if args.no_allow else args.allow)
    except (UsageError, OSError, UnicodeDecodeError) as e:
        print(f"runbookcheck: error: {e}", file=sys.stderr)
        return 2
    s = summary(res)
    if args.tsv:
        write_tsv(res, args.tsv)
    if args.md:
        write_md(res, args.md)
    if args.json:
        print(json.dumps({"summary": s, "findings": [asdict(f) for f in res.findings], "stale": res.stale,
                          "rows": res.rows}, indent=1))  # fmt: skip
        return 1 if s["open"] else 0
    if args.rows:
        print("alert\trules_file:line\tsection\t" + "\t".join(RULES))
        for r in res.rows:
            print(f"{r['alert']}\t{r['file']}:{r['line']}\t{r['section'] or '-'}\t" + "\t".join(r[c] for c in RULES))
    for f in res.findings:
        extra = f"  [{f.reason}]" if f.allowed else ""
        print(f"{'ALLOW' if f.allowed else 'OPEN '} {f.rule} {f.where} {f.subject}: {f.detail}{extra}")
    for al in res.stale:
        print(f"OPEN  stale-allow allow.tsv:{al['line']} {al['subject']} {al['rule']}: matches no finding")
    print(
        f"SUMMARY rules_files={s['rules_files']} alerts={s['alerts']} unique_urls={s['unique_urls']} "
        f"runbook_targets={s['runbook_targets']} pass_all={s['pass_all']} "
        + " ".join(f"{c}={n}" for c, n in s["open_by_rule"].items())
    )
    print(f"open={s['open']} allowed={s['allowed']}")
    return 1 if s["open"] else 0


if __name__ == "__main__":
    sys.exit(main())
