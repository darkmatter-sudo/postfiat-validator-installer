# runbookcheck: does every alert's runbook link lead to usable diagnosis steps?

Every one of the 157 alerts in this repo carries a `runbook_url` annotation, and the operator's phone shows it with
the page. `promtool` and `../alertcov` prove that the alerts fire and route correctly, but nothing proved that the
link opens a section that exists, talks about that alert, and tells a paged operator what to run.
`check_runbook.py` checks that for every alert.

It is read-only and offline. It reads the rules files and Markdown files tracked in the checkout (`git ls-files`).
It never fetches a URL, contacts a host, a live Prometheus/Alertmanager or the network, and writes nothing except
the optional `--tsv` / `--md` reports.

| File | Purpose |
|---|---|
| `check_runbook.py` | the checker (text, `--rows`, `--json`, `--tsv FILE`, `--md FILE`; exit 0 open=0, 1 open>0, 2 usage/config error) |
| `allow.tsv` | reviewed exceptions: one alert, one rule and a specific reason per row (no wildcards); empty, none needed |
| `tests/test_runbook.py` | pytest: pass/fail per rule, GitHub slug and code-fence edge cases, allowlist, CLI, the real repo, one real-README mutation |
| `record.sh` | recorder for the published logs (`--root` audits another checkout, `--full` adds pytest, ruff, shellcheck, pubscan) |
| `fresh-clone.sh` | anonymous HTTPS clone of a commit under `~/.cache` (not the noexec `/tmp`), checkout, sha256 of key files, then `record.sh --full` |
| `ruff.toml`, `.gitignore` | lint settings (E, F = pyflakes, W, I, B, UP) and ignored scratch files |

Requirements: Python 3.10+, PyYAML, git. The recorder also uses pytest, ruff, shellcheck and jq.

## Usage

```bash
python3 -I runbookcheck/check_runbook.py                   # whole repo, runbookcheck/allow.tsv applied
python3 -I runbookcheck/check_runbook.py --no-allow        # every raw finding
python3 -I runbookcheck/check_runbook.py --rows            # plus the per-alert table (TSV) on stdout
python3 -I runbookcheck/check_runbook.py --tsv report.tsv --md report.md
python3 -I runbookcheck/check_runbook.py --json | jq .summary
python3 -I runbookcheck/check_runbook.py --root ../other-checkout
bash runbookcheck/record.sh 02-final --full                # recorded run, as in ../logs/runbookcheck/
```

Text output: one `OPEN` (or `ALLOW`) line per finding with the rule, the alert's `rules-file:line`, the alert and
the detail (for R3 the nearest existing slugs, for R4/R5 the section and entry lines). Stale allow rows print as
`OPEN  stale-allow`. Then a `SUMMARY` line (alerts, unique URLs, runbook files, alerts passing all rules, open
findings per rule) and `open=N allowed=M`.

## Rules

Alerts come from every tracked `*.yml`/`*.yaml` file with `groups:` and `alert:` rules (`logs/` and `fixtures/` are
skipped). Each alert gets one row. A rule is only evaluated when the rule before it passed; otherwise the row shows
`-`, so one broken link is one finding, not five.

| Rule | Passes when |
|---|---|
| R1 present | the alert has a non-empty `runbook_url` annotation |
| R2 path | the URL is `https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/main/<file>.md` or `.../tree/main/<dir>` (GitHub renders `<dir>/README.md`), and that Markdown file is tracked in this checkout |
| R3 anchor | the URL has a `#fragment` and it equals the GitHub slug of a heading in that file, or an explicit `<a id="...">` / `<a name="...">` anchor. Slugs follow GitHub: rendered heading text (inline code, links, `*`/`**` emphasis and HTML removed), lower-cased, everything except letters, digits, `_`, `-` and spaces dropped, spaces to `-`; repeated headings get `-1`, `-2`, ... Headings and anchors inside code fences don't count; setext headings do |
| R4 names | the section the anchor opens (down to the next heading of the same or a higher level) names the alert exactly: whole word, case-sensitive, so `PFTFooLate` does not count for `PFTFoo` |
| R5 command | an entry of that section that names the alert contains a runnable command. An entry is the alert's table row, list item (with its continuation lines) or paragraph, or its own sub-heading section, plus a code fence directly after the paragraph or list item. A command is a `code span` (it may wrap across lines) or a fenced line whose first word, after an optional `sudo` or `$`, is a known diagnosis command (`COMMANDS` in the checker: systemctl, journalctl, docker, curl, jq, grep, chronyc, ...), a `pft-*` tool or a `*.sh`/`*.py` script, followed by at least one argument. So `pft-foo` alone, `up == 0` or `server_state` don't count, and a command in another alert's row doesn't count either |

