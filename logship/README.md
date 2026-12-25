# pft-logship: cross-host journal forwarding

`pft-audittrail` makes a host's journal tamper-evident, but the evidence still lives on the host it describes:
whoever becomes root there can delete or truncate it. `pft-logship` sends each host's systemd journal to the
other host of the pair (validator <-> sentry) within seconds, so deleting the local copy no longer deletes the
evidence. It uses the distro's own `systemd-journal-upload` (sender) and `systemd-journal-remote` (receiver,
TCP 19532), with mutual TLS from a private two-host CA. Neither node is restarted at any step.

What is forwarded: the whole system journal, so auditd events, pft-audittrail/journald entries, the add-on units
and the **postfiatd container logs**. Both containers use Docker's `json-file` log driver, so their logs are not
in journald at all. Switching the driver means recreating the container, which this add-on never does. Instead
`pft-logship-dockerlog@NAME` follows `docker logs` and writes each line into the journal under
`SyslogIdentifier=NAME`. It resumes from a saved timestamp, with no duplicates and no gaps.

## Files

| File | What it is |
|------|------------|
| `pft-logship.sh` | `plan` / `apply` / `sign` / `check` / `lag` / `rollback` (`--dry-run` for apply/rollback) |
| `pft-logship-dockerlog.py` | the docker json-file -> journal bridge (state: last timestamp + lines seen at it) |
| `check.sh` | offline checks: shellcheck, ruff, both stub suites, mutation controls M1-M5, promtool |
| `tests/run-tests.sh`, `tests/test-dockerlog.sh` | stub-based unit tests (fake journalctl/systemctl/curl/openssl/docker) with captured real fixtures |
| `tests/mutants.sh` | 6 one-line mutants of the pft-sockwatch drop-in code (write, unchanged check, rollback, rule); each must make `run-tests.sh` fail |
| `drill-marker.sh`, `drill-delete.sh`, `drill-badcert.sh`, `drill-outage.sh` | the four live drills |
| `drill-bridge-restart.sh` | live resume drill of the installed bridge unit (stop, 60 s of node logging, start, journal vs `docker logs`) |
| `lag-sample.sh` | 1h forwarding-lag sampler (median / p95 / max per host) |
| `../alerts/logship.rules.yml`, `../alerts/logship.tests.yml` | the `PFTLogshipBroken` alert rule and its promtool tests |

## Install (sentry first)

```bash
# /etc/pft-logship.env on each host (root, 0600): SELF_NAME/PEER_NAME labels, SELF_ADDR/PEER_ADDR, CA_HERE=1 on one
# host, DOCKER_CONTAINERS=postfiatd (validator) or postfiatd-sentry (sentry). Addresses stay out of the repo.
# Optional DOCKER_NAMESPACE=pftnode: written by ../journalcap when node logs move to their own journal namespace, so
# `check` reads the bridge entries there (journalctl --namespace). Leave unset otherwise.
bash logship/pft-logship.sh plan                     # read-only: drop-ins, timers, UFW rule, steps
sudo bash logship/pft-logship.sh apply --dry-run     # every action, nothing changed
sudo bash logship/pft-logship.sh apply               # makes this host's key + CSR, exits 4 until a cert exists
sudo pft-logship sign host.csr > host.crt            # on the CA host, for both CSRs (only CSRs/certs travel)
sudo bash logship/pft-logship.sh apply               # writes config, UFW rule, units, timers; starts them
sudo pft-integrity accept --reason "pft-logship apply"
sudo pft-logship check                               # exit 0 = both directions OK
```

`apply` installs `systemd-journal-remote`. Each host creates its own key under `umask 077` (`/etc/pft-logship/tls`,
key 0640 root:systemd-journal-remote), so no key ever leaves its host or enters the repo. `journal-upload` runs as a
DynamicUser and gets the key as a systemd credential. `apply` also adds one UFW rule that allows TCP 19532 from the
peer address only, `pft-logship-vacuum.timer` (hourly `journalctl --vacuum-size=STORE_CAP` on the received files,
because journal-remote in systemd 249 has no `MaxUse=`), the bridge units, and `pft-logship-check.timer`.
`rollback` removes all of that. It keeps the received journals, and it keeps the keys unless you pass `--purge-keys`.

### pft-sockwatch drop-in

`pft-logship check` (run every minute by `pft-logship-check.timer`) tests the mutual-TLS handshake with a short-lived
`curl` to the peer's TCP 19532. [`../sockwatch`](../sockwatch/) sees that connection as an outbound class
`tcp|19532|curl`, and when its check catches one it reports `UNEXPECTED_OUTBOUND`. So `apply` writes
`/etc/pft-sockwatch.allow.d/pft-logship.allow` (0644 root, directory 0755), which holds a comment and one rule:

