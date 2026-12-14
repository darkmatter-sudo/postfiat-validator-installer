#!/usr/bin/env python3
"""Red controls for limitwatch: every mutant changes exactly one text match in a COPY and re-runs the tests on it.

Code mutants (limitwatch_lib.py, pft-limitwatch.sh): a private scratch copy of limitwatch/ per mutant, then
`pytest -x -q tests/test_limitwatch.py` there. CAUGHT = pytest exits 1 with at least one "FAILED" line.
Rule mutants (../alerts/limitwatch.rules.yml): a scratch copy of the rules + tests file, then
`promtool test rules limitwatch.tests.yml` in a throwaway --network none container. CAUGHT = non-zero exit and at
least one "alertname:" (a failing eval) in the output.
A mutant whose old text does not occur exactly once is NOT APPLIED; a load/collection error without a failing test is
BROKEN; a passing run is SURVIVED. Controls run first: the unmutated copies must pass in the same places (exit 2
otherwise). Every alert has at least one mutant. Any SURVIVED / BROKEN / NOT APPLIED fails (exit 1).
Each run has a timeout that kills its whole process group; stdin is /dev/null.
Usage: python3 -I limitwatch/tests/mutate.py [--only M01,R02] [--jobs N]
"""

import argparse
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
LW = os.path.dirname(HERE)
ALERTS = os.path.join(os.path.dirname(LW), "alerts")
PROM_IMAGE = os.environ.get("PROM_IMAGE", "prom/prometheus:v3.16.0")
LIB, SH, RULES = "limitwatch_lib.py", "pft-limitwatch.sh", "limitwatch.rules.yml"
ALERTNAMES = ("PFTLimitwatchRuleMissing", "PFTLimitwatchCollectorError", "PFTLimitwatchDropping")
TIMEOUT = 300
# scratch must allow exec (the shell tests run stub iptables-save); /tmp is often noexec
SCRATCH = os.environ.get("LW_SCRATCH") or os.path.expanduser("~/.cache")

