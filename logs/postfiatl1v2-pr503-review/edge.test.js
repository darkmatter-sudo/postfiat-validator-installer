// Pre-declared edge cases for postfiatl1v2 PR #503 (task_9851), written before the recorded run.
// Copied next to tx-builder.js in a scratch tree; all RPC responses are synthetic (no network, no keys).
// EXPECT (each test asserts exactly this):
//   E1 partial quorum: 2 of 4 validators attest, 2 refuse -> FastPayRecoveryPendingError '2/3', 1 submission
//   E2a duplicate roster member (v1 listed twice) -> pending 'non-distinct', 0 attest calls, 1 submission
//   E2b two validators return an attestation naming the same member -> counted once, quorum 3 still met
//       from distinct members, retry carries 3 distinct validator_ids
//   E3 committee rotation between collection and the fresh capability read (epoch 7 -> 8)
//       -> pending 'committee changed', 1 submission; quorum change 3 -> 4 -> same
//   E4 uncertain receipt: first receipt null (poll timeout) -> pending, 1 submission, 0 attest calls;
//       retry receipt null -> pending, exactly 2 submissions (no third)
import assert from 'node:assert/strict';
import test from 'node:test';
import { TxBuilder } from './tx-builder.js';

const domain = { schema: 'postfiat-owned-certificate-domain-v3', chain_id: 'synthetic',
  genesis_hash: 'a'.repeat(96), protocol_version: 1, registry_id: 'b'.repeat(96) };
const roster = () => Array.from({ length: 4 }, (_, i) => ({ node_id: `v${i}`, public_key_hex: `${i + 1}`.repeat(64) }));
const missingQuorum = { accepted: false, code: 'fastpay_recovery_decision_rejected',
  message: 'FastPay recovery decision rejected: InsufficientQuorum { have: 0, need: 3 }' };
const cancelled = { accepted: true, code: 'fastpay_recovery_cancelled' };

function fixture() {
  const order = { domain, inputs: [{ id: 'synthetic-object', version: 1 }],
    recovery: { lock_id: 'c'.repeat(96), committee_epoch: 7, expires_at_height: 110, recovery_closes_at_height: 120 } };
  const signedOrder = { operation: 'transfer', signed_order: { order, owner_pubkey_hex: 'k', owner_signature_hex: 's' } };
  const caps = { schema: 'postfiat-fastpay-recovery-capabilities-v1', domain, committee_epoch: 7,
    current_height: 120, validator_count: 4, quorum: 3 };
  const f = { caps, signedOrder, submissions: [], attestCalls: [], receipts: [missingQuorum, cancelled], validators: roster(), capReads: 0 };
  f.rpc = {
    async ownedRecoveryCapabilities() { f.capReads += 1; f.onCaps?.(f.capReads); return { ok: true, result: { ...f.caps } }; },
    async ownedRecoveryStatus() { return { ok: true, result: { status: 'open_or_unknown' } }; },
    async validators() { return { ok: true, result: { validators: f.validators } }; },
    async ownedCancelAttestV3(json, id) {
      f.attestCalls.push(id);
      return { ok: true, result: { schema: 'postfiat-fastpay-cancel-attestation-v1', domain: f.caps.domain,
        committee_epoch: f.caps.committee_epoch, lock_id: order.recovery.lock_id, inputs: order.inputs,
        validator_id: id, signature_hex: 'aa' } };
    },
    async submitFastlanePrimary(json) { f.submissions.push(JSON.parse(json)); return { ok: true, result: { tx_id: `t${f.submissions.length}` } }; },
  };
  f.builder = new TxBuilder(f.rpc, async () => { throw new Error('must not sign'); });
  f.builder.pollReceipt = async () => f.receipts.shift();
  f.run = () => f.builder.recoverFastPay({ signed_order: signedOrder });
  return f;
}
const pending = re => e => { console.log(`EDGE-ERROR ${e?.code} ${e?.message}`); return e?.code === 'fastpay_recovery_pending' && re.test(e.message); };
const report = (name, f) => console.log(`EDGE ${name} submissions=${f.submissions.length} attestCalls=${f.attestCalls.length}`
  + ` retryAttestations=${JSON.stringify(f.submissions[1]?.operation.request.cancel_attestations?.map(a => a.validator_id) ?? null)}`);

test('E1 partial quorum stays pending and never submits partial attestations', async () => {
  const f = fixture(); const orig = f.rpc.ownedCancelAttestV3;
  f.rpc.ownedCancelAttestV3 = async (j, id) => (id === 'v0' || id === 'v1') ? orig(j, id)
    : { ok: false, error: { message: `synthetic refusal ${id}` } };
  await assert.rejects(f.run(), pending(/2\/3 attestations/)); report('E1', f);
  assert.equal(f.submissions.length, 1);
});

test('E2a duplicate roster member is refused before any attestation request', async () => {
  const f = fixture(); f.validators = [...roster().slice(0, 3), { node_id: 'v1', public_key_hex: '9'.repeat(64) }];
  await assert.rejects(f.run(), pending(/non-distinct/)); report('E2a', f);
  assert.equal(f.attestCalls.length, 0); assert.equal(f.submissions.length, 1);
});

test('E2b an attestation naming another member is not counted twice', async () => {
  const f = fixture(); const orig = f.rpc.ownedCancelAttestV3;
  f.rpc.ownedCancelAttestV3 = async (j, id) => { const r = await orig(j, id); if (id === 'v2') r.result.validator_id = 'v1'; return r; };
  const out = await f.run(); report('E2b', f);
  assert.equal(out.status, 'cancelled');
  const ids = f.submissions[1].operation.request.cancel_attestations.map(a => a.validator_id);
  assert.equal(ids.length, 3); assert.equal(new Set(ids).size, 3); assert.ok(!ids.includes('v2') || ids.filter(i => i === 'v1').length === 1);
});

for (const [label, mutate, extra] of [['epoch 7->8', c => { c.committee_epoch = 8; }, ''], ['quorum 3->4', c => { c.quorum = 4; }, '']]) {
  test(`E3 committee rotation (${label}) between collection and the fresh read stays pending`, async () => {
    const f = fixture();
    f.onCaps = n => { if (n === 3) mutate(f.caps); }; // read 1 = decision, 2 = collection, 3 = fresh re-read
    await assert.rejects(f.run(), pending(/committee changed/)); report(`E3 ${label}${extra}`, f);
    assert.equal(f.submissions.length, 1); assert.equal(f.attestCalls.length >= 3, true);
  });
}

test('E4a uncertain first receipt (timeout) does not collect or retry', async () => {
  const f = fixture(); f.receipts.splice(0, 2, null);
  await assert.rejects(f.run(), pending(/./)); report('E4a', f);
  assert.equal(f.submissions.length, 1); assert.equal(f.attestCalls.length, 0);
});

test('E4b uncertain retry receipt stays pending with exactly two submissions', async () => {
  const f = fixture(); f.receipts.splice(0, 2, missingQuorum, null);
  await assert.rejects(f.run(), pending(/./)); report('E4b', f);
  assert.equal(f.submissions.length, 2);
});
