#!/usr/bin/env python3
"""Mutation controls for pft-pubscan: each mutant disables one rule, guard or privacy step in a copy of
pft_pubscan.py; the pytest suite must fail on every one. The unmutated copy must pass first (baseline).

Usage: python3 -I tests/mutate.py   (scratch under $TEST_TMPDIR or ~/.cache; exit 0 only if all CAUGHT)
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
SRC = HERE.parent / "pft_pubscan.py"
TIMEOUT = 120

MUTANTS = [
    (
        "M01",
        "ipv4 rule off",
        'yield "public-ip", str(ip)\n        if ":" not in text:',
        'pass\n        if ":" not in text:',
    ),
    ("M02", "version/section guard off", "if version_context(text, m.start(), m.end()):", "if False:"),
    (
        "M03",
        "ipv6 2000::/3 limit off",
        'if ip in ipaddress.IPv6Network("2000::/3") and ip.is_global',
        "if ip.is_global",
    ),
    ("M04", "ipv6 rule off", 'if ":" not in text:\n            return', "if True:\n            return"),
    (
        "M05",
        "[allow] ips ignored",
        "return any(ip.version == n.version and ip in n for n in self.cfg.allow_nets)",
        "return False",
    ),
    ("M06", "fqdn prefix match off", 'cands.update(".".join(parts[:i]) for i in range(1, len(parts)))', "pass"),
    ("M07", "host-name rule off", 'yield "host-name", c', "pass"),
    ("M08", "user-name rule off", 'yield "user-name", c', "pass"),
    (
        "M09",
        "home_users allow ignored",
        "if name and not any(fnmatch.fnmatch(name.lower(), a) for a in self.cfg.home_allow):",
        "if name:",
    ),
    ("M10", "ntfy url rule off", 'yield "ntfy", m.group("topic")', "pass"),
    ("M11", "ntfy topic allow ignored", ' and m.group("topic").lower() not in self.cfg.ntfy_allow:', ":"),
    ("M12", "ntfy topic literal off", 'yield "ntfy", m.group(0)', "pass"),
    (
        "M13",
        "seed checksum ignored",
        "if hashlib.sha256(hashlib.sha256(body).digest()).digest()[:4] != chk:",
        "if False:",
    ),
    ("M14", "seed rule off", "if is_seed(m.group(0)):", "if False:"),
    ("M15", "hex key field off", "if hexlike or mixed:", "if mixed:"),
    ("M16", "PEM/GitHub/ntfy token off", "for rx in (PEM_RE, GH_TOKEN_RE, NTFY_TOKEN_RE):", "for rx in ():"),
    (
        "M17",
        "offset validity off",
        "if (hh, mm) == (0, 0) or hh > 14 or mm not in (0, 30, 45):",
        "if (hh, mm) == (0, 0):",
    ),
    ("M18", "zero offset not exempt", "if (hh, mm) == (0, 0) or hh > 14", "if hh > 14"),
    ("M19", "zone abbreviation off", 'yield "utc-offset", m.group("tz")', "pass"),
    ("M20", "time-range guard off", "return not is_range", "return True"),
    ("M21", "clock offset form off", "for rx in (ISO_OFFSET_RE, CLOCK_OFFSET_RE):", "for rx in (ISO_OFFSET_RE,):"),
    ("M22", "pragma ignored", 'if m.group(1) is None or rule in m.group(1).split(","):', "if False:"),
    ("M23", "pragma over-allows", 'if m.group(1) is None or rule in m.group(1).split(","):', "if True:"),
    (
        "M24",
        "[allow-paths] ignored",
        "return any(rule in rules and fnmatch.fnmatch(path, g) for g, rules in self.cfg.path_rules)",
        "return False",
    ),
    (
        "M25",
        "[allow-paths] over-allows",
        "return any(rule in rules and fnmatch.fnmatch(path, g) for g, rules in self.cfg.path_rules)",
        "return any(fnmatch.fnmatch(path, g) for g, rules in self.cfg.path_rules)",
    ),
    (
        "M26",
        "sha256 allow ignored",
        'return hashlib.sha256(value.encode("utf-8", "surrogateescape")).hexdigest() in self.cfg.allow_sha256',
        "return False",
    ),
    ("M27", "validator-token off", "yield lineno, text.strip(), text\n            in_sec = None", "in_sec = None"),
    (
        "M28",
        "token section reset off",
        'elif in_sec and text.strip() and not text.lstrip().startswith(("#", ";")):',
        "elif False:",
    ),
    ("M29", "padding compare off", "if len({r[1] for r in block}) > 1:", "if False:"),
    ("M30", "padding window ignored", " and (not block or row[0] - block[-1][0] <= self.cfg.padding_window)", ""),
    (
        "M31",
        "staged added-line filter off",
        "findings += [f for f in sc.scan_lines(path, lines) if f.line in want]",
        "findings += sc.scan_lines(path, lines)",
    ),
    ("M32", "single-line hunk count wrong", "int(m.group(2) if m.group(2) is not None else 1)", "int(m.group(2) or 0)"),
    (
        "M33",
        "history text privacy off",
        "if not args.summary and (not private or args.details):\n        for f in findings:",
        "if not args.summary:\n        for f in findings:",
    ),
    (
        "M34",
        "history json privacy off",
        'if not args.summary and (not private or args.details):\n            doc["findings"]',
        'if not args.summary:\n            doc["findings"]',
    ),
    (
        "M35",
        "fingerprint not keyed",
        "self._mac = hmac.new(key, digestmod=hashlib.sha256)",
        'self._mac = hmac.new(b"", digestmod=hashlib.sha256)',
    ),
    ("M36", "binary skip off", 'if b"\\0" in data[:8192]:', "if False:"),
    (
        "M37",
        "cache dirs scanned",
        "if SKIP_DIRS & set(p.relative_to(base).parts)",
        'if {".git"} & set(p.relative_to(base).parts)',
    ),
    ("M38", "exit code always 0", "return 1 if findings else 0\n    except", "return 0\n    except"),
    (
        "M39",
        "unknown rule accepted",
        "if bad:\n            raise UsageError",
        "if False:\n            raise UsageError",
    ),
    ("M40", "non-global ipv4 flagged", "if ip.is_global and not ip.is_multicast", "if not ip.is_multicast"),
    (
        "M41",
        "rule selection ignored",
        "if rule not in enabled or pragma_allows(text, rule)",
        "if pragma_allows(text, rule)",
    ),
]


def run(module: Path, scratch: Path):
    env = {**os.environ, "PUBSCAN_MODULE": str(module), "TMPDIR": str(scratch), "PYTHONDONTWRITEBYTECODE": "1"}
    cmd = [
        sys.executable,
        "-m",
        "pytest",
        "-q",
        "-x",
        "-p",
        "no:cacheprovider",
        "--basetemp",
        str(scratch / "pt"),
        str(HERE / "test_pubscan.py"),
    ]
    p = subprocess.Popen(
        cmd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        text=True,
        cwd=str(scratch),
    )
    try:
        out, _ = p.communicate(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, _ = p.communicate()
        return None, out
    return p.returncode, out


def reason(out: str) -> str:
    for line in out.splitlines():
        if line.startswith("FAILED "):
            return line[7:].split(" - ")[0].split("::", 1)[-1].split("[")[0]  # no parameter ids (fixture values)
    return "?"


def main() -> int:
    base = Path(os.environ.get("TEST_TMPDIR", Path.home() / ".cache"))
    base.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="pubscan-mut.", dir=base))
    src = SRC.read_text()
    failures = 0
    try:
        scratch = root / "baseline"
        scratch.mkdir()
        shutil.copy(SRC, scratch / "pft_pubscan.py")
        rc, out = run(scratch / "pft_pubscan.py", scratch)
        tail = out.strip().splitlines()[-1] if out.strip() else ""
        print(f"BASELINE rc={rc} {tail}")
        if rc != 0:
            print("FAIL baseline does not pass; mutants not run")
            return 1
        for mid, desc, old, new in MUTANTS:
            n = src.count(old)
            if n != 1:
                print(f"FAIL {mid} NOT APPLIED ({n} matches) - {desc}")
                failures += 1
                continue
            scratch = root / mid
            scratch.mkdir()
            (scratch / "pft_pubscan.py").write_text(src.replace(old, new))
            rc, out = run(scratch / "pft_pubscan.py", scratch)
            if rc is None:
                print(f"FAIL {mid} TIMEOUT - {desc}")
                failures += 1
            elif rc == 1 and "FAILED " in out:
                print(f"CAUGHT {mid} - {desc} - killed by {reason(out)}")
            else:
                print(f"FAIL {mid} SURVIVED rc={rc} - {desc}")
                failures += 1
        caught = len(MUTANTS) - failures
        print(f"RESULT: {'PASS' if failures == 0 else 'FAIL'} - mutants caught {caught}/{len(MUTANTS)}")
        return 0 if failures == 0 else 1
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
