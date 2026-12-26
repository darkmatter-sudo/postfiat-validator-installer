# Review of postfiatl1v2 PR #893: export receipts after the route moves on

Independent Linux review of [postfiatorg/postfiatl1v2#893](https://github.com/postfiatorg/postfiatl1v2/pull/893)
(kwandoletcher), prepared by an AI coding agent operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `b3a75913b5d400e30c7643b7aa563b0b709dfcd6` |
| PR base (= merge base) | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Later pushes to the PR are not reviewed here. Ethereum proof generation and rebuilding the V2 programs are out of
scope.

Everything runs in throwaway `rust:1.95.0-bookworm` containers (5500 MiB, 2 CPUs, as the calling user) with
`CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0 CARGO_BUILD_JOBS=1` and
`cargo test --locked`, in the debug profile the PR's own docs use for the receipt command
(`docs/navcoins/pftl-tools.md`). The PR's tests start local test networks on loopback inside the container. No
running node, real key, wallet or RPC is touched. The test chain the receipt test leaves behind holds throwaway
devnet keys; it stays in the scratch directory and is not published.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner. Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. |
| `inner.sh` | The in-container phases (PR tests at head, PR tests on base, edge rows, one mutant). |
| `mutants.py` | 11 named single-site mutants of `pfusdc_tier4.rs` and `execution_actions.rs`. Each edit must match exactly once. |
| `edge_pr893.rs` | Review-only edge rows, included at the end of a scratch copy of `pfusdc_tier4.rs` (never pushed upstream). They work on copies of the chain the PR's receipt test writes with `PFTL_EXPORT_V2_FIXTURE_DIR`. Every row prints the raw values it compares. |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks `SHA256SUMS`, clones postfiatl1v2 anonymously and runs the cloned `review-run.sh` end to end, then checks every raw URL of this folder. |
| `logs/` | Raw logs of the recorded run. |

## Run it

```sh
bash reviews/pr893-export-route-replay/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
bash reviews/pr893-export-route-replay/fresh-clone.sh <commit sha of this repo>
```

`FC_RUN=0 fresh-clone.sh <sha>` skips the full run and only checks `SHA256SUMS` and the raw URLs (used for the
evidence commit, whose full run is already in `logs/`).

Needs git, python3, curl, docker and the local image `rust:1.95.0-bookworm`, plus about 25 GB free under the
scratch directory.

## What the runner does

1. Pins head and base, checks the merge base and the 13 changed files.
2. At head: the PR's lib test `keeps_what_the_block_runs_up_to_the_named_transaction`, the PR's ignored
   export-receipt command (exactly as in `docs/navcoins/pftl-tools.md`, with `PFTL_EXPORT_V2_FIXTURE_DIR` set), and
   `pftl_uniswap_export_rotation_tests::`.
3. On a copy of base with the PR's test files applied (`pftl_uniswap_export_receipt_tests.rs`,
   `pftl_uniswap_export_rotation_tests.rs`, the one-line `tests.rs` include, and the
   `transparent_batch_through_tests` module of `execution_actions.rs`): the same lib test and receipt command.
4. The review-only edge rows at head.
5. The 11 mutants: each is applied to head, then the PR's lib test and the edge rows run, then the tree is restored.
6. Checks every file:line of the clause table below at the pinned head.

## Clause table (head `b3a75913`, `T4` = `crates/node/src/pfusdc_tier4.rs`, `EA` = `crates/node/src/execution_actions.rs`)

| Clause | Where | Covered by |
| --- | --- | --- |
| Stored route returned as is when it hashes to the receipt | `T4:407` | E0 (the stored route has moved on past both exports), M01 |
| Replay acts only on the export's block | `T4:420` | E0, E2, M02 |
| Candidate = export debit on the receipt's route with the receipt's packet | `T4:428-433` | E7, M03, M04 |
| Execute the block through the candidate's index | `T4:436-449`, `EA:512-540` | E7, E8, PR lib test, M10, M11 |
| Replayed route must hash to the receipt | `T4:450-455` | E3, E7, M05 |
| First matching candidate wins | `T4:456-458` | E7, M06 |
| Replay stops at the export's block | `T4:462` | E2 (later block missing: ok) |
| No candidate matched: "the archive replay does not reproduce the route state of the export receipt" | `T4:467-470` | E3 |
| Replay failed / export not in kept blocks: "the route has changed since the export and the archive replay failed (...)" | `T4:471-485` | E2 (archive entry at or below the export missing) |
| Missing archived payload: "block N batch payload is not archived" | `T4:376-392` | E2, M09 |
| Stored route = first route whose `export_packets` holds the packet | `T4:508-511` | E6 |
| Settled refusal: status other than `source_debited` | `T4:521-527` | E4 (minted / `destination_consumed`), E5 (`source_refunded`), M07 |
| Receipt must be on the stored route | `T4:528-542` | E6, M08 |