`allow.tsv` rows are `alert<TAB>rule<TAB>reason`. The checker refuses wildcards, unknown rules and reasons
shorter than 20 characters (exit 2). A row that matches no finding is reported as stale and counts as open. The
file has no rows: every finding below was repaired, none allowed.

## Baseline (main 271552f) and how each finding was repaired

`../logs/runbookcheck/01-baseline.log` was recorded with this checker against a separate checkout of
`271552ff53484285cbb1343cc8bb042a5694a5d5`: **open=130** (R1 0, R2 0, R3 18, R4 17, R5 95); 27 of 157 alerts
passed every rule. Each repair adds alert-specific diagnosis steps. Every command was checked against the add-on's
own usage text, argparse, systemd units or install script, then a second independent pass re-checked each one
against the code (root-only paths get `sudo`, read-only forms where a tool has one, side effects named where it
doesn't, e.g. `collect --stdout` updates the collector's own state like a timer run). `../docdrift` stays clean
(open=0) on the repaired tree. Alert rules files and URLs are unchanged except where noted.

| Runbook file | Findings | Repair |
|---|---|---|
| `../resources/README.md` | R3 x10 | heading `## Alerts (`…`resources.rules.yml`)` (slug `alerts-alertsresourcesrulesyml`) renamed to `## Alerts`, so `#alerts` resolves; rules file named on the next line; new "first check" column, e.g. `sudo pft-resources collect --container postfiatd --stdout`, `docker inspect ... OOMKilled` |
| `../statewatch/README.md` | R3 x7 | same heading fix (`alerts-alertsstatewatchrulesyml` -> `alerts`) and a "first check" column, e.g. `sudo pft-statewatch collect --container NAME --stdout` |
| `../apparmor/README.md` | R3 x1 | no `#alert` target existed: `### Alert` heading added above the PFTAppArmorDrift paragraph, which now names `sudo pft-apparmor audit` and the `docker inspect` profile check |
| `../valwatch/README.md` | R4 x7 | the `#runbook` bullets used short names (`ValidatorLow`, `QuorumMarginLow`, ...); now full alert names with one command each, e.g. `sudo pft-valwatch report --container NAME --json` |
| `../internals/README.md` | R4 x6 | same short-name problem in `#runbook`; full names and a command per alert, e.g. `sudo pft-internals collect --container NAME --stdout \| grep load_job_peak_ms` |
| `../divergence/README.md` | R4 x2 | PFTLedgerDiverged entry added to `#states` (`sudo pft-divergence --json --no-textfile --no-state`, read-only), PFTDivergenceCheckStale entry added to `#install` (`systemctl status pft-divergence.timer pft-divergence.service`) |
| `../alertpath/README.md` | R4 x1 | PFTAlertPipelineWatchdog entry added to `#states` (`sudo pft-alertpath status`; `check` is not used for diagnosis because it acts like a timer run) |
| `../upstreamwatch/README.md` | R4 x1, R5 x6 | PFTUpstreamFeedLagging entry inside `#bounded-heal`; a command per alert in `#alerts`, e.g. `sudo pft-upstreamwatch report` |
| `../alerts/README.md` | R5 x7 | a `**Check:**` line under each per-alert heading that had none: the `server_info` fields the alert depends on, `../peers/pft-peers.py --read-config`, `df -h` / `docker system df` |
| 29 more READMEs (findings each): `../sshcrypto` 6, `../backupwatch` 5, `../upgradewatch` 5, `../vulnscan` 5, `../feewatch` 4, `../histarchive` 4, `../jobwatch` 4, `../keyescrow` 4, `../privesc` 4, `../timesync` 4, `../authwatch` 3, `../fleet` 3, `../kernwatch` 3, `../memtrend` 3, `../roundwatch` 3, `../valkeys` 3, `../aptrust` 2, `../backfill` 2, `../kmod` 2, `../rulecheck` 2, `../schedaudit` 2, `../seccomp` 2, `../budget` 1, `../cluster` 1, `../dnsaudit` 1, `../fwaudit` 1, `../logship` 1, `../mounts` 1, `../peerwatch` 1 | R5 x82 | the alert tables/lists described when an alert fires but not what to run. Each alert now has its own "first check" cell or list entry, e.g. `sudo pft-sshcrypto audit \| grep -E 'MISMATCH\|RESULT'`, `sudo pft-vulnscan scan --no-fetch --json`, `sudo pft-histarchive gaps`, `sudo chronyc -N sources`, `systemctl list-units --failed 'pft-*' 'postfiat*'`. The timesync and seccomp prose that named several alerts in one sentence became one entry per alert |

