# quiet-alerts: only real emergencies reach the phone, everything else goes to one daily digest

Operator policy (2026-12-12): ntfy pushes to the operator's phone ONLY for (1) NEEDS YOU decisions, (2) a node down
or not full for more than 30 min, (3) disk above 90 %, (4) the alert pipeline itself down for more than 1 h,
(5) security-critical events (CRITICAL vulns, unknown logins, integrity FAIL). Everything else goes into ONE daily
digest. No RESOLVED push for an alert that was never pushed; an alert that clears within 15 min is never pushed.

Deployed on both hosts 2026-12-12 (`logs/08-rollout.log`). Operating procedure: [below](#operating-procedure).

| Step | What | State |
|---|---|---|
| 1 | Prometheus rules: `page="yes"` label + holds/thresholds on the page set, new sentry rules, promtool firing + quiet cases | done (`logs/02-promtool.log`) |
| 2 | Alertmanager: `page="yes"` -> bridge, everything else -> digest (silent), inhibits for duplicate pages; alertcov intent + amtool assertions; bridge drops non-page and resolved-without-firing (`PAGE_ONLY=1` default in run-stack.sh) | done (`logs/03`-`06`) |
| 3 | `pft-digest` (`../digest`): one timer (07:00 UTC), one low daily message, replaces the three per-add-on digest timers (their installs now refuse to re-enable them without `LEGACY_DIGEST=1`) | done (`logs/07-digest.log`) |
| 4 | Two-host rollout in one maintenance window (`drill/rollout.sh`), drill + forced digest on a throwaway topic | done (`logs/08-rollout.log`) |
| 5 | Operating procedure (below), shellcheck + ruff, fresh-clone offline test run (`drill/fresh-clone.sh`) | done (`logs/09-fresh-clone.log`) |

## Page set (step 1)

`page-set.txt` lists every alertname that can carry `page="yes"`; `tests/run-promtool.sh` asserts the rules files
match it exactly.

| Alert | File | Policy item | Hold / threshold |
|---|---|---|---|
| PFTNodeRPCDown | alerts/postfiat.rules.yml | 2 | for 30m (was 1m) |
| PFTNodeNotFull | alerts/postfiat.rules.yml | 2 | for 30m (was 5m) |
| PFTValidatedLedgerStalled | alerts/postfiat.rules.yml | 2 | for 30m (was 1m) |
| PFTNodeNotFullAny (new) | alerts/statewatch.rules.yml | 2 | any statewatch node (incl. the sentry) not full, or server_info unreadable, for 30m |
| PFTDiskSpaceCritical | alerts/postfiat.rules.yml | 3 | < 10 % free (was 5 %), for 15m (was 5m) |
| PFTHostDiskAbove90 (new) | alerts/dockerdisk.rules.yml | 3 | DockerRootDir filesystem > 90 % used on any host, for 15m |
| PFTExporterDown | alerts/postfiat.rules.yml | 4 | for 1h (was 2m) |
| PFTAuthUnknownKeyLogin | alerts/authwatch.rules.yml | 5 | unchanged `for: 0`: the expr is a 15-min event window, a hold would stop it ever firing |
| PFTVulnHighCriticalPersistent | alerts/vulnscan.rules.yml | 5 | 48h; only the critical-USN branch carries `page="yes"`, high-only stays digest |
| PFTFwauditExposure | alerts/fwaudit.rules.yml | 5 | FAIL findings carry `page="yes"`; `reason="audit-error"` does not; for 15m (was 5m) |
| PFTAptrustUntrusted | alerts/aptrust.rules.yml | 5 | for 15m (was 5m) |

Every other alert keeps its rule unchanged and will reach only the digest once step 2 routes the default to it.
Integrity FAIL is pushed by `pft-integrity --notify` itself (not a Prometheus rule).

## Routing (step 2)

`alerts/alertmanager.yml`: `PFTAlertPipelineWatchdog` -> `alertpath` (loopback sink); `page="yes"` -> `page` (the
bridge; group_wait 0s, repeat 24h, send_resolved); `notify="digest"` and every `severity` critical/warning/info ->
`digest` (no integrations); anything else -> `fallback` (no integrations; alertcov C4 flags any alert that lands
there). The bridge itself also refuses non-page alerts (`PAGE_ONLY=1`) and a RESOLVED whose FIRING it never sent.

New inhibits (one outage = one page):
- `PFTNodeRPCDown|PFTNodeNotFull|PFTValidatedLedgerStalled` (validator exporter) inhibit `PFTNodeNotFullAny{container="postfiatd"}`;
- `PFTDiskSpaceCritical` inhibits `PFTHostDiskAbove90{host="validator"}`.

## Tests

```
bash quiet-alerts/tests/run-promtool.sh            # check + test every rules file, page-set assertion, RED vs main
bash quiet-alerts/tests/test-am-inhibit.sh         # throwaway Alertmanager: inhibit cases (AM_CFG=FILE for RED)
(cd alerts && python3 -B -m unittest -v test_ntfy_bridge && python3 -B mutate_bridge.py)   # bridge + 15 mutants
bash alertcov/record.sh LABEL --full               # every alert's firing labels routed by real amtool vs intent.tsv
TMPDIR=$HOME/.cache bash digest/tests/record.sh  # pft-digest: ruff, shellcheck, unit tests, mutants, legacy guards + RED
```

| Log | What |
|---|---|
| `logs/01-promtool-grader-bug.log` | first step-1 run, RED stage broken (see below) |
| `logs/02-promtool.log` | step 1: 43 rules + 43 tests files PASS, page set = page-set.txt, RED 7/7 + control |
| `logs/03-am-inhibit.log` | step 2: inhibit cases PASS on this config |
| `logs/04-am-inhibit-red.log` | the same cases against main's alertmanager.yml: the two new inhibits FAIL there |
| `logs/05-bridge.log` | bridge 15 unit tests OK, 15/15 mutants caught |
| `logs/06-alertcov.log` | alertcov --full: C1-C5 open 0, real-amtool routing, pytest, ruff, shellcheck |
| `logs/07-digest.log` | step 3: pft-digest unit tests + mutants, legacy digest guards (and RED against main's install scripts), fleet manifest tests |
| `logs/08-rollout.log` | step 4: two-host rollout + drill, 54 checks ok, 0 failed |
| `logs/09-fresh-clone.log` | step 5: anonymous clone of the pin, every offline suite above, shellcheck + ruff, read-only live state |

RED: the seven changed tests files are run against the rules at `94ec991` (main before this work) and must fail with
named failing evals; an unchanged tests file (budget) must pass there as a control. `logs/01-promtool-grader-bug.log`
is the first recorded run, kept as recorded: its RED stage was broken (temp dir not readable by the container user,
and an indented `rule_files` entry not parsed), so it printed "exit 1, 0 failing eval(s)". The grader now requires
failing evals and has the control; `logs/02-promtool.log` is the corrected run.

## Operating procedure

What reaches the phone, and from where:

| Source | Pushes | Where it is set |
|---|---|---|
| Prometheus alert with `page="yes"` (page set above) | FIRING, then RESOLVED; a reminder every 24 h while it still fires | `alerts/*.rules.yml`, `alerts/alertmanager.yml` route `page` |
| Any other Prometheus alert | nothing; counted in the daily digest | route `digest` (no integrations) |
| `pft-digest` | one low message, 07:00 UTC | `../digest` |
| Script-side pushers (`pft-integrity --notify`, watchdog, `pft-maint` notices) and agent NEEDS YOU messages | unchanged by this folder | their own add-ons |

Check where an alert would go (offline, same image as `../alertcov`):

```
AM="prom/alertmanager:v0.35.0@sha256:e638797febd034838eca8b98cdbd46f951e9bf7f178777aa8669167406a9946c"
docker run --rm --network none --entrypoint amtool -v "$PWD/alerts:/w:ro" "$AM" \
  config routes test --config.file=/w/alertmanager.yml alertname=PFTNodeNotFull page=yes severity=critical   # -> page
#   alertname=PFTJobFailed severity=warning -> digest;  an alert with neither label -> fallback (alertcov C4 flags it)
```

Add an alert to the page set (only for one of the five policy items):
1. Give the rule `page: "yes"` (or set it in the expression with `label_replace` for one branch only) and a hold of
   at least 15 min (30 min for node state, 1 h for the pipeline itself).
2. Add the name to `page-set.txt`, a firing and a quiet promtool case with `page: "yes"` in `exp_labels`, and an
   `alertcov/intent.tsv` row with receiver `page`.
3. Run the tests below; all must pass, and `tests/run-promtool.sh` fails if `page-set.txt` and the rules differ.
4. Deploy in a `pft-maint` window: fast-forward the live checkout, `sudo docker kill -s HUP pft-prometheus`, read
   `reloadConfigSuccess`; `pft-integrity accept` for anything the change installed.

Remove an alert from the page set: drop the label, the `page-set.txt` line and the intent row; same tests and deploy.

Daily digest: `sudo pft-digest send --dry-run` previews today's message. A quiet day still sends one line, so no
digest by about 07:10 UTC means the digest is broken (its failed run shows up as `PFTJobFailed`, digest-only, and in
`pft-jobwatch`). An `UNAVAILABLE` line names the part that could not be read.

Drills never use the operator topic: `drill/rollout.sh` moves the bridge to a throwaway topic, fires a page alert
(`PFTQuietDrillPage`), a digest-only alert and resolved-only cases, forces one digest with a scratch `STATE_DIR`,
then restores the real target and reads the operator topics back (`DRY=1` runs every gate against the current live
config without changing it). For planned maintenance that is not under test, keep using an Alertmanager silence;
with this policy only page-set alerts could push anyway.

Roll back (one `pft-maint` window): check out the previous `alerts/` files in the live checkout, HUP Prometheus,
`sudo docker restart` the Alertmanager container (its single-file bind mount keeps the old inode after a checkout),
re-create the bridge with `PAGE_ONLY=0 bash alerts/run-stack.sh bridge`, `sudo digest/install.sh --uninstall`, and
re-enable the old digest timers with `LEGACY_DIGEST=1` on their installs; then `pft-integrity accept` on each host.
