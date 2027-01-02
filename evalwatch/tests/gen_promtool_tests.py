#!/usr/bin/env python3
"""Generate ../../alerts/evalwatch.tests.yml from the committed baseline (do not edit the output by hand).

  python3 -I evalwatch/tests/gen_promtool_tests.py BASELINE_DIR           # print the tests file
  python3 -I evalwatch/tests/gen_promtool_tests.py --check BASELINE_DIR FILE

The thresholds come from derive_thresholds.derive(), the same numbers the rule file is rendered from, so every
boundary below moves with the baseline. Per alert: the baseline worst case stays quiet, a value exactly at the
threshold stays quiet (the rules use a strict >), one step above it fires, quiet one evaluation before the `for:`
hold ends and firing when it ends, and every firing eval asserts the full annotations with hand-computed values
(the arithmetic is written out next to each value below). Evaluation and input interval: 1m.
"""

import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

import derive_thresholds as dt
from baseline_summary import BaselineError, summarize

LPROM = {"job": "pft-prometheus", "instance": "127.0.0.1:9090"}
RG = "/etc/pft-alerts/{0}.rules.yml;{0}"
INTERVAL = 15  # s, the evaluation_interval of every group in ../../alerts/prometheus.yml
RULE_LABELS = {"severity": "warning", "notify": "digest"}
N = 150  # samples per input series (2.5 h at 1m)


