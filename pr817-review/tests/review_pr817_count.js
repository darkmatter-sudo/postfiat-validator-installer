'use strict';
// Review-only harness for postfiatl1v2 PR #817 (card step 3): counts certificate checks for one
// stored (return_on_durable_enqueue) + applied request pair through the real proxy path.
// Reads FASTPAY_VERIFY_ONCE_ENABLED from the environment like server.js. Prints one COUNT line.
// Copied into wallet-proxy/ only for the run, then removed (review-run.sh).
const assert = require('node:assert/strict');
const { once } = require('node:events');
const fs = require('node:fs');
const net = require('node:net');
const { join } = require('node:path');
const { tmpdir } = require('node:os');
const { Worker } = require('node:worker_threads');
const fixture = require('./fixtures/fastpay-transfer');

async function main() {
  const { roster, acks, cert, certificate_digest } = await fixture();
  const dir = fs.mkdtempSync(join(tmpdir(), 'pr817-count-'));
  const servers = [], fleet = [];
  for (const { validator_id } of roster.validators) {
    const index = fleet.length;
    const server = net.createServer(socket => {
      let line = '';
      socket.on('data', chunk => {
        line += chunk;
        if (!line.includes('\n')) return;
        const { method, id } = JSON.parse(line);
        let result;
        if (method === 'status') result = { validator_id, block_height: 4, state_root: 'root', block_tip_hash: 'tip' };
        else if (method === 'fastpay_recovery_committee') {
          result = { schema: 'postfiat-fastpay-recovery-committee-v1', active: true, committee: roster };
        } else result = acks[index];
        socket.end(JSON.stringify({ id, ok: true, result }) + '\n');
      });
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    servers.push(server);
    fleet.push(validator_id + '=127.0.0.1:' + server.address().port);
  }
  Object.assign(process.env, { RPC_FLEET: fleet.join(','), FASTPAY_CERTIFICATE_OUTBOX_PATH: join(dir, 'outbox'),
    ENABLE_UPSTREAM_KEEPALIVE: 'false', FASTPAY_CERTIFY_ENABLED: 'true', FASTPAY_OUTBOX_WAL_ENABLED: 'true' });
  // counters: certificate checks on the main thread (verifyTransfer) and in the worker (one postMessage per
  // check), and receipt checks (validAck calls). @noble's ML-DSA objects are frozen, so per-signature counts are
  // derived: a passing certificate check verifies 1 owner + every vote signature (fastpay-verification.js L114-122).
  const n = { main_cert_checks: 0, worker_cert_checks: 0, ack_checks: 0 };
  const verification = require('./fastpay-verification');
  const countAcks = proof => {
    const validAck = proof.validAck;
    return { ...proof, validAck: a => { n.ack_checks++; return validAck(a); } };
  };
  const original = verification.verifyTransfer;
  verification.verifyTransfer = async (...args) => { n.main_cert_checks++; return countAcks(await original(...args)); };
  const proofOf = verification.transferProof;
  verification.transferProof = (...args) => countAcks(proofOf(...args));
  const post = Worker.prototype.postMessage;
  Worker.prototype.postMessage = function (...args) { n.worker_cert_checks++; return post.apply(this, args); };
  const enabled = require('./boolean-env').parseBooleanEnv('FASTPAY_VERIFY_ONCE_ENABLED', false);
  const proxy = require('./server');
  const send = early => proxy.broadcastFastpayMutation({
    version: 'postfiat-local-rpc-v1', method: 'owned_apply_v3', id: 'count',
    params: { cert_json: JSON.stringify(cert), ...(early && { return_on_durable_enqueue: true }) },
  });
  try {
    const stored = await send(true);
    assert.equal(stored.result.certificate_digest, certificate_digest);
    const afterStored = { ...n };
    const applied = await send(false);
    assert(applied.result.apply_acknowledgements.length >= roster.quorum);
    const total = n.main_cert_checks + n.worker_cert_checks;
    console.log(`COUNT flag=${JSON.stringify(process.env.FASTPAY_VERIFY_ONCE_ENABLED ?? null)} enabled=${enabled}`
      + ` cert_checks_per_pair=${total} main=${n.main_cert_checks} worker=${n.worker_cert_checks}`
      + ` stored_only=${afterStored.main_cert_checks + afterStored.worker_cert_checks}`
      + ` main_owner_vote_sig_verifies=${n.main_cert_checks * (1 + cert.votes.length)}`
      + ` worker_owner_vote_sig_verifies=${n.worker_cert_checks * (1 + cert.votes.length)} ack_checks=${n.ack_checks}`
      + ` votes=${cert.votes.length} acks=${applied.result.apply_acknowledgements.length}`);
  } finally {
    proxy.stopUpstreamRpc();
    servers.forEach(s => s.close());
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
main().catch(e => { console.error(e); process.exit(1); });
