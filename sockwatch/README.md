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
| 2 | preflight or usage error: `ss`, `jq`, `nsenter` or `docker` missing (the last two only with `CONTAINERS=auto`), no baseline or salt, baseline/salt not mode 600 root, baseline not a version-1 sockwatch file, allowlist or an allowlist drop-in malformed (`FILE:LINE: reason`) or group/world-writable, drop-in dir unsafe or a drop-in not a regular file, not root |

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

## Isolated namespaces (`ISOLATED_NS`)

A container started with `docker run --network none` (throwaway build or test containers, devnet rehearsals) has a
network namespace whose only interface is `lo`. Its listeners can be reached only from inside that namespace, and
nothing in it can connect out, yet version 1 compared them like any other namespace: every such container gave
`NEW_LISTENER ... scope=none->loopback` and, if it ran for 25 min, `PFTSockwatchDrift` (seen on the validator on
2026-12-23 during a devnet rehearsal).

`ISOLATED_NS` in `/etc/pft-sockwatch.env`:

| Value | Behaviour |
|---|---|
| `skip` (default) | a container namespace whose interface list (`/proc/PID/net/dev`) is exactly `lo` is left out of the comparison on both sides (its listeners and outbound flows are not compared, and baseline entries of that namespace are not reported `GONE`); `check` prints one `INFO isolated-ns skipped ns=NAME listeners=N` line per such namespace, `snapshot` prints the same line and never records it |
| `watch` | every namespace is compared (version 1 behaviour) |
| anything else | exit 2 (`bad ISOLATED_NS (skip\|watch)`), and `check --textfile` writes `pft_sockwatch_up 0` |

Why skipping is safe: the classification is made on every run from the namespace's interfaces, not from the
container's name, image or Docker network mode. As soon as the namespace has any interface other than `lo`
(`docker network connect`, a veth moved in by hand), the next check compares it again, and every listener in it is
a `NEW_LISTENER`. An empty or unreadable interface list counts as not isolated (watched). The host namespace is
always watched, and drift in the host or a bridge namespace is reported exactly as before while an isolated one is
being skipped (tests (e)).

Residual (why `watch` exists): root on the host can `nsenter -n` into a lo-only namespace and run a listener there
that sockwatch no longer reports; the same holds for every container that shares that namespace
(`--network container:NAME`). Such a listener is still unreachable from outside the namespace until an interface
is added, which is itself seen on the next check, but a host where even unreachable listeners must be inventoried
should set `ISOLATED_NS=watch`.

## Ownerless outbound flows (`OUTBOUND_RESAMPLE_SECS`)

The race: `ss -p` finds a socket's owner by walking `/proc/PID/fd`. A short-lived outbound connection whose process
has already closed it (an `ssh` to the peer from a pull timer, a `curl`) can still be listed as established by the
kernel for a moment after its owner is gone. If `check` reads it in that moment the row has no owner, so its class is
`ns|tcp|PORT|-`, which matches no baselined `ssh`/`curl` class and no `outbound tcp 22 ssh` allowlist line:
`UNEXPECTED_OUTBOUND ... proc=-`. Seen on the validator at 2026-12-23T11:18:26Z (a non-public port) and 16:33:10Z
(port 22); the next check 10 min later was clean both times, so `PFTSockwatchDrift` (held 25 min) stayed pending.

The fix: before comparing, `check` looks for **ownerless** outbound rows whose class is not in the baseline. If there
are any, it waits `OUTBOUND_RESAMPLE_SECS` once and reads `ss state established` again in each namespace that has
one (the host directly, a container namespace through `nsenter`). Each such connection is identified by namespace,
local port, remote address and remote port; this key exists only in memory and is never stored or printed.

