# ci/ - the repo's CI gate

`.github/workflows/ci.yml` runs on every push and pull request and fails when a change breaks a shell script, a
Prometheus/Alertmanager rule or an offline test suite, before the change reaches a validator or sentry. Every job
calls `ci/run-local.sh`, so a workstation runs exactly what CI runs.

| Job | Runner | What it checks |
|---|---|---|
| `shellcheck` | ubuntu-24.04 | shellcheck 0.8.0 (pinned image) `-S warning -x -P SCRIPTDIR` on every tracked shell script |
| `rules` | ubuntu-24.04 | `promtool check rules` on every `*.rules.yml`, `promtool test rules` on every tests file (from its own folder), `promtool check config --syntax-only alerts/prometheus.yml`, `amtool check-config alerts/alertmanager.yml` |
| `uninstcheck` | ubuntu-22.04 | `python3 -I uninstcheck/check_uninst.py --quiet`: fails when any host installer's uninstall/rollback leaves an artefact neither removed, disabled nor documented (`open` > 0), see [`../uninstcheck`](../uninstcheck/README.md) |
| `list` | ubuntu-24.04 | builds the pytest matrix from `ci/list-suites.sh pytest-json` and prints the exclusions |
| `pytest (DIR)` | ubuntu-22.04 | one job per folder: pytest, plus the folder's script-style suites (`python3 -u FILE`), offline |

## Files

| File | Purpose |
|---|---|
| `run-local.sh` | the one entry point: `shell`, `rules`, `uninst`, `pytest [DIR...]`, `all`; prints `CHECK ok/FAIL` lines and `RESULT: fails=N checks=M`, exit 0 only if fails=0 |
| `list-suites.sh` | inventory from `git ls-files` (tracked files only): `shell`, `rules`, `rulefiles`, `pytest`, `pytest-json`, `scripts`, `excluded`; refuses an exclusion without a reason or with an untracked path (exit 2) |
| `exclude.tsv` | `KIND<TAB>PATH<TAB>REASON`: suites that cannot run offline as an unprivileged user (root, Docker, a live node, an external checkout) |
| `script-suites.tsv` | test files that run their own suite (`python3 -u FILE`, as their README says) and are not pytest-collectable |
| `requirements.txt` | `pytest==9.1.1`, `PyYAML==6.0.2`: the only non-stdlib imports of the suites |
| `apt-packages.txt` | `age`: needed by histarchive's suite, not on the GitHub image; the workflow installs it with bounded fetches (30 s per connection, 3 retries, step timeout 8 min) because one stalled mirror fetch hung `apt-get update` until the 20-min job timeout (run 51095366205, cancelled) |
| `fresh-clone.sh` | `ci/fresh-clone.sh PIN`: anonymous clone at PIN, the 22 findings re-derived, `run-local.sh all`, and every red/green below; ends `CLONE_RESULT fails=N`. Only its own `CHECK` lines start at column 0; quoted tool output (including the intended `CHECK FAIL` lines of each red half) is prefixed `    \| ` |
| `logs/` | the recorded fresh-clone run on the validator host |

## Run it locally

```bash
python3 -m pip install --user -r ci/requirements.txt     # once; plus: sudo apt-get install age
ci/run-local.sh all                                     # all four jobs; RESULT: fails=0 ... and exit 0 = green
ci/run-local.sh pytest peertls                          # one folder (any folder, also an excluded one)
```

Needs Docker (shellcheck, promtool and amtool run from images pinned by digest, `--network none`) and sudo: each
pytest folder runs in a private network namespace that holds only an up loopback (`sudo unshare -n`, then back to the
calling user with `setpriv`), so a suite that reaches for the network fails here. `CI_OFFLINE=0` skips the namespace
(no sudo). Suites execute stub binaries from their temp dirs; hardened hosts mount `/tmp` `noexec` (the validator
and sentry do), so base temp and `TMPDIR` live under `CI_TMPDIR` (default `~/.cache`).

## Pins

