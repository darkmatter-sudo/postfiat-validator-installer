# memtrend: anon-memory forecasts for the node containers

`pft-memtrend` gives `postfiatd` (validator) and `postfiatd-sentry` a stable hours-to-limit forecast based on
**anon memory over a day**, instead of the 1-hour `memory.current` projection that
`PFTMemoryGrowthToLimit` (`../alerts/resources.rules.yml`) used before.

Why: `memory.current` includes page cache. Ledger I/O grows and drops the cache within the hour, so a busy hour
projects to the limit and the old rule fired while the node had days of headroom (6 firings on the validator
between 2026-11-15 and 2026-12-01, see [Backtest](#backtest)). The kernel OOM-kills on memory it cannot reclaim;
for postfiatd that is anon memory. A real leak shows up as a steady anon slope over many hours.

Python 3 stdlib only. Read-only towards the nodes: one loopback Prometheus API read per run, no docker call,
nothing touches postfiatd.

## Method

1. Read `pft_resources_memory_stat_bytes{item="anon"}`, `pft_resources_memory_max_bytes` and
   `pft_statewatch_node_uptime_seconds` per container from the loopback Prometheus (`query_range`, 300 s step).
   Both containers are there already: the sentry's series arrive through `pft-resources-pull`.
2. Split the samples into **uptime epochs**: a new epoch starts where the uptime gauge goes down (a restart) or
   where boot time (`t - uptime`) moves later by more than 600 s (a restart hidden in a gap).
3. Keep the samples of the **current** epoch inside the last 24 h. Fewer than 6 h of them (or fewer than 12
   samples): state `insufficient`, no forecast. A restarted node is not judged on its warm-up.
4. **Theil-Sen** slope (median of all pairwise slopes, robust to a few cache-flush outliers), intercept = median
   of `anon - slope * t`. `hours_to_limit = (limit - fitted anon now) / slope / 3600`; `+Inf` when the slope is
   not positive.

States (`pft_memtrend_state{container,state}`, one-hot): `ok`, `insufficient` (warm-up), `stale` (newest anon
sample older than 30 min), `nolimit` (no `memory.max`), `error` (no anon samples).

## Install

On the validator (the host whose Prometheus loads `../alerts`):

```bash
sudo memtrend/install.sh              # binary + units, ONE sandboxed run (must write up 1), then the 15-min timer
sudo memtrend/install.sh --uninstall  # timer, binary, units, textfile and rulecheck lines removed
```

The installer runs the service once through its sandbox before it enables the timer, and adds the
`pft-rulecheck` lines (textfile age 45 m, `require pft_memtrend.prom`) only after that first textfile exists. Only
then is Prometheus reloaded with `memtrend.rules.yml` (listed in `../alerts/prometheus.yml`, which the running
Prometheus only reads on reload), so no rule ever selects a series that has not been written yet. Afterwards: `pft-integrity accept`, `pft-schedaudit accept` (new timer),
`pft-jobwatch inventory`. Fleet manifest rows: `memtrend` (validator).

The unit is a root oneshot (the textfile directory is root-owned) with an empty capability bounding set,
`ProtectSystem=strict` (writes only `/var/lib/pft-exporter/textfile`), `IPAddressDeny=any` +
`IPAddressAllow=localhost`, `NoNewPrivileges`, `@system-service` syscall filter, `MemoryMax=64M`.

## Usage

```bash
sudo pft-memtrend run                              # what the timer runs: write the textfile, print one line per container
pft-memtrend report                                # two-container Markdown table from the loopback Prometheus
pft-memtrend report --history DIR [--at EPOCH]     # same from a saved export (offline)
pft-memtrend backtest --history DIR [--start EPOCH] [--end EPOCH] [--json]
pft-memtrend version
```

Only loopback Prometheus URLs are accepted (`127.0.0.1`, `::1`, `localhost`). Exit codes: 0 ok, 1 query
failed (the textfile then says `pft_memtrend_up 0`), 2 usage, 3 bad history directory.

Example (`report` on the validator, 2026-12-01):

```
| container | state | anon MiB | limit MiB | slope MiB/day | hours to limit | fit span h | samples | epoch start |
|---|---|---:|---:|---:|---:|---:|---:|---|
| postfiatd | ok | 1774 | 2304 | 175.2 | 72.6 | 24.0 | 289 | 2026-11-24T16:08Z |
| postfiatd-sentry | ok | 1255 | 2048 | 176.7 | 107.9 | 24.0 | 289 | 2026-11-27T07:27Z |
```

## Metrics

Textfile `/var/lib/pft-exporter/textfile/pft_memtrend.prom`, label `container`:

| metric | meaning |
|---|---|
| `pft_memtrend_up` | 1 when every Prometheus query succeeded |
| `pft_memtrend_write_timestamp_seconds` | unix time of the write |
| `pft_memtrend_state{container,state}` | one-hot state (see Method) |
| `pft_memtrend_anon_bytes` | newest anon sample |
| `pft_memtrend_limit_bytes` | `memory.max` |
| `pft_memtrend_anon_slope_bytes_per_second` | Theil-Sen slope (state `ok` only) |
| `pft_memtrend_hours_to_limit` | forecast (state `ok` only; `+Inf` if not growing) |
| `pft_memtrend_fit_span_seconds`, `pft_memtrend_fit_samples` | what the fit covered |
| `pft_memtrend_epoch_start_seconds` | boot time of the current uptime epoch |

## Alerts

`../alerts/memtrend.rules.yml` (tests: `../alerts/memtrend.tests.yml`):

| alert | condition | severity | first check |
|---|---|---|---|
| `PFTMemoryAnonToLimit` | `pft_memtrend_hours_to_limit < 48` for 1 h (4 timer runs) | warning | `pft-memtrend report` (slope, hours to limit and epoch start per container: plan the restart window) |
| `PFTMemoryAnonToLimitSoon` | `pft_memtrend_hours_to_limit < 12` for 15 m | critical | `grep -E '^pft_memtrend_(hours_to_limit\|anon_bytes\|limit_bytes)' /var/lib/pft-exporter/textfile/pft_memtrend.prom` (confirm, then restart now) |
| `PFTMemtrendDown` | `up 0`, textfile older than 45 min, or missing, for 15 m | warning | `systemctl status pft-memtrend.timer pft-memtrend.service`, then `sudo journalctl -u pft-memtrend.service -n 30` |

48 h leaves time to plan a restart in a maintenance window; 12 h means restart now. `hours_to_limit` only exists
in state `ok`, so a restarted node cannot fire either forecast alert during warm-up.

`PFTMemoryGrowthToLimit` is **retuned, not removed**: same 1 h `predict_linear` 6 h ahead, same 50 % floor and
30 m hold, but fitted on anon memory instead of `memory.current`. It still catches a fast leak (hours), which a
24 h fit would see late; the slow leak is the memtrend rules' job.

## Backtest

`backtest` replays, over a saved `query_range` export (60 s samples; files `KEY-START.json`, KEY in
anon|current|max|up|uptime|alerts): the old rule as recorded in `ALERTS`, the old rule replayed, the old rule
retuned to anon, and the two new rules at the timer's 15-minute cadence. Prometheus retention (15 d) made
2026-11-15T19:00Z the oldest sample; the replay starts one hour later (the old rule's 1 h range). Recorded run:
[`logs/02-backtest.log`](logs/02-backtest.log).

The export is committed, redacted, in [`data/export-20261201/`](data/export-20261201/) (one `KEY-START.json.gz` per
key, 60 s, 2026-11-15T19:00Z..12-01T03:09Z, both containers; labels other than `__name__`, `container`, `item`,
`alertname`, `alertstate` replaced; `SHA256SUMS`), written by `tests/make_fixtures.py EXPORT OUT DATA`. The
backtest over it is identical to the backtest over the raw export. Reproduce offline (about a minute):

```bash
python3 -I pft-memtrend.py backtest --history data/export-20261201
```

| container | rule | firings | firing hours |
|---|---|---:|---:|
| postfiatd | PFTMemoryGrowthToLimit, recorded `ALERTS` | 6 | 0.75 |
| postfiatd | PFTMemoryGrowthToLimit, replayed (`memory.current`) | 6 | 0.75 |
| postfiatd | PFTMemoryGrowthToLimit, retuned (anon) | 0 | 0.0 |
| postfiatd | PFTMemoryAnonToLimit / ...Soon | 0 / 0 | 0.0 / 0.0 |
| postfiatd-sentry | all five rows | 0 | 0.0 |

The replay reproduces the recorded firings (same six intervals, start within one minute). The window covers the
restarts of 2026-11-20 (sentry), 2026-11-21 (validator), 2026-11-24 (both, several in one maintenance window)
and 2026-11-26/27 (sentry); each one
opens a new uptime epoch and the new rules report `insufficient` for its first 6 h instead of a forecast. The
smallest forecast in state `ok` was 73.4 h (validator) and 55.6 h (sentry): above the 48 h threshold, so neither
new rule fired. The two hosts grow about 175 MiB/day of anon memory since their last restart; the validator will
cross 48 h about a day after this install, which is the intended early warning, not noise.

**Decision:** retune `PFTMemoryGrowthToLimit` to anon (all 6 firings were page cache, 0 after retuning) and add
the two memtrend rules for the slow trend.

## Tests

```bash
cd memtrend && python3 -m pytest -q
ruff check pft-memtrend.py tests/*.py && ruff format --check pft-memtrend.py tests/*.py
shellcheck install.sh
promtool check rules ../alerts/memtrend.rules.yml ../alerts/resources.rules.yml
promtool test rules ../alerts/memtrend.tests.yml ../alerts/resources.tests.yml
```

Fixtures in `tests/fixtures/` are real `query_range` captures from the validator (`tests/make_fixtures.py`): the
2026-11-20 old-rule firing and the 2026-11-24 restart. The pytest suite covers the slope, epoch splitting,
insufficient/stale/nolimit/error states, a failed query (`up 0`), the loopback-only check, the installer (stubbed
`systemctl`; scratch under `TEST_TMPDIR`, default `~/.cache`, because `/tmp` is noexec on hosts hardened by
`../mounts`) and that the backtest constants match the rule files.

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes; files the tools create later at run time are not listed).

```
sudo ./install.sh --uninstall  disables the timer, removes the binary, units and the textfile.
```

- **Removed by the uninstall:** `/etc/systemd/system/pft-memtrend.service`, `/etc/systemd/system/pft-memtrend.timer`, `/usr/local/bin/pft-memtrend`

Nothing the installer writes is left behind.
