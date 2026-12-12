#!/usr/bin/env python3
"""Generate tests.yml (promtool unit tests) for postfiat.rules.yml.

Input series and evaluation times below are written by hand: one firing case
and one non-firing case per alert. Only exp_annotations are copied from the
rules file (with {{ $labels.instance }} rendered) so a wording change in an
annotation does not require editing every test by hand.

Every alert with a `for:` hold also gets a hold check in its firing case: quiet one interval before the hold
ends, firing when it ends (condition true from the first sample, or from T_TRUE below). ../alertcov checks it.

Usage: python3 gen_tests.py > tests.yml && promtool test rules tests.yml
"""

import copy
import os
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
L = 'job="postfiat", instance="node:9877"'
LBL = {"job": "postfiat", "instance": "node:9877"}

# alert -> (interval, firing_series, firing_eval, quiet_series, quiet_eval)
CASES = {
    # page alerts: the quiet case is an outage that ends just before the hold, so it must never page
    "PFTExporterDown": ("1m", {"up": "0x70"}, "65m", {"up": "0x58 1x11"}, "65m"),
    "PFTNodeRPCDown": ("1m", {"pft_up": "0x35"}, "32m", {"pft_up": "0x28 1x6"}, "32m"),
    "PFTNodeNotFull": (
        "1m",
        {'pft_server_state{state="syncing"}': "2x40"},
        "31m",
        {
            'pft_server_state{state="syncing"}': "2x28 _x11",
            'pft_server_state{state="full"}': "_x28 4x11",
        },
        "31m",
    ),
    "PFTValidatorNotProposing": (
        "1m",
        {'pft_server_state{state="full"}': "4x15", "pft_validator_configured": "1x15"},
        "11m",
        {'pft_server_state{state="full"}': "4x15", "pft_validator_configured": "0x15"},
        "11m",
    ),
    "PFTNoPeers": ("1m", {"pft_peers": "0x5"}, "3m", {"pft_peers": "10x5"}, "3m"),
    "PFTLowPeers": ("1m", {"pft_peers": "3x12"}, "11m", {"pft_peers": "0x12"}, "11m"),
    "PFTValidatedLedgerOld": (
        "1m",
        {"pft_validated_ledger_age_seconds": "120x5"},
        "3m",
        {"pft_validated_ledger_age_seconds": "2x5"},
        "3m",
    ),
    "PFTValidatedLedgerStalled": (
        "1m",
        {"pft_validated_ledger_seq": "100x40", "pft_up": "1x40"},
        "36m",
        {"pft_validated_ledger_seq": "100x28 112+12x11", "pft_up": "1x40"},
        "36m",
    ),
    "PFTCompleteLedgersGap": (
        "1m",
        {"pft_complete_ledgers_ranges": "2x40"},
        "31m",
        {"pft_complete_ledgers_ranges": "1x40"},
        "31m",
    ),
    "PFTCloseTimeDrift": (
        "1m",
        {"pft_close_time_offset_seconds": "-10x12"},
        "11m",
        {"pft_close_time_offset_seconds": "2x12"},
        "11m",
    ),
    "PFTHighLoadFactor": (
        "1m",
        {"pft_load_factor": "256x12"},
        "11m",
        {"pft_load_factor": "1x12"},
        "11m",
    ),
    "PFTContainerRestarted": (
        "1m",
        {"pft_uptime_seconds": "1000+60x5 30+60x5"},
        "8m",
        {"pft_uptime_seconds": "1000+60x11"},
        "8m",
    ),
    "PFTContainerRestartLoop": (
        "1m",
        {"pft_uptime_seconds": "0+60x5 0+60x5 0+60x5 0+60x5"},
        "22m",
        {"pft_uptime_seconds": "0+60x5 0+60x5 0+60x5"},
        "17m",
    ),
    "PFTDiskSpaceLow": (
        "1m",
        {"pft_disk_avail_bytes": "10x12", "pft_disk_size_bytes": "100x12"},
        "11m",
        {"pft_disk_avail_bytes": "50x12", "pft_disk_size_bytes": "100x12"},
        "11m",
    ),
    "PFTDiskSpaceCritical": (
        "1m",
        {"pft_disk_avail_bytes": "9x20", "pft_disk_size_bytes": "100x20"},
        "16m",
        {"pft_disk_avail_bytes": "10x20", "pft_disk_size_bytes": "100x20"},
        "16m",
    ),
    "PFTDiskWillFillIn24h": (
        "1m",
        {"pft_disk_avail_bytes": "29-0.05x150", "pft_disk_size_bytes": "100x150"},
        "2h",
        {"pft_disk_avail_bytes": "29x150", "pft_disk_size_bytes": "100x150"},
        "2h",
    ),
}

# alert -> first second at which the firing series make the condition true (default 0: from the first sample)
T_TRUE = {"PFTDiskWillFillIn24h": 60}  # predict_linear needs two samples


def dur(text):
    n = {"s": 1, "m": 60, "h": 3600}
    return int(text[:-1]) * n[text[-1]]


def fmt(seconds):
    return f"{seconds // 60}m" if seconds % 60 == 0 else f"{seconds}s"


def series(spec):
    out = []
    for name, values in spec.items():
        if "{" in name:
            metric = name[:-1] + ", " + L + "}"
        else:
            metric = name + "{" + L + "}"
        out.append({"series": metric, "values": values})
    return out


def main():
    with open(os.path.join(HERE, "postfiat.rules.yml")) as f:
        rules = {r["alert"]: r for g in yaml.safe_load(f)["groups"] for r in g["rules"]}
    missing = set(rules) - set(CASES)
    if missing:
        sys.exit("no test case for: {}".format(", ".join(sorted(missing))))
    tests = []
    for alert, (interval, fire, fire_at, quiet, quiet_at) in CASES.items():
        r = rules[alert]
        ann = {
            k: v.replace("{{ $labels.instance }}", LBL["instance"])
            for k, v in r["annotations"].items()
        }
        exp = [{"exp_labels": dict(LBL, **r["labels"]), "exp_annotations": ann}]
        evals = [{"eval_time": fire_at, "alertname": alert, "exp_alerts": exp}]
        if r.get("for"):
            held = T_TRUE.get(alert, 0) + dur(r["for"])
            evals = [
                {
                    "eval_time": fmt(held - dur(interval)),
                    "alertname": alert,
                    "exp_alerts": [],
                },
                {
                    "eval_time": fmt(held),
                    "alertname": alert,
                    "exp_alerts": copy.deepcopy(exp),
                },
            ] + evals
        tests.append(
            {
                "name": alert + " fires",
                "interval": interval,
                "input_series": series(fire),
                "alert_rule_test": evals,
            }
        )
        tests.append(
            {
                "name": alert + " stays quiet",
                "interval": interval,
                "input_series": series(quiet),
                "alert_rule_test": [
                    {"eval_time": quiet_at, "alertname": alert, "exp_alerts": []}
                ],
            }
        )
    print("# GENERATED by gen_tests.py - one firing and one non-firing case per alert.")
    print("# Run: promtool test rules tests.yml")
    print(
        yaml.safe_dump(
            {
                "rule_files": ["postfiat.rules.yml"],
                "evaluation_interval": "1m",
                "tests": tests,
            },
            sort_keys=False,
            width=120,
        ),
        end="",
    )


if __name__ == "__main__":
    main()
