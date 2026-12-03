# alertcov: alert test coverage, hold and routing audit

This repo ships 43 Prometheus rules files (157 alerts) and a promtool tests file for each. `promtool test rules`
only proves that the tests that exist pass. It does not tell you that an alert has no quiet case, that its
`for:` hold is never exercised, or that a label typo sends it to the wrong Alertmanager receiver.
`check_alertcov.py` reports those gaps per alert.

It is read-only and offline. It reads the repository's YAML files. For routing it starts one pinned throwaway
Alertmanager container (`docker run --rm --network none`, config mounted read-only) and asks
`amtool config routes test` where each label set goes. It never contacts a live Prometheus or Alertmanager, a
host or the network, and it writes nothing except the optional `--tsv` / `--md` reports.

| File | Purpose |
|---|---|
| `check_alertcov.py` | the checker (text, `--rows`, `--json`, `--tsv FILE`, `--md FILE`; exit 0 open=0, 1 open>0, 2 usage/config error) |
| `intent.tsv` | which receiver each label set must reach (first match wins); the root receiver is never a valid intent |
| `allow.tsv` | reviewed exceptions: alert, check and a **specific** reason (no wildcards, no blanket rows) |
| `tests/test_alertcov.py` | pytest: synthetic pass/fail repos for every check, allowlist rules, exit codes, mutation tests on real files, real-amtool tests |
| `record.sh` | recorder for the published logs (`--root` audits another checkout, `--full` adds promtool, amtool, pytest, ruff, shellcheck, pubscan) |
| `fresh-clone.sh` | anonymous HTTPS clone of a commit into a temp dir, checkout, sha256 of key files, `gen_tests.py` up-to-date check, then `record.sh --full` |
| `ruff.toml`, `.gitignore` | lint settings (E, F = pyflakes, W, I, B, UP) and ignored scratch files |

Requirements: Python 3.10+, PyYAML, Docker with `prom/alertmanager:v0.35.0` pinned by digest (the same pin as the
live stack after `../monupgrade`). The `--full` recorder also uses `prom/prometheus:v3.16.0` by digest, pytest, ruff,
shellcheck and jq.

## Usage

```bash
python3 -I alertcov/check_alertcov.py                     # whole repo, alertcov/allow.tsv applied
python3 -I alertcov/check_alertcov.py --no-allow          # every raw finding
python3 -I alertcov/check_alertcov.py --rows               # plus the per-alert table (TSV) on stdout
python3 -I alertcov/check_alertcov.py --tsv report.tsv --md report.md
python3 -I alertcov/check_alertcov.py --json | jq .summary
python3 -I alertcov/check_alertcov.py --root ../other-checkout
bash alertcov/record.sh 02-final --full                   # recorded run, as in ../logs/alertcov/
```

Text output: one `OPEN` (or `ALLOW`) line per finding with check, `file:line`, alert and detail. Stale allow rows
print as `OPEN  stale-allow`. Then a `SUMMARY` line with open findings per check, and `open=N allowed=M`.

## What it checks

Alerts come from every `*.yml`/`*.yaml` file with `groups:` and `alert:` rules. Tests files are files with
`rule_files:` and `tests:`. `.git`, `logs`, `fixtures` and cache dirs are skipped. An alert's tests are the
`alert_rule_test` entries with its name in the tests files that load its rules file.

| Check | Passes when |
|---|---|
| C1 firing | at least one eval expects the alert to fire (non-empty `exp_alerts`) |
| C2 quiet | at least one eval expects it to stay quiet (`exp_alerts: []`) |
| C3 hold | (only alerts with `for:` > 0) one test group, so the same input series, has a quiet eval at `t` and a firing eval at `t' > t` with `t' <= t + for`. The alert is quiet inside the hold and fires on those series once the hold ends |
| C4 route | `summary` and `description` annotations are non-empty, and every label set the alert can fire with reaches the receiver `intent.tsv` names for it, per `amtool`. The label sets are the rule's own labels, plus each firing `exp_labels` from its tests, which catches labels the expr adds, such as `notify="digest"` in `../alertstats`. The intended receiver must not be the root (default) receiver |
| C5 wiring | every rules file is listed in some tests file's `rule_files`, and every `rule_files` entry (globs allowed) exists |

C3 is a static check. It proves the tests contain a quiet-then-firing pair no further apart than the hold, and
promtool proves the pair passes. The quiet evals added here sit one evaluation interval before the first firing
eval, and that was measured with promtool. So each pair checks that the hold delays the alert, not just that the
condition was false earlier. Mutation tests below show that removing that one eval reopens C3.

