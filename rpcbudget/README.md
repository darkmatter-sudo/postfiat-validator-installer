# rpcbudget/ — local RPC load budget for a Post Fiat node host

During the `txapi` audit (pft-ledger-stats) the own validator answered 48 of 240 `tx` calls with `"warning": "load"`
at only 5 req/s. This folder finds out why. It counts every RPC request that reaches `postfiatd` on the validator and
the sentry, reads the node's own resource-manager balance while doing so, and rebuilds that balance offline from the
captured requests. It then measures a per-method threshold ladder on the validator, sets a budget for each host and
fixes the caller that was over it.

Everything here is read-only towards `postfiatd`. Nothing is restarted or reconfigured, and every measurement ends
when its process stops.

| file | what |
|---|---|
| `capture.sh` | passive capture: `tcpdump` inside the node container's network namespace (eth0 + lo), ports 5005/6005/6006/50051 |
| `balance-sampler.sh` | every 10 s, reads `blacklist` (threshold 0) from inside the container (admin, never charged); keeps only private 127/8 and 172.16/12 entries. The published balance logs in `data/` carry the `local` part only (see Results) |
| `rpcbudget.py` | stdlib analyzer: pcap → requests (HTTP, WebSocket with unmasking, wss record counts, gRPC bytes) → per-source summary, balance model, reconciliation, what-if, ladder and budget tables |
| `ladder.py`, `ladder-run.sh` | threshold ladder (validator only): server_info, tx, account_tx limit 200 at 1/2/5/10/20 req/s, 60 s per step |
| `inventory.md` | step 1 caller inventory, both hosts: unit, schedule, file:line, transport, methods, requests per run, req/min |
| `fresh-clone.sh` | anonymous public clone at a pinned SHA, lint + tests, byte-identical offline replay of every committed output |
| `data/` | published request logs (one JSON line per request, no payloads), balance logs, summaries, ladder steps, tables |
| `logs/` | raw logs of every recorded run |
| `tests/` | unit tests (synthetic pcaps + real capture slices) |

## How postfiatd charges local callers (postfiatd v1.0.9, tag `32723c15e686a2088f2c83017a6ff909d93822cd`)

The running image is `agtipft/postfiatd:testnet-light-latest` (created 2026-10-10T19:35Z, `build_version` 1.0.9). The
v1.0.9 tag is the last commit before that build (2026-10-10T18:47Z). All line numbers below are at that tag.

* **Who is charged.** Callers that the port's `admin=` list covers are unlimited and never charged
  (`ServerHandler.cpp:729-731`, `Role.cpp:125-152`). Everyone else gets an inbound entry keyed by IP address only,
  with the port set to 0 (`Logic.h:119`), so all callers from one address share one balance. The node config has
  `[port_rpc_admin_local] port=5005 ip=0.0.0.0 admin=127.0.0.1`. Host processes reach the container through
  docker-proxy, so the node sees them as the Docker bridge gateway **172.18.0.1**, not 127.0.0.1. Every host-side caller
  is therefore a charged, non-admin client sharing one entry. Callers that use `docker exec … curl 127.0.0.1:5005` are
  admin and never charged.
* **Charges** (`Fees.cpp`): 20 for every RPC (`feeReferenceRPC` L34, default at `ServerHandler.cpp:885`), 400 for
  account_tx/account_lines/submit/subscribe/… (`feeMediumBurdenRPC` L36, e.g. `AccountTx.cpp:216`), 3000 for
  path finding, signing and gateway_balances (`feeHeavyBurdenRPC` L37), 100 for malformed requests and exceptions (L33, L35).
* **Thresholds** (`Tuning.h`): warn at 5000 (L31), drop at 25000 (L35), decay window 32 s (L40), and entries below
  1000 are not gossiped (L44). A warned request gets `"warning": "load"` (`ServerHandler.cpp:922-924`). At the drop
  threshold the client gets `slowDown` or is disconnected (`Logic.h:508-521`).
* **Decay** (`DecayingSample.h:79-96`): on every touch the balance loses `ceil(m/32)` per **whole** elapsed second, and
  `m_when` moves to now. The reported balance is `m/32`.
