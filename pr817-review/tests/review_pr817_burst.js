'use strict';
// Review-only probe for postfiatl1v2 PR #817 (finding F1): when do worker replies reach the main thread for a
// burst of N distinct valid certificates? Timeout 120 s, so nothing falls back. COLD=1: fresh worker per burst
// (no warm-up). Usage: node review_pr817_burst.js 1,40,120   -> one BURST line per N.
const { Worker } = require('node:worker_threads');
const fixture = require('./fixtures/fastpay-transfer');
const on = Worker.prototype.on; const arrivals = [];
Worker.prototype.on = function (e, fn) { return on.call(this, e, e === 'message' ? r => { arrivals.push(performance.now()); fn(r); } : fn); };
const { createTransferVerifier } = require('./fastpay-verify-once');
(async () => {
  const { cert, roster } = await fixture(); const json = JSON.stringify(cert);
  for (const N of (process.argv[2] || '1,10,40,80').split(',').map(Number)) {
    const v = createTransferVerifier({ timeoutMs: 120000 });
    if (!process.env.COLD) await v.verify(' '.repeat(5000) + json, { roster }); // warm the worker (COLD=1: skip)
    arrivals.length = 0; const t0 = performance.now();
    await Promise.all(Array.from({ length: N }, (_, i) => v.verify(' '.repeat(i) + json, { roster })));
    const a = arrivals.map(t => Math.round(t - t0));
    console.log(`BURST N=${N} first_reply_ms=${a[0]} median_reply_ms=${a[Math.floor(N / 2)]} last_reply_ms=${a[N - 1]} replies=${a.length}`);
    v.close();
  }
})();
