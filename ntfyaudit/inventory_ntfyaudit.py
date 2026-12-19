#!/usr/bin/python3 -I
"""inventory_ntfyaudit: list every place in this repo that can put text into an outbound ntfy message.

Usage: python3 -I ntfyaudit/inventory_ntfyaudit.py [--json] [REPO_ROOT]   (default: the repo this file is in)

Three kinds of record, each with file:line in the scanned tree:
  transport  the code that talks to ntfy itself. Since quiet-alerts part 2 only two are allowed (the raw-ntfy lint
             fails on any other): quiet-alerts/pft-push.sh send() and alerts/ntfy_bridge.py ntfy(). For each, the
             ntfy fields it sets (title, message, priority, tags, click) and where their values come from.
  wrapper    a function in a host script that runs pft-push (`push() { ... pft-push "$@"; }`, `send_ntfy() { ... }`).
  ref        any other reference to the pft-push binary (variable default, install line, `pft-push version`),
             listed so a reader can check that none of them sends.
  call       one call of pft-push, either direct or through a wrapper: mode (page, resolve, digest, deliver),
             key/source, and the TITLE and MESSAGE expressions as they appear in the source.
Scanned: the same host-code set as quiet-alerts/lint_raw_ntfy.py (*.sh and *.py outside tests/, drill/, logs/,
data/, report/, and not a drill/proof/test/record runner by name).

Exit: 0 inventory written, 2 usage error or a transport could not be located (the tree changed shape).
"""

import json
import re
import sys
from pathlib import Path

