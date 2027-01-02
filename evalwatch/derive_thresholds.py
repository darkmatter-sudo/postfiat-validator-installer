#!/usr/bin/env python3
"""Derive the evalwatch alert thresholds from a committed baseline and render the rule file from them.

  python3 -I evalwatch/derive_thresholds.py DIR              # Markdown derivation table (README / evidence)
  python3 -I evalwatch/derive_thresholds.py --rules DIR      # alerts/evalwatch.rules.yml content
  python3 -I evalwatch/derive_thresholds.py --check DIR FILE # exit 1 unless FILE equals what --rules prints

DIR is a fetch-baseline.sh output folder (read through baseline_summary.summarize). Every number in the rules comes
from this script, so a fresh clone re-derives the committed rule file byte-identically from the committed JSON.

Derivations (MARGIN_* below; the floors and caps are the only numbers that do not come from the baseline):
  PFTRuleGroupSlow         last_duration / interval > max(SLOW_FLOOR, SLOW_MARGIN x fleet max(dur max / interval)),
                           capped at SLOW_CAP (past that the next overrun is a missed iteration)
  PFTRuleGroupMissedIterations  increase(iterations_missed[1h]) > MISSED_ALLOW x baseline missed iterations per
                           hour (ceil); with a baseline of 0 this is "> 0"
  PFTRuleGroupStale        eval age / interval > max(STALE_FLOOR, ceil(STALE_MARGIN x fleet max(age max / interval)))
  PFTScrapeSlow            per job: duration > min(SCRAPE_CAP_S, SCRAPE_MARGIN x baseline max), rounded up to 0.01 s;
                           jobs not in the baseline use the largest per-job value
  PFTScrapeSamplesHigh     per job: samples > ceil(SAMPLES_MARGIN x baseline max); unknown jobs: the largest value
"""

import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from baseline_summary import BaselineError, summarize

SLOW_MARGIN = 20.0
SLOW_FLOOR = 0.05
SLOW_CAP = 0.5
MISSED_ALLOW = 1.0
STALE_MARGIN = 2.0
STALE_FLOOR = 3
SCRAPE_MARGIN = 2.0
SCRAPE_CAP_S = 8.0  # 80 % of the 10 s scrape_timeout in alerts/prometheus.yml
SAMPLES_MARGIN = 1.5
RUNBOOK = "https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/main/evalwatch/README.md#alerts"


def ceil_to(x, step):
    """Round x up to a multiple of step, immune to float noise just above a multiple (0.30000000000000004)."""
    return math.ceil(round(x / step, 9)) * step


def derive(s):
    """Threshold dict from a baseline_summary.summarize() result; refuses baselines the rules cannot be built from."""
    groups = [g for g in s["groups"] if g["interval"]]
    if not groups:
        raise BaselineError("no rule group with an interval")
    if not s["jobs"]:
        raise BaselineError("no scrape job")
    hours = (s["end"] - s["start"]) / 3600
    if hours <= 0:
        raise BaselineError("baseline window has no length")
    ratio = max(g["ratio_max"] for g in groups)
    aged = [g for g in groups if g["age"]]
    if not aged:
        raise BaselineError("no rule group with an eval age")
    age_ratio = max(g["age"]["max"] / g["interval"] for g in aged)
    missed = sum(g["missed"] for g in groups)
    t = {
        "hours": hours,
        "ratio_max": ratio,
        "slow": round(min(SLOW_CAP, max(SLOW_FLOOR, ceil_to(SLOW_MARGIN * ratio, 0.01))), 2),
        "missed_total": missed,
        "missed_per_hour": missed / hours,
        "missed": math.ceil(round(MISSED_ALLOW * missed / hours, 9)),
        "age_ratio_max": age_ratio,
        "stale": max(STALE_FLOOR, math.ceil(round(STALE_MARGIN * age_ratio, 9))),
        "jobs": [],
    }
    for j in s["jobs"]:
        if not j["samples"]:
            raise BaselineError(f"job {j['job']}: no scrape_samples_scraped series")
        t["jobs"].append(
            {
                "job": j["job"],
                "dur_max": j["dur"]["max"],
                "dur": round(min(SCRAPE_CAP_S, ceil_to(SCRAPE_MARGIN * j["dur"]["max"], 0.01)), 2),
                "samples_max": j["samples"]["max"],
                "samples": math.ceil(round(SAMPLES_MARGIN * j["samples"]["max"], 9)),
            }
        )
    t["dur_default"] = max(j["dur"] for j in t["jobs"])
    t["samples_default"] = max(j["samples"] for j in t["jobs"])
    return t


