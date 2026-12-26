# pft-rollout: two-host canary image rollout with auto-rollback

[`upgrade/postfiat-upgrade.sh`](../upgrade/postfiat-upgrade.sh) pulls the rolling image and restarts one host. It has
no health gate, no soak and no way back: if a new image starts but never syncs, the node stays down until someone
notices. `pft-rollout` rolls an image across a validator and its sentry one host at a time, sentry first (the
canary), and puts the previous image back on any host that does not pass the gate.

```
preflight (all hosts, changes nothing)
  foundation build_version known | no pft-maint data-collection lock | each running image still in the local store
  each host healthy now (same conditions as the gate)          any failure -> exit 4, nothing touched
for host in hosts.conf order (sentry, then validator):
  target = docker pull IMAGE_TAG   (or --no-pull --target REF: a local image, for drills)
  pft-maint start (window, pushed to the sentry) + Alertmanager silence
  deploy:  target == running image -> docker restart (no-op rollout, still gated)
           compose container       -> retag IMAGE_TAG, docker compose up -d   (keeps COMPOSE_FILE overrides)
           docker run container    -> retag, stop, rename to NAME-prerollout-<run>, docker run with the same config,
                                      compare the new container's config with the old one (drift = fail)
  gate  (<= GATE_TIMEOUT) -> soak (SOAK_SEC) -> PASS: pft-maint end, next host
                                             -> FAIL: restore recorded image, re-gate, pft-maint end, STOP
```

| File | What |
|---|---|
| `pft-rollout.sh` | `plan [--json]`, `run --yes [--target REF --no-pull]`, `status [--json]`, `rollback --yes [--host L]` |
| `hosts.conf.example` | host list in rollout order: `host LABEL local\|ssh SSH_TARGET\|- CONTAINER MIN_PEERS`, optional `post LABEL COMMAND...` |
| `tests/test-rollout.sh` | 20 offline cases with fake docker/ssh/sudo/curl/pft-maint and a fake clock; `--mutants` runs 15 mutation controls |
| `tests/stubs/` | the fakes (the docker fake keeps per-host JSON state and parses `docker run` flags back into inspect output) |

## Usage

```bash
sudo install -D -m 0644 rollout/hosts.conf.example /etc/pft-rollout/hosts.conf   # edit SSH target / peers
rollout/pft-rollout.sh plan                      # read-only: images, digests, rollback image present, health, locks
rollout/pft-rollout.sh run --yes                 # pull IMAGE_TAG on each host in turn, gate, soak, promote
rollout/pft-rollout.sh status --json             # running image per host + last run + lock state
rollout/pft-rollout.sh rollback --yes            # put back the recorded image on hosts the last run promoted
```

Run it as a user with passwordless `sudo` on the validator host and `ssh SSH_TARGET sudo -n` access to the sentry
(or as root with an ssh config for the sentry). Every command on a host goes through `sudo -n` / `ssh ... sudo -n`.

### Post commands

A `docker run` recreate gives the sentry a new container and usually a new bridge IP. Add-ons keyed to the container
need a nudge: [pft-egress](../egress/README.md) renders its default-deny rules for the container's IP and would
otherwise wait up to 5 minutes for its reapply timer. A `post` line in `hosts.conf` runs a command as root on that host
(`bash -c`, through the same `sudo -n` / ssh path) every time the container has been started on a new or restored image:
after deploy (before the health gate), after a no-op restart, and after a rollback restore.

```
post sentry pft-egress reapply --container postfiatd-sentry
```

Several `post` lines for one host run in order, joined with `&&`. A failing post command counts as a failed deploy
(restore + re-gate, stop) or, after a restore, as a failed rollback (exit 5). Its output is printed with a `post:`
prefix, and each run is a `post_hook` audit event with its exit code. `plan` shows the post command per host.

## Uninstall

There is no uninstall mode: `pft-rollout.sh` runs from the checkout and installs nothing but its host list.
Remove `/etc/pft-rollout/hosts.conf` (and the directory) by hand when you stop using it. Its run state and audit
log (below) are kept; they are history, not configuration.

## Health gate and thresholds

A poll is `server_info` from inside the container (`docker exec NAME curl 127.0.0.1:5005`). It passes only if ALL hold:

| Condition | Default | Env |
|---|---|---|
| `server_state` is `full` or `proposing` | | |
| `build_version` equals the foundation RPC's | https://rpc.testnet.postfiat.org | `FOUNDATION_RPC` |
| `peers` >= the host's `MIN_PEERS` column | 5 (example conf) | `hosts.conf` |
| validated ledger `age` <= | 20 s | `MAX_LEDGER_AGE` |

