# dockerdisk: where the Docker disk space goes (read-only)

The host disk alerts say *that* a disk is filling. On a Post Fiat node host most of that disk is Docker, and the
usual causes are invisible to them: unused images left by upgrades and test builds, dangling volumes from throwaway
containers removed without `-v`, stopped containers (rollback copies), build cache, and the node's own data volume
growing because `online_delete` stopped working. `pft-dockerdisk` breaks Docker storage down into those buckets every
15 minutes, exports them as node_exporter textfile metrics, and five digest-only alerts flag growth before the
disk-fill alert pages.

It is read-only by construction:

- Python standard library only. The only calls are HTTP `GET`s on three Docker Engine API endpoints over the local
  socket: `/system/df`, `/info` and `/containers/<CONTAINER>/json` (`GET_ALLOW` in `pft_dockerdisk.py`). Any other
  path is refused before a byte is sent (test `test_nc1_request_outside_allowlist_is_refused_before_sending`).
- Every request has a timeout (`DOCKER_TIMEOUT`, default 60 s; `/system/df` takes ~1-2 s on these hosts).
- It never prunes, removes, `exec`s into a container, restarts or reconfigures anything. Cleanup stays a manual,
  by-name decision (never `docker system prune`/`volume prune`, which would also delete a live node's anonymous
  log volume when the node container is down).
- The systemd unit runs sandboxed: `ProtectSystem=strict`, no capabilities, `RestrictAddressFamilies=AF_UNIX`,
  `IPAddressDeny=any`, `MemoryMax=128M`; it can write only the textfile directory.

## Files

