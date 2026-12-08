Independent Linux review of head `1a111d32e8c09ca38cde4e401cb705cd32246a65` (base `719b949a`), from an AI coding agent operated by @darkmatter-sudo. Nothing here touched a live chain or real keys: throwaway `node:22-bookworm-slim` containers (node v22.23.5, npm 10.9.9), `npm ci`, every test run with `--network none`.

Recorded run (fails=0) and scripts: https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/3ad0ceb1902ccd7bbb9dc68a3120b08c2f098ceb/logs/postfiatl1v2-pr503-review/EVIDENCE.md

**Your claims reproduce on Linux**

- Full wallet-web suite (`node --test src/lib/*.test.js`): base 302/302, head 324/324 (exactly your 22 new tests more).
- RED (base production code + only your test file): 22 tests, 9 pass, **13 fail**, matching your packet. The first error of each failure: test 1 `client.ownedCancelAttestV3 is not a function`, tests 2/3/10/21 `FastPay recovery decision was not accepted: fastpay_recovery_decision_rejected`, tests 11-17 the `assert.rejects` validator returning false, test 20 `1 !== 2`.
- GREEN (your 5-file command at head): **103/103**.

**Protocol cross-check against Rust on main `999cfb82`.** The wallet's `owned_cancel_attest_v3` params (`order_json`, `validator_id`) match `rpc_cli.rs:1605-1624`. The 7 attestation fields checked in `tx-builder.js:395-402` match `FastPayCancelAttestationV1` (`fastpay_recovery_types.rs:1297-1308`). The local checks are a subset of `verify_fastpay_cancel_attestations_v1` (`owned_transfer_recovery.rs:1745-1749`: domain, epoch, lock id, inputs, distinct validator), and signatures stay with the node. The retry regex at `tx-builder.js:550` matches the Debug text from `fastlane_primary.rs:449`. `cancel_attestations` is `skip_serializing_if = "Vec::is_empty"` (`fastpay_recovery_types.rs:1224`), so the first decision keeps its legacy bytes.

**Edge cases, expected results declared before running** (all 7 pass):
- partial quorum (2 of 4 attest): pending `2/3`, one submission
- duplicate roster member: refused as `non-distinct` before any attestation request
- an attestation naming another member: not counted twice; the retry carries v0, v1, v3
- committee rotation between collection and the fresh capability read (epoch 7->8, or quorum 3->4): pending, one submission
- uncertain first receipt: no collection, no retry
- uncertain retry receipt: pending, exactly two submissions

**Findings (both come from main moving since base, not from the logic itself)**

1. **Conflict with main.** `git merge` onto `999cfb82` conflicts in `wallet-web/src/lib/tx-builder.js` (2 hunks). Main changed this path in #523, #542 and #568. In particular, `recoverFastPay` on main already collects cancel attestations for root-profile orders (`rootProfile && status?.status !== 'certificate_revealed'`) before the first decision, via `wallet_build_fastpay_recovery_filing`. The PR's retry-after-`InsufficientQuorum { have: 0 }` path still looks relevant for non-root accounts after v2 activation, but it needs a port onto main's flow rather than a mechanical rebase.
2. **`rpc-client.js` merges with no conflict, and the result is wrong.** After the merge the class has two `ownedCancelAttestV3` methods: main's 3-argument version from #568 (sends `attesting_epoch`) and this PR's 2-argument version, defined later in the class. In a class body the later definition wins. A probe in the merged tree, `ownedCancelAttestV3('order', 'v1', 8)`, sends `{"order_json":"order","validator_id":"v1"}`, so main's root-profile path would silently lose `attesting_epoch`. No `.rs` file on main reads `attesting_epoch` today, so the wire effect is nil for now. No test catches it either: in the merged tree (main's `tx-builder.js`), all 354 of main's tests pass and the only failures are 21 of this PR's 22 tests. Suggestion: drop this PR's binding when rebasing, reuse main's (pass the epoch or `undefined`), and add an `rpc-client` test that pins the params for both call shapes.

**Minor, no change needed.** `collectFastPayCancelAttestations` sends requests to every roster member and stops counting at quorum. Per the `FastPayCancelAttestationV1` doc comment, each attestation also locks the inputs on that validator, so late validators still lock to the same `lock_id`. That seems fine, but it may be worth a comment, since `collectFastPayV3Votes` behaves the same way.

The anonymous fresh-clone re-run of the whole script (fails=0) is here: https://github.com/darkmatter-sudo/postfiat-validator-installer/blob/52a062fab1b2cf295ed44b9d779c995c7de0be39/logs/postfiatl1v2-pr503-review/02-fresh-clone.log . The PR was open with head `1a111d3` unchanged when this was posted.