| Phase | Default | Env |
|---|---|---|
| poll interval | 10 s | `POLL_SEC` |
| gate: first passing poll within | 1800 s | `GATE_TIMEOUT` |
| soak after the gate | 300 s | `SOAK_SEC` |
| soak fails after N consecutive failing polls | 3 | `SOAK_BAD_POLLS` |
| validated `seq` must advance over the soak by | 10 | `MIN_ADVANCE` |
| rollback re-gate within | 1800 s | `ROLLBACK_TIMEOUT` |

The gate timeout is long on purpose: a restarted node can take 15+ minutes to reach `full` again.

## Failure matrix

| What fails | What pft-rollout does | Other host | Exit |
|---|---|---|---|
| another run holds the lock | refuses | untouched | 4 |
| pft-maint data-collection lock held | refuses | untouched | 4 |
| foundation RPC build unknown | refuses | untouched | 4 |
| a running image is not in the local store (no way back) | refuses | untouched | 4 |
| a host is unhealthy before the run | refuses | untouched | 4 |
| pull fails / `--target` missing on a host | that host is not changed, stop | later hosts untouched | 1 |
| pft-maint start or the silence fails | that host is not changed, stop | later hosts untouched | 1 |
| recreate drifts from the old container's config | restore + re-gate, stop | later hosts untouched | 1 |
| post command fails after deploy | restore (post runs again) + re-gate, stop | later hosts untouched | 1 |
| gate timeout, wrong build, too few peers, stale ledger | restore + re-gate, stop | later hosts untouched | 1 |
| soak: 3 failing polls in a row or ledger not advancing | restore + re-gate, stop | later hosts untouched | 1 |
| second host (validator) fails | validator restored; sentry stays on the new image (it passed) | promoted | 1 |
| restore or re-gate fails | `ROLLBACK FAILED`, recorded image + digest printed for manual action | later hosts untouched | 5 |
| SIGINT/SIGTERM during a host | restore that host, stop | later hosts untouched | 6 |

"Restore" means: retag `IMAGE_TAG` to the recorded image ID; compose -> `docker compose up -d`; docker run -> remove
the new container, rename `NAME-prerollout-<run>` back, restart policy back to `unless-stopped`, start it (the exact
old container). Then the container's image ID is compared with the recorded one before the re-gate.

## Audit log and state

`$STATE_DIR` (default `~/.local/state/pft-rollout`): `audit.jsonl` gets one JSON line per event (`run_start`,
`preflight_ok`, `host_start`, `target`, `window_open`, `post_hook`, `deployed`, `gate_pass`/`gate_fail`, `soak_pass`/`soak_fail`,
`rollback_start`, `rollback_done`/`rollback_fail`, `window_close`, `host_done`, `run_end`), each with `ts`, `run` and
`host`. `last-run.json` holds the recorded image ID + repo digest, target, mode and result per host, which
`rollback` and `status` read. `rollout.lock` is an `flock` lock.

## Alerting during a rollout

Each host step opens a [pft-maint](../maint/README.md) window on the validator host (pushed to the sentry, so the
watchdog, health monitor and integrity monitor on both hosts suppress) and an Alertmanager silence (`SILENCE_MATCHER`,
default `alertname=~.+`, i.e. every alert on that Alertmanager) that lasts GATE_TIMEOUT + SOAK_SEC + ROLLBACK_TIMEOUT + 25 min. The window is ended when the host is
done. The silence is NOT expired early: `PFTContainerRestarted` stays true for 15 minutes after a container start, so
an early expiry would page. pft-maint itself sends one `[MAINT]` start and one end message per window by design.

## Tests

`tests/test-rollout.sh` (no root, no network, nothing on the hosts touched). Cases: gate pass on both hosts (config
preserved, canary first, one window + silence per host), gate timeout on the canary, second-host failure, rollback
re-gate failure, lock contention, missing previous image, no-op rollout, soak failure, data-collection lock, config
drift, wrong build, too few peers, stale ledger, drill path (`--target` image on the sentry only), manual rollback,
read-only `plan`/`status`, post command (runs after deploy and before the gate, runs again after a rollback restore,
a failing post command rolls back, a post line for an unknown host is a config error). `--mutants` applies 15 one-line mutations to a copy of the script (build check off, continue
after a failed host, no lock, no recorded-image check, rollback without re-gate, no soak, no drift check, peers check
off, ledger-age check off, data-collection lock check off, restore forcing restart=unless-stopped, post failure ignored, no post after deploy, no post after restore, post lines not
parsed); each must make at least one case FAIL.

