# netwatch — per-network-namespace kernel TCP health (pft-netwatch)

Shows what the kernel's TCP stack is doing **separately for the host's network namespace and for the postfiatd
container's**: listen-queue overflows, retransmissions, resets, orphaned and TIME-WAIT sockets, TCP memory pressure
and per-interface drops. postfiatd runs in its own Docker network namespace, so its peer (2559) and RPC sockets are
counted in that namespace's `/proc/<pid>/net/*`, not in the host's `/proc/net/*`: host-only tools (and
[limitwatch](../limitwatch/), which reads the host's netfilter rate-limit counters) cannot see a full accept queue
or a retransmit storm inside the container. Read-only: it reads `/proc/<pid>/net/{snmp,netstat,sockstat,dev}`,
`/proc/<pid>/ns/net`, `/proc/<pid>/cgroup`, `/proc/sys/net/ipv4/tcp_mem` and Docker's on-disk
`config.v2.json` (no Docker socket, no `docker exec`, no `nsenter`), and writes nothing but its textfile. Python 3
stdlib only. It never changes postfiatd, a sysctl, a socket or a firewall rule.

```bash
sudo pft-netwatch status                   # one row per namespace; exit 0 all read, 1 a configured container not readable
sudo pft-netwatch status --format json
sudo pft-netwatch collect --textfile       # what the timer runs: also writes TEXTFILE_DIR/pft_netwatch_HOST.prom
sudo pft-netwatch pull --host sentry       # validator: copy and validate the sentry's textfile (PULL_SSH)
pft-netwatch validate FILE sentry          # exit 0 if FILE is an acceptable pft_netwatch textfile for host sentry
pft-netwatch version
bash netwatch/tests/run-tests.sh           # offline: shellcheck, ruff, pytest on two-host fixtures, promtool
python3 -u netwatch/tests/mutants.py [OUT] # mutation check (collector, pull, config and every alert-rule line)
```

## Install

On each host (`--host` = the metric label, never a hostname), sentry first, then the pull on the validator (the
host that runs [`../alerts`](../alerts/)):

```bash
sudo ./install.sh --host sentry             # CONTAINERS=postfiatd-sentry (../sentry)
sudo ./install.sh --host validator          # CONTAINERS=postfiatd (official installer)
# validator: add PULL_SSH to /etc/pft-netwatch.env (see pft-netwatch.env.example), then
sudo ./install.sh --pull sentry
sudo pft-integrity accept --reason "pft-netwatch installed"   # each host
sudo pft-unitguard apply pft-netwatch.service                 # each host; validator also pft-netwatch-pull@sentry.service
```

`--containers NAMES` overrides the container list (comma-separated Docker names; `''`-free, at least one name).
`install.sh` runs one collection (or pull) through the unit and stops if it fails, if `pft_netwatch_up` is not 1 or
if any configured container's namespace was not readable, so a broken install never leaves a timer running.

| File | Role |
|---|---|
| `netwatch.py` | collector, `status`, `pull`, `validate`, `version` (installed as `/usr/local/lib/pft-netwatch/netwatch.py`) |
| `pft-netwatch.sh` | `/usr/local/bin/pft-netwatch`: `python3 -I` wrapper |
| `pft-netwatch.env.example` | `/etc/pft-netwatch.env` template (root-owned, KEY=VALUE, never sourced, unknown keys refused) |
| `systemd/pft-netwatch.service`, `.timer` | collection every five minutes at :25 (sandboxed: read-only system, AF_UNIX only, `IPAddressDeny=any`, capabilities `CAP_DAC_READ_SEARCH CAP_SYS_PTRACE` only) |
| `systemd/pft-netwatch-pull@.service`, `.timer` | validator: copy peer `%i`'s textfile every five minutes at :55 |
| `install.sh` | install, `--pull NAME`, `--uninstall` (see [Uninstall](#uninstall)) |
| `tests/` | redacted two-host fixtures, pytest suite, promtool test generator, mutants, `run-tests.sh` |
| `drill/overflow-drill.sh` | recorded throwaway-netns listen-overflow drill (see [Drill](#drill)) |
| `drill/install-run.sh` | recorded two-host install at the pinned commit (fleet sync, both installs, pull, Prometheus reload, unitguard drop-ins, integrity/schedaudit/jobwatch accepts, before/after node snapshot) |
| `drill/baseline.py` | 24-hour baseline: `fetch` raw series from Prometheus once, `report` offline from the saved file (see [Baseline and thresholds](#baseline-and-thresholds)) |
| `fresh-clone.sh` | anonymous fresh-clone verification of a published commit |
| `SHA256SUMS`, `logs/` | checksums of the code; recorded logs and their `logs/SHA256SUMS` |

### Registration in the rest of the repo

| Where | What |
|---|---|
| [`../alerts/prometheus.yml`](../alerts/prometheus.yml) | `netwatch.rules.yml` in `rule_files` |
| [`../alerts/alertstats.rules.yml`](../alerts/alertstats.rules.yml) | all four alerts in the `PFTAlertFlapping` digest list (`alertstats/tests/test_digest_list.py`) |
| [`../quiet-alerts`](../quiet-alerts/) | no alert carries `page="yes"`, so `page-set.txt` is unchanged and all four route to the daily digest (`quiet-alerts/tests/run-promtool.sh`) |
| [`../fleet/manifest.tsv`](../fleet/manifest.tsv) | six rows: code, wrapper and units (`both`), pull units (`validator`) |
| [`../rebuild/stack.list`](../rebuild/stack.list) | ORDER 328 (unique), after diskio |
| [`../rulecheck/`](../rulecheck/) | textfile age 15 min + `require pft_netwatch_HOST.prom` in both `.conf.example` files (also appended by `install.sh`) |
| [`../unitguard/profiles/`](../unitguard/profiles/) | `pft-netwatch.service.conf`, `pft-netwatch-pull@.service.conf` |
| [`../uninstcheck`](../uninstcheck/) | `install.sh` is discovered; every path it writes is removed, disabled or named in [Uninstall](#uninstall) |

## How collection works

1. **Host namespace.** pid 1's `/proc/1/net/{snmp,netstat,sockstat,dev}`, plus `/proc/sys/net/ipv4/tcp_mem`. If any
   of them is unreadable or malformed (a missing `Tcp:` header/value pair, a non-integer, a missing `TcpExt` field,
   a short `/proc/net/dev` line), the run **fails closed**: the textfile gets `pft_netwatch_up 0` and
   `pft_netwatch_read_errors 1` and no counters, exit 2.
2. **Containers.** For each name in `CONTAINERS`, the running container's pid comes from
   `/var/lib/docker/containers/<id>/config.v2.json`. It is used only if `/proc/<pid>/cgroup` contains that
   container's 64-hex id (a recycled pid is refused, `pid_mismatch`) and `/proc/<pid>/ns/net` differs from pid 1's
   (a `--network host` container would double-count the host, `host_netns`). A missing, stopped, ambiguous or
   unreadable container gets **`pft_netwatch_netns_up 0` with the reason as a label** and no counter series; the host
   and the other containers are still written (exit 1, a `SuccessExitStatus` of the unit).
3. **Output.** Raw kernel counters, never rates: retransmit ratios and overflow increases are computed by Prometheus
   with `rate()`/`increase()`, so a missed run loses nothing and a re-created container (counters back at 0) starts a
   fresh series instead of a negative spike. The textfile is written to a temp file in the same directory and
   `rename()`d (atomic for the exporter).

Kernel 5.15 detail: `net.ipv4.tcp_mem` exists only in the initial namespace's `/proc/sys`, and the sockstat `TCP mem`
page count is kernel-wide, so both are written once, `netns="host"`. That is also why the unit has no
`PrivateNetwork=` (a sandbox dry run with it lost `tcp_mem`); it opens no socket anyway (AF_UNIX only).

## Metrics (`pft_netwatch_HOST.prom`, labels `host` = validator | sentry, `netns` = host | container, `container`)

| Metric | Type | Meaning |
|---|---|---|
| `pft_netwatch_up` | gauge | 1 if the host namespace and `tcp_mem` were read and parsed |
| `pft_netwatch_collect_timestamp_seconds` | gauge | time of the last run |
| `pft_netwatch_read_errors` | gauge | 1 if the last run failed closed |
| `pft_netwatch_version_info{version}` | gauge | collector version |
| `pft_netwatch_netns_up{reason}` | gauge | per namespace: 1 read (`reason="ok"`), 0 not (`missing`, `stopped`, `host_netns`, `pid_gone`, `pid_mismatch`, `ambiguous`, `state_unreadable`, `unreadable`) |
| `pft_netwatch_tcp_total{counter}` | counter | `/proc/net/snmp` Tcp: ActiveOpens PassiveOpens AttemptFails EstabResets InSegs OutSegs RetransSegs InErrs OutRsts InCsumErrors |
| `pft_netwatch_tcp_curr_estab` | gauge | Tcp CurrEstab |
| `pft_netwatch_tcpext_total{counter}` | counter | `/proc/net/netstat` TcpExt: ListenOverflows ListenDrops TCPTimeouts TCPSynRetrans TCPLostRetransmit TCPAbortOnData TCPAbortOnTimeout TCPAbortOnMemory TCPMemoryPressures TCPBacklogDrop TCPRcvQDrop TCPOFODrop PruneCalled |
| `pft_netwatch_sockstat_tcp{state}` | gauge | sockstat TCP inuse, orphan, tw, alloc |
| `pft_netwatch_sockets_used` | gauge | sockstat sockets used |
| `pft_netwatch_iface_total{iface,dir,counter}` | counter | `/proc/net/dev` bytes, packets, errs, drop per interface, rx/tx |
| `pft_netwatch_tcp_mem_pages` | gauge | kernel-wide TCP memory in use (pages; `netns="host"` only) |
| `pft_netwatch_tcp_mem_limit_pages{level}` | gauge | `net.ipv4.tcp_mem` low / pressure / high (pages; `netns="host"` only) |

## Alerts

All four are in [`../alerts/netwatch.rules.yml`](../alerts/netwatch.rules.yml), `severity: warning`,
`notify: digest`: **none of them ever pages**. None means the node is down (postfiatd's own health, peer and
validation alerts cover that); they explain *why* a node is slow or loses peers. Every series carries `netns` (and
`container`), so each alert names the namespace it fired for. Tests: `../alerts/netwatch.tests.yml` (generated by
`tests/gen_promtool_tests.py`), with a positive, a negative/threshold-edge and a host-versus-container case per
alert; `tests/mutants.py` kills a mutant of every rule-defining line (expression, threshold, window, `for:`,
`by (...)` scope, `notify`, `severity`).

### PFTNetListenOverflow

`increase(pft_netwatch_tcpext_total{counter="ListenOverflows"}[10m]) > 0` per host/netns/container for 5 min. A
listener's accept queue was full and the kernel dropped the client's final ACK: new connections time out and
retry. In the container namespace that is postfiatd's peer or RPC listener; on the host, sshd, docker-proxy or an
exporter. Check `sudo ss -ltn` (Recv-Q against Send-Q = backlog) in the namespace named by the alert
(`sudo nsenter -t $(docker inspect -f '{{.State.Pid}}' postfiatd) -n ss -ltn` for the container). Proven live by the
[drill](#drill).

### PFTNetRetransHigh

`rate(RetransSegs[30m]) / rate(OutSegs[30m]) > 0.02` and `rate(OutSegs[30m]) >= 1` per namespace for 30 min. More
than 2 % of the segments sent were retransmissions at a meaningful send rate (the guard keeps an idle stack's few
retries from alerting). Packet loss on the path or a congested uplink slows ledger and proposal propagation: check
interface drops (`sudo pft-netwatch status`) and the provider's network status.

### PFTNetOrphanOrMemPressure

For 10 min any of: more than 64 orphaned TCP sockets in a namespace; a `TCPMemoryPressures` or `TCPAbortOnMemory`
increase in 15 min; kernel-wide TCP memory above 80 % of `tcp_mem`'s pressure level (host only). The kernel is
about to shrink socket buffers and drop connections. Check `ss -s` and which process holds the sockets.

### PFTNetwatchStale

For 15 min: the newest report of a host is older than 900 s (three missed runs; for the sentry, also a dead
`pft-netwatch-pull@sentry.timer`), or `pft_netwatch_up` is 0, or a configured container's `pft_netwatch_netns_up` is 0
(the alert carries `container` and `reason`). The other three alerts are blind for that namespace. Run
`sudo pft-netwatch status` on the host.

## Baseline and thresholds

The thresholds were set before the code freeze from both hosts' since-boot counters (uptime ~3 days at
2026-12-28T00:1xZ, read with `pft-netwatch status`; retrans/out = RetransSegs / OutSegs since boot):

| host | netns | estab | retrans/out | ListenOverflows | orphan | tw | iface drops rx/tx |
|---|---|---|---|---|---|---|---|
| validator | host | 19 | 0.00162 | 0 | 0 | 104 | 0/0 |
| validator | container (postfiatd) | 19 | 0.00023 | 0 | 0 | 61 | 0/0 |
| sentry | host | 6 | 0.00244 | 0 | 0 | 0 | 0/0 |
| sentry | container (postfiatd-sentry) | 19 | 0.00019 | 0 | 0 | 14 | 0/0 |

- **ListenOverflows > 0**: every namespace on both hosts reads 0 since boot, so any increase is abnormal.
- **Retransmits 2 %**: the worst since-boot ratio is 0.24 % (sentry host), about 8x below the threshold; the
  30-minute rate guard (>= 1 segment/s) keeps the sentry's quiet host namespace from alerting on a handful of
  retries.
- **Orphans 64**: 0 everywhere; 64 is the kernel's per-CPU orphan headroom order of magnitude, far above normal.
- **tcp_mem 80 % of pressure**: 39-47 pages in use against a pressure level of 124756 pages (< 0.04 %).

The 24-hour two-host baseline of the installed collectors (per-namespace 5-minute and 30-minute retransmit ratios,
overflows, orphans, TIME-WAIT, interface drops) is reproducible offline from the committed data file:

```bash
python3 -u netwatch/drill/baseline.py fetch --start EPOCH --hours 24 --out DATA.json   # once, read-only, live Prometheus
python3 -u netwatch/drill/baseline.py report DATA.json                                  # offline; exit 1 if a threshold is
                                                                                        # within 2x of the 24 h maximum
```

### 24-hour baseline (2026-12-28T02:31Z to 2026-12-29T02:31Z)

Collected by the pinned code installed on both hosts ([02-install-run.log](logs/02-install-run.log)); data
[03-baseline-data.json](logs/03-baseline-data.json), report [03-baseline.log](logs/03-baseline.log). Collector runs
seen: validator 289/289, sentry 289/289; no namespace unreadable. Retransmit ratio = RetransSegs / OutSegs.

| host | netns | out seg/s | retrans 5 min median / p99 / max | retrans 30 min max | 24 h ratio | ListenOverflows | orphan max | TIME-WAIT median / max | iface drops rx / tx |
|---|---|---|---|---|---|---|---|---|---|
| validator | host | 122.9 | 0.00142 / 0.00311 / 0.00337 | 0.00293 | 0.00153 | 0 | 3 | 98 / 132 | 0 / 0 |
| validator | container (postfiatd) | 222.5 | 0.00013 / 0.00201 / 0.00233 | 0.00114 | 0.00021 | 0 | 3 | 67 / 82 | 0 / 0 |
| sentry | host | 66.3 | 0.00179 / 0.00442 / 0.00555 | 0.00340 | 0.00196 | 0 | 5 | 0 / 29 | 0 / 0 |
| sentry | container (postfiatd-sentry) | 246.9 | 0.00012 / 0.00155 / 0.00238 | 0.00072 | 0.00020 | 0 | 5 | 18 / 22 | 0 / 0 |

ListenDrops, TCPMemoryPressures + TCPAbortOnMemory and interface errors were 0 in every namespace. Kernel TCP
memory peaked at 678 pages (validator) and 141 pages (sentry) against a pressure level of 124756.

Thresholds derived from these measurements (the report checks each against the 24 h maximum, exit 1 if within 2x):

| alert | threshold | 24 h maximum | rationale |
|---|---|---|---|
| PFTNetListenOverflow | ListenOverflows increase > 0 in 10 min | 0 | no namespace overflowed in 24 h (or since boot), so any overflow is abnormal |
| PFTNetRetransHigh | 30 min ratio > 2 % at >= 1 seg/s | 0.34 % (sentry host) | ~6x above the worst 30 min window; the busiest namespaces (containers) peak at 0.11 %; the 5 min p99 (0.44 %) stays below too |
| PFTNetOrphanOrMemPressure (orphan) | > 64 orphaned sockets | 5 | 13x headroom; orphans only appear briefly at peer churn |
| PFTNetOrphanOrMemPressure (events) | TCPMemoryPressures + TCPAbortOnMemory increase > 0 | 0 | the kernel never entered memory pressure; any event is abnormal |
| PFTNetOrphanOrMemPressure (tcp_mem) | > 80 % of the pressure level | 0.54 % | 147x headroom; 80 % warns before the kernel starts shrinking buffers |

TIME-WAIT and interface drops are documented above but not alerted on: TIME-WAIT follows peer churn (max 132) and
drops were 0 on every interface.

## Evidence (task_9e23)

Code-freeze PIN `80f7c6458137ae1d08d86faeed82979c75abb454`; the evidence commit adds only `logs/`, this README
section and the README line of `SHA256SUMS`. Published logs (`logs/SHA256SUMS` covers all of them) and the recorded
run they come from: 01 = drill run 05, 02 = install run 03, 03 = baseline run 06 (its L12 has the local log directory replaced by `<runlogs>`; nothing else is edited), 04 = fresh clone run 07. File line
numbers below are at the PIN.

| claim | file:line | log:line |
|---|---|---|
| collector reads Tcp, TcpExt, sockstat, tcp_mem and per-interface counters per namespace | netwatch/netwatch.py:4-11, 71-133, 145-156 | 02-install-run.log section 6 (L324-593) |
| collect [--textfile] / status / pull / version | netwatch/netwatch.py:451, 497-551 | 02-install-run.log L272, L298, L318 |
| atomic textfile, host/container labels, missing container -> `pft_netwatch_netns_up 0` | netwatch/netwatch.py:256, 310-315, 367 | 03-baseline.log L18-19 |
| timers every 5 min on both hosts, validator pulls the sentry file | netwatch/systemd/pft-netwatch.timer:5, pft-netwatch-pull@.timer:5 | 02-install-run.log L933, L949, L959 |
| four digest-only alerts | alerts/netwatch.rules.yml:15-71 (`notify: digest` L24, L40, L60) | 01-overflow-drill.log L46-51, L162 |
| promtool positive / negative / host-vs-container tests, killing mutants | alerts/netwatch.tests.yml; netwatch/tests/mutants.py | 04-fresh-clone.log L64-80 (run-tests incl. promtool), L83-120 (33/33 killed) |
| registration: scrape/rules, quiet-alerts digest routing (`notify: digest`, not in quiet-alerts/page-set.txt; amtool route test in 01-overflow-drill.log L46-49), alertstats PFTAlertFlapping list, fleet manifest, stack.list, rulecheck, unitguard, uninstcheck | alerts/prometheus.yml:56; alerts/alertstats.rules.yml:29; fleet/manifest.tsv:329-334; rebuild/stack.list:120; rulecheck/pft-rulecheck.conf.example:156-159; rulecheck/pft-rulecheck.sentry.conf.example:92-94; unitguard/profiles/pft-netwatch*.conf; Uninstall below | 02-install-run.log L602, L637, L644, L903, L916, L921; 04-fresh-clone.log L123-140 |
| drill in throwaway netns: backlog-1 listener, 30 connects, control 0 | netwatch/drill/overflow-drill.sh | 01-overflow-drill.log L53, L61-62, L130-139, L149, L201-202 |
| pending then firing only for the drill netns, throwaway topic only | netwatch/drill/overflow-drill.sh | 01-overflow-drill.log L152-162, L166, L189-192, L212 |
| postfiatd, sysctls, sockets, firewall and operator topics untouched | - | 01-overflow-drill.log L229, L233, L239, L243, L251, L253; 02-install-run.log L974, L1003, L1019 |
| 24 h two-host baseline and thresholds | netwatch/drill/baseline.py | 03-baseline.log L17-39 |
| fresh clone of the PIN ends fails=0 | netwatch/fresh-clone.sh | 04-fresh-clone.log L142 |

History (not published): drill runs 01-04 and install runs 01-02 were stopped or failed on recorder gates or outside
events (copied conf-mode check, an earlier PIN, my own notification during the operator-topic read-back, an external
fail2ban ban changing the firewall fingerprint); each was rolled back and re-recorded at the final PIN.

## Drill

`drill/overflow-drill.sh` proves `PFTNetListenOverflow` end to end without touching any real socket: two throwaway
`--network none` containers each get their own network namespace with only loopback; in `pft-nwdrill-ovf` a
listener with backlog 1 never accepts, in `pft-nwdrill-ctl` (control) a listener with backlog 128 accepts everything,
and 30 loopback connects run inside each (well under five minutes). The repo's collector reads both namespaces every
30 s under the host label `drill` into a scratch textfile that only a throwaway Prometheus (live image, repo rules
unmodified, 15 s) scrapes; a throwaway Alertmanager sends everything to the repo's bridge, which posts to a fresh
random **throwaway** ntfy topic. The live routing of the alert's labels is checked with `amtool config routes test`
against the repo's `alertmanager.yml` (`digest`). The drill checks that `ListenOverflows` rises only in the
`pft-nwdrill-ovf` namespace, that the alert goes pending then firing only for `{netns="container",
container="pft-nwdrill-ovf"}`, that the throwaway topic gets exactly that firing and its resolved message, and that
sysctls, firewall rules, postfiatd's listeners, postfiatd's StartedAt and the operator's topics are unchanged.

```bash
PREFLIGHT_ONLY=1 bash netwatch/drill/overflow-drill.sh        # read-only checks
bash netwatch/drill/overflow-drill.sh 2>&1 | tee LOG          # ~20 min; last line ... PASS fails=0
```

## Verify a published commit

```bash
bash netwatch/fresh-clone.sh SHA [OUTDIR] 2>&1 | tee LOG   # anonymous clone of SHA; last line ends fails=N
```

It checks `SHA256SUMS` (and `logs/SHA256SUMS` when present), shellchecks every script, runs `tests/run-tests.sh`
and `tests/mutants.py` (per-mutant logs to `OUTDIR/mutants/`) and uninstcheck.

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes).

```
sudo ./install.sh --uninstall                 disable pft-netwatch.timer, remove this host's textfile and rulecheck require line
sudo ./install.sh --pull sentry --uninstall   validator: disable pft-netwatch-pull@sentry.timer, remove the pulled textfile
```

- **Disabled but kept (unit files):** `/etc/systemd/system/pft-netwatch.service`, `/etc/systemd/system/pft-netwatch.timer`, `/etc/systemd/system/pft-netwatch-pull@.service`, `/etc/systemd/system/pft-netwatch-pull@.timer`
- **Kept (settings):** `/etc/pft-netwatch.env` - settings (`HOST_LABEL`, `CONTAINERS`, `PULL_SSH`), so a reinstall keeps its configuration
- **Kept (code):** `/usr/local/bin/pft-netwatch`, `/usr/local/lib/pft-netwatch`, `/usr/local/lib/pft-netwatch/netwatch.py` - the uninstall only stops the add-on; a reinstall overwrites them

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo pft-unitguard rollback pft-netwatch.service                       # if a unitguard drop-in was applied
sudo rm -rf /etc/pft-netwatch.env /usr/local/bin/pft-netwatch /usr/local/lib/pft-netwatch/ /etc/systemd/system/pft-netwatch.service /etc/systemd/system/pft-netwatch.timer /etc/systemd/system/pft-netwatch-pull@.service /etc/systemd/system/pft-netwatch-pull@.timer
sudo systemctl daemon-reload
```
