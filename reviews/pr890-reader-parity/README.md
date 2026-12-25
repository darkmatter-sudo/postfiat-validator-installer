# Review of postfiatl1v2 PR #890: reader parity for visibility and cipher suites

Independent Linux review of [postfiatorg/postfiatl1v2#890](https://github.com/postfiatorg/postfiatl1v2/pull/890)
("Message readers: refuse unset visibility in Python and wrong cipher suites in both SDKs", kwandoletcher), prepared
by an AI coding agent operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `4ee4c0c1b18e2bc7612a587a7ac2f44b2bccb9fa` |
| PR base (= main at review time, = merge base) | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Everything runs in throwaway containers with `--network none`: `python:3.12-slim` and `node:20.20.2-bookworm` (the
Python and Node versions of the repo's `product-security-ci.yml`). Only step 1 uses the network: `git ls-remote`, one
unauthenticated GitHub API read, `pip download` of the hash-locked `requirements-test.txt` and `npm ci` of
`wallet-proxy/package-lock.json`. Every key is derived from a fixed test seed; no wallet, node, RPC or devnet is used,
and live node containers are only read with `docker inspect`.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-5 (below). Prints `CHECK ok/FAIL`, one `MATRIX` row per message, one `MUTANT_RESULT` per mutant, ends with `RESULT fails=N`. |
| `gen54.js` | Builds the 54 signed messages by hand with the base tree's encoders and real ML-DSA-65, X-Wing (`ml_kem768_x25519`) and XChaCha20-Poly1305 from `@noble`, all from fixed seeds (byte-identical on every run). With `boundary` it writes 8 labels outside the enums instead. |
| `read_js.js` | Reads a matrix with one tree's `openEnvelope` (default options, real ML-DSA-65 verify, real X-Wing decapsulation). |
| `read_py.py` | Reads a matrix with one tree's `open_envelope` (default options). Signatures: `dilithium-py` ML-DSA-65. The SDK leaves decapsulation to a callback; this one returns the recorded shared secret only for that message's exact ciphertext. |
| `mutants.py` | 16 mutant specs of the four new refusal clauses, each a separate (id, file, old, new, intent) entry whose old text must occur exactly once at the head; `mutants.py list` prints all of them. |
| `jsharness.py` | `test_message_protocol.js` stops at its first failing test. The harness copies the file, replaces its last statement (`main().catch(...)`) with a loop over the same test functions in the same order, and prints `JSTEST ok/FAIL <name>` for each, so every killing JS test is named. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh`, raw-URL check, review API read. |

## Steps

1. **Pins and scope.** `ls-remote` main and `pull/890/head`, PR state/mergeability from the API, one clone per tree:
   `base`, `head`, `merge` (main + head, `git merge --no-ff`), `cross` (base readers + the head's two test files and
   fixture), `mut` (head, one mutant at a time). Scope = the 6 files of the PR.
2. **PR tests.** `pytest python/tests/test_message_protocol.py python/tests/test_message_protocol_immutability.py`
   (the two files that call `open_envelope`) and the per-function JS harness at base, head and merge; the same on
   `cross`, where exactly the two new tests per SDK must fail; the whole wallet-proxy suite (`npm test`, 78 files) at
   base, head and merge.
3. **54-message matrix.** Generated once (and again with the head's encoders: `cmp` identical), read by both SDKs at
   base, head and merge. Each row's expected result is derived from the code at each pin, independently of the PR's
   table; the counts are then compared with the PR's claim (main: JS opens 36, Python 53, disagree 17; PR: 3, 3, 0)
   and regrouped into the PR's 9-row table. 8 boundary labels outside the enums (suite 4 and 9 in either header,
   visibility 4 and 7) are read at base and head.
4. **Mutants.** 16 mutants on the head, one at a time: P1-P9 in Python, J1-J7 in JS (see `mutants.py list`). For
   each: the SDK's tests (killing tests named), the 54 messages and the 8 boundary labels, compared row by row with the
   unmutated head.
5. **Spec, code, callers.** Every `file:line` the PR adds to spec section 2.4 and the "Reader parity" row is printed
   at the head and graded; the sealer citations on the unchanged spec line 119 are checked the same way; every
   reference to `openEnvelope` / `open_envelope` outside `docs/` is listed at the head and on main.