# (id, file, what the mutant breaks, old, new)
MUTANTS = [
    ("M01", LIB, "port 2559 -> 2560 (no rule matches)", 'PORT = "2559"', 'PORT = "2560"'),
    ("M02", LIB, "negated --dport accepted", ' or "--dport" in neg or ', " or "),
    ("M03", LIB, "negated state accepted", '    if "--state" in neg or "--ctstate" in neg:\n        return None\n', ""),
    ("M04", LIB, "protocol not checked", ' or o.get("-p") != ["tcp"]:', ":"),
    (
        "M05",
        LIB,
        "connlimit target not checked",
        'return ("docker_user", "connlimit_drop") if target in ("DROP", "REJECT") else None',
        'return ("docker_user", "connlimit_drop")',
    ),
    (
        "M06",
        LIB,
        "new_accept without -m limit",
        'if states == {"NEW"} and has_limit and target == "ACCEPT":',
        'if states == {"NEW"} and target == "ACCEPT":',
    ),
    (
        "M07",
        LIB,
        "new_drop also with -m limit",
        'if states == {"NEW"} and not has_limit and target in ("DROP", "REJECT"):',
        'if states == {"NEW"} and target in ("DROP", "REJECT"):',
    ),
    ("M08", LIB, "ufw limit_accept shape loosened (any target)", 'if target == f"{p}-limit-accept" and', "if"),
    ("M09", LIB, "order not checked", "    return pos == sorted(pos)", "    return True"),
    (
        "M10",
        LIB,
        "duplicates accepted",
        "        if len(ms) != 1:\n            return False",
        "        if not ms:\n            return False",
    ),
    (
        "M11",
        LIB,
        "ufw expectation from the chain, not a 2559 rule",
        'return {"docker_user": p["docker_2559"], "ufw": p["ufw_2559"]}',
        'return {"docker_user": p["docker_2559"], "ufw": ufw_chain(family) in p["chains"]}',
    ),
    (
        "M12",
        LIB,
        "docker_user always expected",
        'return {"docker_user": p["docker_2559"],',
        'return {"docker_user": True,',
    ),
    (
        "M13",
        LIB,
        "lines without counters accepted",
        '                res["bad"] += 1  # a rule line',
        "                pass  # a rule line",
    ),
    ("M14", LIB, "missing *filter accepted", 'if "*filter" not in text.splitlines() or p["bad"]:', 'if p["bad"]:'),
    (
        "M15",
        LIB,
        "reset counted on equal value",
        'and (pk < int(prev.get("pkts", 0)) or',
        'and (pk <= int(prev.get("pkts", 0)) or',
    ),
    (
        "M16",
        LIB,
        "absent rule keeps its last counters (re-add from 0 counted as a reset)",
        '                        new_rules[key] = {"pkts": 0, "bytes": 0, "resets": resets}',
        "                        new_rules[key] = dict(prev)",
    ),
    (
        "M17",
        LIB,
        "absent rule emits a 0 counter",
        '                    reset_lines.append(f"pft_limitwatch_counter_resets_total{{{rl}}} {resets}")\n                    continue',
        '                    reset_lines.append(f"pft_limitwatch_counter_resets_total{{{rl}}} {resets}")\n                    pkt_lines.append(f"pft_limitwatch_rule_packets_total{{{rl}}} 0")\n                    continue',
    ),
    (
        "M18",
        LIB,
        "unreadable family does not fail",
        "    if any(fams.get(f) is None for f in FAMILIES):\n        problems += 1\n",
        "",
    ),
    ("M19", LIB, "64 KiB limit not enforced", "        if len(text.encode()) > MAX_BYTES:", "        if False:"),
    (
        "M20",
        LIB,
        "action label inverted for drops",
        '"drop" if (layer, r) in DROP_RULES else "accept"',
        '"accept" if (layer, r) in DROP_RULES else "drop"',
    ),
    (
        "M21",
        LIB,
        "bytes summed into packets",
        "                pk = sum(m[1] for m in ms)\n                by = sum(",
        "                pk = sum(m[2] for m in ms)\n                by = sum(",
    ),
    (
        "M22",
        LIB,
        "expected-but-broken layer not a problem",
        "            if exp[layer] and not ok:\n                problems += 1",
        "            if exp[layer] and not ok:\n                pass",
    ),
    (
        "M23",
        SH,
        "missing ip6tables-save not checked",
        "need_tools iptables-save ip6tables-save python3 timeout mktemp",
        "need_tools iptables-save python3 timeout mktemp",
    ),
    ("M24", SH, "failed -save output kept", '      rm -f "$TMP/$fam"\n', ""),
    (
        "M25",
        SH,
        "validate: host label not checked",
        '      if (index(rest, pre) != 1) { printf "line %d: first label is not %s\\n", NR, pre; bad = 1; exit }\n',
        "",
    ),
    (
        "M26",
        SH,
        "validate: size not checked",
        '[ "$size" -le "$MAX_BYTES" ] || { echo "too big ($size bytes)"; return 1; }',
        "true",
    ),
    (
        "M27",
        SH,
        "pull keeps an invalid copy",
        'if ! why="$(validate "$tmp" "$PEER_LABEL")"; then rm -f "$tmp"; die "validation failed: $why" 1; fi',
        'why="$(validate "$tmp" "$PEER_LABEL")" || true',
    ),
    ("M28", SH, "pull over own textfile allowed", '[ "$PEER_LABEL" != "$HOST_LABEL" ] || die', "true || die"),
    ("M29", SH, "render error not fatal", '[ "$rc" -le 1 ] || die "render failed', 'true || die "render failed'),
    ("M30", SH, "textfile not world-readable", 'chmod 644 "$t" && mv -f "$t"', 'mv -f "$t"'),
    (
        "R01",
        RULES,
        "RuleMissing hold 15m -> 14m",
        '"page", "yes", "", "")\n        # page policy item 5',
        '"page", "yes", "", "")\n        # page policy item 5',
    ),
    (
        "R02",
        RULES,
        "RuleMissing ignores layer_expected",
        "(pft_limitwatch_layer_ok == 0 and pft_limitwatch_layer_expected == 1)",
        "(pft_limitwatch_layer_ok == 0)",
    ),
    ("R03", RULES, "RuleMissing without page label", '"page", "yes", "", "")', '"page", "", "", "")'),
    (
        "R04",
        RULES,
        "CollectorError on up == 1",
        "max by (host, family) (pft_limitwatch_up) == 0",
        "max by (host, family) (pft_limitwatch_up) == 1",
    ),
    (
        "R05",
        RULES,
        "CollectorError hold 15m -> 10m",
        "(pft_limitwatch_up) == 0\n        # digest-only: the counters of this family are unknown; the limits themselves are unaffected.\n        for: 15m",
        "(pft_limitwatch_up) == 0\n        # digest-only: the counters of this family are unknown; the limits themselves are unaffected.\n        for: 10m",
    ),
    (
        "R06",
        RULES,
        "Dropping counts accept rules too",
        '(pft_limitwatch_rule_packets_total{action="drop"}[30m])',
        "(pft_limitwatch_rule_packets_total[30m])",
    ),
    ("R07", RULES, "Dropping threshold 30 -> 25", "[30m])) > 30", "[30m])) > 25"),
    (
        "R08",
        RULES,
        "Dropping uses delta (no reset handling)",
        "(increase(pft_limitwatch_rule_packets_total",
        "(delta(pft_limitwatch_rule_packets_total",
    ),
    (
        "R09",
        RULES,
        "Dropping hold 15m -> 10m",
        "[30m])) > 30\n        # digest-only WARN",
        "[30m])) > 30\n        # digest-only WARN",
    ),
    (
        "R10",
        RULES,
        "Dropping aggregated per host only",
        "sum by (host, family, layer) (increase(",
        "sum by (host) (increase(",
    ),
]
# R01/R09 change the `for:` that follows the comment block; done with a regex on the copy (the comment is multi-line)
FOR_RE = {
    "R01": (r"(alert: PFTLimitwatchRuleMissing\n(?:.*\n)*?        for: )15m", r"\g<1>14m"),
    "R09": (r"(alert: PFTLimitwatchDropping\n(?:.*\n)*?        for: )15m", r"\g<1>10m"),
}
ALERT_OF = {"R01": 0, "R02": 0, "R03": 0, "R04": 1, "R05": 1, "R06": 2, "R07": 2, "R08": 2, "R09": 2, "R10": 2}


