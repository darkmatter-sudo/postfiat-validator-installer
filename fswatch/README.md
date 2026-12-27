# fswatch — filesystem health monitor (pft-fswatch)

Pages when a filesystem a node writes to becomes unusable while `df -h` still looks fine: a **read-only remount**,
an **ext4 error** that shut the filesystem down under `errors=remount-ro`, or **inode exhaustion**. Read-only: it
reads `/proc/self/mountinfo`, `/proc/stat` (boot time), `statvfs()` of each mount and `/sys/fs/ext4/<dev>/`, and
writes nothing but its textfile. Python 3 stdlib only. It never remounts, repairs or touches postfiatd.

```bash
sudo pft-fswatch check                     # table; exit 0 clean, 1 findings, 2 an input unreadable (fail closed)
sudo pft-fswatch check --format json
sudo pft-fswatch check --write             # what the timer runs: also writes TEXTFILE_DIR/pft_fswatch_HOST.prom
sudo pft-fswatch pull --host sentry        # validator: copy and validate the sentry's textfile (PULL_SSH)
pft-fswatch validate FILE sentry           # exit 0 if FILE is an acceptable pft_fswatch textfile for host sentry
bash fswatch/tests/run-tests.sh            # offline: shellcheck, ruff, pytest on fixtures, promtool
python3 -u fswatch/tests/mutants.py [OUT]  # mutation check (collector, pull and alert rules)
```

Scope next to [kernwatch](../kernwatch/): kernwatch alerts on `EXT4-fs error` *log lines* as they happen (digest
only, and only while the journal keeps them); fswatch reports the *state* — which filesystem is read-only or shut
down right now, the superblock's error counter (it survives reboots until `e2fsck` clears it) and inode use — and
pages on it.

## Install

On each host (`--host` = the metric label, never a hostname), then the pull on the validator (the host that runs
[`../alerts`](../alerts/)):

```bash
sudo ./install.sh --host validator          # validator
sudo ./install.sh --host sentry             # sentry
# validator: add PULL_SSH to /etc/pft-fswatch.env (see pft-fswatch.env.example), then
sudo ./install.sh --pull sentry
sudo pft-integrity accept --reason "pft-fswatch installed"
```

Install order matters: the sentry's collector must have written its textfile before the validator's first pull.
`install.sh` runs one collection (or pull) through the unit and stops if it fails, so a broken install never leaves
a timer running. The rules are in [`../alerts/fswatch.rules.yml`](../alerts/fswatch.rules.yml) and listed in
[`../alerts/prometheus.yml`](../alerts/prometheus.yml); if `/etc/pft-rulecheck.conf` exists, the installer appends
the textfile age line (15 min) and one `require pft_fswatch_HOST.prom` per host.

| File | Role |
|---|---|
| `fswatch.py` | collector, `pull`, `validate` (installed as `/usr/local/lib/pft-fswatch/fswatch.py`) |
| `pft-fswatch.sh` | `/usr/local/bin/pft-fswatch`: `python3 -I` wrapper |
| `pft-fswatch.env.example` | `/etc/pft-fswatch.env` template (root-owned, KEY=VALUE, never sourced, unknown keys refused) |
| `systemd/pft-fswatch.service`, `.timer` | collection every 2 min (even minutes at :40) |
| `systemd/pft-fswatch-pull@.service`, `.timer` | validator: copy peer `%i`'s textfile every 2 min (odd minutes at :10) |
| `tests/` | fixtures, pytest suite, promtool test generator, mutants, `run-tests.sh` |

### Why the collector unit has no mount sandboxing

`pft-fswatch.service` uses no `ProtectSystem=`, `ProtectHome=`, `PrivateTmp=`, `PrivateDevices=`, `ReadWritePaths=`
or other option that gives the unit its own mount namespace: inside one, systemd's read-only bind mounts would show up
as read-only mounts (false pages) and the host's own mount flags would be hidden. It is hardened with what leaves the
mount table alone: `NoNewPrivileges`, a capability set of only `CAP_DAC_READ_SEARCH`, no IP or non-UNIX sockets,
`SystemCallFilter=@system-service ~@mount`, `MemoryDenyWriteExecute`, `RestrictNamespaces`. The pull unit (ssh, no
mount reads) keeps the full sandbox of the other add-ons' pull units.

## How collection works

1. Every mount of a watched type (`FSTYPES`, default `ext4,ext3,ext2,xfs,btrfs,vfat`) in `/proc/self/mountinfo`;
   mountpoints are unescaped (`\040` = space). A mount is **read-only** if its per-mount options *or* its superblock
   options contain `ro` (an `errors=remount-ro` remount sets the superblock flag, a `mount -o remount,ro` of a bind
   only the per-mount flag).
