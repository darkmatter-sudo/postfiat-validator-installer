#!/usr/bin/env python3
"""Mutation harness for the guarded accept renewal (accept_renew.py + the `accept` part of pft-imagescan.sh): apply
each mutant (exactly one textual match) to a copy of the module, run tests/test_accept_renew.py against the copy with
a timeout, and count it CAUGHT if the suite fails (a hang is caught too). An unmutated control run must pass first; a
mutant whose text does not match exactly once is NOT APPLIED and fails the harness.
Usage: python3 -u tests/mutate_renew.py [--timeout SEC] [--only R01,R02,...]   (--only: a dev subset; RESULT says so)
Temp files go under TEST_TMPDIR (default ~/.cache): /tmp is noexec on the hardened hosts.
"""
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FILES = {"py": "accept_renew.py", "sh": "pft-imagescan.sh", "lib": "imagescan_lib.py"}
TESTS = "tests/test_accept_renew.py"

# (id, area, target, description, old text, new text)
MUTANTS = [
    ("R01", "guard", "py", "G1 scan age not checked",
     "elif not isinstance(ts, int) or now - ts > max_age or ts > now + 300:",
     "elif not isinstance(ts, int) or ts > now + 300:"),
    ("R02", "guard", "py", "G1 age limit off by one (exactly 26 h refused)",
     "elif not isinstance(ts, int) or now - ts > max_age or ts > now + 300:",
     "elif not isinstance(ts, int) or now - ts >= max_age or ts > now + 300:"),
    ("R03", "guard", "py", "G2 image in use not checked", 'elif not im.get("in_use"):', "elif False:"),
    ("R04", "guard", "py", "G2 ambiguous prefix takes the first image",
     "im = ims[0] if len(ims) == 1 else None", "im = ims[0] if ims else None"),
    ("R05", "guard", "py", "G3 finding presence always passes",
     'out.append(("finding_present", bool(hits),', 'out.append(("finding_present", True,'),
    ("R06", "guard", "py", "G4 critical never detected",
     'crit = [f for f in hits if f.get("severity") == "critical"]', "crit = []"),
    ("R07", "guard", "py", "G5 any 'current' release is enough",
     'ok = bool(rel) and states == ["current"]', 'ok = bool(rel) and "current" in states'),
    ("R08", "guard", "py", "G5 report age not checked",
     "elif not isinstance(up_ts, int) or now - up_ts > max_age or up_ts > now + 300:",
     "elif not isinstance(up_ts, int):"),
    ("R09", "guard", "py", "G5 release not matched to the image",
     'rel = [r for r in releases(upstream) if im and r.get("image_id") == im["image_id"]]',
     "rel = [r for r in releases(upstream) if im]"),
    ("R10", "guard", "py", "renew when ANY guard passes",
     'elif all(ok for _, ok, _ in e["guards"]):', 'elif any(ok for _, ok, _ in e["guards"]):'),
    ("R11", "window", "py", "window boundary exclusive", 'e["due"] = e["days_left"] <= window',
     'e["due"] = e["days_left"] < window'),
    ("R12", "window", "py", "renewal may shorten a line", 'elif until_epoch(new) <= until_epoch(e["until"]):',
     "elif False:"),
    ("R13", "cap", "py", "no upper limit on --days", "if not 1 <= a.days <= CAP_DAYS:", "if not 1 <= a.days:"),
    ("R14", "atomic", "py", "rewritten file not re-checked",
     'if [(c["img"], c["id"]) for c in check] != before:', "if False:"),
    ("R15", "atomic", "py", "temp file left behind on failure",
     "        if os.path.exists(tmp):\n            os.unlink(tmp)\n", "        pass\n"),
    ("R16", "atomic", "py", "file mode not kept", "        os.chmod(tmp, st.st_mode & 0o7777)\n", ""),
    ("R17", "atomic", "py", "backup holds the new content, not the old",
     "        f.writelines(raw)\n    os.chmod(backup, 0o600)", "        f.writelines(out)\n    os.chmod(backup, 0o600)"),
    ("R18", "atomic", "py", "dry run writes the file", "if renew and not a.dry_run:", "if renew:"),
    ("R19", "redact", "py", "--public row leaks the finding ID",
     """name = f"key={line_key(secret, e['img'], e['id'])}" if public else""",
     """name = f"key={line_key(secret, e['img'], e['id'])} {e['id']}" if public else"""),
    ("R20", "redact", "py", "JSONL record carries the finding ID", '"key": line_key(secret, e["img"], e["id"]),',
     '"key": e["id"],'),
    ("R21", "redact", "py", "line key not keyed with the host secret",
     'return hmac.new(secret, f"{img}\\0{fid}".encode(), hashlib.sha256).hexdigest()[:12]',
     'return hashlib.sha256(f"{img}\\0{fid}".encode()).hexdigest()[:12]'),
    ("R22", "exit", "py", "refusal exits 0", "        return 1 if refused else 0\n    except",
     "        return 0\n    except"),
    ("R23", "sh", "sh", "stale accept series kept in the textfile",
     'body="$(grep -v -E "^(# (HELP|TYPE) )?${ACCEPT_SERIES}[{ ]" "$f"', 'body="$(cat "$f"'),
    ("R24", "sh", "sh", "shell swallows the refusal exit",
     '      why="$(accept_textfile)" || { echo "$why"; exit 2; }\n      exit "$rc" ;;',
     '      why="$(accept_textfile)" || { echo "$why"; exit 2; }\n      exit 0 ;;'),
    ("R25", "sh", "sh", "RENEW_DAYS from the config ignored",
     'args=(--days "$RENEW_DAYS" --window-days "$RENEW_WINDOW_DAYS")', 'args=(--window-days "$RENEW_WINDOW_DAYS")'),
    ("R26", "sh", "sh", "digest line also for a run that changed nothing",
     '[ "$res" != "0 renewed, 0 refused" ] && ', ""),
]


