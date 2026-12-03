# uninstcheck — what does each add-on's uninstall leave behind?

Offline, read-only, Python 3 stdlib only. `check_uninst.py` reads every `<addon>/install.sh` and `<addon>/README.md`
in this checkout and reports, per installed artefact, whether the add-on's uninstall mode removes it, only disables
it, or leaves it — and whether the README's **Uninstall** section says so. Nothing is executed: no uninstall is run,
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

## What it extracts

| Step | Source | Recognised |
|---|---|---|
| Installed artefacts | `install.sh` outside the uninstall branch | `install` (files, `-d` dirs, `-t DIR`, several sources into a dir), `cp`, `ln`, `mkdir`, `touch`, `tee`, `> FILE`, `ssh-keygen -f KEY` (+ `.pub`), `useradd NAME`, and calls of helper functions whose body installs to a positional argument (`put SRC DST MODE`) |
| Paths | | absolute targets under `/usr/local/`, `/etc/`, `/var/lib/`, `/opt/`; `VAR=literal`, `${VAR:-default}`, `${TEST:+prefix}` (empty outside tests), brace lists, `for x in a b c` and `for x in "${array[@]}"` over literal arrays |
| Uninstall actions | `if $uninstall`, `if [ ... = --uninstall ]`, `uninstall)` / `--uninstall)` case arms (not the argument-parsing `--uninstall) uninstall=true ;;`), plus bodies of functions called there | `rm` (with `-r`), `rmdir`, `userdel`, `systemctl disable` |
| Documentation | README heading `##`..`####` containing "Uninstall", up to the next heading of the same level | path tokens: exact, glob, brace list, or a directory written with a trailing `/` (covers everything below it); user names |

Not artefacts: shared directories owned by the base install or another add-on (`/etc/systemd/system`,
`/usr/local/bin`, `/var/lib/pft-exporter/textfile`, …, see `SHARED`), appends to existing files (`>>`, `tee -a`,
e.g. lines added to `/etc/pft-rulecheck.conf`), `mktemp` scratch files and paths inside the repo checkout.

## Classes

| Class | Meaning | Open? |
|---|---|---|
| `REMOVED` | an `rm`/`userdel` in the default uninstall covers it (exact, glob, or `rm -r` of a parent) | no |
| `DISABLED_ONLY` | a systemd unit file the uninstall disables (directly or through its `.timer`/`.path`) but keeps | no |
| `KEPT_DOCUMENTED` | not removed by the default uninstall, named in the README Uninstall section | no |
| `LEFT_UNDOCUMENTED` | not removed and not named | **yes** |
| `UNRESOLVED` | write target with a dynamic part (command substitution, argument); open until `reasons.tsv` has `addon<TAB>pattern<TAB>reason` for it | **yes** without reason |
| `U0` | `install.sh` has no uninstall mode and the README Uninstall section does not say "no uninstall mode" | **yes** |

`rm` lines guarded by `--purge` are not part of the default uninstall: such artefacts are classified as kept and
carry the note `purge removes (line N)`. Exit status: 0 when nothing is open, 1 otherwise, 2 on usage errors.

## Limits

Static and heuristic by design: it follows one level of helper functions and only literal values. Changes made by
the installed tools themselves at run time (state files, textfiles, rollback backups), package installs (`apt`),
edits of existing files (`sed -i`, appends) and changes on another host (pull/peer setups) are out of scope; the
README sections mention the important ones in prose. A wrong classification is fixed in the checker with a test,
never by an exception list; `reasons.tsv` is only for genuinely dynamic paths.

## Code-level follow-ups (not fixed here)

Filled in from the final run; see below.
