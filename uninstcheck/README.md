# uninstcheck — what does each add-on's uninstall leave behind?

Offline, read-only, Python 3 stdlib only. `check_uninst.py` finds every host installer in this checkout (see
[Installer discovery](#installer-discovery)) and reports, per installed artefact, whether the add-on's uninstall (or
rollback) removes it, only disables it, or leaves it — and whether the README's **Uninstall** section says so. Nothing is executed: no uninstall is run,
no host, unit, container or postfiatd is touched. Use it before decommissioning or migrating a node, and in review
whenever an `install.sh` or a README changes.

```bash
python3 -I uninstcheck/check_uninst.py                       # open rows + SUMMARY line; exit 1 if anything is open
python3 -I uninstcheck/check_uninst.py --addon jobwatch      # one add-on
python3 -I uninstcheck/check_uninst.py --tsv out.tsv --md out.md --quiet
bash uninstcheck/record.sh LABEL [--full]                     # recorded run -> logs/uninstcheck/LABEL.{tsv,md}
bash uninstcheck/fresh-clone.sh SHA                           # anonymous clone of SHA + record.sh --full
python3 -m pytest -q uninstcheck/tests
```

## Installer discovery

Every top-level directory of the checkout is an add-on candidate. Its installers are found by these rules, in order:

| Rule | Installer | Install branch | Undo branch |
|---|---|---|---|
| 1 | `install.sh` | everything outside the undo branch | `--uninstall` (as below) |
| 2 | `install-*.sh` (e.g. `monitor/install-monitor.sh`) | same | same |
| 3 | only if 1-2 found nothing: each top-level `*.sh` with an `apply)` or `install)` case arm (argument parsing such as `--apply) apply=1 ;;` does not count) | that arm and every function it calls | the `rollback)`, `revert)` or `uninstall)` arm and every function it calls |
| 4 | only if 1-3 found nothing: `README.md`, when its shell code blocks install something under the managed prefixes or the add-on ships `*.service`/`*.timer` files | code blocks outside the Uninstall section (`sudo` and `$ ` dropped) | code blocks inside the Uninstall section |

In an add-on with an installer, an `apply` mode of the installed tool changes the host at run time and is out of
scope (see [Limits](#limits)). An add-on with no installer gets one `NA no-host-installer` row (not open). A
discovered installer that is not a host installer is listed in `installers.tsv` (`addon<TAB>installer<TAB>reason`)
and reported as `EXCLUDED` with its reason (not open, not counted in `installers=`). For README-installed add-ons, a
shipped unit file that no code block installs is reported as `/etc/systemd/system/<unit>` with the note
`shipped unit, no install line`.

## What it extracts

| Step | Source | Recognised |
|---|---|---|
| Installed artefacts | `install.sh` outside the uninstall branch | `install` (files, `-d` dirs, `-t DIR`, several sources into a dir), `cp`, `ln`, `mkdir`, `touch`, `tee`, `> FILE`, `ssh-keygen -f KEY` (+ `.pub`), `useradd NAME`, and calls of helper functions whose body installs to a positional argument (`put SRC DST MODE`) |
| Paths | | absolute targets under `/usr/local/`, `/etc/`, `/var/lib/`, `/opt/`; `VAR=literal`, `${VAR:-default}`, `${TEST:+prefix}` (empty outside tests), brace lists, `for x in a b c` and `for x in "${array[@]}"` over literal arrays; `${VAR:-$R/default}` (default resolved too); `$(fn)` where `fn() { echo "PATH"; }`; a dynamic part (`$(date)`, a variable set from an argument) after a literal managed prefix becomes the glob `PREFIX*`; paths built from `mktemp`, `$HOME`/`$XDG_*` or a non-managed literal prefix (e.g. `/var/backups`) are not artefacts |
| Uninstall actions | `if $uninstall`, `if [ ... = --uninstall ]`, `uninstall)` / `--uninstall)` case arms (not the argument-parsing `--uninstall) uninstall=true ;;`), plus bodies of functions called there | `rm` (with `-r`), `rmdir`, `userdel`, `systemctl disable` |
| Documentation | README heading `##`..`####` containing "Uninstall", up to the next heading of the same level | path tokens: exact, glob, brace list, or a directory written with a trailing `/` (covers everything below it); user names |

Commands run through a wrapper that executes its arguments (`run() { ...; "$@"; }`) are read as the wrapped
command. A word that still contains a quote after parsing is a fragment of a quoted script (`docker exec ... sh -c
"..."` across lines) and is ignored: it runs inside a container, not on the host.

Not artefacts: shared directories owned by the base install or another add-on (`/etc/systemd/system`,
`/usr/local/bin`, `/var/lib/pft-exporter/textfile`, …, see `SHARED`), appends to existing files (`>>`, `tee -a`,
e.g. lines added to `/etc/pft-rulecheck.conf`), `mktemp` scratch files and paths inside the repo checkout.

## Classes

| Class | Meaning | Open? |
|---|---|---|
| `REMOVED` | an `rm`/`userdel` in the default uninstall covers it (exact, glob, or `rm -r` of a parent) | no |
| `DISABLED_ONLY` | a systemd unit file the uninstall disables (directly or through its `.timer`/`.path`) but keeps | no |
| `RESTORED` | apply tools: the rollback branch copies a saved original back to the same path (`cp`/`mv`/`install`) | no |
| `KEPT_DOCUMENTED` | not removed by the default uninstall, named in the README Uninstall section | no |
| `LEFT_UNDOCUMENTED` | not removed and not named | **yes** |
| `UNRESOLVED` | write target with a dynamic part (command substitution, argument); open until `reasons.tsv` has `addon<TAB>pattern<TAB>reason` for it | **yes** without reason |
| `U0` | the installer has no uninstall/rollback branch and the README Uninstall section does not say "no uninstall mode" | **yes** |
| `EXCLUDED` | a discovered installer listed in `installers.tsv`, with the reason | no |
| `NA` | an add-on without a host installer (`NA no-host-installer`) | no |

`rm` lines guarded by `--purge` are not part of the default uninstall: such artefacts are classified as kept and
carry the note `purge removes (line N)`. Exit status: 0 when nothing is open, 1 otherwise, 2 on usage errors.

## rollbackgc uninstall fix (red/green)

The extended run's rollbackgc rows led to one code fix: its `--uninstall` and `--pull NAME --uninstall` did not
`pft-jobwatch forget` the disabled timer (dockerdisk does), so a disabled timer stayed in pft-jobwatch's state and
raised `PFTJobDisabled`. Both paths now forget it and re-collect. [`jobwatch/run-harness.sh`](jobwatch/run-harness.sh)
runs three cases in fresh throwaway containers (digest-pinned `ubuntu:22.04` from `../uninstfix`, `--network none`,
tree read-only, call-recording `systemctl` and `pft-jobwatch` stubs; nothing on the host is touched):

```bash
bash uninstcheck/jobwatch/run-harness.sh TREE red     # base tree: J1, J2 must FAIL (no forget), control J3 PASS
bash uninstcheck/jobwatch/run-harness.sh TREE green   # fixed tree: J1, J2, J3 PASS
```

## Limits

Static and heuristic by design: it follows one level of helper functions and only literal values. Changes made by
the installed tools themselves at run time (state files, textfiles, rollback backups), package installs (`apt`),
edits of existing files (`sed -i`, appends) and changes on another host (pull/peer setups) are out of scope; the
README sections mention the important ones in prose. A wrong classification is fixed in the checker with a test,
never by an exception list; `reasons.tsv` is only for genuinely dynamic paths.

## Code-level follow-ups

This task changed documentation only. The final run (`logs/uninstcheck/02-final.tsv`) showed these leftovers in the
installer code; each needs its own change and test. Items 1 and 4 are fixed in [`cf53d96`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/cf53d96e264fa2e15fe60e79924d355db57f7923) (red/green tests in
[`../uninstfix`](../uninstfix/)); item 2 is fixed in [`f92c3fd`](https://github.com/darkmatter-sudo/postfiat-validator-installer/commit/f92c3fd385d2985df4d8300f90844959f9f8df8f) (red/green tests in [`../purgefix`](../purgefix/));
3 and 5 are open.

1. **FIXED in `cf53d96` - vulnscan: the heal unit survived the uninstall and could still run.** `--uninstall` now
   stops, disables and removes `pft-vulnscan-heal.service` and runs `daemon-reload`; `../upstreamwatch` skips a heal
   unit that is not installed (`heal: <feed> skip heal unit <unit> not installed`, no record, no rate-limit slot).
2. **FIXED in `f92c3fd` - system users were never removed.** `budget` (`pft-budget`) and `histarchive`
   (`pft-histarchive`) create a system user with `useradd`; neither had a purge. Both now have an opt-in
   `--uninstall --purge` that removes units, code, conf and state, runs `daemon-reload` and `userdel`s the user when
   present (plain `--uninstall` unchanged; `--purge` alone exits 3).
3. **No purge path in most add-ons.** 34 of the 43 add-ons with an uninstall mode (counts from 02-final, before `patch` got one) keep their code (`/usr/local/bin`,
   `/usr/local/lib/pft-*`) and 32 keep their unit files; only `alertpath`, `maint`, `roundwatch` and `watchdog` had
   `--purge` (`budget` and `histarchive` since item 2). The README "Full removal by hand" blocks are the stand-in; an opt-in `--purge` in each installer
   (code, units, conf, state, user) would make decommissioning one command.
4. **FIXED in `cf53d96` - patch had no uninstall mode.** `patch/install.sh --uninstall` exits 3 without changes
   while `/var/lib/pft-patch/run/resume.json` exists, otherwise disables and removes `pft-patch-resume.service` and
   `/usr/local/sbin/pft-patch`, runs `daemon-reload` and keeps `/etc/pft-patch/hosts.conf`.
5. **Pull roles are separate uninstalls.** In add-ons with a `--pull` role, `--uninstall` and `--pull --uninstall`
   each disable only their own timer; a host that ran both installs needs both uninstalls. Documented in each README's
   usage block; a combined `--uninstall --all` would avoid a forgotten pull timer.
