#!/usr/bin/python3 -I
"""lint_raw_ntfy: fail if any host code outside pft-push still talks to ntfy itself (quiet-alerts part 2).

Usage: python3 -I quiet-alerts/lint_raw_ntfy.py [REPO_ROOT]      (default: the repo this file is in)

A raw send is
  shell : a `curl` command whose text (the line plus its backslash/`-K <(` continuation lines, up to 6) names
          NTFY_SERVER, NTFY_TOPIC or an ntfy.sh URL;
  python: a `urlopen(` call with NTFY_SERVER / NTFY_TOPIC on that line or one of the 6 lines before it (where the
          URL or the request is built); a urlopen of anything else (e.g. a Prometheus query) is not a send.
Scanned: every *.sh and *.py that is host code, i.e. not under tests/, drill/, logs/, data/, report/ and not a
drill, proof or test runner by name (those point at throwaway topics on purpose). Allowed senders:
  quiet-alerts/pft-push.sh   the helper itself
  alerts/ntfy_bridge.py      the Alertmanager -> ntfy bridge (part 1: routed by Alertmanager, not by scripts)
  quiet-alerts/lint_raw_ntfy.py   this lint (its docstring names the patterns)
Output: one `RAW file:line: text` per send site, then `RESULT: N raw send(s) in M file(s)`.
Exit: 0 none, 1 raw sends found, 2 usage error.
"""

import re
import sys
from pathlib import Path

ALLOWED = {
    "quiet-alerts/pft-push.sh",
    "alerts/ntfy_bridge.py",
    "quiet-alerts/lint_raw_ntfy.py",
}
SKIP_DIRS = {"tests", "drill", "logs", "data", "report", ".git", "__pycache__"}
SKIP_NAME = re.compile(
    r"(^|[-_/])(drill|proof|test|tests|mutants?|live-run|record)([-_.]|$)"
)
NTFY = re.compile(r"NTFY_SERVER|NTFY_TOPIC|ntfy\.sh/")
CURL = re.compile(r"(^|[\s;|&(`$])curl\s")
URLOPEN = re.compile(r"\burlopen\(")


def candidates(root):
    for p in sorted(root.rglob("*")):
        if p.suffix not in (".sh", ".py") or not p.is_file():
            continue
        rel = p.relative_to(root)
        if SKIP_DIRS & set(rel.parts[:-1]) or SKIP_NAME.search(rel.name):
            continue
        yield p, rel.as_posix()


def shell_sites(lines):
    out = []
    for i, ln in enumerate(lines):
        code = ln.split("#", 1)[0] if not ln.lstrip().startswith("#") else ""
        if not CURL.search(code):
            continue
        stmt = [code]
        j = i
        while (
            j + 1 < len(lines)
            and len(stmt) < 7
            and (
                lines[j].rstrip().endswith("\\")
                or "<(" in lines[j]
                and ")" not in lines[j].split("<(", 1)[1]
            )
        ):
            j += 1
            stmt.append(lines[j])
        if NTFY.search("\n".join(stmt)):
            out.append(i + 1)
    return out


def python_sites(lines):
    return [
        i + 1
        for i, ln in enumerate(lines)
        if URLOPEN.search(ln)
        and not ln.lstrip().startswith("#")
        and NTFY.search("\n".join(lines[max(0, i - 6) : i + 1]))
    ]


def main(argv):
    if len(argv) > 1:
        print(__doc__.split("\n\n", 1)[0], file=sys.stderr)
        return 2
    root = Path(argv[0] if argv else Path(__file__).resolve().parent.parent).resolve()
    if not (root / "quiet-alerts").is_dir():
        print(f"lint_raw_ntfy: {root} is not the repo root", file=sys.stderr)
        return 2
    hits, files = 0, set()
    for path, rel in candidates(root):
        if rel in ALLOWED:
            continue
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        sites = shell_sites(lines) if path.suffix == ".sh" else python_sites(lines)
        for n in sites:
            print(f"RAW {rel}:{n}: {lines[n - 1].strip()[:120]}")
            hits += 1
            files.add(rel)
    print(f"RESULT: {hits} raw send(s) in {len(files)} file(s)")
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
