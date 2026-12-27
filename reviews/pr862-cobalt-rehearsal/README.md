# Review of postfiatl1v2 PR #862: Cobalt authority offline rehearsal

Independent Linux review of [postfiatorg/postfiatl1v2#862](https://github.com/postfiatorg/postfiatl1v2/pull/862)
(goodalexander, "Cobalt authority 4/4 – Rehearse handover, membership and policy offline"), prepared by an AI coding
agent operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `9fb62a61a0f96e5d28bc6e58359d238a1f97ff3a` |
| PR base (#860, Cobalt stack branch) | `c219dc4954f068c711ba6b43addea5f846365173` |
| merge base with main = the recipe's baseline commit | `85c307b1784b60bd532f203ed9c4a4119484ce99` |
| main used for `git merge-tree` | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

The run follows the reproduction recipe in the docstring of `scripts/cobalt-authority-loopback` (head, L7-29) step
by step, in throwaway `rust:1.95.0-bookworm` containers (5500 MiB, 4 CPUs, as the calling user). Only the
`cargo fetch` phase has network; every build, test and rehearsal container runs with `--network none` and binds
127.0.0.1 only. All keys and stores are the disposable keyed-testnet fixture made by the recipe. The live
`postfiatd` on the same host is only read (`server_state` before and after, in the same log).

Not verified and not claimed here (as in the PR body): external settlement, public-history replay, release
activation. `RELEASE` stays `None` in the PR; the recipe's `sed` sets it to `Some(2)` in a scratch tree only.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner. Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. `MODE=focused` stops after the focused tests (used by `fresh-clone.sh`); `MODE=preflight` checks pins, merge-tree and claim lines only. |
| `inner.sh` | The in-container phases: `fetch`, `base`, `cand-lib`, `focused`, `patch-bin`, `rehearsal`, and the controls `C1`-`C6`. |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks `SHA256SUMS`, clones postfiatl1v2 anonymously, runs the cloned `review-run.sh` with `MODE=focused` (re-runs the focused tests), then checks every raw URL of this folder. |
| `logs/` | Raw (path-redacted) logs of the recorded run, `report.json`, `verified-0..5.json`, control logs. |

## Run it

```sh
LIVE=<live postfiatd container> bash reviews/pr862-cobalt-rehearsal/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
bash reviews/pr862-cobalt-rehearsal/fresh-clone.sh <commit sha of this repo> [<review id>]
```

Needs git, python3, curl, docker and the local image `rust:1.95.0-bookworm`, plus about 20 GB free under the
scratch directory.

## Findings

**F1 - the recipe as written can test a stale candidate crate.** The recipe builds the baseline and then the
candidate in one `CARGO_TARGET_DIR` (L15), and `git archive | tar -x` (L13-14) keeps commit mtimes, which are older
than the baseline build. The baseline `--example` build enables the same dev-dependency features as the candidate lib
test, so cargo can mark candidate workspace crates `fresh` and link the baseline rlib. In a dev run this gave 39
compile errors in the candidate lib test (`postfiat-types` reused, same metadata hash). `inner.sh` reports every
candidate path crate cargo reused (`FRESH_REUSED`), and the recorded run shows the as-written step next to the
`STALE_FIX=1` step (touch the candidate tree first). Suggested fix in the recipe: a separate target dir per tree, or
`tar -x -m` (or a `touch`) for the candidate tree.

**F2 - CPU sensitivity.** With `--cpus 2` a dev run failed round 1 with `consensus v2 prepare QC failed: insufficient
consensus v2 votes` (every node 0 accepted / 0 rejected proposals, about 60 s verifier prewarm per node). With
`--cpus 4` it passed. The recipe states no CPU requirement; the recorded run uses 4 CPUs.

**F3 - store-lock race in `prepared()`.** L110-117 run `prepare_loopback_batch` with `PROFILE_DATA` set to a running
validator's data dir, and the test opens it with `NodeStore::try_new_read_only`. In one of three full 4-CPU dev runs, round 3
panicked at `cobalt_profile_tests.rs:637` with `Database already open. Cannot acquire lock.` The recorded run retries
the rehearsal only for this exact error (max 3 attempts, every attempt published).

**Main already has its own copies.** `git merge-tree` of the head onto main `81ce9a9f` reports conflicts, including
add/add in `scripts/cobalt-authority-loopback`: main commit `804fdb67` (pq-testnet-1 R16, #883) added an 851-line
version of the script (head: 245 lines) and a 1743-line `cobalt_authority.rs` (head: 836). This review tests the PR
head as pinned, not main's versions.

**Error output.** When a `postfiat-node` subcommand fails at run time (for example `topology` on an edited genesis,
or `verify-blocks` on a damaged store) it prints the full usage text after the error line.

## Negative controls

Each control runs once against the binaries of the same run. C1-C4 run the PR's script on a one-line mutated copy (C1,
C2) or on a copy of the fixture with one genesis field changed (C3, C4); C5 and C6 act on copies of the green run's
stores. The verdict is KILLED when the run fails, SURVIVED when it passes.

| # | Case | Mutation | Expected |
| --- | --- | --- | --- |
| C1 | rotation | L199 `install(0, "new", ...)` -> `install(0, "active", ...)`: node 0 keeps its pre-rotation key after the height-3 rotation | killed |
| C2 | catch-up | L192 `start(5)` -> `start(5, baseline)`: the genesis catch-up peer runs the baseline binary | killed |
| C3 | genesis | fixture copy, `dex_fill_budget_v1_activation_height` 1 -> 1000000 | killed |
| C4 | threshold | fixture copy, `validator_profile.governance_threshold` 1 -> 2 (one council member) | killed |
| C5 | registry-count | the L236 rule with node 5 held to the full-node count (3 instead of 2), on the green stores | killed |
| C6 | tampered record | one bit flipped mid-file in node 1's ledger-engine WAL, then `verify-blocks`, `verify-state`, `verify-governance` | killed |
| C6b | (information) | the same flip in node 1's `ledger-engine/archive/0000000000000001` | recorded as is |
