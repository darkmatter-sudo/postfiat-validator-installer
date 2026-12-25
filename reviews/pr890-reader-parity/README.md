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
| `logs/01-recorded-run.log` | The recorded run (output of `fresh-clone.sh` at the freeze), see Result. |
| `logs/01-out/` | Per-message reader output of the same recorded run, kept by `fresh-clone.sh` (`KEEP_OUT`, RUN L513): `rows-{js,py}-{base,head,merge}.txt` (one `ROW` per message with the refusal message) and `mut-<id>-rows.txt` for each mutant. `MUTANT_RESULT ... matrix_rows_changed` compares these with the unmutated head (`review-run.sh` L256). |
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

## Result

Recorded run: `logs/01-recorded-run.log` (RUN below). It is the output of `fresh-clone.sh` at the freeze: anonymous
clone of this repo at `922474912591495661b715088b9adae39c807405`, `sha256sum -c` of this folder (RUN L4-15),
anonymous clone of postfiatl1v2, the cloned `review-run.sh` with all 5 steps (`RERUN_RESULT fails=0`, RUN L509,
36 `CHECK ok` / 0 `CHECK FAIL` in the cloned run, RUN L512), then the 9 raw URLs at the pin (200, byte-identical,
RUN L514-524) and `FRESH CLONE ... fails=0` (RUN L526).

Code freeze: runner, generator, readers, harness and mutants were committed in
`8a9fe90ecc1bca42d753bd2a3426e8f5645a067d` (2026-12-25T02:55:09Z), `SHA256SUMS` in
`922474912591495661b715088b9adae39c807405` (02:55:41Z). The recorded run started at 02:55:48Z (RUN L1) and
`review-run.sh` at 02:56:22Z (RUN L19); its file hashes (RUN L20-25) equal `SHA256SUMS` at the pin. After the
freeze only `logs/`, `SHA256SUMS` and this section changed.

- **Pins and scope.** main = base = merge base `81ce9a9f` (`MAIN_SINCE_BASE commits=0`, RUN L31-35, L51-52); PR open,
  mergeable, 0 reviews, 6 files +340/-11 (RUN L34-36, L53-60). Head merges onto main with no conflict (RUN L39-49),
  and the merge tree equals the head tree (`TREE_HASH`, RUN L51).
- **PR tests** (offline, `--network none`). pytest base 41 / head 43 / merge 43 passed, 0 failed (RUN L69, L80, L93,
  L135). JS message tests base 9/9, head 11/11, merge 11/11 (RUN L79, L92, L105, L136). Whole wallet-proxy suite
  78/78 at base, head and merge (RUN L140-143). With the head tests on the base readers (`cross`) exactly the two
  new tests per SDK fail: `test_reader_refuses_unset_visibility_and_wrong_cipher_suite` and
  `test_shared_reader_labels` (17 failing cases, RUN L106-122, L137-138), `testReaderRefusesWrongCipherSuite` and
  `testSharedReaderLabels` (RUN L132-134, L139).
- **54-message matrix.** All 54 rows `MATRIX m01`-`m54` (RUN L149-202; columns: JS, Python). Counts: base JS opens
  36, Python 53, disagree 17; head 3/3/0; merge 3/3/0; 0 rows differ from the per-pin derivation (RUN L203-204). The
  PR's claim is reproduced exactly. Regrouped into the PR's 9-row table (RUN L205-213), every row matches. The 3
  messages that still open are the conforming pairs m02 (PUBLIC 1/none), m15 (PRIVATE 2/2), m31 (SEALED 2/2).
- **Boundary labels** outside the enums (RUN L214-246). At base, JS opened suite 4 or 9 in either header (b01-b06,
  RUN L214-219); at head both readers refuse all 8 (RUN L230-246). Python already refused them while decoding
  (`ValueError: 4 is not a valid CipherSuite`, RUN L222-229); `MessageProtocolError` subclasses `ValueError` (RUN L505).
