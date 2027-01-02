# Review: postfiatl1v2 PR #971 — check the limits of a block when a transaction arrives

Independent Linux review of [postfiatorg/postfiatl1v2 PR #971](https://github.com/postfiatorg/postfiatl1v2/pull/971)
(goodalexander, `Check the limits of a block when a transaction arrives`, +2212 -61 in 9 files under `crates/node`).
The question: does validator mempool admission now enforce the real block limits, without changing which blocks are
valid?

Everything runs in throwaway `rust:1.95.0-bookworm` containers capped at `--memory 4500m` (no swap) and 3 CPUs,
offline (`--network none`) after one `cargo fetch --locked`. Only throwaway keys created by the tests are used; no
live node, validator key, config, wallet or RPC is touched.

Prepared with AI assistance (Claude, an AI coding agent operated by darkmatter-sudo).

## Pins and deviations

| item | value |
|---|---|
| reviewed head (card pin) | `f52f985e9e7ce1dddd76c88c0c73ded76e7e842a` |
| base (card pin, merge base) | `93e93e8dcc896b219899cafc9d7a90d84625f772` |
| diff | 9 files, +2212 -61 (`logs/00-pins.log` L31) |
| PR state when published | merged 2027-01-01T23:33:44Z as `817def4882bee8803e5d23c07a77225a20f99fdc`; the author rebased the PR before the merge to head `ddd8edbeea829f9f96fb75a2a2337de30500c30a` on `5ee379f4c6e08b5cb81715742e331cf52eac73ff` |
| rebased = pinned? | yes: stable `git patch-id` `8f923cc0668579e7145036242594f3d63c373897` for both (`logs/00-pins.log` L9-13) |
| toolchain | rustc 1.95.0 (59807616e 2026-04-14), cargo 1.95.0 (`logs/01-build.log` L37, L44) |

Deviations, up front:
- The PR was rebased and merged while this review ran. Everything below is measured on the card pin; the merged
  patch is byte-identical (same stable patch-id), so the results carry over. GitHub files a review on a merged PR at
  its last head, so the COMMENT review shows commit `ddd8edbe`; its text names the pin.
- Step 4 asks for "the named process-wide signature-count test". At the pin there is no process-wide signature
  counter: the counter the PR's test reads is `thread_local` (criterion 4 below). The test that reads it,
  `tests::fits_block::size_before_signature`, is the one measured.

## Files

| file | what |
|---|---|
| `pins.sh` | card pins vs live PR/main, one commit on the base, 9-file diffstat, rebase check by stable patch-id |
| `build.sh` | git-archive base and head, toolchain + `cargo fetch --locked`, rustfmt and clippy `-D warnings` at head (both feature sets), then the `postfiat-node` lib test binary (`--features new-devnet-accounts`) per pin; cgroup readback, binary SHA256 |
| `build-bin.sh` | the `postfiat-node` bin test binary per pin (holds `validator_loop::tests::session_share`) |
| `tests.sh` | every test of the 5 groups the PR touches, at base and head, from the copied binaries (workspace mounted read-only at `/src`); per-test new-green / kept-green / new-red / kept-red |
| `edge.sh`, `edge.patch` | review-only tests (never proposed to the PR) added to a copy of the head workspace: E1 bytes, E2 work, E3 peer relay before signature, E4 spending-limit unfit; each prints `EDGE <id> expected=... actual=...` |
| `flake.sh` | the signature-counting test alone vs beside its module at 3 and 8 test threads, N runs each |
| `fresh-clone.sh` | anonymous clone of this repo at a commit, `sha256sum -c`, anonymous postfiatl1v2 clone (pins, diff, every line in `cited-lines.tsv`), then re-runs `edge.sh` from the clone on a new head-only workspace and compares the EDGE lines with `logs/04-edge.log` (E1 `pad=` and the E3a transaction id masked: both depend on the throwaway keys each run generates); raw URLs 200 + byte-identical; review state |
| `cited-lines.tsv` | every pinned-head `path:line` cited below with the exact line text (checked by `fresh-clone.sh`) |
| `SHA256SUMS` | checksums of every other file in this folder |
| `logs/` | `00-pins.log`, `01-build.log`, `02-buildbin.log`, `03-tests.log` + `tests-runs/`, `04-edge.log` + `edge-runs/`, `05-flake.log` + `flake-runs/`, `06-fresh-clone.log` |

## Criterion 2: PR-body claims vs code (pinned head, `path:line`; every line is in `cited-lines.tsv`)

`M` = `crates/node/src/mempool_proposals.rs`, `V` = `crates/node/src/validator_loop.rs`.

| PR-body claim | code at the pin | verdict |
|---|---|---|
| 1. One check for every kind and every way in, calling the block's own functions for bytes, work and written length | `M:291` `fits_block` -> `M:303` `check_block_limits`: `dag::check_pre_execution_budget` + `dag::check_account_budget_with_external_work` (the block's budget functions), per-family compact cap, then `consensus_artifacts::written_batch_bytes` (`crates/node/src/consensus_artifacts.rs:2051`) against `MAX_VALIDATOR_LOOP_BLOCK_BYTES`. Called by every typed admission fn: transfer `M:396`, payment_v2 `M:540`, asset `M:670`, atomic swap `M:1038`, FastLane `M:1276`, escrow `M:1436`, NFT `M:1587`, offer `M:1692`. Wallet JSON path `M:142`->`M:153`; other validators: `V:1494` `admit_shared_entries` -> `V:1531`-`1532` same JSON submit fn; RPC submit served by the validator loop `V:3752`. Block selection uses the same `check_block_limits` (`M:5227`) and `fits_block` (`M:5240`) | holds (run: E1-E3, `fits_block::same_answer_as_the_block`) |
| 2. Cheap steps first; nothing unpacked and no signature checked before the size is known | Signature: verified by the executor only after `fits_block` (comment `M:442`-`444`; E3a shows 0 signature checks for an oversized entry). Unpacking: the JSON paths first cap the raw JSON length (`M:145`), then `serde_json::from_str` (`M:152`), then `fits_block`; the transfer path runs the structural `signed.validate()` (`M:389`, hex-shape caps only, `crates/types/src/transactions_mempool_receipts.rs:92`, `:111`) before `fits_block`; FastLane runs the form check first by design (`M:1249`) | signature part holds; "nothing is unpacked" holds for the block-limit measurement of an already-decoded entry, not for the JSON parse (which is bounded by the raw-length cap). NOTE, not a defect |
| 3. Waiting entries checked at the start; key and spending-limit changes re-checked after each block | start: `M:2800` `reconcile_terminal_mempool_entries` -> `M:2813` `retain_fitting_entries` (`M:341`, `fits_block` at `M:366`), called at `V:2417` (logs a warning, never blocks voting). After each block: `M:4290` `prune_unexecutable_mempool_entries` re-runs `fits_block` (`M:4340`) with prepaid eligibility (`is_key_edit` / `can_use_prepaid_edit`, `crates/types/src/transactions_mempool_receipts.rs:4601`, `:4609`), called at `V:1430`, `V:2693`, `V:3614` | holds (run: E4, `fits_block::old_list_is_cleaned`, `key_changes_keep_their_place`) |
| 4. Fits alone but not beside the FastPay work of the moment -> stays and waits | selection `M:5239`-`5252`: a single entry that fails `fits_block` alone is removed (`M:5245`); one that fits alone but not with the external (FastPay) work is kept. Over-budget combinations are retried on a smaller prefix without removing anything (`M:5255`-`5263`) | holds (run: `fastpay_account_epoch::waits_for_room`) |
| What stays: limits, order, fees, format, block validity | `git diff --stat BASE PIN -- . ':!crates/node'` is empty: no change in `crates/mempool_dag`, `crates/execution`, `crates/types`. `write_batch_file` (`consensus_artifacts.rs:2038`, `:2045`) now streams `to_writer_pretty` + newline instead of `to_string_pretty` + newline (the same serializer and formatter, so the same bytes; read, not run); the new `written_batch_bytes` (`:2051`) only measures | holds (no block-validity code in the diff) |

