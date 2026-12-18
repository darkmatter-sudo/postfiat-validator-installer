# rollbackgc evidence (task_5ace595b192009a2185fa407e54dbc2d)

Logs in `logs/`:

- `task_5ace-01-install-retire.log`: the recorded two-host install and sentry retirement (`drill/install-run.sh`
  at 1c440453f85a3293a999ec7f30fcb3a35f935adb, 2026-12-08T15:56:11Z..16:14:18Z). 62 CHECK ok, 1 CHECK FAIL.
- `task_5ace-02-fresh-clone.log`: anonymous public clone at the pinned commit (`drill/fresh-clone.sh`): code hashes =
  log 01 = installed copies on both hosts, offline suite + negative controls, the log-01 FAIL re-graded, live AFTER on
  both hosts (read-only) and the operator topics read back for the log-01 window.

## The one FAIL in log 01: found -> fixed

Log 01 line 403 `CHECK FAIL dry run changed nothing` is a false negative in the runner, not in the tool: the
`docker ps -a` output it graded (lines 396-402) lists all four copies. The check piped `grep -c missing` into
`grep -qx 0` under `set -o pipefail`; `grep -c` exits 1 on zero matches, so the expression returned 1 exactly when every
copy was present. Fixed in 1a50ad7a2502464368d769b9f6b142facd2ee3ff (`drill/install-run.sh` line 202, a loop flag).
Log 02 section 3 runs the old and the fixed expression on the recorded output (old 1, fixed 0) plus a control with
one copy removed (fixed 1). The retirement could not be re-recorded: the only eligible copy was removed in log 01 by
design, and every other copy is referenced by an add-on state file (KEEP-referenced).

## Card clauses

| Clause | Code | Proof |
|---|---|---|
| 1 list [--json], check | `pft_rollbackgc.py` 518-521 (sub-commands), 262-264 (`check` exit codes) | log 01 332-366 |
| 1 retention, KEEP_MAX | `pft_rollbackgc.py` 162-163, 221 (eligibility) | log 01 333, 340 (`RETENTION_DAYS 3 KEEP_MAX 1`) |
| 1 image, shared-volume, restart-policy, in-use findings | `pft_rollbackgc.py` 203, 212-220 | log 01 342-345 (`findings=`) |
| 1 textfile metrics + one warning alert | `pft_rollbackgc.py` 311-355; `alerts/rollbackgc.rules.yml` 11-20 (`for: 6h`, `severity: warning`, digest) | log 01 359-366, 383, 544 |
| 2 retire dry-run default, exact-name rm only | `pft_rollbackgc.py` 460 (dry run), 481-483 (`argv = d + ["rm", c["name"]]`, forbidden flags asserted) | log 01 386-395 dry run, 404-417 `--apply` |
| 2 refuse running / referenced copies | `pft_rollbackgc.py` 437-445 (REFUSE reasons), 465-479 (re-read before rm) | log 01 407-409 (3 REFUSE referenced) |
| 2 assert live mounts, volumes, server_state unchanged | `pft_rollbackgc.py` 488-502 | log 01 414 `ASSERT ok`, 426-431 |
| 3 shellcheck + pytest fixtures | `tests/run-tests.sh`, `tests/test_rollbackgc.py` (31 tests, fake docker) | log 02 section 2 |
| 3 forbidden `rm -v` / volume removal / prune | `tests/test_rollbackgc.py` 399-420 | log 02 section 2 (PASSED lines) |
| 3 negative controls with exact reasons | `tests/test_rollbackgc.py` 277-334 | log 02 section 2 |
| 4 BEFORE/AFTER both hosts, AFTER check exit 0 | `drill/install-run.sh` | log 01 325-366 BEFORE, 426-445 AFTER; log 02 section 4 |
| 4 live node full, identical volumes | | log 01 431, 450; log 02 section 4 |
| 4 integrity rebaseline | | log 01 480-498 |
| 4 alert loaded and inactive | | log 01 544; log 02 section 4 |
| 4 zero notifications | | log 01 765; log 02 section 4 (anonymous re-read of the log-01 window) |
| 5 pinned commit + fresh clone | `drill/fresh-clone.sh` | log 02 |

# Vanished-container race fix (task_a8c87cd5687f32bd59ad8479d2ee1b1c)

Code and runners at d0a188b72edbbf9365362ddd046b6b6a16a1ebdf (base 3c4d24f0d7df080b94084fe848016d7c6dded87e).

- `logs/task_a8c8-01-redgreen.log`: `drill/redgreen.sh` (2026-12-18T21:29Z..21:34:58Z), RESULT fails=0. Red = HEAD
  tests on the base code: 11 failures (tests + subtests), all in `TestVanishedRace`; the fail-closed controls pass
  on base too. dockerd red: 3 failed. Green: full rollbackgc suite (shellcheck, ruff, pytest 43 passed, promtool)
  and dockerd 107 passed, 0 failed.
- `logs/task_a8c8-02-race-drill.log`: `drill/race-run.sh` on the validator and the sentry
  (2026-12-18T21:35:10Z..22:11:07Z), 36 CHECK ok, 0 CHECK FAIL, RESULT fails=0. OLD (installed base code) 36/40 and
  22/40 collects failed under churn; pft-fleet installed HEAD on both hosts (pft-integrity accepted); NEW 0/40 failed
  on both hosts (33 and 29 collects saw vanished containers); the next timer collects and the validator's pull
  succeeded; no rollbackgc alert, 0 messages on the operator topics, `[DRILL]` message read back from a throwaway topic.
  One redaction in the published copy: line 340, the sentry's `ExecMainExitTimestamp` was printed in the host's local
  time zone and is replaced by `<redacted: sentry local-time stamp>`. Nothing else differs from the raw log.