| Re-sample result | Outcome |
|---|---|
| connection gone | dropped: `INFO transient-outbound dropped ns=NS proto=tcp port=PORT proc=- flows=N (ownerless, gone after a 2 s re-sample)`, counted in `pft_sockwatch_transient_outbound_dropped` |
| connection still there (with or without an owner now) | kept: `UNEXPECTED_OUTBOUND ... proc=-` as before (persistent ownerless) |
| a class with several ownerless connections, only some gone | the class is kept (dropped only when every one of its connections is gone) |
| re-sample `ss` fails in a namespace | fail closed: nothing in that namespace is dropped, `WARN re-sample failed ns=NS: ownerless outbound findings kept`, exit 1 |

What is not re-sampled: rows with an owner (an unexpected owned flow is reported even if it closes a second later),
ownerless classes that are already in the baseline, and listeners. A clean check without ownerless candidates makes
no second `ss` call and does not wait. Baseline and allowlist formats are unchanged (`snapshot` still records an
ownerless class it sees; it never records connections or the namespace PID map).

`OUTBOUND_RESAMPLE_SECS` in `/etc/pft-sockwatch.env`:

| Value | Behaviour |
|---|---|
| unset (default) | `2`: one re-sample 2 s after the first read |
| `1`-`30` | wait that many seconds before the re-sample |
| `0` | no re-sample: every ownerless row is compared as in the previous version |
| anything else (`31`, `abc`, `-1`, `1.5`) | exit 2 (`bad OUTBOUND_RESAMPLE_SECS (0-30)`), and `check --textfile` writes `pft_sockwatch_up 0` |

Boundary: a persistent ownerless connection (an owner that really is gone, e.g. a socket handed to a process that
exited, or one owned by another PID namespace `ss` cannot read) outlives the re-sample and is still reported. A
transient one that happens to live longer than `OUTBOUND_RESAMPLE_SECS` is reported too; if it is gone by the next
check, the 25-min hold keeps it out of the digest as before.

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

### Drop-ins (`/etc/pft-sockwatch.allow.d/*.allow`)

Lines another add-on needs ship as that add-on's own file in `/etc/pft-sockwatch.allow.d/` (`ALLOW_D` in the env
file; default `ALLOW` + `.d`), not as a hand edit of `/etc/pft-sockwatch.allow`. The add-on writes the file when it
is installed and removes it when it is removed, so the allowlist follows what is actually deployed.

- Same line format as the main allowlist. `check` and `snapshot` read `/etc/pft-sockwatch.allow` first, then every
  `*.allow` file in C-locale name order. All rules form one set: the order only decides which error is reported
  first.
- Only names ending in `.allow` are read. `README`, `*.allow.bak`, `*.allow~`, `*.dpkg-old` and dotfiles (editor swap
  files) are ignored, not checked. A missing or empty directory is fine.
- Exit 2 (nothing is compared) if the directory is not a real directory (also a symlink), is not owned by root
  or is group/world-writable; if a drop-in is a symlink, a directory or any other non-regular file, is not owned by
  root or is group/world-writable; or if any line in any file is malformed. The error names the file and line:
  `pft-sockwatch: /etc/pft-sockwatch.allow.d/x.allow:3: bad port 70000`.
- When drop-ins are loaded, `check` prints `INFO allowlist drop-ins=N (a.allow b.allow) in pft-sockwatch.allow.d`.
  Matches are counted in `allowlisted=N` like main-allowlist matches.
- `install.sh --uninstall --purge` leaves the directory alone: its files belong to other add-ons, which remove them
  themselves.

