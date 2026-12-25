'use strict';
// Independent 54-message matrix for postfiatl1v2 PR #890 (review only, not upstream code).
// Builds every signed message by hand with the base tree's wire encoders and real ML-DSA-65, X-Wing
// (ml_kem768_x25519) and XChaCha20-Poly1305 from @noble, so that only the labels are wrong:
//   PUBLIC  x header suite 0..3, no encryption header                         ->  4
//   PRIVATE x header suite 0..3 x encryption suite 0..3, account-bound v2 wrap  -> 16
//   SEALED  x header suite 0..3 x encryption suite 0..3, unbound wrap (no acct) -> 16
//   unset   x header suite 0..3 x encryption suite 0..3, account-bound v2 wrap  -> 16
//   PRIVATE 2,2 + unset 2,2 with the legacy unbound wrap label                  ->  2   (= 54)
// With "boundary" as the 2nd argument it writes 8 labels outside the enums instead (b01-b08): suite 4 and 9 in
// either header, visibility 4 and 7.
// All randomness is derived from fixed seeds, so the output is byte-identical on every run.
// Usage: node gen54.js <tree with wallet-proxy/node_modules> [boundary] > matrix.json
const path = require('node:path');
const crypto = require('node:crypto');
const mp = require(path.resolve(process.argv[2], 'wallet-proxy', 'message-protocol.js'));

const PRIVATE_WRAP_V2 = 'postfiat-l1-v2/xwing-wrap/private/v2'; // message-protocol.js (not exported)
const OLD = mp.DOMAIN_XWING_WRAP_INFO;
const det = (tag, n) => crypto.createHash('sha512').update('pr890-review/' + tag).digest().subarray(0, n);
const wrapInfo = (label, account) =>
  label === PRIVATE_WRAP_V2 ? label + '/' + crypto.createHash('sha256').update(account, 'utf8').digest('hex') : label;

(async () => {
  const { mlDsa65, xwing } = await mp.loadPqModules();
  const sender = mlDsa65.keygen(det('sender', 32));
  const rcpt = xwing.keygen(det('recipient', 32));
  const senderAccount = mp.deriveAccountAddress(Buffer.from(sender.publicKey));
  const rcptAccount = senderAccount; // any well-formed account string; the KEK binds it
  const keyId = mp.computeRecipientKeyId(Buffer.from(rcpt.publicKey));
  const V = mp.Visibility;
  const specs = [];
  for (const hs of [0, 1, 2, 3]) specs.push({ vis: V.PUBLIC, hs, es: null, wrap: null });
  for (const vis of [V.PRIVATE, V.SEALED, V.UNSPECIFIED])
    for (const hs of [0, 1, 2, 3]) for (const es of [0, 1, 2, 3])
      specs.push({ vis, hs, es, wrap: vis === V.SEALED ? 'unbound' : 'bound' });
  specs.push({ vis: V.PRIVATE, hs: 2, es: 2, wrap: 'legacy-unbound' });
  specs.push({ vis: V.UNSPECIFIED, hs: 2, es: 2, wrap: 'legacy-unbound' });
  const boundary = process.argv[3] === 'boundary';
  if (boundary) {
    specs.length = 0;
    for (const [vis, hs, es] of [[2, 4, 2], [2, 9, 2], [2, 2, 4], [2, 2, 9], [1, 9, null], [3, 2, 9], [4, 2, 2], [7, 2, 2]])
      specs.push({ vis, hs, es, wrap: es === null ? null : vis === V.SEALED ? 'unbound' : 'bound' });
  }

  const out = [];
  for (const [i, s] of specs.entries()) {
    const id = `${boundary ? 'b' : 'm'}${String(i + 1).padStart(2, '0')}`;
    const headerBytes = mp.encodeMessageHeader({
      protocol_version: 1, chain_id: 'pr890-review', visibility: s.vis, cipher_suite: s.hs,
      sender_account: senderAccount, kind: mp.ContentKind.CHAT, schema_id: mp.SCHEMA_ID.TEXT_V1,
    });
    let enc = Buffer.alloc(0), body = Buffer.from('hello'), ct = null, ss = null;
    if (s.es !== null) {
      const label = s.wrap === 'bound' ? PRIVATE_WRAP_V2 : OLD;
      const account = s.wrap === 'bound' ? rcptAccount : '';
      const aad = mp.computeAadContext('pr890-review', headerBytes, 0);
      const cek = det(id + '/cek', 32), nonce = det(id + '/nonce', 24), wrapNonce = det(id + '/wrapnonce', 24);
      const e = xwing.encapsulate(rcpt.publicKey, det(id + '/encap', 64));
      ct = Buffer.from(e.cipherText); ss = Buffer.from(e.sharedSecret);
      const kek = mp.deriveXWingWrapKek(ss, aad, keyId, wrapInfo(label, account));
      enc = mp.encodeXWingEncryptionHeader({
        cipher_suite: s.es, aead_nonce: nonce, aad_context: aad, chunk_index: 0, kdf_info: label,
        recipients: [{ recipient_key_id: keyId, recipient_account: account, xwing_ciphertext: ct,
          wrap_nonce: wrapNonce, wrapped_cek: await mp.xchacha20Poly1305Encrypt(kek, wrapNonce, cek, aad) }],
        cek_commitment: mp.computeCekCommitment(cek, aad),
      });
      body = await mp.xchacha20Poly1305Encrypt(cek, nonce, body, aad);
    }
    const pre = mp.envelopeSigningPreimage(1, headerBytes, enc, body);
    const env = mp.encodeEnvelope({
      version: 1, header_bytes: headerBytes, encryption_header_bytes: enc, body_bytes: body,
      signature_algorithm: mp.SignatureAlgorithm.ML_DSA_65, sender_pubkey: Buffer.from(sender.publicKey),
      signature: Buffer.from(mlDsa65.sign(pre, sender.secretKey, { extraEntropy: false })),
    });
    out.push({ id, visibility: s.vis, header_suite: s.hs, encryption_suite: s.es, wrap: s.wrap,
      envelope_base64: env.toString('base64'), xwing_ciphertext_hex: ct && ct.toString('hex'),
      kem_shared_hex: ss && ss.toString('hex') });
  }
  process.stdout.write(JSON.stringify({ chain_id: 'pr890-review', recipient_key_id_hex: keyId.toString('hex'),
    recipient_account: rcptAccount, recipient_xwing_secret_hex: Buffer.from(rcpt.secretKey).toString('hex'),
    messages: out }, null, 1) + '\n');
})().catch((e) => { console.error(e); process.exit(1); });
