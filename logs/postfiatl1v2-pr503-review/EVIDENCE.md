# postfiatl1v2 PR #503: wallet FastPay cancel attestations after a v2 refusal, tested on Linux

This is an independent Linux review of [postfiatorg/postfiatl1v2 PR #503](https://github.com/postfiatorg/postfiatl1v2/pull/503)
("fix(wallet): collect FastPay cancellation attestations after v2 refusal", fixes #378, by citadelculture). It was
prepared by an AI coding agent operated by darkmatter-sudo.

- PR head: `1a111d32e8c09ca38cde4e401cb705cd32246a65`
- Base: `719b949adf682bc5675045b649af1031f095ab7f`
- Current main used for the merge and the Rust cross-check (pinned): `999cfb8218d44376be2cfd4036a4b66e70db5f46`
  (equal to live `origin/main` during the run, L45)
- During the recorded run the PR was open, not merged, head unchanged; GitHub reported `mergeable_state=dirty` (L51-L52).

Every number below comes from `01-review-run.log`, one recorded run of `review-run.sh` started 2026-12-08T03:01:48Z (L1)
and ending with `fails=0` (L449). All installs and tests ran in throwaway `node:22-bookworm-slim` containers
(node v22.23.5, npm 10.9.9, L17): `npm ci` with network, every test run with `--network none`. Scratch clones and
`node_modules` were deleted at the end. The live validator and sentry were only read.

## Files

| file | what |
|---|---|
| `review-run.sh` | the recorded runner: pins, npm ci, full suites, RED/GREEN, merge onto main, edge cases, cross-check, live guard |
| `edge.test.js` | the four pre-declared edge cases; expected results are in its header (printed at L254-L265) |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, `sha256sum -c`, offline changed-file re-derivation, full rerun |
| `01-review-run.log` | the recorded run (redacted: home dir shown as `~`) |
| `02-fresh-clone.log` | `fresh-clone.sh 3ad0ceb...` from an anonymous clone, fails=0 |
| `review-post.sh`, `04-review-body.md`, `04-review-post.log` | step 5: PR re-check, the posted COMMENT review body, API response, anonymous twin, final live state |

## Card clause -> evidence

| clause | evidence (`01-review-run.log`) |
|---|---|
| pin base and head | L43 head, L44 merge-base = base |
| live validator/sentry Id, StartedAt, RestartCount before | L36-L37 (and docker inspect L20-L25) |
| npm ci + `node --test src/lib/*.test.js` at base and head, Node/npm versions | L17; npm ci L86-L94; base 302/302 L96, head 324/324 L98, L99-L101 |
| RED: head tests against base production code, quoted failures | L104 (22 tests, 9 pass, 13 fail), L119-L131 quoted, L132 |
| GREEN: head, the PR's 5-file command | L133-L135 (103/103) |
| compare with PR claims (13 RED, 103/103) | L132, L135: both reproduced exactly |
| merge head onto current main, conflicts | L136-L151 (conflict only in `tx-builder.js`, 2 hunks) |
| rerun the wallet-web suite after the merge | main alone 354/354 L202, L226; merged tree 355/376 L204, PR file 1/22 L229; L251 |
| protocol field cross-check with line citations | L286-L423 (table below) |
| four pre-declared edge cases | L252-L285 (table below) |
| fresh public clone, fails=0 | `02-fresh-clone.log` at pin `3ad0ceb`: L7 pin, `sha256sum -c` all OK, L41 changed-file list identical, L493-L495 rerun fails=0 with the same 23 CHECK and 13 EDGE lines, L504 fails=0 |
| COMMENT review, API twin, final live state, merged/head-change statement | `04-review-post.log`: review [6233775268](https://github.com/postfiatorg/postfiatl1v2/pull/503#pullrequestreview-6233775268) COMMENTED at head (L7-L8), anonymous twin http 200 with body sha256 == `04-review-body.md` (L10-L12), PR open / not merged / head unchanged before and after (L2-L3, L13-L14), live containers unchanged (L16-L23) |

## RED / GREEN

| run | tree | result |
|---|---|---|
| base full suite | base | 302 tests, 302 pass (L96) |
| head full suite | head | 324 tests, 324 pass (L98); exactly the 22 new tests more (L101) |
| RED | base + only `fastpay-cancel-recovery.test.js` (blob = head blob, L82-L84) | 22 tests, 9 pass, **13 fail** (L104) |
| GREEN | head, `fastpay-cancel-recovery` + `tx-builder` + `rpc-client` + `fastpay` + `fastpay-recovery-store` tests | **103/103** (L134) |

Quoted RED failures (L119-L131, first error line of each): test 1 `'client.ownedCancelAttestV3 is not a function'`; tests 2, 3,
10, 21 `'FastPay recovery decision was not accepted: fastpay_recovery_decision_rejected'`; tests 11-17 (mismatched
validator/lock/inputs/domain/epoch/signature/schema) `The validation function is expected to return "true". Received false`
with the caught `FastPayRecoveryPendingError: FastPay recovery decision was not accepted: ...`; test 20 `1 !== 2`
(base never sends a second decision).

## Merge onto current main (`999cfb82`)

- `git merge --no-commit --no-ff 1a111d3` exits 1; the only conflict is `wallet-web/src/lib/tx-builder.js`, 2 hunks (L144-L151).
  Since base, main changed both wallet files in #523, #542 and #568 (L154-L156). Main's side of hunk 1 (L159-L167) already
  collects cancel attestations for root-profile orders before submitting the decision.
- **`rpc-client.js` merges without a conflict but ends up with two `ownedCancelAttestV3` methods** (L170-L183): main's
  3-argument version (#568, sends `attesting_epoch`, L173) and the PR's 2-argument version (L178). In a JS class body the
  later one wins: the probe calls `ownedCancelAttestV3('order', 'v1', 8)` in the merged tree and the request params are
  `{"order_json":"order","validator_id":"v1"}` (L190, L192), so main's root-profile path would silently lose `attesting_epoch`.
  No Rust file on main reads `attesting_epoch` (L421-L423), so the wire effect is nil today, but the override is invisible.
- Suites after the merge (conflict resolved as main's `tx-builder.js`, L185-L188): main alone 354/354 (L202); merged tree
  355/376 (L204), and the 21 failures are exactly the PR's own tests (merged tree, PR file alone 1/22, L229; L251). So
  main's 354 tests do not catch the duplicate method; the PR's tests need its `tx-builder.js` logic ported onto main's.

## Protocol cross-check (wallet at head vs Rust on main `999cfb82`)

| item | wallet (head) | Rust (main) | match |
|---|---|---|---|
| RPC method and params | `rpc-client.js:687-688` `owned_cancel_attest_v3`, `{order_json, validator_id}`, 30 s (log L288-L289) | `rpc_cli.rs:1605-1624` reads `validator_id`, errors if empty, passes the order JSON (L304-L323) | yes |
| attestation schema | `tx-builder.js:395` `'postfiat-fastpay-cancel-attestation-v1'` (L291) | `fastpay_recovery_types.rs:1271` same constant (L337) | yes |
| attestation fields | `tx-builder.js:396-402` validator_id, domain, committee_epoch, lock_id, inputs, signature_hex (L292-L298) | `fastpay_recovery_types.rs:1297-1308` schema, domain, committee_epoch, lock_id, inputs, validator_id, signature_hex (L340-L351) | yes, all 7 fields |
| ordering / types | wallet passes the node's attestation objects through unchanged; compares `domain` with `JSON.stringify` (key order) and `inputs` with `stringifyRpcJson` | both serialized by serde from the same structs (`OwnedCertificateDomain`, `Vec<OwnedObjectRef>`, `u64`), so key order is stable | yes |
| chain-side checks | local: same member, domain, epoch, lock id, inputs, non-empty signature | `owned_transfer_recovery.rs:1745-1749` same domain, epoch, lock id, inputs, distinct `validator_id` (L385-L389), then signatures | wallet is a subset (node verifies signatures) |
| retry trigger | `tx-builder.js:549-550` code `fastpay_recovery_decision_rejected` + `InsufficientQuorum { have: 0, need: N }` (L299-L300) | `owned_transfer.rs:38` `InsufficientQuorum { have: usize, need: usize }` (L364); `owned_transfer_recovery.rs:1734-1736` (L374-L376); `fastlane_primary.rs:449` `format!("FastPay recovery decision rejected: {error:?}")` (L419) | yes: Debug format gives exactly that text |
| retry request | `tx-builder.js:572-573` new `submitted_at_height`, `cancel_attestations` (L301-L302) | `fastpay_recovery_types.rs:1219, 1224-1225` `submitted_at_height: u64`, `cancel_attestations` omitted when empty (L328, L333-L334) | yes; the first (legacy) request keeps its bytes |
| pre-v2 guard | retries only after the v2 `have: 0` refusal | `fastlane_primary.rs:373` rejects attestations before v2 activation (L401) | consistent |

## Pre-declared edge cases (`edge.test.js`, at head)

| case | expected (header, L254-L265) | observed | pass |
|---|---|---|---|
| E1 partial quorum: 2 of 4 attest, 2 refuse | pending `2/3`, 1 submission | L271-L272 | yes |
| E2a duplicate committee member in the roster | pending `non-distinct`, 0 attest calls, 1 submission | L273-L274 | yes |
| E2b an attestation naming another member | not counted twice; retry carries 3 distinct ids | L275 `["v0","v1","v3"]` | yes |
| E3 committee rotation during collection (epoch 7->8; quorum 3->4) | pending `committee changed`, 1 submission | L276-L279 | yes |
| E4a uncertain first receipt (poll timeout) | pending, 1 submission, 0 attest calls | L280-L281 | yes |
| E4b uncertain retry receipt | pending, exactly 2 submissions | L282-L283 | yes |

7/7 (L270, L284-L285).

## Live containers

Before (L36-L37) and after (L445-L446): `postfiatd` and `postfiatd-sentry` have the same container Id, StartedAt and
RestartCount 0 (L447-L448). Both were only read (`docker inspect`, `pft-integrity verify`).

## Deviations

- `main` is pinned to `999cfb82` (the live `origin/main` when the review started, L45) so the merge and the line numbers
  reproduce in the fresh clone; the runner checks the pin is still an ancestor of live main (L46).
- The merged-tree suite resolves the `tx-builder.js` conflict as main's version: a hand port of the PR onto main's new
  root-profile path is the author's design decision, not a reviewer's.

## Statement on merge / head change

PR #503 was open and not merged, with head `1a111d32e8c09ca38cde4e401cb705cd32246a65`, at the start of the recorded run
(`01` L51-L52), right before posting and right after posting the review (`04` L2-L3, L13-L14). It did not merge or change
head during this review.
