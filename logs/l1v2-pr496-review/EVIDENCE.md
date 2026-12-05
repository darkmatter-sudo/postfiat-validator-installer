# PR #496 Linux review: evidence map (task_8869)

Independent Linux review of the Rust node side of postfiatorg/postfiatl1v2 PR #496 by mackless00, "Resume certified ledger history sync from a durable checkpoint".

- base `bcf8c08f92b8741138270a51a19ac7df96d31ba0` (merge-base with main), head `be321eb45b344eecad5548bf1d047d34bfb63c3d`
- Review (COMMENT): https://github.com/postfiatorg/postfiatl1v2/pull/496#pullrequestreview-6205508459
- API twin: https://api.github.com/repos/postfiatorg/postfiatl1v2/pulls/496/reviews/6205508459
- Evidence pin (scripts + recorded run + SHA256SUMS): `10fcf4866bc6af8f2272cff5a5e67c754c8018fc`
- Recorded run: `02-review-run.log` (2026-12-05T19:15:09Z to 19:39:37Z, `recorder_fails=0`, 6 `CHECK ok`, 0 `CHECK FAIL`)
- Fresh public clone of the pin: `03-fresh-clone.log` (`sha256sum -c SHA256SUMS` 7/7 OK, `fails=0`)

Replay: `bash review-run.sh`. It needs Docker and `rust:1.95.0-bookworm`, and takes about 25 min on 2 cores.
Every build, test and devnet runs in a throwaway container (`l1v2-cargo.sh`: `--rm --cpus 2 --memory 4g`; devnets also use
`--network none`), with an empty target directory per revision. The live validator and sentry are only read
(`docker inspect` + `pft-integrity verify`, before and after). Nothing is exec'd, stopped or restarted.

Run 01 (2026-12-05T18:50Z, kept privately) ran the same steps with identical results, but it ended with `recorder_fails=1`.
The cause was the harness check "fmt printed no diff": stable rustfmt prints 208 warnings for the nightly-only options in
`rustfmt.toml`, and the check counted those as a diff. `cargo fmt --check` itself exited 0. Run 02 counts only `Diff in` lines.
That is the only script change between the two runs. The script sha256 values are in the run header (L2-L6) and in `SHA256SUMS`.

## Step -> log lines (`grep -n` on `02-review-run.log`)

| Card item | Lines | Result |
| --- | --- | --- |
| pinned SHAs from an anonymous clone | 35, 36 | head and merge-base match |
| trial merge into current main `cd48094` | 37, 62 | 10 staged files, 0 unmerged |
| 1. toolchain (Ubuntu 22.04.5 host, container cargo/rustc) | 7-11, 74, 77, 135, 138 | cargo 1.95.0, rustc 1.95.0 |
| 1. base build (empty target) | 71, 99-102 | `cargo build --locked -p postfiat-node --bin postfiat-node` exit 0; binary sha256 L102 |
| 1. head build (empty target) | 132, 160-163 | exit 0; binary sha256 L163 |
| 1. `rpc_catch_up` tests, base | 124-128, 131 | 3 passed, 0 failed |
| 1. `rpc_catch_up` tests, head | 185-189, 192, 404 | 3 passed, 0 failed (same 3 tests as base; none reaches the new module) |
| 1. `cargo fmt --all -- --check` on head | 193-402, 410, 411 | exit 0, 0 diffs (208 nightly-option warnings) |
| 2. PR replay script, run 1 and run 2 | 414-419, 421-426 | boundary 1/2/3 match lines in both, exit 0 |
| 2. hashes/roots vs the PR table | 427-444 | 0/4 equal to the PR table, and 0/4 equal between the two runs (each run makes its own genesis) |
| 3a. concurrent writers | 451-472 | a1 lock error; a4 exits [0, 1], loser = lock error; a2 plain catch-up not blocked |
| 3b. wrong chain / genesis / protocol / schema | 473-493 | `domain or height mismatch`, ledger unchanged |
| 3c. malformed checkpoints | 494-535 | c1-c6 `invalid history checkpoint`; c7 unknown field accepted; c8 directory refused |
| 3d. height beyond local / source tip, h0 | 536-556 | `domain or height mismatch`, ledger unchanged |
| 3e. block-hash / root mismatch | 557-577 | `differs from local tip` / `differs from retained local history`; e4 control fast-forwards |
| 3f. read-only cursor storage | 578-595 | f1/f2 `Permission denied` on the lock; f3 read-only cursor replaced by rename (mode 0644 after) |
| 3g. flag combinations | 596-606 | `--follow` and certified-delta refused |
| 3. base binary with the flag (absent on base) | 607, 608 | exit 0, catches up, no cursor written (informational) |
| 3. edge-case summary | 609, 611 | 29/29 matched expectation |
| live nodes untouched | 13-28, 612-628 | StartedAt/RestartCount unchanged, integrity PASS on both hosts |
| end | 630, 631 | 0 leftover containers, `recorder_fails=0` |

## Files

- `review-run.sh`: the recorded runner (steps 1-5)
- `l1v2-cargo.sh`: cargo in the throwaway container
- `edge.py`: stdlib-only edge-case harness on a temp devnet (`--node HEAD [--base-node BASE]`)
- `compare.py`: compares the replay baselines with each other and with `pr-table.txt` (copied from the PR description)
- `fresh-clone.sh`: checks the pin from an anonymous public clone

Published logs: the home directory is shown as `~`. Nothing else was changed.

_Prepared by an AI coding agent operated by darkmatter-sudo._