`review-run.sh` step 6 checks the key line of each row at the pinned head.

## Edge rows (`edge_pr893.rs`)

All rows run on copies of the chain the PR's receipt test leaves (two exports at consecutive heights; the second
shares its block with a rejected attempt at the same packet, as in the PR test).

| Row | What it varies | Expected (asserted) |
| --- | --- | --- |
| E0 | unchanged copy, both exports | packs; route hash = receipt hash; V2 guest accepts |
| E1 | position of each export debit among its block's asset transactions | printed (block boundary: first / middle) |
| E2 | archive entry dropped at export-1, at the export, at export+1 | below or at: "replay failed (block N batch payload is not archived)"; above: packs |
| E3 | last hex digit of the receipt's `state_after_hash` flipped | "does not reproduce the route state" |
| E4 / E5 | packet status set to `destination_consumed` (minted) / `source_refunded` | "the export is already settled: <status>" |
| E6 | a clone of the route under a new id, listed before / after the original | before: "finalized export-debit receipt is unavailable"; after: packs |
| E7 | each attempt at the packet in export 1's block, executed through its own index | prints both route hashes vs the receipt; only the accepted attempt (index 1) matches |
| E8 | `transparent_batch_through` with `last` = 0..n and past the end | keeps `min(last + 1, n)` asset transactions |

The receipt test makes new keys and a new genesis on every run, so the hashes differ between runs. Rows compare
values within one run.

## Results (recorded run 01, 2026-12-26T16:18:06Z to 18:19:34Z UTC)

`logs/01-recorded-run.log` is `fresh-clone.sh a78254310b0c2b11bca92d7d7c88aba1d879a5ee` with `KEEP_OUT`: an anonymous
clone of this folder at the freeze commit, a fresh anonymous postfiatl1v2 clone and the cloned `review-run.sh`, run on
Ubuntu 22.04 (4 CPUs, 7.8 GiB). It ends `FRESH CLONE a78254310b0c2b11bca92d7d7c88aba1d879a5ee fails=0` (cloned run:
77 CHECK ok, 0 FAIL). `logs/01-out/` holds the per-step logs it kept. Their `Running unittests` lines printed the
absolute scratch path; it is replaced by `<scratch>` (the same substitution `review-run.sh` applies to its stdout),
nothing else is changed.

| Step | Result |
| --- | --- |
| PR lib test at head | 1 passed; 0 failed; 0 ignored |
| PR ignored export-receipt command at head | 1 passed; 0 failed; 0 ignored (382.10 s; 13 blocks, exports at 11 and 12) |
| `pftl_uniswap_export_rotation_tests::` at head | 1 passed; 0 failed; 0 ignored (854.44 s) |
| PR tests on base | lib test does not build (E0425 `transparent_batch_through`); receipt test does not build (E0432 `pftl_uniswap_export_proof_input`) |
| Edge rows | 1 passed, 48 EDGE lines, rows E0-E8 |
| Mutants | 11 run: 2 killed by the PR lib test, 6 by the edge rows, 7 by either, 4 survived |

| Mutant | Killed by |
| --- | --- |
| M01 stored fast path inverted | edge E0 |
| M02 height filter `<` | survived |
| M03 route id clause dropped | survived |
| M04 packet clause dropped | survived |
| M05 hash compare dropped | edge E0 |
| M06 stop on non-match | edge E0 |
| M07 minted not refused | edge E4 |
| M08 receipt route unchecked | edge E6 |
| M09 missing interior archive tolerated | survived |
| M10 through one past | PR lib test, edge E7 |
| M11 no phase sort | PR lib test |

Survivors (reasoning from the code at head; the proposed tests were not run here):

- M02, M03, M04 should not change the result while the kept blocks include the export's height: the callback
  returns `Err` at the export's block, so later blocks never reach it (M02; it differs only if the export's block
  is missing and a later one is replayed), and a candidate is accepted only if the
  receipt's route hashes to the receipt after executing through it (`T4:450-455`), which an attempt on another route
  or with another packet cannot produce before the export itself (M03, M04). The two clauses at `T4:431-432` only
  save executions. A test can pin them if the filter moves into a small helper that returns the candidate indices of
  a batch (block with: another route + same packet, same route + other packet, the rejected attempt, the export).
- M09: no test reaches `fill_archived_payloads` with a missing interior payload. In the PR's fixture the route has
  moved past both exports, so every edge row with a dropped archive entry fails earlier in the replay (E2). Proposed
  test: a chain where the stored route still hashes to the receipt (fast path, `T4:407`), with at least one interior
  finality step, drop that step's archive entry and expect `block N batch payload is not archived`.