def suite(tmp, timeout):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    try:
        r = subprocess.run([sys.executable, "-m", "pytest", "-q", "-x", "-p", "no:cacheprovider", TESTS],
                           cwd=tmp, env=env, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "TIMEOUT", ""
    lines = r.stdout.strip().splitlines() or [""]
    killer = next((ln.split()[1] for ln in lines if ln.startswith("FAILED ")), "")
    return r.returncode, lines[-1] + (f" | killed by {killer}" if killer else "")


def copy_module(base):
    d = tempfile.mkdtemp(prefix="imagescan-renew-mut-", dir=base)
    for f in FILES.values():
        shutil.copy2(os.path.join(ROOT, f), os.path.join(d, f))
    os.makedirs(os.path.join(d, "tests"))
    shutil.copy2(os.path.join(ROOT, TESTS), os.path.join(d, TESTS))
    return d


def main():
    args = sys.argv[1:]
    timeout, only = 120, None
    while args:
        a = args.pop(0)
        if a == "--timeout":
            timeout = int(args.pop(0))
        elif a == "--only":
            only = set(args.pop(0).split(","))
        else:
            sys.exit(f"unknown argument {a}")
    base = os.environ.get("TEST_TMPDIR", os.path.expanduser("~/.cache"))
    os.makedirs(base, exist_ok=True)
    d = copy_module(base)
    caught = missed = bad = 0
    try:
        rc, last = suite(d, timeout)
        print(f"CONTROL unmutated suite: rc={rc} {last}")
        if rc != 0:
            print("RESULT: FAIL - control run does not pass")
            return 1
        for mid, area, target, desc, old, new in MUTANTS:
            if only and mid not in only:
                continue
            path = os.path.join(d, FILES[target])
            with open(path) as f:
                orig = f.read()
            n = orig.count(old)
            if n != 1:
                print(f"{mid} NOT APPLIED ({n} matches) [{area}] {desc}")
                bad += 1
                continue
            with open(path, "w") as f:
                f.write(orig.replace(old, new))
            try:
                rc, last = suite(d, timeout)
            finally:
                with open(path, "w") as f:
                    f.write(orig)
            if rc != 0:
                caught += 1
                print(f"{mid} CAUGHT [{area}] {desc}: rc={rc} {last}")
            else:
                missed += 1
                print(f"{mid} MISSED [{area}] {desc}: {last}")
    finally:
        shutil.rmtree(d, ignore_errors=True)
    total = caught + missed + bad
    scope = f" (subset --only {','.join(sorted(only))})" if only else ""
    ok = missed == 0 and bad == 0 and total > 0
    print(f"RESULT: {'PASS' if ok else 'FAIL'} - {caught}/{total} mutants caught, {missed} missed, {bad} not applied"
          f"{scope}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
