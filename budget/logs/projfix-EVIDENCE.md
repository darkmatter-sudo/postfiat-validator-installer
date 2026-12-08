# pft-budget projection fix (PROJ_MIN_RUNS=10 + Theil-Sen): clause -> evidence

Base `6f521f06947ff320156f9499a7af2eb2a9b5b68e`, fix (pinned) `3b67f7d28a700829cfb2f9884de4c8fef9361330`.
Recorder commits after the fix touch only `budget/drill/` and `budget/logs/`. Line numbers are of the files in this folder.

| clause | evidence |
|---|---|
| reproduce the 4-run failure on the pinned base | 16 L41-44 (base: validator 4 runs proj30 2376 MiB FAIL, plan 7985954816 B = 7.4 GiB; sentry 6 runs 859 MiB FAIL); live: 17 L50-57 (both hosts FAIL), L61-68 (Prometheus verdict 2, projection series, ALERTS firing) |
| RED regression + 12-run growing + flat-with-outlier fixtures | tests in `budget/tests/test_budget.py`; real records in `budget/tests/fixtures/` (sha256 16 L17-18, 19 L16-17); RED on base: 16 L98-100 (exactly the 6 new tests fail, 66 pass) |
| PROJ_MIN_RUNS=10 + insufficient-history reason + plan-sizing gate | `budget.py` @3b67f7d L49, L101, L553, L579-581, L593-601; 16 L58-61 (HEAD: no projection, reason, plan 1024 MiB) |
| non-negative Theil-Sen instead of OLS | `budget.py` @3b67f7d L495-513 (fit, theil_sen_level), L555-556 (clamp >= 0); tests 16 L179-186 |
| README without changing contracts | README diff in the submission; metric names, report columns, exit codes, conf keys unchanged (new key only) |
| base-RED / fix-GREEN pytest, ruff, shellcheck | 16 L98-100 RED, L176-186 GREEN (72 passed), L194 ruff, L199 shellcheck |
| install.sh on both hosts | 17 L97/L109 (install, then stopped at its own grader L119-131: pft-integrity items print as `[WARN] item`, regex was `^WARN`; fixed 34335684f95534ebfade67072e7f1ae4fbbd166b); 18 L92/L104 (re-run of install.sh on both hosts), L106-113 (installed budget.py b498dfca... = pin) |
| pft-integrity rebaseline | 17 L130 and 18 L114-133 (4 changed items per host, all pft-budget mtime-only), 18 L194-197 PASS |
| before/after reports | before 17 L49-57; after 18 L147-155 (WARN, proj30/proj90 null, insufficient-history reason, 0 FAIL on both hosts) |
| Prometheus: no FAIL, alert inactive | 18 L157-160 (verdict 1 both hosts), L171-179 (no projection series, PFTBudgetCapReached series 0), L187-190 rulecheck |
| no postfiatd restart / no node config change | 17 L32-33 = 18 L31-32 = 18 L214-217 (container id, StartedAt, RestartCount unchanged); integrity items 18 L115-124 are pft-budget only |
| fresh anonymous clone at the pin, tests, budget.py sha256 | 19 L5-9, L13 (b498dfca...), L21-26, L37-49 (72 passed), L75-76 |

Run 18 L257-259: one operator topic got `[RESOLVED] PFTBudgetCapReached` (sentry) at 09:06:10Z, the Alertmanager group
flush after the run expired its rollout silences. Self-caused by the fix resolving the alert; no other message.