def q(s):
    """YAML double-quoted scalar."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def fnum(x):
    """A float literal Go parses to the same float64 (Python repr round-trips)."""
    return repr(float(x)) if not float(x).is_integer() else str(int(x))


def labels(d):
    return ", ".join(f"{k}={q(v)}" for k, v in d.items())


def series(metric, lab, values):
    return [f"  - series: '{metric}{{{labels(lab)}}}'", f"    values: {q(values)}"]


def flat(v, n=N):
    return f"{fnum(v)}x{n - 1}"


class T:
    """One promtool test group."""

    def __init__(self, name):
        self.L = [f"- name: {q(name)}", "  interval: 1m", "  input_series:"]
        self.E = []

    def add(self, metric, lab, values):
        self.L += series(metric, lab, values)

    def quiet(self, alert, at):
        self.E += [f"  - eval_time: {at}", f"    alertname: {alert}", "    exp_alerts: []"]

    def fires(self, alert, at, alerts):
        self.E += [f"  - eval_time: {at}", f"    alertname: {alert}", "    exp_alerts:"]
        for lab, ann in alerts:
            self.E.append("    - exp_labels:")
            self.E += [f"        {k}: {q(v)}" for k, v in {**lab, **RULE_LABELS}.items()]
            self.E.append("      exp_annotations:")
            self.E += [f"        {k}: {q(v)}" for k, v in ann.items()]

    def text(self):
        return self.L + ["  alert_rule_test:"] + self.E


def slow_ann(t, g, ratio):
    # humanizePercentage = printf "%.4g%%" of value * 100 (Prometheus template funcs; Python %g formats the same)
    pct = f"{ratio * 100:.4g}%"
    return {
        "summary": f"rule group {g} evaluates slowly",
        "description": (
            f"The last evaluation took {pct} of the group interval for 15 min (threshold {dt.num(t['slow'])}, baseline "
            f"max {t['ratio_max']:.6f}). A group that reaches its interval skips evaluations and its alerts fire late or "
            "not at all. Check the group's queries and Prometheus CPU."
        ),
        "runbook_url": dt.RUNBOOK,
    }


def missed_ann(t, g, value):
    return {
        "summary": f"rule group {g} skipped evaluations",
        "description": (
            f"About {value:.0f} evaluations were skipped in the last hour (threshold {t['missed']}, baseline "
            f"{dt.num(t['missed_total'])}). Alerts in this group were not evaluated on schedule."
        ),
        "runbook_url": dt.RUNBOOK,
    }


def stale_ann(t, g, ratio):
    return {
        "summary": f"rule group {g} stopped evaluating",
        "description": (
            f"The last evaluation is {ratio:.1f} intervals old (threshold {t['stale']}, baseline max "
            f"{t['age_ratio_max']:.4f}). The group's alerts cannot fire while it is stalled."
        ),
        "runbook_url": dt.RUNBOOK,
    }


def scrape_ann(job, inst, v):
    return {
        "summary": f"scrape of {job} on {inst} is slow",
        "description": (
            f"The scrape took {v:.2f} s for 15 min, above its baseline-derived threshold "
            "(evalwatch/README.md#thresholds). Near the 10 s timeout the target turns down and its alerts go blind."
        ),
        "runbook_url": dt.RUNBOOK,
    }


def samples_ann(job, inst, v):
    return {
        "summary": f"scrape of {job} on {inst} returns many more samples",
        "description": (
            f"{v} samples per scrape for 30 min, above {dt.num(dt.SAMPLES_MARGIN)}x the baseline max "
            "(evalwatch/README.md#thresholds). Look for a new high-cardinality label before it slows scrapes and "
            "fills the TSDB."
        ),
        "runbook_url": dt.RUNBOOK,
    }


def exact_ratio_interval(r):
    """An interval (s) whose duration r*i divides back to exactly r in float64, so 'at the threshold' is exact."""
    for i in (INTERVAL, 60, 30, 10, 20, 16, 8, 4, 2, 1):
        if (r * i) / i == r:
            return i
    raise BaselineError(f"no exact interval for ratio {r}")


def tests_slow(t):
    S = t["slow"]
    above = round(S + 0.01, 2)
    out = T(f"PFTRuleGroupSlow: at the threshold ({dt.num(S)}) quiet, above ({dt.num(above)}) fires after the 15m hold")
    ib = exact_ratio_interval(S)
    ia = exact_ratio_interval(above)
    gb, ga, gh = RG.format("boundary"), RG.format("slow"), RG.format("healthy")
    wc = t["ratio_max"] * INTERVAL  # baseline worst case: duration max of the slowest group, at interval 15 s
    for g, i, d in ((gb, ib, S * ib), (ga, ia, above * ia), (gh, INTERVAL, wc)):
        lab = {**LPROM, "rule_group": g}
        out.add("prometheus_rule_group_last_duration_seconds", lab, flat(d))
        out.add("prometheus_rule_group_interval_seconds", lab, flat(i))
    out.quiet("PFTRuleGroupSlow", "14m")  # pending since 0m, 14m < for 15m
    # value = (above * ia) / ia = above (exact by construction of ia)
    out.fires("PFTRuleGroupSlow", "15m", [({**LPROM, "rule_group": ga}, slow_ann(t, ga, above))])
    out.fires("PFTRuleGroupSlow", "2h", [({**LPROM, "rule_group": ga}, slow_ann(t, ga, above))])
    return out


def tests_missed(t):
    M = t["missed"]
    # increase() over [1h] at eval 61m: range (1m, 61m] holds samples 2m..61m (59 min sampled, 60 s average step).
    # Counter that starts at 0 (a group just loaded, or Prometheus just restarted): the first sample is 0, so the
    # extrapolation toward the range start is clamped to 0 s and increase = delta exactly. That makes a tight
    # boundary: +M stays quiet (M > M is false), +(M + 1) fires.
    # Counter that starts at 100 (a long-running group): extrapolated by the 60 s gap to the range start,
    # increase = delta * 3600 / 3540; +(M + 2) fires with that value.
    fire_d, quiet_d, old_d = M + 1, M, M + 2
    gq, gf, gx, gr, gz = (
        RG.format(n) for n in ("at-threshold", "missed", "missed-long-running", "restart", "restart-then-missed")
    )
    out = T(
        f"PFTRuleGroupMissedIterations: +{quiet_d} in 1h quiet, +{fire_d} fires at once, extrapolated +{old_d} fires, "
        "counter reset quiet, reset then skips fires"
    )
    m = "prometheus_rule_group_iterations_missed_total"
    out.add(m, {**LPROM, "rule_group": gq}, f"0x60 {quiet_d}x{N - 62}")
    out.add(m, {**LPROM, "rule_group": gf}, f"0x60 {fire_d}x{N - 62}")
    out.add(m, {**LPROM, "rule_group": gx}, f"100x60 {100 + old_d}x{N - 62}")
    # Prometheus restart: the counter starts again at 0 (a reset, increase() adds nothing for it)
    out.add(m, {**LPROM, "rule_group": gr}, f"100x60 0x{N - 62}")
    # restart at 60m, then M + 1 skips at 61m: increase() counts the reset as +0 and then +(M + 1), extrapolated as
    # above (first sample 100); delta() would read M + 1 - 100 < 0 and miss it
    out.add(m, {**LPROM, "rule_group": gz}, f"100x59 0 {fire_d}x{N - 62}")
    out.quiet("PFTRuleGroupMissedIterations", "60m")
    out.fires(
        "PFTRuleGroupMissedIterations",
        "61m",
        [
            ({**LPROM, "rule_group": gf}, missed_ann(t, gf, float(fire_d))),
            ({**LPROM, "rule_group": gx}, missed_ann(t, gx, old_d * (3600 / 3540))),
            ({**LPROM, "rule_group": gz}, missed_ann(t, gz, fire_d * (3600 / 3540))),
        ],
    )
    # at 125m the jump at 61m is outside (65m, 125m]: nothing in the last hour
    out.quiet("PFTRuleGroupMissedIterations", "125m")
    return out


def tests_stale(t):
    K = t["stale"]
    # eval age = time() - last_evaluation_timestamp; a healthy group's timestamp follows the clock (60 * minute).
    # The stalled group stops at minute 10 (ts 600): age at minute m = 60 m - 600; pending once 60 m - 600 > 15 K.
    first = next(m for m in range(11, N) if 60 * m - 600 > INTERVAL * K)
    fire_at = first + 10  # for: 10m
    gs, gb, ga, gz, gh = (RG.format(n) for n in ("stalled", "boundary", "above", "never", "healthy"))
    out = T(f"PFTRuleGroupStale: age {K} intervals quiet, {K + 1} fires after 10m, stalled group, ts 0 ignored")
    age_b, age_a = INTERVAL * K, INTERVAL * (K + 1)
    wc = math.floor(t["age_ratio_max"] * INTERVAL)  # baseline worst case age (s), floored to whole seconds
    for g, vals in (
        (gs, f"0+60x10 600x{N - 12}"),
        (gb, f"{-age_b}+60x{N - 1}"),
        (ga, f"{-age_a}+60x{N - 1}"),
        (gz, f"0x{N - 1}"),
        (gh, f"{-wc}+60x{N - 1}"),
    ):
        lab = {**LPROM, "rule_group": g}
        out.add("prometheus_rule_group_last_evaluation_timestamp_seconds", lab, vals)
        out.add("prometheus_rule_group_interval_seconds", lab, flat(INTERVAL))
    # "above" has a constant age of K + 1 intervals, but its timestamp (60 m - age) is not > 0 until minute
    # above_on, so the guard keeps it quiet before that; pending from above_on, firing after the 10m hold.
    above_on = next(m for m in range(N) if 60 * m - age_a > 0)
    a_lab = {**LPROM, "rule_group": ga}
    out.quiet("PFTRuleGroupStale", f"{above_on + 9}m")
    out.fires("PFTRuleGroupStale", f"{above_on + 10}m", [(a_lab, stale_ann(t, ga, K + 1))])
    # stalled: age at minute m = 60 m - 600 s, / 15 s; at fire_at - 1 it is above K but still inside the hold
    assert (60 * (fire_at - 1) - 600) / INTERVAL > K and fire_at - 1 > above_on + 10
    out.fires("PFTRuleGroupStale", f"{fire_at - 1}m", [(a_lab, stale_ann(t, ga, K + 1))])
    r_s = (60 * fire_at - 600) / INTERVAL
    out.fires(
        "PFTRuleGroupStale",
        f"{fire_at}m",
        [(a_lab, stale_ann(t, ga, K + 1)), ({**LPROM, "rule_group": gs}, stale_ann(t, gs, r_s))],
    )
    return out, first, fire_at


def job_lab(job, inst):
    return {"instance": inst, "job": job}


def tests_scrape(t):
    out = T("PFTScrapeSlow: each job at its threshold quiet, +0.01 s fires after 15m; unknown job uses the largest")
    fire = []
    for j in t["jobs"] + [{"job": "new-job", "dur": t["dur_default"], "dur_max": None}]:
        at, above = j["dur"], round(j["dur"] + 0.01, 2)
        out.add("scrape_duration_seconds", job_lab(j["job"], "at:1"), flat(at))
        out.add("scrape_duration_seconds", job_lab(j["job"], "above:1"), flat(above))
        if j["dur_max"] is not None:
            out.add("scrape_duration_seconds", job_lab(j["job"], "baseline-max:1"), flat(j["dur_max"]))
        fire.append((job_lab(j["job"], "above:1"), scrape_ann(j["job"], "above:1", above)))
    out.quiet("PFTScrapeSlow", "14m")
    out.fires("PFTScrapeSlow", "15m", fire)
    return out


def tests_samples(t):
    out = T("PFTScrapeSamplesHigh: each job at its threshold quiet, +1 fires after 30m; unknown job uses the largest")
    fire = []
    for j in t["jobs"] + [{"job": "new-job", "samples": t["samples_default"], "samples_max": None}]:
        at, above = j["samples"], j["samples"] + 1
        out.add("scrape_samples_scraped", job_lab(j["job"], "at:1"), flat(at))
        out.add("scrape_samples_scraped", job_lab(j["job"], "above:1"), flat(above))
        if j["samples_max"] is not None:
            out.add("scrape_samples_scraped", job_lab(j["job"], "baseline-max:1"), flat(j["samples_max"]))
        fire.append((job_lab(j["job"], "above:1"), samples_ann(j["job"], "above:1", above)))
    out.quiet("PFTScrapeSamplesHigh", "29m")
    out.fires("PFTScrapeSamplesHigh", "30m", fire)
    return out


def render(d):
    t = dt.derive(summarize(d))
    stale, _first, _fire = tests_stale(t)
    groups = [tests_slow(t), tests_missed(t), stale, tests_scrape(t), tests_samples(t)]
    L = [
        "# promtool unit tests for evalwatch.rules.yml, GENERATED by ../evalwatch/tests/gen_promtool_tests.py from the",
        "# committed baseline (do not edit by hand; CI re-generates it). Run: promtool test rules evalwatch.tests.yml",
        "rule_files:",
        "- evalwatch.rules.yml",
        "evaluation_interval: 1m",
        "tests:",
    ]
    for g in groups:
        L += g.text()
    return "\n".join(L) + "\n"


def main(argv):
    try:
        if len(argv) == 1 and not argv[0].startswith("-"):
            sys.stdout.write(render(argv[0]))
            return 0
        if len(argv) == 3 and argv[0] == "--check":
            want = render(argv[1])
            try:
                with open(argv[2]) as f:
                    have = f.read()
            except OSError as e:
                print(f"gen_promtool_tests: {e}", file=sys.stderr)
                return 2
            if have != want:
                print(f"gen_promtool_tests: {argv[2]} differs from the tests generated from {argv[1]}", file=sys.stderr)
                return 1
            print(f"OK {argv[2]} matches the tests generated from {argv[1]}")
            return 0
    except BaselineError as e:
        print(f"gen_promtool_tests: {e}", file=sys.stderr)
        return 1
    print("usage: gen_promtool_tests.py BASELINE_DIR | --check BASELINE_DIR FILE", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
