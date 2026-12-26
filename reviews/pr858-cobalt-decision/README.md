# Review of postfiatl1v2 PR #858: Cobalt authority validator-decision binding

Independent Linux review of [postfiatorg/postfiatl1v2#858](https://github.com/postfiatorg/postfiatl1v2/pull/858)
(goodalexander), prepared by an AI coding agent operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `0f5db28499ab1714d770df77f49bdd8c6f51a13c` |
| PR base (= merge base) | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for the merge test | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (4 GiB, 2 CPUs, as the calling user) with
`CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_PROFILE_DEV_DEBUG=0 CARGO_BUILD_JOBS=1` (as upstream CI) and
`cargo test --locked`. No running node, key, wallet or RPC is touched.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner. Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. |
| `inner.sh` | The in-container phases (PR tests, related tests at head and base, edge tests, one mutant). |
| `mutants.py` | 10 named single-site mutants of `crates/node/src/cobalt_authority.rs`. Each edit must match exactly once. |
| `edge_pr858.rs` | Review-only edge tests, appended inside `mod tests` of a scratch copy of `cobalt_authority.rs` (never pushed upstream). Every row prints the raw values it compares. |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks `SHA256SUMS`, clones postfiatl1v2 anonymously and runs the cloned `review-run.sh` end to end, then checks every raw URL of this folder. |
| `logs/` | Raw logs of the recorded run. |

## Run it

```sh
bash reviews/pr858-cobalt-decision/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
bash reviews/pr858-cobalt-decision/fresh-clone.sh <commit sha of this repo>
```

Needs git, python3, curl, docker and the local image `rust:1.95.0-bookworm`, plus about 25 GB free under the
scratch directory. A full run takes about 3 hours on 2 CPUs.

## Main conflict (factual)

GitHub reports the PR as `mergeable=false` (`dirty`). `git merge` of the head onto main `81ce9a9f` stops with
add/add conflicts in exactly two files: `crates/node/src/cobalt_authority.rs` and
`docs/plans/active/cobalt-authority-v1.md`. The reason: main commit `804fdb67` (pq-testnet-1 R16, #883) added its own
`cobalt_authority.rs` after this PR's base. At `81ce9a9f` that file has 1743 lines and already contains tests named
`release_is_exact_and_disabled_by_default` and `validator_decision_is_exact_and_role_bound`. Main also already has
the PR's `consensus_artifacts_compact.rs` quorum line. This review tests the PR head as pinned. It does not test
main's version of the file.

## Statement spec (head `0f5db284`, `F` = `crates/node/src/cobalt_authority.rs`)

`Statement::new` builds the JSON tuple at `F:59-73` and signs its chain-hash digest (`F:76`). `message(position)`
appends the position and the validator id (`F:86-88`). `verify(signatures, minimum)` checks the count, order, hex
and signature (`F:92-124`).

| # | Bound value | Where | Source of the value | Edge row / mutant |
| --- | --- | --- | --- | --- |
| 1 | domain tag `postfiat.validator.decision.v1` | `F:60` | constant | - |
| 2 | purpose (`approve` / `ready`) | `F:61` | caller | PR test |
| 3 | chain id | `F:62` | genesis | PR test |
| 4 | genesis hash | `F:63` | genesis | PR test |
| 5 | protocol version | `F:64` | genesis | E11 |
| 6 | height (0 refused, no upper bound) | `F:53`, `F:65` | caller | E14 |
| 7 | finalized parent (96 lowercase hex chars) | `F:54-55`, `F:66` | caller | E15, M09 |
| 8 | nonce = `profile_governance_nonce + 1` (overflow refused) | `F:49-52`, `F:67` | finalized governance state | E13 |
| 9 | authority mode | `F:68` | finalized governance state | E11 |
| 10 | epoch number | `F:69` | epoch | E11, M12 |
| 11 | roster digest | `F:70` | epoch + chain hash | E11, M13 |
| 12 | signature scheme id | `F:71` | epoch | - |
| 13 | unsigned action batch | `F:72` | caller | PR test |
| - | missing `root_account_hash` refused | `F:46-48` | genesis | E16 |
| - | position as u16 big-endian | `F:87` | signature | E06, E17, M15 |
| - | validator id | `F:88` | roster | E17, M16 |
| - | quorum `q = max(bft_quorum_threshold(n), minimum)` | `F:94-95` | roster size + caller | E01, M03, M06 |
| - | at most `n` signatures | `F:96` | roster size | E07 |
| - | positions strictly increasing | `F:97-99` | signature list | E04, E05, M05 |
| - | signature hex length = 2 x scheme length | `F:107` | scheme | E09 |
| - | signature hex canonical (lowercase) | `F:110-112` | signature | E08, M17 |
| - | signature itself (ML-DSA verify) | `F:114-121` | member key | E10 |
| - | signature context `postfiat-l1-v2/validator-decision/v1` | `F:10`, `F:117` | constant | - |
| - | release pin `Some(0)` never selects | `F:13` | compiled constant | E18, M01 |
| - | `RELEASE = None`, so `active()` is always false | `F:9`, `F:18-20` | compiled constant | E18b |
| - | compact transport certificate quorum | `crates/node/src/consensus_artifacts_compact.rs:420` (was `names.len() * 2 / 3 + 1` at base) | roster size | E19 |

`review-run.sh` step 6 checks each of these lines at the pinned head.

## Edge rows (`edge_pr858.rs`)

| Row | What it varies | Expected |
| --- | --- | --- |
| E00 | baseline: n, threshold, scheme, digest | n=6, threshold 5 |
| E01 | signatures 0/4/5/6 x minimum 0/4/5/6/7 | ok only if `k >= max(5, minimum)` and `k <= 6` |
| E04 / E05 | positions out of order / one position twice | refused |
| E06 | member 0's signature placed at position 1 | refused |
| E07 / E07b | 7 signatures for 6 members / a position outside the roster | refused |
| E08 / E09 / E10 | uppercase hex / hex 1-2 chars short / one hex char changed | refused |
| E11 | protocol version, authority mode, epoch number, roster link keys changed: prints both digests | digest differs, refused |
| E11b | roster ids out of order | refused before any digest |
| E12 | same inputs twice: prints both digests | identical, verifies |
| E13 | nonce `u64::MAX - 1` / `u64::MAX` | ok / refused (overflow) |
| E14 | height 0 / 1 / `u64::MAX` | refused / ok / ok |
| E15 | parent uppercase, 94/95/97 chars, non-hex, empty | refused |
| E16 | `root_account_hash = None` | refused |
| E17 / E17b | message layout `digest(48) || position(2) || id`, position 6 | layout as stated / refused |
| E18 / E18b | `selected()` with release `Some(0)`, `Some(1)`, `Some(u64::MAX)`; `active()` with `RELEASE = None` | `Some(0)` never selects; `active()` false |
| E19 / E19b / E19c | old `n*2/3+1` vs `bft_quorum_threshold(n)` for n = 1..7, 10, 100; n = 0; overflow | equal for n >= 1; n = 0 now an error (was 1) |

The ML-DSA fixture keys are random per run, so digests differ between runs. Rows compare values within one run.
