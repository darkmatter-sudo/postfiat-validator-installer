# budget/ — measured resource budgets for pft-* units

Every add-on in this repo ships its systemd units with a `MemoryMax` picked at install time, and many oneshots have
no cap at all. Nothing checked whether those caps still fit. On 2026-11-18 the daily `pft-histarchive` full verify
was OOM-killed at `MemoryMax=512M`: its peak had grown with the archive (593 MiB on day 10) until it crossed the cap.
`pft-budget` measures every pft-* unit's real peaks, compares them with the caps in force, projects them 30 and 90 days
ahead and right-sizes `MemoryMax` through drop-ins, only inside a `pft-maint` window.

| file | what |
|---|---|
| `pft-budget.sh` → `/usr/local/bin/pft-budget` | CLI: report, collect (textfile), status, plan/apply/rollback, pull, validate |
| `budget.py` → `/usr/local/lib/pft-budget/budget.py` | stdlib helper: sampler daemon, report, metrics, plan/apply/rollback |
| `systemd/pft-budget-sampler.service` | the sampler (user `pft-budget`, no capabilities, `MemoryMax=64M`, `CPUQuota=10%`) |
| `systemd/pft-budget-collect.{service,timer}` | report → `pft_budget_<host>.prom` every 5 min (:20) |
| `systemd/pft-budget-pull@.{service,timer}` | validator: copy the sentry's textfile every 5 min (:50) |
| `../alerts/budget.rules.yml` (+ `budget.tests.yml`) | PFTBudgetCapReached, PFTBudgetStale |
| `tests/test_budget.py`, `tests/mutate.py` | unit tests (fake cgroup tree, stub systemctl/pft-maint), mutation harness |

## How it measures

Ubuntu 22.04's kernel 5.15 has no `memory.peak`, and systemd 249 keeps no per-run peak, so the sampler polls. Every
`INTERVAL` (1 s) it lists `/sys/fs/cgroup/system.slice/pft-*.service` and reads each cgroup's `memory.current`,
`memory.stat`, `cpu.stat`, `io.stat`, `memory.events` (`oom_kill`) and `memory.max`/`memory.high`. Per (unit,
invocation id) it keeps:

* `peak_bytes`: the max of `memory.current` (includes page cache)
* `peak_unrecl_bytes`: the max of the part reclaim cannot free (`anon + shmem + kernel_stack + pagetables + percpu +
  sock + slab_unreclaimable`). The verdicts use this one. A streaming reader can sit at its cap on page cache alone
  without any OOM risk, because the kernel drops cache before it kills.
* the cumulative CPU seconds, IO bytes and OOM kills of the cgroup, and the caps in force.