* **The clock ticks in seconds.** The resource manager uses `stopwatch()` = `beast::basic_seconds_clock` (`chrono.h:118-123`).
  Its thread wakes at each second boundary and stores the full-precision `steady_clock::now()`
  (`basic_seconds_clock.cpp:92-93`). Two ticks are therefore 1 s apart give or take the wake-up latency. When the gap is
  just under 1 s, `duration_cast<seconds>` truncates it to 0: no decay on that tick, and `m_when` still moves forward.
  An entry touched on every tick loses about half of its decay steps.
* **Warning feedback.** `Logic::warn()` (`Logic.h:484-500`) compares local + remote with 5000 and, when at or above it,
  **charges the entry `feeWarning` = 4000** (`Fees.cpp:43`), at most once per clock tick (`lastWarningTime`, L493-497).
  An entry that has crossed 5000 adds another 4000 on every second in which it is asked anything. So it **holds itself
  above the threshold for as long as its callers keep polling on most seconds**, even if their own requests cost only
  20 each.
* **Cross-host coupling.** Every 10 s the node gossips its inbound entries at or above 1000 to its cluster peers
  (`NetworkOPs.cpp:1013`, `:1151`; `Logic.h:270`). The peer adds them as the entry's *remote* balance
  (`Entry.h:74`). Both hosts see their own host callers as 172.18.0.1, so a cluster peer's entry for that address
  arrives as the *remote* part of the local one and counts towards the same warn threshold.

## Results

All runs 2026-12-14 UTC. Run 1 = before the fix, run 2 = after it. Every number below is in a committed file and is
re-computed from the committed request logs by `fresh-clone.sh`.

### Measurement method (step 2)

`capture.sh` runs `tcpdump` for 3900 s inside each node container's network namespace (`nsenter -n`), so it sees every
connection to 5005/6005/6006/50051 after docker-proxy and before postfiatd, with the address the node charges. It sends
nothing, changes nothing and ends with its timeout (`rc=124`, 0 packets dropped in all four runs). The pcaps hold request
bodies and are not published; `rpcbudget.py requests` turns each into a request log (one line per request: time, source,
port, method, charge, latency, warning/error, no payloads) plus the pcap's sha256 in the first line.
`balance-sampler.sh` reads the node's own balance for each entry every 10 s (admin `blacklist`, threshold 0, never
charged). The published balance logs keep the `local` part only. The model gives identical results with or without the
`remote` part in both runs (before the fix `local` alone is above 5000, after it `local + remote` stays below 5000).

| run | host | window (UTC) | capture log | request log | balance log |
|---|---|---|---|---|---|
| 1 | validator | 19:13:20-20:18:19 | `logs/01-capture-validator.log` | `data/validator-run1.requests.jsonl` | `data/validator-run1.balance.log` (351 reads) |
| 1 | sentry | 19:13:23-20:18:21 | `logs/01-capture-sentry.log` | `data/sentry-run1.requests.jsonl` | not published |
| 2 | validator | 20:33:03-21:38:02 | `logs/06-capture2-validator.log` | `data/validator-run2.requests.jsonl` | `data/validator-run2.balance.log` (350 reads) |
| 2 | sentry | 20:33:05-21:38:05 | `logs/06-capture2-sentry.log` | `data/sentry-run2.requests.jsonl` | not published |

