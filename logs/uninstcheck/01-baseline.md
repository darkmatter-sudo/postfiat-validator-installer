# uninstcheck report

45 add-ons, 386 rows, open=186

| class | count |
|---|---|
| REMOVED | 65 |
| DISABLED_ONLY | 135 |
| KEPT_DOCUMENTED | 0 |
| LEFT_UNDOCUMENTED | 184 |
| UNRESOLVED | 0 |
| U0 | 2 |

| add-on | class | artefact | install.sh line | uninstall line(s) | note |
|---|---|---|---|---|---|
| acctpolicy | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-acctpolicy` | 35 | - | - |
| acctpolicy | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-acctpolicy` | 36 | - | - |
| acctpolicy | REMOVED | `/var/lib/pft-acctpolicy/selftest_ed25519` | 38 | 29 | - |
| acctpolicy | REMOVED | `/var/lib/pft-acctpolicy/selftest_ed25519.pub` | 38 | 29 | - |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath` | 46 | 100 | purge removes (line 100) |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/hmac.key` | 47 | 100 | purge removes (line 100) |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/id_ed25519` | 48 | 100 | purge removes (line 100) |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/id_ed25519.pub` | 48 | 100 | purge removes (line 100) |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/known_hosts` | 50 | 100 | purge removes (line 100) |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/push.conf` | 54 | 100 | purge removes (line 100) |
| alertpath | REMOVED | `/usr/local/bin/pft-alertpath` | 56 | 87,93 | - |
| alertpath | REMOVED | `/usr/local/lib/pft-alertpath` | 57 | 89 | - |
| alertpath | REMOVED | `/usr/local/lib/pft-alertpath/alertpath_sink.py` | 58 | 89 | - |
| alertpath | REMOVED | `/etc/systemd/system/pft-alertpath-push.service` | 59 | 87 | - |
| alertpath | REMOVED | `/etc/systemd/system/pft-alertpath-push.timer` | 59 | 87 | - |
| alertpath | REMOVED | `/etc/systemd/system/pft-alertpath-sink.service` | 59 | 87 | - |
| alertpath | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-alertpath/ntfy.env` | 72 | 100 | purge removes (line 100) |
| alertpath | REMOVED | `user:pftap` | 74 | 95 | - |
| alertpath | REMOVED | `/var/lib/pft-alertpath-spool` | 76 | 96 | - |
| alertpath | REMOVED | `/var/lib/pft-alertpath-spool/.ssh` | 76 | 96 | - |
| alertpath | REMOVED | `/var/lib/pft-alertpath-spool/.ssh/authorized_keys` | 77 | 96 | - |
| alertpath | REMOVED | `/etc/systemd/system/pft-alertpath-check.service` | 79 | 93 | - |
| alertpath | REMOVED | `/etc/systemd/system/pft-alertpath-check.timer` | 79 | 93 | - |
| alertstats | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-alertstats` | 44 | - | - |
| alertstats | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-alertstats` | 45 | - | - |
| alertstats | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-alertstats/alertstats_build.py` | 46 | - | - |
| alertstats | DISABLED_ONLY | `/etc/systemd/system/pft-alertstats.service` | 51 | 36 | - |
| alertstats | DISABLED_ONLY | `/etc/systemd/system/pft-alertstats.timer` | 51 | 36 | - |
| apparmor | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-apparmor` | 47 | - | - |
| apparmor | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor-pull.service` | 74 | 63 | - |
| apparmor | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor-pull.timer` | 74 | 63 | - |
| apparmor | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-apparmor.env` | 99 | - | - |
| apparmor | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor.service` | 108 | 92 | - |
| apparmor | DISABLED_ONLY | `/etc/systemd/system/pft-apparmor.timer` | 108 | 92 | - |
| aptrust | REMOVED | `/etc/systemd/system/pft-aptrust.service.d/pull.conf` | 75 | 59 | - |
| aptrust | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust-pull.service` | 77 | 58 | - |
| aptrust | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust-pull.timer` | 77 | 58 | - |
| aptrust | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-aptrust` | 92 | - | - |
| aptrust | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-aptrust` | 93 | - | - |
| aptrust | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-aptrust/manifest.tsv` | 93 | - | - |
| aptrust | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-aptrust.env` | 100 | - | - |
| aptrust | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust.service` | 103 | 57 | - |
| aptrust | DISABLED_ONLY | `/etc/systemd/system/pft-aptrust.timer` | 103 | 57 | - |
| authwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-authwatch` | 49 | - | - |
| authwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-authwatch/authwatch_parse.py` | 50 | - | - |
| authwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-authwatch.env` | 54 | - | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-pull.service` | 73 | 62 | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-pull.timer` | 74 | 62 | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-digest.service` | 75 | 62 | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch-digest.timer` | 76 | 62 | - |
| authwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-authwatch` | 101 | - | - |
| authwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-authwatch` | 101 | - | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch.service` | 103 | 93 | - |
| authwatch | DISABLED_ONLY | `/etc/systemd/system/pft-authwatch.timer` | 104 | 93 | - |
| backfill | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-backfill` | 45 | - | - |
| backfill | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-backfill` | 46 | - | - |
| backfill | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-backfill/backfill_parse.py` | 47 | - | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-pull.service` | 66 | 56 | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-pull.timer` | 66 | 56 | - |
| backfill | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-backfill.env` | 87 | - | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-repair.service` | 96 | 81 | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill-repair.timer` | 96 | 81 | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill.service` | 96 | 81 | - |
| backfill | DISABLED_ONLY | `/etc/systemd/system/pft-backfill.timer` | 96 | 81 | - |
| backupwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-backupwatch.env` | 61 | - | - |
| backupwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-backupwatch` | 78 | - | - |
| backupwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-backupwatch/backupwatch_lib.py` | 79 | - | - |
| backupwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-backupwatch` | 81 | - | - |
| backupwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-backupwatch/replicas` | 87 | - | - |
| backupwatch | REMOVED | `/etc/systemd/system/pft-backup.service.d/pft-backupwatch.conf` | 104 | 41 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-pull.service` | 107 | 40 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-replicate.service` | 107 | 40 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch.service` | 107 | 40 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-pull.timer` | 108 | 40 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch-replicate.timer` | 108 | 40 | - |
| backupwatch | DISABLED_ONLY | `/etc/systemd/system/pft-backupwatch.timer` | 108 | 40 | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-budget` | 52 | - | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-budget` | 53 | - | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-budget/budget.py` | 54 | - | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-budget.env` | 60 | - | - |
| budget | DISABLED_ONLY | `/etc/systemd/system/pft-budget-pull@.service` | 79 | 71 | - |
| budget | DISABLED_ONLY | `/etc/systemd/system/pft-budget-pull@.timer` | 79 | 71 | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `user:pft-budget` | 108 | - | - |
| budget | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-budget` | 111 | - | - |
| budget | DISABLED_ONLY | `/etc/systemd/system/pft-budget-collect.service` | 112 | 94 | - |
| budget | DISABLED_ONLY | `/etc/systemd/system/pft-budget-collect.timer` | 112 | 94 | - |
| budget | DISABLED_ONLY | `/etc/systemd/system/pft-budget-sampler.service` | 112 | 94 | - |
| cluster | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-cluster` | 38 | - | - |
| cluster | DISABLED_ONLY | `/etc/systemd/system/pft-cluster-pull.service` | 56 | 46 | - |
| cluster | DISABLED_ONLY | `/etc/systemd/system/pft-cluster-pull.timer` | 56 | 46 | - |
| cluster | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-cluster.env` | 77 | - | - |
| cluster | DISABLED_ONLY | `/etc/systemd/system/pft-cluster.service` | 85 | 71 | - |
| cluster | DISABLED_ONLY | `/etc/systemd/system/pft-cluster.timer` | 85 | 71 | - |
| divergence | REMOVED | `/usr/local/bin/pft-divergence` | 41 | 26 | - |
| divergence | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-divergence` | 43 | - | - |
| divergence | REMOVED | `/var/lib/pft-divergence` | 43 | 28 | - |
| divergence | LEFT_UNDOCUMENTED **(open)** | `/opt/pft-exporter/pft_exporter.py` | 59 | - | - |
| divergence | REMOVED | `/etc/systemd/system/pft-divergence.service` | 67 | 26 | - |
| divergence | REMOVED | `/etc/systemd/system/pft-divergence.timer` | 67 | 26 | - |
| feewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-feewatch` | 36 | - | - |
| feewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-feewatch` | 37 | - | - |
| feewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-feewatch/feewatch_parse.py` | 38 | - | - |
| feewatch | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch-pull@.service` | 58 | 47 | - |
| feewatch | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch-pull@.timer` | 58 | 47 | - |
| feewatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-feewatch` | 82 | - | - |
| feewatch | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch@.service` | 83 | 72 | - |
| feewatch | DISABLED_ONLY | `/etc/systemd/system/pft-feewatch@.timer` | 83 | 72 | - |
| fleet | LEFT_UNDOCUMENTED **(open)** | `/usr/local/sbin/pft-fleet` | 27 | - | - |
| fleet | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fleet` | 28 | - | - |
| fleet | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fleet/fleet_lib.py` | 29 | - | - |
| fleet | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fleet/manifest.tsv` | 29 | - | - |
| fleet | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-fleet` | 30 | - | - |
| fleet | DISABLED_ONLY | `/etc/systemd/system/pft-fleet.service` | 32 | 17 | - |
| fleet | DISABLED_ONLY | `/etc/systemd/system/pft-fleet.timer` | 32 | 17 | - |
| fwaudit | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit-pull.service` | 72 | 58 | - |
| fwaudit | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit-pull.timer` | 72 | 58 | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-fwaudit` | 90 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fwaudit` | 91 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fwaudit/policy` | 91 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fwaudit/fwaudit_eval.py` | 92 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fwaudit/policy/sentry.policy` | 93 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-fwaudit/policy/validator.policy` | 93 | - | - |
| fwaudit | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-fwaudit.env` | 104 | - | - |
| fwaudit | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit.service` | 107 | 57 | - |
| fwaudit | DISABLED_ONLY | `/etc/systemd/system/pft-fwaudit.timer` | 107 | 57 | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-histarchive.env` | 62 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-histarchive` | 79 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-histarchive/histarchive.py` | 80 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-histarchive/lib_hashverify.py` | 81 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-histarchive` | 82 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-histarchive/replica` | 87 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `user:pft-histarchive` | 96 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-histarchive/outbox` | 99 | - | - |
| histarchive | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-histarchive/archive` | 105 | - | - |
| histarchive | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive-periodic.service` | 119 | 42 | - |
| histarchive | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive-periodic.timer` | 119 | 42 | - |
| histarchive | DISABLED_ONLY | `/etc/systemd/system/pft-histarchive.service` | 119 | 42 | - |
| imagescan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-imagescan` | 51 | - | - |
| imagescan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-imagescan` | 52 | - | - |
| imagescan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-imagescan/imagescan_lib.py` | 53 | - | - |
| imagescan | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan-pull.service` | 72 | 62 | - |
| imagescan | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan-pull.timer` | 72 | 62 | - |
| imagescan | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-imagescan.env` | 100 | - | - |
| imagescan | REMOVED | `/etc/systemd/system/pft-imagescan-heal.service` | 103 | 90 | - |
| imagescan | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan.service` | 103 | 89 | - |
| imagescan | DISABLED_ONLY | `/etc/systemd/system/pft-imagescan.timer` | 103 | 89 | - |
| internals | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-internals` | 51 | - | - |
| internals | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-internals` | 52 | - | - |
| internals | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-internals/internals_parse.py` | 53 | - | - |
| internals | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-internals.env` | 58 | - | - |
| internals | DISABLED_ONLY | `/etc/systemd/system/pft-internals-pull@.service` | 75 | 67 | - |
| internals | DISABLED_ONLY | `/etc/systemd/system/pft-internals-pull@.timer` | 75 | 67 | - |
| internals | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-internals` | 99 | - | - |
| internals | DISABLED_ONLY | `/etc/systemd/system/pft-internals@.service` | 100 | 90 | - |
| internals | DISABLED_ONLY | `/etc/systemd/system/pft-internals@.timer` | 100 | 90 | - |
| jobwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-jobwatch` | 42 | - | - |
| jobwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-jobwatch/jobwatch_lib.py` | 43 | - | - |
| jobwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-jobwatch.env` | 47 | - | - |
| jobwatch | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch-pull.service` | 72 | 61 | - |
| jobwatch | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch-pull.timer` | 73 | 61 | - |
| jobwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-jobwatch` | 96 | - | - |
| jobwatch | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch.service` | 98 | 88 | - |
| jobwatch | DISABLED_ONLY | `/etc/systemd/system/pft-jobwatch.timer` | 99 | 88 | - |
| kernwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-kernwatch` | 42 | - | - |
| kernwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-kernwatch/kernwatch_parse.py` | 43 | - | - |
| kernwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-kernwatch/catalogue.tsv` | 44 | - | - |
| kernwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-kernwatch.env` | 49 | - | - |
| kernwatch | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch-pull.service` | 74 | 63 | - |
| kernwatch | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch-pull.timer` | 75 | 63 | - |
| kernwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-kernwatch` | 93 | - | - |
| kernwatch | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch.service` | 95 | 85 | - |
| kernwatch | DISABLED_ONLY | `/etc/systemd/system/pft-kernwatch.timer` | 96 | 85 | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-escrow.service` | 61 | 53 | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-escrow.timer` | 61 | 53 | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-pull.service` | 61 | 53 | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow-pull.timer` | 61 | 53 | - |
| keyescrow | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-keyescrow` | 84 | - | - |
| keyescrow | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-keyescrow` | 85 | - | - |
| keyescrow | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-keyescrow/keyescrow_tar.py` | 86 | - | - |
| keyescrow | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-keyescrow.env` | 91 | - | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow.service` | 101 | 53 | - |
| keyescrow | DISABLED_ONLY | `/etc/systemd/system/pft-keyescrow.timer` | 101 | 53 | - |
| kmod | REMOVED | `/etc/systemd/system/pft-kmod.service.d/pull.conf` | 62 | 47 | - |
| kmod | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-kmod` | 72 | - | - |
| kmod | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-kmod.env` | 78 | - | - |
| kmod | DISABLED_ONLY | `/etc/systemd/system/pft-kmod.service` | 81 | 46 | - |
| kmod | DISABLED_ONLY | `/etc/systemd/system/pft-kmod.timer` | 81 | 46 | - |
| maint | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-maint` | 29 | 51 | purge removes (line 51) |
| maint | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-maint` | 30 | 51 | purge removes (line 51) |
| maint | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-maint/locks` | 30 | 51 | purge removes (line 51) |
| maint | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-maint/maint.conf` | 32 | 51 | purge removes (line 51) |
| maint | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-maint/ntfy.env` | 36 | 51 | purge removes (line 51) |
| maint | REMOVED | `/usr/local/bin/pft-maint` | 38 | 49 | - |
| maint | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-watchdog` | 40 | - | - |
| maint | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/postfiat-monitor` | 41 | - | - |
| maint | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-integrity` | 42 | - | - |
| maint | REMOVED | `/etc/systemd/system/pft-maint-tick.service` | 43 | 49 | - |
| maint | REMOVED | `/etc/systemd/system/pft-maint-tick.timer` | 43 | 49 | - |
| memtrend | REMOVED | `/usr/local/bin/pft-memtrend` | 65 | 41 | - |
| memtrend | REMOVED | `/etc/systemd/system/pft-memtrend.service` | 66 | 41 | - |
| memtrend | REMOVED | `/etc/systemd/system/pft-memtrend.timer` | 67 | 41 | - |
| mounts | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-mounts` | 37 | - | - |
| mounts | DISABLED_ONLY | `/etc/systemd/system/pft-mounts-pull.service` | 55 | 45 | - |
| mounts | DISABLED_ONLY | `/etc/systemd/system/pft-mounts-pull.timer` | 55 | 45 | - |
| mounts | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-mounts.env` | 79 | - | - |
| mounts | DISABLED_ONLY | `/etc/systemd/system/pft-mounts.service` | 86 | 73 | - |
| mounts | DISABLED_ONLY | `/etc/systemd/system/pft-mounts.timer` | 86 | 73 | - |
| patch | U0 **(open)** | `-` | - | - | no uninstall mode in install.sh; README Uninstall section missing or does not say 'no uninstall mode' |
| patch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/sbin/pft-patch` | 7 | - | - |
| patch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-patch` | 10 | - | - |
| patch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-patch/run` | 10 | - | - |
| patch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-patch/hosts.conf` | 11 | - | - |
| patch | LEFT_UNDOCUMENTED **(open)** | `/etc/systemd/system/pft-patch-resume.service` | 12 | - | - |
| peertls | DISABLED_ONLY | `/etc/systemd/system/pft-peertls-pull.service` | 72 | 58 | - |
| peertls | DISABLED_ONLY | `/etc/systemd/system/pft-peertls-pull.timer` | 72 | 58 | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-peertls` | 88 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-peertls-fix` | 89 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peertls` | 90 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peertls/policy` | 90 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peertls/peertls_eval.py` | 91 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peertls/policy/sentry.policy` | 92 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peertls/policy/validator.policy` | 92 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-peertls.env` | 103 | - | - |
| peertls | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-peertls.targets` | 108 | - | - |
| peertls | DISABLED_ONLY | `/etc/systemd/system/pft-peertls.service` | 114 | 57 | - |
| peertls | DISABLED_ONLY | `/etc/systemd/system/pft-peertls.timer` | 114 | 57 | - |
| peerwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-peerwatch` | 51 | - | - |
| peerwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peerwatch` | 52 | - | - |
| peerwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-peerwatch/peerwatch_parse.py` | 53 | - | - |
| peerwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-peerwatch.env` | 58 | - | - |
| peerwatch | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch-pull@.service` | 75 | 67 | - |
| peerwatch | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch-pull@.timer` | 75 | 67 | - |
| peerwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-peerwatch` | 99 | - | - |
| peerwatch | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch@.service` | 100 | 90 | - |
| peerwatch | DISABLED_ONLY | `/etc/systemd/system/pft-peerwatch@.timer` | 100 | 90 | - |
| privesc | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-privesc` | 43 | - | - |
| privesc | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-privesc` | 44 | - | - |
| privesc | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-privesc/privesc_classify.py` | 45 | - | - |
| privesc | DISABLED_ONLY | `/etc/systemd/system/pft-privesc-pull.service` | 64 | 54 | - |
| privesc | DISABLED_ONLY | `/etc/systemd/system/pft-privesc-pull.timer` | 64 | 54 | - |
| privesc | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-privesc.env` | 90 | - | - |
| privesc | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-privesc` | 93 | - | - |
| privesc | DISABLED_ONLY | `/etc/systemd/system/pft-privesc.service` | 98 | 82 | - |
| privesc | DISABLED_ONLY | `/etc/systemd/system/pft-privesc.timer` | 98 | 82 | - |
| resources | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-resources-pull` | 41 | - | - |
| resources | DISABLED_ONLY | `/etc/systemd/system/pft-resources-pull@.service` | 44 | 33 | - |
| resources | DISABLED_ONLY | `/etc/systemd/system/pft-resources-pull@.timer` | 44 | 33 | - |
| resources | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-resources` | 64 | - | - |
| resources | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-resources` | 66 | - | - |
| resources | DISABLED_ONLY | `/etc/systemd/system/pft-resources@.service` | 67 | 56 | - |
| resources | DISABLED_ONLY | `/etc/systemd/system/pft-resources@.timer` | 67 | 56 | - |
| roundwatch | REMOVED | `/usr/local/lib/pft-roundwatch` | 76 | 96 | - |
| roundwatch | REMOVED | `/usr/local/bin/pft-roundwatch` | 77 | 94 | - |
| roundwatch | REMOVED | `/usr/local/lib/pft-roundwatch/roundwatch.py` | 78 | 94 | - |
| roundwatch | REMOVED | `/usr/local/lib/pft-roundwatch/wsclient.py` | 79 | 94 | - |
| roundwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-roundwatch` | 81 | - | - |
| roundwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-roundwatch.env` | 83 | - | - |
| roundwatch | REMOVED | `/etc/systemd/system/pft-roundwatch-pull@.service` | 116 | 94 | - |
| roundwatch | REMOVED | `/etc/systemd/system/pft-roundwatch-pull@.timer` | 117 | 94 | - |
| roundwatch | REMOVED | `/etc/systemd/system/pft-roundwatch@.service` | 144 | 94 | - |
| rulecheck | REMOVED | `/etc/systemd/system/pft-rulecheck-pull.service` | 53 | 43 | - |
| rulecheck | REMOVED | `/etc/systemd/system/pft-rulecheck-pull.timer` | 53 | 43 | - |
| rulecheck | REMOVED | `/usr/local/bin/pft-rulecheck` | 72 | 64 | - |
| rulecheck | REMOVED | `/usr/local/lib/pft-rulecheck` | 73 | 66 | - |
| rulecheck | REMOVED | `/usr/local/lib/pft-rulecheck/rulecheck_lib.py` | 74 | 66 | - |
| rulecheck | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-rulecheck.env` | 78 | - | - |
| rulecheck | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-rulecheck.conf` | 86 | - | - |
| rulecheck | REMOVED | `/etc/systemd/system/pft-rulecheck.service` | 92 | 64 | - |
| rulecheck | REMOVED | `/etc/systemd/system/pft-rulecheck.timer` | 92 | 64 | - |
| schedaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-schedaudit` | 46 | - | - |
| schedaudit | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-schedaudit/schedaudit_lib.py` | 47 | - | - |
| schedaudit | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-schedaudit.env` | 51 | - | - |
| schedaudit | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit-pull.service` | 76 | 65 | - |
| schedaudit | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit-pull.timer` | 77 | 65 | - |
| schedaudit | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-schedaudit` | 103 | - | - |
| schedaudit | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-schedaudit.allow` | 106 | - | - |
| schedaudit | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit.service` | 113 | 95 | - |
| schedaudit | DISABLED_ONLY | `/etc/systemd/system/pft-schedaudit.timer` | 114 | 95 | - |
| seccomp | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-seccomp` | 50 | - | - |
| seccomp | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-seccomp` | 51 | - | - |
| seccomp | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-seccomp/syscall-table.tsv` | 60 | - | - |
| seccomp | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp-pull.service` | 87 | 76 | - |
| seccomp | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp-pull.timer` | 87 | 76 | - |
| seccomp | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-seccomp.env` | 112 | - | - |
| seccomp | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp.service` | 121 | 105 | - |
| seccomp | DISABLED_ONLY | `/etc/systemd/system/pft-seccomp.timer` | 121 | 105 | - |
| selfheal | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-selfheal` | 51 | - | - |
| selfheal | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-selfheal` | 52 | - | - |
| selfheal | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-selfheal/selfheal_decide.py` | 53 | - | - |
| selfheal | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-selfheal.env` | 58 | - | - |
| selfheal | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal-pull@.service` | 76 | 68 | - |
| selfheal | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal-pull@.timer` | 76 | 68 | - |
| selfheal | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-selfheal` | 101 | - | - |
| selfheal | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal@.service` | 102 | 91 | - |
| selfheal | DISABLED_ONLY | `/etc/systemd/system/pft-selfheal@.timer` | 102 | 91 | - |
| slo | U0 **(open)** | `-` | - | - | no uninstall mode in install.sh; README Uninstall section missing or does not say 'no uninstall mode' |
| slo | LEFT_UNDOCUMENTED **(open)** | `/opt/pft-exporter/pft_exporter.py` | 19 | - | - |
| sshban | REMOVED | `/etc/fail2ban/jail.d/pft-sshd.local` | 49 | 38 | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-sshcrypto` | 45 | - | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-sshcrypto` | 46 | - | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-sshcrypto/sshcrypto_grade.py` | 47 | - | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-sshcrypto/hardened.conf` | 48 | - | - |
| sshcrypto | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto-pull.service` | 68 | 58 | - |
| sshcrypto | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto-pull.timer` | 68 | 58 | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-sshcrypto.env` | 97 | - | - |
| sshcrypto | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-sshcrypto` | 100 | - | - |
| sshcrypto | REMOVED | `/var/lib/pft-sshcrypto/confirm_ed25519` | 102 | 87 | - |
| sshcrypto | REMOVED | `/var/lib/pft-sshcrypto/confirm_ed25519.pub` | 102 | 87 | - |
| sshcrypto | REMOVED | `/var/lib/pft-sshcrypto/known_hosts` | 112 | 87 | - |
| sshcrypto | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto.service` | 117 | 86 | - |
| sshcrypto | DISABLED_ONLY | `/etc/systemd/system/pft-sshcrypto.timer` | 117 | 86 | - |
| statewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-statewatch` | 36 | - | - |
| statewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-statewatch` | 37 | - | - |
| statewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-statewatch/statewatch_parse.py` | 38 | - | - |
| statewatch | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch-pull@.service` | 58 | 47 | - |
| statewatch | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch-pull@.timer` | 58 | 47 | - |
| statewatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-statewatch` | 82 | - | - |
| statewatch | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch@.service` | 83 | 72 | - |
| statewatch | DISABLED_ONLY | `/etc/systemd/system/pft-statewatch@.timer` | 83 | 72 | - |
| timesync | REMOVED | `/usr/local/sbin/pft-timesync-pull` | 31 | 25 | - |
| timesync | REMOVED | `/etc/systemd/system/pft-timesync-pull.service` | 32 | 25 | - |
| timesync | REMOVED | `/etc/systemd/system/pft-timesync-pull.timer` | 32 | 25 | - |
| timesync | REMOVED | `/usr/local/sbin/pft-timesync` | 45 | 42 | - |
| timesync | REMOVED | `/etc/systemd/system/pft-timesync.service` | 46 | 42 | - |
| timesync | REMOVED | `/etc/systemd/system/pft-timesync.timer` | 46 | 42 | - |
| upgradewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-upgradewatch` | 35 | - | - |
| upgradewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-upgradewatch` | 36 | - | - |
| upgradewatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-upgradewatch/upgradewatch_parse.py` | 37 | - | - |
| upgradewatch | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch-pull@.service` | 57 | 46 | - |
| upgradewatch | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch-pull@.timer` | 57 | 46 | - |
| upgradewatch | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch@.service` | 81 | 71 | - |
| upgradewatch | DISABLED_ONLY | `/etc/systemd/system/pft-upgradewatch@.timer` | 81 | 71 | - |
| upstreamwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-upstreamwatch` | 53 | - | - |
| upstreamwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-upstreamwatch` | 54 | - | - |
| upstreamwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-upstreamwatch/upstreamwatch_lib.py` | 55 | - | - |
| upstreamwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-upstreamwatch.env` | 61 | - | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-digest.service` | 71 | 67 | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-digest.timer` | 71 | 67 | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-pull.service` | 91 | 83 | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch-pull.timer` | 91 | 83 | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch.service` | 116 | 107 | - |
| upstreamwatch | DISABLED_ONLY | `/etc/systemd/system/pft-upstreamwatch.timer` | 116 | 107 | - |
| valwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-valwatch` | 55 | - | - |
| valwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-valwatch` | 56 | - | - |
| valwatch | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-valwatch/valwatch.py` | 57 | - | - |
| valwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-valwatch.env` | 62 | - | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-digest.service` | 75 | 70 | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-digest.timer` | 75 | 70 | - |
| valwatch | LEFT_UNDOCUMENTED **(open)** | `/var/lib/pft-valwatch` | 77 | - | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-pull@.service` | 95 | 87 | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-pull@.timer` | 95 | 87 | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-textfile@.service` | 121 | 110 | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch-textfile@.timer` | 121 | 110 | - |
| valwatch | DISABLED_ONLY | `/etc/systemd/system/pft-valwatch@.service` | 121 | 110 | - |
| vlwatch | REMOVED | `/usr/local/bin/pft-vlwatch` | 28 | 20 | - |
| vlwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-vlwatch` | 33 | - | - |
| vlwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-vlwatch/ntfy.env` | 34 | - | - |
| vlwatch | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-vlwatch/vlwatch.env` | 36 | - | - |
| vlwatch | REMOVED | `/etc/systemd/system/pft-vlwatch.service` | 40 | 20 | - |
| vlwatch | REMOVED | `/etc/systemd/system/pft-vlwatch.timer` | 40 | 20 | - |
| vulnscan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/bin/pft-vulnscan` | 38 | - | - |
| vulnscan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-vulnscan` | 39 | - | - |
| vulnscan | LEFT_UNDOCUMENTED **(open)** | `/usr/local/lib/pft-vulnscan/vulnscan_parse.py` | 40 | - | - |
| vulnscan | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan-pull.service` | 59 | 49 | - |
| vulnscan | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan-pull.timer` | 59 | 49 | - |
| vulnscan | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-vulnscan.env` | 90 | - | - |
| vulnscan | LEFT_UNDOCUMENTED **(open)** | `/etc/systemd/system/pft-vulnscan-heal.service` | 94 | - | - |
| vulnscan | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan.service` | 94 | 75 | - |
| vulnscan | DISABLED_ONLY | `/etc/systemd/system/pft-vulnscan.timer` | 94 | 75 | - |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog` | 35 | 85 | purge removes (line 85) |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/hmac.key` | 41 | 85 | purge removes (line 85) |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/id_ed25519` | 42 | 85 | purge removes (line 85) |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/id_ed25519.pub` | 42 | 85 | purge removes (line 85) |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/known_hosts` | 44 | 85 | purge removes (line 85) |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/heartbeat.conf` | 48 | 85 | purge removes (line 85) |
| watchdog | REMOVED | `/usr/local/bin/pft-heartbeat` | 50 | 76 | - |
| watchdog | REMOVED | `/etc/systemd/system/pft-heartbeat.service` | 51 | 76 | - |
| watchdog | REMOVED | `/etc/systemd/system/pft-heartbeat.timer` | 51 | 76 | - |
| watchdog | LEFT_UNDOCUMENTED **(open)** | `/etc/pft-watchdog/ntfy.env` | 61 | 85 | purge removes (line 85) |
| watchdog | REMOVED | `/usr/local/bin/pft-watchdog` | 62 | 79 | - |
| watchdog | REMOVED | `user:pftwd` | 63 | 80 | - |
| watchdog | REMOVED | `/var/lib/pft-watchdog-spool` | 65 | 81 | - |
| watchdog | REMOVED | `/var/lib/pft-watchdog-spool/.ssh` | 65 | 81 | - |
| watchdog | REMOVED | `/var/lib/pft-watchdog-spool/.ssh/authorized_keys` | 66 | 81 | - |
| watchdog | REMOVED | `/etc/systemd/system/pft-watchdog.service` | 68 | 79 | - |
| watchdog | REMOVED | `/etc/systemd/system/pft-watchdog.timer` | 68 | 79 | - |
