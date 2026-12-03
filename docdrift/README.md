# docdrift: README vs. CLI drift checker

Operators copy commands straight out of these READMEs. When a script loses or renames a subcommand,
flag, environment variable or unit and its README isn't updated, the documented command fails, or does
something else. `check_docdrift.py` finds those mismatches before an operator hits them.

It is read-only and offline: Python 3 standard library only. It reads files in the repository and nothing
else. It never runs a `pft-*` tool, never contacts a host or the network, and never writes a file.

| File | Purpose |
|---|---|
| `check_docdrift.py` | the checker (text or `--json` output; exit 0 clean, 1 drift, 2 usage error) |
| `allow.tsv` | reviewed exceptions: README, kind, token and a **mandatory** reason |
| `tests/test_docdrift.py` | pytest suite: clean fixture, one mutation per mismatch kind, allowlist rules, exit codes, mutation tests |
| `tests/fixtures/clean/` | a three-README fixture repo with a shell tool, an argparse tool behind a wrapper, an installer and units |
| `record.sh` | recorder for the published logs (header, raw scan, allowlisted scan, JSON summary, optional tests + ruff) |
| `logs/` | recorded runs (see [Results](#results)) |

## Usage

```bash
python3 -I docdrift/check_docdrift.py                        # whole repo, docdrift/allow.tsv applied
python3 -I docdrift/check_docdrift.py --no-allow             # every raw finding, allowlist ignored
python3 -I docdrift/check_docdrift.py --folder kmod --folder maint   # only these READMEs
python3 -I docdrift/check_docdrift.py --json | jq .summary   # machine-readable
python3 -I docdrift/check_docdrift.py --root ../other-clone --allow my-allow.tsv
bash docdrift/record.sh 02-final --tests                     # recorded run: scans + pytest + ruff
```

Text output: one `DRIFT` (or `ALLOW`) line per finding, `README:line`, kind, tool, token, a
`did you mean` suggestion when a close match exists, and the offending line. Then one `SUMMARY` line per
README with findings, and a final `RESULT CLEAN|DRIFT` line with the counts. `--json` returns `summary`,
`per_readme` and `findings` (each with `readme`, `line`, `kind`, `tool`, `token`, `text`, `suggestion`,
`allowed`, `reason`).

## What it checks

It reads the root `README.md` and every `*/README.md`. It takes the command lines from fenced blocks that
are shell or plain (```` ``` ````, `bash`, `sh`, `shell`, `console`, `text`) and from inline `` `code` ``
spans of two or more words. It joins `\` continuations and splits lines at `|`, `&&`, `;` and `#`. It skips
`sudo`/`env`/`timeout` prefixes and follows `cd DIR &&` within the line. A tool invocation is any of:

- an installed name `pft-NAME` / `postfiat-NAME` (or `/usr/local/bin/pft-NAME`): it maps to `NAME/pft-NAME.sh`,
  `pft-NAME`, `pft-NAME.py` or `pft_NAME.py` in any folder, and same-folder files a wrapper names join it;
- a repo script: `bash|sh|python3 PATH`, `./PATH` or `dir/x.sh`. Plain `./x.sh` is resolved in the current
  folder only. Other paths are tried there first, then from the repo root. Non-`pft` scripts (`install.sh`,
  drills, tests) are checked against their own code.

| Kind | Finding |
|---|---|
| `unknown-subcommand` | the first word after the tool is not dispatched: column-0 `case "$cmd"/"$1"/"$MODE"/...` blocks (one-line ones too), top-level `[ "$cmd" = word ]` tests, or argparse `add_parser("word")` |
| `unknown-flag` | `--flag` / `-f` (value after `=` ignored) does not occur in the tool's **code**. Comment lines don't count: usage text is documentation too and can drift the same way |
| `unknown-env` | `VAR=... tool` and the tool's folder never reads `VAR`, or a bare upper-case `KEY=value` line in a fenced block (an env-file example) is not read by the README's folder |
| `missing-script` | a script path that does not exist (with the nearest repo path as a suggestion) |
| `missing-unit` | `pft-*.service/.timer/.path/.socket` (templates `x@inst.timer` map to `x@.timer`) is neither a unit file in the repo nor named by a script of the README's folder (installers that generate units) |
| `stale-allow` | an `allow.tsv` entry matched nothing, so it must be removed (keeps the list honest) |

It skips tokens that are placeholders (`<...>`, `$VAR`, `[...]`, `{...}`, `...`, `FILE`, `HOST`). It also
skips lone inline paths (references, not commands), inline `KEY=value` lists (quoted output) and
non-shell fences (`yaml`, `json`, `promql`, ...).

### Allowlist

`allow.tsv` has one entry per line: `README<TAB>kind<TAB>token<TAB>reason`. Lines starting with `#` are
comments. An entry with fewer than four non-empty columns, or with an unknown kind, is a usage error
(exit 2). An entry silences every finding with the same README, kind and token, so it survives line moves.
A finding is allowlisted only when the documented command is correct and the checker can't see that
statically:

| README | Kind | Token | Reason |
|---|---|---|---|
| `jobwatch/README.md` | missing-unit | `pft-old.timer` | example name of a job the operator removed on purpose; `forget` exists exactly for units that no longer exist |
| `patch/README.md` | unknown-flag | `--all` | `drill/live-run.sh` passes its arguments verbatim to `pft-patch run --yes` (live-run.sh L104, L192); `--all` is parsed by `pft-patch run` (`pft-patch.sh` L598) |

### Limits

This is static text matching, not a shell parser. It can't follow arguments that a wrapper forwards to
another tool (hence the `patch` entry), and it checks that a flag *occurs* in the code, not that the
subcommand you named accepts it. Fenced blocks that show output instead of commands are read as commands.
In this repo that gives no false findings, but other repos may need allowlist entries.

## Found → fixed

The baseline run [`logs/01-baseline.log`](logs/01-baseline.log) ran at base `ed587ab5f5cecd5fa1cf74a2aedfb421f7495959`
with the READMEs unchanged. It covered 85 READMEs, 83 tools, 990 tool invocations and 494 flags. The raw
scan found 5 findings (L9-24). Two were real drift. The other three are correct commands, allowlisted above
(L27-40: `open=2 allowed=3`).

| # | Baseline finding | Why it is drift | Fix | Final |
|---|---|---|---|---|
| 1 | `selfheal/README.md:83` unknown-subcommand `pft-egress` `status` (L16) | the PFTSelfhealBreakerOpen runbook told the operator to run "sudo pft-egress status", but `pft-egress` dispatches `plan apply watch reapply check rollback probe` only (`egress/pft-egress.sh` L278-377). Copied as written, it exits 3 (usage) | runbook now says `sudo pft-egress check [--container NAME]`, the read-only status check (`pft-egress.sh` L10, L346) | clean |
| 2 | `shutdown/README.md:190` unknown-subcommand `drill/live-run.sh` `MODE=measure` (L18) | the evidence table gave the drill command as "drill/live-run.sh MODE=measure HOSTS=sentry N=1". The script reads `MODE`/`HOSTS`/`N` from the environment, not from arguments. It also needs `RUN` (live-run.sh L30 aborts with "set RUN" when it is unset) and runs from the repo root (L17) | now `MODE=measure HOSTS=sentry N=1 RUN=sg05 bash shutdown/drill/live-run.sh`, matching the header of `logs/sg-05-sentry-measure.log` (`run sg05 ... mode measure hosts 'sentry' n=1`) | clean |

The final run [`logs/02-final.log`](logs/02-final.log) gives `RESULT CLEAN` with `open=0 allowed=3`, and
pytest, `ruff check` and `ruff format --check` all pass. The fresh anonymous clone
[`logs/03-fresh-clone.log`](logs/03-fresh-clone.log) reproduces the same results.

## Results

| Log | What | Result |
|---|---|---|
| [`logs/01-baseline.log`](logs/01-baseline.log) | base `ed587ab`, READMEs unchanged: raw scan, allowlisted scan, JSON summary, pytest, ruff | raw 5, `open=2 allowed=3`, exit 1; pytest 29 passed, 1 failed (`test_this_repository_is_clean`, the expected red); ruff clean |
| [`logs/02-final.log`](logs/02-final.log) | after the two README fixes, with this folder and the root README section added (86 READMEs, 1001 invocations, 502 flags) | `RESULT CLEAN` `open=0 allowed=3`, exit 0; pytest 30 passed; ruff clean |
| [`logs/03-fresh-clone.log`](logs/03-fresh-clone.log) | anonymous `git clone` of the published commit into an empty directory, same recorder | same counts and exit codes as 02 |

The tests include two mutation tests (`test_mutation_removing_subcommand_turns_red`,
`test_mutation_removing_python_subcommand_turns_red`). Each deletes one dispatched subcommand from a
fixture tool (the shell `apply)` branch, the argparse `add_parser("version")`), and the clean run must
then turn red with exactly that `unknown-subcommand`. `test_flag_only_in_comment_is_drift` proves that
comment-only usage text does not satisfy a flag.