The invocation id comes from `systemctl show -p InvocationID` when a new cgroup dir appears and is rechecked every 30 s.
The `trusted.invocation_id` xattr would need CAP_SYS_ADMIN, which the sampler does not get. When a cgroup disappears,
one `final` record is appended to `/var/lib/pft-budget/samples.jsonl` with systemd's `Result`, `ExecMainStatus` and
runtime for that invocation; a `Result` from a newer run is never attributed to it (see
[Run results](#run-results-systemctl-journal-unknown) for where the result comes from). Long-running services get a
`running` checkpoint every 15 min. Units that were already running when the sampler started are marked
`from_start: false` (their peak may predate it). The JSONL rotates at 4 MiB to `.1` … `.5`, about 24 MiB at most.
`report`/`metrics` stream that JSONL and keep one slim record per invocation (14 fields, interned strings), not the
parsed dicts: on a 24 MiB fixture peak RSS is 44 MiB (159 MiB with whole dicts, past the collector's own `MemoryMax=128M`),
with byte-identical reports (`logs/14-slim-loader-rss.log`, tests `test_report_matches_full_dict_loader`,
`test_peak_rss_on_24mib_fixture`).

Runs shorter than one poll interval can be missed, and a peak that lasts less than 1 s can be under-read. The sampler
reports what it saw, with a `samples` count per run.

### Run results: systemctl, journal, unknown

Record schema `v: 2` (since this change; `v: 1` records stay readable) adds `result_source`:

| `result_source` | when | `result` / `exit_status` |
|---|---|---|
| `systemctl` | `systemctl show` still has this run's `InvocationID` (timer units, failed units) | `Result`, `ExecMainStatus` |
| `journal` | systemd has already unloaded the unit (on-demand units such as `pft-imagescan-heal`, `systemd-run -G` transient units: `InvocationID` is empty afterwards) or the unit already started again | from PID 1's own journal entries for that invocation |
| `none` | neither had it within `JOURNAL_WAIT_SEC` | `unknown` / `null` |

The journal lookup is one `journalctl -o json` call with the matches `_PID=1 UNIT=<unit> INVOCATION_ID=<id>`, a
`--since/--until` window around the run, at most `JOURNAL_MAX_LINES` (50) entries and a `JOURNAL_TIMEOUT` (5 s)
limit. `_PID=1` is a trusted field, so a unit cannot fake a result by logging its own `INVOCATION_ID=`. Entries of any
other unit or invocation are dropped even if journalctl returns them. Mapping (systemd 249 message ids):

| entry | gives |
|---|---|
| `7ad2d189…` "Deactivated successfully" | `result: success`, `exit_status: 0` |
| `d9b373ed…` "Failed with result 'X'" (`UNIT_RESULT`) | `result: X` (`exit-code`, `signal`, `oom-kill`, `timeout`, …) |
| `98e32220…` "Main process exited" (`EXIT_STATUS`) | `exit_status` (exit code, or signal number for `code=killed`); a main-process exit wins over a control-process exit |

A process exit without a success/failure entry is not a result. journald can lag behind the cgroup removal, so an
unresolved run is retried on every poll for up to `JOURNAL_WAIT_SEC` (15 s) before it is written as `unknown`. A
stopping sampler gives queued runs one last lookup. The sampler reads the journal as the unprivileged `pft-budget` user
with `SupplementaryGroups=systemd-journal` and no capabilities.

`report` counts `failed_runs` (finished runs with a known result other than `success`) and `unknown_runs` (`unknown`,
and `null` from `v: 1` records), shows `N failed run(s), M run(s) with unknown result in window` under the unit, and
exports both as `pft_budget_failed_runs` / `pft_budget_unknown_runs`, written only for units with a nonzero count
(absent = 0): one line per unit for each pushed the validator's textfile (81 units) to 70684 B, over `TEXT_MAX_BYTES`
65000 (log 22); sparse it is 59945 B. Neither changes the verdict or pages.
Signals: a run killed by SIGTERM, SIGHUP, SIGINT or SIGPIPE counts as `success` for a service (systemd's default clean
signals), so a `signal` result means some other signal, such as SIGKILL.

Test fixtures `tests/fixtures/journal-{validator,sentry}.jsonl` are real PID 1 entries captured on both hosts by
`drill/journal-fixtures.sh` (transient `budgetfx-*` units: success, exit 3, SIGKILL, a real cgroup OOM kill, one unit
run twice, plus the last `pft-imagescan-heal` run). `__CURSOR` and `_BOOT_ID` are removed. The OOM case triggers
kernwatch's `PFTKernel*{class="oom"}` alerts, so silence them for the capture window.

## Report and verdicts

```
sudo pft-budget report [--json]        # exit 0 all OK/UNCAPPED, 2 some WARN, 1 some FAIL
```

Per unit over the last `WINDOW_DAYS` (30): runs, p50/max unreclaimable peak, max total peak, cap, headroom
(cap / max peak), 30/90-day projection, longest runtime, OOM-killed runs.

The projection is a Theil-Sen line through the per-run peaks: the slope is the median of all pairwise slopes
(clamped at >= 0; histories longer than 200 runs are thinned evenly first), the level is the median of the peaks moved
along that slope to now, and the result is never below the measured max. It is computed only with
>= `PROJ_MIN_RUNS` (10) runs spanning >= `PROJ_MIN_SPAN_DAYS` (3) days; below that the unit's reasons say
`insufficient history: N run(s) < PROJ_MIN_RUNS 10: no projection` and no `pft_budget_projected_*` series is exported.
Both gates come from live false alarms: the first install fitted 5 runs over 12 minutes and projected a 7 MiB unit to
23 GiB; on 2026-12-08 a least-squares fit through 4 daily `pft-imagescan` runs on the validator (285-510 MiB)
projected ~2.4 GiB in 30 days against a 768M cap (sentry: 6 runs incl. one 36 MiB scan, ~860 MiB), raised
`PFTBudgetCapReached` on both hosts and made `plan` propose a 7.4 GiB cap.
One outlier run cannot tilt a Theil-Sen slope that way (test `test_flat_with_outlier_stays_flat`).

| verdict | when |
|---|---|
| FAIL | an OOM-killed run in the window, peak >= 0.9 × cap, or the 30-day projection >= cap |
| WARN | headroom < 2× (`WARN_HEADROOM`), or the 90-day projection >= cap |
| UNCAPPED | no `MemoryMax` (FAIL if it was OOM-killed); the report prints a recommended cap |
| OK | everything else |

The recommended / planned cap is `max(2 × peak, 1.25 × 90-day projection, 64 MiB)`, rounded up to 64 MiB steps.
The projection term counts only when the unit has `PROJ_MIN_RUNS` runs (plan-sizing gate), so a short history is
sized from its measured peak alone.

After a fix changes a unit's memory profile, its old peaks keep the verdict (and `PFTBudgetCapReached`) up for the
whole window. `HISTORY_FROM=unit.service=EPOCH ...` in the conf leaves that unit's records that ended before EPOCH out
of the report; the unit's reasons then say `history from <UTC> (HISTORY_FROM)`. Other units are unaffected and nothing
is deleted from the JSONL. First use: `pft-budget-collect.service` after the slim loader (`0ae4cf6`), 116 MiB of the
old loader vs 128M cap.

## Right-sizing (plan / apply / rollback)

```
sudo pft-budget plan [--allow-lower]          # JSON lines: unit, action set|raise|lower, from, to
sudo pft-budget apply [--allow-lower]         # dry run: prints WOULD lines, writes nothing
sudo pft-maint start --ttl 30m --reason "pft-budget apply"
sudo pft-budget apply --yes                   # writes /etc/systemd/system/UNIT.d/60-pft-budget.conf, daemon-reload,
                                              # checks `systemctl show -p MemoryMax` per unit (exit 1 on mismatch)
sudo pft-budget rollback --yes                # restores what the last apply replaced (or removes it), re-checks
```

Guards (each has a test that asserts nothing was written and no systemctl call was made):

* `apply --yes` and `rollback --yes` refuse (exit 4) unless `pft-maint active` succeeds.
* `EXCLUDE` (default `postfiatd* docker* containerd* pft-budget-sampler.service`) is never planned. `apply` re-checks
  each unit against it before writing.
* `set` (an uncapped unit) and `lower` need at least `MIN_RUNS` measured runs. `lower` needs `--allow-lower` and an
  OK verdict, and an OOM run always makes the verdict FAIL. `raise` is planned only for WARN/FAIL units.
* Every apply saves the previous drop-in content in `/var/lib/pft-budget/applied/<UTC>.json`. Rollback consumes the
  newest record and renames it `.rolled-back`.

Drop-ins are new files under `/etc/systemd/system`, so run `sudo pft-integrity accept --reason ...` afterwards.

## Metrics and alerts

`pft-budget collect` writes `pft_budget_<host>.prom`. Every sample carries `host` (and `unit`); the file stays under
`TEXT_MAX_BYTES` (61440), and above that it degrades to `pft_budget_up 0`.

`pft_budget_up`, `pft_budget_sampler_heartbeat_timestamp_seconds`, `pft_budget_report_timestamp_seconds`,
`pft_budget_bad_lines`, and per unit `pft_budget_{peak_unrecl,peak_unrecl_p50,peak_total,cap,projected_30d,
projected_90d}_bytes`, `pft_budget_headroom_ratio`, `pft_budget_{runs,oom_runs,failed_runs,unknown_runs}`,
`pft_budget_runtime_max_seconds`, `pft_budget_verdict` (0 OK, 1 WARN, 2 FAIL, 3 UNCAPPED).

### Alerts

* **PFTBudgetCapReached** (30m): peak >= 0.9 × cap, or the 30-day projection >= cap. The unit will be OOM-killed.
  Run `sudo pft-budget report` and `plan`, then `apply --yes` in a pft-maint window, or fix the unit.
* **PFTBudgetStale** (15m): `up 0`, a sampler heartbeat older than 15 min, or a report older than 30 min.
  Run `sudo pft-budget status` (sampler heartbeat age, exit 4 if stale) and
  `systemctl status pft-budget-sampler.service pft-budget-collect.timer`; for the sentry's copy on the validator,
  `sudo journalctl -u pft-budget-pull@sentry.service -n 50`.

WARN (headroom under 2×) is report-only. OOM kills already page through kernwatch's PFTKernelCritical, and an OOM run
keeps the verdict FAIL for the whole window, so no rule keys on `oom_runs`: it would not resolve after the fix.

## Install

```
sudo ./install.sh --host validator     # or --host sentry
sudo ./install.sh --pull sentry        # validator: needs PULL_SSH in /etc/pft-budget.env
```

## Tests

```
TMPDIR=$HOME/.cache python3 -m pytest -q budget/tests        # or python3 budget/tests/test_budget.py
TEST_TMPDIR=$HOME/.cache python3 -u budget/tests/mutate.py   # single-mutant run, helper + shell + units + rules
promtool test rules alerts/budget.tests.yml                  # (cd alerts; prom/prometheus:v3.5.0)
shellcheck budget/*.sh && (cd budget && ruff check . && ruff format --check .)
promtool check rules alerts/budget.rules.yml
bash budget/drill/fresh-clone.sh SHA                         # anonymous clone + every offline check (log 13)
```

## Sample report

From the committed two-host snapshot (`logs/data/`, 3013 records taken 2026-11-18T14:10:05Z, about 2.5 h after
install), rebuilt offline with `python3 budget/budget.py --conf budget/pft-budget.env.example report --now $(cat
budget/logs/data/NOW) --data budget/logs/data/*-samples.jsonl` (full output: `logs/data/report-offline.txt`):

```
pft-budget report - 2026-11-18T14:10:05Z - window 30d, 2985 invocation(s), 0 unreadable line(s)
host       unit                                          runs       p50       max   max_tot       cap headroom    proj30    proj90   rt_max  oom verdict
sentry     pft-budget-collect.service                      27      1MiB      8MiB      8MiB    128MiB   16.30x         -         -       3s    0 OK
validator  pft-histarchive-periodic.service                29      4MiB     97MiB     97MiB    512MiB    5.30x         -         -      19s    0 OK
validator  pft-histarchive-verify-before-sealed.service     1    518MiB    518MiB    518MiB   1024MiB    1.98x         -         -      14s    0 WARN
                                                          - headroom 1.98x < 2x (peak 518MiB)
validator  pft-histarchive-verify-before.service            1    603MiB    603MiB    605MiB   1024MiB    1.70x         -         -      33s    0 WARN
                                                          - headroom 1.70x < 2x (peak 603MiB)
RESULT: 8 OK, 2 WARN, 0 FAIL, 79 UNCAPPED
```

(excerpt). The two WARN rows are the deliberate old-code runs of log 07 under the 1G stop-gap. 79 units are still
uncapped and get a recommended cap; nothing is applied until each has `MIN_RUNS` runs over `PROJ_MIN_SPAN_DAYS`.
No unit has 3 days of data yet, so no 30/90-day projection is printed.

## Histarchive OOM: before / after

The daily `pft-histarchive-periodic` full verify was OOM-killed at `MemoryMax=512M` on 2026-11-18 (593 MiB peak); a
`MemoryMax=1G` drop-in was the stop-gap. The column-store verify (`histarchive` `60dc70c`, see `histarchive/README.md`)
was shipped with `pft-fleet` in a `pft-maint` window by `drill/histarchive-run.sh` (log 07), measured by the sampler
on the live archive (same host, same data):

| run | code | cap | peak unreclaimable | headroom | result |
|---|---|---|---|---|---|
| full verify, before | old | 1G (stop-gap) | 602.5 MiB | 1.70x | ok, would FAIL at 512M |
| sealed-only verify, before | old | 1G | 517.6 MiB | 1.98x | ok |
| full verify, after | 60dc70c | 512M | 95.3 MiB | 5.37x | ok |
| sealed-only verify, after | 60dc70c | 512M | 95.4 MiB | 5.37x | `--json` byte-identical to before (cmp) |
| real periodic unit (log 11) | 60dc70c | 512M, no drop-in | 96.6 MiB | 5.30x | Result success, oom 0 |

The stop-gap was removed only after the after-run showed more than 2x headroom under 512M (the card's condition).

## Proof (logs in `logs/`)

| log | what | result |
|---|---|---|
| 01 | first single-mutant run (helper, shell, units, rules) | 79/79 caught |
| 02 | two-host install through pft-fleet (`drill/install-run.sh`) | 51/52: the live run found the short-span projection bug (PFTBudgetCapReached pending, silenced, not paged); fixed `8aef64d` |
| 03, 04 | mutants after the fix (03: one mutant no longer applied, retargeted) | 80/81, then 81/81 caught |
| 05 | two-host upgrade to the fix (`drill/upgrade-run.sh`) | 29/30: the runner's is-failed check misread the sampler's state; runner fixed `26904b4`; alerts inactive, operator topics 0 |
| 06 | histarchive single-mutant run at `60dc70c` | 77/77 caught |
| 07 | histarchive bounded-verify deploy (`drill/histarchive-run.sh`) | before/after table above; 3 FAIL, all runner: a record lookup race, and schedaudit not re-accepted after the drop-in removal, which paged the operator once (explained); fixed `5e6d079` |
| 08 | mutants incl. the sampler ENODEV fix `a97de5d` (live crash-loop on the sentry during cgroup teardown) | 83/83 caught |
| 09 | two-host upgrade to `a97de5d` | 2 FAIL: PFTRuleDead from the absent projection series, fixed `94cbac8` (rulecheck ignore-metric); silenced, not paged |
| 10 | recheck preflight stop: run 09's rollout silence still active | stopped before any change; `upgrade-run.sh` now expires its own silence |
| 11 | histarchive RECHECK (`RECHECK=1`): real periodic unit at 512M without the drop-in | **PASS, 0 failed**: 96.6 MiB, oom 0, integrity/skew/schedaudit clean, operator topics 0 |
| 12 | snapshot: both hosts' sampler JSONL (`logs/data/`), offline report, installed key-file sha256 on both hosts | installed = repo bytes on both hosts |
| 13 | fresh anonymous public clone at `4a3c294` (`drill/fresh-clone.sh`): sha256 of 6 key files vs both installs (log 12), JSONL sha256, shellcheck, ruff, both suites, promtool, offline report rebuild | **PASS, 0 failed**: 6/6 equal on both hosts, JSONL 2/2 OK, budget 60 passed, histarchive 121 OK, promtool SUCCESS, txt and `--json` report `cmp` exit 0 |

Journal result fallback (record schema v2, `result_source`). Checksums: `logs/journalfix-SHA256SUMS`.

| log | what | result |
|---|---|---|
| 20 | `drill/journal-fixtures.sh` on both hosts: the real PID 1 entries behind `tests/fixtures/journal-*.jsonl` | 7 runs per host: success, exit 3, SIGKILL (`signal`), cgroup OOM (`oom-kill`), one unit twice (exit 1, then 0), last `pft-imagescan-heal` |
| 21 | `tests/mutate.py` at the first freeze `6f10e97`: J01-J25 (journal lookup, filters, wait/max-lines boundaries, unknown reporting), U03 (journal group), B14 retargeted, B25/B34/B35/B36 retargeted (they no longer matched the code at the base commit) | 109/109 caught, controls PASS, 0 orphans |
| 22 | `drill/journal-fix-run.sh` at `6f10e97`: BEFORE probes of `pft-imagescan-heal` and a collected transient unit exiting 1 with the old helper, then `install.sh` on both hosts inside a pft-maint window (throwaway topic) | BEFORE 6/6 gates PASS on both hosts (old: `result` null for both runs, `failed_runs` 0); **stopped**: the validator's first v2 collect wrote 70684 B > `TEXT_MAX_BYTES` 65000 (`up 0`); integrity accepted on both hosts, window ended, then fixed by writing `failed_runs`/`unknown_runs` only when nonzero |
| 23 | `tests/mutate.py` at the second freeze `76e27ee`: adds J26/J27 (sparse counters), B43/J24 retargeted | **111/111 caught**, 0 survived / not applied / broken, controls PASS, 0 orphans |
| 24 | `RERUN=1 drill/journal-fix-run.sh`: `install.sh` of the fix on both hosts + `pft-integrity accept` in the same step, AFTER probes, textfile size gate (BEFORE is log 22) | 34 PASS, 1 FAIL. AFTER on both hosts: heal `success` / `journal` / exit 0, transient `exit-code` / `journal` / exit 1, `failed_runs` 1 + `unknown_runs` 1, validator textfile within 65000 B, operator topics 0 messages. The one FAIL is the end check: `PFTKeyEscrowStale{reason="drift"}` pending (`for: 2h`, cannot page before 2 h) because the run did not re-run `pft-keyescrow` after changing files. Re-run once by hand, then resolved: log 24b |
| 25 | `drill/journalfix-fresh-clone.sh`: anonymous public clone at the evidence commit: sha256 of logs + fixtures, code = freeze, shellcheck, ruff, full suite, published mutant/run results | in log 25 (written after this README) |

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes; files the tools create later at run time are not listed).

```
sudo ./install.sh --uninstall   stops/disables the sampler and timer, removes the .prom file (keeps the data)
sudo ./install.sh --uninstall --purge   the above, then deletes units, code, conf, data and the pft-budget user
sudo ./install.sh --pull NAME --uninstall   disables that timer and removes the pulled textfile
```

- **Disabled but kept (unit files):** `/etc/systemd/system/pft-budget-collect.service`, `/etc/systemd/system/pft-budget-collect.timer`, `/etc/systemd/system/pft-budget-pull@.service`, `/etc/systemd/system/pft-budget-pull@.timer`, `/etc/systemd/system/pft-budget-sampler.service`
- **Kept (settings):** `/etc/pft-budget.env` - settings/secrets, so a reinstall keeps its configuration
- **Kept (state):** `/var/lib/pft-budget/` - history and state, so a reinstall continues where it stopped
- **Kept (code):** `/usr/local/bin/pft-budget`, `/usr/local/lib/pft-budget/` - the uninstall only stops the add-on; a reinstall overwrites them
- **Kept (users):** `pft-budget` - system user

### Full removal: `--uninstall --purge` (since [`f92c3fd`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/f92c3fd385d2985df4d8300f90844959f9f8df8f))

> **Destructive and not reversible.** `--purge` deletes `/var/lib/pft-budget/` - every sampled run and the whole
> budget history - together with the conf. Copy the data dir first if you may want it back.

```bash
sudo ./install.sh --pull NAME --uninstall   # first, for every pull role on this host (purge refuses otherwise)
sudo ./install.sh --uninstall --purge
```

After the plain uninstall steps it removes the five unit files listed above, runs `systemctl daemon-reload`, removes
`/usr/local/bin/pft-budget`, `/usr/local/lib/pft-budget/`, `/etc/pft-budget.env` and `/var/lib/pft-budget/`, and
runs `userdel pft-budget` only when that user exists, so a second purge exits 0 and changes nothing. It refuses
(exit 3, nothing changed) when given without `--uninstall`, together with `--pull`, or while a
`pft-budget-pull@*.timer` is still enabled (its code would be gone). The shared `pft-rulecheck` textfile line stays
(other hosts' pulled budget textfiles may use it). Nothing here touches postfiatd. Tests: [`../purgefix`](../purgefix/).
