# Review of postfiatl1v2 PR #826: fee quotes past committed entries that are still listed

Independent Linux review of [postfiatorg/postfiatl1v2#826](https://github.com/postfiatorg/postfiatl1v2/pull/826)
("Keep escrow, NFT, offer and asset quotes working past committed entries", bradsbots, fixes #825), prepared by an
AI coding agent operated by darkmatter-sudo. The review posted on the PR is a COMMENT review and quotes the same
numbers as `logs/01-recorded-run.log`.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `976fd84125543f303c5a42fc746fb287dc47bae7` |
| PR base (= merge base with main) | `276b64cbdb77b1e8acfc6445669561dc461f0d20` |
| main used for the merge tests (has #811) | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |
| sibling PR #823 head | `ca1c408cf79106b59f341ed19a4559a50445955a` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (`--rm`, memory-capped, builds and tests with
`--network none --offline`). No running node, key, wallet or RPC is used; the live node containers are only read
with `docker inspect` before and after.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner (steps 1-5, 4b, 7): pins and merges, builds, the 13 new tests at head/red/merge/m823, 12 mutants, probe T-M4, file:line cites, live-node check. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`. |
| `mutants.py` | The 12 `quote_checkpoint` mutants M1-M12 (old text must occur exactly once at head). |
| `probe_m4_test.rs` | A review-only test (never pushed upstream) that separates head from M4. |
| `suite-run.sh` | Full `postfiat-node` lib suite (default features) at head and at main + head, in chunks of 50 with a fresh process each. |
| `suite-partial.sh` | Read-only summary of a `suite-run.sh` step 3 that was stopped before the end. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of the bundle, rerun of `review-run.sh`. |
| `logs/01-recorded-run.log` | The recorded run (`STEPS="1 2 3 4 5 7"`, all steps incl. 4b). Called RUN below. |
| `logs/02-suite-run.log` | `suite-run.sh` steps 1-3 on the second box, stopped at the review time budget. |
| `logs/03-suite-partial.log` | `suite-partial.sh` over that stopped run (per-chunk summary lines, failure sets). Called SUITE below. |
| `logs/suite-chunks/` | Raw libtest output of every suite chunk that ended nonzero or was running when the run was stopped. |
| `logs/04-fresh-clone.log` | Anonymous fresh clone of the evidence commit and rerun (added in the commit after it). |
| `SHA256SUMS` | SHA-256 of every file above except itself and `logs/04-fresh-clone.log`. |

## Run it

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer && cd postfiat-validator-installer
git clone https://github.com/postfiatorg/postfiatl1v2 ~/l1v2
STEPS="1 5" bash reviews/pr826-quote-retry/review-run.sh ~/l1v2 ~/pr826-scratch   # pins, scope, merges, cites (minutes)
bash reviews/pr826-quote-retry/review-run.sh ~/l1v2 ~/pr826-full                   # all steps (about 4.5 h on 4 cores)
```

Needs `git`, `docker`, `python3` and the `rust:1.95.0-bookworm` image present locally (the script never pulls it).

## Result

- **Merges.** PR #826 merges onto main `81ce9a9f` with no conflict (RUN L65-66), and onto main + #823 with no
  conflict (RUN L78-79, L91-92). Conflict hunks: none in either merge; `lifecycle_queries.rs` auto-merges and
  the three other PR files are the head blobs (RUN L93-102). The merge commit changes exactly the PR's four files
  relative to main (RUN L103). In main + #823 + #826 both retries are kept: `transfer_fee_quote` (#823) and
  `quote_checkpoint` (#826) each have their own three-code trigger list (RUN L104-109).
- **Red/green.** The 13 new tests pass at head (RUN L127-141; the 7 always-compiled payment tests also with default
  features, L144-152), fail 13/13 on the red tree = base + only the PR's two test files and the three-line
  `lib_tests.rs` registration (RUN L161-221), and pass after the merge onto main (RUN L226-240) and onto
  main + #823 (13 + #823's 7, RUN L241-263).
- **Mutants.** 12 mutants of `quote_checkpoint`, run one at a time on head against the 13 new tests: 10 predicted
  kills, all killed; 2 predicted survivors, both survived (RUN L704-707). M4 is then killed by the review probe
  T-M4 (step 4b). Table below.
- **Review point (probe T-M4).** A committed everyday payment that is still listed after a committed key replacement
  of the same sender is re-checked as `sender_mismatch`, which is not one of the three retry codes. Head then
  returns the stale error (escrow quote `Err ... sender_mismatch`), while after cleanup the same quote is
  `Ok minimum_fee=50` (RUN L715-718). This is the #825 symptom through a fourth code. With M4 (retry on every
  code) the same quote is `Ok minimum_fee=50` (RUN L729-737).
- **Full suite (partial).** Head 1066 of 1262 listed tests have a result (1005 ok, 1 FAILED, 60 ignored);
  main + head 848 of 1348 (822 ok, 1 FAILED, 25 ignored). The one failure is the same test in both trees,
  `block_ledger_work::block_work_is_constant_as_the_ledger_grows`, from Docker's 64 MiB `/dev/shm`
  (`StorageFull`, `logs/suite-chunks/full-head_chunk-007.log` L73-74); it is not in a PR file. All 7
  always-compiled PR tests are ok in both trees. See Deviations.

## Retry edits only a private copy, and how its triggers compare

`LQ` = `crates/node/src/lifecycle_queries.rs`. Every line below is checked by RUN step 5 (`git show <pin>:LQ`,
fixed-string match on that line; RUN L739-758, 17 cites + the caller count).

| Line @head `976fd841` | What |
| --- | --- |
| `LQ:3743` | `fn quote_checkpoint(ledger: &LedgerState, mempool: &AdmissionSnapshot, ...)`: both by shared reference, no `&mut` |
| `LQ:3756` | retry triggers: only `"bad_sequence" \| "bad_key_epoch" \| "fee_too_low"`; any other code returns the first error |
| `LQ:3769` | `let mut pending = (*mempool.state).clone();` the only mutable state; every `retain` runs on this copy |
| `LQ:3784` | root-authority asset entries dropped only at or below `root_sequence()` |
| `LQ:3785` | `keep(&tx.source, used, !tx.operation.is_key_edit())`: key edits are not counted for the source |
| `LQ:3787` | `if pending.len() == mempool.len() {` nothing dropped -> the first error is returned unchanged |
| `LQ:3790` | `pending_checkpoint(ledger, &pending, execution, stage)` runs on the copy |
| `LQ:3571, 3854, 4011, 4194` | the four callers subtract `committed_for_source` from `mempool.count(&options.source)` |

M6 checks the same claim from the other side: a mutant that prunes the real mempool inside `escrow_fee_quote`
is killed by 10 of the 13 tests (RUN L485-495).

| Tree | Line | Triggers | Lists filtered |
| --- | --- | --- | --- |
| main `81ce9a9f` (#811) `transfer_fee_quote` | `LQ:3171` | `bad_sequence` only | `pending`, `pending_payment_v2` |
| #823 head `ca1c408c` `transfer_fee_quote` | `LQ:3175` | `bad_sequence`, `bad_key_epoch`, `fee_too_low` | `pending`, `pending_payment_v2`, root-authority asset entries (`LQ:3204`) |
| #826 head `quote_checkpoint` | `LQ:3756` | same three as #823 | same three lists (`LQ:3769-3786`) |
| main + #823 + #826 | RUN L104-108 | two copies of the same three-code rule (`transfer_fee_quote` L3175, `quote_checkpoint` L3776) | |

## Mutants (all on head, line numbers at head)

| ID | Line(s) | Change | Expected | Result (RUN) |
| --- | --- | --- | --- | --- |
| M1 | 3756 | trigger `bad_sequence` removed | kill | KILLED by 7 payment tests, L314-321 |
| M2 | 3756 | trigger `bad_key_epoch` removed | kill | KILLED by 5 root-control tests, L356-361 |
| M3 | 3756 | trigger `fee_too_low` removed | kill | KILLED by `a_committed_prepaid_key_replacement_still_listed_does_not_block_escrow_quotes`, L384-385 |
| M4 | 3754-3759 | retry on every error code | survive | SURVIVED the 13 tests (L391-405); killed by probe T-M4 (L729-737: quote `Ok`, probe test FAILED) |
| M5 | 3774-3777 | committed `payment_v2` entries kept in the copy | kill | KILLED by `escrow_fee_quote_works_while_a_committed_memo_payment_is_still_listed`, L430-431 |
| M6 | 3800-3801 | `escrow_fee_quote` prunes the REAL mempool first | kill | KILLED by 10 tests, L485-495 |
| M7 | 3764 | dropped entries of every sender subtracted from the quoted sender | kill | KILLED by 8 tests, L532-540 |
| M8 | 3785 | committed key edits also subtracted | kill | KILLED by 2 tests, L567-569 |
| M9 | 3761 | payment used only below the account sequence (`<=` -> `<`) | kill | KILLED by 8 tests, L608-616 |
| M10 | 3784 | root control used only below the root sequence (`<=` -> `<`) | kill | KILLED by 6 tests, L653-659 |
| M11 | 3784 | `root_sequence()+1` dropped too | kill | KILLED by `a_root_control_for_another_epoch_behind_a_committed_appointment_still_fails_the_escrow_quote`, L682-683 |
| M12 | 3787-3789 | no early return when nothing was dropped | survive | SURVIVED (L689-703). Equivalent in result: the retry then runs `pending_checkpoint` on an identical copy and returns the same first error; only extra work |

Each mutant's exact diff is printed before its build (`MUTANT Mn -/+` lines). The card's coverage list maps to:
each retry trigger = M1/M2/M3, retry on every error = M4, skipped `payment_v2` removal = M5, real-mempool
mutation = M6.

## Clause-to-evidence table (task card, Steps 1-5 and Verification)

| Card clause | Evidence |
| --- | --- |
| 1. fresh-clone all three pins | RUN L8-14 (`ls-remote` of main, #823, #826 heads; trees at head and base; all pins present) |
| 1. PR changes exactly the stated four files | RUN L20-24 (numstat + CHECK) |
| 1. merge onto main alone | RUN L54-66: `rc=0 conflict_files=0` |
| 1. merge onto main together with #823 | RUN L67-92: #823 then #826, both `rc=0 conflict_files=0` |
| 1. record every conflict hunk | none: `conflict_files=0` in all three merges (RUN L65, L78, L91) |
| 2. throwaway pinned Rust containers, no postfiatd/keys/wallets | RUN L3-4 and L761-763 (only `docker inspect`, live container unchanged); image id at RUN L110-111 |
| 2. new tests at base (red) | RUN L161-221: 0 passed / 13 failed |
| 2. new tests at head (green) | RUN L127-141 (13/13), L144-152 (7/7 default features) |
| 2. new tests at merged main | RUN L226-240 (13/13); main + #823: L241-263 (20/20) |
| 2. full `crates/node` lib target at head and merge, counts | PARTIAL: SUITE head `tests_with_result=1066 of listed=1262 passed=1005 failed=1 ignored=60`, merge `848 of 1348 passed=822 failed=1 ignored=25`; failure set identical (see Deviations) |
| 3. >= 6 mutants: each trigger, every-error, `payment_v2`, real mempool | M1-M3, M4, M5, M6 (table above); RUN L704-707 |
| 3. each kill at log:line, survivors and equivalence | table above; M4 killed by probe, M12 equivalent |
| 4. retry edits only a private copy (file:line) | table "Retry edits only a private copy"; RUN step 5 |
| 4. compare triggers with `transfer_fee_quote` in #811 and #823 | trigger table above; RUN step 5 |
| 4. one AI-disclosed COMMENT review matching the runs | linked in the Task Node submission; numbers = this README |
| 5. runner, raw logs, mutant list, deviations, clause table | this folder |
| 5. anonymous fresh clone + passing rerun with key-file SHA-256 | `logs/04-fresh-clone.log` (`sha256sum -c SHA256SUMS`, rerun `RESULT fails=0`) |

## Deviations

- **Full suite stopped at the review time budget.** The full `postfiat-node` lib suite (default features) ran at
  head and at main + head on the second box from 00:11Z and was stopped at 05:30Z (operator rule: at most ~6 h of
  test running per PR review). Head: 20 of 26 chunks finished, 1066 of 1262 tests with a result; main + head:
  15 of 27 chunks, 848 of 1348. Chunk 006 (head) and chunk 007 (main + head) ended with rc=137 (SIGKILL, below
  the 7200 s chunk timeout; for main + head chunk 007 the kernel logged a cgroup OOM kill of the 2500 MiB test
  container) while running the known heavy
  `asset_orchard_sound_circuits_cutover_tests::builders_batch_wrappers_and_real_proof_differential_switch_at_cutover_height`
  (raw logs in `logs/suite-chunks/`); that test has no result in either tree. The counts above are what was
  measured; the remaining chunks were not run, and tests of a chunk that was running at the stop are listed as
  `NO_RESULT_IN_STARTED_CHUNK` in SUITE.
- **Debug profile without debuginfo** (`CARGO_PROFILE_DEV_DEBUG=0`): with debuginfo the `postfiat-node` lib test
  crate was OOM-killed at a 4.5 GB cap on this host. It changes no code or test.
- **"Base" red run = base + the PR's test files.** The new tests do not exist at base, so the red tree is base plus
  only the two new test files and the three-line registration (`lifecycle_queries.rs` identical to base, RUN L154-158).
- **M5 description line numbers.** `mutants.py` describes M5 as L3775-3778; the `retain` block is L3774-3777 at head.
  Only the description text is off; the applied old text is matched exactly once (RUN L406-411).
- **Fresh-clone rerun scope.** `logs/04-fresh-clone.log` reruns `STEPS="1 5"` (pins, four-file scope, all merges and
  conflict checks, dependency fetch, every file:line cite) from the anonymous clone, not the 4.5 h build/test/mutant
  steps, to keep the task within its time slot. The build steps are in RUN.
- `probe_m4_test.rs` is a review-only test, appended to a scratch copy and never pushed upstream.
