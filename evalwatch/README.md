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

Uninstall: remove the `rule_group_(...)|` alternative from the keep-list regex in `alerts/prometheus.yml`, then
`sudo docker kill -s HUP pft-prometheus`. The existing series go stale and age out with retention.
