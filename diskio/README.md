# diskio — block-device latency and saturation monitor (pft-diskio)

Shows how long the disks under postfiatd take to serve I/O: per-device **read/write latency**, **utilization**,
**queue depth** and **in-flight** requests, from the kernel's `/proc/diskstats` counters. Pages when the disk that
holds the postfiatd nodestore averages over 100 ms per write for 5 minutes, the point where a node starts falling
behind on ledger writes. Read-only: it reads `/proc/diskstats`, `/sys/class/block/<dev>/` and `stat()`s the
nodestore folder, and writes nothing but its textfile. Python 3 stdlib only. It never touches postfiatd or a disk.

```bash
sudo pft-diskio check                      # device table (counters); exit 0 ok, 2 an input unreadable (fail closed)
sudo pft-diskio check --interval 10        # iostat-style: r/s w/s r_await w_await util aqu-sz; exit 1 over a threshold
sudo pft-diskio check --format json
sudo pft-diskio check --write              # what the timer runs: also writes TEXTFILE_DIR/pft_diskio_HOST.prom
sudo pft-diskio pull --host sentry         # validator: copy and validate the sentry's textfile (PULL_SSH)
pft-diskio validate FILE sentry            # exit 0 if FILE is an acceptable pft_diskio textfile for host sentry
bash diskio/tests/run-tests.sh             # offline: shellcheck, ruff, pytest on fixtures, promtool
python3 -u diskio/tests/mutants.py [OUT]   # mutation check (collector, pull and alert rules)
```

Neither host runs node_exporter, so until now nothing recorded disk latency; [dockerdisk](../dockerdisk/) and
[fswatch](../fswatch/) cover space, inodes and read-only filesystems, not speed.

## Install

On each host (`--host` = the metric label, never a hostname), then the pull on the validator (the host that runs
[`../alerts`](../alerts/)):

```bash
sudo ./install.sh --host validator          # validator (nodestore: the official installer's postfiatd-data volume)
sudo ./install.sh --host sentry             # sentry (nodestore: ../sentry's pft-sentry-data volume)
# validator: add PULL_SSH to /etc/pft-diskio.env (see pft-diskio.env.example), then
sudo ./install.sh --pull sentry
sudo pft-integrity accept --reason "pft-diskio installed"
```

`--nodestore PATH` overrides the database folder (other layouts). Install order matters: the sentry's collector must
have written its textfile before the validator's first pull. `install.sh` runs one collection (or pull) through the
unit and stops if it fails or finds no nodestore device, so a broken install never leaves a timer running. The rules
are in [`../alerts/diskio.rules.yml`](../alerts/diskio.rules.yml) and listed in
[`../alerts/prometheus.yml`](../alerts/prometheus.yml); if `/etc/pft-rulecheck.conf` exists, the installer appends
the textfile age line (5 min) and one `require pft_diskio_HOST.prom` per host.

