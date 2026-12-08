# dockerdisk evidence map (task_b1dab922ce9625736f9aa2d2098c4828)

Code commit (installed and tested): `4b7924c407cfd6d5e376ee7c422bbf192d798611`. The pin commit adds only `logs/`,
`drill/fresh-clone.sh` and this file; `logs/task_b1da-03-fresh-clone.log` (next commit) checks that with
`git diff --name-status`.

| Log | Content |
|---|---|
| `logs/task_b1da-01-install.log` | recorded two-host install, 60 checks, L869 `install-run done 2026-12-08T20:14:21Z: 0 check(s) failed -> PASS fails=0` |
| `logs/task_b1da-02-tests.log` | shellcheck, ruff, pytest (21 incl. the digest-list sync test), promtool check + test, alertcov rows |
| `logs/task_b1da-03-fresh-clone.log` | anonymous public clone of the pin: hashes, offline suite, live read-only checks, `fails=0` |

The runner's redactor masks every dotted quad, so loopback URLs and `IPAddressDeny=0.0.0.0/0` read `<redacted-ip>`
in log 01 (e.g. L65, L627). Host and user names are masked too; nothing else is.

## Steps

| Card clause | Where (files at the pin; log line numbers) |
|---|---|
| 1. `pft_dockerdisk.py`, timed host Docker queries | `pft_dockerdisk.py` L58-62 `GET_ALLOW` (the 3 GET endpoints), L127 `api_get` (refuses any other path; timeout from `DOCKER_TIMEOUT` L131, socket timeout L114) |
| categorized byte/count and reclaimable metrics | L202-274 `analyse` (images used/unused/dangling, containers running/stopped, volumes in_use/dangling, build cache, reclaimable per kind + total), L281 `metrics`; README "Classification" |
| node data-volume size | L264-273 (node mounts by destination: volume size, or bind = no size); metrics `node_volume_bytes`, `node_mount_is_volume` |
| success/duration metrics | `up` L292, `query_duration_seconds`, `report_timestamp_seconds` L294; failure text L344 `down_text` |
| safe labels | only `host`, `state`, `kind`, `role` and the configured `container`; `test_offline_metrics_both_hosts` (test file L280) asserts the shape of every sample line |
| sub-64-KiB textfile, atomic writes | `TEXT_HARD_MAX` L56, cap check L440; `write_atomic` L352 (mkstemp in the same dir, chmod 0644 L357, `os.replace` L358); tests L301 `test_collect_through_socket_writes_atomically`, L370 `test_nc6_text_over_cap`; log 01 L559 (both textfiles valid, < 32768 B) |
| 2. digest-only growth, threshold, baseline, stale, failure rules | `alerts/dockerdisk.rules.yml` L16 Growth (reasons reclaimable / dangling_volumes), L35 High (threshold), L48 NodeVolumeAboveBaseline, L64 Stale, L74 CollectorFailing; `notify: digest` L30, L43, L59, L69, L79 |
| promtool firing/non-firing tests with hand-computed values | `alerts/dockerdisk.tests.yml`: 9 tests, names at L8-L275 state the computed minute and the one-unit-below negative; exp_annotations carry computed values (2.049GiB, 51m 0s); log 02 L9-L12 SUCCESS; alertcov rows log 02 L43-L48 (every alert: firing + quiet + held + routing ok) |
| pytest fixtures from both hosts | `tests/fixtures/{validator,sentry}/` (from `tests/capture-fixture.sh`); test file L189 / L208 (expected values derived with jq, commands in the comments) |
| >= 6 exact-reason negative controls | 10 controls, test file L337-L410 (`test_nc1`..`test_nc10`), each asserts its own error text; log 02 L25-L34 PASSED |
| 3. ruff, shellcheck, pytest, promtool | log 02 L3-L15 (`dockerdisk tests: OK`, exit 0) |
| install through fleet / pft-maint on both hosts | log 01 L100-L110 (pft-maint window, [MAINT] to a throwaway topic), L112-L273 (fleet sync fleet, dockerdisk, aptrust; installed bytes = repo bytes L265), L275-L339 (install.sh sentry L298, validator L319, --pull L335) |
| integrity / schedaudit baselines accepted | log 01 L497-L552 (schedaudit accept + collect, jobwatch 900 s L516, integrity accept, PASS both L543, schedaudit 0 new L548) |
| rulecheck / alertcov entries | log 01 L462-L470 (3 + 2 rulecheck lines), L765 / L770 rulecheck RESULT OK; `rulecheck/pft-rulecheck*.conf.example`; alertcov `open=0` log 02 L41 |
| 4. two-host install log ending fails=0 | log 01 L869 |
| live textfile excerpts | log 01 L382-L421 (sentry textfile read on the sentry), L422-L460 (validator) |
| Prometheus series for host=validator and host=sentry | log 01 L560-L595 |
| no node restart, no postfiatd config change, no Docker cleanup | log 01 L83-L95 BEFORE vs L810-L823 AFTER: container id, StartedAt, RestartCount 0, sha256 of every config-volume file + compose/.env, sha256 of the container/image/volume id lists; CHECK L823. AppArmor/seccomp 0 denials L624: nothing entered a node container |
| no operator-topic message | log 01 L867 (2 operator topics read back, 0 messages); the [MAINT] start/end went to the throwaway topic L847 |
| 5. README, metrics/rules tables, install/uninstall, `.gitignore` | `README.md` (Metrics, Alerts, Install, Uninstall), `.gitignore` |
| fresh public clone at the pin | `logs/task_b1da-03-fresh-clone.log` |

## Found -> fixed during the task

- `alertstats/tests/test_digest_list.py` failed on main before this task: `PFTRollbackCopies` (notify digest, from
  rollbackgc) was missing from the PFTAlertFlapping digest list, so its flapping would have paged. Fixed in 4b7924c
  together with the 5 new alerts; live after the reload (log 01 L495).