```
outbound tcp 19532 curl
```

- `apply` writes the file only when its content or mode differs from what it renders, and prints `= ... unchanged`
  otherwise. A rerun leaves the mtime as it is, so pft-integrity has nothing new to report. A hand edit is
  overwritten on the next `apply`.
- `apply --dry-run` and `plan` print the file. `rollback` (with or without `--purge-keys`) removes it, and nothing
  else in the directory. A second `rollback` is a no-op.
- Neither command touches `/etc/pft-sockwatch.allow` or any other drop-in. The file is harmless on a host without
  sockwatch, and a sockwatch installed later reads it.
- The rule is limited to `curl` and port 19532. It does not cover journal-upload's own connection
  (`systemd-journal`, which the baseline already records) or curl to any other port.
- Hosts that had the line added to `/etc/pft-sockwatch.allow` by hand were moved over by
  [`../sockwatch/drill/dropin-migrate.sh`](../sockwatch/drill/dropin-migrate.sh): `apply`, then the hand-added line
  removed, then checks around a forced probe (see the task_94a2 section of the [sockwatch README](../sockwatch/README.md)).

## Check, metrics and alert

`pft-logship check` exits 1 if any of these fails: a unit not active, a bridge not active or its newest entry older
than `MAX_LAG`, the cert not chaining to the pair CA or not matching the key, no mutual-TLS handshake with the
peer, a send lag above `MAX_LAG` (120 s), a cursor stalled (unchanged for `MAX_LAG` while the local journal is
ahead of it), or a newest entry received from the peer older than `MAX_LAG`. The send lag is the newest local
journal entry minus the time of the last uploaded entry, taken from the `t=` field of journal-upload's saved cursor.

`pft-logship-check.timer` runs `check --textfile` every minute. That writes, atomically, `pft_logship_up` (1 only if
every check passed) and `pft_logship_lag_seconds` into the pft exporter's textfile directory.

### Alert

`PFTLogshipBroken` (warning, `for: 5m`) fires when any of these holds:

- `pft_logship_up == 0`
- `pft_logship_lag_seconds > 120`
- the metrics file is older than 300 s (the check timer stopped)
- the metric is missing altogether

First check for `PFTLogshipBroken`, on the host in the alert: `sudo pft-logship check` prints which check failed
(unit, bridge, cert, handshake, lag, cursor or peer receive). For a sender failure read
`sudo journalctl -u systemd-journal-upload.service -n 50`; for stale metrics, `systemctl status pft-logship-check.timer`.

The rule is in `alerts/logship.rules.yml` and is listed in `alerts/prometheus.yml`. It has 7 promtool test cases:
a healthy presence control, failure, a 3-minute blip that stays quiet, lag, lag exactly at the limit, stale, and
missing. Mutant M5 drops the stale branch, and the suite must catch it. To fix the alert, run
`sudo pft-logship check` on the host and read which line failed. After `rollback`, remove the rule from
`rule_files`, otherwise the "missing" branch fires.

## Results (published logs in [`../logs/logship/`](../logs/logship/))

