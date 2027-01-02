# Review: postfiatl1v2 PR #976 — fill a block up to its size limit

Independent Linux review of [postfiatorg/postfiatl1v2 PR #976](https://github.com/postfiatorg/postfiatl1v2/pull/976)
(goodalexander, `Fill a block up to its size limit`, +2070 -32 in 10 files). The question: is longest-prefix block
filling correct, and is it consensus-neutral (no change to which blocks are valid or how they are encoded)?

Everything runs in throwaway `rust:1.95.0-bookworm` containers capped at `--memory 4500m` (no swap) and 3 CPUs,
offline (`--network none`) after one `cargo fetch --locked`. Only throwaway keys created by the tests are used; no
live node, validator key, config, wallet or RPC is touched.

Prepared with AI assistance (Claude, an AI coding agent operated by darkmatter-sudo).

## Pins and deviations

| item | value |
|---|---|
| reviewed head (card pin) | `0069019c09c10b1124769d3b32e80242780498c1` (one commit on the base, `logs/00-pins.log` L14-16) |
| base (card pin, merge base) | `411d00f4bb758d6a54b20210e11a61a2fd8b8f7c` (`logs/00-pins.log` L11-13) |
| diff | 10 files, +2070 -32 (`logs/00-pins.log` L17-29) |
| PR state when published | merged 2027-01-02T04:18:16Z as `a34e628c1ffbfb4243db286b1dc65a551e8d463d` (`logs/00-pins.log` L30-41) |
| merged = pinned? | yes: merge parents = base + head, stable `git patch-id` `bbe83859052469f875b0b736dd0b6a9a9f65cb36` for base..head and for the merge (`logs/00-pins.log` L9, L34-36); no PR file changed on main since the merge (L37-39) |

Deviations, up front:
- The PR merged while this review ran (head unchanged). Everything is measured on the card pin; the patch-id
  comparison above shows the merge brings exactly this patch.
- FILL-1 .. FILL-5: `git grep 'FILL-[1-5]'` finds no hit at the pin or on main. The specification the PR body
  refers to is not in the repository, so the claims are checked against the PR body text instead.
- The PR's 21 cross-version tests (`#[ignore]`, "requires the reference proposer test binaries") need a second test
  build "of public main" compiled with `PF_FILL_PEER=reference`. The PR ships no recipe for it. `ref.sh` builds one:
  base + `reference.patch` = the PR's test-side files and its three `cfg(test)` hooks, copied verbatim; the block
  selection code stays the base code (`logs/02-ref.log` L7-29). The control test `failed_round_is_as_before` (34 with
  the reference, 52 at head) only passes with that split (`logs/03-tests.log` L82).

## Files

| file | what |
|---|---|
| `pins.sh` | card pins vs live PR/main, one commit on the base, 10-file diffstat, merge check by stable patch-id |
| `build.sh` | git-archive base and head, toolchain + `cargo fetch --locked`, rustfmt and clippy `-D warnings` at head (default and `new-devnet-accounts`), then the `postfiat-node` lib and bin test binaries per pin; cgroup readback, test lists, binary SHA-256 |
| `ref.sh`, `reference.patch` | the reference ("public main") test binaries for the cross-version tests, built from base + the PR's test-side files with `PF_FILL_PEER=reference` |
| `tests.sh` | every test of the groups the PR adds or changes, at base and head, plus the 21 cross-version tests against the reference; per-test new-green / kept-green / new-red / kept-red |
| `edge.sh`, `edge.patch` | review-only tests (never proposed to the PR) in copies of the head and reference workspaces; each prints `EDGE <id> build=<head/ref> ... expected=... actual=... MATCH/DIFF` |
| `fresh-clone.sh` | anonymous clone of this repo at a commit, `sha256sum -c`, anonymous postfiatl1v2 clone (pins, diff, merge patch-id, every line in `cited-lines.tsv`), re-runs `edge.sh` from the clone and compares the EDGE lines with `logs/04-edge.log`, raw URLs 200 + byte-identical, and the posted review |
| `cited-lines.tsv` | every pinned-head `path:line` cited below with the exact line text (checked by `fresh-clone.sh`) |
| `SHA256SUMS` | checksums of every other file in this folder |
| `logs/` | `00-pins.log`, `01-build.log`, `02-ref.log`, `03-tests.log` + `tests-runs/` (per-group output, `results.tsv`), `04-edge.log` + `edge-runs/`, and the fresh-clone transcript |

Reproduce (needs docker and the local `rust:1.95.0-bookworm` image; about 4 h at `CARGO_BUILD_JOBS=1`):

```
git clone https://github.com/postfiatorg/postfiatl1v2.git l1
bash pins.sh l1
bash build.sh l1 SCR OUT
bash ref.sh SCR OUT
bash tests.sh OUT/bin TESTS-OUT SCR 3
bash edge.sh SCR EDGE-OUT
bash fresh-clone.sh <commit of this folder> [<review id>]
```

Every recorded log ends `RESULT fails=0` and `EXIT=0`, and its first line names the commit the scripts were taken
from (`git archive fda9df6ba21b86186f56d070a02268de01028276`, the same script bytes as in this folder: the
`bundle:` header line of each log carries the first 16 hex digits of each script's SHA-256).

## Step 1: build, lint, tests (command-derived counts)

| check | result | log |
|---|---|---|
| container caps | `memory.max=4718592000 memory.swap.max=0 cpu.max=300000 100000` | `01-build.log` L50-53 |
| offline after one locked fetch | `cargo fetch --locked --offline` ok | `01-build.log` L47 |
| `cargo fmt --all -- --check` at head | rc=0 (the output lines are stable-channel warnings about nightly-only rustfmt options) | `01-build.log` L56, L77 |
| clippy `-D warnings`, default features | rc=0, 0 warnings | `01-build.log` L78, L81 |
| clippy `-D warnings`, `new-devnet-accounts` | rc=0, 0 warnings | `01-build.log` L83, L86 |
| test lists | head lib 25 `tests::full_blocks::` tests, base 0; head bin lists `validator_loop::tests::full_blocks_propose`, base does not | `01-build.log` L118-125 |
| reference build | 25 full_blocks tests listed, binaries differ from base and head | `02-ref.log` L44-53 |
| full_blocks (runnable) | head 3 passed, 0 failed, 22 ignored; 3 new-green | `03-tests.log` L13-26 |
| atomic_swap_consensus | base 16/16, head 16/16: 16 kept-green | `03-tests.log` L28-41 |
| mempool_proposals unit tests | base 16/16, head 16/16: 16 kept-green | `03-tests.log` L43-56 |
| validator_loop::tests | base 66 passed + 18 ignored, head 66 passed + 19 ignored: 66 kept-green | `03-tests.log` L58-71 |
| cross-version (xver) | 21 of 21 passed against the reference; 33 child runs ok | `03-tests.log` L73-84 |
| totals | kept-green 98, new-green 24, new-red 0, kept-red 0 (`logs/tests-runs/results.tsv`, 122 rows) | `03-tests.log` L86-89 |

The 25th listed full_blocks test is `historical_proposer`, the child the cross-version tests start; it is not a
test on its own (`03-tests.log` L74).

## Step 2: PR-body claims vs the pinned head

M = `crates/node/src/mempool_proposals.rs`, V = `crates/node/src/validator_loop.rs`,
D = `crates/mempool_dag/src/lib.rs`. Every line is in `cited-lines.tsv`.

| claim | code at the pin | verdict |
|---|---|---|
| first attempt takes the longest prefix that fits | V:3532 `view == 0 && state.consecutive_failures == 0` is the first-attempt flag; M:4563 picks `Search` for it; M:5324-5332 gate; M:5334 binary search from `lo = half` to `hi = selected_count`; M:5357 `(lo, Retry::Fallback(half))` | holds: E1, E2, E5 below; PR test `block_is_full_to_the_last_payment` |
| later attempts unchanged | M:4563 `Half` when not the first attempt; M:4577 `Fallback(n)` is used only if `n < count`, else half as before; the state-growth refusal still halves (M:5252) | holds: xver `failed_round_is_as_before` (reference 34, head 52) |
| other limits unchanged; search only on the regular-byte refusal | M:5328 `exceeds_regular_bytes()`; M:5330 default verification units only; M:5332 no root signature (M:4583) | holds: xver tests; PR test `only_bytes_start_the_search` |
| protected places for account edits | M:5298 `reserved_edits` check unchanged and applied to every candidate, search prefixes included | holds: E4 below; PR test `reserve_is_kept` |
| no block-validity, serialization or wire change | the 10 changed files (`00-pins.log` L18-27) are block selection (M), a test-only `pub(crate)` (`block_state_work.rs`, under `#[cfg(test)]`), a re-export (`lib.rs`), the first-attempt argument (V), tests, and D | holds: xver `old_and_new_accept_each_other` |
| mempool_dag error-string change | D:73 the same text `"batch exceeds regular account byte budget"` is now the `REGULAR_BYTES` constant, D:76 compares it, D:661 returns it (base had the literal inline) | holds: message text identical |
| single-entry admission refusals unchanged | M:315 multi-entry transactions keep the DAG error | holds |
| FILL-1 .. FILL-5 | 0 hits at pin and main | absent (deviation above) |

Notes (none blocking):
1. The binary search trims categories in a fixed order (M:5343-5350: transfers first, offers last), while the
   re-selection with `max_transactions = lo` takes the first `lo` entries in selection order. If the two sets differ,
   `Fallback(half)` still bounds the next attempt, so the result is never below the base result.
2. The non-loop callers (`create_mempool_batch*`, M:4547) now always use `Search`, and the `_retaining_pending`
   wrapper is a first-attempt call (M:4554). This changes CLI/RPC batch creation too; probably intended.
3. The search starts at `lo = half` without checking that `half` fits (M:5334). If it does not, the next attempt
   halves as base did.

## Step 3: review-only edge tests (`edge.patch`, `logs/04-edge.log`)

`edge.patch` adds one test module (`tests/full_blocks_review_edge.rs`, 124 lines) and its `mod` line; it only adds
lines and touches only test files (`04-edge.log` L7-16). It is applied to a copy of the head workspace (edge-head)
and of the reference workspace (edge-ref = base selection code). Both are built and every edge test runs on both.

| case | card item | head | base code (edge-ref) | log |
|---|---|---|---|---|
| E1 | exact limit: 52 entries that fit exactly | 52 of 52, in budget, a prefix | 52 | L33-36, L62-65 |
| E2 | limit + 1: 53 entries | 52 of 53; adding entry 53 breaks the budget, so 52 is the longest fitting prefix | 26 | L37-41, L66-70, L113-115 |
| E3 | oversized first entry | `NotFound: mempool has no valid pending transactions`, the padded entries are removed from the queue (0 left) | same | L42-44, L71-73, L124 |
| E4 | protected place: 69 transfers + an account edit | edit kept, 32 transfers (= base result) | same | L45-49, L74-78 |
| E5 | base vs head packing, 1000 / 69 / 62 entries | 52 / 52 / 52 | 34 / 34 / 31 | L50-59, L79-88, L116-118 |
| E6 | control that passes only with head code linked | passes (52) | fails, actual 34 | L60-61, L89-90, L119-120 |

45 of the 46 EDGE lines MATCH; the only DIFF is the E6 control on edge-ref, which must fail
(`04-edge.log` L89-90, graded L120). `04-edge.log` L126: `RESULT fails=0`.

## Step 4: review

One COMMENT review on PR #976, AI-disclosed, with these results and the reproduction commands. It also cites the
earlier review by bradsbots (id 6588887987) and does not repeat its measurements.

## Step 5: publication

This folder, `SHA256SUMS`, and a fresh anonymous clone transcript (`fresh-clone.sh`) that re-checks the checksums,
the pins, every cited line, re-runs the edge tests from the clone and fetches every file as a raw URL pinned to the
commit.