- **Mutants** (table below): 14 of 16 killed by the PR's own tests, 2 survivors (P2, P9), both equivalent.
- **Spec/code.** Every `file:line` the PR adds to section 2.4 and the Reader parity row points at the cited code at
  the head (RUN L408-420). Finding: the unchanged line 119 still cites `message-protocol.js:1548-1565` and
  `message_protocol.py:2044-2066` for the sealer suites; those ranges are `MessageKeyBinding` verification (RUN
  L421-424). The sealers' suite checks are js 1603-1604 / 1611-1612 and py 2129-2130 / 2137-2138
  (RUN L425-428 prints the `requires CIPHER_SUITE` raise lines 1604/1612 and 2130/2138), the same on base/main and head.
- **Callers.** `openEnvelope` / `open_envelope` outside `docs/` at head and main: the SDK modules, the Python package
  export and the SDK tests only (RUN L429-504). No production reader in the repo changes behaviour.
- **Live node untouched.** Same container state, start time and restart count before and after (RUN L28, L506-507).

## Mutants (head `4ee4c0c1`)

Specs: `mutants.py` L18-48 (`MUTANT_SPEC` dump in RUN L249-299). `MUTANT_APPLIED` shows the mutated line. "Matrix rows"
= rows of the 54 that change versus the unmutated head; "boundary" = changed boundary rows.

| Mutant | Line | Change | Killed by (PR tests) | Matrix rows / boundary | Result (RUN) |
| --- | --- | --- | --- | --- | --- |
| P1 | py 2297 | visibility check -> `if False:` | `test_reader_refuses_unset_visibility_and_wrong_cipher_suite`, `test_shared_reader_labels` | m47, m54 / - | killed, L305 |
| P2 | py 2297 | refuse only `UNSPECIFIED` | - | - / - | **survived** (equivalent), L308 |
| P3 | py 2302 | header suite check -> `if False:` | both new Python tests | 9 rows / - | killed, L323 |
| P4 | py 2302 | header also accepts suite 3 | both new Python tests | m04, m19, m35 / - | killed, L330 |
| P5 | py 2302 | header also accepts suite 0 | `test_reader_refuses_unset_visibility_and_wrong_cipher_suite` | m01, m07, m23 / - | killed, L336 |
| P6 | py 2300 | SEALED mapped to suite 1 | 4 older tests + both new tests | see L347 | killed, L347 |
| P7 | py 2324 | encryption-header check -> `if False:` | both new Python tests | 6 rows / - | killed, L358 |
| P8 | py 2324 | encryption header also accepts 3 | both new Python tests | m16, m32 / - | killed, L364 |
| P9 | py 2324 | compare with `header.cipher_suite` | - | - / - | **survived** (equivalent), L367 |
| J1 | js 1788 | header suite check -> `if (false)` | `testReaderRefusesWrongCipherSuite`, `testSharedReaderLabels` | 9 rows / b01, b02, b05 | killed, L372 |
| J2 | js 1788 | header also accepts 3 | both new JS tests | m04, m19, m35 / - | killed, L377 |
| J3 | js 1788 | header also accepts 0 | `testReaderRefusesWrongCipherSuite` | m01, m07, m23 / - | killed, L381 |
| J4 | js 1787 | SEALED mapped to suite 1 | 3 older tests + both new tests | m26, m31 | killed, L389 |
| J5 | js 1811 | encryption-header check -> `if (false)` | both new JS tests | 6 rows / b03, b04, b06 | killed, L394 |
| J6 | js 1811 | encryption header also accepts 3 | both new JS tests | m16, m32 / - | killed, L399 |
| J7 | js 1811 | encryption header also accepts 9 | `testReaderRefusesWrongCipherSuite` | - / b04, b06 | killed, L403 |

Survivors, why they are equivalent:

- **P2** narrows the Python visibility check to `== Visibility.UNSPECIFIED`. Any other value outside 1-3 never
  reaches it: `Visibility(val)` raises while the signed header is decoded (b07/b08 at head: `ValueError: 4 is not a
  valid Visibility`, RUN L244-245). So "not in (1, 2, 3)" and "== 0" accept the same decoded headers. No test, no
  matrix row and no boundary row changes (RUN L307-309).
- **P9** compares the encryption-header suite with `header.cipher_suite` instead of `required_suite`. Line 2302
  already refused every header whose suite differs from `required_suite`, so at line 2324 both are equal. No test,
  matrix row or boundary row changes (RUN L366-368).