| Claim | Evidence |
|-------|----------|
| Unit tests 56/56, bridge tests 16/16, shellcheck + ruff clean, M1-M5 each caught by exactly its test, promtool check + test PASS | `check-8.log` (also shellchecks the drill scripts; check-6 failed on two test regexes of mine, published; check-7 PASS; `check-9.log` PASS again after adding `drill-bridge-restart.sh`) |
| FAIL before apply on both hosts (no cursor) | `plan-sentry-1.log`, `plan-validator-1.log` |
| Apply sentry first, then validator; check PASS both directions | `apply1-*`, `sign.log`, `apply2-*`, `check-live-1.log`, `apply3-*-check-timer.log` |
| Rule loaded live, metrics fresh, no alert | `alert-rule-live-1.log` |
| Marker arrives on the peer in 4.4 s (sentry -> validator) and 4.8 s (validator -> sentry), including ssh polling | `drill-marker-2.log` |
| Local archived journal file with the marker removed: local query 0, peer copy 1, restored byte-identical (sha256), both directions | `drill-delete-sentry-1.log`, `drill-delete-validator-1.log` |
| No client cert and a rogue-CA cert with the same CN: HTTP 401, nothing stored; real cert: 202, stored | `drill-badcert-1-FAIL-get-probe.log`, `drill-badcert-2..4.log` |
| 1h lag, 60 samples per host: validator median 0 s, p95 1 s, max 2 s; sentry median 0 s, p95 1 s, max 1 s | `lag-1h.log` |
| 10-minute peer outage (sentry's journal-remote stopped, nodes untouched): `check` exits 1 during it, `PFTLogshipBroken` goes pending, then firing (suppressed by the drill's silence, 0 ntfy bridge lines). After the receiver is back, markers 1..10 each arrive exactly once, `check` PASS, rule back to inactive | `drill-outage-2.log` (548 s outage, catch-up 22 s), `drill-outage-2-uploader.log`. Run 1 (`drill-outage-1-*.log`, 544 s outage, catch-up 351 s) passed every live check but its marker checker compared as strings and printed FAIL; fixed (two-digit self-test case), re-checked on the run 1 data, then run 2 |
| Bridge restart (validator, `pft-logship-dockerlog@postfiatd` stopped 60 s, node untouched): the 811 lines postfiatd wrote while it was down are all in the journal after the restart; journal == `docker logs` for the whole 1975-line span (0 missed, 0 repeated, same order); a resumed bridge skips exactly the saved overlap (state count 1 -> `1 skipped`; the stderr line in run 3's log is the summary of the instance resumed in run 2, printed when run 3 stopped it) | `drill-bridge-restart-3.log`. Run 1 (`drill-bridge-restart-1-FAIL-journalctl-timestamp.log`): journalctl 249 rejected the RFC3339 `--since`, so 0 lines were compared and the empty compare printed PASS; fixed (epoch `--since`, non-empty guard). Run 2 (`drill-bridge-restart-2-FAIL-trailing-whitespace.log`): 187 missed + 187 repeated, all heartbeat lines whose trailing space journald drops; fixed by stripping trailing whitespace on docker's side. Live timestamps never collided (0 same-ns pairs), so the count > 1 resume case is covered only by `tests/test-dockerlog.sh` |

Found while building, then fixed and verified:

- OpenSSL 3.0.2 `req -verify` exits 0 on a bad self-signature, so `sign` matches on "verify OK" (M1).
- `genpkey` under umask 022 left the key world-readable until `chmod`. It now runs under umask 077 (M3). The
  sentry's key was made by the old build, in a window of milliseconds, and is now 0640.
- `docker logs --since` reads every rotated json file first (19 s for 543 MB). A fresh bridge starts with
  `--tail 0` instead (`bridge-smoke-1-FAIL-8s-window.log` -> `bridge-smoke-2.log`).
- journald's stdout transport drops trailing whitespace from each line, so a bridged line can differ from
  `docker logs` by trailing spaces (postfiatd's heartbeat lines end in one). Compare with trailing whitespace stripped.
- The first bad-cert probe used `GET /`. journal-remote completes the TLS handshake without a client cert and
  answers 406 to anyone, because it checks the client cert per request on `POST /upload`. So the drill now
  uploads. The same limit applies to `check`'s TLS probe: it proves the peer's server cert and the handshake.
  Client authentication is proven by the bad-cert drill.

## Threat model and limits

- **Root before catch-up.** Anything written in the seconds between a log line and its upload (median lag 0 s,
  p95 1 s here) can be removed by an attacker who already has root, before it leaves the host. During a peer outage
  that window is the whole outage: entries stay queued locally until the peer is back. `PFTLogshipBroken` fires
  after 5 minutes of that. Catch-up after a ~9-minute outage took 351 s in run 1 and 22 s in run 2. In both runs
  journal-upload reconnected within seconds (`drill-outage-2-uploader.log`), and the logs do not show why the
  backlog upload took so much longer in run 1. Plan for minutes, not seconds.
- **Peer compromise.** The peer holds a full copy of this host's journal (config paths, auditd events, node logs),
  so root on either host can read both journals. The pair CA key lives on one host. Whoever holds it can issue a
  client cert and upload forged entries under the other host's name. Received files sit in
  `/var/log/journal/remote` with `Seal=false`, so tamper-evidence for them comes from the sender's own FSS seal
  (pft-audittrail), not from the copy.
- **Clock skew.** Lag and the "newest received entry" age compare timestamps from both hosts. Both hosts were
  NTP-synchronized during the proof (`facts-1.log`). A large clock step on either host shows up as false lag or as a negative lag, which is clamped to 0. Check NTP
  before trusting a lag alert.
- **Cap.** Each sender gets `STORE_CAP` (2G) on the receiver. The vacuum timer removes the oldest archived files
  above it. The active file is never removed, so usage can go above the cap by up to one file
  (received files here are at most 104 MiB, `facts-1.log`). Older
  evidence ages out by design, so keep anything you need elsewhere.
- **Not covered:** logs that never reach journald or docker (for example files an attacker writes directly), and
  the bridge's resume delay after a restart (about 19 s while docker scans its rotated logs, below `MAX_LAG`).
