# PR #502 Linux review: evidence map (task_5133)

Independent Linux review of postfiatorg/postfiatl1v2 PR #502 (gate final-fence recovery reveal pruning, fixes #376).

- base `719b949adf682bc5675045b649af1031f095ab7f` (merge-base with main), head `855c1bc262c718e52d741d34c5dcd6898d703125`
- Review (COMMENT): https://github.com/postfiatorg/postfiatl1v2/pull/502#pullrequestreview-6204562559
- API twin: https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/502/reviews/6204562559
- Evidence pin (scripts + recorded run + SHA256SUMS): `1570c459ddcd8c09a7ba16c9457540c1d8ff3ec2`
- Recorded run: `02-review-run.log` (2026-12-05T16:07:32Z to 17:15:15Z, `recorder_fails=0`, 14 `CHECK ok`, 0 `CHECK FAIL`)
- Fresh public clone of the pin: `03-fresh-clone.log` (`sha256sum -c SHA256SUMS` 7/7 OK, `fails=0`)

Replay: `bash review-run.sh` (needs Docker, `rust:1.95.0-bookworm`, about 70 min on 2 cores).
Every build and test runs in a throwaway container (`l1v2-cargo.sh` L8: `--rm --cpus 2 --memory 4g`) with an empty
target directory per revision. The live validator and sentry are only read (`docker inspect` + `pft-integrity verify`
before and after); nothing is exec'd, stopped or restarted.

Run 01 (same scripts at `df601f4`) stopped in step 4 because the harness copied the genesis probe into
`crates/types/tests/`, which does not exist at head. The fix was `install -D` in `27cf7ba`. Run 02 is the
complete run on the fixed scripts; all script sha256 values are in its header (L2-L6) and `SHA256SUMS`.

## Step -> log lines (`grep -n` on `02-review-run.log`)

| Card item | Lines | Result |
| --- | --- | --- |
| 1. pinned SHAs from an anonymous clone | 29, 30 | head and merge-base match |
| 1. toolchain | 91, 94, 341, 344 | cargo 1.95.0, rustc 1.95.0 (base, head) |
| 1. base build (empty target) | 96, 117 | `cargo build --locked -p postfiat-node` exit 0 |
| 1. head build (empty target) | 346, 367 | exit 0 |
| 2. recovery suite (`fastpay_recovery_v2_tests` + `fastpay_reveal_pruning_tests`) | 334, 593 | base 25/0, head 34/0 |
| 2. 9 new `reveal_retention` tests on head | 396-404, 598-600 | all ok; base has none; head = base + 9 |
| 2. ordered fastlane tests | 335, 594, 601 | 6/0 both |
| 2. node `governance_amendment_replay_tests`, `governance_bft_quorum`, `train_a_review_tests` | 336, 595, 602 | 27/0 both |
| 2. `consensus_cobalt` | 337, 596, 603 | 90/0 both |
| 3. red 3a (base + PR tests only) | 712, 713 | compile error, no test ran (exit 101) |
| 3. base..red name-status | 716-721 | M fastpay_recovery_v2_tests.rs, A fastpay_reveal_pruning_tests.rs, M nft_escrow_asset_execution.rs (gate plumbing), M owned_transfer_recovery.rs (no-op stub) |
| 3. red 3b failures by assertion | 774-809, 826, 874-876 | 7 failed / 2 passed, every panic in `fastpay_reveal_pruning_tests.rs` |
| 3. red 3b passes | 832, 834, 877 | `failed_reveal_does_not_commit_cleanup`, `live_reveals_at_full_capacity_are_preserved_and_refusal_is_atomic` |
| 3. gate-unset byte identity | 399; M8 921, M9 924 | test ok; off-by-one gate and gate-on-when-unset mutants caught |
| 3. blocked genesis activation | 887, 895, 896 | genesis naming the gate refused as unknown field; probe removed |
| 3. retained unfenced / expired reveals | 400; M4 907 | test ok; prune-everything mutant caught |
| 3. success-only pruning | 401; M10 929 | test ok; ungated extra prune caught |
| 3. lazy historical-fence cleanup | 402; M5 911, M6 913 | test ok; M5 caught; M6 survived = review finding 2 |
| 3. 4096-row cap | 402, 403 | full-table tests ok (`MAX_FASTPAY_RECOVERY_REVEALS = 4_096`) |
| mutation probe summary | 901-932, 934 | 8 caught, 2 survived (M1 = finding 1, M6 = finding 2), harness_fail=0 |
| live nodes untouched | 9-22, 937-951 | StartedAt/RestartCount unchanged, integrity PASS both hosts |
| end | 954 | `recorder_fails=0` |

## Fresh clone (`03-fresh-clone.log`)

Clones the public repo anonymously, checks out the pin, runs `sha256sum -c SHA256SUMS` (7 files),
`bash -n` on every script, `py_compile` on `mutate.py`, and greps the headline lines of `02-review-run.log`.

_Prepared by an AI coding agent operated by darkmatter-sudo._
