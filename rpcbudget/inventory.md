# rpcbudget — inventory of local postfiatd RPC callers (read-only, 2026-12-14)

Method: read-only. Sources: `systemctl list-timers/list-units`, `systemctl cat`, `grep -n` on installed files,
`docker ps/inspect/port`, `ps -eo args`, /etc/cron.d, crontabs, env files (variable names only). No RPC sent.
Scripts on the sentry are byte-identical (sha256) to the validator copies for every script listed below
(pft-retention exists only on the validator), so the line numbers apply to both hosts.

Transports:
- **loopback-http-5005** — host process → 127.0.0.1:5005 → docker-proxy (validator only; 5005/6005/6006/50051 are published on 127.0.0.1)
- **loopback-ws-6005** — host process → wss://127.0.0.1:6005 → docker-proxy (validator)
- **netns-ws-6005** — `nsenter -n` into the container's network namespace, wss://127.0.0.1:6005 (no docker-proxy, no docker exec)
- **container-ip-ws-6005** — wss to the container's bridge IP (sentry; nothing published on the host)
- **docker-exec-admin** — `docker exec <ctr> curl ... http://127.0.0.1:5005/` inside the container (admin)
- **ssh+docker-exec-admin** — validator runs `ssh relay "sudo -n docker exec postfiatd-sentry curl ... 127.0.0.1:5005"` (load lands on the sentry)

Ledger close rate used below: ~19.75 ledgers/min (measured: pft-histarchive follower archived 1185 ledgers/h, 17:55→18:55Z).

## Callers

