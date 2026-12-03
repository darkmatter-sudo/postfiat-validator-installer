# pft-resources: container resource monitor (cgroup v2)

`postfiatd` runs in a Docker container with hard limits (on these hosts: memory 2.25 GiB / 2 GiB, pids 256, soft
`nofile` 1024). When it reaches one of them, the node stops doing its job: the kernel OOM-kills it, `accept()` fails
with EMFILE, or new threads cannot be created. The existing add-ons see the node only from the outside (RPC state,
peers, ledgers). `pft-resources.sh` reads the container's own cgroup v2 files once a minute and writes them as
`pft_resources_*` Prometheus textfile metrics, and `../alerts/resources.rules.yml` alerts before a limit is hit.

Tested on Ubuntu 22.04.5, kernel 5.15, Docker, on a validator host and a sentry host.

**One Prometheus for both hosts.** The card asks for "metrics scraped by Prometheus on both hosts". The sentry runs
no Prometheus by design (no second alert path, no new listener). `pft-resources-pull` copies the sentry's textfile
to the validator over the existing admin ssh link every minute, and the validator's Prometheus (`../alerts`) scrapes
and alerts on both hosts' metrics, with `container="postfiatd"` and `container="postfiatd-sentry"`.

## What it reads

`pft-resources collect` resolves the container's main PID (`docker inspect`), takes its cgroup v2 path from
`/proc/PID/cgroup` (the `0::` line only, v1 lines are ignored), and reads:

| source | metrics |
|---|---|
| `memory.current`, `memory.max`, `memory.peak` | `pft_resources_memory_current_bytes`, `_memory_max_bytes`, `_memory_peak_bytes` |
| `memory.events` | `pft_resources_memory_events_total{event="oom_kill|oom|max|high"}` |
| `memory.stat` | `pft_resources_memory_stat_bytes{item="anon|file|kernel_stack|sock|shmem"}` |
| `cpu.stat`, `cpu.max` | `pft_resources_cpu_usage_seconds_total`, `_cpu_periods_total`, `_cpu_throttled_periods_total`, `_cpu_throttled_seconds_total`, `_cpu_limit_cores` |
| `pids.current`, `pids.max` | `pft_resources_pids_current`, `_pids_max` |
| `{memory,cpu,io}.pressure` | `pft_resources_pressure_avg{10,60,300}_ratio{resource,kind="some|full"}`, `_pressure_stall_seconds_total` |
| `/proc/<PROC_NAME pid>/fd`, `/limits` | `pft_resources_fd_open`, `_fd_limit_soft` |
| `docker inspect` | `pft_resources_container_oom_killed`, `_container_restarts`, `_container_info{id}` |
| run | `pft_resources_up`, `_collect_timestamp_seconds`, `_file_supported{file}`, `_limit_set{resource}` |

- **Read-only.** It changes nothing on the host; the textfile is written atomically (temp file + rename).
- **Fails closed.** On any read or parse error of a required file it writes only `pft_resources_up 0` and the
  timestamp (no stale values) and exits 1. The offline suite found two ways the first build failed open (a reader
  error lost inside `$(...)`, and an empty error message that did not count as an error); both are fixed and have
  tests and mutants (logs 04-07).
- **Optional files are not errors.** `memory.peak` needs kernel >= 5.19 (absent on 5.15), PSI may be off:
  `pft_resources_file_supported{file="memory.peak"} 0`.
- **`max` limits.** `memory.max = max` is exported as host MemTotal, `pids.max = max` as `kernel.pid_max`, with
  `pft_resources_limit_set{resource=...} 0`, so the ratios stay meaningful.
- **OOM kills across restarts.** An OOM kill of the main process restarts the container into a NEW cgroup whose
  `memory.events` starts at 0, so the cgroup counter alone would miss exactly that kill. Docker's `State.OOMKilled`
  and `RestartCount` are exported too and the alert checks both.
- **History.** With `HISTORY=` set (here `/var/lib/pft-resources/history-<container>.jsonl`), each successful run
  appends one JSON line for the 24h report. Failed runs append nothing.

## Alerts

