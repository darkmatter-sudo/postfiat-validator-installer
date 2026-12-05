# Evidence map: review of postfiatl1v2 PR #554 (crates/state_engine)

- Reviewed: head `6286023085422ccc7853d669afab95df9a111e7a`, merge-base `cd480946c5ea48a96d1ca20aafbcfe77341dc210`
- Run artifacts pinned at `821087c4adfa3d8d4909f5b24c9b5630eb3b32b3` (harness, scripts, `01-review-run.log`, `growth-1m/`, `SHA256SUMS`).
  Its child 7ba2081 adds only `EVIDENCE.md`, `02-fresh-clone.log` and `03-current-head.log`; the next commit adds `current-head.sh`
  (the script behind `03-current-head.log`; its sha256 is printed at L2 of that log).
- `01-review-run.log`: recorded run, 2026-12-05T21:32:45Z to 21:58:22Z, `recorder_fails=0`, 15 `CHECK ok`, 0 `CHECK FAIL` (L2707).
- `02-fresh-clone.log`: anonymous clone of this repo at the pin. 17/17 SHA256SUMS OK. Harness rebuilt with `--locked`. Vectors 11/11 and recovery 9/9 again. `fails=0` (L186).
- `03-current-head.log`: supplementary run at the later PR head 96b3c47, `recorder_fails=0` (L2235). A further head, 58863bf
  (22:08:03Z, "Pace checkpoint writeback ..."), appeared after that run and was not tested in the first submission.
- `04-head-58863bf.log`: the same script at 58863bf (added for the verification request), `recorder_fails=0` (L2237):
  tests 35 passed / 0 failed / 1 ignored (L121), vectors 11/11 (L190), recovery 9/9 (L205), edge 60/61 (L2235); e4 threshold
  5525504..5558272 bytes free vs 8178651 replayed record bytes (L2130), the same as at 96b3c47.
- `05-diff-6286023-58863bf.log`: `git diff --name-status 6286023 58863bf -- crates/state_engine` (15 files) and 96b3c47..58863bf.

## Deviations from the card

1. The card's `cargo test -p state_engine` refers to the crate directory; the package name is `postfiat-state-engine`, so every command uses `-p postfiat-state-engine`.
2. The crate does not exist at base. "Build base and head" was done as `cargo metadata --locked` at both revisions (absent at base, present at head) plus `cargo build --locked -p postfiat-node --bin postfiat-node` at both. The crate has no dependents.
3. The PR head moved during the task: 65742f3 (21:09:55Z, benchmarks only), then a050f5e and 96b3c47 (21:37Z and 21:57Z, engine code). As the card pins, the review is of 6286023. This is why L58 prints `match=NO` for the then-current head; the merge-base still matched (L59). `03-current-head.log` re-runs tests, vectors, recovery and edge cases at 96b3c47.
4. The expectations of edge cases e3/e4 (reopen after ENOSPC, reopen free-space threshold) were written after the dev pass first showed e3's StorageFull on reopen. They are measurements of that behaviour, and the review reports them as an observation.

## Card step / verification clause → evidence (01-review-run.log unless noted)

| Card clause | Evidence |
|---|---|
| 1. base and head built in throwaway containers | L125-L187 (metadata L130/L161, node builds, `CHECK ok` L187); container flags in `l1v2-cargo.sh` |
| 1. `cargo test` pass/fail counts | L199-L255 per binary; totals 28 passed / 0 failed / 1 ignored L300-L301 |
| 1. fmt --check, clippy | L516-L517 (208 stable-rustfmt warnings for nightly-only options, 0 diffs); L522 clippy clean |
| 1. 11 vectors | spec script L533; harness vs spec table 11/11 L587-L598 |
| 1. 6 recovery examples | L602-L611 (9/9 checks; example 3 has 4 variants); PR test `six_spec_recovery_cases ... ok` L302 |
| 2. SIGKILL during submission/checkpoint + independent replay roots | L614-L2060: each case has ACTION, AFTER (fresh-process open: full height/id/root/wrapped, `MODEL independent_root ... root_match`, `ACKCHECK`, `FILES GENESIS/CURRENT/manifest_hex/segments/tree_sha256`), RESUME, EXPECTED/ACTUAL. Example: `a-submit-journal-sync` from L757. Old vs new generation: kills before `pointer rename` reopen on the genesis CURRENT, kills from `pointer rename` (L1690) and directory sync 5 (L1900) onward reopen on cut `85118fe9…` |
| 2. truncated WAL | b1-b4 L2062-L2150 (b2 from L2088) |
| 2. bit flips WAL/checkpoint/manifest | c1-c7 L2152-L2360 (c5 CURRENT from L2272): BEFORE values, damaged-file digest, AFTER refusal, RESTORE values |
| 2. read-only storage | d1 from L2362 (permissions), d2 L2586-L2617 (`:ro` bind mount) |
| 2. tmpfs ENOSPC | e1-e3 L2395-L2501 (e3 from L2461), e4 reopen threshold L2503-L2543 |
| 2. two-process opens | f1 from L2545, f2 to L2581; total `RESULT edge cases: 61/61 matched` L2583 |
| 3. 1M growth + host specs, labelled incomparable | host L11-L33; growth L2618-L2671 (medians L2630-L2636, root series L2633/L2637, overlap vs PR data L2638-L2640, scans L2641-L2642, compactions L2643-L2644); raw CSVs in `growth-1m/` |
| 4. harness, redacted logs, SHA256SUMS at one pinned commit | pin 821087c; `02-fresh-clone.log` L6 (HEAD = pin), SHA256SUMS OK lines, L186 `fails=0` |
| 5. COMMENT review + API twin | https://github.com/postfiatorg/postfiatl1v2/pull/554#pullrequestreview-6206387945 (state COMMENTED, commit_id 6286023, 2026-12-05T22:08:58Z); twin https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/554/reviews/6206387945 (anonymous HTTP 200) |

## Growth leg (1M only; shared 4-vCPU KVM guest, ext4 on a virtual disk; not comparable)

| 1M, ms | median | p95 | worst |
|---|---:|---:|---:|
| cold mixed (published 1,000-change mix) | 99.74 | 182.43 | 431.59 |
| cold exact | 111.97 | 200.06 | 209.29 |
| cold small (10 changes) | 9.42 | 60.23 | 159.37 |
| warm mixed | 67.25 | 159.34 | 230.46 |

The PR's `violations()` flags 22 cold mixed samples for overlapping old-value pages. These are the same 22 blocks as in the PR's own `phase-control.csv` (L2638), the spec gap the PR lists. One of them, block 12, is also over 250 ms (431.59 ms). The 11M/21M legs and the size-ratio gate were not run.

## Redaction

The published logs are the raw runlogs with the home directory replaced by `~`. Nothing else was changed (`diff` of raw vs published shows only that substitution).