| host | unit | schedule | call site(s) (path:line) | transport | RPC methods | requests per run | steady req/min |
|---|---|---|---|---|---|---|---|
| validator | pft-exporter.service (scraped by pft-prometheus job `postfiat`, 127.0.0.1:9877) | daemon; 1 RPC per scrape, scrape_interval 15s (alerts/prometheus.yml:3,56-58) | /opt/pft-exporter/pft_exporter.py:27-29 (fetch_info), called :112 (render) | loopback-http-5005 | server_info | 1 per scrape | 4 |
| validator | pft-histarchive.service (follower) | daemon; `--rate 4` (min gap 0.25 s), `--poll 1.0` s default (histarchive.py:1908) | /usr/local/lib/pft-histarchive/histarchive.py:223-227 (Rpc.call urlopen); server_info :522 (start), :602 (poll when caught up), :657 (after failed ledger); ledger :626-635 | loopback-http-5005 (`--rpc http://127.0.0.1:5005/` in unit ExecStart) | server_info, ledger (transactions+expand+binary) | per new ledger: 1 ledger + ~T/1.25s server_info polls (T = close interval) | ~88 measured (own counter: requests 2562486→2567771 = 5285/h); ≈ 19.75 ledger + ≈ 68 server_info |
| validator | pft-heartbeat.timer | OnUnitActiveSec=60 | /usr/local/bin/pft-heartbeat:63-64 (curl "$RPC_URL"; RPC_URL from /etc/pft-watchdog/heartbeat.conf = loopback 5005) | loopback-http-5005 | server_info | 1 | 1 |
| validator | pft-valwatch@postfiatd.service | daemon; persistent wss; server_info every QUORUM_EVERY=20 ledgers (valwatch.py:37) | /usr/local/lib/pft-valwatch/valwatch.py:73 (connect), :262 server_info, :263 subscribe, :288 periodic server_info; host resolved by /usr/local/bin/pft-valwatch:110-131 (`docker port` → 127.0.0.1:6005) | loopback-ws-6005 | subscribe (validations, ledger), server_info | 2 per (re)connect + 1 per 20 ledgers | ~1 (19.75/20) |
| validator | pft-roundwatch@postfiatd.service | daemon; one subscription, reconnect only on stall/error | /usr/local/bin/pft-roundwatch:62-64 (nsenter -n); /usr/local/lib/pft-roundwatch/wsclient.py:38 (connect); /usr/local/lib/pft-roundwatch/roundwatch.py:315 (subscribe) | netns-ws-6005 | subscribe (ledger) | 1 per (re)connect | ~0 |
| validator | pft-statewatch@postfiatd.timer | OnCalendar *:*:15 (1/min) | /usr/local/bin/pft-statewatch:84-85 | docker-exec-admin | server_info | 1 | 1 |
| validator | pft-feewatch@postfiatd.timer | OnCalendar *:*:25 (1/min) | /usr/local/bin/pft-feewatch:68-69 (rpc); calls :121 fee, :123 server_info | docker-exec-admin | fee, server_info | 2 (1 if fee fails) | 2 |
| validator | pft-peerwatch@postfiatd.timer | OnCalendar *:*:25 (1/min) | /usr/local/bin/pft-peerwatch:61-62 (rpc); calls :83 peers, :85 server_info | docker-exec-admin | peers, server_info | 2 (1 if peers fails) | 2 |
| validator | pft-internals@postfiatd.timer | OnCalendar *:*:40 (1/min) | /usr/local/bin/pft-internals:63-64 (rpc); calls :89 get_counts, :91 server_info {counters:true} | docker-exec-admin | get_counts, server_info(counters) | 2 (1 if get_counts fails) | 2 |
| validator | pft-selfheal@postfiatd.timer | OnCalendar *:*:40 (1/min) | /usr/local/bin/pft-selfheal:95-96 (rpc_obs), called :201 (only if container running) | docker-exec-admin | server_info | 1 (+1 remote REF_URL, not local) | 1 |
| validator | pft-upgradewatch@postfiatd.timer | OnCalendar *:0/5:25 (every 5 min) | /usr/local/bin/pft-upgradewatch:83-84 (rpc), bodies :71-72, loop :147-148 | docker-exec-admin | server_info, feature, peers, ledger_entry (amendments, validated) | 4 (loop stops at first failure) | 0.8 |
| validator | pft-backfill.timer (`status --textfile`) | OnCalendar *:0/5 | /usr/local/bin/pft-backfill:69 (rpc); call :87 (collect) | docker-exec-admin | server_info | 1 | 0.2 |
| validator | pft-cluster.timer (`audit --textfile`) | OnCalendar *:0/5 | /usr/local/bin/pft-cluster:127 (rpc); :129 server_field; calls :193 server_info, :197 peers (audit_checks) | docker-exec-admin | server_info, peers | 2 | 0.4 |
| validator | pft-divergence.timer | OnUnitActiveSec=60s | /usr/local/bin/pft-divergence:110-111 (docker source); calls :175 server_info (loop :174), :201 ledger via compare :235 (tip) and :236 (deep); re-query loop :210-216 only on mismatch | docker-exec-admin (source `validator=docker:postfiatd`) | server_info, ledger | 3 (+retries BACKOFF "2 5 10", +re-queries ≤ CONFIRM=2 per index on mismatch) | 3 |
| validator → **sentry load** | pft-divergence.timer (same run) | OnUnitActiveSec=60s | /usr/local/bin/pft-divergence:112-114 (source `sentry=ssh:relay:postfiatd-sentry`) | ssh+docker-exec-admin | server_info, ledger | 3 | 3 (counted on sentry) |
| validator | pft-retention-sample.timer (`sample`) | OnUnitActiveSec=10min | /usr/local/bin/pft-retention:51-54 (rpc via `dx curl` = docker exec, RPC=http://127.0.0.1:5005/ inside container); :57 server_info; call :96 (take_sample) | docker-exec-admin | server_info | 1 | 0.1 |
| validator | postfiat-monitor.timer → postfiat-health | OnUnitActiveSec=5min | /usr/local/bin/postfiat-monitor:30,55 (runs HEALTH_CMD); /usr/local/bin/postfiat-health:56 | docker-exec-admin | server_info (+1 to public RPC :65, not local) | 1 | 0.2 |
| validator | pft-backup.timer | OnCalendar 03:17 daily | /usr/local/sbin/pft-backup.sh:141-143 | docker-exec-admin | server_info | 1 | ~0.0007 |
| sentry | pft-valwatch@postfiatd-sentry.service | daemon; as validator | valwatch.py:73/:262/:263/:288; resolve /usr/local/bin/pft-valwatch:110-131 (no 127.0.0.1 publication → `docker inspect` bridge IP on pft-sentry-net; WS_HOST empty) | container-ip-ws-6005 | subscribe (validations, ledger), server_info | 2 per (re)connect + 1 per 20 ledgers | ~1 |
| sentry | pft-roundwatch@postfiatd-sentry.service | daemon | /usr/local/bin/pft-roundwatch:62-64; wsclient.py:38; roundwatch.py:315 | netns-ws-6005 | subscribe (ledger) | 1 per (re)connect | ~0 |
| sentry | pft-statewatch@postfiatd-sentry.timer | *:*:15 (1/min) | /usr/local/bin/pft-statewatch:84-85 | docker-exec-admin | server_info | 1 | 1 |
| sentry | pft-feewatch@postfiatd-sentry.timer | *:*:25 (1/min) | /usr/local/bin/pft-feewatch:68-69; :121, :123 | docker-exec-admin | fee, server_info | 2 | 2 |
| sentry | pft-peerwatch@postfiatd-sentry.timer | *:*:25 (1/min) | /usr/local/bin/pft-peerwatch:61-62; :83, :85 | docker-exec-admin | peers, server_info | 2 | 2 |
| sentry | pft-internals@postfiatd-sentry.timer | *:*:40 (1/min) | /usr/local/bin/pft-internals:63-64; :89, :91 | docker-exec-admin | get_counts, server_info(counters) | 2 | 2 |
| sentry | pft-selfheal@postfiatd-sentry.timer | *:*:40 (1/min) | /usr/local/bin/pft-selfheal:95-96; :201 | docker-exec-admin | server_info | 1 | 1 |
| sentry | pft-upgradewatch@postfiatd-sentry.timer | *:0/5:25 | /usr/local/bin/pft-upgradewatch:83-84; :147-148 | docker-exec-admin | server_info, feature, peers, ledger_entry | 4 | 0.8 |
| sentry | pft-backfill.timer | *:0/5 | /usr/local/bin/pft-backfill:69; :87 | docker-exec-admin | server_info | 1 | 0.2 |
| sentry | pft-cluster.timer | *:0/5 | /usr/local/bin/pft-cluster:127; :193, :197 | docker-exec-admin | server_info, peers | 2 | 0.4 |
| sentry | pft-divergence.timer | OnUnitActiveSec=60s | /usr/local/bin/pft-divergence:110-111; :175, :235-236 (SOURCES `sentry=docker:postfiatd-sentry public=http:<public>`) | docker-exec-admin | server_info, ledger | 3 (+retries/re-queries) | 3 |
| sentry | postfiat-healthcheck.timer | OnCalendar *:0/5 | /usr/local/bin/postfiat-healthcheck:13-14 | docker-exec-admin | server_info | 1 | 0.2 |

### Measurement (task_da65 itself, not part of the steady-state budget)

| host | unit | schedule | call site | transport | methods | req/run | req/min |
|---|---|---|---|---|---|---|---|
| validator | pft-rpcbudget-bal1.service | daemon, 3600 s, every 10 s | rpcbudget/balance-sampler.sh:19 (loop :17, sleep :27) | docker-exec-admin | blacklist {threshold:0} | 1 per 10 s | 6 |
| validator | pft-rpcbudget-cap1.service | daemon, 3900 s | rpcbudget/capture.sh:17 (tcpdump filter ports 5005/6005/6006/50051) | passive capture | none | 0 | 0 |
| sentry | pft-rpcbudget-bal1.service | daemon, 3600 s, every 10 s | rpcbudget/balance-sampler.sh (root-owned copy):19 (sleep :27) | docker-exec-admin | blacklist | 1 per 10 s | 6 |
| sentry | pft-rpcbudget-cap1.service | daemon, 3900 s | rpcbudget/capture.sh (root-owned copy) | passive capture | none | 0 | 0 |

### Checked and found NOT to call the local node in their scheduled path

- All `*-pull*` units on the validator (statewatch/feewatch/peerwatch/internals/selfheal/upgradewatch/valwatch/roundwatch/resources/budget/dockerdisk/rollbackgc/authwatch/jobwatch/kernwatch/schedaudit/cluster/backfill/apparmor/aptrust/mounts/seccomp/sshcrypto/privesc/imagescan/vulnscan/upstreamwatch/fwaudit/peertls/rulecheck/keyescrow/backupwatch/timesync-pull): only `$PULL_SSH cat -- <remote .prom>` (or `test -f && cat`, keyescrow/backupwatch/histarchive `serve`) — no RPC.
- pft-histarchive-periodic: `gaps` queries FILL_RPC only while a gap is open, and FILL_RPC points at the public foundation endpoint (/usr/local/bin/pft-histarchive:119, histarchive.py:1559) → 0 local.
- pft-valwatch-textfile@: offline report from files. pft-maint-tick: flag housekeeping only (rpc() at pft-maint:160 is used by restart paths :330-347). pft-egress-reapply@: iptables drift check; server_info (pft-egress:79-85) only in watch_deadman/apply/check. pft-timesync metrics: chrony only (server_state() :339-343 used by apply gate). pft-fleet skew: node_ok (:165-168) only in gate/sync. pft-rollbackgc collect: metrics only (server_state() pft_rollbackgc.py:369-388 used by retire). pft-mounts/kmod/apparmor/seccomp/fwaudit `audit`: RPC helpers are only in apply/rollback/learn/health-gate paths. pft-selfheal/pft-upgradewatch/postfiat-health remote reference calls go to the public RPC, not local.
- Sentry pft-watchdog: only PUBLIC_RPC (pft-watchdog:46,117) — no local call. pft-alertpath check: no RPC.
- pft-exporter is NOT present on the sentry; no Prometheus there. pft-alert-bridge: only ntfy. Prometheus scrapes only 9877/9090/9093 (exporter is the RPC caller, Prometheus is not).
- No caller of 6006 (ws admin) or 50051 (gRPC) found on either host.
- Cron: no /etc/cron.d entry or root/user crontab calls the local RPC on either host.

RPC-related env variable names (values not reproduced): validator /etc/pft-watchdog/heartbeat.conf RPC_URL; /etc/pft-histarchive.env FILL_RPC (RPC_URL unset → default); /etc/pft-valwatch.env WS_HOST, WS_PORT; /etc/pft-roundwatch.env URL; /etc/pft-divergence/divergence.env SOURCES; /etc/pft-selfheal.env REF_URL, RPC_TIMEOUT, RPC_FAILS; /etc/pft-internals.env RPC_TIMEOUT, MAX_RPC_METHODS; /etc/pft-peerwatch.env RPC_TIMEOUT; CONTAINER in pft-backfill/internals/peerwatch/selfheal/dockerdisk env; pft-exporter.service PFT_RPC_URL unset (default http://127.0.0.1:5005). Sentry: same set minus heartbeat.conf/histarchive, plus /etc/default/postfiat-healthcheck CONTAINER.

## Totals per host per transport (steady-state req/min, measurement excluded)

**Validator (postfiatd)**
- loopback-http-5005 (via docker-proxy): **~93** = histarchive follower ~88 + exporter 4 + heartbeat 1
- loopback-ws-6005 (via docker-proxy): **~1** (valwatch server_info) + 1 long-lived subscription
- netns-ws-6005: **~0** (roundwatch; 1 long-lived subscription)
- docker-exec-admin: **~12.7** = statewatch 1 + feewatch 2 + peerwatch 2 + internals 2 + selfheal 1 + upgradewatch 0.8 + backfill 0.2 + cluster 0.4 + divergence 3 + retention 0.1 + postfiat-monitor 0.2 (+ backup ~0.0007)
- grpc-50051 / ws-admin-6006: 0
- **Total ≈ 106.7 req/min** (+ measurement sampler 6/min)

**Sentry (postfiatd-sentry)**
- docker-exec-admin, sentry's own units: **~12.6** = statewatch 1 + feewatch 2 + peerwatch 2 + internals 2 + selfheal 1 + upgradewatch 0.8 + backfill 0.2 + cluster 0.4 + divergence 3 + postfiat-healthcheck 0.2
- ssh+docker-exec-admin from the validator's pft-divergence: **3**
- container-ip-ws-6005: **~1** (valwatch) + 1 long-lived subscription
- netns-ws-6005: **~0** (roundwatch)
- loopback-http-5005 / grpc / ws-admin: 0 (ports not published)
- **Total ≈ 16.6 req/min** (+ measurement sampler 6/min)

## Uncertain

1. Histarchive follower: ~88/min is from its own `requests=` counter (journal PROGRESS lines, one hour); the server_info/ledger split (~68/~19.75) is derived from the ledger count and scales with close time and Rpc rate-limit timing. Catch-up after downtime can run at up to 4 req/s (240/min).
2. Exporter: 4/min assumes Prometheus (15 s) is the only client of 127.0.0.1:9877; any manual `curl :9877` adds one server_info each.
3. valwatch server_info cadence = 1 per 20 ledgers (~1/min at the measured close rate); each reconnect adds server_info + subscribe. roundwatch adds 1 subscribe per reconnect.
4. Failure/retry paths not in the steady figures: divergence retries (BACKOFF 2 5 10) and mismatch re-queries (CONFIRM=2); feewatch/peerwatch/internals/upgradewatch stop early on failure (fewer calls); selfheal "act" path; egress deadman polling after drift; maint restart polling.
5. Ad-hoc callers not on a timer: an operator running `sudo postfiat-health` by hand (1 docker-exec server_info); manual tools pft-acctpolicy:350, pft-coredump:317-323, pft-peertls-fix:76, pft-kmod:198, and apply/learn paths of apparmor/seccomp/mounts/fwaudit/cluster/timesync/fleet/patch.
6. Inactive validator units that would call RPC if started were not analysed in detail: pft-txmix-collect, pft-validators-record, pft-ledger-stats (home-dir scripts), pft-backfill-repair (no active timer), pft-patch-resume.
7. pft-backup.sh line numbers: the call spans 141-143; it is daily, rounded to ~0.