Rules: `../alerts/resources.rules.yml`. The first-check commands read the textfile on the validator (it holds both
containers' files, the sentry's pulled) or run on the host of the container in the `container` label (replace
`postfiatd` with `postfiatd-sentry` on a sentry). `collect --stdout` writes no textfile but still appends a history
line when `HISTORY=` is set, the same as a timer run.

| alert | expression (short) | for | severity | first check |
|---|---|---|---|---|
| PFTResourcesCollectorFailing | `pft_resources_up == 0` | 5m | warning | `sudo pft-resources collect --container postfiatd --stdout` (prints the read error; writes no textfile) |
| PFTResourcesStale | last collection older than 300 s | 2m | warning | `systemctl status pft-resources@postfiatd.timer`; for the sentry's copy on the validator `sudo journalctl -u pft-resources-pull@postfiatd-sentry.service -n 20` |
| PFTMemoryNearLimit | memory.current / memory.max > 0.90 | 5m | critical | `grep -hE '^pft_resources_memory_(current_bytes\|max_bytes\|stat_bytes)' /var/lib/pft-exporter/textfile/pft_resources_*.prom` (anon vs file: page cache is reclaimable, anon is not) |
| PFTMemoryGrowthToLimit | `predict_linear(...[1h], 6h)` > memory.max and usage > 50% of max | 30m | warning | `pft-memtrend report` (24 h anon slope next to this 1 h fit: a fast leak shows in both) |
| PFTContainerOOMKill | `increase(oom_kill[10m]) > 0` or docker OOMKilled changed to 1 within 10 m | - | critical | `sudo docker inspect postfiatd --format '{{.State.OOMKilled}} {{.RestartCount}} {{.State.StartedAt}}'`, then `sudo journalctl -k --since -30min \| grep -i oom` |
| PFTFdNearLimit | open fds / soft nofile > 0.80 | 5m | warning | `grep -hE '^pft_resources_fd_(open\|limit_soft)' /var/lib/pft-exporter/textfile/pft_resources_*.prom`, and `sudo docker inspect postfiatd --format '{{json .HostConfig.Ulimits}}'` (the nofile limit the container was started with) |
| PFTPidsNearLimit | pids.current / pids.max > 0.90 | 5m | warning | `grep -hE '^pft_resources_pids_(current\|max)' /var/lib/pft-exporter/textfile/pft_resources_*.prom`, then `sudo docker top postfiatd` (extra processes besides postfiatd?) |
| PFTCPUThrottled | throttled / total periods > 0.25 over 10m | 15m | warning | `sudo docker inspect postfiatd --format '{{.HostConfig.NanoCpus}} {{.HostConfig.CpuQuota}} {{.HostConfig.CpuPeriod}}'` (the quota in force) and `sudo docker stats --no-stream postfiatd` |
| PFTMemoryPressure | memory PSI some avg60 > 10% | 10m | warning | `grep -hE '^pft_resources_pressure_avg(10\|60\|300)_ratio.*resource="memory"' /var/lib/pft-exporter/textfile/pft_resources_*.prom` and `free -m` (host swap / RAM) |
| PFTIOPressure | io PSI some avg60 > 30% | 15m | warning | `grep -hE '^pft_resources_pressure_avg(10\|60\|300)_ratio.*resource="io"' /var/lib/pft-exporter/textfile/pft_resources_*.prom`, then `cat /proc/pressure/io` (container or whole host?) |

In each `A and B` the measured ratio is on the left, because the alert's `$value` (shown in the ntfy message) comes
from the left operand; the first draft had the guard on the left and showed fd use as "1.024e+05%" (log 10).

Docker sets `State.OOMKilled` for ANY OOM kill in the container's cgroup, also when only a child process was killed
and the main process lives on, and keeps it until the next start. A rule on `oom_killed == 1` would never resolve
(found by the drill smoke test, log 22). The rule therefore fires on a **change** of the flag within 10 min, or on a
cgroup `oom_kill` increase, and resolves 10 min after the kill.

`resources.tests.yml`: promtool unit tests at 1m intervals, firing and non-firing case for every rule, with the
expected annotation values computed by hand.

## Install

On each host (container name `postfiatd` on the validator, `postfiatd-sentry` on a sentry from `../sentry`):

