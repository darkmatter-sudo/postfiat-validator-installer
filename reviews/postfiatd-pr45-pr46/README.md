# Review: postfiatd PRs #45 and #46 — strict parsing of forced-ledger ranges and gRPC ports

DRAFT — results, clause table and links are filled in from the recorded runs in `logs/` once the capped build
finishes. Nothing below is a result yet.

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

## Clause-to-log table

Each card clause and where its evidence is (log:line filled from the recorded runs; `-` = not yet recorded).

| # | card clause | evidence (file:line) |
|---|---|---|
| S1a | pin base, main, both heads | `logs/*prepare*.log`: - |
| S1b | merge each head onto main, inspect diffs | `logs/*prepare*.log` (merge commit + tree, `git diff --stat`): - |
| S1c | one capped full main build | `logs/*build-main*.log` (`MEM`, `-j1`, final link): - |
| S1d | incremental PR rebuilds | `logs/*merge45*.log`, `logs/*merge46*.log` (`cmake --build` lines): - |
| S2a | #45 base-red / head-green, every requested range case | `logs/*base*.log` vs `logs/*merge45*.log` (`cases45` CHECK rows `1,2`, `1junk,2`, `-1,-1`, `1,,2`): - |
| S2b | #46 base-red / head-green, every requested `grpc_port` case | `logs/*red46*.log` vs `logs/*merge46*.log` (`GrpcPortReview` ROW `50051junk`, `-1`, `65536`): - |
| S3a | adversarial whitespace, plus sign, hex, empty, uint32/uint16 boundaries | same logs, adversarial CHECK/ROW lines: - |
| S3b | >= 2 source mutants per PR, killing test named | `logs/*m45-1*.log`, `*m45-2*`, `*m46-1*`, `*m46-2*` (first mismatching CHECK/ROW): - |
| S4a | `ServerInfo` + `ripple.core.Config` suites at both heads, 0 failures (or base failure reproduced) | `logs/*merge45*.log`, `logs/*merge46*.log`, `logs/*base*.log` (suite summary lines): - |
| S4b | one AI-disclosed COMMENT review per PR | review permalinks: - |
| S5a | scripts, raw logs, `SHA256SUMS` published under `reviews/` | this folder at the pinned commit |
| S5b | anonymous fresh-clone transcript | `logs/*fresh-clone*.log`: - |
| V | all cited URLs HTTP 200 anonymously | `logs/*fresh-clone*.log` (URL lines): - |
