#!/usr/bin/env python3
"""Independent oracle for the PR #510 review: list every structural difference
between two postfiat.rpc-upgrade-capture.v1 files, per probe response.
Prints pointers present in only one side and pointers whose JSON type differs
(array indices collapsed to /*, so length changes are not differences), then a
count line. Values that only change (heights, hashes, timings) are counted, not listed.
Usage: capdiff.py BASELINE CANDIDATE"""
import json
import sys


def kind(v):
    if isinstance(v, bool):
        return "bool"
    if isinstance(v, int):
        return "int"
    return {float: "float", str: "str", type(None): "null", dict: "object", list: "array"}[type(v)]


def walk(v, path, out):
    out.setdefault(path, set()).add(kind(v))
    if isinstance(v, dict):
        for k, c in v.items():
            walk(c, path + "/" + k.replace("~", "~0").replace("/", "~1"), out)
    elif isinstance(v, list):
        for c in v:
            walk(c, path + "/*", out)


def scalars(v, path, out):
    if isinstance(v, dict):
        for k, c in v.items():
            scalars(c, f"{path}/{k}", out)
    elif isinstance(v, list):
        for i, c in enumerate(v):
            scalars(c, f"{path}/{i}", out)
    else:
        out[path] = v


def main():
    a, b = (json.load(open(p, encoding="utf-8"))["methods"] for p in sys.argv[1:3])
    only_a = only_b = retyped = changed = 0
    for m in sorted(set(a) | set(b)):
        for pid in sorted(set(a.get(m, {})) | set(b.get(m, {}))):
            if pid not in a.get(m, {}) or pid not in b.get(m, {}):
                print(f"PROBE-ONLY-IN-{'A' if pid in a.get(m, {}) else 'B'} {m}/{pid}")
                continue
            ra, rb = a[m][pid]["response"], b[m][pid]["response"]
            ta, tb = {}, {}
            walk(ra, "", ta)
            walk(rb, "", tb)
            base = f"/methods/{m}/{pid}/response"
            for p in sorted(set(ta) - set(tb)):
                only_a += 1
                print(f"ONLY-A {base}{p} {sorted(ta[p])}")
            for p in sorted(set(tb) - set(ta)):
                only_b += 1
                print(f"ONLY-B {base}{p} {sorted(tb[p])}")
            for p in sorted(set(ta) & set(tb)):
                if ta[p] != tb[p]:
                    retyped += 1
                    print(f"TYPE {base}{p} {sorted(ta[p])} -> {sorted(tb[p])}")
            sa, sb = {}, {}
            scalars(ra, "", sa)
            scalars(rb, "", sb)
            changed += sum(1 for p in set(sa) & set(sb) if sa[p] != sb[p])
    print(f"CAPDIFF only_in_baseline={only_a} only_in_candidate={only_b} type_changed={retyped} "
          f"scalar_values_changed={changed}")


if __name__ == "__main__":
    main()