def num(x):
    return f"{x:g}"


def render_table(t):
    L = [
        "| alert | baseline input | margin | threshold |",
        "|---|---|---|---|",
        (
            f"| PFTRuleGroupSlow | fleet max(duration max / interval) = {t['ratio_max']:.6f} "
            f"| x{num(SLOW_MARGIN)}, floor {num(SLOW_FLOOR)}, cap {num(SLOW_CAP)} | ratio > {num(t['slow'])} |"
        ),
        (
            f"| PFTRuleGroupMissedIterations | {num(t['missed_total'])} missed in {t['hours']:.2f} h "
            f"= {t['missed_per_hour']:.4f}/h | x{num(MISSED_ALLOW)}, ceil | increase 1h > {t['missed']} |"
        ),
        (
            f"| PFTRuleGroupStale | fleet max(eval age max / interval) = {t['age_ratio_max']:.4f} "
            f"| x{num(STALE_MARGIN)}, ceil, floor {STALE_FLOOR} | age > {t['stale']} x interval |"
        ),
    ]
    for j in t["jobs"]:
        L.append(
            f"| PFTScrapeSlow `{j['job']}` | duration max {j['dur_max']:.4f} s | x{num(SCRAPE_MARGIN)}, up to 0.01 s, "
            f"cap {num(SCRAPE_CAP_S)} s | > {num(j['dur'])} s |"
        )
    L.append(f"| PFTScrapeSlow other jobs | largest per-job threshold | - | > {num(t['dur_default'])} s |")
    for j in t["jobs"]:
        L.append(
            f"| PFTScrapeSamplesHigh `{j['job']}` | samples max {num(j['samples_max'])} | x{num(SAMPLES_MARGIN)}, ceil "
            f"| > {j['samples']} |"
        )
    L.append(f"| PFTScrapeSamplesHigh other jobs | largest per-job threshold | - | > {t['samples_default']} |")
    return "\n".join(L) + "\n"


def per_job(metric, jobs, key, default):
    """PromQL: each known job against its own threshold, every other job against the default.

    The default is the largest per-job threshold, so a plain "metric > default" catch-all fires for an unknown job
    and adds nothing for a known one (above the default means above its own threshold too). A job!~"known" selector
    would be empty while every job is in the baseline, and pft-rulecheck would grade the rule PARTIAL.
    """
    assert default == max(j[key] for j in jobs)
    lines = [f'{metric}{{job="{j["job"]}"}} > {num(j[key])}' for j in jobs]
    lines.append(f"{metric} > {num(default)}")
    return "\n          or\n          ".join(lines)


def rule(name, comment, expr, for_, summary, description):
    return [
        f"      - alert: {name}",
        f"        # {comment}",
        "        expr: |",
        f"          {expr}",
        f"        for: {for_}",
        "        labels:",
        "          severity: warning",
        "          notify: digest",
        "        annotations:",
        f'          summary: "{summary}"',
        f'          description: "{description}"',
        f'          runbook_url: "{RUNBOOK}"',
    ]