Total: R3 10 + 7 + 1 = 18, R4 7 + 6 + 2 + 1 + 1 = 17, R5 6 + 7 + 82 = 95; 130.

Found along the way and fixed: the PFTInternalsNodeStoreSlow, PFTInternalsCacheCollapse and PFTInternalsJobPeak
`description` annotations in `../alerts/internals.rules.yml` told the operator to run `sudo pft-resources audit`,
which does not exist (`pft-resources` has `collect` and `version`). They now say
`sudo pft-resources collect --container {{ $labels.container }} --stdout`; `../alerts/internals.tests.yml` expects
the new text and `promtool test rules` passes (`02-final.log`). This is a repository change only: the hosts pick it
up the next time the operator deploys `alerts/`.

## Tests

`tests/test_runbook.py` (pytest):

- an all-layer control (one alert, one README) that passes R1-R5, and failing variants per rule: missing/blank URL
  (R1); foreign host, wrong branch, missing file, non-Markdown, untracked file, missing tree dir (R2); no fragment,
  wrong fragment, an anchor that only exists inside a code fence (R3); a section that doesn't name the alert, a
  longer or lower-case name (R4); a row without a command, a command only in another alert's row, a fence after an
  unrelated paragraph, a command only inside a YAML example fence (R5)
- passing edge cases: `tree/` URLs, `<a id>` anchors, a fence right after the alert's paragraph, a heading-named
  section, list-item continuation lines, a code span wrapped across lines
- slug cases (backticks, punctuation, links, emphasis, underscores, non-ASCII, duplicates `-1`/`-2`), headings in
  backtick and tilde fences, setext headings, and the command classifier
- allowlist: a suppressed finding, a stale row counted as open, wildcard / unknown rule / short reason refused
- CLI exit codes 0/1/2 and the TSV and Markdown reports
- the real repository (a copy of every tracked file) is clean, and a **one-line mutation of a real README**
  (`### PFTNoPeers` -> `### PFTNoPeer` in `alerts/README.md`) reports exactly one finding, `R3 PFTNoPeers`, and the
  restored copy is clean again

## Results

| Log | What it shows |
|---|---|
| [`../logs/runbookcheck/01-baseline.log`](../logs/runbookcheck/01-baseline.log) | base `271552f`: open=130, per-alert table, exit 1 |
| [`../logs/runbookcheck/02-final.log`](../logs/runbookcheck/02-final.log) | repaired tree: open=0 allowed=0, per-alert table, promtool for the changed internals rules, docdrift, pytest, ruff, shellcheck, pft-pubscan |
| [`../logs/runbookcheck/03-fresh-clone.log`](../logs/runbookcheck/03-fresh-clone.log) | anonymous clone of the published commit: checkout, sha256 of key files, the same checks |