Published runs (Ubuntu 22.04, no host touched): `logs/rollout/test-1.log` and `test-2.log` (16/16 each; test-2 is after the
CapDrop assertion was made null-safe), `mutants-1-timeout.log` (M1-M8 caught, then stopped by a 1200 s outer `timeout`, exit 124,
M9-M10 not reached), `mutants-2.log` (full run, M1-M11 all caught, 0 not caught). The `jq: error ... Cannot iterate over null`
line in mutants-2 comes from the CapDrop assertion running against M7's drifted container (CapDrop missing); the case still FAILed
as intended, and the assertion now reads `CapDrop // []`. `test-3.log` (20/20) and `mutants-3.log` (M1-M15 all caught, 0 not caught) are after the post-command
change (cases 17-20, mutants M12-M15).

### Live drill checker

`drill/check-drill.sh noop|badimage AUDIT_JSONL RUN_ID FACTS_JSON` gives the PASS/FAIL verdict for the live no-op run
and the bad-image drill. It reads only what a run leaves behind: the audit lines of that run ID, plus a facts file
that the drill wrapper writes (exit code, sentry and validator container image ID and `StartedAt` before and after,
number of messages on the throwaway alert topic). `noop` needs exit 0 and, on both hosts in canary order, a target
equal to the recorded image, gate and soak PASS, promotion, no rollback, a restart (`StartedAt` changed) and the same
image ID. `badimage` needs exit 1, a sentry deploy, gate FAIL and rollback re-gate PASS, the sentry back on its
recorded image, no validator audit event, the validator's image ID and `StartedAt` unchanged, and 0 alert-topic
messages (a missing count is a FAIL, not 0). Both modes also need log forwarding (pft-logship) to have re-attached:
the relay's `pft-logship-dockerlog@postfiatd-sentry` unit active, and a sentry line in the validator's remote journal
newer than the moment pft-rollout returned (a missing or equal timestamp is a FAIL).

The checker is tested before any live run. `tests/test-check-drill.sh` runs pft-rollout.sh against the
test-rollout.sh stubs (a no-op run, a real upgrade, a bad-image drill, and a bad-image drill whose rollback also
fails), builds the facts from the stub containers, and checks each positive verdict. It then runs 16 negatives (plus 2 usage-error cases)
(e.g. validator restarted, alert message received, alert count missing, sentry left on the bad image,
`rollback_done` removed, wrong run ID, an upgrade passed off as a no-op), each of which must print one exact
`FAIL <check>` line. `tests/mutants-check-drill.sh` weakens one check at a time (C1-C11) and requires
test-check-drill.sh to fail on each mutant. Published run: `logs/rollout/checker-1.log` (shellcheck clean, 20/20,
C1-C8 all caught, test-rollout.sh still 20/20 after the sourcing guard was added).

### Live drill wrapper

