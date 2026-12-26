#!/usr/bin/env python3
"""Generate ../../alerts/fswatch.tests.yml (promtool unit tests for alerts/fswatch.rules.yml).

Input series, evaluation times and expected labels are written by hand below; only exp_annotations are rendered
from the rules file ({{ $labels.x }} and {{ $value | humanizePercentage }}), so a wording change does not need a
hand edit of every case. Every alert with a for: hold gets a quiet check one minute before the hold ends.
Usage: python3 fswatch/tests/gen_promtool_tests.py > alerts/fswatch.tests.yml
       (cd alerts && promtool test rules fswatch.tests.yml)
"""

import os
import re
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
RULES = os.path.join(HERE, "..", "..", "alerts", "fswatch.rules.yml")
J = 'job="postfiat", instance="node:9877"'


def rules():
    with open(RULES) as fh:
        doc = yaml.safe_load(fh)
    return {r["alert"]: r for g in doc["groups"] for r in g["rules"]}


def render(text, labels, value):
    def one(m):
        expr = m.group(1).strip()
        if expr.startswith("$labels."):
            return labels[expr[len("$labels.") :]]
        if expr == "$value | humanizePercentage":
            return f"{value * 100:.4g}%"
        raise ValueError(f"unhandled template {expr!r}")

    return re.sub(r"\{\{(.*?)\}\}", one, text)


def alert(name, labels, value=None):
    r = rules()[name]
    lab = dict(labels, **r["labels"])
    ann = {k: render(v, labels, value) for k, v in r["annotations"].items()}
    return {"exp_labels": lab, "exp_annotations": ann}


def s(metric, labels, values):
    return {"series": f"{metric}{{{J}, {labels}}}", "values": values}


V = 'host="validator"'
S = 'host="sentry"'
ROOT_V = f'{V}, device="sda1", fstype="ext4", mountpoint="/"'
ROOT_S = f'{S}, device="sda1", fstype="ext4", mountpoint="/"'
LOOP_S = f'{S}, device="loop6", fstype="ext4", mountpoint="/var/tmp/pft-fswatch-drill"'


def healthy(host, root, n):
    return [
        s("pft_fswatch_up", host, f"1x{n}"),
        s("pft_fswatch_collect_timestamp_seconds", host, f"0+60x{n}"),
        s("pft_fswatch_readonly", f'{root}, expected="no"', f"0x{n}"),
        s("pft_fswatch_error_readonly", root, f"0x{n}"),
        s("pft_fswatch_inodes_used_ratio", root, f"0.07x{n}"),
        s("pft_fswatch_ext4_errors", root, f"0x{n}"),
    ]


def none(t, *names):
    return [{"eval_time": t, "alertname": n, "exp_alerts": []} for n in names]


ALL = ("PFTFsReadOnly", "PFTInodesLow", "PFTFsErrorsIncreased", "PFTFswatchStale")
RO_S = {"host": "sentry", "device": "loop6", "fstype": "ext4"}
LOOP_L = {"host": "sentry", "device": "loop6", "mountpoint": "/var/tmp/pft-fswatch-drill"}