```
sudo ./install.sh --container postfiatd           # validator
sudo ./install.sh --container postfiatd-sentry    # sentry
sudo pft-integrity accept --reason "pft-resources install"
```

This installs `/usr/local/bin/pft-resources`, `pft-resources@.service` (sandboxed: read-only, `CAP_DAC_READ_SEARCH`
and `CAP_SYS_PTRACE` only, `AF_UNIX`) and `pft-resources@.timer` (every minute), runs one collection in the
foreground (must exit 0), and enables the timer. Config: `/etc/pft-resources.env` (root-owned; `CONTAINER`,
`PROC_NAME`, `TEXTFILE_DIR`, `HISTORY`).

On the validator (the host that runs `../alerts`), pull the sentry's file and load the rules:

```
sudo install -m 0600 pft-resources-pull.env.example /etc/pft-resources-pull.env   # then set PULL_SSH
sudo ./install.sh --pull postfiatd-sentry
# add /etc/pft-alerts/resources.rules.yml to ../alerts/prometheus.yml rule_files, then
bash ../alerts/run-stack.sh check && sudo docker kill -s HUP pft-prometheus      # reload, no Alertmanager recreate
```

`pft-resources-pull` accepts the peer's file all-or-nothing: only `pft_resources_*` names, only the expected
container label, numeric values, `up` and timestamp present, size limit. On any failure it keeps the previous copy,
so a broken link shows up as `PFTResourcesStale` instead of wrong data.

Uninstall: `sudo ./install.sh --uninstall [--container NAME]` and `sudo ./install.sh --pull NAME --uninstall`
(history is kept), then remove the rules file from `prometheus.yml`.

## Tests

```
bash tests/run-tests.sh      # offline: fixture cgroup v2 + /proc trees, stub docker, no root
bash tests/check.sh          # mutants of pft-resources.sh, each must be CAUGHT by run-tests.sh
bash tests/test-pull.sh      # offline: stub PULL_SSH (fixture / fails / hangs)
bash tests/check-pull.sh     # mutants of pft-resources-pull.sh
bash tests/check-rules.sh    # promtool check + test rules, then rule mutants (docker, prom/prometheus:v3.5.0)
python3 drill/test_drill_verdict.py
python3 report/test_report.py && python3 report/mutate_report.py
shellcheck pft-resources.sh pft-resources-pull.sh install.sh drill/*.sh tests/*.sh
```

Fixtures: normal, no memory limit (`max`), missing PSI files, restarted container (new cgroup path), malformed
file, cgroup v1 lines in `/proc/PID/cgroup`. A mutant counts as caught only when the suite printed its `RESULT` line
and at least one `FAIL` (an aborted suite is not a catch, log 06).

Final runs: collector 52/52 + 16/16 mutants and shellcheck clean (log 17), rules promtool SUCCESS + 13/13 rule
mutants (log 24), drill checker 15/15 (log 27), report 19 tests + 11/11 mutants (log 31).

## Live drill (both hosts, log 28)

`drill/drill.sh` runs on the validator and drives the sentry over ssh. It never touches `postfiatd`: the load runs
in a throwaway container on each host (`python:3.12-alpine`, `--network none`, read-only, no capabilities, memory
128m without swap, pids 32, nofile 64). The alert bridge is pointed at a throwaway ntfy topic for the drill
(`../alerts/run-stack.sh bridge` recreates only the bridge, so Prometheus/Alertmanager state and silences survive)
and restored afterwards (mount source checked).

Phases: idle -> load (fds 87.5%, pids 94%, memory 93%) -> oom (one child OOM-killed inside the cgroup) -> calm
(until every drill alert has resolved and `[RESOLVED]` is on the topic). Every ~30 s it samples both nodes'
`server_state` and the Prometheus/Alertmanager state into `samples.jsonl`.

Result 2026-10-27 08:17:53Z-08:38:25Z: **DRILL PASS 29/29**. PFTFdNearLimit, PFTPidsNearLimit, PFTMemoryNearLimit
and PFTContainerOOMKill fired and resolved for both drill containers, with 8 `[FIRING]` and 8 `[RESOLVED]` messages on
the throwaway topic; both nodes were `full` in all 43 samples; no alert for a real container; drill containers,
textfiles and the sentry's pulled image removed; pft-integrity PASS on both hosts afterwards; the 24h history files
got 0 drill lines. PFTMemoryGrowthToLimit went *pending* during the load step (5% -> 93% in a minute extrapolates
past the limit) and its `for: 30m` kept it from firing, as intended.

