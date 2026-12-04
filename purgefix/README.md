# purgefix — red/green tests for the budget and histarchive purge paths added in f92c3fd

Closes [`../uninstcheck`](../uninstcheck/README.md#code-level-follow-ups) code-level follow-up 2 in
[`f92c3fd`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/f92c3fd385d2985df4d8300f90844959f9f8df8f):

| Add-on | Before | After |
|---|---|---|
| [`budget`](../budget/README.md#uninstall) | `--uninstall` only; units, code, conf, `/var/lib/pft-budget/` and the `pft-budget` user stayed; `--purge` was an unknown argument | `--uninstall --purge`: plain uninstall, then removes the 5 unit files, `daemon-reload`, `/usr/local/bin/pft-budget`, `/usr/local/lib/pft-budget/`, `/etc/pft-budget.env`, `/var/lib/pft-budget/`, `userdel pft-budget` if present. Exit 3 and no change for `--purge` alone, with `--pull`, or while a `pft-budget-pull@*.timer` is enabled |
| [`histarchive`](../histarchive/README.md#uninstall) | `--uninstall` only; units, code, conf, `/var/lib/pft-histarchive/` (archive, outbox, replica, `age.key`) and the `pft-histarchive` user stayed | `--uninstall --purge`: plain uninstall, then removes the 3 unit files, `daemon-reload`, `/usr/local/bin/pft-histarchive`, `/usr/local/lib/pft-histarchive/`, `/etc/pft-histarchive.env`, all of `/var/lib/pft-histarchive/` **including the archive and the age key**, `userdel pft-histarchive` if present. Exit 3 and no change for `--purge` alone |

Plain `--uninstall` is unchanged in both (controls B1 and H1 pass on the base and the fixed tree with the same exact
systemctl call list). Each purge removal line carries its own `$purge &&` guard so the line-based `uninstcheck`
classifies it as purge-only ("purge removes (line N)"), not as part of the plain uninstall.

## Run

```bash
bash purgefix/run-harness.sh TREE red     # TREE = checkout of the base (29b667b): fix cases must FAIL, controls PASS
bash purgefix/run-harness.sh TREE green   # TREE = checkout with the fix: every case must PASS
bash purgefix/fresh-clone.sh SHA          # anonymous clone of SHA, then the green run from the clone
```

Needs Docker, and network access for the first image pull only. Every case runs in its own fresh throwaway
container (`docker run --rm --network none`) on `ubuntu:22.04` pinned by digest, the tree under test mounted
read-only at `/t` and this folder at `/h`. [`cases.sh`](cases.sh) seeds what the installer leaves on a host (the
tree's own script/lib/unit files, conf, data, the system user via `useradd --system` exactly as the installer runs
it, the textfile) without running the install, then runs the installer's uninstall. `systemctl` is
[`stub-systemctl`](stub-systemctl) (copied from `../uninstfix`): it records every call and never starts a unit.
Nothing runs on the host itself; no postfiatd, unit, user or file of the host is touched.

## Cases

| Case | Kind | Checks |
|---|---|---|
| B1 budget plain `--uninstall` | control | exit 0; the only systemctl call is `disable --now pft-budget-collect.timer pft-budget-sampler.service`; no `daemon-reload`; units, code, conf, data present and byte-identical; user kept; own textfile + rulecheck `require` line removed |
| B2 budget `--uninstall --purge` | fix | exit 0; same disable; `daemon-reload` after it; 5 unit files, code, conf, data dir gone; user **and group** `pft-budget` gone; own textfile gone, another add-on's textfile kept; `require` line removed |
| B3 budget `--purge` alone (and with `--pull`) | fix | both exit 3 with their reason on stderr; no systemctl call; `/etc /usr/local /var/lib` snapshot (path, size, mode, mtime) unchanged; user kept |
| B4 budget purge twice | fix | both exit 0; no `userdel` error the second time; everything still gone |
| B5 budget purge with an enabled pull timer | fix | exit 3 naming `pft-budget-pull@sentry.timer`; no systemctl call; snapshot unchanged |
| H1 histarchive plain `--uninstall` | control | exit 0; the only call is `disable --now pft-histarchive-periodic.timer pft-histarchive.service`; no `daemon-reload`; units, code, conf, archive, `age.key` present and byte-identical; user kept; own textfile removed |
| H2 histarchive `--uninstall --purge` | fix | exit 0; `daemon-reload` after the disable; 3 unit files, code, conf gone; `archive/`, `outbox/`, `replica/`, `age.key` and `/var/lib/pft-histarchive` gone; user and group gone; other textfile kept |
| H3 histarchive `--purge` alone | fix | exit 3 with its reason; no systemctl call; snapshot unchanged; user kept |
| H4 histarchive purge twice | fix | both exit 0; no `userdel` error; everything still gone |

On the base tree the 7 fix cases must fail and the 2 controls pass (`RESULT PASS (red as expected)`); any other
outcome is `UNEXPECTED` and the run exits 1. On the base, B3/H3 already exit 3 (as `unknown argument: --purge`) and
B5 changes nothing for the same reason; they fail there on the reason check only.

## Logs

Recorded runs are in [`../logs/purgefix/`](../logs/purgefix/), added in the log-only commit that follows this one:
base red, fix green, shellcheck + ruff, the offline uninstcheck re-run, and the anonymous fresh clone.
