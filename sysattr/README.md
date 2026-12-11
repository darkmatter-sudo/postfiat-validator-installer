# sysattr/ — who is burning kernel CPU on a node host

`pft-sysattr` is a read-only attribution tool for the **system (kernel) CPU** of a Post Fiat validator or
sentry host. A host can show high `sy` in `vmstat` and CPU pressure (PSI) while `top` only shows the node's
user time; this tool says where the kernel time goes, over a fixed window, with numbers you can compare
before and after a change.

It measures, over `--duration` seconds (default 1800) sampled every `--interval` seconds (default 5):

| What | Source |
|---|---|
| host `sys%` (= vmstat `sy` = system + irq + softirq ticks), `user%`, per-mode CPU seconds | `/proc/stat` |
| CPU pressure: share of the window with at least one runnable task stalled (`some`) | `/proc/pressure/cpu` |
| clone/fork rate and context switches per second | `/proc/stat` `processes`, `ctxt` |
| NET_RX / NET_TX softirqs per second (all CPUs) | `/proc/softirqs` |
| user and system seconds per process, grouped by command + unit, ranked by system time; top 3 named `TOP1..3` | `/proc/PID/stat` fields 14/15, keyed by PID **and** start time (PID reuse is a new process) |
| user and system seconds per unit, plus the usage of units that exited inside the window | cgroup v2 `cpu.stat`; the exited remainder is `system.slice` minus its live children |
| every fork per parent (unit/command), every thread clone per process, every exec per unit/command | proc events connector (netlink, as root). Without root it falls back to polling and says so (`source=poll`, coverage %) |
| docker-proxy vs postfiatd system time and their share of host kernel time | the process table |
| its own CPU cost (the analyzer and its wrapper are left out of every ranking) | `SELF` line |

Docker scopes are shown as `docker:<container name>`. The only files written are the optional `--json`
report and `--textfile` metrics (`pft_sysattr_*`, written atomically).

```bash
sudo sysattr/pft-sysattr.sh --duration 1800 --json /tmp/before.json            # 30-min window
sudo sysattr/pft-sysattr.sh --duration 60 --interval 1 --top 10                 # quick look
```

Output excerpt (shape):

```
HOST sys_pct=18.98 user_pct=8.31 kernel_s=6.60 (system=5.63 irq=0.00 softirq=0.97) psi_cpu_some_pct=20.85
HOST clones_per_s=23.500 ctxt_per_s=3444.8 softirq_per_s=NET_RX=457.3 NET_TX=0.0
TOP1 postfiatd [docker:postfiatd] system_s=1.37 user_s=0.96 share_of_kernel_pct=33.09
SPAWNS source=proc-connector processes=181 threads=55 execs=134 kernel_clones=235 coverage_pct=100.43 lost_batches=0
SPAWN by_parent system-pft-resources.slice/bash                    count=98 per_min=588.00
FOCUS docker_proxy_vs_postfiatd_system_pct=6.16
```

`coverage_pct` compares the connector's fork + thread events with the kernel's clone counter over the same
window; a little above 100 is normal (the two windows start a few ms apart).

**Textfile.** Only point `--textfile` at the node exporter directory (`/var/lib/pft-exporter/textfile`) if
you also run it on a schedule; a one-off file there goes stale and trips the textfile-staleness alert.

Exit codes: 0 report written, 2 error, 3 usage.

## Tests

```bash
python3 -I -B sysattr/tests/test_sysattr.py     # 12 fixture tests on synthetic /proc + cgroup frames
bash sysattr/tests/mutate.sh                     # 7 mutants; each must be caught by its named guard test
shellcheck sysattr/pft-sysattr.sh sysattr/tests/*.sh sysattr/drill/*.sh sysattr/fix/*.sh
```

The fixtures include a synthetic-hog ranking control (a kernel-heavy process must rank above a decoy with
200x its user time) and exact user/system split checks; mutant M1 swaps the utime/stime fields and must be
caught by `user_system_split_exact`.

`drill/record-window.sh ROLE LABEL` records one window for evidence: UTC header, commit, sha256 of the tool,
node state and peers before and after, the table, the JSON and the metrics, redacted (IPv4, home paths).

## Fix: drop the docker-proxy hop on the sentry (`fix/pft-sentry-upstream.sh`)

