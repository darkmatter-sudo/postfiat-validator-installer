# evalwatch - rule-evaluation and scrape-headroom monitoring

Status: **in progress** (task_f34f). Shipped: the keep-list (step 1), the baseline tools (step 2), the threshold
deriver (step 3) and the deploy runner (step 4). The rule file, its tests and the deploy follow the 24 h baseline window.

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

## Step 4: deploy (runner shipped, run after the window)

`drill/deploy-run.sh` loads the rule group on the validator. Every run does a read-only dry-run phase first and stops
before the reload if any check fails; `DRY_RUN=1` stops after it:

| Phase | Checks |
|---|---|
| preflight | clean pushed HEAD in the live checkout; `derive_thresholds.py --check` (rule file = rendering of the committed baseline); `pft-prometheus` sees the same bytes; rule file registered once, 5 digest labels, no page label, no evalwatch alert in the page set; integrity PASS; node full; no `pft-evalwatch` group loaded; input series present |
| dry run | `promtool check rules`, `check config`, `test rules` inside `pft-prometheus`; each alert expression as an instant query against live data (0 series = nothing would go pending on load); `amtool` routes the 5 label sets to `digest` (control `page=yes` to `page`) |
| live | SIGHUP, reload success; 5 rules health ok (polled until evaluated), inactive, digest; the new group's own rule-group series ingested; no new alert; `pft-rulecheck` OK; `pft-integrity` verify + accept in the same run; postfiatd BEFORE = AFTER; every operator topic read back after 90 s (0 messages) |

```bash
DRY_RUN=1 bash evalwatch/drill/deploy-run.sh 2>&1 | tee LOG   # read-only
bash evalwatch/drill/deploy-run.sh 2>&1 | tee LOG             # dry-run phase, then the reload
```

`fetch-baseline.sh` refuses an END in the future (exit 2): `query_range` past "now" repeats each last sample for the
5 min lookback, so eval ages would ramp up by STEP per point and inflate the stale threshold.

## Uninstall

Remove the `evalwatch.rules.yml` line from `rule_files` in `../alerts/prometheus.yml` (and, to stop collecting the
inputs, the `rule_group_(...)|` alternative from the keep-list regex), then reload Prometheus. The existing series go
stale and age out with retention; nothing else is installed on the host.

```bash
sudo docker kill -s HUP pft-prometheus
```
