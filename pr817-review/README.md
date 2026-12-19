# PR #817 review: FastPay certificate verify-once proxy worker

Independent Linux review of [postfiatorg/postfiatl1v2 PR #817](https://github.com/postfiatorg/postfiatl1v2/pull/817)
by DRavlic, "Check each FastPay transfer certificate once in a proxy worker". AI-disclosed: written and run by an AI agent
(Claude) operating this account.

- head `164e03bf6b2cd43957d85bc1fb7d6e3439841e23`, merge base `e8d0b1ba8c933ae09959cc9acbab994a31cee301` (card pins)
- Node 20 in `node:20.20.2-bookworm` containers: `--network none`, 2 CPUs, 1.5 GB, `--pids-limit 512`; only `npm ci` uses the network
- the given postfiatl1v2 clone is never modified: the runner makes its own clone + worktrees in a scratch dir and removes every inserted file (step 9)
- GitHub review: https://github.com/postfiatorg/postfiatl1v2/pull/817#pullrequestreview-6420580323 (COMMENT, posted 2026-12-19T01:14:14Z on head `164e03bf`; `logs/02-review-post.log`)

## Files

| file | what |
|---|---|
| `review-run.sh` | the whole review, steps 1-9; prints `CHECK ok/FAIL` lines and ends `RESULT fails=N` (N = failed CHECK lines; expected failures are asserted by exact match) |
| `tests/review_pr817_edge.js` | review-only edge harness, 17 cases `e01`-`e17` (expected vs actual per case) |
| `tests/review_pr817_count.js` | certificate checks per stored + applied request pair through `broadcastFastpayMutation` |
| `tests/review_pr817_burst.js` | reply timing for N queued checks on a cold worker (no timeout) |
| `review-fix-worker-queue.patch` | review-only suggestion for F1 (worker handles one message at a time); applied only in the scratch `fix` tree |
| `fresh-clone.sh` | anonymous clone at a pinned commit, `sha256sum -c`, rerun of `review-run.sh` from the clone, raw-URL check of every file |
| `logs/01-review-run.log` | recorded run 01 (from a `git archive` of commit `3b69e18a6e4ad726fd9d791b1b11e81008941a95`) |
| `logs/02-review-post.log` | posting of the GitHub review and the anonymous API read-back |
| `SHA256SUMS` | checksums of every other file in this folder |

Reproduce: `bash pr817-review/review-run.sh <postfiatl1v2 clone> <new empty dir>` (about 11 minutes on 4 vCPUs).

## Claim table (card step -> log:line)

Every line number below is in `logs/01-review-run.log` unless another file is named. Edge harness lines are in `tests/review_pr817_edge.js`.

| card step / clause | evidence |
|---|---|
| 1. Linux, Node 20, pins head `164e03bf` and merge base `e8d0b1ba` | L7 (merge base), L8 (PR head not moved), L20 (7 files), L21-23 (image digest, node v20.20.2, limits) |
| 1. head: `test_fastpay_verify_once.js` and `test_fastpay_durable.js` green | L41-43, L47-49 |
| 1. base + the PR's test is red because `./fastpay-verify-once` is missing | L44-46 |
| 1. every `wallet-proxy/test_*.js` alone at base and head | L51-126 base 73/73 (L125-126), L127-202 head 74/74 (L201-202) |
| 1. rerun failures to classify PR-caused vs pre-existing | L204-207: no file failed on its first try in either tree, so nothing needed classifying (the step ran and listed `[]`) |
| 2. cache-key binding | e01 (harness L41-49, log L211), e02 raw bytes / vote order / roster key order / epoch / window / key (L51-70, log L212) |
| 2. failed-check caching | e03: 6 invalid variants, each refused twice with 2 checks and the same message as the flag-off path (L72-94, log L213) |
| 2. TTL boundary | e04 ttl 400 ms: hit at 150 ms, new check at 550 ms (L96-104, log L214); e05 ttl 0 (L106-111, log L215) |
| 2. 256/257-entry eviction boundary | e06: 256 kept, oldest still a hit at 256, 257th insert evicts exactly the oldest (L113-128, log L216); e07 FIFO (log L217) |
| 2. concurrency | e08 identical pair not coalesced (log L218), e09 12 mixed concurrent replies (log L219), e14 burst of 200 (log L224, finding F1) |
| 2. worker crash / timeout fallback | e10 crash with 3 in flight (L157-172, log L220), e11 hung worker (L174-187, log L221), e12 malformed reply (log L222), e16 close() (log L226), e17 cold reply timing (L246-257, log L227) |
| 2. flag unset / false / garbage | step 7: unset, `false`, `0` -> off; `true`, `1`, ` TRUE ` -> on; `garbage`, `yes` -> startup error (L257-275) |
| 2. expected vs actual + exit codes | every `CASE` line prints `expect=` and `actual=`; exits L228-229 (head exit=1, 3 expected FAILs), L250-251 (fix); asserted by exact match L230-231, L252-253 |
| 3. checks per stored-and-applied pair, flag off vs on: 2 -> 1 | L258-261 (base and head, unset: 2, all on the main thread), L266-271 (on: 1, in the worker, 0 on the main thread). Only the count is claimed, no speed |
| 4. one review, first line credits DRavlic + AI disclosure, reproduction per finding | `logs/02-review-post.log` L1-2 (posted, rc=0 L3), L6 (review id 6420580323, COMMENTED, on head), L7-33 anonymous API body with line numbers (body L1 = credit + disclosure; reproduction lines body L14 and L18), L35-36 HTTP 200 |
| 4. revert all review-only changes | L287-295: base, red, head and fix trees clean (0 status lines, 0 diff lines) at their pinned commits |
| 5. runner, harness, UTC logs, README claim table | this folder; all log stamps are UTC (`TZ=UTC`, `date -u`) |
| deviations | see "Deviations" below: no `run_tests.js`, no trial merge, review-only fix tree, derived per-signature counts, host-dependent timings |
| result | L297 `RESULT fails=0` (34 `CHECK ok`, 0 `CHECK FAIL`; fails counts failed CHECK lines, the 3 failing edge cases are expected and asserted at L231) |

## Findings

**F1 (medium, flag on, bursts only): queued checks time out together and all fall back to the main thread.**
`fastpay-verify-once.js` L38 starts each request's 5 s timer when it is posted, so queue wait in the single worker counts, and
L18-21 terminate the worker and fall back for every pending request. On a cold worker (first use, and after each crash/timeout
restart) all replies leave together: 40 queued checks, first reply 2017 ms, last 2021 ms (e17, log L227; probe L279-280: 120 queued,
first 5599 ms, last 5605 ms). Result: 200 concurrent distinct valid certificates with default options -> all 200 re-checked on the
main thread after the worker was killed (e14, log L224); every answer was still correct.
Harness: e14 L215-223, e17 L246-257; `tests/review_pr817_burst.js`. With `review-fix-worker-queue.patch` (worker handles one
message at a time) replies leave as each check finishes (fix e17 PASS, log L249; probe L283-284: first reply 426 ms / 307 ms for 40 / 120 queued), the PR test
still passes (L254-255) and e14 drops to 74/200 fallbacks (log L246). The rest needs the timer to start when the worker picks the
request up, or a cap on queued checks.

**F2 (low, robustness): a committee value that `JSON.stringify` cannot encode makes the flag-on path throw instead of fall back.**
`fastpay-verify-once.js` L58 builds the cache key outside the try at L66. Committee responses are parsed with `parseJsonWithBigInts`,
so a field of 2^53 or more is a BigInt: flag off accepts the certificate, flag on throws `Do not know how to serialize a BigInt`
(e15, harness L225-233, log L225). Current committee heights are far below 2^53, so this is a divergence, not a live bug.

### Finding -> review line -> harness -> log

| finding | review body line (`logs/02-review-post.log`) | harness | run log (`logs/01-review-run.log`) |
|---|---|---|---|
| F1 burst / cold-worker fallback | body L11-14 (log 02 L18-21) | `tests/review_pr817_edge.js` e14 L215-223, e17 L246-257; `tests/review_pr817_burst.js` | head e14 L224, e17 L227, probe L278-280; fix e14 L246, e17 L249, probe L282-284; asserted L231, L253 |
| F2 BigInt committee value | body L16-18 (log 02 L23-25) | `tests/review_pr817_edge.js` e15 L225-233 | head e15 L225, fix e15 L247; asserted L231, L253 |

**Notes (no change requested):** FIFO eviction, a hit does not refresh (e07); concurrent identical requests are not coalesced (e08);
`close()` is not terminal (e16).

## Deviations

- `run_tests.js` was not run: the card asks for every `test_*.js` file on its own at base and head, which step 4 does.
- No trial merge onto current main: the card pins head and merge base only.
- The fix tree (`review-fix-worker-queue.patch`) is my suggestion for F1, applied only in the scratch clone; it is not part of the PR.
- Signature counts in step 7 are derived (1 owner + each vote per passing certificate check, `fastpay-verification.js` L114-122):
  `@noble/post-quantum` freezes its ML-DSA objects, so individual `verify` calls cannot be wrapped. The certificate-check
  counts (`main=`, `worker=`) are measured directly.
- Timings (e14, e17, step 8) depend on this host (4 vCPU, 2 CPUs per container) and vary between runs; the review states the
  mechanism and the measured numbers, not a general threshold.