TESTS = [
    {
        "name": "two healthy hosts for 2h fire nothing",
        "series": healthy(V, ROOT_V, 120) + healthy(S, ROOT_S, 120),
        "checks": none("30m", *ALL) + none("119m", *ALL),
    },
    {
        "name": "read-only mount pages after the 5m hold and resolves when rw again",
        "series": healthy(S, ROOT_S, 60) + [s("pft_fswatch_readonly", f'{LOOP_S}, expected="no"', "0x10 1x20 0x30")],
        "checks": none("10m", "PFTFsReadOnly")
        + none("15m", "PFTFsReadOnly")
        + [{"eval_time": "16m", "alertname": "PFTFsReadOnly", "exp_alerts": [alert("PFTFsReadOnly", RO_S)]}]
        + [{"eval_time": "31m", "alertname": "PFTFsReadOnly", "exp_alerts": [alert("PFTFsReadOnly", RO_S)]}]
        + none("32m", "PFTFsReadOnly")
        + none("59m", "PFTInodesLow", "PFTFsErrorsIncreased", "PFTFswatchStale"),
    },
    {
        "name": "an EXPECTED_RO mount (expected=yes) never alerts",
        "series": healthy(S, ROOT_S, 60) + [s("pft_fswatch_readonly", f'{LOOP_S}, expected="yes"', "1x60")],
        "checks": none("30m", "PFTFsReadOnly") + none("59m", "PFTFsReadOnly"),
    },
    {
        "name": "error_readonly (ext4 shut down, mountinfo still rw) pages; ro + error_readonly is one alert",
        "series": healthy(S, ROOT_S, 60)
        + [
            s("pft_fswatch_readonly", f'{LOOP_S}, expected="no"', "0x20 1x40"),
            s("pft_fswatch_error_readonly", LOOP_S, "0x10 1x50"),
        ],
        "checks": none("15m", "PFTFsReadOnly")
        + [{"eval_time": "16m", "alertname": "PFTFsReadOnly", "exp_alerts": [alert("PFTFsReadOnly", RO_S)]}]
        + [{"eval_time": "40m", "alertname": "PFTFsReadOnly", "exp_alerts": [alert("PFTFsReadOnly", RO_S)]}],
    },
    {
        "name": "inodes at 95% page after 15m, 89.99% never does, recovery resolves",
        "series": healthy(V, ROOT_V, 70)
        + [
            s("pft_fswatch_inodes_used_ratio", LOOP_S, "0.5x10 0.95x30 0.1x30"),
            s(
                "pft_fswatch_inodes_used_ratio",
                f'{S}, device="loop7", fstype="ext4", mountpoint="/var/tmp/other"',
                "0.8999x70",
            ),
        ],
        "checks": none("25m", "PFTInodesLow")
        + [{"eval_time": "26m", "alertname": "PFTInodesLow", "exp_alerts": [alert("PFTInodesLow", LOOP_L, 0.95)]}]
        + [{"eval_time": "41m", "alertname": "PFTInodesLow", "exp_alerts": [alert("PFTInodesLow", LOOP_L, 0.95)]}]
        + none("42m", "PFTInodesLow")
        + none("69m", "PFTInodesLow", "PFTFsReadOnly"),
    },
    {
        "name": "inodes exactly at 90% page (threshold is inclusive)",
        "series": [s("pft_fswatch_inodes_used_ratio", LOOP_S, "0.9x30")],
        "checks": none("14m", "PFTInodesLow")
        + [{"eval_time": "15m", "alertname": "PFTInodesLow", "exp_alerts": [alert("PFTInodesLow", LOOP_L, 0.9)]}],
    },
    {
        "name": "an ext4 error count step is a digest alert while it is inside the 30m window; an e2fsck reset to 0 is not",
        "series": healthy(S, ROOT_S, 90)
        + [
            s("pft_fswatch_ext4_errors", LOOP_S, "0x10 2x80"),
            s(
                "pft_fswatch_ext4_errors",
                f'{S}, device="loop7", fstype="ext4", mountpoint="/var/tmp/other"',
                "3x10 0x80",
            ),
        ],
        "checks": none("10m", "PFTFsErrorsIncreased")
        + [
            {
                "eval_time": "11m",
                "alertname": "PFTFsErrorsIncreased",
                "exp_alerts": [alert("PFTFsErrorsIncreased", LOOP_L)],
            }
        ]
        + [
            {
                "eval_time": "39m",
                "alertname": "PFTFsErrorsIncreased",
                "exp_alerts": [alert("PFTFsErrorsIncreased", LOOP_L)],
            }
        ]
        + none("40m", "PFTFsErrorsIncreased")
        + none("89m", "PFTFsErrorsIncreased", "PFTFsReadOnly"),
    },
    {
        "name": "a report older than 10 min for 10 min is stale (digest)",
        "series": [
            s("pft_fswatch_up", S, "1x60"),
            s("pft_fswatch_collect_timestamp_seconds", S, "0+60x10 600x50"),
        ],
        "checks": none("20m", "PFTFswatchStale")
        + none("30m", "PFTFswatchStale")
        + [
            {
                "eval_time": "31m",
                "alertname": "PFTFswatchStale",
                "exp_alerts": [alert("PFTFswatchStale", {"host": "sentry"})],
            }
        ],
    },
    {
        "name": "up 0 (an input unreadable) for 10 min is stale (digest) even with fresh reports",
        "series": [
            s("pft_fswatch_up", V, "1x10 0x30 1x20"),
            s("pft_fswatch_collect_timestamp_seconds", V, "0+60x60"),
        ],
        "checks": none("20m", "PFTFswatchStale")
        + [
            {
                "eval_time": "21m",
                "alertname": "PFTFswatchStale",
                "exp_alerts": [alert("PFTFswatchStale", {"host": "validator"})],
            }
        ]
        + none("42m", "PFTFswatchStale"),
    },
]


def main():
    out = {
        "rule_files": ["fswatch.rules.yml"],
        "evaluation_interval": "1m",
        "tests": [
            {"name": t["name"], "interval": "1m", "input_series": t["series"], "alert_rule_test": t["checks"]}
            for t in TESTS
        ],
    }
    sys.stdout.write(
        "# promtool unit tests for fswatch.rules.yml, generated by ../fswatch/tests/gen_promtool_tests.py (do not\n"
        "# edit by hand). Run: promtool test rules fswatch.tests.yml\n"
    )
    yaml.safe_dump(out, sys.stdout, sort_keys=False, width=200, allow_unicode=True)


if __name__ == "__main__":
    main()
