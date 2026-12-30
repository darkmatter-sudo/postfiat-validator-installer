# Review: postfiatd PRs #45 and #46 — strict parsing of forced-ledger ranges and gRPC ports

Independent build-and-test review of [postfiatorg/postfiatd PR #45](https://github.com/postfiatorg/postfiatd/pull/45)
(`--force_ledger_present_range` parsing) and [PR #46](https://github.com/postfiatorg/postfiatd/pull/46)
(`[port_grpc]` port parsing). Everything runs in a throwaway Ubuntu 24.04 container capped by memory and jobs
(`MEM`, default 4500m, `-j1`), with `--network none` for every test run. The live validator and sentry are not used.

Prepared with AI assistance (Claude) for the account darkmatter-sudo.

## Pins

| item | value |
|---|---|
| base | `e395f28259ba8174c56fb2956683fb1ed4b952ba` |
| main | `0085a1ff885d6a446369cf73a4430f75af22be55` |
| PR #45 head | `55ccc0ac286ce884cc4b04bf5546139b954c5d36` |
| PR #46 head | `a0c9520c6212b31ac2114815fccb864cd6732032` |

## Files

| file | what |
|---|---|
| `Dockerfile` | throwaway Ubuntu 24.04 build image (mirrors `.github/workflows/pr-check.yml`) |
| `build.sh`, `run-build.sh` | capped full build of main inside the container |
| `review-run.sh` | per-variant runner: real `git merge` of each PR head onto main, swap only the PR's files, incremental rebuild, checks; ends `RESULT variant=<v> PASS\|FAIL` |
| `test-variant.sh` | in-container part of `review-run.sh` |
| `cases45.sh` | every requested and adversarial `--force_ledger_present_range` case with expected accept/reject |
| `GrpcPortReview_test.cpp` | review-only ServerInfo test with the requested and adversarial `grpc_port` cases |
| `mutants/` | 2 source mutants per PR (`m45-1`, `m45-2`, `m46-1`, `m46-2`) |
| `fresh-clone.sh` | anonymous check: clone this repo at the pinned commit, `sha256sum -c`, clone postfiatd, re-do both merges and compare trees with the recorded `prepare` log, raw URLs 200 + byte-identical, both reviews COMMENTED on the pinned heads |
| `SHA256SUMS` | checksums of every other file in this folder |
| `logs/` | recorded runs |

## Variants

`base`, `red46`, `merge45`, `m45-1`, `m45-2`, `merge46`, `m46-1`, `m46-2` (see `review-run.sh` header).

Regression suites (card step 4) at base and both merged heads: `ServerInfo` (rpc) and `ripple.core.Config` (config
parsing, the only beast suite under `src/test/core` that reads `[port_grpc]`); at the #46 head the `cases45.sh` table also
runs with base expectations, since `Main.cpp` there is main's.

## Results (recorded 2026-12-29T23:42Z-23:59Z, installer commit `0eb226a870b37793d5a26e0cb0417a75787d44d0`)

All 9 recorded runs end `RESULT ... PASS` / `rc=0`: every check matched its expectation, including the expected
failures (base-red runs and mutants). Test time after the build: 17.5 min in total (23:42:06Z-23:59:34Z), well inside
the ~6 h budget.

| log | variant | result |
|---|---|---|
| `logs/00-build-main.log` | capped full build of main 0085a1ff (`mem_limit_bytes=4718592000`, `JOBS=1`) | `build_rc=0` L7540, end rc=0 L7543 |
| `logs/10-prepare.log` | real `git merge --no-ff` of each head onto main | merge45 tree `5f2bc8c4` L5, merge46 tree `56ee98d1` L7 |
| `logs/11-base.log` | main + PR #45's CLI test, review tables with base expectations | 5/5 checks matched L499 |
| `logs/12-red46.log` | main + PR #46's `ServerInfo_test.cpp` | PR test red: 3 failures at `ServerInfo_test.cpp(194)` L41-48 |
| `logs/13-merge45.log` | merge of #45 | 4/4 matched L105 |
| `logs/14-m45-1.log` | #45 mutant: `parsed != end` check removed | killed, L55 + L60/L67/L68 |
| `logs/15-m45-2.log` | #45 mutant: empty parts skipped again | killed, L56 + L63 |
| `logs/16-merge46.log` | merge of #46 | 4/4 matched L142 |
| `logs/17-m46-1.log` | #46 mutant: `lexicalCastThrow<std::uint32_t>` | killed, L50-51 + L60/L79 |
| `logs/18-m46-2.log` | #46 mutant: back to `std::stoi` | killed, L51-52 + 8 ROW mismatches L57-84 |

### PR #45 `--force_ledger_present_range` (`cases45.sh`, real binary, `--network none`)

The range parse runs before the trap-option guard, so `ACCEPT` = the run reaches "Cannot use trap option without
replay option" and `REJECT` = the run stops on the range error (both exit 255).

| value | base (`11-base.log`) | head (`13-merge45.log`) |
|---|---|---|
| `1,2` (card) | ACCEPT L420 | ACCEPT L60 |
| `1junk,2` (card) | ACCEPT L421 | REJECT L61 |
| `-1,-1` (card) | ACCEPT L422 | REJECT L62 |
| `1,,2` (card) | ACCEPT L423 | REJECT L63 |
| 15 adversarial rows (whitespace, `+1`, `0x10`, `1e3`, empty, `,`, 3 parts, reversed, `-0`, uint32 max and max+1, tab) | L424-438 | L64-78 |

PR #45's own `force_ledger_present_range_cli_test.py`: red on base (3 assertion failures, one per card case,
L385-416), green at head (`Ran 2 tests` / `OK`, `13-merge45.log` L53-56).

### PR #46 `[port_grpc] port` (PR's `ServerInfo` test + review-only `GrpcPortReview` table)

| value | base (`11-base.log`) | head (`16-merge46.log`) |
|---|---|---|
| `50051junk` (card) | binds 50051 L471 | REJECT L107 |
| `-1` (card) | binds 65535 L472 | REJECT L109 |
| `65536` (card) | ephemeral port L473 | REJECT L111 |
| 16 adversarial rows (`0`, `65535`, `050051`, `+50051`, `++50051`, `0x1f`, `1e4`, `-0`, `abc`, `99999999999`, `131073`, padded, comment, `50 051`, empty) | L474-492 | L112-135 |

PR #46's `ServerInfo` test: 3 failures on main (`12-red46.log` L41-48), 0 failures at head (L59).

### Regression suites (card step 4)

| suite | base | #45 head | #46 head |
|---|---|---|---|
| `ripple.rpc.ServerInfo` | 79 tests, 0 failures (`11-base` L448) | 79 tests, 0 failures (`13-merge45` L86) | 82 tests, 0 failures (`16-merge46` L59) |
| `ripple.core.Config` | 309 tests, 0 failures (L465) | 309 tests, 0 failures (L103) | 309 tests, 0 failures (L76) |

No failure was present on main, so none needed separate reproduction.

### Findings (non-blocking, both PRs do what they claim)

1. #46: `+50051` and `050051` are still accepted: the server starts, and the `[port_grpc]` port value read back after
   startup (the value `server_info` reports) stays as written, `+50051` / `050051` (`16-merge46.log` L115-116; same on
   base, `11-base.log` L477-478). `server_info` copies that string (`src/xrpld/app/misc/NetworkOPs.cpp` L3029-3033 at main), and
   `fixConfigPorts()` only rewrites it when `lexicalCast<std::uint16_t>` gives 0 (`src/xrpld/app/main/Application.cpp` L2280).
   #45 rejects `+1,2` (`13-merge45.log` L67), so the two PRs treat a leading `+` differently.
2. #46: `port = 0` still starts gRPC on an OS-chosen port on both base and head (L476 / L114). This is unchanged
   behaviour; noted only because the PR is about rejecting unusable ports.
3. Both: an empty `port =` line is dropped by the config parser, so gRPC is silently disabled (NOGRPC, L492 / L135).
   Unchanged by the PR.

## Deviations

- The full main build was interrupted by an unplanned power loss of the build host at 29% and resumed with the same
  parameters (`logs/00-build-main.log` L6429-6430; objects written in the last minutes before the power loss were
  deleted first). One continuous log, one final `build_rc=0`.
- `fresh-clone.sh` does not rebuild postfiatd (hours at `-j1`); it proves the published bundle is intact and that a
  real merge of each pinned head onto main today gives the same trees the recorded runs were built from.

## Clause-to-log table

| # | card clause | evidence (file:line) |
|---|---|---|
| S1a | pin base, main, both heads | Pins table above; `logs/10-prepare.log` L3 (main), L5/L7 (`pr_head=` both heads); base checked as ancestor of main in `logs/fresh-clone.log` section B |
| S1b | merge each head onto main, inspect diffs | `logs/10-prepare.log` L5-8 (merge commit, tree, files vs main); `merge-check ... differing=0` in `13-merge45.log` L16, `16-merge46.log` L17 |
| S1c | one capped full main build | `logs/00-build-main.log` L14 (`JOBS=1 mem_limit_bytes=4718592000`), L5801-5802 (link/ggc caps), L7513 (link), L7540 (`build_rc=0`), L7543 (end rc=0) |
| S1d | incremental PR rebuilds | `13-merge45.log` L43-45, `16-merge46.log` L43-46 (only PR-touched objects + link) |
| S2a | #45 base-red / head-green, every requested range case | `11-base.log` L416, L420-423 vs `13-merge45.log` L56, L60-63 |
| S2b | #46 base-red / head-green, every requested `grpc_port` case via ServerInfo | `12-red46.log` L41-49 vs `16-merge46.log` L59-60; values `11-base.log` L471-473 vs `16-merge46.log` L107-111 |
| S3a | adversarial whitespace, plus sign, hex, empty, uint32/uint16 boundaries | `11-base.log` L424-438, L474-492; `13-merge45.log` L64-78; `16-merge46.log` L112-135 |
| S3b | >= 2 source mutants per PR, killing test named | `14-m45-1.log` L55, L60, L67-68; `15-m45-2.log` L56, L63; `17-m46-1.log` L50-51, L60, L79; `18-m46-2.log` L51-52, L57-84 |
| S4a | `ServerInfo` + `ripple.core.Config` at both heads, 0 failures | `13-merge45.log` L86, L103; `16-merge46.log` L59, L76; base `11-base.log` L448, L465 |
| S4b | one AI-disclosed COMMENT review per PR | `logs/fresh-clone.log` section D (state=COMMENTED, commit_id = pinned head, body) |
| S5a | scripts, raw logs, `SHA256SUMS` under `reviews/` | this folder; `logs/fresh-clone.log` section A (`sha256sum -c`) |
| S5b | anonymous fresh-clone transcript | `logs/fresh-clone.log` |
| V | all cited URLs HTTP 200 anonymously | `logs/fresh-clone.log` sections C and D |

## Reproduce

```bash
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git && cd postfiat-validator-installer/reviews/postfiatd-pr45-pr46
bash run-build.sh <postfiatd-worktree-at-main> <conan-cache-dir>        # capped full build (hours at -j1)
bash review-run.sh <worktree> <conan-cache-dir> prepare
for v in base red46 merge45 m45-1 m45-2 merge46 m46-1 m46-2; do bash review-run.sh <worktree> <conan-cache-dir> $v; done
bash fresh-clone.sh <commit-sha> [<review id #45> <review id #46>]     # anonymous bundle check, no rebuild
```