| File | Role |
|---|---|
| `diskio.py` | collector, `pull`, `validate` (installed as `/usr/local/lib/pft-diskio/diskio.py`) |
| `pft-diskio.sh` | `/usr/local/bin/pft-diskio`: `python3 -I` wrapper |
| `pft-diskio.env.example` | `/etc/pft-diskio.env` template (root-owned, KEY=VALUE, never sourced, unknown keys refused) |
| `systemd/pft-diskio.service`, `.timer` | collection every minute at :20 (sandboxed: read-only system, no network, no capabilities but path search) |
| `systemd/pft-diskio-pull@.service`, `.timer` | validator: copy peer `%i`'s textfile every minute at :45 |
| `tests/` | fixtures, pytest suite, promtool test generator, mutants, `run-tests.sh` |
| `drill/two-host-drill.sh` | recorded two-host dm-delay drill (see [Live drill](#live-drill)) |
| `fresh-clone.sh` | anonymous fresh-clone verification of a published commit |
| `SHA256SUMS`, `logs/` | checksums of the code; recorded logs and their `logs/SHA256SUMS` |

## How collection works

1. **Nodestore device.** `stat()` of `NODESTORE_PATH` gives its `st_dev` (major:minor), looked up in
   `/proc/diskstats` by number, not by name, so a disk that enumerates as `sdb` after a reboot is still found. That
   device, its parent disk (when it is a partition, from `/sys/class/block/<dev>/partition`) and, for dm/md devices,
   every device in `slaves/` (recursively) get `role="nodestore"`, even when `DEVICES` would skip them. If the folder
   is not on a block device in `/proc/diskstats` (overlay, tmpfs), the run fails closed: there is no disk to watch.
2. **Other devices.** Every `/proc/diskstats` name that fully matches `DEVICES` gets `role="other"`; loop, ram, sr
   and zram devices are left out by default.
3. **Parsing.** Every line must have 11 (kernel < 4.18), 15 (4.18+, discards) or 17 (5.5+, flushes) fields after the
   name, the same count on every line, non-negative integers only, no duplicate names. Anything else, an unreadable
   file or a missing sysfs entry for a watched device fails the whole run: `pft_diskio_up 0`, no device series, exit
   2. A partial device list would hide the very disk that is slow.
4. **Output.** Raw counters converted to seconds and bytes, written atomically (temp file + rename, mode 0644).
   Latency, utilization and queue depth are computed by Prometheus with `rate()`, so a missed run loses no I/O and a
   counter reset (reboot, device re-created) is handled by `rate()` instead of reading as a spike.

## Metrics (`pft_diskio_HOST.prom`, label `host` = validator | sentry, never a hostname)

Device series carry `device` (the `/proc/diskstats` name), `majmin`, `kind` (`disk` | `partition`; dm and md
devices are disks) and `role` (`nodestore` | `other`).

| Metric | Type | Meaning |
|---|---|---|
| `pft_diskio_up` | gauge | 1 if every input was read and parsed, else 0 (and no device series) |
| `pft_diskio_collect_timestamp_seconds` | gauge | Unix time of the run |
| `pft_diskio_read_errors` | gauge | 0 or 1: the run failed on an input |
| `pft_diskio_kernel_fields` | gauge | fields per `/proc/diskstats` line (11, 15, 17) |
| `pft_diskio_device_info` | gauge | 1 per watched device, plus `dm_name` (device-mapper name, empty otherwise) |
| `pft_diskio_reads_completed_total`, `_writes_completed_total` | counter | completed requests |
| `pft_diskio_reads_merged_total`, `_writes_merged_total` | counter | adjacent requests merged by the block layer |
| `pft_diskio_read_bytes_total`, `_written_bytes_total` | counter | bytes (sectors x 512) |
| `pft_diskio_read_time_seconds_total`, `_write_time_seconds_total` | counter | summed request time; `rate(time) / rate(completed)` = average latency (iostat r_await / w_await) |
| `pft_diskio_io_in_progress` | gauge | requests in flight right now |
| `pft_diskio_io_time_seconds_total` | counter | time with I/O in flight; `rate()` = utilization 0..1 |
| `pft_diskio_io_weighted_time_seconds_total` | counter | in-flight count integrated over time; `rate()` = average queue depth (aqu-sz) |
| `pft_diskio_discards_completed_total`, `_discarded_bytes_total`, `_discard_time_seconds_total` | counter | kernel 4.18+ only |
| `pft_diskio_flushes_completed_total`, `_flush_time_seconds_total` | counter | kernel 5.5+ only |

Example queries: `rate(pft_diskio_write_time_seconds_total{kind="disk"}[5m]) / rate(pft_diskio_writes_completed_total{kind="disk"}[5m])`
(write latency, seconds), `rate(pft_diskio_io_time_seconds_total{kind="disk"}[5m])` (utilization),
`rate(pft_diskio_io_weighted_time_seconds_total{kind="disk"}[5m])` (queue depth).

## Alerts

[`../alerts/diskio.rules.yml`](../alerts/diskio.rules.yml), routed by the quiet-alerts policy (item 3, the node
cannot keep up): only write latency on the nodestore disk pages; everything else goes to the daily digest. Only
`kind="disk"` series alert (a partition repeats its disk's I/O). Every alert needs a minimum of 0.5 completed
operations per second over the 5 min window, so one slow request on an idle disk never alerts.

| Alert | Fires when | Route | First check (on the host in the `host` label) |
|---|---|---|---|
| PFTDiskWriteLatencyHigh | average write > 100 ms at >= 0.5 writes/s on the nodestore disk, for 5 min | page | `sudo pft-diskio check --interval 10` |
| PFTDiskWriteLatencyHighOther | the same on any other disk (`role!="nodestore"`) | digest | `sudo pft-diskio check --interval 10` |
| PFTDiskReadLatencyHigh | average read > 100 ms at >= 0.5 reads/s, for 10 min | digest | `sudo pft-diskio check --interval 10` |
| PFTDiskSaturated | busy >= 90 % with an average queue >= 1 and >= 0.5 ops/s, for 15 min | digest | `sudo pft-diskio check --interval 10`, `sudo iotop -o` |
| PFTDiskioStale | newest report older than 5 min, or `up` 0, for 10 min | digest | `systemctl status pft-diskio.timer`, `journalctl -u pft-diskio.service -n 20` |

### PFTDiskWriteLatencyHigh

The disk named in `device` has averaged more than 100 ms per completed write for 5 minutes (healthy here: 5-8 ms).
Only the nodestore disk (`role="nodestore"`) is watched by this rule, and it pages: postfiatd cannot write ledgers as
fast as they close and will drop out of `full`. Other disks have their own digest rule,
[PFTDiskWriteLatencyHighOther](#pftdiskwritelatencyhighother).

```bash
sudo pft-diskio check --interval 10                    # w_await, w/s, util and aqu-sz per device
sudo iotop -o -b -n 3                                  # which process is writing
sudo dmesg -T | grep -iE 'blk_update_request|I/O error|reset|timeout'   # a failing disk or controller
sudo postfiat-health                                   # is the node still full?
```

High `w_await` with low `w/s` and low util usually means the provider is throttling the volume (burst credits
spent) or the disk is failing; high `w/s` with high util is load from this host (a backup, a resync, log
shipping). Move heavy jobs off the node's busy hours or to the sentry; a failing disk is a maintenance window.

### PFTDiskWriteLatencyHighOther

The same condition as PFTDiskWriteLatencyHigh (expression, 100 ms threshold, 0.5 writes/s guard and 5 min hold
unchanged) on a disk that does not hold the nodestore: a backup or log volume, a dm/md device. It is digest-only and
has its own name so that rule liveness ([../rulecheck](../rulecheck)) and `ignore-rule` can address it apart from the
paging rule. On a host whose only disk holds the nodestore it never has a series, so pft-rulecheck reports it DEAD;
ignore it there (the validator does), and keep the paging rule checked:

```
ignore-rule pft-diskio/PFTDiskWriteLatencyHighOther single disk: the nodestore disk is the only kind="disk" device
```

The first checks are the same as for PFTDiskWriteLatencyHigh above (`sudo pft-diskio check --interval 10`,
`sudo iotop -o -b -n 3`); the node is not affected unless the slow disk is shared with the nodestore through a
dm/md layer (then the paging rule fires too).

### PFTDiskReadLatencyHigh

The disk has averaged more than 100 ms per completed read for 10 minutes at >= 0.5 reads/s. Most nodestore reads
are served from the page cache, so this shows up as slow catch-up after a restart rather than a stopped node
(digest-only).

```bash
sudo pft-diskio check --interval 10                    # r_await vs w_await: both high = the disk, reads only = cache misses
free -m                                                # little page cache left = more reads hit the disk
sudo iotop -o -b -n 3
```

### PFTDiskSaturated

The disk has had I/O in flight at least 90 % of the time, with an average queue of at least one request, for 15
minutes. Requests wait in the queue; latency alerts usually follow (digest-only). Utilization alone is not used:
SSDs serve requests in parallel and can show 100 % with low latency.

```bash
sudo pft-diskio check --interval 10                    # util and aqu-sz
sudo iotop -o -b -n 3                                  # the process behind it
systemctl list-timers --all | head -30                 # a scheduled job (backup, fstrim, scan) running now?
```

### PFTDiskioStale

Either the newest report from the host is older than 5 minutes (the timer is not running; for the sentry, the
validator's `pft-diskio-pull@sentry.timer`), or the collector could not read an input (`pft_diskio_up 0`). The
counters stop moving, so every disk latency alert for that host is blind (digest-only).

```bash
systemctl status pft-diskio.timer pft-diskio.service   # sentry: systemctl status pft-diskio-pull@sentry.timer (validator)
journalctl -u pft-diskio.service -n 20 --no-pager      # the ERROR line names the input that failed
sudo pft-diskio check                                  # same check by hand; exit 2 = fail closed
```

A moved or renamed nodestore volume fails the run (`nodestore ... not found`): fix `NODESTORE_PATH` in
`/etc/pft-diskio.env`.

Tests: [`../alerts/diskio.tests.yml`](../alerts/diskio.tests.yml) is generated by `tests/gen_promtool_tests.py`
(`run-tests.sh` fails if it is out of date) and run with `promtool test rules`. The cases cover the page/digest
split, the min-ops guard, the threshold edge, partitions, counter resets (healthy and during a slow period), a
renamed disk, an 11-field kernel, stale reports and `up` 0.

## Live drill

[`drill/two-host-drill.sh`](drill/two-host-drill.sh) proves the whole path on both hosts with a **throwaway
dm-delay device only**: a 64 MiB loop image under `/var/tmp/pft-diskio-drill`, mapped by `dmsetup create
pft-diskio-drill` with a 200 ms write delay and a 0 ms read delay. The dm table maps only the loop device (checked
with `dmsetup deps`: major 7 only); postfiatd, its data and the host disk are never delayed.

```bash
PREFLIGHT_ONLY=1 bash diskio/drill/two-host-drill.sh          # read-only checks, changes nothing
bash diskio/drill/two-host-drill.sh 2>&1 | tee LOG            # live checkout at pushed main, ~25 min
```

| Phase | What runs | Expected |
|---|---|---|
| load | transient unit `pft-diskio-drill-load`: one 4 KiB `O_DIRECT` write, 0.1 s sleep, in a loop (~4 writes/s) | `check --interval 10`: w_await ~200 ms on the dm device, exit 1; the nodestore disk under 100 ms |
| alert | installed collectors (validator, sentry + the validator's pull) every minute | PFTDiskWriteLatencyHighOther `role="other"` (digest) pending, then firing after 5 min on both hosts |
| recovery | `dmsetup reload` with a 0 ms write delay, writes keep running | w_await < 100 ms at >= 0.5 writes/s; the alert resolves while the device is still written |
| cleanup | stop the unit, `dmsetup remove`, `losetup -d`, remove the image, `modprobe -r dm_delay` | nothing left on either host; no dm series in the textfiles |

A throwaway Prometheus (the live image, scraping the live exporter, the repo's `diskio.rules.yml` unmodified),
Alertmanager (the repo's config, only the webhook ports moved) and `ntfy_bridge.py` (as the live bridge runs it,
random throwaway ntfy topic) carry the alert: the digest receiver must hold it and the topic must stay empty. The
paging variant (`role="nodestore"`) is proven by the promtool tests only: the drill never slows the nodestore disk.
The live Prometheus also loads these rules, so a live silence scoped to PFTDisk* on `role="other"` `dm-*` devices
with `page!="yes"` (preflight: neither host has any dm device) keeps the drill out of the digest and is expired at the
end. The run ends with no live alert firing that was not firing before, both nodes full and not restarted,
`pft-integrity` PASS on both hosts and zero messages on the operator topics.

## Verify a published commit

```bash
bash diskio/fresh-clone.sh SHA [OUTDIR] 2>&1 | tee LOG   # anonymous clone of SHA; last line ends fails=N
```

It checks `SHA256SUMS` (and `logs/SHA256SUMS` when present), shellchecks every script, runs `tests/run-tests.sh`
and `tests/mutants.py` (per-mutant logs to `OUTDIR/mutants/`), uninstcheck and runbookcheck, and confirms the
recorded drill log ends `PASS fails=0` (and the dead-rule fix log, when present, `RESULT: PASS fails=0`).

## Dead digest rule on a single-disk host

Until the split above, the digest rule for non-nodestore disks shared the name PFTDiskWriteLatencyHigh with the page
rule. On a host with one disk (both of ours) it has no series, pft-rulecheck reported `pft-diskio/
PFTDiskWriteLatencyHigh` idx 1 DEAD (PFTRuleDead, digest), and `ignore-rule` could not skip it without skipping the
page rule too. [`drill/dead-rule-fix.sh`](drill/dead-rule-fix.sh) records the fix on the validator:

```bash
MODE=preflight bash diskio/drill/dead-rule-fix.sh             # read-only preflight + offline checks, no host change
bash diskio/drill/dead-rule-fix.sh 2>&1 | tee LOG             # from a clean clone at pushed main
```

| Phase | What runs | Expected |
|---|---|---|
| 0 preflight | node state, live checkout and mounted rules, `pft-rulecheck check`, pft-integrity | full; live rules = base; pft-diskio DEAD 1 |
| 1 offline | bash -n + shellcheck, `tests/run-tests.sh`, `ci/run-local.sh rules` (every alerts/*.yml), pytest of diskio/alertstats/alertcov/runbookcheck/quiet-alerts, rulecheck suite, `tests/mutants.py`, amtool routes, alertcov, runbookcheck, page set, rule identity vs the base | all ok; 0 mutants survive; only idx 1 renamed, every expr/for/labels unchanged |
| 2 deploy | fast-forward the live checkout (mounted at /etc/pft-alerts), promtool in the live image, SIGHUP pft-prometheus, `ignore-rule` in /etc/pft-rulecheck.conf, pft-integrity accept, `pft-rulecheck run` | reload ok, 5 rules healthy; DEAD 0 PARTIAL 0 IGNORED 1; PFTRuleDead for pft-diskio cleared |
| 3 end | node state and StartedAt, pft-integrity, firing alerts vs the preflight | full, never restarted, PASS, nothing new |

The sentry has no Prometheus; its pft-rulecheck checks only the sentry's own textfiles, so nothing changes there.

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes).

```
sudo ./install.sh --uninstall                 disable pft-diskio.timer, remove this host's textfile and rulecheck require line
sudo ./install.sh --pull sentry --uninstall   validator: disable pft-diskio-pull@sentry.timer, remove the pulled textfile
```

- **Disabled but kept (unit files):** `/etc/systemd/system/pft-diskio.service`, `/etc/systemd/system/pft-diskio.timer`, `/etc/systemd/system/pft-diskio-pull@.service`, `/etc/systemd/system/pft-diskio-pull@.timer`
- **Kept (settings):** `/etc/pft-diskio.env` - settings (`NODESTORE_PATH`, `PULL_SSH`), so a reinstall keeps its configuration
- **Kept (code):** `/usr/local/bin/pft-diskio`, `/usr/local/lib/pft-diskio/`, `/usr/local/lib/pft-diskio/diskio.py` - the uninstall only stops the add-on; a reinstall overwrites them

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo rm -rf /etc/pft-diskio.env /usr/local/bin/pft-diskio /usr/local/lib/pft-diskio/ /etc/systemd/system/pft-diskio.service /etc/systemd/system/pft-diskio.timer /etc/systemd/system/pft-diskio-pull@.service /etc/systemd/system/pft-diskio-pull@.timer
sudo systemctl daemon-reload
```