| What | Pin |
|---|---|
| shellcheck | `koalaman/shellcheck:v0.8.0@sha256:4c4427336d2b4bdb054a1e97396fa2e9ca0c329a1f43f831b99bcaae4ac24fcd` (= Ubuntu 22.04's apt shellcheck, the version every folder README was linted with) |
| promtool | `prom/prometheus:v3.16.0@sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06` (the live stack's image, same pin as `../alertcov`) |
| amtool | `prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c` |
| actions/checkout | `3d3c42e5aac5ba805825da76410c181273ba90b1` (v7.0.1) |
| actions/setup-python | `6d4fd22b20465ccc0f7354476588e8df7c9ca0e0` (v7.1.0), Python 3.10 = the hosts' python3 |

## The 22 shellcheck findings

Base `ade5d63`, shellcheck 0.8.0 `-S warning` without `-x` on all tracked scripts: 22 findings, all `SC2034 VAR appears
unused` in `journalcap/pft-journalcap.sh`. Each variable is set there and used in a library the script sources
(`. "$HERE/journalcap_apply.sh"` at L107 and `. "$HERE/journalcap_archive.sh"` at L109, each with a
`# shellcheck source=` directive). The gate follows those directives (`-x -P SCRIPTDIR`, which is how the folder READMEs
lint), and then shellcheck finds 0 in every tracked script. There is no `disable` comment and no excluded script. The
recorded fresh-clone log re-derives the 22 findings and the 0.

| # | `pft-journalcap.sh` line | Variable | First use in the sourced library |
|---|---|---|---|
| 1 | L68 | `NODE_NAMESPACE` | `journalcap/journalcap_apply.sh:41` |
| 2 | L69 | `SYSTEM_MAX_USE` | `journalcap/journalcap_apply.sh:64` |
| 3 | L70 | `NODE_MAX_USE` | `journalcap/journalcap_apply.sh:69` |
| 4 | L71 | `PEER_NODE_CAP` | `journalcap/journalcap_apply.sh:122` |
| 5 | L72 | `NODE_PORT` | `journalcap/journalcap_apply.sh:89` |
| 6 | L74 | `PEER_NODE_DIR` | `journalcap/journalcap_apply.sh:103` |
| 7 | L75 | `PEER_SYS_DIR` | `journalcap/journalcap_archive.sh:70` |
| 8 | L76 | `ARCHIVE_DIR` | `journalcap/journalcap_apply.sh:272` |
| 9 | L77 | `KEEP_DAYS_LOCAL` | `journalcap/journalcap_archive.sh:69` |
| 10 | L78 | `KEEP_DAYS_PEER` | `journalcap/journalcap_archive.sh:71` |
| 11 | L79 | `ARCHIVE_CAP_LOCAL` | `journalcap/journalcap_apply.sh:363` |
| 12 | L80 | `ARCHIVE_CAP_PEER` | `journalcap/journalcap_archive.sh:71` |
| 13 | L84 | `PEER_ADDR` | `journalcap/journalcap_apply.sh:159` |
| 14 | L85 | `SELF_ADDR` | `journalcap/journalcap_apply.sh:160` |
| 15 | L86 | `BRIDGES` | `journalcap/journalcap_apply.sh:218` |
| 16 | L87 | `LOGSHIP_SRC` | `journalcap/journalcap_apply.sh:222` |
| 17 | L88 | `SYSTEMCTL` | `journalcap/journalcap_apply.sh:278` |
| 18 | L89 | `JOURNALCTL` | `journalcap/journalcap_apply.sh:282` |
| 19 | L90 | `UFW` | `journalcap/journalcap_apply.sh:150` |
| 20 | L91 | `ZSTD` | `journalcap/journalcap_archive.sh:35` |
| 21 | L92 | `JREMOTE` | `journalcap/journalcap_archive.sh:89` |
| 22 | L98 | `PURGE_DATA` | `journalcap/journalcap_apply.sh:340` |

## Folders that were not green

The first runner probe (`75f1e37` = base + the draft gate, run
[51035045776](https://github.com/darkmatter-sudo/postfiat-validator-installer/actions/runs/51035045776)) failed in 14
pytest folders, and a local run on the validator host failed in two more (`peertls`, `uninstfix`). The card names four:
`feewatch`, `sysattr`, `uninstfix` and `peertls`. All 16 are listed below. "Red/green" points to the section of the
fresh-clone log that reproduces the failure and the fix.

| Folder | Symptom | Cause | Resolution | Red/green |
|---|---|---|---|---|
| `feewatch` | pytest rc 2, `AttributeError: 'NoneType'` at collection | script-style suite: reads `sys.argv[1]` at import and runs under `__main__` (feewatch/README "Tests", run in the folder: `feewatch/tests/test_report_feewatch.py` as a script) | run as documented, `python3 -u FILE` via `script-suites.tsv` (`65fbb9c`); no test changed | log 5a |
| `sysattr` | same as feewatch | same as feewatch (sysattr/README, run in the folder: `sysattr/tests/test_sysattr.py` as a script) | same as feewatch (`65fbb9c`) | log 5a |
| `uninstfix` | local only: stub binaries `Permission denied` | the suites execute stubs from their temp dirs, and the hosts mount `/tmp` `noexec`; green on the runner | base temp + `TMPDIR` under `CI_TMPDIR` (default `~/.cache`) (`d1a8f14`) | log 5b |
| `peertls` | local only: same as uninstfix (`REFUSED` with no maint window = the stub never ran) | same as uninstfix | same as uninstfix (`d1a8f14`) | log 5b |
| `backupwatch`, `kernwatch`, `schedaudit`, `statewatch`, `jobwatch` (part), `rebuild` (part) | pytest rc 5 (no tests) or rc 3 (`SystemExit`) | script-style suites, as each README documents | `script-suites.tsv` (`65fbb9c`) | runner + log 3 |
| `jobwatch` | `FAIL period: ...` cases on ubuntu-24.04 | it parses `systemd-analyze` output from systemd 249 (the hosts' 22.04) | pytest matrix on ubuntu-22.04 (`f2af512`) | runner |
| `histarchive` | `age-keygen` not found | its suite needs `age`, which the GitHub image lacks | `ci/apt-packages.txt` (`f2af512`) | runner |
| `roundwatch` | `test_promtool_tests_file_is_generated_from_current_rules` failed | the PFTLedgerStreamStall for-hold cases (33m/34m) had been added to `alerts/roundwatch.tests.yml` by hand, not by the generator | generator emits them (`2f399a0`) | log 4 |
| `docdrift` | `test_this_repository_is_clean`: open=8 | the checker missed pft-push's `case` dispatch inside `main()`, which counted as 6 of the 8 | parser fix + a new test that is red on the base parser; 4 `allow.tsv` rows, each with a file:line reason (2 pass-through flags, an escaped-pipe table cell, a deliberate quote of a non-existent command) (`8044691`) | log 4 |
| `runbookcheck` | `test_real_repo_is_clean`: open=12 (R4 2, R5 10) | alerts added after runbookcheck (dockerdisk, journalcap, limitwatch, quiet-alerts' PFTHostDiskAbove90/PFTNodeNotFullAny) had no runnable command in their README alert entry, or no entry | each entry now carries its first command, checked against the tool's real subcommands (`47d182e`) | log 4 |
| `dockerdisk` | intermittent `test_pull_copies_a_valid_file_and_refuses_a_bad_one` failure | the test rendered the expected textfile twice; `query_duration_seconds` is measured wall time (0.001 vs 0.000 on a busy host) | render once and compare with that (`5e59c81`); timing-dependent, so it has no deterministic red | runner + log 3 |
| `rebuild` | `every fleet add-on has a step` | journalcap, limitwatch, metamon and ntfyaudit were added to `fleet/manifest.tsv` after the last rebuild drill | four `stack.list` steps + exceptions, proven by a full LXD rebuild drill (`f9ff959`, `rebuild/logs/56-*`: PASS, every step rc 0, diff open 1 = the unitguard drop-in of a cross-host pull unit) + one `exceptions.list` row (`2024d10`), offline re-diff of that run's saved manifests open 0 (`rebuild/logs/57-rediff-965c.log`) | log 4 |
| `healthcheck`, `upstream-rollback` | need root, Docker or an external guide checkout | not offline suites | excluded (below) | - |

## Exclusions (`exclude.tsv`)

Only suites that need root, Docker, a live node or an external checkout are excluded. Each row's reason is in the file:

| Kind | Path | Why |
|---|---|---|
| pytest | `healthcheck` | runs on a script that `sudo healthcheck/check-guide.sh` extracts from a postfiatorg.github.io clone (root + external checkout) |
| pytest | `upstream-rollback` | runs the guide's blocks against a docker shim that renders through the real `docker compose config` (external guide + Docker) |

No shell script or rule file is excluded.

## Proof (red/green)

| What | Run | Result |
|---|---|---|
| green: final CI commit `6e246bc` pushed to `main` (fast-forward from `ade5d63`) | [51102538744](https://github.com/darkmatter-sudo/postfiat-validator-installer/actions/runs/51102538744) | all 55 jobs success |
| red: throwaway [PR #1](https://github.com/darkmatter-sudo/postfiat-validator-installer/pull/1) (`ci-red-demo` `774da10`, closed unmerged, branch kept) | [51102601423](https://github.com/darkmatter-sudo/postfiat-validator-installer/actions/runs/51102601423) | `shellcheck` failed on the injected `alertpath/install.sh:19` (SC1073/SC1020/SC1072, error); `rules` failed on the injected `alerts/alertpath.tests.yml` expectation (`severity: page`, rule says `none`); other 53 jobs success |
| fresh clone on the validator host at `6e246bc` | `logs/01-fresh-clone.log` | `CLONE_RESULT fails=0` |

