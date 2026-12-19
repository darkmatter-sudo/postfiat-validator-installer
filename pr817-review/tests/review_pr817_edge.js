'use strict';
// Review-only edge harness for postfiatl1v2 PR #817 (card step 2), run from wallet-proxy/ with Node 20.
// Every case prints: CASE <id> <PASS|FAIL> expect=<...> actual=<...> :: <description>
// PASS = the behaviour a reviewer would want (or, for INFO cases, the documented behaviour of the code).
// Usage: node review_pr817_edge.js [case ids...]   (default: all). Exit 1 if any case FAILs.
const { Worker } = require('node:worker_threads');
const { setTimeout: sleep } = require('node:timers/promises');
const fixture = require('./fixtures/fastpay-transfer');

// count main-thread certificate checks (fallback / flag-off path) and worker checks (one postMessage each)
const verification = require('./fastpay-verification');
const mainVerify = verification.verifyTransfer;
const n = { main: 0, worker: 0 };
verification.verifyTransfer = (...args) => { n.main++; return mainVerify(...args); };
const post = Worker.prototype.postMessage;
const counting = function (...args) { n.worker++; return post.apply(this, args); };
Worker.prototype.postMessage = counting;
const { createTransferVerifier } = require('./fastpay-verify-once');

const flip = hex => (hex[0] === '0' ? '1' : '0') + hex.slice(1);
const pad = (json, i) => ' '.repeat(i) + json; // same certificate, different raw bytes
const delta = () => { const s = { ...n }; return () => ({ main: n.main - s.main, worker: n.worker - s.worker }); };
const fmt = o => JSON.stringify(o).replace(/"/g, '');
let failed = 0;
function report(id, ok, expect, actual, text) {
  if (!ok) failed++;
  console.log(`CASE ${id} ${ok ? 'PASS' : 'FAIL'} expect=${fmt(expect)} actual=${fmt(actual)} :: ${text}`);
}
const settle = p => p.then(v => ({ ok: true, digest: v.certificateDigest }), e => ({ ok: false, error: e.message }));
async function using(options, fn) {
  const v = createTransferVerifier(options);
  try { return await fn(v); } finally { v.close(); Worker.prototype.postMessage = counting; }
}

async function main() {
  const { cert, roster, acks, certificate_digest: digest } = await fixture();
  const json = JSON.stringify(cert);
  const committee = { roster };
  const only = new Set(process.argv.slice(2));
  const cases = {
    async e01() { // cache-key binding: identical bytes and roster hit, digest unchanged
      await using({}, async v => {
        const d = delta();
        const a = await v.verify(json, committee);
        const b = await v.verify(JSON.stringify(structuredClone(cert)), { roster: structuredClone(roster) });
        const got = { checks: d().worker + d().main, same_digest: a.certificateDigest === digest && b.certificateDigest === digest };
        report('e01', got.checks === 1 && got.same_digest, { checks: 1, same_digest: true }, got,
          'byte-identical cert_json + equal roster are checked once');
      });
    },
    async e02() { // cache-key binding: every change to evidence or committee forces a new check
      await using({}, async v => {
        await v.verify(json, committee);
        const variants = {
          raw_bytes: [json + ' ', roster],
          vote_order: [JSON.stringify({ ...cert, votes: [...cert.votes].reverse() }), roster],
          roster_key_order: [json, Object.fromEntries(Object.entries(roster).reverse())],
          committee_epoch: [json, { ...roster, committee_epoch: 2 }],
          window_end: [json, { ...roster, new_orders_through_height: roster.new_orders_through_height + 1 }],
          validator_key: [json, { ...roster, validators: roster.validators.map((x, i) => (i ? x : { ...x, public_key_hex: flip(x.public_key_hex) })) }],
        };
        const got = {};
        for (const [name, [c, r]] of Object.entries(variants)) {
          const d = delta();
          await settle(v.verify(c, { roster: r }));
          got[name] = d().worker + d().main;
        }
        report('e02', Object.values(got).every(x => x === 1), Object.fromEntries(Object.keys(got).map(k => [k, 1])), got,
          'raw bytes, vote order, roster key order, epoch, window and keys each force exactly one new check');
      });
    },
    async e03() { // failed checks are never cached and are classified exactly like the main-thread check
      await using({}, async v => {
        const bad = {
          vote: c => { c.votes[0].signature_hex = flip(c.votes[0].signature_hex); },
          owner: c => { c.owner_signature_hex = flip(c.owner_signature_hex); },
          order: c => { c.order.nonce++; },
          dup_vote: c => { c.votes[1] = c.votes[0]; },
          extra_field: c => { c.extra = 1; },
          short_quorum: c => { c.votes.pop(); },
        };
        const got = {}; let ok = true;
        for (const [name, change] of Object.entries(bad)) {
          const c = structuredClone(cert); change(c);
          const off = await settle(mainVerify(c, committee));
          const d = delta();
          const r1 = await settle(v.verify(JSON.stringify(c), committee));
          const r2 = await settle(v.verify(JSON.stringify(c), committee));
          const checks = d().worker + d().main;
          got[name] = `${checks}x/${r1.error === off.error && r2.error === off.error ? 'same' : `diff(${r1.error}|${off.error})`}`;
          ok = ok && !off.ok && !r1.ok && !r2.ok && checks === 2 && r1.error === off.error && r2.error === off.error;
        }
        report('e03', ok, 'each=2x/same', got, 'invalid certs: rejected twice, 2 checks (no caching), message identical to flag-off path');
      });
    },
    async e04() { // TTL boundary (ttlMs=400): hit before expiry, new check after
      await using({ ttlMs: 400 }, async v => {
        const d = delta();
        await v.verify(json, committee); const c0 = d().worker;
        await sleep(150); await v.verify(json, committee); const c1 = d().worker;
        await sleep(400); await v.verify(json, committee); const c2 = d().worker;
        const got = { first: c0, at_150ms: c1, after_550ms: c2 };
        report('e04', c0 === 1 && c1 === 1 && c2 === 2, { first: 1, at_150ms: 1, after_550ms: 2 }, got, 'TTL: reuse inside, recheck after');
      });
    },
    async e05() { // ttlMs=0: never reused
      await using({ ttlMs: 0 }, async v => {
        const d = delta();
        for (let i = 0; i < 3; i++) await v.verify(json, committee);
        report('e05', d().worker === 3, { checks: 3 }, { checks: d().worker }, 'ttlMs=0 checks every request');
      });
    },
    async e06() { // default bound: 256 entries kept, the 257th evicts the oldest
      await using({}, async v => {
        const d = delta();
        for (let i = 0; i < 256; i++) await v.verify(pad(json, i), committee);
        const filled = d().worker;
        await v.verify(pad(json, 0), committee); const hit256 = d().worker - filled;
        await v.verify(pad(json, 255), committee); const hitLast = d().worker - filled;
        await v.verify(pad(json, 256), committee); // 257th distinct key
        const after257 = d().worker - filled;
        await v.verify(pad(json, 1), committee); const key1 = d().worker - filled - after257;  // still cached?
        await v.verify(pad(json, 0), committee); const key0 = d().worker - filled - after257 - key1; // evicted?
        const got = { filled, hit_oldest_at_256: hit256, hit_newest: hitLast, add_257th: after257, key1_kept: key1 === 0, key0_evicted: key0 === 1 };
        report('e06', filled === 256 && hit256 === 0 && hitLast === 0 && after257 === 1 && key1 === 0 && key0 === 1,
          { filled: 256, hit_oldest_at_256: 0, hit_newest: 0, add_257th: 1, key1_kept: true, key0_evicted: true }, got,
          '256 cached, 257th insert evicts exactly the oldest entry');
      });
    },
    async e07() { // INFO: eviction is insertion-order (FIFO), a hit does not refresh an entry
      await using({ maxEntries: 2 }, async v => {
        const [A, B, C] = [0, 1, 2].map(i => pad(json, i));
        await v.verify(A, committee); await v.verify(B, committee); await v.verify(A, committee); await v.verify(C, committee);
        const d = delta(); await v.verify(A, committee);
        report('e07', d().worker === 1, { A_rechecked: 1 }, { A_rechecked: d().worker }, 'INFO: FIFO eviction (recently hit A is evicted by C)');
      });
    },
    async e08() { // INFO: concurrent identical requests are not coalesced
      await using({}, async v => {
        const d = delta();
        const r = await Promise.all([v.verify(json, committee), v.verify(json, committee)]);
        const got = { checks: d().worker, digests_ok: r.every(x => x.certificateDigest === digest) };
        report('e08', got.checks === 2 && got.digests_ok, { checks: 2, digests_ok: true }, got,
          'INFO: two concurrent identical requests both miss (no in-flight sharing); sequential stored->applied is what the PR optimises');
      });
    },
    async e09() { // concurrency: 12 interleaved valid/invalid requests keep their own replies
      await using({}, async v => {
        const invalid = JSON.stringify({ ...cert, owner_signature_hex: flip(cert.owner_signature_hex) });
        const reqs = Array.from({ length: 12 }, (_, i) => (i % 3 === 2 ? pad(invalid, i) : pad(json, i)));
        const out = await Promise.all(reqs.map(r => settle(v.verify(r, committee))));
        const ok = out.every((r, i) => (i % 3 === 2 ? !r.ok && /owner/.test(r.error) : r.ok && r.digest === digest));
        report('e09', ok, 'valid=digest,invalid=owner', { valid_ok: out.filter((r, i) => i % 3 !== 2 && r.ok).length, invalid_rejected: out.filter((r, i) => i % 3 === 2 && !r.ok).length },
          '12 concurrent mixed requests: 8 valid resolve, 4 invalid reject with owner error');
      });
    },
    async e10() { // worker crash mid-flight: every pending request falls back; next request gets a new worker
      await using({}, async v => {
        await v.verify(pad(json, 99), committee); // worker running
        Worker.prototype.postMessage = function (...args) { n.worker++; post.apply(this, args); setImmediate(() => this.terminate()); };
        const invalid = JSON.stringify({ ...cert, owner_signature_hex: flip(cert.owner_signature_hex) });
        const d = delta();
        const out = await Promise.all([pad(json, 1), pad(json, 2), invalid].map(r => settle(v.verify(r, committee))));
        const crash = d();
        Worker.prototype.postMessage = counting;
        const d2 = delta();
        await v.verify(pad(json, 3), committee); await v.verify(pad(json, 3), committee);
        const got = { fallbacks: crash.main, valid_ok: out[0].ok && out[1].ok, invalid_rejected: !out[2].ok && /owner/.test(out[2].error), new_worker_checks: d2().worker, new_worker_main: d2().main };
        report('e10', got.fallbacks === 3 && got.valid_ok && got.invalid_rejected && got.new_worker_checks === 1 && got.new_worker_main === 0,
          { fallbacks: 3, valid_ok: true, invalid_rejected: true, new_worker_checks: 1, new_worker_main: 0 }, got,
          'crash with 3 in flight -> 3 main-thread checks, invalid still refused; then a fresh worker checks once and caches');
      });
    },
    async e11() { // worker never answers: timeout falls back, invalid still refused, then recovers
      await using({ timeoutMs: 1500 }, async v => { // 1.5 s: longer than a cold worker start (~250 ms here)
        Worker.prototype.postMessage = function () { n.worker++; };
        const invalid = JSON.stringify({ ...cert, owner_signature_hex: flip(cert.owner_signature_hex) });
        const d = delta();
        const out = await Promise.all([json, invalid].map(r => settle(v.verify(r, committee))));
        const hung = d();
        Worker.prototype.postMessage = counting;
        const d2 = delta();
        await v.verify(pad(json, 5), committee);
        const got = { fallbacks: hung.main, valid_ok: out[0].ok, invalid_rejected: !out[1].ok, after: d2() };
        report('e11', got.fallbacks === 2 && got.valid_ok && got.invalid_rejected && got.after.worker === 1 && got.after.main === 0,
          { fallbacks: 2, valid_ok: true, invalid_rejected: true, after: { main: 0, worker: 1 } }, got, 'hung worker: timeout -> fallback, then a fresh worker');
      });
    },
    async e12() { // malformed worker reply (no domain) -> main-thread fallback, nothing cached
      await using({}, async v => {
        const on = Worker.prototype.on;
        Worker.prototype.on = function (event, fn) {
          return on.call(this, event, event === 'message' ? r => fn({ ...r, domain: undefined }) : fn);
        };
        try {
          const d = delta();
          const a = await v.verify(json, committee); const b = await v.verify(json, committee);
          const got = { main: d().main, worker: d().worker, digest_ok: a.certificateDigest === digest && b.certificateDigest === digest };
          report('e12', got.main === 2 && got.worker === 2 && got.digest_ok, { main: 2, worker: 2, digest_ok: true }, got,
            'reply without domain: falls back to the main thread each time, never cached');
        } finally { Worker.prototype.on = on; }
      });
    },
    async e13() { // cached proof still authenticates receipts and rejects forged ones
      await using({}, async v => {
        await v.verify(json, committee); const hit = await v.verify(json, committee);
        const got = { good: acks.filter(a => hit.validAck(a)).length,
          forged_sig: hit.validAck({ ...acks[0], signature_hex: flip(acks[0].signature_hex) }),
          wrong_validator: hit.validAck({ ...acks[0], validator_id: acks[1].validator_id }),
          wrong_digest: hit.validAck({ ...acks[0], certificate_digest: 'ab'.repeat(48) }) };
        report('e13', got.good === acks.length && !got.forged_sig && !got.wrong_validator && !got.wrong_digest,
          { good: acks.length, forged_sig: false, wrong_validator: false, wrong_digest: false }, got, 'receipts are always re-verified on a cache hit');
      });
    },
    async e14() { // queue wait counts toward the 5 s worker timeout: a burst falls back to the main thread
      await using({}, async v => {
        const N = Number(process.env.PR817_BURST || 200);
        const t0 = performance.now(); const d = delta();
        const out = await Promise.all(Array.from({ length: N }, (_, i) => settle(v.verify(pad(json, 1000 + i), committee))));
        const got = { burst: N, all_ok: out.every(r => r.ok && r.digest === digest), main_fallbacks: d().main, worker_posts: d().worker, wall_ms: Math.round(performance.now() - t0) };
        report('e14', got.all_ok && got.main_fallbacks === 0, { all_ok: true, main_fallbacks: 0 }, got,
          `${N} concurrent distinct valid certificates with default options: none should need the main thread`);
      });
    },
    async e15() { // committee value JSON cannot encode (BigInt from parseJsonWithBigInts, >= 2^53): flag-on vs flag-off
      await using({}, async v => {
        const big = { ...roster, new_orders_through_height: 2n ** 53n + 1n };
        const off = await settle(mainVerify(cert, { roster: big }));
        const on = await settle(v.verify(json, { roster: big }));
        const got = { flag_off: off.ok ? 'accepted' : off.error, flag_on: on.ok ? 'accepted' : on.error };
        report('e15', off.ok === on.ok, { flag_on_equals_flag_off: true }, got,
          'a BigInt committee field: flag-off path accepts, flag-on cache key JSON.stringify throws (no fallback)');
      });
    },
    async e16() { // INFO: close() is not terminal; pending work falls back and a later verify starts a new worker
      const v = createTransferVerifier();
      try {
        const d = delta();
        const p = settle(v.verify(json, committee)); v.close(); const r = await p;
        const after = await settle(v.verify(pad(json, 7), committee));
        const got = { pending_ok: r.ok, pending_main: d().main, after_close_ok: after.ok, worker_posts: d().worker };
        report('e16', r.ok && after.ok && got.pending_main === 1, { pending_ok: true, pending_main: 1, after_close_ok: true }, got,
          'INFO: close() with one request in flight -> main-thread fallback; verify after close() spawns a new worker');
      } finally { v.close(); }
    },
    async e17() { // root cause of e14 on a cold worker: are replies sent as each check finishes?
      const on = Worker.prototype.on; const arrivals = [];
      Worker.prototype.on = function (e, fn) { return on.call(this, e, e === 'message' ? r => { arrivals.push(performance.now()); fn(r); } : fn); };
      try {
        await using({ timeoutMs: 120000 }, async v => {
          const t0 = performance.now();
          await Promise.all(Array.from({ length: 40 }, (_, i) => v.verify(pad(json, 2000 + i), committee)));
          const a = arrivals.map(t => Math.round(t - t0));
          const got = { first_reply_ms: a[0], last_reply_ms: a[a.length - 1], replies: a.length };
          report('e17', a.length === 40 && a[0] < a[a.length - 1] / 2, { first_reply_ms: '< last/2', replies: 40 }, got,
            'cold worker, 40 queued checks (no timeout): first reply should not wait for the whole batch');
        });
      } finally { Worker.prototype.on = on; }
    },
  };
  for (const [id, fn] of Object.entries(cases)) {
    if (only.size && !only.has(id)) continue;
    try { await fn(); } catch (e) { report(id, false, 'no exception', e.message, 'harness exception'); }
  }
  console.log(`EDGE_SUMMARY failed=${failed}`);
  process.exit(failed ? 1 : 0);
}
main().catch(e => { console.error(e); process.exit(2); });
