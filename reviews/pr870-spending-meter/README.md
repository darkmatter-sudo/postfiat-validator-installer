# Review of postfiatl1v2 PR #870: does the Lean proof cover SpendingMeter::after_debit's spending cap

Independent Linux review of [postfiatorg/postfiatl1v2#870](https://github.com/postfiatorg/postfiatl1v2/pull/870)
(Lean/Aeneas proof of `SpendingMeter::after_debit`, kwandoletcher), prepared by an AI coding agent operated by
darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `4b16ccca2c505d55ed748ffac43178656f941197` |
| PR base (= merge base) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge test | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (4 GiB, as the calling user). No running node, key,
wallet or RPC is touched.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner (steps 1-4). Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. |
| `inner.sh` | The in-container phases (rustup, Lean/Aeneas install, lake cache/build, axioms, regenerate, mutants). |
| `review_mutants.py` | Runs the PR's `altered_copies.py` copies 0-10 one per process, plus 6 Rust mutants (M1-M6) and 2 Lean statement mutants (L1-L2); prints the theorem and file:line of each kill. Each edit must match exactly once. |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks `SHA256SUMS`, re-runs the cloned `review-run.sh` end to end and checks every raw URL. |
| `SHA256SUMS` | SHA-256 of every other file in this folder. |
| `logs/` | Raw logs of the recorded runs. |

## Run it

```sh
bash review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
```

Needs git, python3, curl, zstd, docker and the local image `rust:1.95.0-bookworm`, plus about 20 GB free under the
scratch directory (Mathlib cache). One run takes about 70 minutes on 4 CPUs.

## Recorded run

| Log | What | Result |
| --- | --- | --- |
| `logs/01-recorded-run.log` | `review-run.sh` from a `git archive` copy of commit `56af7774e1720001d06ff077c8b32182e72f50ec`, started 2026-12-23T19:52:43Z (header L1-6 has the bundle file hashes) | `RESULT fails=0` (L548), `exit=0` (L549), 75 `CHECK ok`, 0 `CHECK FAIL` |
| `logs/02-fresh-clone.log` | `fresh-clone.sh` at the commit that added this README (log added in the next commit, log only) | see that log's last line |

`RUN` below = `logs/01-recorded-run.log`.

## Theorems and axioms (both trees)

- `after_debit_exact`: statement printed at RUN L228-237 (`Exact.lean:21-30`); checked at RUN L250.
- `spending_limit_holds`: statement and its definitions printed at RUN L238-249 (`Limit.lean:62-70, 92-94`);
  checked at RUN L251.
- `#print axioms`, head: RUN L197-198 (lake output) and L203-204:
  `'postfiat_types.after_debit_exact' depends on axioms: [propext, Classical.choice, Quot.sound]`,
  `'postfiat_types.spending_limit_holds' depends on axioms: [propext, Classical.choice, Quot.sound]`.
- `#print axioms`, merge onto main: RUN L496-497 and L502-503, same output.

## Mutants (all on the head package)

Every mutant runs in its own copy of the package. A kill needs the expected theorem in a Lean error and a `KILL` line;
for most Rust mutants the PR's `altered_copies.py` also prints one input where the original and the mutant answer
differ.

| # | Change | Expected theorem | Kill line (RUN line) |
| --- | --- | --- | --- |
| copy 0 | unedited Rust, re-translated | none (all proofs pass) | passes (L290, L292) |
| copy 1 | window starts one block early | `after_debit_exact` | Exact.lean:33 (L295, L298) |
| copy 2 | an earlier window is accepted | `after_debit_exact` | Exact.lean:58 (L301, L304) |
| copy 3 | spending carries over into a new window | `after_debit_exact` | Exact.lean:70 (L307, L310) |
| copy 4 | spending in the same window is forgotten | `after_debit_exact` | Exact.lean:70 (L313, L316) |
| copy 5 | the total wraps instead of refusing | `after_debit_exact` | Exact.lean:70 (L319, L322) |
| copy 6 | one atom over the limit is accepted | `after_debit_exact` | Exact.lean:106 (L325, L328) |
| copy 7 | the limit applies to each debit, not the total | `after_debit_exact` | Exact.lean:88 (L331, L334) |
| copy 8 | a zero debit is refused over the limit | `after_debit_exact` | Exact.lean:88 (L337, L340) |
| copy 9 | the new total is not stored | `after_debit_exact` | Exact.lean:88 (L343, L346) |
| copy 10 | the new window is not stored | `after_debit_exact` | Exact.lean:88 (L349, L352) |
| M1 | [limit] `used > limit` -> `used >= limit` (reaching the limit exactly is refused) | `after_debit_exact` | Exact.lean:106 (L355, L358) |
| M2 | [limit] `used > limit` -> `prior > limit` (limit compared before adding the debit) | `after_debit_exact` | Exact.lean:88 (L361, L364) |
| M3 | [window] `.checked_sub(1)` -> `.saturating_sub(1).checked_add(0)` (height 0 read as block 1) | `after_debit_exact` | Exact.lean:33 (L367, L370) |
| M4 | [window] `checked_div(width)` -> `checked_div(if width == 0 { 1 } else { width })` | `after_debit_exact` | Exact.lean:46 (L373, L376) |
| M5 | [overflow] `checked_add(..).ok_or(..)?` -> `saturating_add` | `after_debit_exact` | Exact.lean:70 (L379, L382) |
| M6 | [zero-debit] `debit != 0` -> `debit > 1` (a debit of 1 over the limit passes) | `after_debit_exact` | Exact.lean:88 (L385, L388) |
| L1 | Lean statement: `spent w k ds ≤ L.val` -> `< L.val` | `spending_limit_holds` | Limit.lean:96 (L394, L397) |
| L2 | Lean definition: `spent` counts every debit, not only window `k` | `spent_inv` | Limit.lean:90 (L403, L406) |

The exact `-`/`+` text of M1-M6 and L1-L2 is printed at RUN L265-288. M4 has no differing-answer line (L374): the PR's
`altered_copies.py` printed none for it, so its kill rests on the Lean error and the `KILL` line (L373). RUN L407: the head tree is unchanged after all
mutants.

Every Rust mutant dies in `after_debit_exact`, so `spending_limit_holds` is exercised only by L1/L2, which strengthen
the statement. A failed proof of a stronger statement is not a proof that it is false.

## Model vs code (cited at the pinned head)

`RA` = `crates/execution/src/root_accounts.rs`, `EP` = `crates/execution/src/entrypoints.rs`. Every line below is
checked for the quoted text at RUN L527-546.

| # | Caller / source | Finding |
| --- | --- | --- |
| P | `crates/types/src/root_accounts.rs:116`, `:126` | the proved function and its limit check (RUN L527-528) |
| C1 | `EP:418-429` transfer | width = genesis `NonZeroU64` or 100; height None/0 -> first block of the meter's own window (L421, L425), so a heightless projection never reaches `bad_guard_height` (RUN L529-532) |
| C2 | `EP:2423` swap fee, stored at `EP:2457` | both legs are prepared from the pre-swap ledger; safe because the legs must have different owners (`crates/types/src/transactions_mempool_receipts.rs:5486`) (RUN L533-535) |
| C3/C4 | `crates/execution/src/fastswap_bridge.rs:800`, `crates/execution/src/owned_transfer.rs:1656` | pass `finalized_height`; `owned_transfer.rs:1559` uses `finalized_height + 1` as the first spend height. The theorem bounds windows of the height passed in, so on these paths the debit counts in the finalized height's window. Raised as a question in the review, not as a defect (RUN L536-538) |
| C4g | `owned_transfer.rs:1655` | a guarded source (root approval) is not metered (RUN L539) |
| C5 | `crates/node/src/execution_actions.rs:2023` governance fee | genesis width (RUN L541) |
| W0 | `crates/types/src/core_chain.rs:402`, `crates/execution/src/nft_escrow_asset_execution.rs:1058` | width 0 is unreachable from genesis; the theorem covers it anyway (RUN L540, L542) |
| G1 | `RA:104` (first appointment), `RA:273` (guard edit) | a limit change keeps window and used; a raise mid-window lets the window total reach the new limit, a cut leaves earlier debits standing. Already listed under "What is not proved" in the PR README (L40) (RUN L543-544) |
| N | all files calling `after_debit(` | 5 production call sites in 4 files, plus the type's own file and a test file (RUN L545-546) |

## Clause-to-evidence table (task card)

| Card clause | Evidence |
| --- | --- |
| 1. fresh clone of the three pins | `review-run.sh` clones into fresh scratch; RUN L2-4 (pins), L9-11 (head unchanged), L13 (API: open, unmerged), L14 (merge base = base) |
| 1. PR changes only the spending-meter folder | RUN L15-32 (18 `diff A` lines), L33-35 |
| 1. source.sha256 vs base Rust | RUN L41 |
| 1. conflict-free merge onto main, hash still matches | RUN L81, L82, L86, L87 |
| 2. checksum-verified pinned tooling | RUN L90-96 (Lean tarball and Aeneas digests), L108-109 |
| 2. lake output, head and merge | head RUN L188-205; merge RUN L487-504 |
| 2. quoted theorem statements | RUN L227-251 |
| 2. `#print axioms` both theorems | head RUN L197-198, L203-204; merge RUN L496-497, L502-503 |
| 2. regenerate with pinned Charon/Aeneas, byte identity | head RUN L206-226; merge RUN L505-524 (no diff, so no diff to record) |
| 3. altered_copies.py | RUN L290-352 (copy 0 passes; 1-10 killed in `after_debit_exact`) |
| 3. >= 5 limit/window/overflow/zero-debit mutants with kill lines | M1-M6 and L1-L2 in the mutant table, RUN L353-406 |
| 4. callers, limit and window sources, changing limits, height/width 0 | "Model vs code" table, RUN L527-546 |
| 4. one COMMENT review whose claims match the runs | URL in the task submission; HTTP 200 checked in `logs/02-fresh-clone.log` |
| 5. runner, raw logs, README, complete mutant list, deviations | this folder; `SHA256SUMS` |
| 5. anonymous fresh clone, key-file SHA-256, passing rerun | `logs/02-fresh-clone.log` |

## Deviations

- Lean 4.36.0 is installed from the release tarball whose SHA-256 equals the GitHub release asset digest (RUN L92),
  not through elan.
- `review_mutants.py` wraps the PR's `altered_copies.py` to run one copy per process and print the theorem and
  file:line of each kill.
- My first M4 (`.map(..).unwrap_or(0)`) made Aeneas emit no `FunsExternal_Template.lean`, so the translation failed,
  which is not a kill. It was replaced before the recorded run by the plain `if` above.