def run(cmd, cwd):
    p = subprocess.Popen(
        cmd,
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        out, _ = p.communicate(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, _ = p.communicate()
        return 124, out + "\nTIMEOUT"
    return p.returncode, out


def scratch():
    os.makedirs(SCRATCH, exist_ok=True)
    d = tempfile.mkdtemp(prefix="lw-mut-", dir=SCRATCH)
    shutil.copytree(LW, os.path.join(d, "limitwatch"), ignore=shutil.ignore_patterns("__pycache__", "logs", ".venv"))
    os.makedirs(os.path.join(d, "alerts"))
    for f in (RULES, "limitwatch.tests.yml"):
        shutil.copy(os.path.join(ALERTS, f), os.path.join(d, "alerts", f))
    return d


def code_test(d):
    env_cmd = [
        "env",
        f"TMPDIR={d}",
        sys.executable,
        "-m",
        "pytest",
        "-x",
        "-q",
        "-p",
        "no:cacheprovider",
        "tests/test_limitwatch.py",
    ]
    rc, out = run(env_cmd, os.path.join(d, "limitwatch"))
    failed = [line for line in out.splitlines() if line.startswith("FAILED")]
    return rc, out, failed


def rule_test(d):
    cmd = [
        os.environ.get("DOCKER", "docker"),
        "run",
        "--rm",
        "--network",
        "none",
        "-v",
        f"{d}/alerts:/w:ro",
        "-w",
        "/w",
        "--entrypoint",
        "promtool",
        PROM_IMAGE,
        "test",
        "rules",
        "limitwatch.tests.yml",
    ]
    rc, out = run(cmd, d)
    failed = [line.strip() for line in out.splitlines() if "alertname:" in line]
    return rc, out, failed


def apply(d, mid, fname, old, new):
    path = os.path.join(d, "alerts" if fname == RULES else "limitwatch", fname)
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    if mid in FOR_RE:
        pat, rep = FOR_RE[mid]
        new_text, n = re.subn(pat, rep, text, count=0)
    else:
        n = text.count(old)
        new_text = text.replace(old, new)
    if n != 1 or new_text == text:
        return False
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(new_text)
    return True


def one(m):
    mid, fname, what, old, new = m
    d = scratch()
    try:
        if not apply(d, mid, fname, old, new):
            return mid, what, "NOT APPLIED", ""
        rc, out, failed = (rule_test if fname == RULES else code_test)(d)
        if rc == 0:
            return mid, what, "SURVIVED", ""
        if not failed:
            return mid, what, "BROKEN", out.strip().splitlines()[-1] if out.strip() else ""
        return mid, what, "CAUGHT", failed[0][:150]
    finally:
        shutil.rmtree(d, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    covered = {ALERTNAMES[ALERT_OF[m[0]]] for m in MUTANTS if m[1] == RULES}
    if covered != set(ALERTNAMES):
        print(f"alerts without a mutant: {sorted(set(ALERTNAMES) - covered)}")
        return 2
    d = scratch()
    try:
        for name, fn in (("code control (pytest)", code_test), ("rules control (promtool)", rule_test)):
            rc, out, _ = fn(d)
            print(f"CONTROL {name}: exit {rc}")
            if rc != 0:
                print(out[-2000:])
                return 2
    finally:
        shutil.rmtree(d, ignore_errors=True)
    only = set(filter(None, a.only.split(",")))
    todo = [m for m in MUTANTS if not only or m[0] in only]
    with ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(one, todo))
    bad = 0
    for mid, what, verdict, why in res:
        print(f"{verdict:11} {mid} {what}" + (f"  <- {why}" if why else ""))
        bad += verdict != "CAUGHT"
    print(f"RESULT: {len(res) - bad}/{len(res)} CAUGHT, {bad} not caught -> {'PASS' if bad == 0 else 'FAIL'}")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
