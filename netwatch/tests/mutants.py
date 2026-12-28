#!/usr/bin/env python3
"""Mutation check for pft-netwatch: each mutant changes one line of netwatch.py (M*) or alerts/netwatch.rules.yml (R*)
in a scratch copy; the offline suite (pytest tests/) or promtool test rules netwatch.tests.yml must then FAIL
(killed). The unmutated copy must PASS first (control), or nothing is graded.
Usage: python3 -u netwatch/tests/mutants.py [OUTDIR]     (from the repo root; needs docker for the R* mutants)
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

# id, file, old, new, what it breaks, occurrences of OLD (all are replaced)
# M*: collector (pytest must fail); R*: one per rule-defining line of alerts/netwatch.rules.yml (promtool must fail)
MAXBY = "max by (host, netns, container) ("
MUTANTS = [
    (
        "M01",
        "netwatch.py",
        "    if len(rows) != 2:",
        "    if len(rows) < 2:",
        "duplicate snmp/netstat prefix lines accepted",
        1,
    ),
    (
        "M02",
        "netwatch.py",
        "    if ns == host_ns:",
        "    if False:",
        "container sharing the host netns counted twice",
        1,
    ),
    ("M03", "netwatch.py", '    if c["id"] not in ids:', "    if False:", "pid of another container accepted", 1),
    (
        "M04",
        "netwatch.py",
        "    if len(run) > 1:",
        "    if False:",
        "two running containers with one name: first wins",
        1,
    ),
    (
        "M05",
        "netwatch.py",
        'out.append({"netns": "container", "container": name, "up": data is not None,',
        'out.append({"netns": "container", "container": name, "up": True,',
        "unreadable container reported as up",
        1,
    ),
    (
        "M06",
        "netwatch.py",
        'f"pft_netwatch_up{{{h}}} {1 if up else 0}"',
        'f"pft_netwatch_up{{{h}}} 1"',
        "fail-closed up 1",
        1,
    ),
    (
        "M07",
        "netwatch.py",
        'return f\'{h},netns="{s["netns"]}",container="{esc(s["container"])}"\'',
        'return f\'{h},container="{esc(s["container"])}"\'',
        "series lose the netns label (host and container collide)",
        1,
    ),
    (
        "M08",
        "netwatch.py",
        "        os.replace(tmp, path)",
        "        os.rename(tmp, path + '.tmp')",
        "textfile not replaced atomically",
        1,
    ),
    (
        "M09",
        "netwatch.py",
        "        if m.group(1) != name:",
        "        if False:",
        "pull accepts another host's file",
        1,
    ),
    (
        "M10",
        "netwatch.py",
        'if name == env.get("HOST_LABEL", "validator"):',
        "if False:",
        "pull overwrites this host's own textfile",
        1,
    ),
    (
        "M11",
        "netwatch.py",
        "    if require_root and st.st_uid != 0:",
        "    if False:",
        "non-root config file accepted",
        1,
    ),
    (
        "M12",
        "netwatch.py",
        "            if not sep or key not in CONF_KEYS:",
        "            if not sep:",
        "unknown config key accepted",
        1,
    ),
    (
        "M13",
        "netwatch.py",
        "for k, v in mem.items()]",
        'for k, v in mem.items() if k != "pressure"]',
        "tcp_mem pressure level not exported",
        1,
    ),
    (
        "R01",
        "netwatch.rules.yml",
        'counter="ListenOverflows"}[10m])',
        'counter="ListenDrops"}[10m])',
        "overflow rule reads ListenDrops",
        1,
    ),
    (
        "R02",
        "netwatch.rules.yml",
        "          ) > 0\n        for: 5m",
        "          ) > 5\n        for: 5m",
        "overflow threshold 5",
        1,
    ),
    ("R03", "netwatch.rules.yml", "        for: 5m\n", "        for: 15m\n", "overflow hold 15 min", 1),
    ("R04", "netwatch.rules.yml", MAXBY, "max by (host) (", "host and container namespaces merged (scope lost)", 5),
    ("R05", "netwatch.rules.yml", "[30m]) > 0.02", "[30m]) > 0.04", "retransmit threshold 4 %", 1),
    ("R06", "netwatch.rules.yml", "[30m]) >= 1\n", "[30m]) >= 0\n", "retransmit minimum-traffic guard removed", 1),
    (
        "R07",
        "netwatch.rules.yml",
        '/ ignoring (counter) rate(pft_netwatch_tcp_total{counter="OutSegs"}[30m])',
        '/ ignoring (counter) rate(pft_netwatch_tcp_total{counter="InSegs"}[30m])',
        "retransmits divided by segments received",
        1,
    ),
    ("R08", "netwatch.rules.yml", "        for: 30m\n", "        for: 5m\n", "retransmit hold 5 min", 1),
    (
        "R09",
        "netwatch.rules.yml",
        '(pft_netwatch_sockstat_tcp{state="orphan"}) > 64',
        '(pft_netwatch_sockstat_tcp{state="orphan"}) > 128',
        "orphan threshold 128",
        1,
    ),
    (
        "R10",
        "netwatch.rules.yml",
        'counter=~"TCPMemoryPressures|TCPAbortOnMemory"',
        'counter=~"TCPMemoryPressures"',
        "TCPAbortOnMemory ignored",
        1,
    ),
    (
        "R11",
        "netwatch.rules.yml",
        "[15m])\n          ) > 0",
        "[15m])\n          ) > 1",
        "one memory-pressure event ignored",
        1,
    ),
    (
        "R12",
        "netwatch.rules.yml",
        '{level="pressure"}\n          ) > 0.8',
        '{level="pressure"}\n          ) > 0.9',
        "tcp_mem threshold 90 %",
        1,
    ),
    ("R13", "netwatch.rules.yml", '{level="pressure"}', '{level="high"}', "tcp_mem compared with the high level", 1),
    ("R14", "netwatch.rules.yml", "        for: 10m\n", "        for: 1m\n", "orphan/memory hold 1 min", 1),
    (
        "R15",
        "netwatch.rules.yml",
        "(pft_netwatch_collect_timestamp_seconds) > 900",
        "(pft_netwatch_collect_timestamp_seconds) > 1800",
        "stale after 30 min",
        1,
    ),
    (
        "R16",
        "netwatch.rules.yml",
        "max by (host) (pft_netwatch_up) == 0",
        "max by (host) (pft_netwatch_up) == 2",
        "host namespace up 0 ignored",
        1,
    ),
    (
        "R17",
        "netwatch.rules.yml",
        "(pft_netwatch_netns_up) == 0",
        "(pft_netwatch_netns_up) == 2",
        "unreadable container namespace ignored",
        1,
    ),
    ("R18", "netwatch.rules.yml", "        for: 15m\n", "        for: 45m\n", "stale hold 45 min", 1),
    (
        "R19",
        "netwatch.rules.yml",
        "          notify: digest\n",
        "          notify: page\n",
        "alerts page instead of digest",
        4,
    ),
    (
        "R20",
        "netwatch.rules.yml",
        "          severity: warning\n",
        "          severity: critical\n",
        "severity raised to critical",
        4,
    ),
]


def scratch():
    d = tempfile.mkdtemp(prefix="netwatch-mut.", dir=os.environ.get("TMPDIR"))
    shutil.copytree(PKG, os.path.join(d, "netwatch"), ignore=shutil.ignore_patterns("__pycache__", "logs", ".*cache"))
    os.mkdir(os.path.join(d, "alerts"))
    for f in ("netwatch.rules.yml", "netwatch.tests.yml"):
        shutil.copy(os.path.join(ALERTS, f), os.path.join(d, "alerts", f))
    return d


def suite(d, kind):
    if kind == "py":
        cmd = [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", "tests"]
        cwd = os.path.join(d, "netwatch")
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
            "netwatch.tests.yml",
        ]
        cwd = d
    p = subprocess.run(
        cmd, check=False, cwd=cwd, capture_output=True, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    )
    return p.returncode, p.stdout + p.stderr


def target(d, f):
    return os.path.join(d, "netwatch", f) if f.endswith(".py") else os.path.join(d, "alerts", f)


def failed_tests(out, kind):
    if kind == "py":
        names = [line.split(" ")[1].split("::")[-1] for line in out.splitlines() if line.startswith("FAILED ")]
    else:
        names = [
            line.strip()[len("name: ") :].rstrip(",") for line in out.splitlines() if line.strip().startswith("name: ")
        ]
        names = list(dict.fromkeys(names))  # promtool prints the test name once per failed check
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
    for mid, f, old, new, what, count in MUTANTS:
        kind = "py" if f.endswith(".py") else "rules"
        d = scratch()
        path = target(d, f)
        with open(path) as fh:
            src = fh.read()
        n = src.count(old)
        if n != count:
            shutil.rmtree(d)
            print(f"MUTANT_RESULT {mid} ERROR: pattern found {n} times in {f}, expected {count}")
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
