# pft-roundwatch: ledger-close cadence monitor

`postfiat-health`, valwatch and the exporter say whether a node is `full`, peered and validating, but nothing
watches **how fast** ledgers close. A node that falls to one ledger every 6-10 s, or stops receiving ledgers while
the RPC still answers, stays green everywhere else. `pft-roundwatch` follows the node's ledger stream, measures
the interval between consecutive ledgers with a monotonic clock, and alerts on slow rounds, a stalled stream, and
its own blindness. Thresholds come from the 6 h two-host baseline in
[pft-ledger-stats roundtime/REPORT.md](https://github.com/darkmatter-sudo/pft-ledger-stats/blob/7755810628bd01c6ccee003cce8b5904c64dbd54/roundtime/REPORT.md).

| File | What |
|---|---|
| `roundwatch.py` | stdlib-only collector (`run`), `render` (textfile from saved state), `status` (human summary) |
| `wsclient.py` | minimal RFC 6455 client: ws:// or wss:// (self-signed node certificate), loopback IP literals only |
| `pft-roundwatch.sh` | wrapper -> `/usr/local/bin/pft-roundwatch`: `run`, `status`, `pull`, `validate`, `version` |
| `systemd/pft-roundwatch@.service` | collector per container (sandboxed, see Security) |
| `systemd/pft-roundwatch-pull@.{service,timer}` | validator: copy the sentry's textfile every minute (:22) |
| `install.sh` | idempotent install / `--pull` / `--uninstall [--purge]` |
| `pft-roundwatch.env.example` | `/etc/pft-roundwatch.env` (root-owned, no secrets) |
| `../alerts/roundwatch.rules.yml`, `../alerts/roundwatch.tests.yml` | three alert rules + promtool tests |
| `tests/test_roundwatch.py` | collector, wrapper and endpoint-policy tests (fake loopback node, recorded-stream fixture) |
| `tests/test_install.py` | install.sh tests (stub systemctl/docker, temporary path prefix) |
| `tests/gen_rule_tests.py` | generates `roundwatch.tests.yml` from hand-built histogram phases |
| `tests/mutate.py` | 30 named mutants; the suite must fail on every one |
| `tests/fixtures/stream-sentry-200.ndjson` | 200 recorded `ledgerClosed` arrivals from the sentry |
| `drill/install-run.sh` | recorded two-host install (sentry first; `MODE=dry` installs and uninstalls, `MODE=live` also loads the rules) |
| `drill/alert-drill.sh`, `drill/synthstream.py` | recorded drill of the three rules: synthetic streams, second roundwatch instances, throwaway Prometheus/Alertmanager/bridge -> throwaway ntfy topic |
| `drill/metrics-run.sh` | recorded report of the first 2 h of real metrics vs the REPORT.md baseline |
| `drill/fresh-clone.sh` | anonymous clone at a commit: installed-vs-clone sha256 on both hosts + the full test set |

## How it works

- **Endpoint.** The collector talks only to the node's **public** WebSocket port, `wss://127.0.0.1:6005/`, from
  inside the container's network namespace (`nsenter -n`: the same loopback the node itself sees, on the validator
  and on a sentry whose port 6005 is not published to the host). Nothing is executed inside the container (no
  `docker exec`, no `docker` write command; the container's AppArmor/seccomp profiles are untouched). The wrapper
  refuses any URL that is not `ws(s)://127.0.0.1:PORT/` and the admin ports 5005, 6006 and 50051; `wsclient.py`
  refuses any host that is not a loopback IP literal.
- **Request rate.** One `subscribe {"streams": ["ledger"]}` per connection; reconnects wait `RECONNECT_S` (5 s) and
  never send sooner than 1 s after the previous request, so the node sees far below one request per second.
- **Interval.** Each `ledgerClosed` frame is stamped with `time.monotonic()` when it is read. A round is the
  difference between ledger N and N+1 **on the same connection**. A skipped index, the first ledger after a
  reconnect and the first ledger after a restart never produce a round; they are counted as gap ledgers
  (`reason="stream_skip" | "reconnect" | "restart"`). Frames at or below the newest index are `duplicates`.
- **Stall.** No new ledger for `STALL_S` (60 s) since the last new ledger (or since the connect): `stalls_total`
  +1, the connection is closed and re-opened.
- **Restart safety.** Counters, histogram and the last index live in `STATE_DIR/NAME/state.json` (0600, written
  atomically with every textfile), so a restarted collector continues them: counters never go down. An unreadable
  state file starts from zero and counts `state_resets_total`. After 3 failed connects in a row the process exits 3
  and systemd starts the wrapper again (re-entering a re-created container's new namespace).
- **Bounded output.** Every `WRITE_S` (15 s) one fixed set of 33 series is written atomically to
  `/var/lib/pft-exporter/textfile/pft_roundwatch_NAME.prom` (~3.9 KB; no per-ledger or per-event series). The pull
  refuses files over `MAX_BYTES` (16384).

## Metrics (`{container="NAME"}`)

| metric | type | meaning |
|---|---|---|
| `pft_roundwatch_up` | gauge | 1 while connected and subscribed |
| `pft_roundwatch_write_timestamp_seconds` | gauge | unix time of this write |
| `pft_roundwatch_start_time_seconds` | gauge | unix time the process started |
| `pft_roundwatch_seconds_since_last_ledger` | gauge | monotonic seconds since the last new ledger |
| `pft_roundwatch_last_ledger_index` | gauge | newest ledger index seen |
| `pft_roundwatch_maintenance` | gauge | 1 while a valid `pft-maint` window is active (same acceptance rules as `pft-maint active`) |
| `pft_roundwatch_interval_seconds_{bucket,sum,count}` | histogram | round interval; buckets 1, 2, 2.5, 3, 3.25, 3.5, 4, 4.5, 5, 6, 8, 10, 15, 30, 60 s |
| `pft_roundwatch_ledgers_total` | counter | new ledgers received |
| `pft_roundwatch_slow_rounds_total` | counter | rounds >= 4.5 s |
| `pft_roundwatch_gap_ledgers_total{reason}` | counter | ledgers never delivered (stream_skip, reconnect, restart) |
| `pft_roundwatch_duplicates_total`, `_stalls_total`, `_reconnects_total`, `_state_resets_total` | counter | see above |

## Alerts

`../alerts/roundwatch.rules.yml`; baseline numbers from REPORT.md at `7755810` (lines 26 and 28: arrival interval
p50 3.011 / 3.014 s, p95 3.529 / 3.514 s, p99 3.907 / 3.888 s, max 5.366 / 5.428 s over 7135 / 7136 rounds;
lines 41-42: slow rounds >= 1.5 x median = 4.517 / 4.521 s, 5 and 4 in 6 h).

| alert | condition | for | routing | why this threshold | first check (`<container>` = the alert's `container` label) |
|---|---|---|---|---|---|
| PFTRoundSlow | 15 m p95 round interval > 4.5 s and >= 100 rounds in 15 m | 15m | `notify="digest"` (never pages) | 4.5 s = the report's slow threshold, above the baseline p99; p95 above it means > 5 % slow rounds vs 0.07 % in the baseline. Slowness on both hosts is network-wide consensus timing, not a local fault | `pft-roundwatch status --container <container>` on both containers: slow on both = network-wide, slow on one = that host |
| PFTLedgerStreamStall | no new ledger for > 60 s | 2m | page (critical) | 11 x the baseline max interval (~20 missed rounds) | `sudo postfiat-health` (is `server_state` still `full`?), then `sudo docker logs --tail 100 <container>` |
| PFTRoundwatchDown | `up 0`, or textfile older than 180 s | 5m | page (warning) | 15 s writes + the 1-minute sentry pull + margin; rules 1-2 are blind | `systemctl status pft-roundwatch@<container>.service` and `sudo journalctl -u pft-roundwatch@<container>.service -n 50` (sentry, on the validator: `pft-roundwatch-pull@postfiatd-sentry.timer`) |

All three are held while `pft_roundwatch_maintenance` is 1 and for 10 minutes after it, so a planned restart in a
`pft-maint` window never pages. `PFTRoundSlow` is in the PFTAlertFlapping digest list
(`../alerts/alertstats.rules.yml`), so its flapping does not page either.

promtool cases (`roundwatch.tests.yml`, generated by `tests/gen_rule_tests.py`, kept in sync by a pytest): 2 h
baseline fires nothing; RoundSlow fires and resolves; < 100 rounds never fires; collector restart (sample hole +
counters reset) fires nothing; each rule held during maintenance and 10 m after, then fires; Stall fires and
resolves; Down fires on `up 0` and on a stale write timestamp, and resolves.

## Install

The validator runs the only Prometheus + Alertmanager (`../alerts`), so the sentry's textfile is pulled to it.
Sentry first, then the validator:

```bash
# sentry (relay)
sudo roundwatch/install.sh --container postfiatd-sentry
# validator
sudo roundwatch/install.sh                                  # pft-roundwatch@postfiatd
sudoedit /etc/pft-roundwatch.env                            # PULL_SSH=... (see the example; same path as valwatch)
sudo roundwatch/install.sh --pull postfiatd-sentry          # one pull through the unit, then the timer
# then list /etc/pft-alerts/roundwatch.rules.yml in ../alerts/prometheus.yml and reload Prometheus
sudo pft-integrity accept --reason "roundwatch install"     # both hosts
```

`install.sh` is idempotent: a re-run with unchanged files prints `unchanged` for every file and leaves the running
collector alone; changed files are installed and the collector is restarted once. The conf is created from the
example only when absent and never overwritten. With pft-rulecheck installed, the textfile age line (2m) and
`require pft_roundwatch_NAME.prom` are appended once, and only after the first subscribed textfile exists.
`--uninstall [--container NAME] [--purge]` stops and disables the collector and removes its textfile (`--purge`:
its state too); the shared wrapper, helpers and units are removed once no instance or pull timer remains.
`--pull NAME --uninstall` disables the pull timer.

## Security

- `pft-roundwatch@.service` runs as root only for `docker inspect` (container PID) and `nsenter -n`
  (`CAP_SYS_ADMIN`, `CAP_SYS_PTRACE`); `setpriv` then empties the bounding and inheritable sets with
  `no_new_privs`, so the Python collector runs with **no capabilities**. `ProtectSystem=strict` with write access to
  the textfile and state dirs only, `ProtectHome=yes`, `PrivateTmp`, `PrivateDevices`, `RestrictNamespaces=net`,
  `IPAddressAllow=localhost` (everything else denied), `SystemCallFilter=@system-service setns`,
  `MemoryDenyWriteExecute`, `MemoryMax=96M`, `CPUQuota=20%`.
- Code is installed root-owned under `/usr/local/{bin,lib}`; the conf must be root-owned and not group/other
  writable or the wrapper refuses to run.
- The pulled textfile is validated all-or-nothing (only `pft_roundwatch_*` samples whose first label is the expected
  container, numeric values, `up` and the write timestamp present, size limit) before it is renamed into place.

## Tests

```bash
cd roundwatch
python3 -m pytest -q tests                  # collector, wrapper, endpoint policy, install.sh (no network)
python3 -I tests/mutate.py                  # 30 named mutants, RESULT: PASS - mutants caught 30/30
ruff check . && shellcheck pft-roundwatch.sh install.sh
cd ../alerts && docker run --rm -v "$PWD:/w:ro" -w /w --entrypoint promtool prom/prometheus:v3.5.0 \
  test rules roundwatch.tests.yml
```

Mutants (`tests/mutate.py`): interval math (M01-M03), histogram buckets (M04-M07), stall detection (M08-M11),
counter monotonicity / restart safety (M12-M16), gaps and duplicates (M17-M19), maintenance flag and quantile
(M20-M22), endpoint policy (M23-M25), install.sh idempotency (M26-M30).

## Uninstall

Checked against `install.sh` by [`uninstcheck`](../uninstcheck/) (paths below are what the installer writes; files the tools create later at run time are not listed).

```
sudo ./install.sh --uninstall [--container NAME] [--purge]   stops + disables the collector and removes its
    textfile; --purge also removes its saved state. Shared files are removed once no instance or pull remains.
sudo ./install.sh --pull NAME --uninstall   disables that timer and removes the pulled textfile
```

- **Removed by the uninstall:** `/etc/systemd/system/pft-roundwatch-pull@.service`, `/etc/systemd/system/pft-roundwatch-pull@.timer`, `/etc/systemd/system/pft-roundwatch@.service`, `/usr/local/bin/pft-roundwatch`, `/usr/local/lib/pft-roundwatch/`
- **Kept (settings):** `/etc/pft-roundwatch.env` - settings/secrets, so a reinstall keeps its configuration
- **Kept (state):** `/var/lib/pft-roundwatch/` - history and state, so a reinstall continues where it stopped

Full removal by hand, after the uninstall above (nothing here touches postfiatd):

```bash
sudo rm -rf /etc/pft-roundwatch.env /var/lib/pft-roundwatch/
```
