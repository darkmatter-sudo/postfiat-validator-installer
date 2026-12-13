# quiet-alerts part 2: script-based ntfy pushers (inventory)

Part 1 put the Prometheus -> Alertmanager -> bridge path under the policy in [README.md](README.md). This file lists
the scripts that still push to ntfy themselves, outside that path. Part 2 sends each of them through one helper,
`pft-push page|digest`.

Policy: the phone gets a push only for (1) NEEDS YOU decisions, (2) a node down or not full for more than 30 min,
(3) disk above 90 %, (4) the alert pipeline down for more than 1 h, (5) security-critical events. Everything else goes
into the one daily digest (`pft-digest`). A RESOLVED/RECOVERED push is sent only for an event whose page was sent.
A state that clears within its hold (at least 15 min) is never pushed.

Scan method: a read-only scan of `/usr/local/bin`, `/usr/local/sbin`, `/usr/local/lib`, `/opt`, `/etc/cron.d` and
`/etc/systemd/system` on both hosts, 2026-12-13T03:10Z, for files that mention ntfy. The installed copies were then
compared byte for byte with the repo sources (all identical). Call sites below are `file:line` at
1cb097d38e4bc087be8fd2855a9c40c793948791 (before migration).

## Direct senders (the code that talks to ntfy)

| Script (host) | Send code | Enabled on |
|---|---|---|
| `monitor/postfiat-monitor.sh` | `notify()` curl, L44-60 (send L54) | validator (timer) |
| `integrity/pft-integrity.sh` | inline curl in `--notify`, L328-353 (send L349) | validator, sentry (timer) |
| `alertpath/pft-alertpath.sh` | `ntfy()` curl, L295-308 (send L306-307) | sentry (pft-alertpath-check timer) |
| `watchdog/pft-watchdog.sh` | `send_ntfy()` curl, L191-207 (send L202-206) | sentry (timer) |
| `maint/pft-maint.sh` | `send_ntfy()` curl, L98-119 (send L114-118) | validator, sentry (start/end + tick timer) |
| `authwatch/pft-authwatch.sh` | `digest` curl, L265-266 | legacy digest timer disabled (part 1); pft-digest runs its `--dry-run` text |
| `valwatch/pft-valwatch.sh` | `digest` curl, L291-292 | same as authwatch |
| `upstreamwatch/pft-upstreamwatch.sh` | `digest` curl, L325-326 | same as authwatch |
| `digest/pft_digest.py` | `send()` urlopen, L221-234 | validator (07:00 UTC timer): the daily digest itself |

Not senders: `pft-alertstats`, `pft-dnsaudit` and `pft-keyescrow` only read or audit ntfy settings, and
`backup/pft-backup.sh` only mentions ntfy in a comment. The Alertmanager bridge (`alerts/ntfy_bridge.py`) is covered
by part 1. A notifier owned by the operator outside this repo is out of scope.

## Call sites and target class

| # | Call site | Event | Current | Target | Hold | Reason |
|---|---|---|---|---|---|---|
| 1 | postfiat-monitor.sh:122 | node UNHEALTHY (health check fails / not full) | push high, immediate | **page** | 30 min | policy 2: node down or not full > 30 min |
| 2 | postfiat-monitor.sh:132 | STILL UNHEALTHY reminder | push high every REMIND_MINUTES | digest | - | repeat of a page; one page per incident |
| 3 | postfiat-monitor.sh:108 | RECOVERED | push default after any failure | **resolve** (page only if #1 paged) | - | no RESOLVED without a page |
| 4 | pft-integrity.sh:349 (Priority high when FAIL, L347) | status -> FAIL | push high | **page** | 0 | policy 5: integrity FAIL; a tamper signal is not held |
| 5 | pft-integrity.sh:349 | status -> WARN | push default | digest | - | WARN = an unaccepted, explainable change; not an emergency |
| 6 | pft-integrity.sh:349 | status -> PASS ("back to baseline") | push default | **resolve** (only if #4 paged) | - | no RESOLVED without a page |
| 7 | pft-alertpath.sh:318 | pipeline STALE | push high on transition | **page** | 60 min | policy 4: alert pipeline down > 1 h |
| 8 | pft-alertpath.sh:319 | pipeline DEGRADED | push default | digest | - | partial fault, pipeline still delivers |
| 9 | pft-alertpath.sh:317 | RECOVERED | push low after any non-OK | **resolve** (only if #7 paged) | - | no RESOLVED without a page |
| 10 | pft-watchdog.sh:237 | validator STALE (no heartbeat) | push high | **page** | 30 min | policy 2: validator down > 30 min, seen from the second host |
| 11 | pft-watchdog.sh:237 | validator LAGGING | push default | digest | - | lagging but alive; the 30-min not-full page covers a real outage |
| 12 | pft-watchdog.sh:237 | BADSIG (forged/replayed heartbeat) | push high | **page** | 0 | policy 5: security-critical |
| 13 | pft-watchdog.sh:231 | still STALE/LAGGING after maint grace | push high/default | same as #10 / #11 | as #10 | same event, after a window |
| 14 | pft-watchdog.sh:243 | RECOVERED | push default, only if the incident was pushed | **resolve** | - | already page-matched; moves into the helper |
| 15 | pft-maint.sh:252 | maintenance window start | push default | digest | - | planned work never reaches the phone |
| 16 | pft-maint.sh:268 | maintenance window end | push default | digest | - | planned |
| 17 | pft-maint.sh:281 | window expired by TTL | push default | digest | - | planned; alerting is live again and pages on its own |
| 18 | pft-authwatch.sh:265 | legacy daily auth digest | push low | digest (spool) | - | folded into pft-digest |
| 19 | pft-valwatch.sh:291 | legacy daily valwatch digest | push low | digest (spool) | - | folded into pft-digest |
| 20 | pft-upstreamwatch.sh:325 | legacy daily upstream digest | push low | digest (spool) | - | folded into pft-digest |
| 21 | pft_digest.py:233 | the daily digest message | push low, 1/day | digest delivery through the helper | - | the one daily message; includes the spool |

### Found by the raw-ntfy lint (not in the host scan above)

The lint (`lint_raw_ntfy.py`, run on the repo at e6a5f89ccb45f27160260eb364fc655d7520f993) found two more send sites
in repo code that the installed-file scan could not see: one is an installer, the other is not installed on either
host.

| # | Call site | Event | Current | Target | Hold | Reason |
|---|---|---|---|---|---|---|
| 22 | install-monitor.sh:74 | "postfiat-monitor installed" test message | raw curl, once per install | `pft-push deliver` (low), once per install | - | an operator-run install confirms the topic works; the installer now also installs pft-push |
| 23 | pft-vlwatch.sh:181 | UNL list verdict change (FAIL/WARN/RECOVERED) | push high/default/low | digest | - | not one of the five page classes; an expired list that stops the node pages as "node not full" (#1) |

"resolve" means `pft-push page --resolve KEY`. It sends only if the page for KEY was sent, and otherwise does
nothing. A hold means `pft-push page --hold SEC --key KEY` sends only when KEY has stayed active for SEC across
calls; a clear inside the hold drops the event and spools nothing.