The sentry (see `sentry/`) takes inbound peers on nginx stream `:2559`, which forwarded to `127.0.0.1:2560`,
a port Docker publishes through the userland `docker-proxy`. Every inbound peer byte was copied through two
userspace proxies. `pft-sentry-upstream.sh apply` points nginx straight at the container's bridge address and
keeps the docker-proxy path as nginx `backup` upstream:

```
upstream pft_sentry_peer {
    server <container bridge ip>:2559 max_fails=1 fail_timeout=30s;
    server 127.0.0.1:2560 backup;
}
```

Only the nginx stream file changes (backed up once to `/var/lib/pft-sysattr/backup/`); the node, its
container, Docker and the firewall are not touched. `apply` validates with `nginx -t` and reloads; on any
failure it puts the previous file back. `rollback` restores the backup byte-identical (sha256 compared) and
reloads. `check` exits 1 when the container's address no longer matches (e.g. after a re-create) - peers
still connect through the backup path meanwhile; re-run `apply`. A reload keeps established peer
connections on the old workers; restart nginx inside a maintenance window to move them at once.

```bash
sudo sysattr/fix/pft-sentry-upstream.sh render     # print the file it would write
sudo sysattr/fix/pft-sentry-upstream.sh apply
sudo sysattr/fix/pft-sentry-upstream.sh check      # 0 ok, 1 drift, 4 not applied
sudo sysattr/fix/pft-sentry-upstream.sh rollback
bash sysattr/tests/test-sentry-upstream.sh         # 15 stub tests (docker/nginx/systemctl stubbed)
bash sysattr/tests/failover-nginx.sh               # real nginx: direct used, direct down -> backup, stale ip -> backup
```

## Recorded result (task_ac677, 2026-12-11)

Same tool (sha256 `53b22214…` / `dc727a27…`, identical in every window header), 30-min windows, 5 s interval,
both hosts at the same time. BEFORE = `logs/task_ac677-02-before-*.log` (10:10:33-10:40:36Z, fix not applied),
AFTER = `logs/task_ac677-15-after-*.log` (19:09:26-19:39:28Z, fix applied). Line 9 is the `HOST` line,
lines 11-13 are `TOP1..3`, line 107 is `FOCUS docker-proxy`.

| host | metric | BEFORE | AFTER | delta |
|---|---|---|---|---|
| sentry | sys_pct | 25.43 | 20.35 | -5.08 pp |
| sentry | psi_cpu_some_pct | 25.63 | 17.52 | -8.11 pp |
| sentry | kernel_s (30 min) | 1584.70 | 1323.51 | -261.19 s |
| sentry | docker-proxy system_s | 201.16 (TOP2) | 0.00 | -201.16 s |
| sentry | nginx system_s | 181.43 (TOP3) | 144.04 (TOP2) | -37.39 s |
| sentry | postfiatd system_s | 454.82 (TOP1) | 436.25 (TOP1) | -18.57 s |
| sentry | peers (header, before/after window) | 21 / 21 | 18 / 18 | -3 |
| validator (not changed) | sys_pct | 11.49 | 13.29 | +1.80 pp |
| validator (not changed) | psi_cpu_some_pct | 7.99 | 9.95 | +1.96 pp |

The docker-proxy hop accounts for 201 of the 261 kernel seconds the sentry saved. The sentry had 3 fewer
peers in the AFTER window (NET_RX 1174.6/s -> 740.0/s), so part of the nginx/postfiatd reduction is load,
not the fix. Peers dropped from 21 to 12 when the apply run (`logs/task_ac677-03-apply.log`, fails=2: both
FAIL lines are the peers >= 21 gate, L104 and L144) restarted nginx, and came back to 18 only; 18 is the
sentry's normal level (7-day average 18.3 from `pft_statewatch_peers`, >= 21 only 35% of the time, max_peers
21). The rollback drill (`logs/task_ac677-16-rollback.log`, fails=0) uses reloads only: rollback ->
NOT_APPLIED -> re-apply -> OK, peers 18 -> 18, fwaudit / peerexpose / postfiat-health pass, 0 operator
messages. `logs/task_ac677-17-fresh-clone.log` is the anonymous-clone transcript (`drill/fresh-clone.sh`).
