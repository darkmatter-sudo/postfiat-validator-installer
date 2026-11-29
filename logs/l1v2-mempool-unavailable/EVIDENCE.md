# postfiatl1v2 #340: mempool `pending_count` fails closed, raw log and evidence map

- Issue: https://github.com/postfiatorg/postfiatl1v2/issues/340
- PR: https://github.com/postfiatorg/postfiatl1v2/pull/341, head `1609fc567dccfc5cfbe720c89a1d2094e84857d5`, base main `f6fd31608933bd58c95a4b2d659e0c48d71531ca`
- Changed files: `scripts/testnet-monitor-snapshot` (+6/-6) and `python/tests/test_monitor_snapshot.py` (+77/-0)

| File | What it is |
|---|---|
| 01-fresh-clone.log | anonymous fresh clone of the PR branch, recorded by `fresh-clone.sh`, unedited (2026-11-29 21:15:17Z-21:15:46Z UTC) |
| fresh-clone.sh | the recorder that produced 01 (prints each command, then `# exit=`) |
| repro.py | the stdlib-only reproduction quoted in #340; the recorder runs it on the RED and GREEN trees |

Everything after log L27 ran with networking disabled (`unshare -rn`, shown as `[offline]`; L28-L36 is the connection
attempt failing). Python 3.10.12, pytest 9.1.1, ruff 0.17.1. No Post Fiat node was touched.

## Requirement -> evidence

| Card requirement | Code at PR head | 01-fresh-clone.log |
|---|---|---|
| Issue with minimal reproduction: `mempool {}` / `pending_count null` -> `ok` | - | #340 body; same repro on the base tree L282-L288 (`status=ok` for `{}`, `None`, `True`, `-1`) |
| Fresh clone, HEAD equals the PR head | - | L2, L8 `match=yes`; L386 HEAD unchanged and tree clean after all runs |
| One commit on the pinned base | - | L9-L13 (base is an ancestor; parent = `f6fd3160`) |
| Base-to-head diff is the two named files only | - | L14-L26: stat 2 files 83+/6-, numstat 77/0 and 6/6, name-only 2 paths |
| Every endpoint needs a non-bool int `pending_count >= 0`, else critical `mempool_pending_unavailable`, thresholds skipped | [L603-L611](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/scripts/testnet-monitor-snapshot#L603-L611) | GREEN repro L366-L372 |
| Valid readings keep the warn/critical thresholds | [L612-L615](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/scripts/testnet-monitor-snapshot#L612-L615) | - |
| Tests: invalid values (`{}`, None, True, False, -1, "3", 3.0) | [L358-L369](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/python/tests/test_monitor_snapshot.py#L358-L369) | RED L166-L256 FAIL x7; GREEN L298 ok |
| Tests: missing / non-object `mempool` section | [L371-L375](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/python/tests/test_monitor_snapshot.py#L371-L375) | RED L75-L116 ERROR x3 (AttributeError), L257 FAIL; GREEN L299 ok |
| Tests: mixed endpoints, thresholds skipped when any reading is invalid | [L377-L385](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/python/tests/test_monitor_snapshot.py#L377-L385) | RED L117-L165 FAIL x4; GREEN L297 ok |
| Tests: boundaries + unchanged behavior for valid readings (0/100 ok, 101/1000 warn, 1001 critical) | [L387-L408](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/python/tests/test_monitor_snapshot.py#L387-L408) | RED L66 ok (passes before the fix, on purpose); GREEN L296 ok |
| Test helpers | [L333-L356](https://github.com/postfiatorg/postfiatl1v2/blob/1609fc567dccfc5cfbe720c89a1d2094e84857d5/python/tests/test_monitor_snapshot.py#L333-L356) | - |
| RED tree derivation: base + only the test change | - | L43-L59: worktree at base (L48-L50), only the test file differs (L51-L57), script blob == base blob (L58), test blob == head blob (L59) |
| RED: named failures, all 11 existing tests pass | - | L60-L273: existing tests ok at L61-L65, L67 (`test_nonfinite_...`), L68-L72; FAIL/ERROR lines L75-L257; L270-L272 `Ran 15 tests`, `FAILED (failures=12, errors=3)`, exit 1 |
| GREEN at PR head | - | L290-L311: 15 tests ok (L291-L305), `Ran 15 tests` `OK` (L308-L310), exit 0 |
| Unchanged fixture-driven report test | not modified (numstat L20 shows 0 deletions in the test file) | base tree L274-L281 `OK`; head L312-L319 `OK` |
| CI runner (pytest, as in `product-security-ci.yml`) | - | L320-L365: `15 passed, 50 subtests passed` (L364), exit 0 |
| py_compile | - | L374-L375 exit 0 |
| ruff / pyflakes | - | L376-L381: ruff `--select E4,E7,E9,F` (pyflakes rules) `All checks passed!`; L382-L385 pyflakes itself is not installed on this host (`No module named pyflakes`, exit 1) |
| PR body: `Fixes #340`, exact test counts, AI-agent disclosure | - | PR #341 description (first line, "Verification" block, last paragraph) |

The FAIL/ERROR lines and `FAILED (failures=12, errors=3)` are the RED run against the unfixed script, on purpose:
12 failing subtests plus 3 `AttributeError` errors from the base code calling `.get` on a non-object `mempool`.
Maintainer merge is not a criterion.
