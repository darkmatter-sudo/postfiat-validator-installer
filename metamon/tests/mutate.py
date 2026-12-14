#!/usr/bin/env python3
"""Red controls for ../../alerts/metamon.rules.yml: every mutant changes exactly one text match in a COPY of the rules
file and runs `promtool test rules metamon.tests.yml` on it in a throwaway --network none container.

CAUGHT: promtool exits non-zero and names at least one failing alert/eval ("alertname:" in its output). A non-zero exit
without that (load/parse error) is BROKEN, a mutant whose old text does not occur exactly once is NOT APPLIED, a
passing run is SURVIVED. Control, run first: the unmutated copy must pass in the same place (exit 2 otherwise).
Every rule has at least one mutant (checked before running). Any SURVIVED / BROKEN / NOT APPLIED fails (exit 1).
Usage: python3 -I metamon/tests/mutate.py [--only R01,R02] [--jobs N]
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
ALERTS = os.path.join(os.path.dirname(os.path.dirname(HERE)), "alerts")
RULES, TESTS = "metamon.rules.yml", "metamon.tests.yml"
PROM_IMAGE = os.environ.get("PROM_IMAGE", "prom/prometheus:v3.16.0")

# (id, alert, what the mutant breaks, old text, new text)
MUTANTS = [
    (
        "R01",
        "PFTMetamonTargetDown",
        "hold 5m -> 4m",
        '      or absent(up{job="pft-alertmanager"})\n        for: 5m',
        '      or absent(up{job="pft-alertmanager"})\n        for: 4m',
    ),
    (
        "R02",
        "PFTMetamonTargetDown",
        "absent() branch for a removed alertmanager job dropped",
        '\n          or absent(up{job="pft-alertmanager"})',
        "",
    ),
    (
        "R03",
        "PFTMetamonTargetDown",
        "job selector dropped (any target down fires)",
        'up{job=~"pft-prometheus|pft-alertmanager"} == 0',
        "up == 0",
    ),
    (
        "R04",
        "PFTMetamonRuleEvalFailures",
        "increase window 10m -> 5m",
        'prometheus_rule_evaluation_failures_total{job="pft-prometheus"}[10m]',
        'prometheus_rule_evaluation_failures_total{job="pft-prometheus"}[5m]',
    ),
    (
        "R05",
        "PFTMetamonRuleEvalFailures",
        "per-group aggregation lost",
        "sum by (rule_group) (increase(",
        "sum(increase(",
    ),
    (
        "R06",
        "PFTMetamonRuleEvalFailures",
        "hold 5m -> 6m",
        '[10m])) > 0\n        for: 5m\n        labels:\n          severity: warning\n        annotations:\n          summary: "metamon: rule group',
        '[10m])) > 0\n        for: 6m\n        labels:\n          severity: warning\n        annotations:\n          summary: "metamon: rule group',
    ),
    (
        "R07",
        "PFTMetamonPrometheusReloadFailed",
        "== 0 -> < 0 (never fires)",
        'prometheus_config_last_reload_successful{job="pft-prometheus"} == 0',
        'prometheus_config_last_reload_successful{job="pft-prometheus"} < 0',
    ),
    (
        "R08",
        "PFTMetamonPrometheusReloadFailed",
        "hold 5m -> 10m",
        'prometheus_config_last_reload_successful{job="pft-prometheus"} == 0\n        for: 5m',
        'prometheus_config_last_reload_successful{job="pft-prometheus"} == 0\n        for: 10m',
    ),
    (
        "R09",
        "PFTMetamonAlertmanagerReloadFailed",
        "hold 5m -> 4m",
        'alertmanager_config_last_reload_successful{job="pft-alertmanager"} == 0\n        for: 5m',
        'alertmanager_config_last_reload_successful{job="pft-alertmanager"} == 0\n        for: 4m',
    ),
    (
        "R10",
        "PFTMetamonAlertmanagerReloadFailed",
        "job selector typo (no data)",
        'alertmanager_config_last_reload_successful{job="pft-alertmanager"} == 0',
        'alertmanager_config_last_reload_successful{job="alertmanager"} == 0',
    ),
    (
        "R11",
        "PFTMetamonNotificationsDropped",
        "aggregation label alertmanager -> instance",
        "sum by (alertmanager) (increase(prometheus_notifications_dropped_total",
        "sum by (instance) (increase(prometheus_notifications_dropped_total",
    ),
    (
        "R12",
        "PFTMetamonNotificationsDropped",
        "threshold > 0 -> > 100",
        'prometheus_notifications_dropped_total{job="pft-prometheus"}[10m])) > 0',
        'prometheus_notifications_dropped_total{job="pft-prometheus"}[10m])) > 100',
    ),
    (
        "R13",
        "PFTMetamonNotificationErrors",
        "increase window 10m -> 20m",
        'prometheus_notifications_errors_total{job="pft-prometheus"}[10m]',
        'prometheus_notifications_errors_total{job="pft-prometheus"}[20m]',
    ),
    (
        "R14",
        "PFTMetamonNotificationErrors",
        "hold 5m -> 15m",
        'prometheus_notifications_errors_total{job="pft-prometheus"}[10m])) > 0\n        for: 5m',
        'prometheus_notifications_errors_total{job="pft-prometheus"}[10m])) > 0\n        for: 15m',
    ),
    (
        "R15",
        "PFTMetamonNoAlertmanager",
        "< 1 -> < 0 (never fires)",
        'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"} < 1',
        'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"} < 0',
    ),
    (
        "R16",
        "PFTMetamonNoAlertmanager",
        "hold 5m -> 6m",
        'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"} < 1\n        for: 5m',
        'prometheus_notifications_alertmanagers_discovered{job="pft-prometheus"} < 1\n        for: 6m',
    ),
    (
        "R17",
        "PFTMetamonTSDBFailures",
        "wal_write branch dropped",
        '\n          or label_replace(increase(prometheus_tsdb_wal_writes_failed_total{job="pft-prometheus"}[3h]) > 0, "reason", "wal_write", "", "")',
        "",
    ),
    (
        "R18",
        "PFTMetamonTSDBFailures",
        "compaction window 3h -> 1h",
        'prometheus_tsdb_compactions_failed_total{job="pft-prometheus"}[3h]',
        'prometheus_tsdb_compactions_failed_total{job="pft-prometheus"}[1h]',
    ),
    (
        "R19",
        "PFTMetamonTSDBFailures",
        "checkpoint deletions watched instead of creations",
        "prometheus_tsdb_checkpoint_creations_failed_total",
        "prometheus_tsdb_checkpoint_deletions_failed_total",
    ),
    ("R20", "PFTMetamonAlertmanagerNotifyFailing", "hold 10m -> 5m", "        for: 10m", "        for: 5m"),
    (
        "R21",
        "PFTMetamonAlertmanagerNotifyFailing",
        "window 15m -> 10m (digest rule only)",
        'alertmanager_notifications_failed_total{job="pft-alertmanager"}[15m])) > 0\n        for: 10m',
        'alertmanager_notifications_failed_total{job="pft-alertmanager"}[10m])) > 0\n        for: 10m',
    ),
    (
        "R22",
        "PFTMetamonAlertmanagerNotifyFailingPersistent",
        "page hold 1h -> 50m",
        "        for: 1h",
        "        for: 50m",
    ),
    (
        "R23",
        "PFTMetamonAlertmanagerNotifyFailingPersistent",
        "page label dropped (would never reach the phone)",
        '          severity: critical\n          page: "yes"\n',
        "          severity: critical\n",
    ),
    (
        "R24",
        "PFTMetamonAlertmanagerNotifyFailingPersistent",
        "severity critical -> warning",
        '          severity: critical\n          page: "yes"\n',
        '          severity: warning\n          page: "yes"\n',
    ),
    (
        "R25",
        "PFTMetamonAlertmanagerNotifyFailingPersistent",
        "per-integration aggregation lost",
        'sum by (integration) (increase(alertmanager_notifications_failed_total{job="pft-alertmanager"}[15m])) > 0\n        for: 1h',
        'sum(increase(alertmanager_notifications_failed_total{job="pft-alertmanager"}[15m])) > 0\n        for: 1h',
    ),
]


def rule_names(text):
    return re.findall(r"^\s*- alert: (\S+)$", text, re.MULTILINE)


def promtool(d):
    cmd = [
        "docker",
        "run",
        "--rm",
        "--network",
        "none",
        "-v",
        f"{d}:/w:ro",
        "-w",
        "/w",
        "--entrypoint",
        "promtool",
        PROM_IMAGE,
        "test",
        "rules",
        TESTS,
    ]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=300, check=False)
    return p.returncode, p.stdout + p.stderr


def copy_dir(base, name, text):
    d = tempfile.mkdtemp(prefix=f"mm-{name}-", dir=base)
    os.chmod(d, 0o755)  # promtool runs as nobody in the container
    for f, body in ((RULES, text), (TESTS, None)):
        dst = os.path.join(d, f)
        if body is None:
            shutil.copyfile(os.path.join(ALERTS, f), dst)
        else:
            with open(dst, "w", encoding="utf-8") as fh:
                fh.write(body)
        os.chmod(dst, 0o644)
    return d


def run_one(base, orig, m):
    mid, alert, desc, old, new = m
    n = orig.count(old)
    if n != 1:
        return mid, alert, desc, "NOT APPLIED", f"old text occurs {n}x"
    rc, out = promtool(copy_dir(base, mid, orig.replace(old, new)))
    fails = sorted(set(re.findall(r"alertname: (\w+), time: (\S+?),", out)))
    if rc == 0:
        return mid, alert, desc, "SURVIVED", "promtool exit 0"
    if not fails:
        return mid, alert, desc, "BROKEN", f"exit {rc} without failing evals: {out.strip().splitlines()[-1:]}"
    kill = ", ".join(f"{a}@{t}" for a, t in fails[:4]) + (f" (+{len(fails) - 4})" if len(fails) > 4 else "")
    return mid, alert, desc, "CAUGHT", f"exit {rc}, {len(fails)} failing eval(s): {kill}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    with open(os.path.join(ALERTS, RULES), encoding="utf-8") as fh:
        orig = fh.read()
    names = rule_names(orig)
    uncovered = sorted(set(names) - {m[1] for m in MUTANTS})
    print(f"rules file: alerts/{RULES} ({len(names)} alerts), tests: alerts/{TESTS}, image {PROM_IMAGE}")
    print(f"mutants: {len(MUTANTS)}; alerts without a mutant: {uncovered or 'none'}")
    if uncovered or len(names) != len(set(names)):
        return 2
    base = tempfile.mkdtemp(prefix="metamon-mut-", dir=os.environ.get("TEST_TMPDIR", os.path.expanduser("~/.cache")))
    try:
        rc, out = promtool(copy_dir(base, "control", orig))
        print(f"CONTROL unmutated copy: promtool exit {rc}" + ("" if rc == 0 else f"\n{out}"))
        if rc != 0:
            return 2
        todo = [m for m in MUTANTS if not a.only or m[0] in a.only.split(",")]
        with ThreadPoolExecutor(max_workers=a.jobs) as ex:
            res = list(ex.map(lambda m: run_one(base, orig, m), todo))
    finally:
        shutil.rmtree(base, ignore_errors=True)
    for mid, alert, desc, verdict, why in res:
        print(f"{verdict:<11} {mid} {alert}: {desc} -> {why}")
    caught = sum(r[3] == "CAUGHT" for r in res)
    print(f"SUMMARY mutants={len(res)} caught={caught} other={len(res) - caught}")
    return 0 if caught == len(res) else 1


if __name__ == "__main__":
    sys.exit(main())