## 24h baseline report

[`REPORT-24h.md`](REPORT-24h.md) is the output of `report/report.py --since 1793081492 --until 1793167892` over
copies of both hosts' history files, window 2026-10-27T06:11:32Z .. 2026-10-28T06:11:32Z (log 35; the input files'
line counts and sha256 are in the log). Both hosts: 100% coverage, 0 gaps, 0 unparsed lines, 0 container restarts,
0 new OOM kills, and no rule would have fired in the offline replay.

| | validator (limit 2304 MiB) | sentry (limit 2048 MiB) |
|---|---|---|
| memory median / p95 / max | 895.7 / 982.5 / 1585.5 MiB (max 68.8%) | 1292.4 / 1374.7 / 1441.8 MiB (max 70.4%) |
| memory growth (least squares) | +7.62 MiB/h, 172.5 h to limit | +7.43 MiB/h, 89.3 h to limit |
| fds median / max (soft limit 1024) | 42 / 44 | 42 / 44 |
| pids median / max (limit 256) | 31 / 39 | 31 / 42 |
| CPU cores median / p95 | 0.219 / 0.308 | 0.234 / 0.336 |
| PSI avg60 max: memory / cpu / io | 0.00 / 8.31 / 1.83 % | 0.00 / 10.95 / 1.54 % |

Recommended thresholds: keep every default except the two the report marks REVIEW, both on the sentry:

- **Memory growth is real, not cache.** Prometheus shows the growth is anonymous memory (`memory.stat` anon
  +7.36 MiB/h validator, +7.41 MiB/h sentry; file cache flat, log 36). The sentry container had been up 3.3 days
  at the end of the window and is still growing at the same rate, so at this slope it reaches its 2 GiB limit in
  about 4 days (the validator in about 7). Whether this levels off (caches warming) or is a leak needs a longer
  window; 24 h cannot tell. Until then keep `PFTMemoryGrowthToLimit` at its default (6 h horizon): it gives
  hours of warning before an OOM kill, and `PFTContainerOOMKill` catches the kill itself.
- **`PFTMemoryNearLimit` (> 90%)** has 19.6 points of headroom on the sentry. That is enough today, but with the
  growth above the sentry will cross 80% within about a day of this report. Raising the sentry's memory limit or
  restarting it on a schedule is an operator decision; this add-on only reports it.
- The validator's 1585.5 MiB maximum is one short spike (p95 982.5 MiB); it stays below the 90% rule.

The "Not evaluable from history" line at the end of the report lists the rules that need Prometheus series
(CPU throttling, collector staleness); they were checked live in the drill and in logs 20/39.

**HELP-text fix after the window.** The `pft_resources_container_oom_killed` HELP text was wrong in the build that
ran the window (it said "the main process was OOM-killed"; docker sets the flag for any OOM kill in the cgroup, found
by the drill smoke, log 22). It was fixed in the repo during the window but installed only after it, so one binary
ran the whole 24 h: offline suite 44/44 (log 34), install + `pft-integrity accept` on both hosts (logs 37, 38), pull
and Prometheus scrape of both hosts afterwards, 0 alerts (log 39). Only the HELP string changed, no values.

## CPU weight and memory floor for postfiatd (`docker-compose.resources.yml`)

Since 2026-11-02 postfiatd runs with `cpu_shares 8192` (cgroup `cpu.weight` 532 instead of the default 100) and a
memory floor (`mem_reservation`, cgroup `memory.low`: 1536 MiB on the validator, 1280 MiB on the sentry), so agent
workloads on the same host cannot starve it. These were first set live with `docker update`. pft-seccomp and
pft-confine carry them over when they re-create the container, but a plain `docker compose up -d` (upgrade, rollout,
rebuild, restore) would have dropped them. They are now permanent:

