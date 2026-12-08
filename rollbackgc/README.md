# rollbackgc: inventory and safe retirement of node rollback containers

`pft-rollbackgc` finds the stopped copies of the node container that other add-ons keep for rollback, tells you which
ones are still needed, and removes only the ones that are not, without ever touching the volumes they share with the
live node.

## Why

Every add-on that re-creates the node container with `docker run` keeps the previous container stopped as
`<name>-pre<tag>-<id>` (restart policy `no`) so it can roll back:

| tag | add-on | state file that names it (`old_container`) |
|---|---|---|
| `preconfine` | [../confine](../confine) | `/var/lib/pft-confine/<name>.json` |
| `presc` | [../seccomp](../seccomp) | `/var/lib/pft-seccomp/apply-<name>.json` |
| `preaa` | [../apparmor](../apparmor) | `/var/lib/pft-apparmor/apply-<name>.json` |
| `precd` | [../coredump](../coredump) | (snapshot dir) |
| `prenet` | [../rpcauthz](../rpcauthz) `fix-sentry-network.sh` | none (kept for the script's own rollback) |
| `prerecreate`, `preshutdown` | cluster drill, [../shutdown](../shutdown) | none |

Nothing removed them, so they pile up. Each copy mounts the **same** volumes as the live node: the ledger database,
the config and (on a `docker run` sentry) an anonymous log volume. The usual cleanup commands are dangerous here:
`docker rm -v` removes a copy's anonymous volumes, and `docker volume prune` / `docker system prune` remove every
volume that no container currently references. `pft-rollbackgc` never runs any of them.

## Rules

A copy is **eligible** for retirement only if all of these hold:

- it is stopped and its restart policy is `no`;
- no current add-on state file (`REF_GLOBS`) names it as `old_container` (unless that state says `rolled_back: true`);
  superseded, timestamped state files (`apply-*.json.<UTC>`) do not count;
- it stopped more than `RETENTION_DAYS` ago (default 3), **or** it is beyond the `KEEP_MAX` newest unreferenced copies
  of its live container (default 1).

Findings per copy: `eligible_stale`, `eligible_over_keep_max`, `unsafe_running`, `unsafe_restart_policy` (a copy with
a restart policy can start on the live node's volumes after a reboot), `referenced`, `shared_volume`,
`image_differs` (rolling back would also change the image). Per host: `dangling_reference` (a state file names a copy
that no longer exists, so that add-on cannot roll back) and `live_missing`.

Referenced copies are an add-on's rollback path and are **always kept**; retire them through that add-on.

## Commands

```
sudo pft-rollbackgc list [--json]      every copy: decision, status, restart policy, age, image, shared volumes, refs
sudo pft-rollbackgc check              exit 0 clean, 1 unsafe copy or live container missing, 2 eligible copies
sudo pft-rollbackgc retire             dry run (default): BEFORE snapshot, REFUSE lines with reasons, PLAN lines
sudo pft-rollbackgc retire --apply     remove the eligible copies, then assert
sudo pft-rollbackgc collect            write pft_rollbackgc_<host>.prom (the 15-minute timer runs this)
sudo pft-rollbackgc pull --host NAME   validator: copy the peer's textfile through PULL_SSH (pull timer)
```

`retire --apply`:

1. refuses everything if a live node's `server_state` is not `full`/`proposing`/`validating`;
2. snapshots the volume list and each live container's id, mounts, running state and `server_state`;
3. per eligible copy: re-reads it (`docker inspect NAME`) and re-reads the state files; refuses if the id, running
   state, restart policy or references changed since the plan; then runs exactly `docker rm NAME`
   (no `-v`, no `-f`; there is one `rm` call site in the code and the tests assert it);
4. takes the AFTER snapshot and asserts: volume list identical, live id/mounts/running/`server_state` unchanged.
   Any difference is `ASSERT FAIL` and exit 1.

## Install

```
sudo ./install.sh --host sentry          # on the sentry (CONTAINERS=postfiatd-sentry)
sudo ./install.sh --host validator       # on the validator (CONTAINERS=postfiatd)
# validator, for the sentry's metrics: add PULL_SSH= to /etc/pft-rollbackgc.env (see the example), then
sudo ./install.sh --pull sentry
```

The collect unit runs as root with no capabilities, `ProtectSystem=strict`, only `AF_UNIX` (the docker socket) and
only the textfile dir writable. It never removes anything: retirement is always a manual command.
Afterwards run `pft-integrity accept`, `pft-schedaudit accept` and `pft-jobwatch inventory` (new timers).

## Metrics

`pft_rollbackgc_{up, live_present, copies, eligible_copies, unsafe_copies, referenced_copies,
oldest_copy_age_seconds, findings{kind}, report_timestamp_seconds}`, every sample labelled `host` first
(the pull validates that).

## Alert

`PFTRollbackCopies` ([../alerts/rollbackgc.rules.yml](../alerts/rollbackgc.rules.yml), severity `warning`,
`notify: digest`, so it never pages): for 6 h a host reports an eligible or unsafe copy, a missing live container, or
up 0. Action: `sudo pft-rollbackgc list`, then `retire` / `retire --apply`. A stale textfile is caught by
pft-rulecheck (`textfile pft_rollbackgc_*.prom 45m`).

## Tests

```
bash rollbackgc/tests/run-tests.sh      # shellcheck, ruff, pytest (fake docker, no daemon needed), promtool
```

The fake docker (`tests/fake_docker.py`) accepts only `ps`, `inspect`, `volume ls`, `exec … curl` and `rm NAME`;
anything else is logged as FORBIDDEN and fails the test. Negative controls cover a running copy, a restart policy,
a referenced copy, a young copy, a live node not `full`, a copy changed between plan and removal, a failing `rm`, and
an `rm` that loses a shared volume (the assertion must catch it).
