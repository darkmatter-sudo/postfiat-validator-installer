# quiet-alerts: only real emergencies reach the phone, everything else goes to one daily digest

Operator policy (2026-12-12): ntfy pushes to the operator's phone ONLY for (1) NEEDS YOU decisions, (2) a node down
or not full for more than 30 min, (3) disk above 90 %, (4) the alert pipeline itself down for more than 1 h,
(5) security-critical events (CRITICAL vulns, unknown logins, integrity FAIL). Everything else goes into ONE daily
digest. No RESOLVED push for an alert that was never pushed; an alert that clears within 15 min is never pushed.

Work in progress on branch `quiet-alerts` (not yet on main, not yet deployed):

| Step | What | State |
|---|---|---|
| 1 | Prometheus rules: `page="yes"` label + holds/thresholds on the page set, new sentry rules, promtool firing + quiet cases | done (`logs/02-promtool.log`) |
| 2 | Alertmanager: default route -> digest, `page="yes"` -> bridge, inhibits for duplicate pages, amtool assertions; bridge drops non-page and resolved-without-firing (bridge part done in fc73868) | in progress |
| 3 | `pft-digest`: one timer, one daily message, replaces the three per-add-on digest timers; alertcov intent/routing | to do |
| 4 | Two-host rollout in a maintenance window, drill on a throwaway topic | to do |
| 5 | Docs, fresh-clone offline tests | to do |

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

## Tests

```
bash quiet-alerts/tests/run-promtool.sh            # check + test every rules file, page-set assertion, RED vs main
```

RED: the seven changed tests files are run against the rules at `94ec991` (main before this work) and must fail with
named failing evals; an unchanged tests file (budget) must pass there as a control. `logs/01-promtool-grader-bug.log`
is the first recorded run, kept as recorded: its RED stage was broken (temp dir not readable by the container user,
and an indented `rule_files` entry not parsed), so it printed "exit 1, 0 failing eval(s)". The grader now requires
failing evals and has the control; `logs/02-promtool.log` is the corrected run.