2. One `statvfs()` per **device** (a bind mount of `/` is the same filesystem): inodes total/free and the used ratio
   (no ratio for filesystems that report 0 inodes, e.g. vfat).
3. For ext4: `errors_count`, `first_error_time`, `last_error_time` from `/sys/fs/ext4/<dev>/`.
   **error_readonly**: on kernels with "don't set SB_RDONLY after filesystem errors" (6.7+, backported to Ubuntu
   5.15.0-217, the kernel both hosts run) an ext4 error under `errors=remount-ro` shuts the filesystem down — every
   write fails with `EROFS` — but mountinfo, `statvfs()` flags and `/proc/fs/ext4/<dev>/options` still say `rw`.
   fswatch therefore reports a filesystem as error_readonly when its superblock options carry `errors=remount-ro`
   and `last_error_time >= btime` (an error since this boot). An older error stays in the counter (`EXT4_ERRORS`
   finding) but is not error_readonly: the reboot remounted the filesystem writable.
4. Fail closed: if mountinfo, `/proc/stat`, any `statvfs()` or any ext4 sysfs folder cannot be read, the run still
   reports everything else, sets `pft_fswatch_up 0` and `pft_fswatch_read_errors N`, and exits 2 (the unit fails).
   No watched mount at all is also exit 2. Findings alone are exit 1, which the unit treats as success
   (`SuccessExitStatus=1`): the alerts carry them.
5. The textfile is written atomically (temp file in the same dir, `chmod 0644`, `rename`).

`pull` runs `PULL_SSH cat -- REMOTE_DIR/pft_fswatch_NAME.prom` (timeout `PULL_TIMEOUT`, 20 s), refuses files over
`MAX_BYTES` (65536), non-UTF-8 input, any line that is not a `pft_fswatch_*` sample or HELP/TYPE line, any sample whose
first label is not `host="NAME"`, and files without `pft_fswatch_up` or `pft_fswatch_collect_timestamp_seconds`, then
renames it into place. A refused or failed pull keeps the previous copy, so the peer goes stale (PFTFswatchStale)
instead of silently changing. It refuses to pull over the host's own label.

## Metrics (`pft_fswatch_HOST.prom`, label `host` = validator | sentry, never a hostname)

| Metric | Labels | Meaning |
|---|---|---|
| `pft_fswatch_up` | host | 1 if every input was read |
| `pft_fswatch_collect_timestamp_seconds` | host | time of the last run |
| `pft_fswatch_read_errors` | host | inputs that could not be read |
| `pft_fswatch_readonly` | host, mountpoint, device, fstype, expected | 1 if the mount or its superblock is ro; `expected="yes"` for `EXPECTED_RO` mounts |
| `pft_fswatch_inodes`, `pft_fswatch_inodes_free` | host, device, fstype, mountpoint | inode counts per filesystem |
| `pft_fswatch_inodes_used_ratio` | same | used share 0..1 (absent if the filesystem reports 0 inodes) |
| `pft_fswatch_ext4_errors` | same | superblock error count |
| `pft_fswatch_ext4_first_error_time_seconds`, `pft_fswatch_ext4_last_error_time_seconds` | same | 0 = none |
| `pft_fswatch_error_readonly` | same | 1 = ext4 error since boot under `errors=remount-ro` |

## Alerts

[`../alerts/fswatch.rules.yml`](../alerts/fswatch.rules.yml), routed by the quiet-alerts policy (item 3, disk
unusable): the first two page, the others go to the daily digest.

| Alert | Fires when | Route | First check (on the host in the `host` label) |
|---|---|---|---|
| PFTFsReadOnly | a non-expected mount is ro, or a filesystem is error_readonly, for 5 min | page | `sudo pft-fswatch check`, then `sudo dmesg -T \| grep -i ext4` |
| PFTInodesLow | inode use >= 90 % for 15 min | page | `df -i`, then `sudo find MOUNTPOINT -xdev -type d -size +1M` |
| PFTFsErrorsIncreased | the ext4 error count grew within 30 min | digest | `sudo pft-fswatch check --format json`, then `sudo dmesg -T \| grep -i ext4` |
| PFTFswatchStale | newest report older than 10 min, or `up` 0, for 10 min | digest | `systemctl status pft-fswatch.timer` (sentry: `systemctl status pft-fswatch-pull@sentry.timer` on the validator), `journalctl -u pft-fswatch.service -n 20` |

