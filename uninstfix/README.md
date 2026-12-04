# uninstfix — red/green tests for the uninstall leftovers fixed in cf53d96

Closes [`../uninstcheck`](../uninstcheck/README.md#code-level-follow-ups) code-level follow-ups 1 and 4 in
[`cf53d96`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/cf53d96e264fa2e15fe60e79924d355db57f7923):

| Add-on | Before | After |
|---|---|---|
| [`vulnscan`](../vulnscan/README.md#uninstall) | `--uninstall` disabled the timer only; `pft-vulnscan-heal.service` stayed, so a running upstreamwatch could still start a scan | `--uninstall` also stops, disables and removes `pft-vulnscan-heal.service`, then `systemctl daemon-reload` |
| [`upstreamwatch`](../upstreamwatch/README.md#bounded-heal) | a heal of a missing unit recorded `started` + `failed` and used the 6 h heal slot | `heal: <feed> skip heal unit <unit> not installed` (LoadState != `loaded`): no start, no `heal-state.json` / `heal.jsonl` record, no slot used |
| [`patch`](../patch/README.md#uninstall) | no uninstall mode | `--uninstall`: exit 3 and no change while `/var/lib/pft-patch/run/resume.json` exists; else disables + removes `pft-patch-resume.service` and `/usr/local/sbin/pft-patch`, `daemon-reload`; `/etc/pft-patch/hosts.conf` stays |

## Run

```bash
bash uninstfix/run-harness.sh TREE red     # TREE = checkout of the base (e7f0b65): fix cases must FAIL, controls PASS
bash uninstfix/run-harness.sh TREE green   # TREE = checkout with the fix: every case must PASS
bash uninstfix/fresh-clone.sh SHA          # anonymous clone of SHA, then the green run from the clone
```

Needs Docker and network access for the first image pull/build only. Every case runs in its own fresh throwaway
container (`docker run --rm --network none`), the tree under test mounted read-only at `/t` and this folder at
`/h`. `systemctl` is [`stub-systemctl`](stub-systemctl) (installer cases) or the Python stub in
[`tests/test_heal_unit_missing.py`](tests/test_heal_unit_missing.py) (upstreamwatch cases): both record every call
and never start a unit. Nothing runs on the host itself; no postfiatd, unit or file of the host is touched.
Images: installer cases on `ubuntu:22.04` pinned by digest; upstreamwatch cases on `uninstfix-py:22.04`, built
from [`Dockerfile`](Dockerfile) on the same pinned base (+ `python3`, `python3-pytest`, `jq`, `curl`). The
upstreamwatch cases reuse the tree's own `upstreamwatch/tests` fixtures (local HTTP fixture server, fake clock).

## Cases

| Case | Kind | Checks |
|---|---|---|
| V1 vulnscan uninstall removes heal | fix | exit 0; timer disabled; `stop` + `disable pft-vulnscan-heal.service`; unit file gone; `daemon-reload` after the stop; LoadState `not-found`; textfile gone |
| V2 vulnscan uninstall without heal unit | control | exit 0; timer disabled; textfile gone; script kept (documented) |
| V3 vulnscan `--pull --uninstall` | control | exit 0; pull timer disabled; pulled textfile gone; no heal-unit call |
| P1 patch uninstall | fix | exit 0; `disable --now pft-patch-resume.service`; unit file and binary gone; `daemon-reload` after the disable; `hosts.conf` byte-identical; `run/` kept |
| P2 patch uninstall with `resume.json` | fix | exit 3; no systemctl call; snapshot of `/etc /usr/local /var/lib` (path, size, mode, mtime) unchanged; unit + binary still there |
| P3 patch uninstall on a `--host-only` host | fix | exit 0; binary gone; `daemon-reload` |
| P4 patch install | control | exit 0; binary, unit (+ `enable`) and `hosts.conf` installed as before |
| U1 vulnscan heal unit missing | fix | skip line printed; no `start`; no `heal-state.json` / `heal.jsonl`; no heal-attempts metric; feed still `local_lagging` |
| U2 imagescan heal unit missing | fix | skip line printed; no `start`; no records |
| U3 no slot used | fix | after a skip, the unit is back 60 s later (inside the 6 h `HEAL_INTERVAL_HOURS`): healed at once, attempts 1, no `rate_limited` |
| U4 heal unit installed | control | heals as before: one `start`, journal `start`, `healed` |

On the base tree the 7 fix cases must fail and the 4 controls pass (`RESULT PASS (red as expected)`); any other
outcome is `UNEXPECTED` and the run exits 1.

## Logs

Recorded runs are in [`../logs/uninstfix/`](../logs/uninstfix/), added in the log-only commit that follows the
code: base red, fix green, the existing `vulnscan`/`patch`/`upstreamwatch` suites + shellcheck + ruff, the
uninstcheck re-run (open=0), the upstreamwatch-only fleet deploy to both hosts, and the anonymous fresh clone.