`allow.tsv` rows are `alert<TAB>check<TAB>reason`. C5 rows name a file instead of an alert. The checker refuses
wildcards, regexes and `all`, an unknown check and reasons under 5 words, and exits 2. A row that matches no
finding is reported as stale and counts as open.

## Baseline (main 1544998) and how each gap was closed

`../logs/alertcov/01-baseline.log` was recorded with this checker against a separate checkout of
`1544998ee1c35eb5f985df7cada66d875389ab9a`: **open=171** (C1 0, C2 2, C3 21, C4 148, C5 0). Every gap:

| Gap (count) | Fix |
|---|---|
| C4, 148 alerts: every severity critical/warning alert reached Alertmanager's root receiver `bridge` only as the fallback. No route said they should page, so a missing or misspelt `severity` label would also have paged without anyone noticing | `../alerts/alertmanager.yml`: explicit route `severity=~"critical|warning"` -> new receiver `page` (same loopback webhook as `bridge`, so delivery is unchanged). The root receiver is now only reached by alerts with an unknown severity, and C4 flags any alert that lands there |
| C3, 14 alerts in `../alerts/postfiat.rules.yml` (PFTExporterDown, PFTNodeRPCDown, PFTNodeNotFull, PFTValidatorNotProposing, PFTNoPeers, PFTLowPeers, PFTValidatedLedgerOld, PFTValidatedLedgerStalled, PFTCompleteLedgersGap, PFTCloseTimeDrift, PFTHighLoadFactor, PFTDiskSpaceLow, PFTDiskSpaceCritical, PFTDiskWillFillIn24h) | `../alerts/gen_tests.py` now adds, to every held alert's firing case, a quiet eval one interval before the hold ends and a firing eval when it ends (`T_TRUE` for predict_linear's second sample). `../alerts/tests.yml` regenerated |
| C3 PFTFleetCheckStale | `../alerts/fleet.tests.yml`: quiet at 4h10m (fires 4h11m) |
| C3 PFTJobwatchStale | `../alerts/jobwatch.tests.yml`: quiet at 40m (fires 41m, asserted at 42m) |
| C3 + C2 PFTPrivescAuditFailing | `../alerts/privesc.tests.yml`: quiet at 9m and firing at 20m (sentry only) in the up=0 case, plus a new "audit healthy, never fires" case |
| C3 PFTCPUThrottled | `../alerts/resources.tests.yml`: quiet at 15m (fires 16m, asserted at 30m) |
| C3 PFTLedgerStreamStall | `../alerts/roundwatch.tests.yml`: quiet at 33m, firing at 34m |
| C3 PFTTextfileStale | `../alerts/rulecheck.tests.yml`: quiet at 4m, firing at 5m |
| C3 PFTSLOFastBurn | `../slo/tests.yml`: quiet at 2h6m, firing at 2h7m |
| C2 PFTAlertPipelineWatchdog | `allow.tsv`: expr is `vector(1)`, the dead-man heartbeat that fires on every evaluation by design, so no input can make it quiet. `../alerts/alertpath.tests.yml` asserts that it fires at 0s and at 6h |

Baseline count: C3 14 + 7 = 21 alerts (PFTPrivescAuditFailing counts once for C3 and once for C2), C2 2,
C4 148: 148 + 21 + 2 = 171.

The live Alertmanager is not changed by this task. The new `page` route reaches the hosts the next time the
operator deploys `alerts/` with `run-stack.sh` inside a maintenance window. Delivery stays the same, because
`page` and `bridge` use the same webhook.

## Tests

`tests/test_alertcov.py` (pytest, 48 tests):

- a synthetic repo (a held and an instant alert, one tests file, an Alertmanager config) that passes, and one failing variant per check: a missing firing eval (C1), a missing quiet eval (C2), quiet/firing too far apart or in different groups (C3), a missing annotation, routing to the root receiver, no intent, or an expr label routed wrong (C4), an orphan rules file and a missing `rule_files` entry (C5)
- allowlist rules: a suppressed finding, a stale row counted as open, and blanket/regex/`all`/unknown-check/short-reason/short rows refused
- exit codes 0/1/2, the TSV and Markdown reports, and duration parsing
- **mutation tests** on copies of real files (`alerts/tests.yml`, `alerts/fleet.tests.yml`, their rules files and
  `alerts/alertmanager.yml`). The unmutated copy is clean. Deleting PFTContainerRestarted's only firing eval
  reports exactly `C1 PFTContainerRestarted`. Deleting PFTContainerRestartLoop's only quiet eval reports exactly
  `C2`. Deleting the hold eval of PFTFleetCheckStale or PFTFleetDriftStale reports exactly `C3`. Deleting each of
  the 14 generated hold evals in `tests.yml` reports exactly `C3` for that alert
