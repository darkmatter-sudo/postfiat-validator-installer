#!/usr/bin/env python3
"""Mutation check for pft-fswatch: each mutant changes one line of fswatch.py (M*) or alerts/fswatch.rules.yml (R*)
in a scratch copy; the offline suite (pytest tests/) or promtool test rules fswatch.tests.yml must then FAIL
(killed). The unmutated copy must PASS first (control), or nothing is graded.
Usage: python3 -u fswatch/tests/mutants.py [OUTDIR]     (from the repo root; needs docker for the R* mutants)
Writes OUTDIR/<id>.log per mutant (the suite output plus its MUTANT_RESULT line) when OUTDIR is given.
Prints one MUTANT_RESULT line per mutant and "RESULT: killed=K survived=S control=ok|FAIL"; exit 0 only if every
mutant is killed and the control passes.
"""

import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
ALERTS = os.path.join(PKG, "..", "alerts")
PROM_IMAGE = "prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06"

# id, file, old, new, what it breaks
MUTANTS = [
    (
        "M01",
        "fswatch.py",
        'fs["inodes_used_ratio"] >= inode_threshold',
        'fs["inodes_used_ratio"] > inode_threshold',
        "inode threshold no longer inclusive",
    ),
    (
        "M02",
        "fswatch.py",
        'fs["ext4"]["last_error_time"] >= btime',
        'fs["ext4"]["last_error_time"] > btime',
        "an error in the boot second is not error_readonly",
    ),
    (
        "M03",
        "fswatch.py",
        'ro = "ro" in r["mount_opts"] or "ro" in r["super_opts"]',
        'ro = "ro" in r["mount_opts"]',
        "superblock ro (errors=remount-ro after an error) ignored",
    ),
    (
        "M04",
        "fswatch.py",
        're.fullmatch(expected_ro, r["mountpoint"])',
        're.match(expected_ro, r["mountpoint"])',
        "EXPECTED_RO prefix-matches",
    ),
    ("M05", "fswatch.py", "    up = not errors\n", "    up = True\n", "read errors still report up 1"),
    (
        "M06",
        "fswatch.py",
        '    rc = 2 if errors else (1 if any(fs["findings"]',
        '    rc = 0 if errors else (1 if any(fs["findings"]',
        "read errors exit 0",
    ),
    (
        "M07",
        "fswatch.py",
        '"mountpoint": unescape(f[4]),',
        '"mountpoint": f[4],',
        "mountinfo octal escapes kept",
    ),
    (
        "M08",
        "fswatch.py",
        '            if fs["ext4"] is None:\n                errors.append(f"{dev}: ext4 sysfs folder missing")\n                continue\n',
        '            if fs["ext4"] is None:\n                fs["ext4"] = {"errors_count": 0, "first_error_time": 0, "last_error_time": 0}\n',
        "a missing ext4 sysfs folder reads as 0 errors",
    ),
    (
        "M09",
        "fswatch.py",
        'fs["error_readonly"] = "errors=remount-ro" in r["super_opts"] and fs["ext4"]',
        'fs["error_readonly"] = fs["ext4"]',
        "error_readonly without errors=remount-ro",
    ),
    (
        "M10",
        "fswatch.py",
        '    return str(v).replace("\\\\", "\\\\\\\\").replace(\'"\', \'\\\\"\')',
        "    return str(v).replace('\"', '\\\\\"')",
        "backslash in a label value not escaped",
    ),
    (
        "M11",
        "fswatch.py",
        "        if dev in filesystems:\n            continue\n",
        "",
        "one statvfs per mount instead of per device",
    ),
    ("M12", "fswatch.py", "        os.chmod(tmp, 0o644)\n", "", "textfile left 0600 (exporter cannot read it)"),
    (
        "M13",
        "fswatch.py",
        "        except OSError as e:\n            # an unwritable textfile",
        "        except ValueError as e:\n            # an unwritable textfile",
        "an unwritable textfile crashes (exit 1 = finding) instead of exit 2",
    ),
    (
        "M14",
        "fswatch.py",
        "        if m.group(1) != name:",
        "        if False:",
        "pull accepts another host's textfile (validator data relabelled as sentry)",
    ),
    (
        "M15",
        "fswatch.py",
        '    for need in ("pft_fswatch_up", "pft_fswatch_collect_timestamp_seconds"):',
        '    for need in ("pft_fswatch_up",):',
        "pull accepts a textfile without a collect timestamp (PFTFswatchStale blind)",
    ),
    (
        "M16",
        "fswatch.py",
        "    if len(r.stdout) > int(max_bytes):",
        "    if len(r.stdout) > 10 * int(max_bytes):",
        "pull size cap not enforced",
    ),
    (
        "M17",
        "fswatch.py",
        "    if r.returncode != 0:",
        "    if r.returncode not in (0, 1):",
        "a failed fetch (ssh/cat rc 1) is validated instead of exit 1",
    ),
    (
        "M18",
        "fswatch.py",
        '    if name == env.get("HOST_LABEL", "validator"):',
        "    if False:",
        "pull may overwrite this host's own textfile",
    ),
    (
        "R01",
        "fswatch.rules.yml",
        "(pft_fswatch_inodes_used_ratio) >= 0.90",
        "(pft_fswatch_inodes_used_ratio) > 0.90",
        "PFTInodesLow not inclusive at 90%",
    ),
    (
        "R02",
        "fswatch.rules.yml",
        "\n          or max by (host, device, fstype) (pft_fswatch_error_readonly) == 1",
        "",
        "PFTFsReadOnly misses error_readonly",
    ),
    (
        "R03",
        "fswatch.rules.yml",
        '(pft_fswatch_readonly{expected="no"})',
        "(pft_fswatch_readonly)",
        "PFTFsReadOnly pages for EXPECTED_RO mounts",
    ),
    ("R04", "fswatch.rules.yml", "        for: 5m\n", "", "PFTFsReadOnly pages without the 5m hold"),
    (
        "R05",
        "fswatch.rules.yml",
        "or max by (host) (pft_fswatch_up) == 0",
        "or max by (host) (pft_fswatch_up) == 2",
        "PFTFswatchStale ignores up 0",
    ),
]


