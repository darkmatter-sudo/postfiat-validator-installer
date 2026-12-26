# digest: one daily message for everything that may not page

Part of the quiet-alerts policy (`../quiet-alerts`): only the page set (`../quiet-alerts/page-set.txt`) reaches the
phone at once; everything else is summarised here, once per UTC day, at low priority.
`pft-digest` replaces the three per-add-on digest timers (`pft-authwatch-digest`, `pft-valwatch-digest`,
`pft-upstreamwatch-digest`) with one message at 07:00 UTC.

## What the message contains

Title `Daily digest YYYY-MM-DD` (UTC day), priority low, tag `newspaper`. Body, in this order:

1. `Digest-only alerts, last 24 h (episodes, minutes firing):` one line per alertname and host (the `host` label,
   else `instance`, else `-`) for every alert without `page="yes"`, sorted by minutes firing:
   `PFTJobFailed on validator: 3x, 12 min`, plus `, firing now` if it still fires. Episodes = 1-minute steps where the
   alert fires and did not fire one minute earlier; an alert that fired through the whole window counts as 1.
   The pipeline heartbeat `PFTAlertPipelineWatchdog` is excluded.
2. `Paged alerts, last 24 h (already pushed):` the same for `page="yes"` alerts, for completeness.
3. The bodies of `pft-authwatch digest --dry-run`, `pft-valwatch digest --dry-run` and `pft-upstreamwatch digest
   --dry-run`, each under its own `[title]` line; a dry run never sends or writes their stamps. An add-on with
   nothing to say adds nothing; a missing add-on adds `NAME: not installed`.

A quiet day still sends one line (`Nothing to report: ...`), so silence means the digest itself is broken.
The body is capped at `MAX_BYTES` (3800; ntfy turns longer messages into attachments); the last kept line then says
how many lines were cut.

Failures never drop the message: if Prometheus does not answer (down, HTTP error, not JSON, not a success vector,
a malformed sample) the first line is `Alert history: UNAVAILABLE (Prometheus ...)`; a failing or hanging add-on
digest (killed with its process group after `SUB_TIMEOUT`, 60 s) becomes `NAME: UNAVAILABLE (...)`. The message is
still sent and stamped, and the exit code is 1 so `pft-jobwatch` records the failed run (`PFTJobFailed`, itself
digest-only).

| Exit | Meaning |
|---|---|
| 0 | sent, dry run, or already sent today |
| 1 | sent with an UNAVAILABLE section, or the ntfy send failed (no stamp then: the next run retries) |
| 2 | bad argument/setting, or the ntfy env file is missing, lacks NTFY_SERVER/NTFY_TOPIC, or is not owned by the running uid (nothing queried, nothing sent) |

## Install (host running `../alerts`, validator)

```
sudo ./install.sh              # script + units, one dry run (printed, nothing sent), enable pft-digest.timer,
                               # disable the three old digest timers (their unit files stay)
sudo ./install.sh --uninstall  # disable pft-digest.timer; old timers come back only with LEGACY_DIGEST=1 (below)
sudo pft-digest send --dry-run # preview today's message
sudo pft-digest send --force   # send now even if today's stamp exists
```

The per-add-on installs now refuse to bring their own digest timer back: `../valwatch/install.sh --digest` and
`../upstreamwatch/install.sh --digest` exit 3, and `../authwatch/install.sh --pull` no longer enables
`pft-authwatch-digest.timer`, unless `LEGACY_DIGEST=1` is set. Their `--uninstall` paths are unchanged.

Settings (environment): `PROM_URL` (http://127.0.0.1:9090), `NTFY_ENV` (/etc/postfiat-monitor.env, root 600),
`STATE_DIR` (/var/lib/pft-digest, day stamp `digest-last`), `SUBDIGESTS`, `SUB_TIMEOUT`, `MAX_BYTES`.
The unit runs as root in the same sandbox as `pft-authwatch-digest.service`, `TimeoutStartSec=300`,
`Persistent=false` (a boot or an install never sends).

## Uninstall

```
sudo ./install.sh --uninstall   # disable pft-digest.timer (no daily message from now on)
```

The default uninstall only disables the timer. Kept: `/usr/local/bin/pft-digest`, the unit files
`/etc/systemd/system/pft-digest.service` and `/etc/systemd/system/pft-digest.timer`, and `/var/lib/pft-digest/`
(the day stamp `digest-last`). The three old per-add-on digest timers stay disabled; bring them back with
`sudo LEGACY_DIGEST=1 ../authwatch/install.sh --pull --host sentry`,
`sudo LEGACY_DIGEST=1 ../valwatch/install.sh --digest` and `sudo LEGACY_DIGEST=1 ../upstreamwatch/install.sh --digest`.
For a full removal also `sudo rm -r /usr/local/bin/pft-digest /var/lib/pft-digest` and the two unit files, then
`sudo systemctl daemon-reload`, `pft-jobwatch forget pft-digest.timer`, `pft-schedaudit accept` and
`pft-integrity accept`.

## Tests

```
TMPDIR=$HOME/.cache python3 -B -m unittest -v digest/tests/test_digest.py   # 29 cases, stub Prometheus + stub ntfy
TMPDIR=$HOME/.cache python3 -B -u digest/tests/mutate.py                    # 19 mutants, each must be CAUGHT
TMPDIR=$HOME/.cache bash digest/tests/test-legacy-guards.sh                 # old digest installs stay off
```

`TMPDIR` must allow exec (the tests write stub add-on digests there); `/tmp` is `noexec` on the reference hosts.
The tests cover: section order and sorting, heartbeat exclusion, whole-window episodes, host fallback, quiet day,
once per UTC day + `--force` + day rollover + a non-UTC `TZ`, Prometheus down / not JSON / empty / error status (also with a valid vector) / data not an object / NaN, Inf or negative value /
HTTP 500 / matrix / malformed sample, add-on digest empty / content / already sent / failing / missing / hanging
(process group killed within 15 s), size cap with an exact cut count, ntfy env not owned / missing / incomplete,
dry run without an env, real POST headers (title, low priority, bearer token only when set), ntfy HTTP 500 (no
stamp), bad arguments and settings.
