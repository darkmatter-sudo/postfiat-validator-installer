# consensus: participation gauges, baseline and digest-only alerts

A node can stay `full` and every existing rule stay green while consensus gets weaker: fewer trusted validators
propose each round, or rounds take longer to agree. This add-on makes both visible.

- The exporter (`../exporter/pft_exporter.py`) now also serves two gauges from `server_info`:
  `pft_last_close_proposers` (`last_close.proposers`) and `pft_validation_quorum` (`validation_quorum`).
  Each series is **omitted** when the field is absent, `null`, not an integer, negative, or (quorum only) the
  UINT32 max `4294967295` that postfiatd reports until its UNL is loaded. It is never defaulted to 0.
  The converge time was already exported as `pft_last_close_converge_seconds`.
- `sampler.py` is a read-only, stdlib-only baseline sampler. It only sends `server_info`.
- `../alerts/consensus.rules.yml` holds three alerts. All of them are `notify="digest"`: they go to the daily
  digest and never page (they are not in `../quiet-alerts/page-set.txt`).

| File | Purpose |
|---|---|
| `sampler.py` | `sample` (poll `server_info`, one JSON line per sample) and `summarize` (min/p50/p90/p99/max per host over distinct validated ledgers, nearest-rank) |
| `baseline_margin.py` | proposers minus quorum per distinct validated ledger, and the number of rounds with converge time above 4 s |
| `drill/deploy-run.sh` | recorded validator deploy: preflight (incl. the checkout's exporter on a scratch port), pft-fleet sync, exporter restart, Prometheus reload, live queries, routing read-back, integrity/schedaudit, postfiatd BEFORE = AFTER, operator topics read back (0 messages) |
| `record-summary.sh` | recorder for the published summary log (input sha256 and line counts, each command, `exit=N`, `RESULT fails=N`) |
| `tests/test_consensus.py` | pytest: exporter gauges (valid, zero, missing, null, non-numeric, bool, float, negative, UINT32 sentinel, exposition format) and sampler/margin parsing |
| `logs/` | the recorded baseline: both JSONL files, the start log and the summary log |
| `../alerts/consensus.rules.yml`, `../alerts/consensus.tests.yml` | the rules and their promtool tests |

## Baseline

Both nodes were sampled at the same time for 2.249 h (2027-01-01 12:10:35Z to 14:25:35Z) every 3 s, the
validator on its host RPC, the sentry on its container RPC (run on the sentry host):

```bash
python3 -I consensus/sampler.py sample --url http://127.0.0.1:5005 --host validator --out validator.jsonl --interval 3 --duration 8100
python3 -I consensus/sampler.py sample --url http://<sentry-container-ip>:5005 --host sentry --out sentry.jsonl --interval 3 --duration 8100
consensus/record-summary.sh       # re-computes every number below from logs/baseline-*.jsonl
```

Each JSONL line holds only a UTC timestamp, the host label (`validator`/`sentry`), `ok`, `state`, the validated
ledger `seq`, `proposers`, `quorum` and `converge_s`. No addresses, keys or paths. Statistics use the first
sample of each distinct validated ledger, so a ledger seen twice by the 3 s poll is counted once.

| host | samples | failed | distinct ledgers | proposers min/p50/p90/p99/max | quorum | converge_s min/p50/p90/p99/max | margin min/max | rounds > 4 s |
|---|---|---|---|---|---|---|---|---|
| validator | 2696 | 0 | 2630 | 24 / 25 / 25 / 25 / 25 | 17 (constant) | 1.953 / 2.004 / 2.045 / 3.003 / 3.282 | 7 / 8 | 0 |
| sentry | 2693 | 0 | 2635 | 24 / 25 / 25 / 25 / 25 | 17 (constant) | 1.952 / 2.005 / 2.087 / 3.006 / 6.134 | 7 / 8 | 2 |

## Thresholds

- **PFTConsensusProposersLow: margin `proposers - quorum < 3` for 10 min.** The baseline margin never went below
  7 (24 proposers, quorum 17). Below 3, losing 3 more validators would stop validation, which is worth a look
  but is not an outage yet, so it goes to the digest. 3 sits well under the observed minimum of 7, so the rule
  does not fire at the baseline. A margin of exactly 3 stays quiet (strict `<`). The 10 min `for` rides out
  single rounds with a missing proposal.
- **PFTConsensusConvergeSlow: every converge sample in the last 10 min above 4 s, for 5 more minutes.** The
  baseline p99 was 3.003 s (validator) / 3.006 s (sentry), max 3.282 s / 6.134 s. The sentry had 2 single
  rounds above 4 s in 2.25 h. A per-sample threshold would fire on those, so the rule uses `min_over_time(...[10m])
  > 4`: it fires only when *no* round in 10 min was at or below 4 s (about 1.3x the observed p99). Exactly 4 s
  stays quiet.
- **PFTConsensusMetricsAbsent: the exporter is up but either gauge is missing for 30 min.** After a restart the
  quorum stays unset (UINT32 max, so no series) until the UNL loads. 30 min covers that. A lasting gap means
  server_info changed shape or an older build, and without the series ProposersLow could never fire.

ProposersLow and ConvergeSlow also require `pft_server_state >= 4` (full or better): a syncing node's numbers are
not about the network.

## Alerts

All three are `severity="warning"`, `notify="digest"`: they show up in the daily digest, never on the phone.

- `PFTConsensusProposersLow`: check the live numbers with
  `curl -s -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq '.result.info | {proposers: .last_close.proposers, quorum: .validation_quorum}'`.
  Then see which UNL validators stopped validating (`sudo pft-valwatch report --container postfiatd` from `../valwatch`, if installed).
- `PFTConsensusConvergeSlow`: check `curl -s -d '{"method":"server_info"}' http://127.0.0.1:5005 | jq '.result.info.last_close'`,
  peer count and `load_factor`. Compare with the sentry: if only one node is slow, look at that host (CPU, disk,
  peers). If both are slow, the network is.
- `PFTConsensusMetricsAbsent`: run `curl -s 127.0.0.1:9877/metrics | grep -E 'pft_last_close_proposers|pft_validation_quorum'`
  and the `server_info` query above. A `validation_quorum` of 4294967295 means the UNL is not loaded yet.

## Tests

```bash
python3 -m pytest -q consensus/tests                                  # exporter gauges + sampler + margin
cd consensus && ruff check . && ruff format --check . && cd ..
shellcheck consensus/record-summary.sh
docker run --rm -v "$PWD/alerts:/a:ro" --entrypoint promtool prom/prometheus:v3.16.0 test rules /a/consensus.tests.yml
```

The promtool cases cover, for each alert: quiet at the baseline, quiet at the exact boundary (margin 3, 4 s),
firing after the `for` window and not one minute before, quiet while syncing, and the absent-series cases
(absent proposers/converge keeps ProposersLow/ConvergeSlow quiet and fires MetricsAbsent; `pft_up 0` keeps
MetricsAbsent quiet; an unset quorum that recovers within 30 min stays quiet). `../alertcov` checks that all three
route to the digest receiver, and the page set stays unchanged.

## Deploy (validator)

postfiatd is not touched: only the exporter file and the Prometheus rule files change.
`drill/deploy-run.sh` does the steps below as a recorded run (in a `pft-maint` window, with a rollout silence and the
[MAINT] target on a throwaway topic) and proves postfiatd's container id, StartedAt, RestartCount, image and config
hash are unchanged: `bash consensus/drill/deploy-run.sh 2>&1 | tee LOG` (`PREFLIGHT_ONLY=1` changes nothing). By hand:

```bash
sudo install -m 644 exporter/pft_exporter.py /opt/pft-exporter/pft_exporter.py
sudo systemctl restart pft-exporter
sudo docker kill -s HUP pft-prometheus           # rules are read from ../alerts (mounted at /etc/pft-alerts)
sudo pft-integrity accept --reason "consensus gauges + rules"
```

## Uninstall

There is no uninstall mode: the add-on installs nothing of its own. The gauges are part of
`/opt/pft-exporter/pft_exporter.py`, which stays (see `../exporter/README.md#uninstall`). To remove only this
add-on, install the previous `exporter/pft_exporter.py` over `/opt/pft-exporter/pft_exporter.py`, restart
`pft-exporter`, remove the `consensus.rules.yml` line from `../alerts/prometheus.yml`, and send HUP again:

```bash
sudo systemctl restart pft-exporter
sudo docker kill -s HUP pft-prometheus
```
