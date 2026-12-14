# metamon: alerts about the alerting pipeline itself

[`../alerts`](../alerts/) watches the node. Until now nothing in Prometheus watched **Prometheus and Alertmanager**:
the only scrape job was `postfiat` (the exporter), so a rule group whose queries time out, a rejected config reload,
alerts dropped on the way to Alertmanager, a failing TSDB compaction or a webhook receiver that keeps refusing
deliveries left no trace in any alert or in the daily digest. On the validator this happened for real: on
2026-12-11 between 21:36 and 21:43 UTC, 22 rule evaluations failed (`query timed out`, `context deadline exceeded`)
across 22 rule groups, visible only as `prometheus_rule_evaluation_failures_total` = 1 on an unscraped `/metrics`
page.

metamon adds:

* two **loopback scrape jobs** in [`../alerts/prometheus.yml`](../alerts/prometheus.yml): `pft-prometheus`
  (127.0.0.1:9090) and `pft-alertmanager` (127.0.0.1:9093). Both listeners already exist and are loopback-only
  (`run-stack.sh` refuses to start otherwise); metamon opens no port. `metric_relabel_configs` keeps only the
  self-metrics the rules and `pft-metamon` read (live: 23 Prometheus + 259 Alertmanager series);
* [`../alerts/metamon.rules.yml`](../alerts/metamon.rules.yml): 10 alerts, digest-only except one page;
* `pft-metamon status`: a read-only summary (targets, reloads, discovery, rule group health, pending/firing metamon
  alerts) with exit codes, for runbooks and scripts.

