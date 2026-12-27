# Review of postfiatl1v2 PR #859: Cobalt authority signed policy decisions

Independent Linux review of [postfiatorg/postfiatl1v2#859](https://github.com/postfiatorg/postfiatl1v2/pull/859)
(goodalexander, "Cobalt authority 2/4 - Enforce signed policy decisions in proposal and replay"), prepared by an AI
coding agent operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `2292aef328319e68de97a1ff82153156208da020` |
| PR base (branch `feat/cobalt-authority-v1-1` = PR #858 head) | `0f5db28499ab1714d770df77f49bdd8c6f51a13c` |
| merge base of head and main | `85c307b1784b60bd532f203ed9c4a4119484ce99` |

Base and head are tested in separate clones with separate `CARGO_TARGET_DIR`s (`target-base`, `target-head`), each
phase in a throwaway `rust:1.95.0-bookworm` container capped at 4500 MiB / 3 CPUs, run as the calling user. Only the
`cargo fetch` phase has network; every build and test container runs with `--network none` and `cargo --offline`.
No running node, key, wallet or RPC is touched. The edge tests are an out-of-tree file (`edge_pr859.rs`) appended to
a scratch copy of the head tree; nothing is pushed to the PR.

## Results (run `logs/01-run-dev03.log`, `RESULT fails=0`, wall time 10318 s)

- Focused filters (`cobalt_authority::tests:: tests::governance_bft_quorum:: solana_exit_testnet`): base 28 passed,
  head 29 passed, 0 failed, 0 ignored at both. The only new test is `cobalt_authority::tests::policy_thresholds_and_execution`.
- Edge tests: 3 tests, 28 EDGE rows: 25 as expected, 0 unexpected, 3 info rows (E01b, E02, E07b). No defect found.
- Mutants of `crates/node/src/cobalt_authority.rs` (6 run, one per area the request names): 5 KILLED, 1 SURVIVED.

| Mutant | Line | Change | Verdict | Killed by (PR test / edge test, row) |
| --- | --- | --- | --- | --- |
| M01 scope | 180 | authority-mode amendment no longer refused | KILLED | edge `review_pr859_release_scope_roster` (E08) |
| M02 declared support | 221 | signer outside declared support accepted | KILLED | edge `review_pr859_thresholds_support_duplicates` (E04b) |
| M03 approval minimum | 218 | `minimum.max(action.quorum)` -> `minimum.max(0)` | KILLED | PR `policy_thresholds_and_execution` + edge (E06a) |
| M04 roster/epoch | 195 | `if ids != active_validator_ids(state)?` -> `if false && ...` | **SURVIVED** | none |
| M05 nonce matching | 153 | `self.nonce == state.profile_governance_nonce` -> `true` | KILLED | edge `review_pr859_permit_reuse` (E14) |
| M08 release gating | 166 | `active(g, height)` -> `active(g, height + 1)` | KILLED | edge `review_pr859_release_scope_roster` (E07a) |

M04 survives because no test reaches the roster comparison: the edge row E09 (active set reordered vs the epoch
roster) is refused earlier with `governance active validators must be sorted unique`, and the PR's tests never build a
state whose sorted active set differs from the epoch roster. This is a test gap, not a demonstrated defect. Also note
that the PR's own 3 cobalt tests kill only M03; M01, M02, M05 and M08 are killed only by the review's edge tests.
`mutants.py` defines 3 more mutants (M06 pointer, M07 height, M09 policy checks) that are runnable with `MUTANTS=`;
they were not part of the run (time cap).

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner: 1 pins and diff scope, 2 trees + `cargo fetch`, 3 focused filters at base and head, 4 edge tests (= unmutated control of the mutant filter), 5 mutants, 6 claim lines. Prints `CHECK ok/FAIL`, ends with `RESULT fails=N`, exit 0 only if N=0. `MODE=focused` runs sections 1-3 and 6 (used by `fresh-clone.sh`); `MODE=preflight` runs 1 and 6 only. |
| `inner.sh` | The in-container phases: `fetch`, `focus base/head`, `edge`, `mut <name>`. |
| `mutants.py` | Applies one single-line mutant (exactly one match required) and restores the file. |
| `edge_pr859.rs` | Out-of-tree edge tests (module `review_pr859` appended to `cobalt_authority.rs` tests in the scratch tree); each row prints `EDGE <id> expect=... got=... verdict=...`. |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks `SHA256SUMS`, clones postfiatl1v2 anonymously, runs the cloned `review-run.sh` with `MODE=focused`, checks every raw URL of this folder and (if given) the PR review. |
| `logs/01-run-dev03.log` | Transcript of the run. |
| `logs/01-out/` | Per-phase logs of that run (fetch, focus base/head, edge, one file per mutant with its `MUTANT_RESULT` line). |
| `logs/02-fresh-clone.log` | Anonymous fresh-clone transcript of commit `6ef722f46408277a37d9e48224fbc1b5407d94d4` (`fresh-clone.sh ... 6523679179`, run on the relay box 2026-12-27T20:50:39Z): checksums, `MODE=focused` rerun (base 28 / head 29 passed, `RERUN_RESULT fails=0`), 19 raw URLs 200 + byte-identical, review URL 200; ends `FRESH CLONE ... fails=0`. |
| `logs/02-out/` | Per-phase logs kept from that rerun (fetch, focus base/head). |
| `SHA256SUMS` | sha256 of every other file in this folder. |

## Run it

```sh
bash reviews/pr859-cobalt-policy/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
MODE=focused bash reviews/pr859-cobalt-policy/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
bash reviews/pr859-cobalt-policy/fresh-clone.sh <commit sha of this repo> [<review id>]
```

Needs git, python3, curl, docker and the local image `rust:1.95.0-bookworm`, plus 25 GB free under the scratch dir.

## About the run

The run is named `dev03` because it was launched (2026-12-27T17:55:52Z) before this folder was committed; it is the
only complete run and the one published. `inner.sh`, `mutants.py` and `edge_pr859.rs` are byte-identical to the
committed files (sha256 prefixes in the log header, L5). `review-run.sh` differs only by the later `MODE=focused`
option for `fresh-clone.sh`: the help text, the `MODE` check, and splitting the section 2-3 block so `focused` runs it
too; `MODE=full` executes the same commands. Two earlier dev runs are unpublished: dev01 stopped in section 2 (a
harness bug: `HOME` unset under `systemd-run`), dev02 had the same base/head counts (28 / 29 passed) and stopped at section 4 (the edge file did not compile,
8x E0716 borrow errors; fixed in `edge_pr859.rs` before dev03).

## Claim table (request step -> evidence)

| Request step | Where |
| --- | --- |
| 1 base/head in separate capped containers and target dirs | `review-run.sh` `phase()` (`docker run ... --memory "$MEM"`), `inner.sh` `CARGO_TARGET_DIR=$SCR/target-$ARG`; log L1 (MEM/CPUS), L42-43 trees, L54-70 commands and counts, L72 new test |
| 2 six single-line verify_at mutants, KILLED/SURVIVED | log L127-226 (`APPLIED` diff, test result, `MUTANT_RESULT`), `MUTANT_SUMMARY` L226; `logs/01-out/03-mut-*.log` |
| 3 edge tests: zero threshold, duplicate / out-of-support, release-1 vs release, Verified reuse | `edge_pr859.rs`; log L74-125 (EDGE rows, `EDGE_SUMMARY`); `logs/01-out/02-edge.log` |
| 4 COMMENT review on PR #859 | https://github.com/postfiatorg/postfiatl1v2/pull/859#pullrequestreview-6523679179; `logs/02-fresh-clone.log` L148-154 (HTTP 200, state=COMMENTED, commit_id = head) |
| 5 bundle, hashes, fresh clone | this folder, `SHA256SUMS`; `logs/02-fresh-clone.log` L4 HEAD, L24-25 checksums, L97-100 base/head counts, L120-125 rerun fails=0, L127-147 raw URLs, L156 `FRESH CLONE ... fails=0` |
