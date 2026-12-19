#!/usr/bin/env python3
"""Make the red tree: drop named fns (with their #[test] line and doc comments) from a Rust test file.

Usage: red-port.py FILE NAME [NAME...]
Prints every removed line as 'RED-REMOVED <file line>: <text>' and exits 1 unless each NAME was removed exactly once.
"""
import re
import sys


def main():
    path, names = sys.argv[1], sys.argv[2:]
    lines = open(path, encoding="utf-8").read().split("\n")
    drop = set()
    found = {n: 0 for n in names}
    for i, line in enumerate(lines):
        m = re.match(r"^(?:pub(?:\(\w+\))? )?fn (\w+)\b", line)
        if not m or m.group(1) not in found:
            continue
        found[m.group(1)] += 1
        start = i
        while start > 0 and (lines[start - 1].startswith("///") or lines[start - 1].startswith("#[")):
            start -= 1
        depth, end, seen = 0, i, False
        for j in range(i, len(lines)):
            depth += lines[j].count("{") - lines[j].count("}")
            seen = seen or "{" in lines[j]
            if seen and depth == 0:
                end = j
                break
        else:
            print(f"RED-ERROR unbalanced braces in {m.group(1)}")
            return 1
        if end + 1 < len(lines) and lines[end + 1] == "":
            end += 1
        drop.update(range(start, end + 1))
    for i in sorted(drop):
        print(f"RED-REMOVED {i + 1}: {lines[i]}")
    open(path, "w", encoding="utf-8").write("\n".join(l for i, l in enumerate(lines) if i not in drop))
    bad = {n: c for n, c in found.items() if c != 1}
    for n, c in bad.items():
        print(f"RED-ERROR {n} matched {c} times (want 1)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
