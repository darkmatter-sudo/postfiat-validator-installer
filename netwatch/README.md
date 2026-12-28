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
overflows, orphans, TIME-WAIT, interface drops; minimum / median / p99 / maximum) is published with the evidence
commit in `logs/` and summarized here then. It is reproducible offline from the committed data file:

```bash
python3 -u netwatch/drill/baseline.py fetch --start EPOCH --hours 24 --out DATA.json   # once, read-only, live Prometheus
python3 -u netwatch/drill/baseline.py report DATA.json                                  # offline; exit 1 if a threshold is
                                                                                        # within 2x of the 24 h maximum
```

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