What to do: `sudo pft-fswatch check` on the host. Read-only / error_readonly: `sudo dmesg -T | grep -i ext4`; the fix is
a maintenance window with `e2fsck` on the unmounted device (for the root filesystem: from a rescue boot), never a
plain `mount -o remount,rw`. Inodes: `df -i`, then find directories with many entries
(`sudo find MOUNTPOINT -xdev -type d -size +1M`). Stale: `systemctl status pft-fswatch.timer` (or
`pft-fswatch-pull@sentry.timer` on the validator) and `journalctl -u pft-fswatch.service`.

Tests: [`../alerts/fswatch.tests.yml`](../alerts/fswatch.tests.yml) is generated by `tests/gen_promtool_tests.py`
(`run-tests.sh` fails if it is out of date) and run with `promtool test rules`.

## Live drill

[`drill/two-host-drill.sh`](drill/two-host-drill.sh) proves the whole path on both hosts with **throwaway loop ext4
images only** (8 MiB each under `/var/tmp/pft-fswatch-drill`, mounted `nodev,nosuid,noexec,errors=remount-ro` under
`/mnt/pft-fswatch-drill/`); postfiatd, its data and the host filesystems are never touched.

```bash
PREFLIGHT_ONLY=1 bash fswatch/drill/two-host-drill.sh          # read-only checks, changes nothing
bash fswatch/drill/two-host-drill.sh 2>&1 | tee LOG            # live checkout at pushed main, ~35 min
```

| Image | Fault | Expected |
|---|---|---|
| `inodes` (128 inodes) | empty files until `ENOSPC` | `inodes_used_ratio` 1 -> PFTInodesLow (page) after 15 min |
| `ro` | `mount -o remount,ro` | `readonly{expected="no"}` 1 -> PFTFsReadOnly (page) after 5 min |
| `err` | `echo 1 > /sys/fs/ext4/<loop>/trigger_fs_error` | mountinfo still `rw`, writes `EROFS`; `error_readonly` 1 -> PFTFsReadOnly, `ext4_errors` up -> PFTFsErrorsIncreased (digest) |

The installed collectors (and the validator's pull of the sentry) report the faults; a throwaway Prometheus (the live
image, scraping the live exporter, the repo's `fswatch.rules.yml` unmodified), Alertmanager (the repo's config, only
the webhook ports moved) and `ntfy_bridge.py` (as the live bridge runs it) deliver the pages to a random throwaway
ntfy topic. Recovery (files removed, `remount,rw`, `umount` + `e2fsck -fy` + mount) must bring every value back and
deliver the `[RESOLVED]` messages; then the images are removed. The live Prometheus must not have the fswatch rules
loaded during the drill (preflight check), kernwatch's records of the injected error are silenced (class `fs`), and the
run ends with both nodes full and not restarted, `pft-integrity` PASS on both hosts and zero messages on the operator
topics.

## Verify a published commit

```bash
bash fswatch/fresh-clone.sh SHA [OUTDIR] 2>&1 | tee LOG   # anonymous clone of SHA; last line ends fails=N
```

It checks `SHA256SUMS` (and `logs/SHA256SUMS` when present), shellchecks every script, runs `tests/run-tests.sh`
and `tests/mutants.py` (per-mutant logs to `OUTDIR/mutants/`), uninstcheck and runbookcheck, and confirms the
recorded drill log ends `PASS fails=0`.

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes).

```
sudo ./install.sh --uninstall                 disable pft-fswatch.timer, remove this host's textfile and rulecheck require line
sudo ./install.sh --pull sentry --uninstall   validator: disable pft-fswatch-pull@sentry.timer, remove the pulled textfile
```

- **Disabled but kept (unit files):** `/etc/systemd/system/pft-fswatch.service`, `/etc/systemd/system/pft-fswatch.timer`, `/etc/systemd/system/pft-fswatch-pull@.service`, `/etc/systemd/system/pft-fswatch-pull@.timer`
- **Kept (settings):** `/etc/pft-fswatch.env` - settings (`PULL_SSH`), so a reinstall keeps its configuration
- **Kept (code):** `/usr/local/bin/pft-fswatch`, `/usr/local/lib/pft-fswatch/`, `/usr/local/lib/pft-fswatch/fswatch.py` - the uninstall only stops the add-on; a reinstall overwrites them

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo rm -rf /etc/pft-fswatch.env /usr/local/bin/pft-fswatch /usr/local/lib/pft-fswatch/ /etc/systemd/system/pft-fswatch.service /etc/systemd/system/pft-fswatch.timer /etc/systemd/system/pft-fswatch-pull@.service /etc/systemd/system/pft-fswatch-pull@.timer
sudo systemctl daemon-reload
```