Review NOTE (no change asked): the preview selection (`M:4542` -> `M:4565`, `remove_selected=false`) also removes a
single entry that cannot fit an empty block (`M:5239`-`5245`). Such an entry can never be admitted, so this loses no
valid transaction; the loop at `M:4571` ends because every retry follows a removal (E2 forced-into-list line).

## Criterion 3: edge checks (`edge.sh` + `edge.patch`, `logs/04-edge.log`, RESULT fails=0 at L71)

`edge.patch` only adds review tests to two test files (L10-11); `edge.sh` builds them on a copy of the head workspace
and runs each alone. Every row is an `EDGE ... expected=... actual=...` line printed by the test itself.

| id | check | expected | actual | log |
|---|---|---|---|---|
| E1a | one asset transaction whose written form is exactly 3,000,000 bytes (the block limit) | not refused for size | refused for a later, unrelated field check (`external_lane_release_v1.submitter must be 40 lowercase hex characters`), 0 signature checks: the size gate let it through | L31-32, L58 |
| E1b | the same, 3,000,001 bytes | `exceeds_block_limits`, 0 signature checks | `exceeds_block_limits`, 0 signature checks | L33, L59 |
| E2 | account-work room: 257 / 258 / 259 (boundary 258 = the PR's `APPOINT_WORK`) | 257 refused, 258 and 259 admitted and carried by the next block | as expected; 257 forced into the list is not selected (batch ends `mempool has no pending transactions`, 0 left) | L36-42, L60-63 |
| E3a | oversized entry relayed by another validator (1,048,576 signature hex chars) through `admit_shared_entries` | `exceeds_block_limits`, 0 signature checks | refused=1, admitted=0, `exceeds_block_limits`, sig_checks=0 | L45, L64 |
| E3b | control: a valid entry through the same path | admitted, >= 1 signature check | admitted=1, sig_checks=1 (the counter sees this path) | L46, L65 |
| E4 | queued spending-limit edit 1000->500 admitted on the prepaid budget (room 1); limit unchanged -> prune keeps it; limit then drops to 400 -> the edit is no longer prepaid-eligible | admitted; prune 0; prune 1 and list empty | admitted; 0; 1, left=0 (removal logged with `exceeds_block_limits`) | L49-51, L66-69 |

Controls that the edge binaries link the head code (not a stale base library): the PR's own peer test passes in the
edge bin (L54) and refuses the PR's oversized peer entry (L55).

## Criterion 1: build and targeted base/head tests

Build (`logs/01-build.log`, RESULT fails=0 L112): container limits read back from the cgroup (L49-51), `cargo fmt --all
-- --check` passes at head (L75), `cargo clippy -p postfiat-node --lib --tests -- -D warnings` is clean with default
features (L79) and with `new-devnet-accounts` (L84); `postfiat-node` lib test binaries for head (L88-91) and base
(L94-97); head lists 15 `fits_block` tests, 11 runnable + 4 `#[ignore]`d (L103), base none (L105). Bin test binaries:
`logs/02-buildbin.log` (RESULT fails=0 L29).

Tests (`logs/03-tests.log`, RESULT fails=0 L104): every test of the 5 groups the PR touches, at base and head, with
`--test-threads 3`, one container at a time. new-green = absent at base, passes at head; kept-green = passes at both.

| group (file the PR changes) | base | head | classes | log |
|---|---|---|---|---|
| `tests::fits_block::` (new, `tests/fits_block.rs`) | 0 tests | 11 passed, 4 ignored | new-green 11 | L11-20 |
| `tests::fastpay_account_epoch::` | 41 passed, 2 ignored | 44 passed, 2 ignored | new-green 3, kept-green 41 | L34-46 |
| `tests::atomic_swap_consensus::` | 16 passed | 16 passed | kept-green 16 | L52-64 |
| `tests::genesis_external_lane_tests::` | 110 passed, 6 ignored | 110 passed, 6 ignored | kept-green 110 | L67-79 |
| `validator_loop::tests::session_share::` (bin) | 13 passed, 3 ignored | 14 passed, 3 ignored | new-green 1, kept-green 13 | L82-94 |
| total | | | kept-green 180, new-green 15, new-red 0, kept-red 0; 15 ignored at head | L99-101 |

The 11 new `fits_block` tests by name: `logs/03-tests.log` L21-31 (raw output `logs/tests-runs/runs/fits_block-head.txt`). The whole `postfiat-node` library (the PR body reports 1,493 passing) was not run: the card asks for the changed test files by name.
Found -> fixed in the harness (not the PR): an earlier tests run ran the copied test binaries without their source
tree, so `genesis_external_lane_tests::init_from_lane_genesis_file_matches_the_in_code_lane_genesis` (which reads
`crates/node/testdata` through `CARGO_MANIFEST_DIR`) failed at base and head alike. `tests.sh` now mounts each pin's
workspace read-only at `/src` (commit `62d52428e4f4d942a6e6af96ac360126b3af7c26`); the recorded run above is the
first complete run with that fix, and the test passes at both pins.

## Criterion 4: the signature-counting test, alone and in parallel (`flake.sh`, `logs/05-flake.log`)

The PR body: "One test counts signature checks for the whole process and can fail when it runs beside others. It
passes alone." At the pin the counter is not process-wide: `take_signature_verifications` reads a `thread_local`
(`crates/crypto_provider/src/lib.rs:637`, `:640`-`641`), and so does the executor-run counter the same test reads
(`crates/node/src/mempool_pending_view.rs:918`, `:940`). libtest runs each test on its own thread, so another test
cannot move these counts. The only PR test that reads them is `tests::fits_block::size_before_signature`
(`crates/node/src/tests/fits_block.rs:369`, reset `:392`, assertion `:398`), so that is the test measured.

| mode | command (head lib test binary, one container per run, `--cpus 3`) | runs | passed | runs where another test failed | log |
|---|---|---|---|---|---|
| alone | `--exact tests::fits_block::size_before_signature --test-threads 1` | 5 | 5 | 0 | L10-25, L62 |
| beside-3 | `tests::fits_block:: --test-threads 3` (the 11 runnable module tests) | 5 | 5 | 0 | L27-42, L63 |
| beside-8 | `tests::fits_block:: --test-threads 8` (more threads than CPUs) | 5 | 5 | 0 | L44-59, L64 |

RESULT fails=0 (L67). 15 of 15 passed; the failure described in the PR body did not reproduce. That matches the
thread-local counters; if the description refers to an earlier revision with a global counter, it can be dropped.
One transcript per run: `logs/flake-runs/runs/`, table `logs/flake-runs/results.tsv`.

## Criterion 5: the COMMENT review

One COMMENT review on PR #971 (AI-disclosed, results and exact commands), posted from darkmatter-sudo:
posted right after the bundle commit and linking it, so its URL is not in this file: it is in the Task Node
submission, and `logs/06-fresh-clone.log` (section D) fetches it anonymously and checks state COMMENTED, author
darkmatter-sudo and commit `ddd8edbe`. The review restates the results above and the commands of "Reproduce".

## Criterion 6: bundle, checksums, fresh clone

This folder, `SHA256SUMS` over every other file, and `logs/06-fresh-clone.log`: a fresh anonymous clone at the
bundle commit that checks the checksums, the pins and every cited head line, then re-runs the edge stage from the
clone on a new head-only workspace and requires the same EDGE lines as `logs/04-edge.log`, with the two key-dependent values masked. The transcript is committed
in the next commit (its parent is the bundle commit it checks, and it adds only that log).

## Criterion map

| # | acceptance criterion (card) | evidence |
|---|---|---|
| 1 | build head on Ubuntu 22.04 x86_64; 11 `fits_block` tests and the other changed test files at head and base, counts, new/red/green | `logs/01-build.log` L5 (host), L88-105; `logs/02-buildbin.log`; `logs/03-tests.log` L11-104: 11/11 `fits_block` new-green, 195 tests at head, 0 red |
| 2 | every PR-body claim vs pinned-head `file:line`, incl. base/head block-validity diff | table "Criterion 2" (74 lines in `cited-lines.tsv`, re-checked by `fresh-clone.sh`); `logs/00-pins.log` L31 diffstat |
| 3 | edge checks: byte and work boundaries, oversized peer relay before signature verify, spending-limit unfit; expected vs actual | table "Criterion 3"; `logs/04-edge.log` L31-71, RESULT fails=0 |
| 4 | signature-count test >= 5 times in parallel and alone | table "Criterion 4"; `logs/05-flake.log` L62-67 |
| 5 | one AI-disclosed COMMENT review with results and exact commands | "Criterion 5" |
| 6 | logs, scripts, README map, SHA256SUMS, fresh anonymous clone re-running the edge checks | this folder; `SHA256SUMS`; `logs/06-fresh-clone.log` |

## Reproduce

```
git clone https://github.com/postfiatorg/postfiatl1v2.git l1
bash pins.sh l1
bash build.sh l1 <scratch> <out>            # ~60 min incl. clippy, CARGO_BUILD_JOBS=1 on 3 CPUs
bash build-bin.sh <scratch> <out>
bash tests.sh <out>/bin <tests-out> <scratch> 3
bash edge.sh <scratch> <edge-out>
bash flake.sh <out>/bin <flake-out> 5
bash fresh-clone.sh <bundle commit> [<review id>]
```
Each script prints its usage and requirements in its header; all are shellcheck-clean. Each log header carries the
first 16 hex digits of the SHA256 of the script that wrote it, and they match the files in this folder:
`build.sh=bbfcc8045af5b2b3`, `build-bin.sh=c5b0c823e9c1b708`, `tests.sh=9b834e2653577903`, `edge.sh=94a925998d79993e`, `edge.patch=a78d372ecf51852b`, `flake.sh=e5b74aa40cadfcdb`. `logs/00-pins.log` L1 names the commit `pins.sh` was run from.