def render_rules(t):
    L = [
        "# Alerts for Prometheus rule-evaluation and scrape headroom (../evalwatch). GENERATED by",
        "# evalwatch/derive_thresholds.py --rules from the committed baseline; do not edit by hand (CI re-derives it).",
        '# All rules are digest-only (notify="digest"): they never page. Tests: evalwatch.tests.yml.',
        "groups:",
        "  - name: pft-evalwatch",
        "    rules:",
    ]
    L += rule(
        "PFTRuleGroupSlow",
        f"last evaluation took more than {num(t['slow'])} of the group interval (baseline max {t['ratio_max']:.6f})",
        'prometheus_rule_group_last_duration_seconds{job="pft-prometheus"}\n'
        '            / prometheus_rule_group_interval_seconds{job="pft-prometheus"} > ' + num(t["slow"]),
        "15m",
        "rule group {{ $labels.rule_group }} evaluates slowly",
        f"The last evaluation took {{{{ $value | humanizePercentage }}}} of the group interval for 15 min "
        f"(threshold {num(t['slow'])}, baseline max {t['ratio_max']:.6f}). A group that reaches its interval "
        "skips evaluations and its alerts fire late or not at all. Check the group's queries and Prometheus CPU.",
    )
    L += rule(
        "PFTRuleGroupMissedIterations",
        f"more than {t['missed']} skipped evaluations in 1h (baseline {num(t['missed_total'])} in {t['hours']:.2f} h)",
        'increase(prometheus_rule_group_iterations_missed_total{job="pft-prometheus"}[1h]) > ' + str(t["missed"]),
        "0m",
        "rule group {{ $labels.rule_group }} skipped evaluations",
        f'About {{{{ $value | printf \\"%.0f\\" }}}} evaluations were skipped in the last hour (threshold {t["missed"]}, baseline '
        f"{num(t['missed_total'])}). Alerts in this group were not evaluated on schedule.",
    )
    L += rule(
        "PFTRuleGroupStale",
        f"no evaluation for more than {t['stale']} intervals (baseline max age {t['age_ratio_max']:.4f} intervals); "
        "a group that has never evaluated (timestamp 0) is left to PFTRuleGroupMissedIterations and alertpath",
        '(time() - prometheus_rule_group_last_evaluation_timestamp_seconds{job="pft-prometheus"})\n'
        '            / prometheus_rule_group_interval_seconds{job="pft-prometheus"} > ' + str(t["stale"]) + "\n"
        '          and prometheus_rule_group_last_evaluation_timestamp_seconds{job="pft-prometheus"} > 0',
        "10m",
        "rule group {{ $labels.rule_group }} stopped evaluating",
        f'The last evaluation is {{{{ $value | printf \\"%.1f\\" }}}} intervals old (threshold {t["stale"]}, '
        f"baseline max {t['age_ratio_max']:.4f}). The group's alerts cannot fire while it is stalled.",
    )
    L += rule(
        "PFTScrapeSlow",
        f"per-job scrape duration above {num(SCRAPE_MARGIN)}x the baseline max (cap {num(SCRAPE_CAP_S)} s of the 10 s "
        "scrape_timeout)",
        per_job("scrape_duration_seconds", t["jobs"], "dur", t["dur_default"]),
        "15m",
        "scrape of {{ $labels.job }} on {{ $labels.instance }} is slow",
        'The scrape took {{ $value | printf \\"%.2f\\" }} s for 15 min, above its baseline-derived threshold '
        "(evalwatch/README.md#thresholds). Near the 10 s timeout the target turns down and its alerts go blind.",
    )
    L += rule(
        "PFTScrapeSamplesHigh",
        f"per-job samples per scrape above {num(SAMPLES_MARGIN)}x the baseline max (cardinality growth)",
        per_job("scrape_samples_scraped", t["jobs"], "samples", t["samples_default"]),
        "30m",
        "scrape of {{ $labels.job }} on {{ $labels.instance }} returns many more samples",
        f"{{{{ $value }}}} samples per scrape for 30 min, above {num(SAMPLES_MARGIN)}x the baseline max "
        "(evalwatch/README.md#thresholds). "
        "Look for a new high-cardinality label before it slows scrapes and fills the TSDB.",
    )
    return "\n".join(L) + "\n"


def main(argv):
    try:
        if len(argv) == 1 and not argv[0].startswith("-"):
            sys.stdout.write(render_table(derive(summarize(argv[0]))))
        elif len(argv) == 2 and argv[0] == "--rules":
            sys.stdout.write(render_rules(derive(summarize(argv[1]))))
        elif len(argv) == 3 and argv[0] == "--check":
            want = render_rules(derive(summarize(argv[1])))
            try:
                with open(argv[2]) as f:
                    have = f.read()
            except OSError as e:
                print(f"derive_thresholds: {e}", file=sys.stderr)
                return 2
            if have != want:
                print(f"derive_thresholds: {argv[2]} differs from the rules derived from {argv[1]}", file=sys.stderr)
                return 1
            print(f"OK {argv[2]} matches the rules derived from {argv[1]}")
        else:
            print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
            return 2
    except BaselineError as e:
        print(f"derive_thresholds: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
