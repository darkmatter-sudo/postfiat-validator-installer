'use strict';
// Read every message of a gen54.js matrix with one tree's JavaScript openEnvelope (default options: real
// ML-DSA-65 verify, sender check on, CEK commitment required) and real X-Wing decapsulation.
// Prints one "ROW <id> <vis> <hs> <es> <wrap> js <opens|refuses> <error>" line per message.
// Usage: node read_js.js <tree> <matrix.json>
const path = require('node:path');
const mp = require(path.resolve(process.argv[2], 'wallet-proxy', 'message-protocol.js'));
const m = require(path.resolve(process.argv[3]));
(async () => {
  for (const x of m.messages) {
    let res;
    try {
      const r = await mp.openEnvelope(Buffer.from(x.envelope_base64, 'base64'), {
        recipientKeyId: Buffer.from(m.recipient_key_id_hex, 'hex'),
        recipientXWingSecretKey: Buffer.from(m.recipient_xwing_secret_hex, 'hex'),
      });
      res = Buffer.from(r.plaintextBody).toString() === 'hello' ? 'opens -' : 'WRONG_PLAINTEXT -';
    } catch (e) {
      res = `refuses ${e.constructor.name}: ${e.message}`;
    }
    console.log(`ROW ${x.id} ${x.visibility} ${x.header_suite} ${x.encryption_suite ?? '-'} ${x.wrap ?? '-'} js ${res}`);
  }
})().catch((e) => { console.error(e); process.exit(1); });
