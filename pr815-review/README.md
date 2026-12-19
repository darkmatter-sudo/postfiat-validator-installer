# PR #815 review: a later block carries a FastPay step a certified block left out

Independent Linux review of [postfiatorg/postfiatl1v2 PR #815](https://github.com/postfiatorg/postfiatl1v2/pull/815)
by DRavlic, "Let a later block carry a FastPay step that a certified block left out". AI-disclosed: written and run by an
AI agent (Claude) operating this account.

- head `a74a33d32c7d6a79690d91a2fd215bc37bb442dd`, merge base `fbc39a3cdec6399b097ab17874debcaf1df3f4fb`, main `276b64cbdb77b1e8acfc6445669561dc461f0d20` (card pins)
- Rust in `rust:1.95.0-bookworm` containers: `--network none --offline` for every build and test, 2 CPUs, 5.5 GB; only `cargo fetch --locked` (step 1) uses the network
- the given postfiatl1v2 clone is never modified: the runner makes its own clone in a scratch dir; the scratch tree is reverted in step 6; live node containers are only read, no validator keys are used
- GitHub review: https://github.com/postfiatorg/postfiatl1v2/pull/815#pullrequestreview-6424808028 (COMMENT, posted 2026-12-19T16:17:31Z on head `a74a33d3`; `logs/02-review-post.log`)

## Files

| file | what |
|---|---|
| `review-run.sh` | the whole review, steps 1-6; prints `CHECK ok/FAIL` lines and ends `RESULT fails=N` (N = failed CHECK lines, not failing tests; the red tree's expected failures are asserted by exact match) |
| `red-port.py` | builds the red tree: base + the head copies of both test files, minus `carried_over_locks()` and the 3 tests that call the PR's new `crate::carried_over_fastpay_effects`; prints every removed line |
| `scratch.patch` | review-only edge tests e1-e7, diagnostics d1-d2 (print fence-status reads only) and one `#[cfg(test)]` journal reader; applied only in the scratch tree, never pushed upstream |
| `diag-d1d2.sh` | diagnostics d1/d2 only, at the merge base (red tree + `scratch.patch`) and at the head (+ `scratch.patch`), e1-e7 dropped on both so the same test code compiles at base; asserts the fence-status read is not-anchored while the anchor index is `Some(2)` one block after anchoring, and that all 6 READ lines match base vs head (digests masked); added after the submission in answer to verification |
| `fresh-clone.sh` | anonymous clone at a pinned commit, `sha256sum -c`, rerun of `review-run.sh` from the clone, raw-URL check of every file |
| `logs/00-main-moved.log` | upstream main moved after the card was written (`276b64cb` -> `73e34beb`, #831): file list and overlap with the PR's files (0) |
| `logs/01-review-run.log` | recorded run 01 (from a `git archive` of commit `9ebeb7b24a89c9525adf5395efde18f62861e7cf`; the runner files are unchanged since) |
| `logs/02-review-post.log` | posting of the GitHub review, #816 heads-up merge check, anonymous API read-back (HTTP status line + numbered body) |
| `logs/03-fresh-clone.log` | fresh public clone of the pinned commit, rerun to `RERUN RESULT fails=0` and `CLONE_RESULT fails=0` (committed after the pin, so it is not in `SHA256SUMS`) |
| `logs/04-diag-d1d2.log` | recorded run of `diag-d1d2.sh` (from a `git archive` of the commit that added it), base and head, `RESULT fails=0` |
| `SHA256SUMS` | checksums of every other file in this folder at the pinned commit |

Reproduce: `bash pr815-review/review-run.sh <postfiatl1v2 clone> <new empty dir>` (run 01 took about 2 hours with 2 CPUs per container).
Card paths `tests/fastpay_fence_status_tests.rs` and `tests/fastpay_payment_safety.rs` are the lib unit-test modules in
`crates/node/src/tests/`; `cargo test -p postfiat-node --lib -- tests::fastpay_payment_safety::` runs both, because
`fastpay_fence_status_tests.rs` is `include!`d into `fastpay_payment_safety.rs`. `COUNT` lines split the counts per file.

## Claim table (card step / clause -> log:line)

Line numbers are in `logs/01-review-run.log` unless another file is named.

| card step / clause | evidence |
|---|---|
| 1. pins, Linux, no live validator or keys | L6-L9 (pins present, base = merge-base), L29 (image local, never pulled), L4-L5 (live containers before), L355-L357 (unchanged after) |
| 1. base counts, both files | L51 `RUN base passed=32 failed=0 ignored=1`, L52-L53 per-file COUNT, L54 CHECK |
| 1. head counts, both files | L58 `RUN head passed=40 failed=0 ignored=1`, L59-L60 per-file COUNT, L61 CHECK |
| 1. red: only the new tests ported to base | L65 onward: 108 removed lines printed verbatim, L174 red tree = base + head test files minus 4 fns that need the PR's code |
| 1. headline fails at base for the stated reason | L178-L180 `RUN red passed=32 failed=5 ignored=1`, L212 exact failing set (5 carried-over tests), L213-L216 panic at `fastpay_fence_status_tests.rs:355`, "the next block must carry the step every signer took", `left: []`, L218 CHECK |
| 1. headline passes at head | L219 `REDGREEN ... red=FAILED head=ok`, L220 CHECK |
| 2. trial merge onto main, conflicts | L226 `conflicts: 0`, L227 clean merge commit `5e8d79a5` (never pushed) |
| 2. merged counts | L230 `RUN merged passed=40 failed=0 ignored=1`, L231-L232 per-file COUNT, L233 CHECK |
| 3. scratch tree | L236 scratch = head + `scratch.patch`, applies cleanly |
| 3. e1 expiry-window boundaries | EXPECT L258, ASSERT lines L259-L266, RESULT pass L267, CHECK L343 |
| 3. e2 input spent before the next proposal | EXPECT L268, RESULT pass L276, CHECK L344 |
| 3. e3 pruned fence retained only in the anchor index | EXPECT L277, RESULT pass L284, CHECK L345 (scope: see Notes 2) |
| 3. e4 two omitted steps on one input | EXPECT L285, RESULT pass L293, CHECK L346 |
| 3. e5 64-step fallback cap | EXPECT L294, RESULT pass L305, CHECK L347 |
| 3. e6 last free FastPay lock slot with an owned deposit | 5 cases: EXPECT/RESULT L306/L311, L312/L317, L318/L323, L324/L329, L330/L335, CHECK L348 (scope: see Notes 3) |
| 3. e7 restart with dropped caches | EXPECT L336, RESULT pass L342, CHECK L349 |
| 3. edge run totals | L350 `edge run: 9 passed (e1-e7 + diagnostics d1 d2) ... 0 failed` |
| 3. revert of the scratch tree | L352-L354 tree = head, clean |
| 4. one COMMENT review, not an approval | `logs/02-review-post.log` L3 (0 reviews before), L25 `rc=0`, L28 `HTTP/2 200`, L29 `state=COMMENTED commit_id=a74a33d3...` |
| 4. AI-agent disclosure by darkmatter-sudo in line 1 | `logs/02-review-post.log` L31 (body line 1) |
| 4. reproducible commands and results | `logs/02-review-post.log` L33-L37 (pins, container, command, counts, red/green), L38-L45 (edge results), L55 body identical to the file posted |
| 4. any defect as a minimal failing test | no defect found; the review's observations are labelled as questions / code reading (`logs/02-review-post.log` L47-L51) |
| 5. runner, raw redacted logs, scratch patch, claim table | this folder |
| 5. fresh public clone to fails=0, anonymous HTTP 200 | `logs/03-fresh-clone.log`: `RERUN RESULT fails=0` (the rerun's own RESULT), raw URL of every file 200 and identical, `CLONE_RESULT fails=0` |
| deviations / unexecuted checks | (1) `logs/02-review-post.log` L5: the local clone path is redacted to `<postfiatl1v2 clone>` (only change from the raw log). (2) Main moved to `73e34beb` after the card; the trial merge uses the card's main `276b64cb`; #831 touches none of the PR's files (`logs/00-main-moved.log`). (3) Edge tests check anchoring through the anchor index on every signer, not the fence-status read, because that read goes stale one block after anchoring at the merge base too (Notes 1). (4) e3 and e6 scope limits in Notes 2-3. Multi-process devnet runs were not done; only the lib unit tests above. |
| result | L359 `RESULT fails=0` |

## Findings and observations (no defect found)

From the posted review (`logs/02-review-post.log` L47-L51):

- e5: carried steps do not count toward a signer's 64-step unanchored window (`fastpay_recovery_node.rs:2547-2555`), so new steps are taken while 64 are carried, and a block fills up with carried steps only after its local ones. Under a sustained full local load, carried steps could wait until their order window closes. A liveness question only; no test here shows it.
- e6: with one free slot the carried step is withheld whether or not the batch has an owned deposit, as the doc comment says (`account_block_budget.rs:195-196`).
- Fallback loop in `offer_carried_over_effects` (`account_block_budget.rs:243-244`): with more than 64 carried steps and a failing whole offer, steps after the 64th are not tried in that block. Code reading only; they stay candidates for later blocks.
- Not caused by this PR: one block after anchoring, the fence-status read of an anchored step reports it as not anchored (diagnostics d1/d2; same at the merge base); open PR #816 addresses this. Trial-merging #816 (`747e5dab`) on top of main + this PR conflicts only in `crates/node/src/tests/fastpay_fence_status_tests.rs` (`logs/02-review-post.log` L19-L20).

## Notes

1. Fence-status staleness: with FastPay pruning on, the fence is retired at the next block, so `owned_fence_status` answers not-anchored while the anchor index still holds the effect. Diagnostics d1/d2 print it; the edge assertions use the anchor index on each signer.
2. e3: on this path the journal record is already gone after anchoring (`journal_has_record_after_anchor = false`), so the anchor-index guard is not exercised on its own; the test shows no carried step and no lock over a pruned-view ledger.
3. e6: pads an in-memory ledger and calls `block_effects` on validator-0 directly, because padding `ledger.json` is a no-op once transactional storage is active.
