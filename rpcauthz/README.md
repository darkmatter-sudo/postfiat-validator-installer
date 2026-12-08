# rpcauthz/ — what does postfiatd actually authorize, and from where?

`pft-rpcauthz.sh` checks what the node **authorizes** on each of its RPC/WebSocket ports from four network vantages.
Loopback-binding checks (`postfiat-health`) and TCP-connect checks (`fwaudit/`, `peerexpose/`) only show whether a
port is open. This tool asks the node itself: does `peers` answer here, or is it refused?

| Vantage | Probe origin | Target |
|---|---|---|
| `host_loopback` | the host, `127.0.0.1` | each published host port (the container port number if unpublished) |
| `node_net` | throwaway container on the node's own Docker network(s) | container IP : cfg port |
| `default_bridge` | throwaway container on Docker's default `bridge` | every container IP : cfg port |
| `other_host` | the peer host (`--other-exec "ssh HOST"` or `--other-results FILE`) | this host's address : host ports |

Ports are discovered from the container's own `postfiatd.cfg` (the `[server]` list, `protocol` containing
`http`/`https`/`ws`/`wss`. Peer-only and gRPC ports are not RPC/WS ports). Each port is probed with its own protocol,
including the WS handshake and TLS for `wss`.

## Read-only by construction

Only `server_info`, `peers`, `validator_info`, `log_level` **without arguments** (reads the current severities) and
`consensus_info` are ever sent. `build_request()` raises `RefusedMethod` for any other method, or for any argument,
before a socket is opened (`tests/test_rpcauthz.py::test_mutating_methods_refused_before_io` checks this for 11
mutating/admin methods x 4 schemes, with socket I/O patched to fail). The shell wrapper never picks methods. Probe
containers use the node's own image (it ships `python3`), `--rm --read-only --cap-drop ALL --user 65534`, 128 MiB.
Addresses are never printed. Results carry only vantage/port/scheme/method/outcome.

## Policy

`policy/expected.yaml` (one rule per vantage x method class):

| Vantage | admin methods | `server_info` |
|---|---|---|
| host_loopback | deny | any |
| node_net | deny | any |
| default_bridge | unreachable | unreachable |
| other_host | unreachable | unreachable |

`deny` = refused (HTTP 403 / `forbidden` / `noPermission`) or unreachable. Admin RPC is only meant to work from inside
the node container (`docker exec <c> curl 127.0.0.1:5005`), so no network vantage may get it. Statically, every
`admin=` / `secure_gateway=` entry must be `127.0.0.1` or `::1`.

Outcome rules: a `success` answer is `allowed`. Any handler error other than a permission error (e.g. `validator_info`
on a non-validator answers `invalidParams`) is also `allowed`, because postfiatd checks the caller's role before it runs
the handler. Refused/reset/timeout/closed-without-answer counts as `unreachable`, which is what docker-proxy does when
nothing listens behind a published port. Anything unexpected is `error`.

## Usage

```bash
sudo rpcauthz/pft-rpcauthz.sh check --other-exec "ssh relay" --self-addr <this-host-address>       # validator
sudo rpcauthz/pft-rpcauthz.sh check --container postfiatd-sentry --other-results other.jsonl        # sentry
rpcauthz/pft-rpcauthz.sh probe-other --target <sentry-address> --endpoints "5005:http 6005:wss 6006:ws"  # on the peer
sudo rpcauthz/pft-rpcauthz.sh check ... --json      # one JSON document: findings, errors, every probe result
```

Exit codes: **0** complete run, no findings. **1** complete run, one or more findings. **2** configuration or
execution error, or an incomplete run (a required vantage missing, or any probe `error`). **3** usage.

## Tests

```bash
bash rpcauthz/tests/run-tests.sh      # shellcheck + ruff + pytest, offline
sudo rpcauthz/negative-control.sh --other-exec "ssh relay" --self-addr <addr>
```

The pytest suite replays **recorded** answers (`tests/fixtures/responses.json`, captured from a live postfiatd 1.0.9
with node identifiers trimmed) through local fake HTTP and WebSocket servers, so the real client code is exercised.
Hand-written shapes for branches a healthy node does not produce are named `synthetic_*`.

`negative-control.sh` starts a **throwaway** standalone postfiatd (fresh genesis, no peers, its own Docker network,
ports published on host loopback only) whose cfg is the installer's port layout with `admin = 0.0.0.0` planted on both
admin ports (`tests/fixtures/planted-open-admin.cfg`). It passes only if the checker exits 1 with both static findings
and admin methods `allowed` from the network vantages. The live node is never touched.

## Fix for a `default_bridge` finding: `fix-sentry-network.sh`

A node started with plain `docker run` sits on Docker's default `bridge`, together with every other container started
without `--network`. Admin methods are still refused there, but `server_info` answers and the RPC/WS ports are open to
those containers. `fix-sentry-network.sh apply --yes` re-creates the container on its own user-defined bridge
(`pft-sentry-net`), with every other option copied from the running container: seccomp (inline profile, checked to
equal `/etc/pft-seccomp/pft-postfiatd.json`), AppArmor, caps, read-only rootfs, tmpfs, limits, volumes, ports, env,
log driver and restart policy. Then it waits for `full` and compares a 25-field run signature, old against new.
Only the network may differ. Any failure rolls back to the kept `<name>-prenet-<UTC>` container. The script refuses
without an active `pft-maint` window, when the image tag no longer resolves to the running image, and for compose
containers (there, change the compose file). Because the network is now `HostConfig.NetworkMode`, the existing
re-create tools (`pft-seccomp`, `pft-apparmor`, `pft-coredump`, `pft-confine`) keep it. `pft-egress` is bound to the
old network, so it is re-applied right after the fix. `plan` is read-only.

After the fix, restart every collector that resolved the container's bridge IP at start: `pft-valwatch@<name>`
(`sudo pft-valwatch endpoint --container <name>` prints the new address; the running stream kept dialling the old
one, so `pft_valwatch_reconnects` climbed until the restart). Check `sudo pft-valwatch endpoint` and
`pft_valwatch_up == 1` afterwards.

## Evidence

See `logs/` and `EVIDENCE.md` (added with the recorded runs).