def scratch():
    d = tempfile.mkdtemp(prefix="fswatch-mut.", dir=os.environ.get("TMPDIR"))
    shutil.copytree(PKG, os.path.join(d, "fswatch"), ignore=shutil.ignore_patterns("__pycache__", "logs", ".*cache"))
    os.mkdir(os.path.join(d, "alerts"))
    for f in ("fswatch.rules.yml", "fswatch.tests.yml"):
        shutil.copy(os.path.join(ALERTS, f), os.path.join(d, "alerts", f))
    return d


def suite(d, kind):
    if kind == "py":
        cmd = [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", "tests"]
        cwd = os.path.join(d, "fswatch")
    else:
        cmd = ["docker", "run", "--rm", "--network", "none", "--entrypoint", "promtool"]
        cmd += [
            "-v",
            os.path.join(d, "alerts") + ":/w:ro",
            "-w",
            "/w",
            PROM_IMAGE,
            "test",
            "rules",
            "fswatch.tests.yml",
        ]
        cwd = d
    p = subprocess.run(
        cmd, check=False, cwd=cwd, capture_output=True, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    )
    return p.returncode, p.stdout + p.stderr


def target(d, f):
    return os.path.join(d, "fswatch", f) if f.endswith(".py") else os.path.join(d, "alerts", f)


def failed_tests(out, kind):
    if kind == "py":
        names = [line.split(" ")[1].split("::")[-1] for line in out.splitlines() if line.startswith("FAILED ")]
    else:
        names = [
            line.strip()[len("name: ") :].rstrip(",") for line in out.splitlines() if line.strip().startswith("name: ")
        ]
    return names


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else None
    if outdir:
        os.makedirs(outdir, exist_ok=True)
    ok = True
    for kind in ("py", "rules"):
        d = scratch()
        rc, out = suite(d, kind)
        shutil.rmtree(d)
        line = f"CONTROL {kind}: rc={rc} -> {'ok (unmutated suite passes)' if rc == 0 else 'FAIL'}"
        print(line)
        if outdir:
            with open(os.path.join(outdir, f"control-{kind}.log"), "w") as fh:
                fh.write(out + line + "\n")
        ok = ok and rc == 0
    if not ok:
        print("RESULT: killed=0 survived=0 control=FAIL")
        return 2
    killed = survived = 0
    for mid, f, old, new, what in MUTANTS:
        kind = "py" if f.endswith(".py") else "rules"
        d = scratch()
        path = target(d, f)
        with open(path) as fh:
            src = fh.read()
        n = src.count(old)
        if n != 1:
            shutil.rmtree(d)
            print(f"MUTANT_RESULT {mid} ERROR: pattern found {n} times in {f}")
            return 2
        with open(path, "w") as fh:
            fh.write(src.replace(old, new))
        rc, out = suite(d, kind)
        shutil.rmtree(d)
        names = failed_tests(out, kind)
        if rc != 0 and names:
            killed += 1
            verdict = f"killed (rc={rc}; failing: {', '.join(names)})"
        else:
            survived += 1
            verdict = f"SURVIVED (rc={rc})"
        line = f"MUTANT_RESULT {mid} {f}: {what} -> {verdict}"
        print(line)
        if outdir:
            with open(os.path.join(outdir, f"{mid}.log"), "w") as fh:
                fh.write(f"mutant {mid} on {f}\n- {old!r}\n+ {new!r}\n\n{out}\n{line}\n")
    print(f"RESULT: killed={killed} survived={survived} control=ok")
    return 0 if survived == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
