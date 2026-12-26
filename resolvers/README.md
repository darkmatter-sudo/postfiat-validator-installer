# resolvers/ — move a node host to DNSSEC-validating resolvers (pft-resolvers)

`pft-resolvers` replaces the DNS resolvers a cloud provider hands a Post Fiat validator or sentry host (static in the
cloud-init netplan file on Ubuntu 22.04) with DNSSEC-validating public resolvers — Quad9 (`9.9.9.9`,
`149.112.112.112`) and Cloudflare (`1.1.1.1`, `1.0.0.1`) — and can put the host back byte for byte. It never restarts,
execs into or reconfigures the `postfiatd` container; the container's `StartedAt` must be the same before and after,
or apply rolls itself back.

```
pft-resolvers plan                    # read-only: current state, the exact files apply would write
sudo pft-resolvers apply --yes        # inside an active pft-maint window; verify, auto-rollback on FAIL
sudo pft-resolvers verify             # PASS/FAIL per check, exit 0 only if nothing FAILs
sudo pft-resolvers rollback --yes     # inside a pft-maint window; restores every file, then verify --expect old
```

## What apply changes

| Path | Content | Why |
|---|---|---|
| `/etc/systemd/resolved.conf.d/90-pft-resolvers.conf` | `DNS=<4 resolvers>`, `FallbackDNS=` (none), `Domains=~.`, `DNSSEC=no` | global resolvers for every lookup; validation is done by the upstreams, whose SERVFAIL for bogus answers the stub passes on |
| `/etc/systemd/network/10-netplan-eth0.network.d/90-pft-resolvers.conf` | `DNS=` (empty) | clears the per-link provider resolvers in netplan's generated unit |
| container `resolv.conf` (`docker inspect .ResolvConfPath`) | nameserver lines only | **only** for a container on Docker's default bridge (direct nameservers, e.g. a sentry); rewritten in place, same inode — the container's glibc reloads it, no restart |
| `/var/lib/pft-egress/<container>.json` + `PFT-EGRESS` chain | DNS allowlist = the 4 resolvers | same case; moved through `pft-egress reapply` (its own drift path) |

A container on a user-defined network uses Docker's embedded DNS; when its `ExtServers` is `host(127.0.0.53)` its
lookups go through the host stub and follow the host change with no container change (the validator case).

Why a networkd drop-in and not a netplan override: netplan **appends** nameserver lists from later files, so an
override keeps the provider resolvers. `bash resolvers/tests/netplan-merge.sh` proves it offline (6 `DNS=` values).

Every touched path is backed up first to `/var/lib/pft-resolvers/backup` with its sha256, mode and owner (and absent
paths are recorded as absent). Rollback restores in place, removes what apply created, reloads networkd, restarts
resolved, re-runs `pft-egress reapply`, then `verify --expect old` requires every path byte-identical and the
pre-apply resolver set back. The backup is then archived as `rolled-back-<time>`.

### Uninstall (rollback)

There is no uninstall mode; `rollback` (above) restores every touched path from the backup and removes the drop-ins
apply created. Kept: `/var/lib/pft-resolvers/` (the backup set `backup/` with `files`, `manifest.tsv`,
`resolvers.pre`, `container.pre` while applied, archived as `rolled-back-<time>` afterwards). Delete it by hand once
you no longer need the history. `/var/lib/pft-egress/` belongs to `../egress`: apply and rollback only move its DNS
allowlist through `pft-egress reapply`.

## Checks (`verify`)

| Check | PASS when |
|---|---|
| `files` | both drop-ins exist with exactly the rendered content |
| `resolvers` | resolved knows exactly the 4 configured resolvers (global + every link) |
| `fallback` | no fallback DNS servers |
| `ad:N` | resolver N answers `ietf.org` with AD (DO set) |
| `bogus:N` | resolver N returns SERVFAIL for `dnssec-failed.org` |
| (`ad:N`, `bogus:N`, `cpath:*`) | a query that gets no answer is re-sent, up to `DIG_ATTEMPTS` (3) tries 1 s apart; the row then says `(try N of 3)`. Any answer, right or wrong, is final and never retried |
| `stub:good` / `stub:bogus` | the host path (glibc → 127.0.0.53) resolves `ietf.org` / refuses `dnssec-failed.org` |
| `name:NAME` | every node/tooling name from `pft-dnsaudit names` (+ `EXTRA_NAMES`) resolves |
| `container` | embedded DNS via the host stub, or direct nameservers == the 4 resolvers |
| `cpath:good` / `cpath:bogus` | the container's own resolver path (host `dig` in its netns via `nsenter -n`) |
| `egress` | `PFT-EGRESS` permits port 53 only to the 4 resolvers (embedded mode: no DNS rule at all) |

