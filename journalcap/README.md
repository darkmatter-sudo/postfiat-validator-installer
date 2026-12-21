# pft-journalcap: journal retention budget

On these hosts journald had no explicit size cap, so it used its default (10% of the filesystem, at most 4 GiB).
Since `pft-logship` copies the postfiatd container logs into the system journal, node logs take most of that
budget. The BEFORE audit (`logs/01-before.log`, lines 61-68 and 131-138) measured node logs at 68.3% (validator)
and 50.9% (sentry) of the system journal, and projected security events (kernel audit records, sshd, sudo,
logind) to last 2.1 / 1.5 days on the host and 0.8 / 1.1 days in the peer's copy. `pft-journalcap` measures this, sets explicit budgets and keeps the security evidence long
enough to be useful. postfiatd is never restarted.

Targets (`/etc/pft-journalcap.env` can change them):

| What | Target | Where it is kept |
|------|--------|------------------|
| this host's security events | >= 30 days | hourly compressed archive (`archive/local`, kept 35 days) + the live system journal |
| the peer's security events | >= 14 days | hourly compressed archive of the journal received from the peer (`archive/peer`, kept 16 days) |
| this host's node logs | >= 2 days | their own journal namespace `pftnode`, capped separately (3G) |
| the peer's node logs | >= 2 days | `remote-pftnode/`, received over a second forwarding pair, capped separately (3G) |
| system journal | explicit cap | `SystemMaxUse=2500M` instead of the implicit default |

Why an archive and not a bigger live journal: on these hosts the security subset alone is several hundred MB a
day on disk as a live journal (audit records of systemd unit IP filters dominate), so 30 days as a live journal
does not fit on the validator's disk. The same entries exported and zstd-compressed take tens of MB a day.
`pft-journalcap restore` turns archive parts back into a journal file that `journalctl --file` reads.

## Files

| File | What it is |
|------|------------|
| `pft-journalcap.sh` | the CLI: `audit`, `grade`, `plan`, `apply`, `rollback`, `confhash`, `archive`, `metrics`, `pull`, `restore` |
| `journalcap_audit.py` | measurement (journal headers, caps, per-identifier counts) and the grading rules; numbers-only facts |
| `journalcap_apply.sh` | plan / apply / rollback / confhash (backups, idempotency, unit renderers) |
| `journalcap_archive.sh` | the hourly security archive and `restore` |
| `tests/run-tests.sh` | the whole offline suite (below) |
| `tests/test-apply.sh` | apply/rollback/archive/restore/metrics tests in a fake root with stub systemctl/ufw/journalctl |
| `tests/test_journalcap_audit.py` | pytest: every grading rule with a red control, parsers, collectors, metrics |
| `tests/gen_promtool_tests.py` | writes `../alerts/journalcap.tests.yml` from the rules' annotations |
| `drill/before.sh` | the recorder of the BEFORE capture (`logs/01-before.log`, `data/before-*.json`) |
| `drill/live-cap.sh`, `drill/live-cap-host.sh` | the live namespace-cap test (throwaway namespace, `logs/02-live-cap-sentry.log`) |
| `drill/rollout.sh` | the recorder of the two-host rollout (sentry first; `PREFLIGHT_ONLY=1` changes nothing) |
| `../alerts/journalcap.rules.yml`, `../alerts/journalcap.tests.yml` | the three digest-only alerts and their promtool tests |

## What apply changes

`sudo pft-journalcap plan` prints every file body and every command before anything is changed.

1. Installs `pft-journalcap` and the updated `pft-logship` (its check reads the bridge lines in `DOCKER_NAMESPACE`).
2. `/etc/systemd/journald@pftnode.conf`: the node-log namespace (persistent, own `SystemMaxUse`, unsealed because
   node logs are not security events; the system journal stays sealed by pft-audittrail).
3. `/etc/systemd/journald.conf.d/pft-journalcap.conf`: an explicit `SystemMaxUse` for the system journal.
4. `pft-logship-dockerlog@.service.d/pft-journalcap.conf`: `LogNamespace=pftnode`, so the container log bridges
   write into the namespace. Only the bridges are restarted; they resume from their saved position.
5. `DOCKER_NAMESPACE=pftnode` in `/etc/pft-logship.env` (every other line is kept).
6. A second forwarding pair, separate from pft-logship and with its own cap: `pft-journalcap-upload-node.service`
   sends the namespace journal to the peer's `pft-journalcap-remote-node.socket` (TCP 19533, the same mutual-TLS
   keys as pft-logship, a UFW rule that allows only the peer's address). The peer stores it in
   `/var/log/journal/remote-pftnode/`, and `pft-journalcap-vacuum-node.timer` caps it.
7. `pft-journalcap-archive.timer` (hourly at :05): `archive`, then `metrics --textfile`. On the validator,
   `pft-journalcap-pull@sentry.timer` (at :25) copies the sentry's textfile so Prometheus sees both hosts.

Before journald is restarted with the new system cap and vacuumed, the first `apply` seeds the archive: a source
without a cursor yet is exported in full (every security entry still in this host's journal and in the peer's
received journal), so the vacuum loses no security event. Later runs continue from the saved cursor.
journald is restarted once to load the new system cap. A second `apply` changes nothing and restarts nothing.
Before its first write, each file is backed up (or recorded as absent) in `/var/lib/pft-journalcap/manifest`.
`rollback` restores every backup byte for byte, checks it against the recorded sha256, removes what was absent
and removes the UFW rule. It keeps the data (namespace journal, received node journals, archive) unless you pass
`--purge-data`. `confhash` prints the sha256 and mode of every managed path plus the UFW rule state, so both
"before == after rollback" and "apply == re-apply" are a single `diff`.

## Audit

`sudo pft-journalcap audit [--json]` measures every store: system journal, node namespace, the peer's received
system and node journals, and both archives. For each it reports disk use, effective cap, on-disk rate per day,
oldest entry and projected retention (cap / rate; for archives, KEEP_DAYS unless the cap is smaller). It also
reports the identifiers of the last hour. Then it grades the rules: `storage_persistent`, `seal_on`,
`system_cap_explicit`, `node_share_system` (node lines <= 5% of the system journal), `sec_local_days`,
`sec_peer_days`, `node_local_days`, `node_peer_days`, `node_ns_cap_explicit`, and `fs_use_at_caps` (the filesystem
stays <= 90% even with every store at its cap). Exit 0 = all PASS, 1 = a rule failed, 2 = usage, tool or facts error.

## Alerts

All three alerts are digest-only (quiet-alerts policy: no `page="yes"`, so they never push):
`PFTJournalcapRetentionShort` (a rule has failed for 2h), `PFTJournalcapArchiveStale` (no archive part newer than
3 h), `PFTJournalcapMetricsStale` (textfile older than 3 h, missing for a host, or collector `up 0`).

## Tests

```bash
bash journalcap/tests/run-tests.sh        # needs shellcheck, ruff, pytest, zstd, Docker (promtool); SKIP_PROMTOOL=1 skips
```

The suite runs shellcheck, ruff, pytest (grading rules with one red control each, parsers, collectors against a
stub journalctl, metrics), the wrapper's exit codes, `test-apply.sh`, and promtool check/test of the rules.
`test-apply.sh` covers dry-run, apply, re-apply, rollback, confhash equality, the configuration refusals, archive
naming, the first-apply seed (before the journald restart and vacuum), cursor continuity, failure, age and size pruning, a real `systemd-journal-remote` restore, and pull
validation. promtool has its own red control: the rules with a mutated threshold must fail. `/tmp` is noexec on
these hosts, so the suite uses `TMPDIR=$HOME/.cache` by default.