SKIP_DIRS = {"tests", "drill", "logs", "data", "report", ".git", "__pycache__", "ntfyaudit"}
SKIP_NAME = re.compile(r"(^|[-_/])(drill|proof|test|tests|mutants?|live-run|record)([-_.]|$)")
PUSH_BIN = re.compile(r"(\$\{?PFT_PUSH_BIN\b[^\s\"]*\}?|/usr/local/bin/pft-push)\"?")
WRAPPER_DEF = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{")
MODES = ("page", "digest", "deliver")
VALUE_OPTS = {"--key", "--hold", "--priority", "--tags", "--env", "--source", "--resolve"}
# transports: (file, anchor regex for the send line, fields it sets -> where the value comes from)
TRANSPORTS = {
    "quiet-alerts/pft-push.sh": {
        "anchor": r'curl "\$\{args\[@\]\}" --data-binary @-',
        "fields": {
            "title": "TITLE argument of page/deliver (Title: header, made one line)",
            "message": "MESSAGE argument of page/deliver (request body; the daily digest body for deliver)",
            "priority": "--priority (page default high, deliver default low)",
            "tags": "--tags (optional)",
            "click": "never set",
        },
    },
    "alerts/ntfy_bridge.py": {
        "anchor": r"urllib\.request\.urlopen\(req",
        "fields": {
            "title": "messages(): [STATUS] + labels.alertname (+ xN when folded)",
            "message": "messages(): annotations.summary of each alert (alertname if absent), up to MAX_LINES",
            "priority": "messages(): high if any severity=critical, low if resolved, else default",
            "tags": "fixed rotating_light",
            "click": "never set",
        },
    },
}


def host_files(root):
    for p in sorted(root.rglob("*")):
        if p.suffix not in (".sh", ".py") or not p.is_file():
            continue
        rel = p.relative_to(root)
        if SKIP_DIRS & set(rel.parts[:-1]) or SKIP_NAME.search(rel.name):
            continue
        yield p, rel.as_posix()


def statement(lines, i, limit=8):
    """Line i joined with its backslash continuation lines (at most `limit` lines)."""
    parts = [lines[i].rstrip()]
    j = i
    while parts[-1].endswith("\\") and j + 1 < len(lines) and len(parts) < limit:
        parts[-1] = parts[-1][:-1]
        j += 1
        parts.append(lines[j].strip())
    return " ".join(p.strip() for p in parts)


def words_after(text, start):
    """Shell words from text[start:] (quotes and $( ) / ${ } kept as written) up to the first unquoted control
    operator (; & |) or redirection (< >) outside any substitution."""
    s, out, cur, i = text[start:], [], "", 0
    quote, depth = None, 0  # quote: None, "'" or '"'; depth: open $( / ${ / $(( levels
    while i < len(s):
        c = s[i]
        if quote == "'":
            quote = None if c == "'" else quote
        elif c == "\\" and i + 1 < len(s):
            cur += c
            i += 1
            c = s[i]
        elif s.startswith("$(", i) or s.startswith("${", i):
            depth += 1
            cur += s[i]
            i += 1
            c = s[i]
        elif depth and c in ")}":
            depth -= 1
        elif c == '"' and not depth:
            quote = None if quote == '"' else '"'
        elif c == "'" and not quote and not depth:
            quote = "'"
        elif not quote and not depth and (c.isspace() or c in ";&|<>"):
            if cur and not (c in "<>" and cur.isdigit()):  # `2>&1`: the fd number is not a word
                out.append(cur)
            cur = ""
            if c.isspace():
                i += 1
                continue
            break
        cur += c
        i += 1
    if cur:
        out.append(cur)
    return out


def parse_args(words):
    """pft-push argument words -> (mode, key_or_source, positionals)."""
    if not words or words[0] not in MODES:
        return None
    mode, opts, pos = words[0], {}, []
    k = 1
    while k < len(words):
        w = words[k]
        if w in VALUE_OPTS and k + 1 < len(words):
            opts[w] = words[k + 1]
            k += 2
            continue
        pos.append(w)
        k += 1
    if mode == "page" and "--resolve" in opts:
        mode, ident = "resolve", opts["--resolve"]
    else:
        ident = opts.get("--key") or opts.get("--source") or ""
    return mode, ident, pos


def scan_file(text, rel):
    lines = text.splitlines()
    wrappers, calls, refs = [], [], []
    for i, ln in enumerate(lines):
        code = ln.split("#", 1)[0] if not ln.lstrip().startswith("#") else ""
        m = PUSH_BIN.search(code)
        if not m:
            continue
        stmt = statement(lines, i)
        pos_in_stmt = stmt.find(m.group(0))
        rest = words_after(stmt, pos_in_stmt + len(m.group(0)))
        # a wrapper body: `"$PFT_PUSH_BIN" "$@"` or a fixed mode with "$1" "$2"; find the enclosing function name
        fn = None
        for k in range(i, max(-1, i - 4), -1):
            d = WRAPPER_DEF.match(lines[k])
            if d:
                fn = d.group(1)
                break
        if fn and rest and (rest[0] == '"$@"' or "$1" in " ".join(rest)):
            fixed = parse_args([w for w in rest if w != '"$@"']) if rest[0] != '"$@"' else None
            wrappers.append(
                {
                    "kind": "wrapper",
                    "file": rel,
                    "line": i + 1,
                    "name": fn,
                    "fixed_mode": fixed[0] if fixed else None,
                    "fixed_ident": fixed[1] if fixed else None,
                }
            )
            continue
        parsed = parse_args(rest)
        if parsed:
            mode, ident, pos = parsed
            calls.append(call_rec(rel, i + 1, "direct", mode, ident, pos))
        else:  # not a send: the variable's default, an install/-x test, `pft-push version` ...
            refs.append({"kind": "ref", "file": rel, "line": i + 1, "text": code.strip()[:160]})
    for w in wrappers:
        name = re.escape(w["name"])
        if w["fixed_mode"]:
            pat = re.compile(rf'(^|[\s;&|(]){name}\s+(?=["$])')
        else:
            pat = re.compile(rf"(^|[\s;&|(]){name}\s+(?=(page|digest|deliver)\b)")
        for i, ln in enumerate(lines):
            if i + 1 == w["line"] or ln.lstrip().startswith("#") or WRAPPER_DEF.match(ln):
                continue
            code = ln.split(" #", 1)[0]
            m = pat.search(code)
            if not m:
                continue
            stmt = statement(lines, i)
            start = stmt.find(code[m.start() :].lstrip()) + len(w["name"]) + 1
            words = words_after(stmt, start)
            if w["fixed_mode"]:
                mode, ident, pos = w["fixed_mode"], w["fixed_ident"], words
            else:
                parsed = parse_args(words)
                if not parsed:
                    continue
                mode, ident, pos = parsed
            calls.append(call_rec(rel, i + 1, f"via {w['name']}() L{w['line']}", mode, ident, pos))
    return wrappers, calls, refs


def call_rec(rel, line, via, mode, ident, pos):
    return {
        "kind": "call",
        "file": rel,
        "line": line,
        "via": via,
        "mode": mode,
        "ident": ident,
        "title": pos[0] if pos else "",
        "message": pos[1] if len(pos) > 1 else "",
    }


def python_calls(text, rel):
    """Python code that runs pft-push through subprocess with a literal mode word ("deliver", ...)."""
    out = []
    for i, ln in enumerate(text.splitlines()):
        m = re.search(r'\[\s*push\s*,\s*"(page|digest|deliver)"', ln)
        if m:
            out.append(call_rec(rel, i + 1, "subprocess", m.group(1), "", ["title (argument)", "body (argument)"]))
    return out


def transports(root):
    out = []
    for rel, spec in TRANSPORTS.items():
        p = root / rel
        if not p.is_file():
            raise LookupError(f"transport missing: {rel}")
        hits = [i + 1 for i, ln in enumerate(p.read_text().splitlines()) if re.search(spec["anchor"], ln)]
        if len(hits) != 1:
            raise LookupError(f"transport anchor in {rel}: expected 1 line, found {len(hits)}")
        out.append({"kind": "transport", "file": rel, "line": hits[0], "fields": spec["fields"]})
    return out


def inventory(root):
    recs = transports(root)
    for p, rel in host_files(root):
        if rel in TRANSPORTS:
            continue
        text = p.read_text(errors="replace")
        if p.suffix == ".sh":
            w, c, r = scan_file(text, rel)
            recs += w + c + r
        else:
            recs += python_calls(text, rel)
    return recs


def render_text(recs):
    lines = []
    for r in recs:
        if r["kind"] == "transport":
            lines.append(f"TRANSPORT {r['file']}:{r['line']}")
            lines += [f"  field {k}: {v}" for k, v in r["fields"].items()]
        elif r["kind"] == "wrapper":
            fixed = f" fixed={r['fixed_mode']}:{r['fixed_ident']}" if r["fixed_mode"] else " args=passthrough"
            lines.append(f"WRAPPER {r['file']}:{r['line']} {r['name']}(){fixed}")
        elif r["kind"] == "ref":
            lines.append(f"REF {r['file']}:{r['line']} (not a send) {r['text']}")
        else:
            lines.append(
                f"CALL {r['file']}:{r['line']} {r['mode']} ident={r['ident'] or '-'} {r['via']}"
                f" | title={r['title'] or '-'} | message={r['message'] or '-'}"
            )
    n = {k: sum(1 for r in recs if r["kind"] == k) for k in ("transport", "wrapper", "call", "ref")}
    modes = {}
    for r in recs:
        if r["kind"] == "call":
            modes[r["mode"]] = modes.get(r["mode"], 0) + 1
    lines.append(
        f"RESULT: transports={n['transport']} wrappers={n['wrapper']} calls={n['call']} refs={n['ref']} "
        + " ".join(f"{k}={modes[k]}" for k in sorted(modes))
        + f" files={len({r['file'] for r in recs})}"
    )
    return "\n".join(lines)


def main(argv):
    args = [a for a in argv if a != "--json"]
    if len(args) > 1 or any(a.startswith("-") for a in args):
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    root = Path(args[0]) if args else Path(__file__).resolve().parent.parent
    if not root.is_dir():
        print(f"inventory: not a directory: {root}", file=sys.stderr)
        return 2
    try:
        recs = inventory(root)
    except LookupError as e:
        print(f"inventory: {e}", file=sys.stderr)
        return 2
    print(json.dumps(recs, indent=1) if "--json" in argv else render_text(recs))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