## Tests

```
bash resolvers/tests/run-tests.sh      # stubbed: no root, network, docker or host file touched
bash resolvers/tests/netplan-merge.sh  # offline netplan merge proof
```

`run-tests.sh` runs plan (read-only), the refusals (no `--yes`, no pft-maint window, unknown container mode), a full
sentry-shaped apply → verify → rollback → old-state verify → re-apply cycle, a validator-shaped apply, automatic
rollback on verify failure / StartedAt change / tool failure, and one negative control per check that must make
exactly that check FAIL with its reason. Set `TEST_TMPDIR` if `$HOME/.cache` is not usable (`/tmp` may be noexec).

## Two-host recorded run and fresh-clone check

```
MODE=dry   LIVE_REPO=DIR bash resolvers/drill/run.sh SHA 2>&1 | tee LOG   # sentry full cycle, ends rolled back
MODE=final LIVE_REPO=DIR bash resolvers/drill/run.sh SHA 2>&1 | tee LOG   # sentry full cycle, then validator
MODE=revert REVERT_FROM=SHORT LIVE_REPO=DIR bash resolvers/drill/run.sh SHA 2>&1 | tee LOG   # undo a final run
bash resolvers/drill/fresh-clone.sh SHA 2>&1 | tee LOG                    # public clone: sha256, shellcheck, tests
```

`drill/run.sh` runs on the validator (`ssh relay` = sentry). It never touches `postfiatd`: no stop, restart, exec,
config or image change; only `docker inspect`, the validator's loopback `server_info` and Prometheus. In order:
read-only preflight (clean tree pushed at SHA, integrity/privesc/dnsaudit PASS, both nodes full with peers, no
window, no silence, not yet applied) → Alertmanager silences scoped to the sentry and to the DNS/audit alert names
(never the pipeline watchdog), `[MAINT]` notices on a throwaway ntfy topic, one `pft-maint` window → install
(final: `pft-fleet sync` at SHA; dry: a root-owned copy removed on exit) → sentry plan → apply → verify →
rollback → `verify --expect old` → re-apply → verify → validator plan → apply → verify (silence scoped to all
validator alerts but the watchdog) → dnsaudit acceptances removed and audit PASS → `pft-integrity accept` with the
task id on both hosts → window closed, container ID / StartedAt / RestartCount compared with the preflight, server
state and peers, silences expired, and every operator topic read back for 0 messages. Every check prints
`CHECK ok|FAIL`; the run stops at the first failed stage. `drill/red.pl` redacts the log (host names, user, home,
every IPv4 except loopback and the four public resolvers, every IPv6 and MAC address).
`MODE=revert` rolls both hosts back (validator first) inside the same silences and window and restores the
pre-run `/etc/pft-dnsaudit.accept` from the final run's backup, so a final run can be recorded again from the start.
The final run also syncs `dnsaudit` (its probes re-send after a TIMEOUT since 1.0.1).

## DNS audit: found → fixed → verified

Published only after both hosts passed (recorded run `logs/01-two-host-run.log`, code at `47e6a94`).

| | finding | evidence |
|---|---|---|
| found | `pft-dnsaudit` on both hosts: the DHCP-supplied upstreams did not validate DNSSEC, so `dnssec:stub` (host path) and `dnssec:container` (container path) were carried as 2 temporary operator acceptances; 2 upstream resolvers | log lines 64-65, 67 |
| fixed | both hosts moved to Quad9 + Cloudflare validating resolvers by `pft-resolvers apply` (sentry first, full rollback cycle, then validator), inside one `pft-maint` window | log sections 3-4 (lines 138-450) |
| verified | acceptances removed; `pft-dnsaudit` PASS on both hosts with 4 upstream resolvers, 0 warn, 0 fail, 0 accepted; `pft-integrity accept` with the task id on both hosts | log lines 454, 456, 458 |
