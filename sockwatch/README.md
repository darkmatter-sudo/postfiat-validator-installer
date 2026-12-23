# sockwatch: listening-socket and outbound-connection drift between audits

`pft-sockwatch` records which sockets a validator or sentry listens on (and which outbound TCP classes it uses) as a
root-owned baseline, then checks every 10 minutes for drift: a new listener, a bind widened from loopback to a
public or wildcard address, a listener that disappeared, or an outbound connection class nobody expected. It reads
`ss` in the host network namespace and, through `nsenter`, in every container that has its own namespace (the
`postfiatd` bridge network), so a port opened inside the node container is seen too. Read-only: it changes no
socket, firewall rule or service. Findings go to textfile metrics and one digest-only alert.

[`../fwaudit`](../fwaudit/) answers "is anything reachable that the declared policy does not allow" once an hour;
sockwatch answers "did anything change since the last audit", including on loopback and inside containers, where
fwaudit has nothing to say because nothing is reachable from outside yet.

## Usage

```
sudo pft-sockwatch snapshot [--reset]                         # record the baseline (written / unchanged)
sudo pft-sockwatch check [--json] [--textfile] [--redact] [--notify]
sudo pft-sockwatch pull                                       # validator: copy the sentry's textfile
pft-sockwatch version
```

| Exit | Meaning |
|---|---|
| 0 | no drift (`snapshot`: baseline written or unchanged) |
| 1 | drift findings (`check`); `pull`: fetch/validation failed |
| 2 | preflight or usage error: `ss`, `jq`, `nsenter` or `docker` missing (the last two only with `CONTAINERS=auto`), no baseline or salt, baseline/salt not mode 600 root, baseline not a version-1 sockwatch file, allowlist malformed or group/world-writable, not root |

`--redact` prints every port other than `PUBLIC_PORTS` (default `22 2559`) as `<port>`; `--notify` pushes one
message per check with findings to `NOTIFY_TOPIC` (unset by default, so production never pushes; the drill sets a
throwaway topic and `NOTIFY_PREFIX=[DRILL]`). Push bodies are always port-redacted.

## What is compared

| Key | Recorded per |
|---|---|
| listener | namespace (`host` or the container name), protocol (tcp/udp), port, owning process (`ss -p` comm, `-` if none), bind **scope** |
| outbound class | namespace, `tcp`, remote port, process: established TCP whose local port is not a listener in that namespace and whose remote is not loopback |

Bind scope: `loopback` (127/8, `::1`, `::ffff:127.*`, `%lo`) < `address` (one specific address) < `wildcard`
(`0.0.0.0`, `::`, `*`). Addresses are never stored or printed; IPv4 and IPv6 binds of one key merge to the widest.

| Finding | Meaning |
|---|---|
| `NEW_LISTENER` | listener key not in the baseline |
| `WIDENED_BIND` | listener key in the baseline, scope now wider (loopback -> address/wildcard, address -> wildcard); narrowing is not a finding |
| `GONE_LISTENER` | listener key in the baseline, not listening now |
| `UNEXPECTED_OUTBOUND` | outbound class not in the baseline |

Finding IDs are `sw-` + 12 hex of sha256(host salt, class, key). They are stable across runs and re-snapshots on a
host, and the per-host secret salt (`/var/lib/pft-sockwatch/salt`, mode 600) means an ID does not reveal a port.

`snapshot` is idempotent: the same sockets give a byte-identical baseline, which is then left untouched
(`snapshot: unchanged`, same sha256 and mtime). Outbound classes are merged into the existing baseline, because a
class seen once (journal upload, peer dial) is still expected when no such connection happens to be open at
snapshot time; `--reset` keeps only the current ones. Listeners are always replaced: an intended change is accepted
with `sudo pft-sockwatch snapshot`.

## Allowlist

`/etc/pft-sockwatch.allow` (root-owned, not group/world-writable; installed from
[`pft-sockwatch.allow.example`](pft-sockwatch.allow.example) if absent):

```
listen   PROTO PORT PROC [loopback|address|wildcard] [ns=NAME]    # SCOPE = widest allowed bind (default wildcard)
outbound tcp   PORT PROC [ns=NAME]
```

`*` matches anything. An allowlisted finding is counted (`allowlisted=N`, `pft_sockwatch_allowlisted`), not
reported. A `listen` rule with scope `loopback` does not cover the same process binding `0.0.0.0`. The example
allows only churn measured on these hosts: containerd's CRI port and Docker's embedded DNS (new loopback ports on
every restart), postfiatd's peer dials, docker-proxy's forwards, and HTTP/HTTPS from any process (apt, ntfy pushes,
git, image pulls). The validator also enables `outbound tcp 22 ssh` (its pull timers ssh to the sentry).

## Metrics and alert

