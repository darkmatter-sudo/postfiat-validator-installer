// Scratch probe for postfiatorg/postfiatl1v2 PR #690 (not pushed upstream).
// Copied into wallet-web/src/lib/ of a throwaway copy of the PR head (or of a RED tree)
// and run with `node --test src/lib/pr690-probe.test.js` in a --network none container.
//
// Root-profile recovery CONFIRMATION (status certificate_revealed) with the compact
// activation height A = 20. The filing lands at block_height + 1, so block heights
// 18, 19, 20 file at h-1 = 19 (legacy tag 7), h = 20 (compact tag 10), h+1 = 21 (compact).
// Then: status() unavailable / malformed must fail closed (FastPayRecoveryPendingError)
// with NO submitFastlanePrimary call.
import assert from 'node:assert/strict';
import test from 'node:test';

import { FastPayRecoveryPendingError, TxBuilder } from './tx-builder.js';

const A = 20;
const validators = Array.from({ length: 7 }, (_, i) => ({ validator_id: `v${i}` }));
const committee = { committee_epoch: 1, valid_from_height: 1, new_orders_through_height: 100, validators, quorum: 5 };
const certificate = {
  order: {
    recovery: {
      owner_key_epoch: 1,
      committee_epoch: 1,
      lock_id: 'lock-pr690-probe',
      expires_at_height: 6,
      recovery_closes_at_height: 10,
    },
  },
  votes: validators,
};

function harness({ height, statusImpl }) {
  const log = { submitted: [], confirmCalls: [], filingCalls: [] };
  const rpc = {
    status: statusImpl || (async () => ({
      ok: true,
      result: { block_height: height, fastpay_compact_recovery_activation_height: A },
    })),
    async fastpayRecoveryCommittee() { return { ok: true, result: { committee, height } }; },
    async ownedRecoveryStatus() { return { ok: true, result: { status: 'certificate_revealed' } }; },
    async ownedCancelAttestV3(_o, id) { return { ok: true, result: { validator_id: id } }; },
    async submitFastlanePrimary(json) { log.submitted.push(json); return { ok: true, result: { tx_id: 'probe-id' } }; },
  };
  const wasm = {
    wallet_build_fastpay_recovery_filing(_roster, json, compact) {
      log.filingCalls.push(compact);
      return json;
    },
    wallet_build_fastpay_recovery_confirmation(json, compact) {
      log.confirmCalls.push(compact);
      const tx = JSON.parse(json);
      assert.equal(tx.operation.kind, 'fast_pay_recovery_decision');
      assert.equal(tx.operation.request.cancel_attestations, undefined);
      return compact
        ? JSON.stringify({ operation: { kind: 'fast_pay_compact_recovery_decision', compact: 'BBBB' } })
        : json;
    },
    wallet_transaction_id(_k, json) { return 'probe-id'; },
  };
  const builder = new TxBuilder(rpc, async () => wasm);
  builder.pollReceipt = async tx_id => ({ tx_id, accepted: true, code: 'fastpay_recovery_confirmed' });
  return { builder, log };
}

for (const [blockHeight, label, expectCompact] of [[A - 2, 'h-1', false], [A - 1, 'h', true], [A, 'h+1', true]]) {
  test(`PROBE confirmation filed at ${label} (block_height ${blockHeight}, lands at ${blockHeight + 1}, A=${A})`, async () => {
    const { builder, log } = harness({ height: blockHeight });
    const r = await builder.recoverFastPay({ certificate });
    assert.equal(r.status, 'confirmed_by_recovery');
    assert.equal(log.submitted.length, 1);
    const kind = JSON.parse(log.submitted[0]).operation.kind;
    assert.equal(kind, expectCompact ? 'fast_pay_compact_recovery_decision' : 'fast_pay_recovery_decision');
    assert.deepEqual(log.confirmCalls, [expectCompact]);
    assert.deepEqual(log.filingCalls, []);
    if (!expectCompact) {
      const req = JSON.parse(log.submitted[0]).operation.request;
      assert.equal(req.submitted_at_height, blockHeight + 1);
    }
    console.log(`PROBE ok confirmation ${label}: block_height=${blockHeight} submitted_at=${blockHeight + 1} kind=${kind} confirm(compact)=${JSON.stringify(log.confirmCalls)}`);
  });
}

const unavailable = [
  ['status() ok:false', async () => ({ ok: false, error: { code: 'status_unavailable', message: 'offline' } })],
  ['status() rejects (transport error)', async () => { throw new Error('status transport down'); }],
  ['status() result null', async () => ({ ok: true, result: null })],
  ['status() result without block_height/height', async () => ({ ok: true, result: { fastpay_compact_recovery_activation_height: A } })],
  ['status() block_height as string', async () => ({ ok: true, result: { block_height: '19', fastpay_compact_recovery_activation_height: A } })],
  ['status() activation 0', async () => ({ ok: true, result: { block_height: 19, fastpay_compact_recovery_activation_height: 0 } })],
  ['status() activation as string', async () => ({ ok: true, result: { block_height: 19, fastpay_compact_recovery_activation_height: '20' } })],
];
for (const [label, statusImpl] of unavailable) {
  test(`PROBE fails closed: ${label}`, async () => {
    const { builder, log } = harness({ height: 19, statusImpl });
    let caught;
    await assert.rejects(builder.recoverFastPay({ certificate }), e => { caught = e; return e instanceof FastPayRecoveryPendingError; });
    assert.equal(log.submitted.length, 0, 'nothing may be submitted');
    assert.deepEqual(log.confirmCalls, []);
    console.log(`PROBE ok fails closed (${label}): ${caught.name}: ${caught.message} submitted=${log.submitted.length}`);
  });
}
