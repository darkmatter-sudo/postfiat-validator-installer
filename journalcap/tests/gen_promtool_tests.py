# Run: python3 -I journalcap/tests/gen_promtool_tests.py
"""Writes ../../alerts/journalcap.tests.yml from the annotations in ../../alerts/journalcap.rules.yml.

Every alert gets a presence control (healthy hosts: no alert at 10m and 200m) and a firing case with its exact
labels; borders are checked one sample before and after the `for:`. Annotations are rendered from the rules file
so the expected text can never drift from it. Usage: python3 -I journalcap/tests/gen_promtool_tests.py
"""

import json
import re
from pathlib import Path

ALERTS = Path(__file__).resolve().parents[2] / "alerts"
RULES = ALERTS / "journalcap.rules.yml"
OUT = ALERTS / "journalcap.tests.yml"
HOSTS = ("validator", "sentry")


def annotations():
    """{alert: {key: template}} read line by line (the rules file uses one-line double-quoted annotations)."""
    out, cur, in_ann = {}, None, False
    for line in RULES.read_text().splitlines():
        m = re.match(r"\s*- alert:\s*(\S+)", line)
        if m:
            cur, in_ann = m.group(1), False
            out[cur] = {}
            continue
        if re.match(r"\s*annotations:\s*$", line):
            in_ann = True
            continue
        m = re.match(r"\s+(summary|description|runbook_url):\s*(\".*\")\s*$", line)
        if in_ann and cur and m:
            out[cur][m.group(1)] = json.loads(m.group(2))
    return out


ANN = annotations()


def render(alert, labels):
    out = {}
    for k, v in ANN[alert].items():
        for lk, lv in labels.items():
            v = v.replace("{{ $labels." + lk + " }}", lv)
        if "{{" in v:
            raise SystemExit(f"unrendered template in {alert}.{k}: {v}")
        out[k] = v
    return out


def ser(name, labels, values):
    lab = ", ".join(['job="postfiat"', 'instance="node:9877"'] + [f'{k}="{v}"' for k, v in labels.items()])
    return f"      - series: '{name}{{{lab}}}'\n        values: \"{values}\"\n"


def healthy(skip=()):
    s = ""
    for h in HOSTS:
        if ("up", h) not in skip:
            s += ser("pft_journalcap_up", {"host": h}, "1x250")
        if ("rule", h) not in skip:
            s += ser("pft_journalcap_rule_ok", {"host": h, "rule": "sec_local_days"}, "1x250")
        if ("arch", h) not in skip:
            s += ser("pft_journalcap_store_newest_age_seconds", {"host": h, "store": "archive_local"}, "300x250")
        if ("mtime", h) not in skip:
            s += ser("pft_textfile_mtime_seconds", {"file": f"pft_journalcap_{h}.prom"}, "0+60x250")
    return s


def expect(t, alert, alerts):
    s = f"      - eval_time: {t}\n        alertname: {alert}\n"
    if not alerts:
        return s + "        exp_alerts: []\n"
    s += "        exp_alerts:\n"
    for labels in alerts:
        ls = ", ".join(f"{k}: {v}" for k, v in labels.items())
        s += f"          - exp_labels: {{{ls}}}\n            exp_annotations:\n"
        for k, v in render(alert, labels).items():
            s += f"              {k}: {json.dumps(v)}\n"
    return s


def main():
    tests = []

    def test(name, series, checks):
        body = "".join(checks)
        tests.append(f"  - name: {name}\n    interval: 1m\n    input_series:\n{series}    alert_rule_test:\n{body}")

    names = ["PFTJournalcapRetentionShort", "PFTJournalcapArchiveStale", "PFTJournalcapMetricsStale"]
    assert sorted(names) == sorted(ANN), f"rules file alerts {sorted(ANN)} != tested {sorted(names)}"
    test(
        "healthy hosts never fire (presence control for every alert)",
        healthy(),
        [expect(t, a, []) for t in ("10m", "200m") for a in names],
    )
    w = "warning"
    test(
        "a failing rule on the sentry fires after 2h, labelled with host and rule",
        healthy({("rule", "sentry")})
        + ser("pft_journalcap_rule_ok", {"host": "sentry", "rule": "sec_local_days"}, "1x10 0x240"),
        [
            expect("130m", "PFTJournalcapRetentionShort", []),
            expect(
                "131m",
                "PFTJournalcapRetentionShort",
                [{"host": "sentry", "rule": "sec_local_days", "severity": w}],
            ),
        ],
    )
    test(
        "a rule failing for 1h then passing stays quiet",
        healthy({("rule", "validator")})
        + ser("pft_journalcap_rule_ok", {"host": "validator", "rule": "sec_local_days"}, "0x60 1x190"),
        [expect("100m", "PFTJournalcapRetentionShort", []), expect("200m", "PFTJournalcapRetentionShort", [])],
    )
    # age 10000 s at t=0 rises 60 s/min: > 10800 from t=14m (10840), firing after for: 10m -> from t=24m
    test(
        "an archive without a part newer than 3 h fires after 10m",
        healthy({("arch", "validator")})
        + ser(
            "pft_journalcap_store_newest_age_seconds", {"host": "validator", "store": "archive_local"}, "10000+60x250"
        ),
        [
            expect("23m", "PFTJournalcapArchiveStale", []),
            expect(
                "24m", "PFTJournalcapArchiveStale", [{"host": "validator", "store": "archive_local", "severity": w}]
            ),
        ],
    )
    # mtime 0: time() - 0 > 10800 from t=181m, firing after for: 15m -> from t=196m
    test(
        "a sentry textfile older than 3 h fires as stale for host sentry",
        healthy({("mtime", "sentry")})
        + ser("pft_textfile_mtime_seconds", {"file": "pft_journalcap_sentry.prom"}, "0x250"),
        [
            expect("195m", "PFTJournalcapMetricsStale", []),
            expect("196m", "PFTJournalcapMetricsStale", [{"host": "sentry", "reason": "stale", "severity": w}]),
        ],
    )
    test(
        "a missing sentry series fires as missing_sentry",
        healthy({("up", "sentry")}),
        [
            expect("14m", "PFTJournalcapMetricsStale", []),
            expect("15m", "PFTJournalcapMetricsStale", [{"host": "sentry", "reason": "missing_sentry", "severity": w}]),
        ],
    )
    test(
        "collector up 0 fires as collector_down",
        healthy({("up", "validator")}) + ser("pft_journalcap_up", {"host": "validator"}, "1x5 0x245"),
        [
            expect("20m", "PFTJournalcapMetricsStale", []),
            expect(
                "21m", "PFTJournalcapMetricsStale", [{"host": "validator", "reason": "collector_down", "severity": w}]
            ),
        ],
    )
    hdr = (
        "# promtool unit tests for journalcap.rules.yml (1m sample interval). Generated by\n"
        "# ../journalcap/tests/gen_promtool_tests.py from the rules' annotations; every alert has a presence control\n"
        "# (healthy hosts, no alert) and a firing case with its exact labels, one sample either side of the for:.\n"
        "# Run: promtool test rules journalcap.tests.yml\n"
        "rule_files:\n  - journalcap.rules.yml\nevaluation_interval: 1m\ntests:\n"
    )
    OUT.write_text(hdr + "".join(tests))
    print(f"wrote {OUT.name}: {len(tests)} tests")


if __name__ == "__main__":
    main()