- two tests run the real pinned `amtool`: the repo config routes critical to `page`, digest to `digest`, the
  watchdog to `alertpath`, and unlabelled or info alerts to the root `bridge`, including a label value with quotes
  and a backslash. A synthetic config without the warning route reports exactly `C4` for the warning alert

## Results

| Log | What it shows |
|---|---|
| [`../logs/alertcov/01-baseline.log`](../logs/alertcov/01-baseline.log) | base `1544998`: raw open=171, then open=170 allowed=1 with the allowlist, exit 1 |
| [`../logs/alertcov/02-final.log`](../logs/alertcov/02-final.log) | fixed tree: open=0 allowed=1, per-alert table, `promtool test rules` SUCCESS for all 43 tests files, `amtool check-config` SUCCESS, pytest, ruff, shellcheck, pft-pubscan CLEAN |
| [`../logs/alertcov/03-fresh-clone.log`](../logs/alertcov/03-fresh-clone.log) | anonymous clone of the published commit: checkout, sha256 of key files, pytest, checker open=0, promtool tests |

## Evidence map (acceptance criteria and checks -> file:line / log:line)

Lines are as of the commit that adds this section. Logs are in `../logs/alertcov/`.

| Criterion / check | Code | Recorded result |
|---|---|---|
| C1 firing expectation | `check_alertcov.py:307` | baseline `01-baseline.log:199` C1=0; final `02-final.log:177`; per-alert column, e.g. `02-final.log:86` |
| C2 quiet expectation | `check_alertcov.py:310` | baseline C2=2 `01-baseline.log:199`; final 0 open + 1 allowed `02-final.log:176-178` |
| C3 for-hold quiet then firing, same group | `check_alertcov.py:311-330` | baseline C3=21 `01-baseline.log:199`; final C3=0 `02-final.log:177`, `held` e.g. `02-final.log:45`, `:86` |
| C4 amtool route to intended non-default receiver + summary/description | `check_alertcov.py:204-235` (one pinned `--network none` container), `:332-346`; intents `intent.tsv:3-6` | baseline C4=148 `01-baseline.log:199`; final C4=0 `02-final.log:177`; fix `../alerts/alertmanager.yml:30-32`, `:47-50` |
| C5 rules file loaded by a tests file whose rule_files exist | `check_alertcov.py:266-278` | C5=0 `01-baseline.log:199`, `02-final.log:177`; per-alert tests file in column C5 |
| per-alert TSV/Markdown, `open=N allowed=M`, exit 1 when open>0 | `check_alertcov.py:383-399`, `:412`, `:446-447` | table `02-final.log:18-174`; `open=0 allowed=1` `02-final.log:178`; baseline exit 1 `01-baseline.log:540` |
| allow rows alert/check/reason, no blankets, stale reported | `check_alertcov.py:238-256`, `:358`, `:441`; `allow.tsv:3` | `02-final.log:176`; pytest `tests/test_alertcov.py:230-253` |
| pytest fixtures, pass + fail per check | `tests/test_alertcov.py:129-221` | `02-final.log:337` (48 passed) |
| mutation tests on real tests files | `tests/test_alertcov.py:283-353` | `02-final.log:337` |
| baseline at 1544998 | `record.sh --root` | `01-baseline.log:1-27`, `:200` open=171 |
| every gap fixed or allowed with a reason | [Baseline table](#baseline-main-1544998-and-how-each-gap-was-closed) | `02-final.log:176-178` |
| `promtool test rules` for every tests file | `record.sh` `--full` | `02-final.log:184` (43 files, 3 dirs), 43 x SUCCESS `:186-322` |
| `amtool check-config` | `record.sh` `--full` | `02-final.log:324-325` |
| shellcheck, ruff (incl. pyflakes F rules), pubscan | `record.sh` `--full`, `ruff.toml` | `02-final.log:340-361` |
| fresh anonymous clone: clone, checkout, sha256, pytest, checker, promtool | `fresh-clone.sh` | `03-fresh-clone.log:3-18`, `:197`, `:203-344`, `:356`, `:385` |