It complements [`../alertpath`](../alertpath/) (the sentry's dead-man switch): alertpath notices when deliveries stop
altogether; metamon records *partial* failures in Prometheus' own history and in the digest, and pages only when
Alertmanager notifications keep failing for more than an hour.

| file | what |
|---|---|
| `../alerts/metamon.rules.yml` | the 10 rules |
| `../alerts/metamon.tests.yml` | promtool tests: firing, below threshold, resolve and hold edges for every rule, hand-computed |
| `../alerts/prometheus.yml` | the two scrape jobs + the rule_files line |
| `../quiet-alerts/page-set.txt` | `PFTMetamonAlertmanagerNotifyFailingPersistent` added to the page set |
| `pft-metamon.sh` | CLI, installed as `/usr/local/bin/pft-metamon` (validator; pft-fleet manifest row) |
| `install.sh` | install/uninstall on the validator: CLI, SIGHUP, reload/targets/rule group verified |
| `tests/run-tests.sh` | shellcheck, ruff, pytest (CLI vs a stub Prometheus API), promtool check/test, red controls |
| `tests/mutate.py` | 25 rule mutants (at least one per alert), each must make `promtool test rules` fail |
| `tests/test_cli.py` | 13 CLI cases: OK, WARN, every FAIL input, unreachable, JSON, usage, missing tool |
| `drill/drill.sh` | throwaway-container drill with real failures (below) |
| `drill/httprec.py` | the drill's fake ntfy and stand-in alertpath sink |
| `logs/` | raw evidence logs |

## Alerts

Quiet-alerts policy (2026-12-12): only `page="yes"` alerts reach the phone. Everything below is `severity: warning`
and goes to Alertmanager's `digest` receiver (kept in Alertmanager, summarised once a day by pft-digest), except
the last row, which pages (policy item 4, "the alert pipeline itself down for more than 1 h"). Counter rules use
`increase()`, so a Prometheus/Alertmanager restart (counter reset to 0) does not fire them.

| Alert | Fires when | Route | First check |
|---|---|---|---|
| `PFTMetamonTargetDown` | `up` is 0 for `pft-prometheus` or `pft-alertmanager`, or its `up` series is absent (scrape job removed), for 5 min | digest | `sudo pft-metamon status`, then `curl -s http://127.0.0.1:9090/api/v1/targets \| jq '.data.activeTargets[] \| {job: .labels.job, health, lastError}'` and `sudo docker ps --filter name=pft-alertmanager` |
| `PFTMetamonRuleEvalFailures` | `prometheus_rule_evaluation_failures_total` of a rule group rose in 10 min, for 5 min (label `rule_group`) | digest | `curl -s http://127.0.0.1:9090/api/v1/rules \| jq -r '.data.groups[].rules[] \| select(.health != "ok") \| "\(.name) \(.lastError)"'` and `sudo docker logs --since 1h pft-prometheus 2>&1 \| grep 'Evaluating rule failed'` |
| `PFTMetamonPrometheusReloadFailed` | `prometheus_config_last_reload_successful` is 0 for 5 min | digest | `sudo docker logs --since 1h pft-prometheus 2>&1 \| grep -i 'loading configuration file'`; check the edit with `bash alerts/run-stack.sh check` |
| `PFTMetamonAlertmanagerReloadFailed` | `alertmanager_config_last_reload_successful` is 0 for 5 min | digest | `sudo docker logs --since 1h pft-alertmanager 2>&1 \| grep -i 'loading configuration'`; `bash alerts/run-stack.sh check` runs `amtool check-config` |
| `PFTMetamonNotificationsDropped` | `prometheus_notifications_dropped_total` rose in 10 min, for 5 min | digest | `curl -s http://127.0.0.1:9090/metrics \| grep -E '^prometheus_notifications_(dropped\|errors)_total\|queue_length'` |
| `PFTMetamonNotificationErrors` | `prometheus_notifications_errors_total` rose in 10 min, for 5 min (Prometheus -> Alertmanager sends failing) | digest | `sudo docker logs --since 1h pft-prometheus 2>&1 \| grep -i notifier` and `curl -s http://127.0.0.1:9093/-/ready` |
| `PFTMetamonNoAlertmanager` | `prometheus_notifications_alertmanagers_discovered` < 1 for 5 min | digest | `curl -s http://127.0.0.1:9090/api/v1/alertmanagers \| jq .data` |
| `PFTMetamonTSDBFailures` | a TSDB failure counter rose in the last 3 h (label `reason`: compaction, wal_corruption, wal_write, wal_truncation, head_truncation, checkpoint, block_reload); no hold | digest | `df -h /var/lib/docker` and `sudo docker logs --since 3h pft-prometheus 2>&1 \| grep -iE 'compaction\|wal\|checkpoint\|reload blocks'` |
| `PFTMetamonAlertmanagerNotifyFailing` | `alertmanager_notifications_failed_total` of an integration rose in 15 min, for 10 min (label `integration`) | digest | `sudo docker logs --since 1h pft-alertmanager 2>&1 \| grep -i 'notify'`; receivers: `ss -Htln 'sport = :9095'` (bridge), `ss -Htln 'sport = :9096'` (alertpath sink), `systemctl status pft-alertpath-sink.service` |
| `PFTMetamonAlertmanagerNotifyFailingPersistent` | the same condition for 1 h | **page** | as above; then `sudo docker ps --filter name=pft-alert-bridge` and `sudo pft-alertpath snapshot` (bridge/sink/Alertmanager inputs in one view) |

Limits: if the bridge itself is the receiver that fails, this page cannot reach the phone through the same bridge;
alertpath's sentry check (its own ntfy sender) covers that case. If Prometheus is down, none of these rules run;
alertpath goes STALE.

## Usage

```bash
sudo pft-metamon status           # human summary; exit 0 OK, 1 WARN (metamon alert pending/firing), 2 FAIL, 3 usage
sudo pft-metamon status --json    # the same as one JSON object
```

`PROM` (default `http://127.0.0.1:9090`) and `EXPECT_RULES` (default 10) can be set in the environment. The CLI
only sends HTTP GETs to Prometheus.

## Install

On the validator, from the live checkout that `pft-prometheus` mounts (`run-stack.sh up`):

```bash
sudo bash metamon/install.sh            # CLI + SIGHUP + verify (reload ok, both targets up, 10 rules loaded)
sudo pft-integrity accept --reason "metamon install"
sudo pft-fleet skew                     # metamon CURRENT on the validator
```

`install.sh` refuses to run if `alerts/prometheus.yml` lacks the scrape jobs or the rules line, or if
`pft-prometheus` mounts a different checkout. Prometheus has no lifecycle API here; the reload is
`docker kill -s HUP pft-prometheus`, and a failed reload keeps the previous config (install exits 1).
If the CLI at `/usr/local/bin/pft-metamon` already has the same bytes and mode 0755 (for example written by
`pft-fleet sync --addon metamon`, which also accepts it into pft-integrity), `install.sh` leaves it untouched, so
re-running the install never makes pft-integrity report a changed mtime.

The recorded runner `drill/install-run.sh` does the guarded live install (rollout silence, pft-maint window,
pft-fleet sync, install.sh, health/routing/coverage/integrity/fleet checks, operator-topic read-back);
`UPGRADE=1` re-runs it on a host where metamon is already installed.

## Uninstall

```bash
sudo bash metamon/install.sh --uninstall   # removes /usr/local/bin/pft-metamon
```

Then delete the `metamon.rules.yml` rule_files line and the `pft-prometheus` / `pft-alertmanager` jobs from
`alerts/prometheus.yml`, the alert name from `quiet-alerts/page-set.txt`, and run
`sudo docker kill -s HUP pft-prometheus`. The kept series age out with the 15-day retention.

## Tests

```bash
bash metamon/tests/run-tests.sh            # shellcheck, ruff, pytest, promtool check + test, 25 red controls
python3 -I metamon/tests/mutate.py         # red controls only
bash metamon/drill/drill.sh 2>&1 | tee LOG # throwaway-container drill (~90 min: the page rule's 1 h hold is real)
```

### Drill

`drill/drill.sh` runs a throwaway Prometheus + Alertmanager (the live stack's images) in one `--network none`
namespace container: loopback only, no published ports, no route out. Every other drill container joins it, so the
real `alerts/alertmanager.yml` (webhooks on 127.0.0.1:9095/9096) and the real `pft-prometheus`/`pft-alertmanager`
scrape jobs work unchanged. The real `alerts/ntfy_bridge.py` (PAGE_ONLY=1) posts to a fake ntfy (`httprec.py`).
Nothing is shortened: the rules file is the real one.

1. **Rule evaluation failure**: a drill-only recording rule `vector(1) * on() group_left() up` fails at every
   evaluation (two `up` series in one match group). `PFTMetamonRuleEvalFailures` fires (receiver `digest`); fixing
   the rule + SIGHUP resolves it.
2. **Alertmanager notification failure**: nothing listens on the alertpath sink port 9096, so the always-firing
   watchdog's webhook fails every minute. `PFTMetamonAlertmanagerNotifyFailing` fires (digest), then after its real
   1 h hold `PFTMetamonAlertmanagerNotifyFailingPersistent` fires (receiver `page`) and the bridge pushes one
   `[FIRING]` to the fake ntfy. Starting a sink on 9096 resolves both, and the bridge pushes one `[RESOLVED]`.
3. Teardown, then the live stack (container ids + StartedAt), host listeners, Docker volumes and containers must
   equal the BEFORE snapshot, and every operator ntfy topic is read back: 0 messages.