Current drop-ins: [`../logship`](../logship/) writes `pft-logship.allow` (`outbound tcp 19532 curl`, its
per-minute mutual-TLS probe of the peer's journal-remote) on `apply` and removes it on `rollback`.

## Metrics and alert

`check --textfile` writes `pft_sockwatch_HOST.prom` (mode 644, atomic rename): `pft_sockwatch_up`,
`pft_sockwatch_findings{class}` for all four classes, `pft_sockwatch_allowlisted`,
`pft_sockwatch_isolated_ns_skipped` (lo-only namespaces left out of this check; 0 with `ISOLATED_NS=watch`),
`pft_sockwatch_transient_outbound_dropped` (ownerless outbound connections gone in the re-sample and dropped from
this check; 0 when nothing was dropped or `OUTBOUND_RESAMPLE_SECS=0`), `pft_sockwatch_listeners`,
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
`/etc/pft-sockwatch.env`, `/etc/pft-sockwatch.allow`. `/etc/pft-sockwatch.allow.d/` is never removed (other
add-ons own its files).

## Tests

```
bash sockwatch/tests/run-tests.sh                 # 172 checks, no root/network; promtool via Docker (SKIP_PROMTOOL=1)
python3 -m pytest -q sockwatch/tests              # the same suite for CI (promtool runs in the rules job)
bash sockwatch/tests/mutants.sh                   # 30 mutants (ISOLATED_NS, re-sample, drop-in code), each must make the suite fail (DRY=1: print them only; ONLY=REGEX: a subset)
```

`ss`, `nsenter`, `docker` and `curl` are stubs replaying fixture output; `/proc/PID/ns/net` is a fake tree. Covered:
every finding class (host and container namespace), narrowing not reported, inbound sessions and loopback flows not
outbound, every exit code, missing `ss`/`jq`/`nsenter`/`docker`, missing baseline/salt, baseline mode and format,
allowlist matching (per class, scope ceiling, `ns=`), six malformed allowlists, group/world-writable allowlist,
repeated snapshots (byte-identical, same mtime), outbound merge and `--reset`, stable and salt-dependent IDs,
`--json`, `--redact`, `--notify` (no topic: nothing sent; redacted body), textfile values and mode, pull
validation, promtool check/test plus a red control (hold 25m -> 5m must break the one-check-blip case).

Isolated namespaces (`== isolated` section; fake `/proc/PID/net/dev` files): (a) a lo-only container is skipped
(exit 0, one INFO line with name and listener count, metric 1, `--json` lists it, `snapshot` does not record it);
(b) the same listener in a namespace with `eth0` is a `NEW_LISTENER` (exit 1); (c) `ISOLATED_NS=watch` reports
it; (d) the namespace gains `eth0` -> reported, back to `lo` -> skipped, empty or unreadable list -> watched;
(e) host `NEW_LISTENER` and node-namespace `GONE_LISTENER` are still found beside a skipped namespace; baseline
entries of a namespace that became isolated are not `GONE`; (f) `ISOLATED_NS=bogus`/`SKIP` -> exit 2 for `check`
and `snapshot` (baseline untouched, `up 0`), empty value -> default. `tests/mutants.sh` runs the suite against 9
one-line mutants of that code (any interface counted as isolated, unreadable list counted as isolated, default
`watch`, no value check, skipped rows still compared, baseline not filtered, skipped list stored in the baseline,
metric always 0, no INFO line) plus an unmodified control; every mutant must be killed.

Ownerless outbound re-sample (`== ownerless` section; the `ss` stub counts established reads per namespace and
serves `estab.NS.re` from the second read on, or fails with `ss.refail`): (1) vanished -> dropped, exit 0, one INFO
line, metric 1, exactly one re-sample after one 2 s wait (recorded by a `sleep` stub, `SLEEP=`), remote
address absent from text and `--json`; (2) persistent
ownerless -> `UNEXPECTED_OUTBOUND proc=-`, metric 0; the same connection owned in the re-sample is kept; another
remote address or another local port is another connection (dropped); two connections of one class, one gone ->
kept, both gone -> dropped with `flows=2`; (3) owned, not baselined -> reported, never re-sampled, also beside a
dropped ownerless one; (4) owned and baselined -> no finding, no re-sample; a baselined ownerless class is not
re-sampled; `snapshot` stores no connection key; (5) re-sample failure -> finding kept, WARN, exit 1, `up 1`;
(6) container namespace re-sampled through `nsenter`, `--redact` on the INFO line, failure in two namespaces;
(7) `OUTBOUND_RESAMPLE_SECS=0` (no re-sample, no wait), `=1`, and `31`/`abc`/`-1`/`1.5` -> exit 2. `tests/mutants.sh` adds 12
one-line mutants of the re-sample (never runs, no wait, owned rows re-sampled, baselined ownerless re-sampled, key
without the remote address, owned re-sample row not counted, class dropped on a partial vanish, failure fails open,
no knob check, metric always 0, connection keys stored in the baseline, dropped port not redacted).

## Drill and results

[`drill/two-host-run.sh`](drill/two-host-run.sh) is the recorded two-host run: install, clean uninstall and
reinstall, a real-finding review, a drill on each host (throwaway ntfy topic), rebaseline of pft-integrity,
pft-schedaudit and pft-jobwatch. See the log table below.

| Log | What it shows |
|---|---|
| [`logs/04-two-host.log`](logs/04-two-host.log) | recorded two-host run at 949b23e: 87 `CHECK ok`, 0 `CHECK FAIL`, `PASS fails=0` (L948) |
| [`logs/05-fresh-clone.log`](logs/05-fresh-clone.log) | anonymous clone of the pinned commit: shellcheck, the 94-check suite, pytest, promtool, uninstcheck, runbookcheck, rebuild coverage, and a re-grade of `04-two-host.log` |

Runs 01-03 were development runs of the same recorder and stay unpublished; each found a defect that was fixed
before run 04: run 01 the drill listener never started over ssh (fixed f49d97d, `setsid -f` + process count before
each check); run 02 expected two `[MAINT]` pushes that pft-maint now spools to the digest (fixed 97e6eb8); run 03 a
timer-started check finished after `--uninstall --purge` and rewrote its textfile (fixed 949b23e: uninstall stops
the running service; the recorder starts one on purpose right before uninstalling, `04-two-host.log` L278-327).
The first fresh-clone attempt (unpublished) found that `bash sockwatch/tests/run-tests.sh` ran promtool through the
suite's own `docker` stub on PATH (3 promtool CHECK FAIL) and that the transcript-redaction grader false-failed on
`grep -c` exit 1; both fixed in the commit that adds this line (real docker CLI resolved before the stub PATH;
grader captures output instead of counting). The tool, install.sh, units, rule and recorder are unchanged since run 04.

Real-finding review (`04-two-host.log` L401-438): every non-loopback listener in both recorded baselines is
declared in pft-fwaudit's inbound policy, pft-fwaudit PASS (0 FAIL, 0 WARN) on both hosts, so there was no real
finding to fix. Published logs carry only scope (loopback/address/wildcard) and ports 22/2559; drill ports are
redacted to `<port>`; the test fixtures under `tests/` are synthetic stub output, not host data.

### Clause-to-log table (task_7bed)

| Clause | Code / test | Evidence (`logs/04-two-host.log` unless noted) |
|---|---|---|
| snapshot/check, root-owned JSON baseline (600) | `pft-sockwatch.sh` L309, L316-323 | tests "first snapshot", "baseline mode 644 -> exit 2" (`tests/run-tests.sh` L137, L250); L538, L656 baseline 600 root |
| listener + outbound classes | `pft-sockwatch.sh` L23-26, L231-237 | `tests/run-tests.sh` L161, L170, L180, L187, L203; drills L465, L500, L526 (sentry), L583, L618, L644 (validator) |
| stable finding IDs | `pft-sockwatch.sh` L28, L249 | tests "IDs depend on the host salt" (`tests/run-tests.sh` L273) |
| allowlist | `pft-sockwatch.sh` L239-240 | `tests/run-tests.sh` L217-246 (per class, scope ceiling, malformed, writable) |
| idempotent re-snapshot | `pft-sockwatch.sh` L316-323 | `tests/run-tests.sh` L149 (same sha256 and mtime); L485, L603 |
| exit codes 0/1/2 | `pft-sockwatch.sh` L10, L416 | `tests/run-tests.sh` L118-133 (2), L154 (0), L161-187 (1); L544, L662 final exit 0 |
| missing ss/jq/nsenter, missing baseline | `pft-sockwatch.sh` L96, L99, L106-107 | `tests/run-tests.sh` L122-129 |
| install/uninstall, clean-uninstall verification | `install.sh` L13-16, L59-82 | L235, L254 install; L298, L314 uninstall --purge 0 left; L327 leftover control; `05-fresh-clone.log` uninstcheck REMOVED=7 open=0 |
| textfile metrics | `../alerts/sockwatch.rules.yml` L1-5 | L473, L508, L556 (sentry), L591, L626, L674 (validator) |
| one digest-only rule | `../alerts/sockwatch.rules.yml` L13-19 | L705 loaded; L709 severity=warning, no page label; promtool test + red control in `05-fresh-clone.log` |
| loopback + 0.0.0.0 listeners, widened bind, both hosts | `drill/two-host-run.sh` | L440-556 sentry, L558-674 validator |
| metric flips (textfile + Prometheus) and back to 0 | | L473/L477, L508/L513, L530, L556; L591/L595, L626/L631, L648, L674 |
| throwaway-topic-only delivery | | L685 6 `[DRILL]` pushes, L698 ports redacted; L946 operator topics 0 messages |
| cleanup, final check exit 0 | | L518, L538, L544; L636, L656, L662; L938 nothing left |
| no SSH config change, nodes not restarted | | L723-728, L735-738: the only pft-integrity WARN items before the accept are the sockwatch binary and units (sshd config unchanged); L919 node ids/StartedAt/RestartCount identical, L925 both full |
| pft-integrity rebaseline both hosts | | L748 PASS on both hosts after the rebaseline; L753 schedaudit, L878 fleet skew |
| real finding found/fixed/verified | | none found: L438 fwaudit PASS both hosts (see above) |
| deviations | | none from the card |

### ISOLATED_NS drill and results (task_4a78)

[`drill/isolated-ns-drill.sh`](drill/isolated-ns-drill.sh) records: the false alert reproduced with the pre-fix
code (a root-owned copy of `pft-sockwatch.sh` at base `fececb3`), the fix deployed with `install.sh` on both hosts
(pft-integrity accept + verify PASS), then the drill on the validator: a `--network none` container and a bridge
control, each listening on `127.0.0.1:<drill-port>` inside, graded through the CLI, the sandboxed unit's textfile,
Prometheus and the alert state. Pushes go only to a throwaway ntfy topic (`[DRILL]` prefix); no node restart.

| Log | What it shows |
|---|---|
| [`logs/06-isolated-ns-drill.log`](logs/06-isolated-ns-drill.log) | recorded run 02 at b948d2c: 56 `CHECK ok`, 0 `CHECK FAIL`, `PASS fails=0` (L364) |
| [`logs/06-isolated-ns-drill.run01-stopped.log`](logs/06-isolated-ns-drill.run01-stopped.log) | run 01 at 7f8953c, stopped by its own gate after step 3: the integrity grader expected only the binary, but `install.sh` also rewrites the two unit files (same bytes, new mtime: L128-130, L154-156). This is the run that changed the installed binary from the pre-fix to the fixed bytes (`[FAIL] bin:pft-sockwatch changed mtime, sha256`), accepted with pft-integrity on both hosts (L135-137, L161-164). Fixed in b948d2c (grader allows the two units, mtime only; the pre-fix repro runs a copy of the base script so a rerun still reproduces); run 02 then reinstalled the same bytes |
| `logs/07-isolated-ns-fresh-clone.log` | anonymous clone of the commit that adds this table: shellcheck, the 114-check suite, the 9 mutants, pytest, promtool, uninstcheck, runbookcheck, and a re-grade of both committed drill transcripts (added in the next, log-only commit) |

| Clause (task_4a78) | Code / test | Evidence (`logs/06-isolated-ns-drill.log`) |
|---|---|---|
| reproduce the false alert + non-isolated control at the base | `drill/isolated-ns-drill.sh` step 2 | L90 base copy sha256 = `fececb3`; L93/L98 interfaces `lo` / `lo eth0`; L103-106 both `NEW_LISTENER`, exit 1; L109-110 |
| interface-based classification, `ISOLATED_NS=skip\|watch`, default skip | `pft-sockwatch.sh` L19-25, L73, L171-175, L194-198 | tests (a) L327-336, (c) L342-344 |
| skipped listeners/outbound excluded on both sides | `pft-sockwatch.sh` L249-260 | tests (a) L330, baseline-of-now-isolated L365-370 |
| one INFO line per skipped namespace (name, listener count) | `pft-sockwatch.sh` L345, L387 | test L331; drill L225, L258 |
| `pft_sockwatch_isolated_ns_skipped` | `pft-sockwatch.sh` L294-296 | test L332; drill L238 (textfile 1), L242 (Prometheus 1), L297/L308 (0 after cleanup) |
| watched again when a non-lo interface appears | `pft-sockwatch.sh` L171-175 (every run) | test (d) L346-354 (incl. empty/unreadable list -> watched) |
| invalid value -> exit 2 | `pft-sockwatch.sh` L114 | test (f) L371-378 |
| host + watched-namespace semantics unchanged | | test (e) L356-360; the 89 checks before the `== isolated` section unchanged and passing |
| six offline cases | `tests/run-tests.sh` L312-379 | (a)-(f) above; suite `RESULT: fails=0 checks=114` in `07-isolated-ns-fresh-clone.log` |
| >= 5 mutants killed | [`tests/mutants.sh`](tests/mutants.sh) | 9/9 killed + unmodified control passes, in `07-isolated-ns-fresh-clone.log` |
| shellcheck + complete existing suite | `tests/run-tests.sh` L124 | `07-isolated-ns-fresh-clone.log` |
| drill: isolated container -> exit 0, INFO, metric 1, no drift alert | | L222-249 (L249: no `PFTSockwatchDrift` over 90 s = 6 evaluations) |
| drill: bridge control -> NEW_LISTENER, exit 1, pending alert | | L255-280 (L259-261 finding + `[DRILL]` push, L267 unit exit 1, L278 `NEW_LISTENER pending`) |
| throwaway topic only | | L83 drill env copy (real env not edited), L315-324 read-back, L332 pft-maint spooled, L362 operator topics 0 messages |
| cleanup -> exit 0, byte-identical baseline | | L285-311 (L301-302 baseline + env sha256 = L59-60, L305; L311 alert gone, never fired) |
| deploy through install.sh on both hosts | `install.sh` | L120-158, L178 installed bytes = repo on both hosts, L185 baselines kept, L193-197 fleet CURRENT |
| pft-integrity accept, verify PASS | | L134-145 sentry, L160-172 validator, L334-337 at the end |
| no node restart | | L339-342 node ids/StartedAt/RestartCount = BEFORE (L54-55), L348 both full |
| deviations | | the pre-fix repro runs the base script from a root-owned copy (`/run/pft-sockwatch-base.sh`) instead of the installed binary, because run 01 had already deployed the fix; run 01 is published above |

### Ownerless outbound re-sample: tests and deploy (task_c0b0)

[`drill/ownerless-tests.sh`](drill/ownerless-tests.sh) records the offline evidence at `54f25e6`: the current suite
run against `pft-sockwatch.sh` at base `0eaa3a7` (red), the full suite at HEAD (green, promtool via Docker), the
mutants, shellcheck, docdrift and the CI pytest entry. [`drill/ownerless-deploy.sh`](drill/ownerless-deploy.sh)
deploys `54f25e6` with `install.sh` on the sentry, then the validator, under an Alertmanager silence and a pft-maint
window that points at a throwaway target, and grades one clean scan per host. No node restart.

| Log | What it shows |
|---|---|
| [`logs/08-ownerless-tests.log`](logs/08-ownerless-tests.log) | 12 `CHECK ok`, 0 `CHECK FAIL`, `TESTS_RESULT fails=0` (L300) |
| [`logs/09-ownerless-deploy.log`](logs/09-ownerless-deploy.log) | 38 `CHECK ok`, 0 `CHECK FAIL`, `PASS fails=0` (L241) |
| [`logs/10-ownerless-fresh-clone.log`](logs/10-ownerless-fresh-clone.log) | anonymous clone of `4f51c5b` (the commit that adds the two logs above and this table): shellcheck, the 143-check suite, the 21 mutants, a red run against base `0eaa3a7`, pytest, promtool, and a re-grade of every committed transcript; `CLONE_RESULT fails=0 checks=32` (L217) |

| Clause (task_c0b0) | Code / test | Evidence |
|---|---|---|
| reproduce the `proc=-` race at the base | `tests/run-tests.sh` L395-461 run against base `0eaa3a7` | `08` L43 `RESULT: fails=22`, L45-48 (case (1) reported at the base; every check before the ownerless section passes) |
| (1) vanished ownerless -> dropped, INFO, counted | `pft-sockwatch.sh` L240-266, L447 | `08` L174-179 |
| (2) persistent ownerless -> `UNEXPECTED_OUTBOUND proc=-` | flow key = ns + local port + remote address/port | `08` L180-186 (incl. owned in the re-sample, other address, other local port, partial vanish) |
| (3) owned unexpected -> reported, not re-sampled | | `08` L187-188 |
| (4) owned/baselined -> no finding, no re-sample, no wait | L238-245 | `08` L189-191 |
| (5) re-sample error -> fail closed (finding kept, WARN, exit 1) | L252-253 (failed namespaces), L258 (their flows never dropped), L448 | `08` L192, L195 |
| env knob `OUTBOUND_RESAMPLE_SECS` (0-30, default 2) | L84, L126 | `08` L196-201 |
| metric `pft_sockwatch_transient_outbound_dropped` | L351-353 | `08` L176, L186; `09` L178, L189, L194, L199 |
| >= 4 named mutants | [`tests/mutants.sh`](tests/mutants.sh) L45-80 | `08` L246-281: 12 re-sample mutants, 21/21 killed in total, no survivor; L284-285 |
| suite, shellcheck, docdrift, CI pytest entry | | `08` L212-214, L290, L294, L298 |
| deploy through `install.sh` on both hosts | `install.sh` | `09` L88, L114, L134 (installed bytes = repo), L141 (baselines + env unchanged), L153 |
| integrity re-accepted only for the binary + its 2 units | | `09` L95, L101 (sentry), L121, L128 (validator), L216 (PASS at the end) |
| one clean scan per host, counter present | | `09` L161, L167 (CLI), L178, L189 (unit + textfile), L199 (Prometheus), L203 (no drift alert) |
| no restart, operator topics quiet | | `09` L221, L227, L239 |

### Allowlist drop-ins: tests and two-host migration (task_94a2)

Until this change the validator and the sentry carried a hand-added `outbound tcp 19532 curl` line in
`/etc/pft-sockwatch.allow` for `pft-logship check`'s probe (added after a `PFTSockwatchDrift` on 2026-12-25). The
recorders below replace it with the drop-in that `pft-logship apply` installs and removes itself.

- [`drill/dropin-tests.sh`](drill/dropin-tests.sh) (offline, clean checkout) runs a red step: the current sockwatch and
  logship suites against both tools at base `b1a5216` (only the drop-in checks fail, and the captured curl row is
  `UNEXPECTED_OUTBOUND` there). It then runs both suites green, replays the captured row without and with the drop-in,
  runs the 9 `dropin-*` sockwatch mutants (`ONLY='^dropin-'`) and the 6 logship mutants, then shellcheck, docdrift and
  the CI pytest entry.
- [`drill/dropin-migrate.sh`](drill/dropin-migrate.sh) (live checkout at pushed main) works on the sentry first, then
  the validator. On each host it runs `install.sh` and `pft-logship apply` twice (the 2nd run must leave the drop-in
  untouched). pft-integrity may report only the two tools and the units they rewrite with the same bytes, and those
  items are then accepted. Next [`drill/dropin-probe.sh`](drill/dropin-probe.sh)` migrate-main` removes the
  hand-added line and prints the diff. After that the recorder runs a check, the forced probe (`pft-logship check`)
  and a second check. A held probe follows: the same curl and certs, 2000 requests in a row. The check reads `ss`
  through a wrapper that keeps that check's own `ss` output, and it repeats (at most 5 times) until that output holds
  the probe row. Then comes a live negative control with `ALLOW_D` pointed at an empty dir (a temporary env copy, so
  nothing installed changes), which must report the same row as `UNEXPECTED_OUTBOUND`, and one run of the sandboxed
  unit. Alerts are silenced and pft-maint points at a throwaway topic for the whole run. The run ends with integrity
  PASS, the nodes neither restarted nor out of `full`, and a read-back showing the operator topics received nothing.
- [`drill/fresh-clone.sh`](drill/fresh-clone.sh) also checks `SHA256SUMS.dropin`, runs the logship suite, its mutants
  and both red runs, and re-grades both transcripts.

Results (freeze [`16ee7a1`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/16ee7a140f431b8482001d1dc8ae9d1bd0ca4156), `SHA256SUMS.dropin`):

| log | what it shows |
|---|---|
| [`logs/11-dropin-tests.log`](logs/11-dropin-tests.log) | clone of the freeze, 18:45:57-19:36:04Z, `TESTS_RESULT fails=0` (L432): red at base `b1a5216` (sockwatch 22 FAIL all in the drop-in sections, L50-55; logship 61/10, exactly the drop-in tests, L70-75), green sockwatch 172 checks fails=0 (L268-275) and logship 71/0 (L352-360), 9 + 6 mutants killed (L362-417), shellcheck, docdrift, CI pytest (L419-430) |
| [`logs/12-dropin-migrate.log`](logs/12-dropin-migrate.log) | two-host migration 18:46-18:56Z, `dropin-migrate done ... PASS fails=0` (L478). The copy's path on the sentry is shown as `<sentry-copy>` in 2 lines (L128, L132); nothing else differs from the raw run |

| requirement | where |
|---|---|
| drop-in written by `apply`, 755/644 root, bytes = `plan` | `12` L109-146 (sentry), L265-302 (validator) |
| 2nd `apply`: `= ... unchanged`, same mtime_ns | `12` L147-154, L303-310 |
| integrity: only the two tools + units rewritten with the same bytes, accept, PASS | `12` L155-173, L311-329; end L455 |
| main allowlist diff (hand-added line removed) | `12` L174-189, L330-345 |
| check exit 0 findings=0 before / after the forced probe (`pft-logship check` exit 0) | `12` L190-218, L346-374 |
| held probe seen in the check's own `ss` output, findings=0 | `12` L219-228, L375-385 |
| live control without the drop-in: `UNEXPECTED_OUTBOUND port=19532 proc=curl`, exit 1 | `12` L229-239, L386-400 |
| unit run, textfile, Prometheus, fleet CURRENT, no alert | `12` L240-249, L401-438 |
| no node restart, both `full`, operator topics received nothing | `12` L460-476 |
| red at the base, then green (sockwatch 172 / 0, logship 71 / 0) | `11` L14-75, L77-360 |
| replay of the captured `ss` row: `UNEXPECTED_OUTBOUND` without the drop-in, `findings=0 allowlisted=1` with it | `11` L273-274 (base: L54-55) |
| 9 sockwatch + 6 logship single-site mutants, each killed, unmodified control passes | `11` L362-417 |

## Limits

- TCP outbound only: UDP (DNS, NTP) is connectionless and not classified. Listeners are TCP and UDP.
- A connection or listener that opens and closes between two checks (10 min) is not seen; sockwatch is drift
  detection, not connection logging. An ownerless outbound connection that closes within `OUTBOUND_RESAMPLE_SECS`
  is dropped by design (counted in `pft_sockwatch_transient_outbound_dropped`); one with an owner never is.
- `outbound tcp 443 *` / `80 *` in the example allowlist trade coverage of HTTPS for no noise; remove them on a host
  where nothing should dial out.
- `ISOLATED_NS=skip` leaves listeners in lo-only namespaces unreported (see the residual above); use `watch` where
  those must be inventoried too.
- Process names come from `ss -p` (comm, 15 characters); a process can rename itself, so `PROC` in the allowlist is
  a convenience, not an authentication.
