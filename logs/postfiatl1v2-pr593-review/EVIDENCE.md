# postfiatl1v2 PR #593: redb lease before `.ordered-commit.lock`, tested on Linux

This is an independent Linux review of [postfiatorg/postfiatl1v2 PR #593](https://github.com/postfiatorg/postfiatl1v2/pull/593),
which makes keyed recovery and FastPay acquire the redb writer lease before `.ordered-commit.lock`. It was prepared by an AI
coding agent operated by darkmatter-sudo.

**The PR merged before this review started.** It was squash-merged as `baeb1379e70631f08530f9322f2ea7a9122b488a` on
2026-12-07T19:47:21Z. The run checks that the merged commit's added and removed lines are identical to the PR diff
(L62-L63), so the results apply to main.

- PR head: `4f9de0f4acc39784f562717fdc1374b74885a7f5`
- Base (merge-base with main): `7cccb4cc23ec222129bb63258c6141e85f767807`

Every number below comes from `01-review-run.log`. That file is one recorded run of `review-run.sh`, started
2026-12-07T21:37:16Z (L1) and ending with `fails=0` (L833). Builds, tests and devnet dirs all ran in throwaway
`rust:1.95.0-bookworm` containers; the tests and devnet dirs used `--network none`. Test keys, data dirs and target dirs
were deleted at the end. Nothing was forced: the base race results are recorded as observed, with no expected count.

## Files

| file | what |
|---|---|
| `review-run.sh` | the recorded runner: clone and pins, builds, RED/GREEN tests, race trials, lock audit, live guard |
| `race.sh` | runs inside a throwaway container: keyed-ledger devnet template, then concurrent/sequential/solo start trials |
| `lockaudit.py` | static lock-order scan of `crates/node` (every fn taking the redb lease/handle and/or `lock_ordered_commit`, with file:line) |
| `audit-verdicts.tsv` | hand verdicts for every head row the scan cannot classify as canonical, written before the run |
| `l1v2-cargo.sh` | cargo in a throwaway rust container (2 CPUs, 4 GiB) |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, offline re-derivation of the audit table, then a full rerun |
| `01-review-run.log` | the recorded run (redacted: home dir shown as `~`) |

## Card step 1: pins, builds, hashes, live containers before

- Pins: PR head, merge-base, merge commit on main and its parent are checked at L37-L40.
- RED tree = base + only the PR's test file. Blob equal to head (L86). Only that file differs (L87). It is a `#[cfg(test)]`
  module (L88-L93), so the RED binary is built from base sources only.
- Keyed-ledger builds in empty target dirs (L95): head bin 393 s, head tests 297 s, RED bin 382 s, RED tests 288 s
  (L103, L108, L112, L117), all exit 0.

| artifact | sha256 (L119-L122) |
|---|---|
| head `postfiat-node` | `ee49543c378d7edab6ad02da7b7d70f95acc1c1cdc3d543f3ef1e44e63ccde84` |
| base (RED) `postfiat-node` | `bf7d174765d9d8e6732aab25c7b633df67bfbcf1a96baa7972716f4eb15e1f95` |
| head lib test exe | `5f1032a578771d03c805a1d860800967c9e602c3313851b8b2a4a5bda11bc190` |
| RED lib test exe | `0c457f1be6062a24dffa7728a70fc5b6dce5a4f564d3745a23c8b50871deffa8` |

- Live containers before (L30-L31), read with `docker inspect` only:
  `postfiatd` `c28f9e6a…` StartedAt 2026-12-03T00:10:46Z RestartCount 0, and
  `postfiatd-sentry` `9a27e9fa…` StartedAt 2026-12-02T23:55:50Z RestartCount 0.

## Card step 2: the PR's tests, RED on base, GREEN at head

These 3 tests ran with `--test-threads 1` and `timeout -k 10 600`, in `--network none`:

- the new `recover_before_service_obeys_redb_before_commit_lock_order`
- its child half `recover_before_service_lock_order_child`, a no-op without its env
- the existing `fastpay_recovery_committee_and_admission_export_wait_for_an_in_progress_commit`, which covers the FastPay path the PR changes

Results:

- GREEN at head: `test result: ok. 3 passed; 0 failed`, exit 0 (L133-L136).
- RED on base: `test result: FAILED. 2 passed; 1 failed`, exit 101 (L156-L159). Only the new test fails, on its own
  assertion: `panicked at crates/node/src/keyed_ledger/engine_reload_tests.rs:303:5: recover_before_service did not acquire
  the redb lease before .ordered-commit.lock` (L148-L149). The FastPay test passes on both revisions.

## Card step 3: concurrent and sequential starts (`race.sh`)

Each trial uses a fresh copy of a 2-validator keyed-ledger genesis dir (ledger engine active from height 1); only `validator-0`
runs. The three modes:

- **concurrent:** start `transport-validator-node`, then `rpc-serve` after a fixed offset (0, 0, 10, 25, 50, 100, 200, 400,
  800, 1600 ms).
- **sequential:** start `rpc-serve` after the validator logs `started`.
- **solo:** run `rpc-serve` alone, as a control.

A trial is ok when all of these hold within 45 s:

- `rpc-serve` wrote its ready file
- the validator loop started
- both processes are still running
- no `storage_writer_busy` appears in stderr

| revision | concurrent (10) | sequential (5) | solo (2) | log |
|---|---|---|---|---|
| head | **10 ok / 0 fail** | **5 ok / 0 fail** | 2 ok | L171-L212 |
| base | 4 ok / **6 fail** | 0 ok / **5 fail** | 2 ok | L224-L276 |

The summary is at L287-L292 and the graded checks at L281-L286. Every base failure is the same:

- `rpc-serve` exits 1 with `error: storage recovery failed: storage_writer_busy: transactional database … is held by
  another process; writer lease deadline exhausted`
- the validator process is still running

That is a lease-deadline failure, not a permanent hang. It also hit every sequential start on the base, so the contention
does not only happen at start-up: base `rpc-serve` recovery collides with a running validator loop. Two dry runs before
the recording (not published) gave head 10/10 + 2/2 and 10/10 + 5/5, and base concurrent 5/10 and 4/10 ok, sequential 0/2 and 3/5 ok.
The base rate varies from run to run; the head never failed.

Each trial also has a `STOP` line. It records whether each process exited on SIGTERM to its process group within 10 s or
needed SIGKILL. `transport-validator-node` needed SIGKILL in 15/15 head trials and 9/15 base trials. This happens on both
revisions, so it is not caused by this PR; the review mentions it as a side note.

## Card step 4: lock-order audit of `crates/node`

`lockaudit.py` lists every fn under `crates/node/src` that opens the redb writer lease or handle (L1:
`transactional_store_lease`, `.transactional_store()`, `hold_transactional_store`) and/or takes `lock_ordered_commit`
(L2), with every acquisition as `L1@line` / `L2@line`. It classifies each fn by order and follows name-resolved free-fn
calls for "L2 held, then a call that opens L1". The full tables are in the log: head at L295-L409 (table L297-L409), base (RED tree) at
L411-L528, and merged main at L530-L644.

| tree | production fns | L1>L2 | L1>L2>L1 | L2>L1 | L2+call>L1 | log |
|---|---|---|---|---|---|---|
| base | 73 | 3 | 1 | 1 | **14** | L527 |
| head | 70 | 12 | 2 | 1 | **1** | L408 |
| main `baeb137` | 70 | 12 | 2 | 1 | 1 | L643 |

Main matches the head row for row when line numbers are ignored (L646). Every non-canonical head row has a hand verdict in
`audit-verdicts.tsv`, and each verdict matches a head row (L648-L658). The cited source lines are printed at
L659-L805 and the call chains at L806-L809.

| head fn | tool order | verdict |
|---|---|---|
| `recover_before_service` (`keyed_ledger.rs:225`) | L1>L2>L1 | ok: lease 232 held across L2 233, 236 reuses the handle |
| `reconcile_transactional_tip_sidecar` (`fastpay_recovery_node.rs:219`) | L1>L2>L1 | ok: block-scoped lease 222, then lease 239 before L2 240 |
| `lock_and_load_fastpay_state` (`fastpay_recovery_node.rs:1325`) | L2>L1 | ok: L2 1339 covers only the cache read; on a miss it is dropped (1351) before the lease (1355-1362), then re-taken at 1377 |
| `status_with_pending_count` (`lifecycle_queries.rs:1593`) | L1 only | ok: lease 1598 held while `recover_ordered_commit_journal` (1599) takes L2 inside |
| `recover_ordered_commit_journal` (`storage_commit.rs:3089`) | L2+call>L1 | **REMAINING, pre-existing:** L2 3090, then `recover_ordered_commit_journal_locked` → `apply_transactional_ordered_commit_delta` (3140) opens redb (2841) when a Delta journal is pending and transactional storage is configured |

The remaining path's callers that take no lease first:

- `verify_blocks` (`block_replay_wallet.rs:63`), which the `verify_blocks` RPC uses (`rpc_dispatch.rs:1954`)
- `verify_finalized_checkpoint` (`batch_snapshot.rs:1584`)
- `recover_interrupted_ordered_commit` (`lifecycle_queries.rs:1586`), reached from `transport_runtime.rs:2283`; block-proposal requests run with `store_lease = None` (2248-2250)
- `storage_migration.rs:121` (offline)

This finding is static only: no pending-journal state was built to trigger it. The scan is name-based (method calls are not
followed), so it is a candidate list for review, not a proof.

## Card step 5: live guard, publication, review

- Live containers after: identical Id/StartedAt/RestartCount (L829-L830). `pft-integrity verify` PASS on both hosts before
  (L23, L28) and after (L822, L827). No race containers were left (L831).
- Published files: `sha256sum -c SHA256SUMS`. The `pft-pubscan` result is given in the task evidence.
- Fresh clone: `fresh-clone.sh <this commit>` clones this repo anonymously and checks SHA256SUMS. It then re-derives the
  head audit table from a fresh postfiatl1v2 clone, which must be byte-identical to L297-L409, and reruns `review-run.sh`
  (`fails=0`, same CHECK lines). Its transcript is published in a later commit as `02-fresh-clone.log`.