Run 2 was first started at 20:22:59 and stopped by hand at 20:31 (my measurement units ran scripts from a user-owned
directory, which the host's privilege audit flags; relaunched from a root-owned copy). Its partial logs are kept as
`logs/06-capture2-*-stopped.log`, `data/validator-run2-stopped.balance.log` and `logs/08-ladder-stopped.log`; they are
not used in any table.

### Reconciliation with the inventory (step 2, tolerance 5 %)

The inventory (`inventory.md`) predicts requests per minute per charged entry. HTTP requests are counted exactly; wss
traffic (valwatch, roundwatch) is TLS and counted as client records only (`parse.wss_records_c2s*` in the summaries,
~13/min of ping/subscription records, no charged RPC rate).

| host / entry | run | inventory req/min | measured req/min | diff |
|---|---|---|---|---|
| validator 172.18.0.1 (charged) | 1 | 93.1 = histarchive 88.1 (its own `requests=` counter, 5285/h) + exporter 4 + heartbeat 1 | 93.4 (server_info 73.6, ledger 19.8) | +0.4 % |
| validator 172.18.0.1 (charged) | 2 | 60.7 = histarchive 55.7 (counter 3339 in 60 min after the fix) + exporter 4 + heartbeat 1 | 60.8 (server_info 41.0, ledger 19.9) | +0.3 % |
| validator 127.0.0.1 (docker exec, admin) | 1 | 18.7 = 12.7 timers + 6 sampler | 18.2 | -2.8 % |
| sentry 127.0.0.1 (docker exec, admin) | 1 | 21.6 = 12.6 timers + 3 validator divergence + 6 sampler | 20.9 | -3.2 % |
| sentry 127.0.0.1 (docker exec, admin) | 2 | 21.6 | 20.8 | -3.5 % |

Validator 127.0.0.1 in run 2 is 27.6/min: the ladder's state watcher adds 12/min while the ladder runs (20:33-21:22),
and the per-minute counts drop to ~17 after it and to ~12 after the sampler ends (`per_minute` in
`data/validator-run2.summary.json`). The sentry has **no charged RPC caller**: all of its callers use `docker exec`
(admin) and none of 5005/6005/6006/50051 is published on the host.

The balance model (`model_balance`, decay + seconds clock + feeWarning) against the node's own reads:
run 1 338/350 reads within 15 % (mean abs error 445 on a mean of 7785), run 2 340/349 within 15 % (mean abs error 2.0 on
a mean of 27.7).

### Threshold ladder (step 3, validator only)

`ladder-run.sh` runs `ladder.py` in a throwaway container on the node's Docker network, so the ladder gets its own entry
(172.18.0.3) and never charges the host callers' entry. 60 s per step, 135 s gap, a watcher reads `server_state` and
`load_factor` every 5 s, abort on the first slowDown, disconnect or loss of `full`. Log `logs/08-ladder.log`, raw
per-request steps `data/ladder/`, table `data/ladder-table.md`:

| step | method | target req/s | sent | achieved req/s | warned | first warned # | model warned | model first # | slowDown | disconnect | other errors | p50 ms | p95 ms | end |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 01 | server_info | 1 | 60 | 1.00 | 0 | - | 0 | - | 0 | 0 | 0 | 4.823 | 24.362 | done |
| 02 | server_info | 2 | 120 | 2.00 | 0 | - | 0 | - | 0 | 0 | 0 | 3.697 | 25.956 | done |
| 03 | server_info | 5 | 300 | 5.00 | 0 | - | 0 | - | 0 | 0 | 0 | 3.643 | 17.439 | done |
| 04 | server_info | 10 | 600 | 10.00 | 0 | - | 0 | - | 0 | 0 | 0 | 4.923 | 40.9 | done |
| 05 | server_info | 20 | 1200 | 20.00 | 0 | - | 0 | - | 0 | 0 | 0 | 4.547 | 29.118 | done |
| 06 | tx | 1 | 60 | 1.00 | 0 | - | 0 | - | 0 | 0 | 0 | 5.349 | 26.758 | done |
| 07 | tx | 2 | 120 | 2.00 | 0 | - | 0 | - | 0 | 0 | 0 | 3.828 | 12.961 | done |
| 08 | tx | 5 | 300 | 5.00 | 0 | - | 0 | - | 0 | 0 | 0 | 4.628 | 24.569 | done |
| 09 | tx | 10 | 600 | 10.00 | 0 | - | 0 | - | 0 | 0 | 0 | 4.103 | 12.513 | done |
| 10 | tx | 20 | 1200 | 20.00 | 0 | - | 0 | - | 0 | 0 | 0 | 5.227 | 21.238 | done |
| 11 | account_tx | 1 | 60 | 1.00 | 0 | - | 0 | - | 0 | 0 | 0 | 22.594 | 152.254 | done |
| 12 | account_tx | 2 | 120 | 2.00 | 0 | - | 0 | - | 0 | 0 | 0 | 17.236 | 30.923 | done |
| 13 | account_tx | 5 | 300 | 5.00 | 0 | - | 0 | - | 0 | 0 | 0 | 20.876 | 73.82 | done |
| 14 | account_tx | 10 | 600 | 10.00 | 0 | - | 0 | - | 0 | 0 | 0 | 21.46 | 57.322 | done |
| 15 | account_tx | 20 | 1200 | 20.00 | 37 | 493 | 36 | 496 | 0 | 0 | 0 | 13.888 | 32.952 | done |

No step aborted: 0 slowDown, 0 disconnects, 0 other errors, `server_state=full` and `load_factor=1` at every watcher read
(`data/ladder/watcher.log`), postfiatd not restarted, the sentry not touched. The only warnings are account_tx at
20 req/s (8000 units/s): 37 from request 493 on (24.6 s); the model predicts 36 from request 496.

### Budgets (step 4)

The charged entry is shared by **all** host callers of a node (172.18.0.1), so the budget is per host, for all of them
together:

* **sustained charge <= 100 units/s** (e.g. 5 server_info/s, or 0.25 account_tx/s), and
* **local balance <= 1000** (below `minimumGossipBalance`, so it is never exported to the cluster peer).

Margins: at 20 units/s, spread over the minute, the measured balance is ~1.4x the charge rate (27.7 at 20.3 units/s),
so 100 units/s sits near 140, 7x below the 1000 limit and 35x below the 5000 warning. The ladder's own entry took
400 units/s (20 req/s server_info or tx) and 4000 units/s for 60 s (10 req/s account_tx) without a warning; the first
warning came at 8000 units/s. The limit that matters is not the average: **once the entry is above 5000, every second
with a request adds 4000** (feeWarning), so a caller that polls on most seconds keeps it warned at any rate (run 1:
31 units/s, local mean 7786). What pushed the entry over 5000 the first time is not in the captures (it was already
warned when run 1 started); histarchive catch-up after downtime (up to 4 req/s = 80 units/s) stays inside the budget.

`data/budget-table.md` (`rpcbudget.py budget`, inputs in `data/budget-inputs.txt`):

| run | entry | charged requests/min | busy-second share | charge units/s (budget <= 100) | warned / requests | local balance mean / max (budget <= 1000) | source of balance | verdict |
|---|---|---|---|---|---|---|---|---|
| validator-run1-before-fix | 172.18.0.1 | 93.4 | 0.985 | 31.1 | 3813 / 6072 | 7786.3 / 8892 | measured (351 reads) | OVER |
| validator-run2-after-fix | 172.18.0.1 | 60.8 | 0.487 | 20.3 | 0 / 3954 | 27.7 / 31 | measured (350 reads) | WITHIN |
| sentry-run1-before-fix | 172.18.0.1 | 0.0 | 0.000 | 0.0 | 0 / 0 | 0 / 0 | model (no charged requests) | WITHIN |
| sentry-run2-after-fix | 172.18.0.1 | 0.0 | 0.000 | 0.0 | 0 / 0 | 0 / 0 | model (no charged requests) | WITHIN |

### Fix (step 4)

The caller over its share was the `pft-histarchive` follower: when caught up it asked `server_info` every 1 s
(`histarchive/histarchive.py:1908` default `--poll 1.0`, loop L600-609), about 69 of the 93 charged requests per minute,
on 98.5 % of all clock seconds. Commit `e51e8a0f9bdac8bbbd8a5d1bcf6b915d029d3549` sets `--poll 3` in
`histarchive/systemd/pft-histarchive.service:14-17`. It was deployed with `apply-fix.sh` through the installer's fleet
sync (backup, gate on `full`, integrity baseline accept) at 20:19-20:22: `logs/04-fix.log`. That log has two false
`CHECK FAIL node-full-*` lines from a bug in my checker (`cmd | grep -q` under `pipefail`: SIGPIPE on the writer); the
fleet's own PRE/GATE lines in the same log show `server_state=full`. The checker was fixed and the read-only re-check
`logs/05-fix-verify.log` ends `fails=0`.

Result (run 2 vs run 1, validator 172.18.0.1): 93.4 -> 60.8 req/min, busy seconds 98.5 % -> 48.7 %, warned responses
3813 -> **0**, local balance mean 7786 -> **27.7** (max 31). Every archived ledger is still fetched (ledger 19.8 -> 19.9/min).

**Monitoring:** not added. After the fix the entry runs at 20 % of the budget and 3 % of the gossip limit with no
warnings, so the data shows no remaining risk that a new alert would cover. Re-run `capture.sh` + `balance-sampler.sh` and
`rpcbudget.py budget` after adding any new host-side RPC caller.

### Reproduce offline

```
./fresh-clone.sh <commit>   # anonymous clone, shellcheck + ruff + unit tests, byte-identical replay of every output
python3 -I rpcbudget.py summarize data/validator-run2.requests.jsonl --label validator-run2-after-fix \
  --samples data/validator-run2.balance.log
python3 -B -m unittest discover -s tests
```

