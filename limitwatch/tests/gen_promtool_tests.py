#!/usr/bin/env python3
"""Generate ../../alerts/limitwatch.tests.yml (promtool unit tests for ../../alerts/limitwatch.rules.yml).

Usage: python3 -I gen_promtool_tests.py [OUT]   (default: the alerts/ file next to this checkout)
Annotations are expected verbatim, so a changed summary/description fails the promtool run until this file is
updated. Every alert has a fire case (at its `for` boundary, one minute before = not yet, or at a fixed rate), a
recovery case and quiet cases.
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "..", "alerts", "limitwatch.tests.yml")
RB = "https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/main/limitwatch/README.md#alerts"
D_MISS = (
    "The 2559 peer port is reachable on {f} through {l} but its rate-limit rules are not all present exactly once "
    "and in order. Run `sudo pft-limitwatch status` (matches= per rule), then restore them: docker_user with "
    "`sudo systemctl restart postfiat-docker-user` (../dockeruser), ufw with `sudo ufw limit 2559/tcp`."
)
D_DROP = (
    "Check whether the drops hit known peers (validator<->sentry link, peer count in postfiat-health) or one noisy "
    'source. Per rule: pft_limitwatch_rule_packets_total{action="drop"}.'
)
D_ERR = (
    "`{ip,ip6}tables-save -c -t filter` failed or printed no counters. Run `sudo pft-limitwatch status` and "
    "`journalctl --utc -u pft-limitwatch`."
)
ALL = ("PFTLimitwatchRuleMissing", "PFTLimitwatchCollectorError", "PFTLimitwatchDropping")


def q(s):
    return json.dumps(s)


def default_on(host, fam, layer):
    # live shape: v6 docker_user never expected (no v6 DNAT); the sentry's UFW does not open 2559 on v6
    return not ((fam, layer) == ("v6", "docker_user") or (host == "sentry" and fam == "v6"))


def layers(host, n, ok=None, exp=None, up=None):
    ok, exp, up = ok or {}, exp or {}, up or {}
    out = []
    for fam in ("v4", "v6"):
        out.append((f'pft_limitwatch_up{{host="{host}",family="{fam}"}}', up.get(fam, f"1x{n}")))
        for layer in ("docker_user", "ufw"):
            d = f"{int(default_on(host, fam, layer))}x{n}"
            lab = f'host="{host}",family="{fam}",layer="{layer}"'
            out.append((f"pft_limitwatch_layer_expected{{{lab}}}", exp.get((fam, layer), d)))
            out.append((f"pft_limitwatch_layer_ok{{{lab}}}", ok.get((fam, layer), d)))
    return out


def drops(host, fam, layer, rule, values):
    lab = f'host="{host}",family="{fam}",layer="{layer}",rule="{rule}",action="drop"'
    return [(f"pft_limitwatch_rule_packets_total{{{lab}}}", values)]


def miss(host, fam, layer):
    return (
        {"severity": "critical", "page": "yes", "host": host, "family": fam, "layer": layer},
        {
            "summary": f"{host}: TCP 2559 rate limit missing on {fam} {layer}",
            "description": D_MISS.format(f=fam, l=layer),
            "runbook_url": RB,
        },
    )


def drop(host, fam, layer, v):
    return (
        {"severity": "warning", "host": host, "family": fam, "layer": layer},
        {
            "summary": f"{host}: TCP 2559 {fam} {layer} limit dropped {v} packets in 30 min",
            "description": D_DROP,
            "runbook_url": RB,
        },
    )


def cerr(host, fam):
    return (
        {"severity": "warning", "host": host, "family": fam},
        {
            "summary": f"{host}: pft-limitwatch cannot read the {fam} filter table",
            "description": D_ERR,
            "runbook_url": RB,
        },
    )


def at(t, name, alerts):
    s = f"  - eval_time: {t}\n    alertname: {name}\n"
    if not alerts:
        return s + "    exp_alerts: []\n"
    s += "    exp_alerts:\n"
    for labels, ann in alerts:
        s += "    - exp_labels:\n" + "".join(f"        {k}: {q(v)}\n" for k, v in labels.items())
        s += "      exp_annotations:\n" + "".join(f"        {k}: {q(v)}\n" for k, v in ann.items())
    return s


TESTS = []


def test(name, ser, checks):
    body = "".join(f"  - series: '{s}'\n    values: '{v}'\n" for s, v in ser)
    TESTS.append(
        f"- name: {q(name)}\n  interval: 1m\n  input_series:\n{body}  alert_rule_test:\n"
        + "".join(at(*c) for c in checks)
    )


flat = (
    drops("validator", "v4", "docker_user", "connlimit_drop", "0x180")
    + drops("validator", "v4", "docker_user", "new_drop", "0x180")
    + drops("validator", "v4", "ufw", "recent_limit", "0x180")
    + drops("sentry", "v4", "ufw", "recent_limit", "295x180")
)
# busy accept rules (established traffic, NEW within the limit) are not drops: they must never feed the WARN
busy = [
    (
        'pft_limitwatch_rule_packets_total{host="validator",family="v4",layer="docker_user",rule="established",action="accept"}',
        "397240383+3000x180",
    ),
    (
        'pft_limitwatch_rule_packets_total{host="validator",family="v4",layer="docker_user",rule="new_accept",action="accept"}',
        "39317+40x180",
    ),
    (
        'pft_limitwatch_rule_packets_total{host="sentry",family="v4",layer="ufw",rule="recent_set",action="accept"}',
        "4099+5x180",
    ),
]
test(
    "both hosts clean for 3h (v6 docker_user not expected, ok 0) fire nothing; a flat non-zero drop counter is not a rate; busy accept rules are not drops",
    layers("validator", 180) + layers("sentry", 180) + flat + busy,
    [(t, a, []) for t in ("5m", "60m", "179m") for a in ALL],
)
test(
    "sentry v4 docker_user broken from 10m fires at 25m (for 15m) with page=yes, not at 24m; restored at 30m clears at 31m",
    layers("validator", 60) + layers("sentry", 60, ok={("v4", "docker_user"): "1x9 0x20 1x30"}),
    [
        ("24m", "PFTLimitwatchRuleMissing", []),
        ("25m", "PFTLimitwatchRuleMissing", [miss("sentry", "v4", "docker_user")]),
        ("29m", "PFTLimitwatchRuleMissing", [miss("sentry", "v4", "docker_user")]),
        ("31m", "PFTLimitwatchRuleMissing", []),
    ],
)
test(
    "validator v6 ufw broken for 14 min (a ufw reload window) never pages",
    layers("validator", 60, ok={("v6", "ufw"): "1x9 0x13 1x37"}) + layers("sentry", 60),
    [(t, "PFTLimitwatchRuleMissing", []) for t in ("20m", "23m", "25m", "30m", "59m")],
)
test(
    "a layer that is not expected (sentry v6 ufw: UFW does not open 2559 on v6) never pages even with ok 0",
    layers("validator", 60) + layers("sentry", 60, ok={("v6", "ufw"): "0x60"}, exp={("v6", "ufw"): "0x60"}),
    [(t, "PFTLimitwatchRuleMissing", []) for t in ("20m", "59m")],
)
test(
    "validator v6 unreadable from 10m: CollectorError (digest, no page label) at 25m, not 24m, and no RuleMissing",
    layers("validator", 60, up={"v6": "1x9 0x50"}) + layers("sentry", 60),
    [
        ("24m", "PFTLimitwatchCollectorError", []),
        ("25m", "PFTLimitwatchCollectorError", [cerr("validator", "v6")]),
        ("25m", "PFTLimitwatchRuleMissing", []),
    ],
)
test(
    "validator v4 docker_user new_drop rising 2/min from 11m: quiet at 40m, WARN at 41m with value 60, stops after the drops end",
    layers("validator", 150)
    + layers("sentry", 150)
    + drops("validator", "v4", "docker_user", "new_drop", "0x10 2+2x60 122x79")
    + drops("validator", "v4", "docker_user", "connlimit_drop", "0x150"),
    [
        # increase()[30m] passes 30 at about 25m; with for: 15m the first firing evaluation is 41m (probed)
        ("30m", "PFTLimitwatchDropping", []),
        ("40m", "PFTLimitwatchDropping", []),
        ("41m", "PFTLimitwatchDropping", [drop("validator", "v4", "docker_user", "60")]),
        ("60m", "PFTLimitwatchDropping", [drop("validator", "v4", "docker_user", "60")]),
        ("140m", "PFTLimitwatchDropping", []),
    ],
)
test(
    "a counter reset (ufw reload: 5000 -> 3, flat) is not a drop burst",
    layers("validator", 90) + layers("sentry", 90) + drops("sentry", "v4", "ufw", "recent_limit", "5000x30 3x59"),
    [(t, "PFTLimitwatchDropping", []) for t in ("31m", "45m", "60m", "89m")],
)
test(
    # window (30m, 60m]: 62..80 (+18), reset to 0 (+0), 0..38 (+38) = 56 over 29 min, extrapolated x30/29 = 57.93
    "drops continue through a reset (rule re-added at 41m, counter restarts at 0): still WARN at 60m",
    layers("validator", 90)
    + layers("sentry", 90)
    + drops("sentry", "v4", "docker_user", "connlimit_drop", "0+2x40 0+2x49"),
    [("60m", "PFTLimitwatchDropping", [drop("sentry", "v4", "docker_user", "57.93")])],
)
test(
    "0.9 drops/min (27 in 30 min) stays under the threshold",
    layers("validator", 90) + layers("sentry", 90) + drops("validator", "v4", "ufw", "recent_limit", "0+0.9x90"),
    [(t, "PFTLimitwatchDropping", []) for t in ("45m", "89m")],
)

HDR = """# promtool unit tests for limitwatch.rules.yml. Run: promtool test rules limitwatch.tests.yml
# Generated by ../limitwatch/tests/gen_promtool_tests.py (edit that, not this file). Every alert has a fire case at its
# `for` boundary (one minute before = not yet) or at a fixed rate, a recovery case, and cases that must stay quiet
# (flat counters, a counter reset, a layer that is not expected, a 14 min ufw reload window, 0.9 drops/min).
rule_files:
- limitwatch.rules.yml
evaluation_interval: 1m
tests:
"""
with open(OUT, "w", encoding="utf-8") as fh:
    fh.write(HDR + "".join(TESTS))