`bash drill/live-run.sh noop|badimage` (from `rollout/`, output tee'd) runs one live drill end to end. Run it as the
controller user whose ssh config reaches the relay, with passwordless sudo: every privileged command goes through
`sudo -n` (run as root, the relay ssh alias is missing and the first live attempt stopped in preflight).

1. Preflight, before anything changes: relay reachable, Alertmanager ready, no pft-maint data-collection lock, every
   notifier env file present, no leftover drill files, and (badimage) no drill tag on the relay yet.
2. Notifiers: `/etc/postfiat-monitor.env` and `/etc/pft-integrity.env` here, `/etc/pft-watchdog/ntfy.env` and
   `/etc/pft-integrity.env` on the relay get a random throwaway ALERT topic (`NTFY_TOKEN` dropped). A drill-only
   `/etc/pft-maint/ntfy.env` on both hosts points at a second throwaway MAINT topic, so the expected `[MAINT]`
   start/end messages are kept apart from real alerts. Each file's sha256 is recorded under its full `host:path` key,
   and an EXIT trap restores every file and prints the sha256 compare, also when the drill stops early. The
   Alertmanager bridge is silenced by pft-rollout's own per-host silence, which is part of what is under test.
3. badimage: on the relay, `pft-rollout-drill:bad` is built `FROM` the sentry's running image ID with
   `ENTRYPOINT ["/bin/sh","-c","exec sleep infinity"]`. The container starts and stays up, but the node never
   answers, so the sentry gate fails and pft-rollout must roll it back. Nothing is pulled from a registry.
4. Image ID + `StartedAt` of both containers before and after `pft-rollout.sh run --yes --no-pull --target T`
   (noop: T = the running tag; badimage: T = the drill tag). The drill tag is removed afterwards.
5. Log forwarding: wait up to `LOGSHIP_WAIT` (120 s) for a `postfiatd-sentry` entry in `/var/log/journal/remote`
   (read newest-first, `journalctl -r -n 1`) that is newer than the moment pft-rollout returned, and read the relay's
   bridge unit state. By then the old container is gone (noop) or the original runs again (badimage), so that line
   can only come from the container now running.
6. Both throwaway topics are read back from ntfy (an unreadable topic gives a `null` count, which the checker fails),
   the facts JSON is written next to the audit log, and `check-drill.sh` gives the verdict (the wrapper's exit code).

`tests/test-live-run.sh` runs the wrapper against the same stubs with notifier files in temp dirs: a no-op and a
bad-image drill (verdict PASS, every notifier on the throwaway topics while each pft-maint window was open, files
restored byte-identical, no topic or token in the output), an alert message on the throwaway topic and an unreadable
topic (both FAIL), and four early stops (data-collection lock, existing relay `pft-maint/ntfy.env`, drill tag already
present, drill build failing after the redirect: trap restores everything). `tests/mutants-live-run.sh` W1-W8 removes
one safety property at a time (restore, trap, null count, lock check, token drop, rmi, MAINT topic, overwrite
guard; W9 journal read without `-r`, W10 logship facts dropped), and the suite must fail on each one. The
logship check added three cases (stale line, no line, bridge unit failed; each must print the exact FAIL line) and
fake `journalctl`/`systemctl` stubs. Latest run: `logs/rollout/live-run-tests-2.log` (shellcheck clean, test-rollout 20/20,
test-check-drill 25/25, live-run 11/11, C1-C11 and W1-W10 all caught). Earlier published run: `logs/rollout/live-run-tests-1.log` (shellcheck clean,
live-run 8/8, W1-W8 all caught, test-check-drill.sh 20/20 and test-rollout.sh 20/20 with the extended stubs).

Privilege fixes after the first live run (stub `sudo` now sets `STUB_SUDO`, and the stubs of root-only tools refuse
calls without it): live-run.sh runs as the controller user (W11-W13: lock list, integrity verify and the sudo
preflight without sudo), and env files are hashed by `sudo -n sha256sum FILE`, not through an unprivileged `<`
redirect, which gave an empty hash and a vacuous "matches: yes" in live run noop-1 (W14, W15: an empty or non-64-hex
pre-drill hash stops the drill before any change). A W16 mutant that drops the `-n` guard in the restore compare is
equivalent while the W15 guard holds and is documented in the harness instead of counted.
Runs: `logs/rollout/live-run-tests-3.log` (13/13, 20/20, 25/25, shellcheck clean; W16 shown NOT CAUGHT) and
`logs/rollout/mutants-4.log` (W1-W15 all caught).

### Live results

| run | log | result |
|---|---|---|
| noop-1 (code 43c18b1) | `logs/rollout/live-noop-1.log` | PASS 21/21: sentry gate 44 s, validator gate 41 s, 300 s soak each, ALERT topic 0 messages, integrity PASS both hosts. Restore line "yes" for the local env files was vacuous (empty hashes, fixed in 268ee4f); `logs/rollout/live-noop-1-manual-sha.log` shows both files byte-identical to the originals, mode 600, no leftovers |
| noop-2 (code 268ee4f) | `logs/rollout/live-noop-2.log` | PASS 21/21: sentry gate 45 s, validator gate 42 s, 300 s soak each, sentry promoted before the validator started, ALERT topic 0 messages, all four env files restored with a verified sha256, integrity PASS both hosts |
| badimage-1 (code 268ee4f) | `logs/rollout/live-badimage-1.log` | PASS 15/15: sentry gate FAIL after 300 s (state=down), rollback to the recorded image ID, re-gate PASS after 44 s, validator image ID and StartedAt unchanged, drill image removed, ALERT topic 0 messages, every env file restored with a verified sha256, integrity PASS both hosts |

The drill image build on the relay took about 4 min (legacy builder, containerd image store, 8 GB image), which counts
toward the drill, not the gate.

## Limits

- Two-host design tested with one compose host and one `docker run` host. The `docker run` recreate keeps user, env,
  command, mounts, ports, log driver/options, network, restart policy, security_opt, caps, read-only root, tmpfs, pids
  and memory limits; anything else (ulimits, DNS, extra hosts, devices) is not re-applied, but the drift check compares
  ulimits, DNS, extra hosts and privileged too, so a container that uses them rolls back instead of losing them.
- The rolling `testnet-light-latest` tag is used (per Post Fiat's validator guide), not a pinned digest. The digest
  actually running before and after is recorded in the audit log and state file.
- The previous `docker run` container is kept stopped as `NAME-prerollout-<run>` for `rollback`; remove old ones by hand.
- Only one Alertmanager silence target (`AM`) is supported; `AM=none` / `MAINT_CMD=none` disable silence / window.
