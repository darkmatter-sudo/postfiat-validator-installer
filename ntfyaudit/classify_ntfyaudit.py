#!/usr/bin/python3 -I
"""classify_ntfyaudit: audit captured ntfy payloads for sensitive text.

Usage: classify_ntfyaudit.py [--context FILE] CAPTURE.jsonl [CAPTURE.jsonl ...]

Each input line is one captured payload, as written by capture_ntfyaudit.sh:
  {"sender": "pft-watchdog", "source": "watchdog/pft-watchdog.sh:244", "host": "sentry",
   "fields": {"title": "...", "message": "...", "priority": "...", "tags": "...", "click": "..."}}
Every string field is checked with redact_ntfyaudit.detect() (classes and context file: see that module).

Output (stdout, JSON):
  {"status": "clean" | "findings" | "error",
   "counts": {"payloads": N, "findings": N, "by_class": {CLASS: N, ...}},
   "findings": [{"class", "sender", "host", "field", "match", "source"}, ...],   match is masked (a*****z)
   "errors": [{"file", "line", "error"}, ...]}
and one line on stderr: RESULT: <status> payloads=N findings=N errors=N.
Exit: 0 clean, 1 findings, 2 execution error (unreadable input, bad JSON line, bad context, usage). Errors win:
a run with errors exits 2 even if it also found something, so a broken capture can never read as clean.
"""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import redact_ntfyaudit as rd

FIELDS = ("title", "message", "priority", "tags", "click")


def classify(paths, ctx):
    findings, errors, payloads = [], [], 0
    for path in paths:
        try:
            lines = Path(path).read_text().splitlines()
        except OSError as e:
            errors.append({"file": str(path), "line": 0, "error": f"{type(e).__name__}: {e.strerror}"})
            continue
        for n, ln in enumerate(lines, 1):
            if not ln.strip():
                continue
            try:
                rec = json.loads(ln)
                fields = rec["fields"]
                if not isinstance(fields, dict):
                    raise TypeError("fields is not an object")
            except (ValueError, KeyError, TypeError) as e:
                errors.append({"file": str(path), "line": n, "error": f"bad payload record: {type(e).__name__}"})
                continue
            payloads += 1
            for field in FIELDS:
                text = fields.get(field)
                if not isinstance(text, str) or not text:
                    continue
                for cls, a, b in rd.detect(text, ctx):
                    findings.append(
                        {
                            "class": cls,
                            "sender": str(rec.get("sender", "?")),
                            "host": str(rec.get("host", "?")),
                            "field": field,
                            "match": rd.mask(text[a:b]),
                            "source": str(rec.get("source", "?")),
                        }
                    )
    by_class = {c: sum(1 for f in findings if f["class"] == c) for c in rd.CLASSES}
    status = "error" if errors else ("findings" if findings else "clean")
    return {
        "status": status,
        "counts": {"payloads": payloads, "findings": len(findings), "by_class": by_class},
        "findings": findings,
        "errors": errors,
    }


def main(argv):
    args, ctx_path = list(argv), None
    if len(args) >= 2 and args[0] == "--context":
        ctx_path = args[1]
        args = args[2:]
    if not args or any(a.startswith("-") for a in args):
        print("usage: classify_ntfyaudit.py [--context FILE] CAPTURE.jsonl [...]", file=sys.stderr)
        return 2
    try:
        ctx = rd.load_context(ctx_path)
    except rd.ContextError as e:
        out = {"status": "error", "counts": {"payloads": 0, "findings": 0, "by_class": {}}, "findings": []}
        out["errors"] = [{"file": ctx_path or "", "line": 0, "error": str(e)}]
        print(json.dumps(out, indent=1))
        print("RESULT: error payloads=0 findings=0 errors=1", file=sys.stderr)
        return 2
    out = classify(args, ctx)
    print(json.dumps(out, indent=1))
    c = out["counts"]
    print(
        f"RESULT: {out['status']} payloads={c['payloads']} findings={c['findings']} errors={len(out['errors'])}",
        file=sys.stderr,
    )
    return {"clean": 0, "findings": 1}.get(out["status"], 2)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