`check --textfile` writes `pft_sockwatch_HOST.prom` (mode 644, atomic rename): `pft_sockwatch_up`,
`pft_sockwatch_findings{class}` for all four classes, `pft_sockwatch_allowlisted`, `pft_sockwatch_listeners`,
`pft_sockwatch_outbound_classes`, `pft_sockwatch_baseline_timestamp_seconds`,
`pft_sockwatch_last_run_timestamp_seconds`. A preflight error writes `pft_sockwatch_up 0`. The validator's
`pft-sockwatch-pull.timer` (:06/10, 3 min after the sentry's check) copies the sentry's file after validating it
(only `pft_sockwatch_*` samples, first label `host="sentry"`, `up` and the timestamp present, <= 64 KiB).

### Alert

One rule, [`../alerts/sockwatch.rules.yml`](../alerts/sockwatch.rules.yml): `PFTSockwatchDrift`, severity warning,
no `page` label, so it goes to the daily digest and never to a phone (quiet-alerts policy). It fires for a class
with findings, or a check that could not run (`up 0`, `reason=check-error`), held for 25 min = three checks in a
row: one outbound flow seen by a single check never reaches the digest. First check for PFTSockwatchDrift:
`sudo pft-sockwatch check --redact` on the host named in the alert. A new port that is actually reachable from
outside pages through fwaudit's `PFTFwauditExposure`, not here. Stale textfiles are graded by pft-rulecheck
(`textfile pft_sockwatch_*.prom 30m`). Promtool tests: [`../alerts/sockwatch.tests.yml`](../alerts/sockwatch.tests.yml)
(fires at 26 min, not at 24 min; a one-check blip never fires; check-error fires; clean stays silent).

Triage: `sudo pft-sockwatch check` on the host. Intended change: `sudo pft-sockwatch snapshot`. Expected churn: an
allowlist line. Anything else: find the process (`sudo ss -ltnup`, `sudo ss -tnp state established`) before
accepting it.

## Install

```
sudo ./install.sh --host sentry                       # on the sentry
sudo ./install.sh --host validator                    # on the validator (runs ../alerts)
# add PULL_SSH (the same line as /etc/pft-statewatch.env) to /etc/pft-sockwatch.env, then:
sudo ./install.sh --pull
```

`--host` installs `/usr/local/bin/pft-sockwatch`, `pft-sockwatch.service` + `.timer` (every 10 min, :03/10 UTC),
writes `HOST_LABEL` into `/etc/pft-sockwatch.env` (600), installs the example allowlist if there is none, records
the baseline if there is none (an existing one is kept), adds the pft-rulecheck lines, runs one check through the
sandboxed unit (must write `up 1`) and enables the timer. The unit runs as root with `ProtectSystem=strict`, no
home, address families `AF_UNIX AF_NETLINK` only and capabilities `CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
CAP_SYS_ADMIN` (socket owners, `/proc/PID/ns/net`, `nsenter -n`). Afterwards: `pft-integrity accept`,
`pft-schedaudit accept` + `collect`, `pft-jobwatch inventory`. pft-fleet tracks the binary and units
([`../fleet/manifest.tsv`](../fleet/manifest.tsv)).

### Uninstall

```
sudo ./install.sh --uninstall           # timers + units disabled and removed, binary, textfiles, rulecheck lines
sudo ./install.sh --uninstall --purge   # also /var/lib/pft-sockwatch/ (baseline, salt), /etc/pft-sockwatch.env, /etc/pft-sockwatch.allow
sudo ./install.sh --verify-uninstalled  # every artefact: absent / LEFT; exit 0 only if nothing is left
```

Removed: `/usr/local/bin/pft-sockwatch`, `/etc/systemd/system/pft-sockwatch.service`,
`/etc/systemd/system/pft-sockwatch.timer`, `/etc/systemd/system/pft-sockwatch-pull.service`,
`/etc/systemd/system/pft-sockwatch-pull.timer`, `/var/lib/pft-exporter/textfile/pft_sockwatch_*.prom`, the
`pft_sockwatch` lines of `/etc/pft-rulecheck.conf`; with `--purge` also `/var/lib/pft-sockwatch/`,
`/etc/pft-sockwatch.env`, `/etc/pft-sockwatch.allow`.

## Tests

```
bash sockwatch/tests/run-tests.sh                 # 94 checks, no root/network; promtool via Docker (SKIP_PROMTOOL=1)
python3 -m pytest -q sockwatch/tests              # the same suite for CI (promtool runs in the rules job)
```

`ss`, `nsenter`, `docker` and `curl` are stubs replaying fixture output; `/proc/PID/ns/net` is a fake tree. Covered:
every finding class (host and container namespace), narrowing not reported, inbound sessions and loopback flows not
outbound, every exit code, missing `ss`/`jq`/`nsenter`/`docker`, missing baseline/salt, baseline mode and format,
allowlist matching (per class, scope ceiling, `ns=`), six malformed allowlists, group/world-writable allowlist,
repeated snapshots (byte-identical, same mtime), outbound merge and `--reset`, stable and salt-dependent IDs,
`--json`, `--redact`, `--notify` (no topic: nothing sent; redacted body), textfile values and mode, pull
validation, promtool check/test plus a red control (hold 25m -> 5m must break the one-check-blip case).

## Drill and results

[`drill/two-host-run.sh`](drill/two-host-run.sh) is the recorded two-host run: install, clean uninstall and
reinstall, a real-finding review, a drill on each host (throwaway ntfy topic), rebaseline of pft-integrity,
pft-schedaudit and pft-jobwatch. See the log table below.

## Limits

- TCP outbound only: UDP (DNS, NTP) is connectionless and not classified. Listeners are TCP and UDP.
- A connection or listener that opens and closes between two checks (10 min) is not seen; sockwatch is drift
  detection, not connection logging.
- `outbound tcp 443 *` / `80 *` in the example allowlist trade coverage of HTTPS for no noise; remove them on a host
  where nothing should dial out.
- Process names come from `ss -p` (comm, 15 characters); a process can rename itself, so `PROC` in the allowlist is
  a convenience, not an authentication.
