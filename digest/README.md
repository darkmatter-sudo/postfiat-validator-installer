# digest: one daily message for everything that may not page

Part of the quiet-alerts policy (`../quiet-alerts`): only the page set (`../quiet-alerts/page-set.txt`) reaches the
phone at once; everything else is summarised here, once per UTC day, at low priority.
`pft-digest` replaces the three per-add-on digest timers (`pft-authwatch-digest`, `pft-valwatch-digest`,
`pft-upstreamwatch-digest`) with one message at 07:00 UTC.

## What the message contains

Title `Daily digest YYYY-MM-DD` (UTC day), priority low, tag `newspaper`. Body, in this order:

0. Only if `/etc/pft-digest/ack.tsv` is invalid: `Acknowledgements IGNORED, ack file invalid (<first error>; +N
   more): every alert is listed in full; see `pft-digest ack check`` (see [Acknowledgements](#acknowledgements)).
1. `Digest-only alerts, last 24 h (episodes, minutes firing):` one line per alertname and host (the `host` label,
   else `instance`, else `-`) for every alert without `page="yes"` that no active acknowledgement hides, sorted by
   minutes firing:
   `PFTJobFailed on validator: 3x, 12 min`, plus `, firing now` if it still fires. Episodes = 1-minute steps where the
   alert fires and did not fire one minute earlier; an alert that fired through the whole window counts as 1.
   The pipeline heartbeat `PFTAlertPipelineWatchdog` is excluded.
2. `Paged alerts, last 24 h (already pushed):` the same for `page="yes"` alerts, for completeness.
3. The bodies of `pft-authwatch digest --dry-run`, `pft-valwatch digest --dry-run` and `pft-upstreamwatch digest
   --dry-run`, each under its own `[title]` line; a dry run never sends or writes their stamps. An add-on with
   nothing to say adds nothing; a missing add-on adds `NAME: not installed`.
4. `Acknowledged chronic alerts (N, not listed above; ack.tsv):` the hidden alerts, same columns plus
   `- ack until <expiry> (<days> d[, EXPIRES SOON]): <reason>`; then `Expired acknowledgements` (their alerts are
   back in section 1) and `Stale acknowledgements` (active, matched no digest-only alert in 24 h: remove them).

A quiet day still sends one line (`Nothing to report: ...`), so silence means the digest itself is broken.
The body is capped at `MAX_BYTES` (3800; ntfy turns longer messages into attachments); the last kept line then says
how many lines were cut. The acknowledgement sections come last, so they are cut before any new alert.

Failures never drop the message: if Prometheus does not answer (down, HTTP error, not JSON, not a success vector,
a malformed sample) the first line is `Alert history: UNAVAILABLE (Prometheus ...)`; a failing or hanging add-on
digest (killed with its process group after `SUB_TIMEOUT`, 60 s) becomes `NAME: UNAVAILABLE (...)`. The message is
still sent and stamped, and the exit code is 1 so `pft-jobwatch` records the failed run (`PFTJobFailed`, itself
digest-only).

| Exit | Meaning |
|---|---|
| 0 | sent, dry run, or already sent today |
| 1 | sent with an UNAVAILABLE section or without the ack textfile (not writable), or the ntfy send failed (no stamp then: the next run retries) |
| 2 | bad argument/setting, or the ntfy env file is missing, lacks NTFY_SERVER/NTFY_TOPIC, or is not owned by the running uid (nothing queried, nothing sent) |

## Acknowledgements

Some digest-only alerts fire for weeks for a known reason (an upstream image finding accepted for 30 days, an
upstream feed that has not republished). Listed first every day, they bury what is new. An acknowledgement moves one
such alert, on one host, to the end of the digest until an expiry date:

```
# /etc/pft-digest/ack.tsv  (root 644; template: ack.tsv.example). ONE TAB between fields.
ALERTNAME	HOST	EXPIRES	REASON
PFTUpstreamFeedQuiet	validator	2027-01-15T07:00Z	upstream go feed not republished; our copy is its latest
```

- **Exact match only.** ALERTNAME and HOST must equal the alertname and the `on HOST` text of the digest line
  (case-sensitive; no wildcards, prefixes or regexes). An ack for an alert on `validator` does not hide it on `sentry`.
- **Expiring.** EXPIRES is UTC `YYYY-MM-DDTHH:MMZ`, at most `ACK_MAX_DAYS` (30) ahead. At the expiry minute the ack
  stops applying: the alert is listed in section 1 again and the ack appears under `Expired acknowledgements` until
  it is renewed or removed. Within `ACK_SOON_DAYS` (3) of expiry the line says `EXPIRES SOON`.
- **Chronic only.** An ack hides an alert only while it fired through the whole window without a new start; if it
  started again in the last 24 h (a new episode, a changed finding) it stays in section 1, in full.
- **Page alerts are untouchable.** An ack naming an alertname from `/etc/pft-digest/page-set.txt` (copy of
  `../quiet-alerts/page-set.txt`, refreshed by every install) is an error, and `page="yes"` rows are never hidden even
  if the page set were incomplete (the ack then shows as stale). Pushes are not affected at all: acks only change the
  digest text.
- **Strict parser, fail-open.** Any problem rejects the whole file and NO ack is applied: wrong field count, spaces
  instead of TABs, an invalid alertname or host, a page-set or heartbeat alertname, a bad or too distant expiry, an
  empty, padded, over-120-character or control-character reason (CRLF line endings too), a duplicate alertname+host,
  more than 200 entries, a file over 64 KiB, not UTF-8, a symlink, not owned by the running uid (root) or writable by
  group/other, or an unreadable page set. The digest then starts with the `Acknowledgements IGNORED` line and lists
  everything in full, and `PFTDigestAckInvalid` (digest-only) fires. A missing ack.tsv means no acks and is fine.

```
sudo pft-digest ack check   # read-only: exit 0 valid (or absent), 1 invalid with one ERROR line per problem
sudo pft-digest ack list    # read-only: active / expiring / expired, expiry, days left, reason (exit 1 if invalid)
sudo pft-digest metrics     # refresh the textfile now (send does it daily); --stdout prints it instead
```

Metrics (textfile `/var/lib/pft-exporter/textfile/pft_digest_ack.prom`, written by `send` and `metrics`, never by a
dry run): `pft_digest_ack_file_valid` (0 = rejected), `pft_digest_ack_file_present`, `pft_digest_ack_errors`,
`pft_digest_ack_entries{state="active"|"expired"}` (0 while rejected), `pft_digest_ack_last_check_timestamp_seconds`.
Rule `../alerts/digest.rules.yml`: `PFTDigestAckInvalid` when `pft_digest_ack_file_valid == 0` for 5 min,
`notify="digest"`, no page label (tests: `../alerts/digest.tests.yml`). `install.sh` appends the textfile age line (26h) and
`require pft_digest_ack.prom` to `/etc/pft-rulecheck.conf` once, if pft-rulecheck is installed.

## Install (host running `../alerts`, validator)

```
sudo ./install.sh              # script + units, /etc/pft-digest/page-set.txt, ack.tsv from ack.tsv.example if absent,
                               # one dry run (printed, nothing sent), ack check + metrics, enable pft-digest.timer,
                               # disable the three old digest timers (their unit files stay)
sudo ./install.sh --uninstall  # disable pft-digest.timer; old timers come back only with LEGACY_DIGEST=1 (below)
sudo pft-digest send --dry-run # preview today's message
sudo pft-digest send --force   # send now even if today's stamp exists
```

The per-add-on installs now refuse to bring their own digest timer back: `../valwatch/install.sh --digest` and
`../upstreamwatch/install.sh --digest` exit 3, and `../authwatch/install.sh --pull` no longer enables
`pft-authwatch-digest.timer`, unless `LEGACY_DIGEST=1` is set. Their `--uninstall` paths are unchanged.

Settings (environment): `PROM_URL` (http://127.0.0.1:9090), `NTFY_ENV` (/etc/postfiat-monitor.env, root 600),
`STATE_DIR` (/var/lib/pft-digest, day stamp `digest-last`), `SUBDIGESTS`, `SUB_TIMEOUT`, `MAX_BYTES`, `ACK_FILE`
(/etc/pft-digest/ack.tsv), `PAGE_SET` (/etc/pft-digest/page-set.txt), `ACK_MAX_DAYS` (30), `ACK_SOON_DAYS` (3),
`TEXTFILE_DIR` (/var/lib/pft-exporter/textfile).
The only host covered is the one running `../alerts` (the validator): the sentry runs no Prometheus and no digest;
its alerts are evaluated there (`host="sentry"`) and acknowledged in the validator's ack.tsv.
The unit runs as root in the same sandbox as `pft-authwatch-digest.service`, `TimeoutStartSec=300`,
`Persistent=false` (a boot or an install never sends).

## Uninstall

```
sudo ./install.sh --uninstall   # disable pft-digest.timer (no daily message from now on), remove the ack textfile
```

The default uninstall disables the timer and removes `/var/lib/pft-exporter/textfile/pft_digest_ack.prom` and the
`require pft_digest_ack.prom` line of `/etc/pft-rulecheck.conf` (its `textfile` age line stays, harmless without the file). Kept:
`/usr/local/bin/pft-digest`, the unit files `/etc/systemd/system/pft-digest.service` and
`/etc/systemd/system/pft-digest.timer`, `/var/lib/pft-digest/` (the day stamp `digest-last`) and `/etc/pft-digest/`
(`ack.tsv`, your acknowledgements, and `page-set.txt`). The three old per-add-on digest timers stay disabled; bring them back with
`sudo LEGACY_DIGEST=1 ../authwatch/install.sh --pull --host sentry`,
`sudo LEGACY_DIGEST=1 ../valwatch/install.sh --digest` and `sudo LEGACY_DIGEST=1 ../upstreamwatch/install.sh --digest`.
For a full removal also `sudo rm -r /usr/local/bin/pft-digest /var/lib/pft-digest /etc/pft-digest` and the two unit files, then
`sudo systemctl daemon-reload`, `pft-jobwatch forget pft-digest.timer`, `pft-schedaudit accept` and
`pft-integrity accept`.

## Tests

```
TMPDIR=$HOME/.cache python3 -B -m unittest -v digest/tests/test_digest.py   # 47 cases, stub Prometheus + stub ntfy
TMPDIR=$HOME/.cache python3 -B -u digest/tests/mutate.py                    # 34 mutants, each must be CAUGHT
TMPDIR=$HOME/.cache bash digest/tests/test-legacy-guards.sh                 # old digest installs stay off
TMPDIR=$HOME/.cache bash digest/tests/record.sh                             # all of the above + lint + promtool + RED
```

`TMPDIR` must allow exec (the tests write stub add-on digests there); `/tmp` is `noexec` on the reference hosts.
The tests cover: section order and sorting, heartbeat exclusion, whole-window episodes, host fallback, quiet day,
once per UTC day + `--force` + day rollover + a non-UTC `TZ`, Prometheus down / not JSON / empty / error status (also with a valid vector) / data not an object / NaN, Inf or negative value /
HTTP 500 / matrix / malformed sample, add-on digest empty / content / already sent / failing / missing / hanging
(process group killed within 15 s), size cap with an exact cut count, ntfy env not owned / missing / incomplete,
dry run without an env, real POST headers (title, low priority, bearer token only when set), ntfy HTTP 500 (no
stamp), bad arguments and settings.
Acknowledgements (13 cases): a chronic alert moves to the last section with expiry and reason; an acked alert that
started again stays first; exact matching (case, alertname prefix, host prefix); 20 rejected line shapes, each
failing open (check exit 1, IGNORED line, every alert in full); file-level rejections (group/other-writable,
symlink, missing page set, not UTF-8, over 64 KiB); an invalid file still sends everything and sets
`pft_digest_ack_file_valid 0`; expiry at the exact minute, the 30-day horizon to the minute, `EXPIRES SOON` to the
minute; page alerts never hidden (even with an incomplete page set) and every real page-set name refused; Prometheus
down (expired acks still listed, no stale claims); `MAX_BYTES` with 150 acked + 20 new alerts (every new alert kept,
acked lines cut first, exact cut count); `ack check` / `ack list` read-only (no file, textfile or query); metrics via
`metrics`, `metrics --stdout` and `send` (none on a dry run, no temp file left, unwritable dir = exit 1 but sent);
bad ack settings. The ack file owner check needs a second uid, so it is proven on the host (root-owned file read by
a non-root `pft-digest ack check`). `mutate.py` holds 19 base mutants (D06, D10, D14, D15 and D18 re-targeted at
the current code: on the base commit e265aedf each matched 0 or 4 times, so `mutate.py` exited 1 there) and 15 ack
mutants (A01-A15).

## Evidence (task_635e)

Code freeze: `f1e3da4e9a4abd4e41d179d43f64bcfc0e92b60b` (code, tests, rule, install, README) +
`c9ad705decad816494dc285bb2bdaf26e871bf00` (live-run.sh only: wait for the first rule evaluation before reading its
health). The evidence commit adds `logs/` and this section. `logs/SHA256SUMS` covers every log.

| log | what | key lines |
|---|---|---|
| `logs/01-offline.log` | `tests/record.sh` at c9ad705: ruff, shellcheck, 47 unit tests, 34 mutants, promtool check + test, RED (ack tests vs e265aedf must fail), legacy guards + RED, fleet tests | mutants L125, RED L409, RESULT L457 |
| `logs/02-live.log` | `drill/live-run.sh` RUN=02 on the validator, from the base pft-digest (e265aedf) | before/after diff L178, MAX_BYTES L241, fail-open L274, throwaway send L322, rulecheck L354, integrity L365, operator topics 0 L377, RESULT L380 |

Run 01 of the live runner stopped at one CHECK FAIL (it read the new rule's health 8 s after the reload, before its
first evaluation: `unknown`); the runner was fixed in c9ad705, the host rolled back to e265aedf (integrity accepted)
and run 02 recorded from that base. A fresh public-clone transcript (`drill/fresh-clone.sh`) is added as
`logs/03-fresh-clone.log` in the commit after this one.