| File | Purpose |
|---|---|
| `pft_dockerdisk.py` | collector: queries, classification, metrics, atomic textfile write (`report`, `metrics`, `collect`) |
| `pft-dockerdisk.sh` | `/usr/local/bin/pft-dockerdisk`: runs the helper; `pull` (validator copies the sentry's textfile) and `validate` |
| `pft-dockerdisk.env.example` | `/etc/pft-dockerdisk.env` template (root-owned KEY=VALUE, never sourced, unknown keys refused) |
| `systemd/pft-dockerdisk-collect.{service,timer}` | every 15 minutes at :02:40, both hosts |
| `systemd/pft-dockerdisk-pull@.{service,timer}` | validator only: copy `pft_dockerdisk_<peer>.prom` at :03:40 |
| `install.sh` | install / `--uninstall` / `--pull NAME` (see below) |
| `../alerts/dockerdisk.rules.yml`, `../alerts/dockerdisk.tests.yml` | 5 digest-only alert rules and their promtool tests |
| `tests/test_dockerdisk.py` | pytest: real-capture fixtures of both hosts, a fake Docker API on a unix socket, 10 negative controls |
| `tests/capture-fixture.sh` | re-captures a fixture from a live host (read-only GETs + `stat -f`, reduced to the fields read) |
| `tests/run-tests.sh` | shellcheck + ruff + pytest + promtool check/test + the PFTAlertFlapping digest-list sync test |
| `drill/install-run.sh` | the recorded two-host install (`PREFLIGHT_ONLY=1` = read-only preflight) |
| `drill/fresh-clone.sh` | anonymous public clone at a pin: hashes, offline suite, read-only live checks |
| `logs/` | published (redacted) recorded runs |

## Usage

```bash
sudo pft-dockerdisk report          # human-readable breakdown
sudo pft-dockerdisk report --json   # the same as JSON
sudo pft-dockerdisk metrics         # textfile lines on stdout
sudo pft-dockerdisk collect         # what the timer runs: write TEXTFILE_DIR/pft_dockerdisk_<HOST>.prom
```

Example (validator, 2026-12-08, from the dev capture):

```
images used         4  size 8.29 GiB  unique 8.28 GiB
images unused      12  size 6.78 GiB  unique 3.03 GiB
volumes dangling   149  size 0.09 GiB
reclaimable: images 3.03 GiB, containers 0.00 GiB, volumes 0.09 GiB, build_cache 0.00 GiB, total 3.12 GiB
node postfiatd data: volume 0.02 GiB
node postfiatd log: bind -
```

## Classification

Each object is in exactly one state, so the states of a kind add up to the kind's total (tested on both captures).

| Kind | States | Reclaimable bytes |
|---|---|---|
| images | `used`: a container (any state) uses the image id; `dangling`: no container, no tag; `unused`: no container, tagged | unique bytes (`Size - SharedSize`, never below 0) of unused + dangling images. Docker's own `Reclaimable` also counts shared layers, which a removal does not free; this is the conservative figure. |
| containers | `running` (running/restarting/paused), `stopped` | writable layers (`SizeRw`) of stopped containers |
| volumes | `in_use`: RefCount > 0 (a stopped rollback copy keeps the node's volumes in use); `dangling`: RefCount 0 | dangling volume bytes; a size of -1 (not computed) is counted in `volume_size_unknown` |
| build cache | `in_use`, `idle` | idle records that are not shared |
| node | the `CONTAINER` mounts by destination: `data` /var/lib/postfiatd/db, `config` /etc/postfiatd, `log` /var/log/postfiatd | - (a volume mount is sized; a bind mount reports `node_mount_is_volume 0` and no size) |

## Metrics

Every sample's first label is `host` (validator or sentry). The only other labels are fixed enumerations (`state`,
`kind`, `role`) and the configured node container name: no image tags, volume names or paths are exported.

| Metric | Labels | Meaning |
|---|---|---|
| `pft_dockerdisk_up` | | 1 when every API query and the statvfs succeeded (a failed run writes only `up 0`) |
| `pft_dockerdisk_query_duration_seconds` | | wall time of the API queries |
| `pft_dockerdisk_report_timestamp_seconds` | | unix time of the report |
| `pft_dockerdisk_fs_size_bytes`, `pft_dockerdisk_fs_avail_bytes` | | the filesystem holding `DockerRootDir` |
| `pft_dockerdisk_layers_bytes` | | `LayersSize` from `/system/df` |
| `pft_dockerdisk_images`, `pft_dockerdisk_image_bytes` | `state` | count / summed `Size` per state |
| `pft_dockerdisk_containers`, `pft_dockerdisk_container_rw_bytes` | `state` | count / writable-layer bytes per state |
| `pft_dockerdisk_volumes`, `pft_dockerdisk_volume_bytes` | `state` | count / known bytes per state |
| `pft_dockerdisk_volume_size_unknown` | | volumes with size -1 |
| `pft_dockerdisk_build_cache_records`, `pft_dockerdisk_build_cache_bytes` | `state` | build cache per state |
| `pft_dockerdisk_reclaimable_bytes` | `kind` = images, containers, volumes, build_cache, total | see Classification |
| `pft_dockerdisk_node_present` | `container` | 1 when the node container exists |
| `pft_dockerdisk_node_mount_is_volume` | `container`, `role` | 1 volume, 0 bind mount |
| `pft_dockerdisk_node_volume_bytes` | `container`, `role` | size of the node's volume of that role |

The textfile is ~5 KiB; above `TEXT_MAX_BYTES` (default 32768, hard limit 65000 because the exporter refuses 64 KiB
files) it is replaced by `up 0`. It is written to a temp file in the same directory, chmod 0644, then renamed.

## Alerts

`../alerts/dockerdisk.rules.yml`. The five `PFTDockerDisk*` alerts carry `notify="digest"`: Alertmanager routes them to
the digest receiver (never paged; `../alertcov` checks the routing) and the PFTAlertFlapping digest list includes them.
`PFTHostDiskAbove90` (added by `../quiet-alerts`) is `severity="critical"`, `page="yes"` and pages.

| Alert | Type | Fires when | for | First command on that host |
|---|---|---|---|---|
| `PFTDockerDiskReclaimableGrowth` (reason `reclaimable`) | growth | reclaimable total >= 4 GiB above its 24 h minimum | 30m | `sudo pft-dockerdisk report` |
| `PFTDockerDiskReclaimableGrowth` (reason `dangling_volumes`) | growth | >= 25 more dangling volumes than the 24 h minimum | 30m | `sudo pft-dockerdisk report` |
| `PFTDockerDiskReclaimableHigh` | threshold | reclaimable total >= 10% of the Docker filesystem and >= 5 GiB | 1h | `sudo pft-dockerdisk report` |
| `PFTDockerDiskNodeVolumeAboveBaseline` | baseline | node data volume >= 2x its 7-day minimum and >= 1 GiB above it | 1h | `sudo pft-dockerdisk report` |
| `PFTDockerDiskStale` | stale | newest report older than 45 min | 5m | `systemctl status pft-dockerdisk-collect.timer` |
| `PFTDockerDiskCollectorFailing` | failure | `up == 0` | 30m | `journalctl -u pft-dockerdisk-collect.service -n 50` |
| `PFTHostDiskAbove90` | threshold, pages | the filesystem holding DockerRootDir is > 90% used | 15m | `sudo pft-dockerdisk report` |

`dockerdisk.tests.yml` has 9 promtool tests with hand-computed boundaries: each alert fires at the computed minute and
not one minute earlier, and each threshold has a negative control one unit below it (4 GiB - 1 byte, +24 volumes,
5% of the filesystem, 10% but under 5 GiB, +0.7e9 bytes, under 2x, a 25-minute `up 0`). pft-rulecheck also checks
the textfile age (45m) and that both textfiles exist.

What to do: run `sudo pft-dockerdisk report` on that host and remove what you created, by name (`docker image rm
NAME`, `docker volume rm NAME` after checking `docker volume inspect`, `docker rm NAME` for a stopped copy that
`../rollbackgc` says is eligible). For the node volume alert, check `online_delete` in postfiatd.cfg and the node's
`complete_ledgers` span.

## Install

Through the fleet workflow (what `drill/install-run.sh` records): inside a `pft-maint` window,
`pft-fleet sync --addon fleet`, `--addon dockerdisk`, `--addon aptrust`, then:

```bash
sudo ./install.sh --host sentry                    # on the sentry
sudo ./install.sh --host validator                 # on the validator
# validator: PULL_SSH= in /etc/pft-dockerdisk.env (same command as pft-statewatch's), then
sudo ./install.sh --pull sentry
```

`install.sh` writes the conf if absent (HOST, CONTAINER), runs one collection through the sandboxed unit (must give
`up 1`), enables the timer, and only then appends the pft-rulecheck lines (`textfile ... 45m`, `require
pft_dockerdisk_<host>.prom`). Load the rules after both textfiles exist: list `dockerdisk.rules.yml` in
`../alerts/prometheus.yml` and `docker kill -s HUP pft-prometheus`. Afterwards accept the new files and timers:
`pft-schedaudit accept` + `collect`, `pft-jobwatch inventory`, `pft-integrity accept` on each host.

## Uninstall

```bash
sudo ./install.sh --uninstall                # each host: disable the timer, remove the textfile and its
                                             # rulecheck require line, pft-jobwatch forget
sudo ./install.sh --pull sentry --uninstall  # validator: the same for the pull timer
```

For a full removal also `sudo rm /usr/local/bin/pft-dockerdisk /etc/pft-dockerdisk.env` and
`/usr/local/lib/pft-dockerdisk/`, the four unit files, remove the `dockerdisk` rows from `../fleet/manifest.tsv` and
the rules line from `../alerts/prometheus.yml` (HUP Prometheus), then `pft-schedaudit accept` and
`pft-integrity accept`. Nothing in Docker needs undoing: the tool never created or changed anything there.

## Tests

```bash
bash dockerdisk/tests/run-tests.sh       # TMPDIR must be exec-mounted (default ~/.cache)
```

The pytest suite runs the collector against real captures of both hosts (expected values derived with `jq` from the
fixture files, commands in the test comments) and against `FakeDocker`, a Docker API stand-in on a real unix socket
that records every request line. Negative controls, each asserting its own error text: request outside the
allowlist (nothing sent), socket missing, timeout (1 s against a hanging server), HTTP 500, non-JSON body, textfile
over `TEXT_MAX_BYTES`, conf not root-owned, bad conf values, node container missing (reported, not failed), and
`metrics` failing without writing. The pull tests refuse a file with the wrong host label and keep the old copy.
