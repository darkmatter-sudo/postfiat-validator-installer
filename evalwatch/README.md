# evalwatch - rule-evaluation and scrape-headroom monitoring

Status: **in progress** (task_f34f). Only step 1 has shipped: the keep-list change below. The alert rules, tests and
thresholds come later, once at least 24 h of baseline data exist.

## Why

Prometheus here loads 60 rule groups (215 rules). A group that starts taking longer than its interval, skips
iterations or stops evaluating causes no alert: the affected alerts just stop firing. Until now the `pft-prometheus`
self-scrape job (in [`../alerts/prometheus.yml`](../alerts/prometheus.yml)) dropped the per-group metrics that would
show this. Only `alertpath` watched one group's staleness, by reading `/metrics` directly.

## Step 1: keep-list (shipped)

The `pft-prometheus` job's `metric_relabel_configs` keep-list now also keeps:

| Metric | Type | Use |
|---|---|---|
| `prometheus_rule_group_last_duration_seconds` | gauge | last evaluation time of a group, compared with its interval |
| `prometheus_rule_group_interval_seconds` | gauge | the group's configured interval |
| `prometheus_rule_group_iterations_missed_total` | counter | evaluations skipped because the previous one overran |
| `prometheus_rule_group_last_evaluation_timestamp_seconds` | gauge | staleness of a group |

Cardinality: each metric carries only the `rule_group` label, so there is one series per loaded group and name
(4 x groups; 240 at 60 groups). The `pft-alertmanager` job shares the same keep-list through a YAML anchor but does not
expose these metrics. `scrape_duration_seconds` and `scrape_samples_scraped` exist for every job already, because
`metric_relabel_configs` does not apply to them.

Rollout on the validator (this is the live checkout that `pft-prometheus` mounts at `/etc/pft-alerts`; only a SIGHUP,
no restart, and postfiatd is not touched):

```bash
PREFLIGHT_ONLY=1 bash evalwatch/drill/keeplist-run.sh      # read-only checks
bash evalwatch/drill/keeplist-run.sh 2>&1 | tee LOG        # reload, ingestion, alerts, integrity, operator topics
```

The recorded run is in [`logs/01-keeplist.log`](logs/).

## Step 2: baseline (collecting)

The keep-list went live at 2027-01-01T18:17:30Z (logs/01-keeplist.log), so a full 24 h rule-group window is
available from 2027-01-02T18:18Z. Two tools, both read-only:

| File | What it does |
|---|---|
| `fetch-baseline.sh START END STEP OUTDIR` | `query_range` against the local Prometheus for the four rule-group metrics (the eval age as `time() - last_evaluation_timestamp`) plus `scrape_duration_seconds` and `scrape_samples_scraped`; writes the raw JSON (`jq -S -c`), one file per query, and `query.tsv` (the exact PromQL, start, end, step); exit 2 on bad usage or a missing tool, 1 if a query does not succeed |
| `baseline_summary.py DIR` | offline, stdlib only: per rule group interval, duration p50/p99/max, max/interval, missed iterations (sum of positive counter steps, resets add nothing) and eval-age p99/max; per scrape job duration and samples p50/p99/max. Nearest-rank percentiles; deterministic Markdown, so a fresh clone reproduces it byte-identically from the committed JSON |

```bash
python3 -m pytest -q evalwatch/tests          # offline, 22 tests
python3 -I evalwatch/baseline_summary.py DIR  # DIR = a fetch-baseline.sh output folder
```

## Step 3: thresholds (deriver shipped, rules after the window)

`derive_thresholds.py` turns a baseline folder into the thresholds and renders the rule file from them, so every
number in the rules traces to committed baseline data and CI can re-derive the rule file byte-identically:

| Command | Output |
|---|---|
| `python3 -I evalwatch/derive_thresholds.py DIR` | Markdown table: alert, baseline input, margin, threshold |
| `python3 -I evalwatch/derive_thresholds.py --rules DIR` | the `pft-evalwatch` rule group (5 digest-only alerts) |
| `python3 -I evalwatch/derive_thresholds.py --check DIR FILE` | exit 0 if FILE equals `--rules DIR`, 1 if not, 2 on usage |

| Alert | Threshold |
|---|---|
| `PFTRuleGroupSlow` | duration / interval > 20 x the fleet baseline max, floor 0.05, cap 0.5; for 15m |
| `PFTRuleGroupMissedIterations` | increase over 1 h > the baseline missed iterations per hour (ceil; 0 if none); at once |
| `PFTRuleGroupStale` | eval age > 2 x the baseline max age in intervals (ceil, floor 3) and the group has evaluated; for 10m |
| `PFTScrapeSlow` | per job: duration > 2 x its baseline max (up to 0.01 s, cap 8 s of the 10 s timeout); for 15m |
| `PFTScrapeSamplesHigh` | per job: samples > 1.5 x its baseline max (ceil); for 30m |

Jobs that are not in the baseline are compared with the largest per-job threshold. The rule file and its promtool
tests are committed once the 24 h window has been fetched.

Uninstall: remove the `rule_group_(...)|` alternative from the keep-list regex in `alerts/prometheus.yml`, then
`sudo docker kill -s HUP pft-prometheus`. The existing series go stale and age out with retention.