- **validator (compose):** `docker-compose.resources.yml` sits in `/opt/postfiatd` next to the other overlays and is
  the last entry of `COMPOSE_FILE` in `.env`, so every compose re-create keeps them (and `../backup` copies the file,
  because it follows `COMPOSE_FILE`). Applied with `drill/compose-apply.sh`: one planned re-create inside a
  pft-maint window, [MAINT] messages on a throwaway topic, an Alertmanager silence for the window, integrity accept of
  exactly the three expected items, operator topics read back (logs 41-42). Run 02 applied cleanly (back to full in 51 s, values now from compose, cgroup unchanged, integrity accepted), but **one** `[FIRING] PFTContainerRestarted` reached the operator topic: the alert fires for 15 min after a restart and the script expired its silence after 120 s; the read-back ran before Alertmanager delivered it, so it showed 0. Fixed in the script (wait until nothing is pending/firing, else let the silence run out; read back after group_interval).
- **sentry (`docker run`, no compose project):** `../sentry/sentry-node.sh` now passes `--cpu-shares 8192
  --memory-reservation 1280m`, so re-running it keeps them too.

```
sudo install -m 644 docker-compose.resources.yml /opt/postfiatd/
sudo sed -i 's#^COMPOSE_FILE=.*#&:docker-compose.resources.yml#' /opt/postfiatd/.env    # if COMPOSE_FILE is set
cd /opt/postfiatd && sudo docker compose up -d    # re-creates postfiatd: do it in a pft-maint window
```

## Logs

`logs/NN-*.log` are every recorded run of this task, in order, including the failed and superseded ones (each says
so in its first lines or in the run after it). Redactions: hostnames -> `validator-host`/`sentry-host`, the local
user and home path -> `<user>`/`<home>` (and `<repo>`/`<tmp>` in echoed command lines), ntfy topics -> `<redacted>`;
nothing else was changed. `logs/drill-1/` holds the live drill's output files (`samples.jsonl`, `ntfy.jsonl` without
the topic, `verdict.txt`); `logs/35-report-24h.json` is the `--json` form of `REPORT-24h.md`.

| logs | what |
|---|---|
| 01-03, 08-09 | install on both hosts (+ integrity accept), reinstall with the build-2 fix |
| 04-07 | collector tests and mutants (04-06 found the two fail-open bugs; 07 final) |
| 10-13, 23-25 | rules: promtool + rule mutants, Prometheus wiring and SIGHUP reloads |
| 14-21 | pft-resources-pull: tests + mutants, install, scrape of both hosts, journal |
| 22, 26-28 | drill: load smoke, helper and checker tests, **live drill (28)** |
| 29-33 | report.py: tests + mutants, real-data smokes on partial windows (30 superseded) |
| 34, 37-39 | HELP-text fix: tests, install on both hosts, scrape afterwards |
| 35, 36 | **24h baseline report**, memory composition from Prometheus |
| 41-42 | `drill/compose-apply.sh`: preflight, then the live apply on the validator (operator directive 2026-11-06); 42 has 1 FAIL (the silence expiry above) |

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes; files the tools create later at run time are not listed).

```
sudo ./install.sh --uninstall [--container NAME]   disables the timer, removes the .prom file (keeps history)
sudo ./install.sh --pull NAME --uninstall   disables that timer and removes the pulled textfile
```

- **Disabled but kept (unit files):** `/etc/systemd/system/pft-resources-pull@.service`, `/etc/systemd/system/pft-resources-pull@.timer`, `/etc/systemd/system/pft-resources@.service`, `/etc/systemd/system/pft-resources@.timer`
- **Kept (state):** `/var/lib/pft-resources/` - history and state, so a reinstall continues where it stopped
- **Kept (code):** `/usr/local/bin/pft-resources`, `/usr/local/bin/pft-resources-pull` - the uninstall only stops the add-on; a reinstall overwrites them

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo rm -rf /var/lib/pft-resources/ /usr/local/bin/pft-resources /usr/local/bin/pft-resources-pull /etc/systemd/system/pft-resources-pull@.service /etc/systemd/system/pft-resources-pull@.timer /etc/systemd/system/pft-resources@.service /etc/systemd/system/pft-resources@.timer
sudo systemctl daemon-reload
```
