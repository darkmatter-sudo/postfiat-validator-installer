# roundwatch evidence map (task_04e3)

Code pin: `7e060ae9417d956f27925c08238c8727d22d4851`. The commit that adds this folder changes only
`roundwatch/logs/`. Every log is a raw recorded run (redacted: home dir, user name, public IPs, ntfy topics);
`pft-pubscan files roundwatch/logs` reports CLEAN, 0 findings.

| log | runner (at the pin) | result |
|---|---|---|
| `01-live-install.log` | `drill/install-run.sh` MODE=live, sentry first, then validator | 1 FAIL gate, attributed below |
| `02-alert-drill.log` | `drill/alert-drill.sh` (synthetic streams, second instances, throwaway stack + topic) | PASS 24/24 |
| `03-metrics-2h.log` | `START=<16:13:42Z> drill/metrics-run.sh` (120 min, 16:18:48Z-18:18:48Z) | PASS |
| `04-fresh-clone.log` | `drill/fresh-clone.sh 7e060ae...` | PASS |
| `05-final-state.log` | `05-final-state.sh` (read-only transcript) | PASS |

History, found -> fixed: the first metrics run started its window at the moment the install runner started
(16:06:34Z). That window included the validator collector's own install at 16:13:33Z, where one scrape showed
`up 0` while `maintenance 1` was set, so the "min up 1" check failed. The window now starts when the install
finished (log 01 lines 198-199, 16:13:42Z), and run 03 above is that run. No code changed.

Log 01 FAIL gate (lines 371-373): one message reached an operator topic during the rollout. It was
`PFTNodeBriefFullExit` for container postfiatd at 16:17:50Z (log 05: firing in the 10 min before 16:20Z). That is a statewatch rule: the server_state exit
counter rose while every sample said full. It is not a roundwatch alert. Log 05 also shows it firing before
13:05Z today, before roundwatch existed. Statewatch counted 10 such exits per node over 7 days. Roundwatch saw at most 3.01 s
without a new ledger between 16:10Z and 16:20Z. See log 05, section "attribution". postfiatd was not touched:
log 01 lines 358-359 match log 05.

## Card step -> file:line / log:line

| card item | where |
|---|---|
| S1 ledger-stream collector, public WS only | `roundwatch/roundwatch.py:285-386` (Daemon); `wsclient.py:20-31` loopback-only check_url; `pft-roundwatch.sh:24` default `wss://127.0.0.1:6005/`, `:58` refuses 5005/6006/50051 |
| S1 <= 1 request/s per host | `roundwatch.py:63` `MIN_GAP_S = 1.0`, `:310-314` send pacing; one subscribe per connection: log 01 section 6 (line 249 ff.) |
| S1 15-s bounded writer, monotonic counters, reconnect/gap | `roundwatch.py:56-61` (fixed buckets, `WRITE_S = 15.0`), `:141-166` on_ledger (monotonic interval, duplicates, gap reasons stream_skip/reconnect/restart), `:261` atomic_write, state.json restart safety (`:11`, `:95-98`) |
| S1 sandboxed unit | `systemd/pft-roundwatch@.service:15-40` (ProtectSystem=strict, NoNewPrivileges, IPAddressAllow=localhost, SystemCallFilter, CapabilityBoundingSet) |
| S1 idempotent install/uninstall | `install.sh:2-15`; log 01 lines 133-137 and 170-174 (second runs: "unchanged", "already running, files unchanged") |
| S2 rules + REPORT.md thresholds | `alerts/roundwatch.rules.yml:4-15` (REPORT.md 7755810 numbers), `:19-33` PFTRoundSlow (digest), `:35-44` PFTLedgerStreamStall (page), `:46-55` PFTRoundwatchDown (page); README `roundwatch/README.md:70-90` |
| S2 promtool fire/baseline/restart/maintenance/resolve | `alerts/roundwatch.tests.yml:7` baseline, `:120` fire+resolve, `:248` < 100 rounds, `:352` maintenance, `:456` restart, `:578` stall, `:695` stall maint, `:802` down, `:916` stale, `:1016` down maint; log 04 lines 86-96 (generated == committed, check SUCCESS 3 rules, test SUCCESS) |
| S3 recorded-stream fixtures + named mutants | `tests/fixtures/stream-sentry-200.ndjson`, `tests/test_roundwatch.py:146-163`; log 04 lines 53-84 (baseline 44 passed, M01-M30 CAUGHT with killing test, `RESULT: PASS - mutants caught 30/30`) |
| S3 ruff + shellcheck | log 04 lines 98-104 |
| S4 pinned, sentry first, fleet + baselines | log 01 line 1 (HEAD = pin), section 2 lines 87-99 (fleet + aptrust sync), section 3 line 103 (sentry) before section 4 line 147 (validator); section 8 (schedaudit accept, integrity accept, fleet skew rc 0, aptrust 0 WARN) |
| S4 integrity + privesc PASS both | log 01 lines 330-336; log 02 lines 219-224; log 05 |
| S4 >= 2 h real metrics vs baseline | log 03 lines 5-15 (REPORT.md L24-29, L39-42, HTTP 200), 20-40 (coverage: >= 90 % scrapes, min up 1, textfile age, max gap), 41-79 (counters: 0 stalls/reconnects/duplicates/resets/gaps), 85-107 (quantiles vs baseline), 124 RESULT PASS |
| S5 drill per rule, throwaway topic | log 02 lines 130-132 (fired + resolved per rule), 179-190 (throwaway topic FIRING/RESOLVED), 203 teardown clean |
| S5 zero operator-topic messages | log 02 line 226 |
| S5 postfiatd IDs + StartedAt unchanged | log 02 line 208; log 01 lines 358-359; log 05 (cmp vs log 01) |
| V installed vs clone sha256 both hosts | log 04 lines 8-45 (validator 6/6, sentry 4/4 equal); log 01 section 5 (installed == HEAD, 10/10) |

Measured (log 03, 120 min): validator p50/p95/p99 3.059/3.579/3.988 s vs baseline 3.011/3.529/3.907; sentry
3.060/3.484/3.933 vs 3.014/3.514/3.888. All six are within the width of their baseline bucket. Slow rounds
(>= 4.5 s): validator 7 of 2378 (0.295 %), baseline 0.070 %; sentry 1 of 2383 (0.042 %), baseline 0.056 %.
No roundwatch alert was pending or firing in the window.
