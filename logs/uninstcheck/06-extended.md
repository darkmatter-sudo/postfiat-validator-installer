# uninstcheck report

111 add-ons, 535 rows, open=0

| class | count |
|---|---|
| REMOVED | 116 |
| DISABLED_ONLY | 147 |
| RESTORED | 0 |
| KEPT_DOCUMENTED | 225 |
| LEFT_UNDOCUMENTED | 0 |
| UNRESOLVED | 9 |
| U0 | 0 |
| EXCLUDED | 0 |
| NA | 38 |

| add-on | installer | class | artefact | install line | uninstall line(s) | note |
|---|---|---|---|---|---|---|
| acctpolicy | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-acctpolicy` | 35 | - | - |
| acctpolicy | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-acctpolicy` | 36 | - | - |
| acctpolicy | install.sh | REMOVED | `/var/lib/pft-acctpolicy/selftest_ed25519` | 38 | 29 | - |
| acctpolicy | install.sh | REMOVED | `/var/lib/pft-acctpolicy/selftest_ed25519.pub` | 38 | 29 | - |
| alertcov | - | NA | `-` | - | - | no-host-installer |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath` | 46 | 100 | purge removes (line 100) |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/hmac.key` | 47 | 100 | purge removes (line 100) |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/id_ed25519` | 48 | 100 | purge removes (line 100) |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/id_ed25519.pub` | 48 | 100 | purge removes (line 100) |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/known_hosts` | 50 | 100 | purge removes (line 100) |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/push.conf` | 54 | 100 | purge removes (line 100) |
| alertpath | install.sh | REMOVED | `/usr/local/bin/pft-alertpath` | 56 | 87,93 | - |
| alertpath | install.sh | REMOVED | `/usr/local/lib/pft-alertpath` | 57 | 89 | - |
| alertpath | install.sh | REMOVED | `/usr/local/lib/pft-alertpath/alertpath_sink.py` | 58 | 89 | - |
| alertpath | install.sh | REMOVED | `/etc/systemd/system/pft-alertpath-push.service` | 59 | 87 | - |
| alertpath | install.sh | REMOVED | `/etc/systemd/system/pft-alertpath-push.timer` | 59 | 87 | - |
| alertpath | install.sh | REMOVED | `/etc/systemd/system/pft-alertpath-sink.service` | 59 | 87 | - |
| alertpath | install.sh | KEPT_DOCUMENTED | `/etc/pft-alertpath/ntfy.env` | 72 | 100 | purge removes (line 100) |
| alertpath | install.sh | REMOVED | `user:pftap` | 74 | 95 | - |
| alertpath | install.sh | REMOVED | `/var/lib/pft-alertpath-spool` | 76 | 96 | - |
| alertpath | install.sh | REMOVED | `/var/lib/pft-alertpath-spool/.ssh` | 76 | 96 | - |
| alertpath | install.sh | REMOVED | `/var/lib/pft-alertpath-spool/.ssh/authorized_keys` | 77 | 96 | - |
| alertpath | install.sh | REMOVED | `/etc/systemd/system/pft-alertpath-check.service` | 79 | 93 | - |
| alertpath | install.sh | REMOVED | `/etc/systemd/system/pft-alertpath-check.timer` | 79 | 93 | - |
| alerts | - | NA | `-` | - | - | no-host-installer |
| alertstats | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-alertstats` | 44 | - | - |
| alertstats | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-alertstats` | 45 | - | - |
| alertstats | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-alertstats/alertstats_build.py` | 46 | - | - |
| alertstats | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-alertstats.service` | 51 | 36 | - |
| alertstats | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-alertstats.timer` | 51 | 36 | - |
| amendments | - | NA | `-` | - | - | no-host-installer |
| apparmor | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-apparmor` | 47 | - | - |
| apparmor | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor-pull.service` | 74 | 63 | - |
| apparmor | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor-pull.timer` | 74 | 63 | - |
| apparmor | install.sh | KEPT_DOCUMENTED | `/etc/pft-apparmor.env` | 99 | - | - |
| apparmor | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor.service` | 108 | 92 | - |
| apparmor | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor.timer` | 108 | 92 | - |
| aptrust | install.sh | REMOVED | `/etc/systemd/system/pft-aptrust.service.d/pull.conf` | 75 | 59 | - |
| aptrust | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust-pull.service` | 77 | 58 | - |
| aptrust | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust-pull.timer` | 77 | 58 | - |
| aptrust | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-aptrust` | 92 | - | - |
| aptrust | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-aptrust` | 93 | - | - |
| aptrust | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-aptrust/manifest.tsv` | 93 | - | - |
| aptrust | install.sh | KEPT_DOCUMENTED | `/etc/pft-aptrust.env` | 100 | - | - |
| aptrust | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust.service` | 103 | 57 | - |
| aptrust | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust.timer` | 103 | 57 | - |
| audit | - | NA | `-` | - | - | no-host-installer |
| audittrail | pft-audittrail.sh | REMOVED | `/var/lib/pft-audittrail` | 230 | 342 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/var/lib/pft-audittrail/canary` | 231 | 342 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/var/lib/pft-audittrail/salt` | 232 | 342 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/etc/audit/rules.d/pft-audittrail.rules` | 233 | 322 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/etc/audit/rules.d/zz-pft-audittrail-immutable.rules` | 234 | 322 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/etc/systemd/system/auditd.service.d/pft-audittrail.conf` | 237 | 323 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/var/lib/pft-audittrail/rules.loaded` | 243 | 342 | - |
| audittrail | pft-audittrail.sh | REMOVED | `/etc/systemd/journald.conf.d/pft-audittrail.conf` | 246 | 322 | - |
| audittrail | pft-audittrail.sh | UNRESOLVED | `$4` | 249 | - | $4: dynamic part; reason: --key-out FILE: the operator names the file that receives the FSS verification key (0600) and moves it off-host; never a fixed host path (README apply section) |
| audittrail | pft-audittrail.sh | REMOVED | `/var/lib/pft-audittrail/state.json` | 257 | 342 | - |
| authwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-authwatch` | 50 | - | - |
| authwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-authwatch/authwatch_parse.py` | 51 | - | - |
| authwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-authwatch.env` | 55 | - | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-pull.service` | 74 | 63 | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-pull.timer` | 75 | 63 | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-digest.service` | 76 | 63 | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-digest.timer` | 77 | 63 | - |
| authwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-authwatch` | 106 | - | - |
| authwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-authwatch` | 106 | - | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch.service` | 108 | 98 | - |
| authwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch.timer` | 109 | 98 | - |
| backfill | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-backfill` | 45 | - | - |
| backfill | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-backfill` | 46 | - | - |
| backfill | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-backfill/backfill_parse.py` | 47 | - | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-pull.service` | 66 | 56 | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-pull.timer` | 66 | 56 | - |
| backfill | install.sh | KEPT_DOCUMENTED | `/etc/pft-backfill.env` | 87 | - | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-repair.service` | 96 | 81 | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-repair.timer` | 96 | 81 | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill.service` | 96 | 81 | - |
| backfill | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backfill.timer` | 96 | 81 | - |
| backup | README.md | REMOVED | `/usr/local/sbin/pft-backup.sh` | 47 | 62 | - |
| backup | README.md | REMOVED | `/etc/systemd/system/pft-backup.service` | 48 | 62 | - |
| backup | README.md | REMOVED | `/etc/systemd/system/pft-backup.timer` | 48 | 62 | - |
| backupwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-backupwatch.env` | 61 | - | - |
| backupwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-backupwatch` | 78 | - | - |
| backupwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-backupwatch/backupwatch_lib.py` | 79 | - | - |
| backupwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-backupwatch` | 81 | - | - |
| backupwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-backupwatch/replicas` | 87 | - | - |
| backupwatch | install.sh | REMOVED | `/etc/systemd/system/pft-backup.service.d/pft-backupwatch.conf` | 104 | 41 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-pull.service` | 107 | 40 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-replicate.service` | 107 | 40 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch.service` | 107 | 40 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-pull.timer` | 108 | 40 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-replicate.timer` | 108 | 40 | - |
| backupwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch.timer` | 108 | 40 | - |
| budget | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-budget` | 59 | 119 | purge removes (line 119) |
| budget | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-budget` | 60 | 119 | purge removes (line 119) |
| budget | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-budget/budget.py` | 61 | 119 | purge removes (line 119) |
| budget | install.sh | KEPT_DOCUMENTED | `/etc/pft-budget.env` | 67 | 120 | purge removes (line 120) |
| budget | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-budget-pull@.service` | 86 | 78 | purge removes (line 117) |
| budget | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-budget-pull@.timer` | 86 | 78 | purge removes (line 117) |
| budget | install.sh | KEPT_DOCUMENTED | `user:pft-budget` | 134 | 122 | purge removes (line 122) |
| budget | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-budget` | 137 | 121 | purge removes (line 121) |
| budget | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-budget-collect.service` | 138 | 107 | purge removes (line 117) |
| budget | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-budget-collect.timer` | 138 | 107 | purge removes (line 117) |
| budget | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-budget-sampler.service` | 138 | 107 | purge removes (line 117) |
| bundle | - | NA | `-` | - | - | no-host-installer |
| cfglint | - | NA | `-` | - | - | no-host-installer |
| ci | - | NA | `-` | - | - | no-host-installer |
| cluster | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-cluster` | 38 | - | - |
| cluster | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-cluster-pull.service` | 56 | 46 | - |
| cluster | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-cluster-pull.timer` | 56 | 46 | - |
| cluster | install.sh | KEPT_DOCUMENTED | `/etc/pft-cluster.env` | 77 | - | - |
| cluster | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-cluster.service` | 85 | 71 | - |
| cluster | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-cluster.timer` | 85 | 71 | - |
| confine | pft-confine.sh | KEPT_DOCUMENTED | `/var/lib/pft-confine` | 366 | - | - |
| confine | pft-confine.sh | UNRESOLVED | `$EB` | 374 | - | $EB: assigned from a command substitution or argument; reason: .env.pre-confine-<id> in the compose working directory read from the container's labels at apply time; kept as the rollback source (README Uninstall (rollback)) |
| confine | pft-confine.sh | UNRESOLVED | `$WD/.env` | 374 | - | $WD: assigned from a command substitution or argument; reason: compose working directory read from the container's labels at apply time: rollback restores .env byte-for-byte and deletes docker-compose.confine.yml (README Uninstall (rollback)) |
| confine | pft-confine.sh | KEPT_DOCUMENTED | `/var/lib/pft-confine/*` | 375 | - | - |
| confine | pft-confine.sh | UNRESOLVED | `$WD/docker-compose.confine.yml` | 377 | - | $WD: assigned from a command substitution or argument; reason: compose working directory read from the container's labels at apply time: rollback restores .env byte-for-byte and deletes docker-compose.confine.yml (README Uninstall (rollback)) |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/files` | 431 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/inspect.json` | 432 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/core_pattern` | 433 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/absent` | 435 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/limits` | 437 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/kind` | 441 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/working_dir` | 441 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/service` | 442 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/etc/sysctl.d/60-pft-coredump.conf` | 507 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/etc/systemd/coredump.conf.d/60-pft-coredump.conf` | 511 | - | - |
| coredump | pft-coredump.sh | KEPT_DOCUMENTED | `/var/lib/pft-coredump/snap-*/recreated` | 532 | - | - |
| digest | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-digest` | 37 | - | - |
| digest | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-digest.service` | 39 | 32 | - |
| digest | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-digest.timer` | 39 | 32 | - |
| digest | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-digest` | 40 | - | - |
| divergence | install.sh | REMOVED | `/usr/local/bin/pft-divergence` | 41 | 26 | - |
| divergence | install.sh | KEPT_DOCUMENTED | `/etc/pft-divergence` | 43 | - | - |
| divergence | install.sh | REMOVED | `/var/lib/pft-divergence` | 43 | 28 | - |
| divergence | install.sh | KEPT_DOCUMENTED | `/opt/pft-exporter/pft_exporter.py` | 59 | - | - |
| divergence | install.sh | REMOVED | `/etc/systemd/system/pft-divergence.service` | 67 | 26 | - |
| divergence | install.sh | REMOVED | `/etc/systemd/system/pft-divergence.timer` | 67 | 26 | - |
| dnsaudit | README.md | KEPT_DOCUMENTED | `/etc/pft-dnsaudit.env` | 124 | - | - |
| dnsaudit | README.md | KEPT_DOCUMENTED | `/etc/systemd/system/pft-dnsaudit.service.d/pull.conf` | 127 | - | - |
| docdrift | - | NA | `-` | - | - | no-host-installer |
| dockerd | pft-dockerd.sh | KEPT_DOCUMENTED | `/var/lib/pft-dockerd` | 301 | - | - |
| dockerd | pft-dockerd.sh | KEPT_DOCUMENTED | `/var/lib/pft-dockerd/daemon.json.*` | 302 | - | - |
| dockerd | pft-dockerd.sh | KEPT_DOCUMENTED | `/var/lib/pft-dockerd/last-backup` | 303 | - | - |
| dockerd | pft-dockerd.sh | REMOVED | `/etc/docker/daemon.json` | 310 | 272 | - |
| dockerd | pft-dockerd.sh | KEPT_DOCUMENTED | `/etc/audit/rules.d/pft-dockerd.rules` | 322 | - | - |
| dockerdisk | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-dockerdisk` | 49 | - | - |
| dockerdisk | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-dockerdisk` | 50 | - | - |
| dockerdisk | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-dockerdisk/pft_dockerdisk.py` | 51 | - | - |
| dockerdisk | install.sh | KEPT_DOCUMENTED | `/etc/pft-dockerdisk.env` | 58 | - | - |
| dockerdisk | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-dockerdisk-pull@.service` | 77 | 69 | - |
| dockerdisk | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-dockerdisk-pull@.timer` | 77 | 69 | - |
| dockerdisk | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-dockerdisk-collect.service` | 104 | 91 | - |
| dockerdisk | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-dockerdisk-collect.timer` | 104 | 91 | - |
| dockeruser | - | NA | `-` | - | - | no-host-installer |
| domain-rerun | - | NA | `-` | - | - | no-host-installer |
| egress | pft-egress.sh | UNRESOLVED | `$PFT_EGRESS_NOW_FILE` | 74 | - | $PFT_EGRESS_NOW_FILE: dynamic part; reason: test-only fake clock file set by the offline tests; unset on hosts |
| egress | pft-egress.sh | UNRESOLVED | `$s` | 191 | - | $s: assigned from a command substitution or argument; reason: self_path(): /usr/local/sbin/pft-egress on hosts ($0 in tests); kept by rollback and named in README Uninstall (rollback) |
| egress | pft-egress.sh | DISABLED_ONLY | `/etc/systemd/system/pft-egress-reapply@.service` | 193 | 240 | - |
| egress | pft-egress.sh | DISABLED_ONLY | `/etc/systemd/system/pft-egress-reapply@.timer` | 203 | 240 | - |
| egress | pft-egress.sh | KEPT_DOCUMENTED | `/var/lib/pft-egress/*` | 260 | - | - |
| egress | pft-egress.sh | KEPT_DOCUMENTED | `/var/lib/pft-egress` | 304 | - | - |
| exporter | README.md | REMOVED | `/opt/pft-exporter/pft_exporter.py` | 15 | 30 | - |
| exporter | README.md | REMOVED | `/etc/systemd/system/pft-exporter.service` | 16 | 29 | - |
| feewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-feewatch` | 36 | - | - |
| feewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-feewatch` | 37 | - | - |
| feewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-feewatch/feewatch_parse.py` | 38 | - | - |
| feewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch-pull@.service` | 58 | 47 | - |
| feewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch-pull@.timer` | 58 | 47 | - |
| feewatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-feewatch` | 82 | - | - |
| feewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch@.service` | 83 | 72 | - |
| feewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch@.timer` | 83 | 72 | - |
| fleet | install.sh | KEPT_DOCUMENTED | `/usr/local/sbin/pft-fleet` | 27 | - | - |
| fleet | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fleet` | 28 | - | - |
| fleet | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fleet/fleet_lib.py` | 29 | - | - |
| fleet | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fleet/manifest.tsv` | 29 | - | - |
| fleet | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-fleet` | 30 | - | - |
| fleet | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fleet.service` | 32 | 17 | - |
| fleet | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fleet.timer` | 32 | 17 | - |
| fwaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit-pull.service` | 72 | 58 | - |
| fwaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit-pull.timer` | 72 | 58 | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-fwaudit` | 90 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fwaudit` | 91 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fwaudit/policy` | 91 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fwaudit/fwaudit_eval.py` | 92 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fwaudit/policy/sentry.policy` | 93 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-fwaudit/policy/validator.policy` | 93 | - | - |
| fwaudit | install.sh | KEPT_DOCUMENTED | `/etc/pft-fwaudit.env` | 104 | - | - |
| fwaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit.service` | 107 | 57 | - |
| fwaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit.timer` | 107 | 57 | - |
| health | - | NA | `-` | - | - | no-host-installer |
| healthcheck | - | NA | `-` | - | - | no-host-installer |
| histarchive | install.sh | KEPT_DOCUMENTED | `/etc/pft-histarchive.env` | 81 | 60 | purge removes (line 60) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-histarchive` | 98 | 59 | purge removes (line 59) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-histarchive/histarchive.py` | 99 | 59 | purge removes (line 59) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-histarchive/lib_hashverify.py` | 100 | 59 | purge removes (line 59) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-histarchive` | 101 | 61 | purge removes (line 61) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-histarchive/replica` | 106 | 61 | purge removes (line 61) |
| histarchive | install.sh | KEPT_DOCUMENTED | `user:pft-histarchive` | 115 | 62 | purge removes (line 62) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-histarchive/outbox` | 118 | 61 | purge removes (line 61) |
| histarchive | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-histarchive/archive` | 124 | 61 | purge removes (line 61) |
| histarchive | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive-periodic.service` | 138 | 48 | purge removes (line 57) |
| histarchive | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive-periodic.timer` | 138 | 48 | purge removes (line 57) |
| histarchive | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive.service` | 138 | 48 | purge removes (line 57) |
| imagescan | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-imagescan` | 51 | - | - |
| imagescan | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-imagescan` | 52 | - | - |
| imagescan | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-imagescan/imagescan_lib.py` | 53 | - | - |
| imagescan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan-pull.service` | 72 | 62 | - |
| imagescan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan-pull.timer` | 72 | 62 | - |
| imagescan | install.sh | KEPT_DOCUMENTED | `/etc/pft-imagescan.env` | 100 | - | - |
| imagescan | install.sh | REMOVED | `/etc/systemd/system/pft-imagescan-heal.service` | 103 | 90 | - |
| imagescan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan.service` | 103 | 89 | - |
| imagescan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan.timer` | 103 | 89 | - |
| integrity | README.md | REMOVED | `/usr/local/bin/pft-integrity` | 13 | 84 | - |
| integrity | README.md | REMOVED | `/etc/systemd/system/pft-integrity.service` | 60 | 84 | - |
| integrity | README.md | REMOVED | `/etc/systemd/system/pft-integrity.timer` | 60 | 84 | - |
| internals | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-internals` | 51 | - | - |
| internals | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-internals` | 52 | - | - |
| internals | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-internals/internals_parse.py` | 53 | - | - |
| internals | install.sh | KEPT_DOCUMENTED | `/etc/pft-internals.env` | 58 | - | - |
| internals | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-internals-pull@.service` | 75 | 67 | - |
| internals | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-internals-pull@.timer` | 75 | 67 | - |
| internals | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-internals` | 99 | - | - |
| internals | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-internals@.service` | 100 | 90 | - |
| internals | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-internals@.timer` | 100 | 90 | - |
| jobwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-jobwatch` | 42 | - | - |
| jobwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-jobwatch/jobwatch_lib.py` | 43 | - | - |
| jobwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-jobwatch.env` | 47 | - | - |
| jobwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch-pull.service` | 72 | 61 | - |
| jobwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch-pull.timer` | 73 | 61 | - |
| jobwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-jobwatch` | 96 | - | - |
| jobwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch.service` | 98 | 88 | - |
| jobwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch.timer` | 99 | 88 | - |
| kernwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-kernwatch` | 42 | - | - |
| kernwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-kernwatch/kernwatch_parse.py` | 43 | - | - |
| kernwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-kernwatch/catalogue.tsv` | 44 | - | - |
| kernwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-kernwatch.env` | 49 | - | - |
| kernwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch-pull.service` | 74 | 63 | - |
| kernwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch-pull.timer` | 75 | 63 | - |
| kernwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-kernwatch` | 93 | - | - |
| kernwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch.service` | 95 | 85 | - |
| kernwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch.timer` | 96 | 85 | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-escrow.service` | 61 | 53 | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-escrow.timer` | 61 | 53 | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-pull.service` | 61 | 53 | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-pull.timer` | 61 | 53 | - |
| keyescrow | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-keyescrow` | 84 | - | - |
| keyescrow | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-keyescrow` | 85 | - | - |
| keyescrow | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-keyescrow/keyescrow_tar.py` | 86 | - | - |
| keyescrow | install.sh | KEPT_DOCUMENTED | `/etc/pft-keyescrow.env` | 91 | - | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow.service` | 101 | 53 | - |
| keyescrow | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow.timer` | 101 | 53 | - |
| kmod | install.sh | REMOVED | `/etc/systemd/system/pft-kmod.service.d/pull.conf` | 62 | 47 | - |
| kmod | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-kmod` | 72 | - | - |
| kmod | install.sh | KEPT_DOCUMENTED | `/etc/pft-kmod.env` | 78 | - | - |
| kmod | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kmod.service` | 81 | 46 | - |
| kmod | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-kmod.timer` | 81 | 46 | - |
| limitwatch | install.sh | REMOVED | `/etc/systemd/system/pft-limitwatch-pull.service` | 73 | 55 | - |
| limitwatch | install.sh | REMOVED | `/etc/systemd/system/pft-limitwatch-pull.timer` | 73 | 55 | - |
| limitwatch | install.sh | REMOVED | `/usr/local/bin/pft-limitwatch` | 89 | 59 | - |
| limitwatch | install.sh | REMOVED | `/usr/local/lib/pft-limitwatch` | 90 | 61 | - |
| limitwatch | install.sh | REMOVED | `/usr/local/lib/pft-limitwatch/limitwatch_lib.py` | 91 | 61 | - |
| limitwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-limitwatch.env` | 99 | - | - |
| limitwatch | install.sh | REMOVED | `/etc/systemd/system/pft-limitwatch.service` | 103 | 55 | - |
| limitwatch | install.sh | REMOVED | `/etc/systemd/system/pft-limitwatch.timer` | 103 | 55 | - |
| logs | - | NA | `-` | - | - | no-host-installer |
| logscan | - | NA | `-` | - | - | no-host-installer |
| logship | pft-logship.sh | REMOVED | `/etc/pft-logship/tls` | 285 | 402 | - |
| logship | pft-logship.sh | REMOVED | `/usr/local/sbin/pft-logship-dockerlog` | 307 | 394 | - |
| logship | pft-logship.sh | REMOVED | `/usr/local/sbin/pft-logship` | 315 | 394 | - |
| maint | install.sh | KEPT_DOCUMENTED | `/etc/pft-maint` | 29 | 51 | purge removes (line 51) |
| maint | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-maint` | 30 | 51 | purge removes (line 51) |
| maint | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-maint/locks` | 30 | 51 | purge removes (line 51) |
| maint | install.sh | KEPT_DOCUMENTED | `/etc/pft-maint/maint.conf` | 32 | 51 | purge removes (line 51) |
| maint | install.sh | KEPT_DOCUMENTED | `/etc/pft-maint/ntfy.env` | 36 | 51 | purge removes (line 51) |
| maint | install.sh | REMOVED | `/usr/local/bin/pft-maint` | 38 | 49 | - |
| maint | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-watchdog` | 40 | - | - |
| maint | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/postfiat-monitor` | 41 | - | - |
| maint | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-integrity` | 42 | - | - |
| maint | install.sh | REMOVED | `/etc/systemd/system/pft-maint-tick.service` | 43 | 49 | - |
| maint | install.sh | REMOVED | `/etc/systemd/system/pft-maint-tick.timer` | 43 | 49 | - |
| memtrend | install.sh | REMOVED | `/usr/local/bin/pft-memtrend` | 65 | 41 | - |
| memtrend | install.sh | REMOVED | `/etc/systemd/system/pft-memtrend.service` | 66 | 41 | - |
| memtrend | install.sh | REMOVED | `/etc/systemd/system/pft-memtrend.timer` | 67 | 41 | - |
| metamon | install.sh | REMOVED | `/usr/local/bin/pft-metamon` | 41 | 23 | - |
| migrate | - | NA | `-` | - | - | no-host-installer |
| monitor | install-monitor.sh | REMOVED | `/usr/local/bin/postfiat-monitor` | 60 | 32 | - |
| monitor | install-monitor.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-push` | 64 | - | - |
| monitor | install-monitor.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py` | 70 | - | - |
| monitor | install-monitor.sh | KEPT_DOCUMENTED | `/var/lib/pft-push` | 73 | - | - |
| monitor | install-monitor.sh | REMOVED | `/etc/systemd/system/postfiat-monitor.service` | 74 | 32 | - |
| monitor | install-monitor.sh | REMOVED | `/etc/systemd/system/postfiat-monitor.timer` | 75 | 32 | - |
| monitor | install-monitor.sh | KEPT_DOCUMENTED | `/etc/postfiat-monitor.env` | 80 | - | - |
| mounts | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-mounts` | 37 | - | - |
| mounts | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-mounts-pull.service` | 55 | 45 | - |
| mounts | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-mounts-pull.timer` | 55 | 45 | - |
| mounts | install.sh | KEPT_DOCUMENTED | `/etc/pft-mounts.env` | 79 | - | - |
| mounts | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-mounts.service` | 86 | 73 | - |
| mounts | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-mounts.timer` | 86 | 73 | - |
| ntfyaudit | install.sh | REMOVED | `/usr/local/lib/pft-ntfyaudit` | 47 | 40 | - |
| ntfyaudit | install.sh | REMOVED | `/usr/local/lib/pft-ntfyaudit/redact_ntfyaudit.py` | 48 | 39 | - |
| ntfyaudit | install.sh | REMOVED | `/etc/pft-ntfyaudit` | 51 | 40 | - |
| ntfyaudit | install.sh | REMOVED | `/etc/pft-ntfyaudit/context.json` | 54 | 39 | - |
| patch | install.sh | REMOVED | `/usr/local/sbin/pft-patch` | 22 | 17 | - |
| patch | install.sh | KEPT_DOCUMENTED | `/etc/pft-patch` | 25 | - | - |
| patch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-patch/run` | 25 | - | - |
| patch | install.sh | KEPT_DOCUMENTED | `/etc/pft-patch/hosts.conf` | 26 | - | - |
| patch | install.sh | REMOVED | `/etc/systemd/system/pft-patch-resume.service` | 27 | 17 | - |
| peers | - | NA | `-` | - | - | no-host-installer |
| peertls | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peertls-pull.service` | 72 | 58 | - |
| peertls | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peertls-pull.timer` | 72 | 58 | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-peertls` | 88 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-peertls-fix` | 89 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peertls` | 90 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peertls/policy` | 90 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peertls/peertls_eval.py` | 91 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peertls/policy/sentry.policy` | 92 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peertls/policy/validator.policy` | 92 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/etc/pft-peertls.env` | 103 | - | - |
| peertls | install.sh | KEPT_DOCUMENTED | `/etc/pft-peertls.targets` | 108 | - | - |
| peertls | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peertls.service` | 114 | 57 | - |
| peertls | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peertls.timer` | 114 | 57 | - |
| peerwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-peerwatch` | 51 | - | - |
| peerwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peerwatch` | 52 | - | - |
| peerwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-peerwatch/peerwatch_parse.py` | 53 | - | - |
| peerwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-peerwatch.env` | 58 | - | - |
| peerwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch-pull@.service` | 75 | 67 | - |
| peerwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch-pull@.timer` | 75 | 67 | - |
| peerwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-peerwatch` | 99 | - | - |
| peerwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch@.service` | 100 | 90 | - |
| peerwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch@.timer` | 100 | 90 | - |
| pr815-review | - | NA | `-` | - | - | no-host-installer |
| pr817-review | - | NA | `-` | - | - | no-host-installer |
| privesc | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-privesc` | 43 | - | - |
| privesc | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-privesc` | 44 | - | - |
| privesc | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-privesc/privesc_classify.py` | 45 | - | - |
| privesc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-privesc-pull.service` | 64 | 54 | - |
| privesc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-privesc-pull.timer` | 64 | 54 | - |
| privesc | install.sh | KEPT_DOCUMENTED | `/etc/pft-privesc.env` | 90 | - | - |
| privesc | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-privesc` | 93 | - | - |
| privesc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-privesc.service` | 98 | 82 | - |
| privesc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-privesc.timer` | 98 | 82 | - |
| pubscan | - | NA | `-` | - | - | no-host-installer |
| purgefix | - | NA | `-` | - | - | no-host-installer |
| quiet-alerts | - | NA | `-` | - | - | no-host-installer |
| rebuild | - | NA | `-` | - | - | no-host-installer |
| repoguard | - | NA | `-` | - | - | no-host-installer |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-resolvers/backup/files` | 317 | - | - |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-resolvers/backup/manifest.tsv` | 324 | - | - |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-resolvers/backup/resolvers.pre` | 325 | - | - |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-resolvers/backup/container.pre` | 326 | - | - |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-resolvers/backup/container-resolv.new` | 335 | - | - |
| resolvers | pft-resolvers.sh | KEPT_DOCUMENTED | `/var/lib/pft-egress/*` | 339 | - | - |
| resources | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-resources-pull` | 41 | - | - |
| resources | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-resources-pull@.service` | 44 | 33 | - |
| resources | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-resources-pull@.timer` | 44 | 33 | - |
| resources | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-resources` | 64 | - | - |
| resources | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-resources` | 66 | - | - |
| resources | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-resources@.service` | 67 | 56 | - |
| resources | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-resources@.timer` | 67 | 56 | - |
| resync | - | NA | `-` | - | - | no-host-installer |
| reviews | - | NA | `-` | - | - | no-host-installer |
| rollbackgc | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-rollbackgc` | 49 | - | - |
| rollbackgc | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-rollbackgc` | 50 | - | - |
| rollbackgc | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-rollbackgc/pft_rollbackgc.py` | 51 | - | - |
| rollbackgc | install.sh | KEPT_DOCUMENTED | `/etc/pft-rollbackgc.env` | 58 | - | - |
| rollbackgc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-rollbackgc-pull@.service` | 77 | 69 | - |
| rollbackgc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-rollbackgc-pull@.timer` | 77 | 69 | - |
| rollbackgc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-rollbackgc-collect.service` | 104 | 91 | - |
| rollbackgc | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-rollbackgc-collect.timer` | 104 | 91 | - |
| rollout | README.md | KEPT_DOCUMENTED | `/etc/pft-rollout/hosts.conf` | 33 | - | - |
| roundwatch | install.sh | REMOVED | `/usr/local/lib/pft-roundwatch` | 76 | 96 | - |
| roundwatch | install.sh | REMOVED | `/usr/local/bin/pft-roundwatch` | 77 | 94 | - |
| roundwatch | install.sh | REMOVED | `/usr/local/lib/pft-roundwatch/roundwatch.py` | 78 | 94 | - |
| roundwatch | install.sh | REMOVED | `/usr/local/lib/pft-roundwatch/wsclient.py` | 79 | 94 | - |
| roundwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-roundwatch` | 81 | - | - |
| roundwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-roundwatch.env` | 83 | - | - |
| roundwatch | install.sh | REMOVED | `/etc/systemd/system/pft-roundwatch-pull@.service` | 116 | 94 | - |
| roundwatch | install.sh | REMOVED | `/etc/systemd/system/pft-roundwatch-pull@.timer` | 117 | 94 | - |
| roundwatch | install.sh | REMOVED | `/etc/systemd/system/pft-roundwatch@.service` | 144 | 94 | - |
| rpcauthz | - | NA | `-` | - | - | no-host-installer |
| rpcbudget | - | NA | `-` | - | - | no-host-installer |
| rulecheck | install.sh | REMOVED | `/etc/systemd/system/pft-rulecheck-pull.service` | 53 | 43 | - |
| rulecheck | install.sh | REMOVED | `/etc/systemd/system/pft-rulecheck-pull.timer` | 53 | 43 | - |
| rulecheck | install.sh | REMOVED | `/usr/local/bin/pft-rulecheck` | 72 | 64 | - |
| rulecheck | install.sh | REMOVED | `/usr/local/lib/pft-rulecheck` | 73 | 66 | - |
| rulecheck | install.sh | REMOVED | `/usr/local/lib/pft-rulecheck/rulecheck_lib.py` | 74 | 66 | - |
| rulecheck | install.sh | KEPT_DOCUMENTED | `/etc/pft-rulecheck.env` | 78 | - | - |
| rulecheck | install.sh | KEPT_DOCUMENTED | `/etc/pft-rulecheck.conf` | 86 | - | - |
| rulecheck | install.sh | REMOVED | `/etc/systemd/system/pft-rulecheck.service` | 92 | 64 | - |
| rulecheck | install.sh | REMOVED | `/etc/systemd/system/pft-rulecheck.timer` | 92 | 64 | - |
| runbookcheck | - | NA | `-` | - | - | no-host-installer |
| schedaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-schedaudit` | 46 | - | - |
| schedaudit | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-schedaudit/schedaudit_lib.py` | 47 | - | - |
| schedaudit | install.sh | KEPT_DOCUMENTED | `/etc/pft-schedaudit.env` | 51 | - | - |
| schedaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit-pull.service` | 76 | 65 | - |
| schedaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit-pull.timer` | 77 | 65 | - |
| schedaudit | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-schedaudit` | 103 | - | - |
| schedaudit | install.sh | KEPT_DOCUMENTED | `/etc/pft-schedaudit.allow` | 106 | - | - |
| schedaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit.service` | 113 | 95 | - |
| schedaudit | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit.timer` | 114 | 95 | - |
| seccomp | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-seccomp` | 50 | - | - |
| seccomp | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-seccomp` | 51 | - | - |
| seccomp | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-seccomp/syscall-table.tsv` | 60 | - | - |
| seccomp | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp-pull.service` | 87 | 76 | - |
| seccomp | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp-pull.timer` | 87 | 76 | - |
| seccomp | install.sh | KEPT_DOCUMENTED | `/etc/pft-seccomp.env` | 112 | - | - |
| seccomp | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp.service` | 121 | 105 | - |
| seccomp | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp.timer` | 121 | 105 | - |
| secrets | - | NA | `-` | - | - | no-host-installer |
| selfheal | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-selfheal` | 51 | - | - |
| selfheal | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-selfheal` | 52 | - | - |
| selfheal | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-selfheal/selfheal_decide.py` | 53 | - | - |
| selfheal | install.sh | KEPT_DOCUMENTED | `/etc/pft-selfheal.env` | 58 | - | - |
| selfheal | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal-pull@.service` | 76 | 68 | - |
| selfheal | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal-pull@.timer` | 76 | 68 | - |
| selfheal | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-selfheal` | 101 | - | - |
| selfheal | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal@.service` | 102 | 91 | - |
| selfheal | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal@.timer` | 102 | 91 | - |
| shutdown | - | NA | `-` | - | - | no-host-installer |
| silencewatch | install.sh | REMOVED | `/usr/local/bin/pft-silencewatch` | 49 | 33 | - |
| silencewatch | install.sh | REMOVED | `/etc/systemd/system/pft-silencewatch.service` | 50 | 32 | - |
| silencewatch | install.sh | REMOVED | `/etc/systemd/system/pft-silencewatch.timer` | 50 | 32 | - |
| slo | install.sh | KEPT_DOCUMENTED | `/opt/pft-exporter/pft_exporter.py` | 19 | - | - |
| sockwatch | install.sh | REMOVED | `/etc/systemd/system/pft-sockwatch-pull.service` | 103 | 84 | - |
| sockwatch | install.sh | REMOVED | `/etc/systemd/system/pft-sockwatch-pull.timer` | 103 | 84 | - |
| sockwatch | install.sh | REMOVED | `/usr/local/bin/pft-sockwatch` | 117 | 88 | - |
| sockwatch | install.sh | REMOVED | `/etc/pft-sockwatch.env` | 122 | 91 | - |
| sockwatch | install.sh | REMOVED | `/etc/pft-sockwatch.allow` | 126 | 91 | - |
| sockwatch | install.sh | REMOVED | `/etc/systemd/system/pft-sockwatch.service` | 135 | 84 | - |
| sockwatch | install.sh | REMOVED | `/etc/systemd/system/pft-sockwatch.timer` | 135 | 84 | - |
| specdrill | - | NA | `-` | - | - | no-host-installer |
| sshban | install.sh | REMOVED | `/etc/fail2ban/jail.d/pft-sshd.local` | 49 | 38 | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-sshcrypto` | 45 | - | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-sshcrypto` | 46 | - | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-sshcrypto/sshcrypto_grade.py` | 47 | - | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-sshcrypto/hardened.conf` | 48 | - | - |
| sshcrypto | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto-pull.service` | 68 | 58 | - |
| sshcrypto | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto-pull.timer` | 68 | 58 | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/etc/pft-sshcrypto.env` | 97 | - | - |
| sshcrypto | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-sshcrypto` | 100 | - | - |
| sshcrypto | install.sh | REMOVED | `/var/lib/pft-sshcrypto/confirm_ed25519` | 102 | 87 | - |
| sshcrypto | install.sh | REMOVED | `/var/lib/pft-sshcrypto/confirm_ed25519.pub` | 102 | 87 | - |
| sshcrypto | install.sh | REMOVED | `/var/lib/pft-sshcrypto/known_hosts` | 112 | 87 | - |
| sshcrypto | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto.service` | 117 | 86 | - |
| sshcrypto | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto.timer` | 117 | 86 | - |
| statewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-statewatch` | 36 | - | - |
| statewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-statewatch` | 37 | - | - |
| statewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-statewatch/statewatch_parse.py` | 38 | - | - |
| statewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch-pull@.service` | 58 | 47 | - |
| statewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch-pull@.timer` | 58 | 47 | - |
| statewatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-statewatch` | 82 | - | - |
| statewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch@.service` | 83 | 72 | - |
| statewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch@.timer` | 83 | 72 | - |
| sysattr | - | NA | `-` | - | - | no-host-installer |
| sysctl | pft-sysctl.sh | REMOVED | `/etc/sysctl.d/90-postfiat-hardening.conf` | 306 | 337 | - |
| sysctl | pft-sysctl.sh | UNRESOLVED | `$orig` | 310 | - | $orig: dynamic part; reason: boot-override files found at apply time (a sysctl.d/ufw/apport file that resets a profile key); edited in place, backed up first with the backup list, restored by rollback |
| timesync | install.sh | REMOVED | `/usr/local/sbin/pft-timesync-pull` | 31 | 25 | - |
| timesync | install.sh | REMOVED | `/etc/systemd/system/pft-timesync-pull.service` | 32 | 25 | - |
| timesync | install.sh | REMOVED | `/etc/systemd/system/pft-timesync-pull.timer` | 32 | 25 | - |
| timesync | install.sh | REMOVED | `/usr/local/sbin/pft-timesync` | 45 | 42 | - |
| timesync | install.sh | REMOVED | `/etc/systemd/system/pft-timesync.service` | 46 | 42 | - |
| timesync | install.sh | REMOVED | `/etc/systemd/system/pft-timesync.timer` | 46 | 42 | - |
| token-modes | - | NA | `-` | - | - | no-host-installer |
| uninstcheck | - | NA | `-` | - | - | no-host-installer |
| uninstfix | - | NA | `-` | - | - | no-host-installer |
| unitguard | pft-unitguard.sh | KEPT_DOCUMENTED | `/var/lib/pft-unitguard` | 240 | - | - |
| unitguard | pft-unitguard.sh | UNRESOLVED | `$(before_file $u)` | 241 | - | $u: loop over a non-literal list; reason: per-unit exposure record under /var/lib/pft-unitguard/ (name derived from the unit at run time); kept, README Uninstall (rollback) |
| unitguard | pft-unitguard.sh | REMOVED | `/var/lib/pft-unitguard/*` | 243 | 219 | - |
| unitguard | pft-unitguard.sh | UNRESOLVED | `$dir` | 246 | - | $dir: assigned from a command substitution or argument; reason: drop-in directory /etc/systemd/system/<unit>.d of the unit being hardened (unit chosen at run time); the directory is kept by rollback, README Uninstall (rollback) |
| upgrade | - | NA | `-` | - | - | no-host-installer |
| upgradewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-upgradewatch` | 35 | - | - |
| upgradewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-upgradewatch` | 36 | - | - |
| upgradewatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-upgradewatch/upgradewatch_parse.py` | 37 | - | - |
| upgradewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch-pull@.service` | 57 | 46 | - |
| upgradewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch-pull@.timer` | 57 | 46 | - |
| upgradewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch@.service` | 81 | 71 | - |
| upgradewatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch@.timer` | 81 | 71 | - |
| upstream-rollback | - | NA | `-` | - | - | no-host-installer |
| upstreamwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-upstreamwatch` | 53 | - | - |
| upstreamwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-upstreamwatch` | 54 | - | - |
| upstreamwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-upstreamwatch/upstreamwatch_lib.py` | 55 | - | - |
| upstreamwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-upstreamwatch.env` | 61 | - | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-digest.service` | 75 | 67 | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-digest.timer` | 75 | 67 | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-pull.service` | 95 | 87 | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-pull.timer` | 95 | 87 | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch.service` | 120 | 111 | - |
| upstreamwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch.timer` | 120 | 111 | - |
| valkeys | - | NA | `-` | - | - | no-host-installer |
| valwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-valwatch` | 55 | - | - |
| valwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-valwatch` | 56 | - | - |
| valwatch | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-valwatch/valwatch.py` | 57 | - | - |
| valwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-valwatch.env` | 62 | - | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-digest.service` | 79 | 70 | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-digest.timer` | 79 | 70 | - |
| valwatch | install.sh | KEPT_DOCUMENTED | `/var/lib/pft-valwatch` | 81 | - | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-pull@.service` | 99 | 91 | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-pull@.timer` | 99 | 91 | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-textfile@.service` | 125 | 114 | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-textfile@.timer` | 125 | 114 | - |
| valwatch | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch@.service` | 125 | 114 | - |
| vlwatch | install.sh | REMOVED | `/usr/local/bin/pft-vlwatch` | 28 | 20 | - |
| vlwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-vlwatch` | 33 | - | - |
| vlwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-vlwatch/ntfy.env` | 34 | - | - |
| vlwatch | install.sh | KEPT_DOCUMENTED | `/etc/pft-vlwatch/vlwatch.env` | 36 | - | - |
| vlwatch | install.sh | REMOVED | `/etc/systemd/system/pft-vlwatch.service` | 40 | 20 | - |
| vlwatch | install.sh | REMOVED | `/etc/systemd/system/pft-vlwatch.timer` | 40 | 20 | - |
| vulnscan | install.sh | KEPT_DOCUMENTED | `/usr/local/bin/pft-vulnscan` | 50 | - | - |
| vulnscan | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-vulnscan` | 51 | - | - |
| vulnscan | install.sh | KEPT_DOCUMENTED | `/usr/local/lib/pft-vulnscan/vulnscan_parse.py` | 52 | - | - |
| vulnscan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan-pull.service` | 71 | 61 | - |
| vulnscan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan-pull.timer` | 71 | 61 | - |
| vulnscan | install.sh | KEPT_DOCUMENTED | `/etc/pft-vulnscan.env` | 108 | - | - |
| vulnscan | install.sh | REMOVED | `/etc/systemd/system/pft-vulnscan-heal.service` | 112 | 91 | - |
| vulnscan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan.service` | 112 | 87 | - |
| vulnscan | install.sh | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan.timer` | 112 | 87 | - |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog` | 35 | 85 | purge removes (line 85) |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/hmac.key` | 41 | 85 | purge removes (line 85) |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/id_ed25519` | 42 | 85 | purge removes (line 85) |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/id_ed25519.pub` | 42 | 85 | purge removes (line 85) |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/known_hosts` | 44 | 85 | purge removes (line 85) |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/heartbeat.conf` | 48 | 85 | purge removes (line 85) |
| watchdog | install.sh | REMOVED | `/usr/local/bin/pft-heartbeat` | 50 | 76 | - |
| watchdog | install.sh | REMOVED | `/etc/systemd/system/pft-heartbeat.service` | 51 | 76 | - |
| watchdog | install.sh | REMOVED | `/etc/systemd/system/pft-heartbeat.timer` | 51 | 76 | - |
| watchdog | install.sh | KEPT_DOCUMENTED | `/etc/pft-watchdog/ntfy.env` | 61 | 85 | purge removes (line 85) |
| watchdog | install.sh | REMOVED | `/usr/local/bin/pft-watchdog` | 62 | 79 | - |
| watchdog | install.sh | REMOVED | `user:pftwd` | 63 | 80 | - |
| watchdog | install.sh | REMOVED | `/var/lib/pft-watchdog-spool` | 65 | 81 | - |
| watchdog | install.sh | REMOVED | `/var/lib/pft-watchdog-spool/.ssh` | 65 | 81 | - |
| watchdog | install.sh | REMOVED | `/var/lib/pft-watchdog-spool/.ssh/authorized_keys` | 66 | 81 | - |
| watchdog | install.sh | REMOVED | `/etc/systemd/system/pft-watchdog.service` | 68 | 79 | - |
| watchdog | install.sh | REMOVED | `/etc/systemd/system/pft-watchdog.timer` | 68 | 79 | - |
