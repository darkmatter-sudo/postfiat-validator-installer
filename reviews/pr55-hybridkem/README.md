# Review: postfiatd PR #55 — hybrid KEM handshake model (`hybridkem.go`)

Independent review of [postfiatorg/postfiatd PR #55](https://github.com/postfiatorg/postfiatd/pull/55)
("Prototype pkg/transport/hybridtls: hybrid TLS failure handling", author araupooo) at head
`9c072f402c8e68d3092e6ed8201782a24433e9c9`, base `0085a1ff885d6a446369cf73a4430f75af22be55` (= `main` when this
bundle was frozen). The existing review on the PR covers the retry/classification layer (`hybridtls.go`) and
leaves the cryptographic model out; this review covers `hybridkem.go` and `hybridkem_test.go` only.

Everything here is offline: a digest-pinned Go 1.24 container and a digest-pinned Python container, both with
`--network none`, ephemeral keys generated per run, no peers. The only network use is the host-side `git fetch` of
the PR and the download of the two specification texts, which are checked against pinned sha256 values.

Prepared with AI assistance (Claude) for the account darkmatter-sudo; all output below comes from the recorded run
in `logs/`.

## Files

| file | what |
|---|---|
| `review-run.sh` | the whole review: pins, gofmt/vet/`go test -race` at head and merge, spec evidence, review test + oracles at head and merge, mutants, pinned citations; ends `RESULT fails=N` |
| `review_kem_test.go` | review-only Go test copied into a scratch copy of the package: `TestReviewOracle` (N untampered handshakes, raw values to `oracle.jsonl`, independent Go combiner, `RunHybridHandshake` xN) and `TestReviewEdges` (raw-value edge matrix + classification events) |
| `oracle.py` | Python-stdlib oracle: own RFC 7748 X25519 (self-tested on the RFC vectors), recomputes every secret, transcript and tag in `oracle.jsonl` |
| `mutants.py` | 18 single-site mutants of `hybridkem.go` with predictions |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a commit, `sha256sum -c`, rerun of the cloned `review-run.sh`, raw-URL and review checks |
| `SHA256SUMS` | checksums of every other file in this folder |
| `logs/` | recorded runs |

## Pins

| item | value |
|---|---|
| PR head | `9c072f402c8e68d3092e6ed8201782a24433e9c9` |
| base / main | `0085a1ff885d6a446369cf73a4430f75af22be55` |
| Go image | `golang@sha256:1a6d4452c65dea36aac2e2d606b01b4a029ec90cc1ae53890540ce6173ea77ac` (go1.24.13 linux/amd64) |
| Python image | `python@sha256:df5f432ededef71dda688441d1e57f631b2427541ac6cce5cf65da41745d3f76` |
| draft-ietf-tls-ecdhe-mlkem-05.txt | sha256 `56e71ec9ebb07d649ba7b9af17b9386156f273de93dcdeb6f27bd534c2aca3c2` |
| rfc7748.txt | sha256 `279ca0ecc5e92e2962e27b846986aeb74729d9dd34bd4a04a362f80dcb596ad3` |

## Specification table

`hybridkem.go` line numbers at the PR head; draft line numbers in the pinned draft-05 text; Go lines in the pinned
image's `/usr/local/go/src/crypto/tls`. "Model" = the file's header says it simplifies this on purpose.

| # | topic | X25519MLKEM768 (draft-05 / Go 1.24.13) | PR `hybridkem.go` | verdict |
|---|---|---|---|---|
| S1 | who holds the ML-KEM key | client generates the ML-KEM-768 keypair and sends `ek \|\| x25519_share` (1216 B): draft L192-196; Go `handshake_client.go` L162-178 | **server** holds the decapsulation key and publishes `ek`, the client encapsulates (header L13-18, code L188-202) | **mismatch** (roles reversed, not flagged as a simplification) |
| S2 | who sends the ciphertext | server sends `ct \|\| x25519_share` (1120 B): draft L231-235; Go `handshake_server_tls13.go` L278-289 | **client** sends `ct` in its flight (L120-126, L216-219) | **mismatch** (direction reversed; follows from S1) |
| S3 | shared-secret order | `ss_mlkem \|\| ss_x25519` (64 B), ML-KEM first: draft L267-269; Go server L289 `append(mlkemSharedSecret, ...)`, client `handshake_client_tls13.go` L504 | `SHA-256(ss_x25519 \|\| ss_mlkem)` (L131-136) | **mismatch**: SHA-256 instead of HKDF is declared a model simplification (L26-28); the reversed order is not |
| S4 | key schedule / confirmation | TLS 1.3 HKDF schedule; Finished MACs in both directions | SHA-256 + one HMAC tag client→server over a 4-field transcript (L138-157) | model (declared L19-28) |
| S5 | ciphertext length check | client MUST check the length, `illegal_parameter`: draft L256-259; Go client L478-481 | `Decapsulate` errors on a wrong length, classified tls/give_up as "decapsulation" (L248-254); edge rows E04-E07 | match in effect (fails closed); alert type not modeled |
| S6 | encapsulation-key check (FIPS 203 7.2) | server MUST check the client's `ek`, `illegal_parameter`: draft L251-254; Go server L279-283 via `NewEncapsulationKey768` | `ek` comes from the same process (`kemDK.EncapsulationKey()` L201); never parsed from bytes, so the check is not exercised | gap (no test can reach it) |
| S7 | X25519 validity checks | both sides MUST run RFC 8446 checks (section 4.2.8, ECDHE parameters: reject an all-zero output), `illegal_parameter`: draft L261-263; Go client L484-493 | `NewPublicKey` + `ECDH` errors are returned (L256-263); low-order points (E11, E12) fail with "server X25519 agreement", not a key-confirmation error | match in effect; contradicts the doc comment at L103-105 (see F2) |
| S8 | sizes | ek 1184, ct 1088, X25519 share 32, each shared secret 32: draft L195-196, L234-235, L269 | same sizes from `crypto/mlkem`/`crypto/ecdh`; `oracle.py` checks every length on all 1000 records | match |
| S9 | tampered ML-KEM ciphertext | travels server→client; the client's decapsulation returns a pseudorandom secret (implicit rejection), so the first failure is the client's AEAD decryption of the server's encrypted flight | detected at the server's tag check (header L33-44) | partial: implicit rejection modeled correctly (E02/E03/E08 show `ss_mlkem_equal:false` with no decapsulation error); where the failure surfaces is model-specific |


## Results

Recorded run 01: `fresh-clone.sh 039dcb3f08ea150186a634ca7754d5137f77ddcc` (the freeze commit of this folder),
2026-12-25 15:01:15Z-15:10:43Z, full transcript in [`logs/01-fresh-clone.log`](logs/01-fresh-clone.log)
(line numbers below are in that file), kept outputs in [`logs/01-out/`](logs/01-out/).
It ends `RERUN_RESULT fails=0` (L445; 88 CHECK ok, 0 FAIL) and `FRESH CLONE ... fails=0` (L461).

**Pins and tests (L23-57).** head `9c072f40`, main = base `0085a1ff` (L26); head merges into main with an identical
package tree `661ca490` (L38); go1.24.13 (L40), Python 3.12.16 (L41). gofmt clean and vet rc=0 at both trees;
`go test -race -count=1 ./...`: **head 51 pass / 0 fail / 0 skip (L49), merge 51 / 0 / 0 (L57)**, of which the 5
`TestHybridKEM*` tests.

**1000-run oracle.** Head: `ORACLE go runs=1000 mismatches=0` (L199), `RunHybridHandshake` x1000 -> 1000 success
decisions (L200), `oracle.py`: RFC 7748 self-test 5/5 (L233), **1000 runs x 21 checks, 0 mismatches** (L234), 1000
distinct ek/ct/client share/tag (L235). Merge: the same at L241-242 and L275-277. The oracle files are published
gzip-compressed (`logs/01-out/{head,merge}/review/oracle.jsonl.gz`); `gzip -dc ... | sha256sum` equals the sha256
printed in the log (head `5be379b7...`, merge `01650a8a...`). They hold the ephemeral test keys of each run, generated
inside the container for this run only.

**Edge matrix (head, L202-218; merge identical outcomes).** Each row is one fresh handshake; values abbreviated here,
full hex on the log line. All 17 rows match their prediction.

| row | log | case | len | observed | KCE | decapsulation error | compared values |
|---|---|---|---|---|---|---|---|
| E01 | L202 | untampered flight | 1088→1088 | ok | False | - | {"ss_mlkem_client": "62c373b2…2d4e13e3", "ss_mlkem_equal": true, "ss_mlkem_server": "62c373b2…2d4e13e3"} |
| E02 | L203 | ct[0]^=0x01 (TamperMLKEMCiphertext site) | 1088→1088 | key_confirmation | True | - | {"ss_mlkem_client": "3c9d9387…2351cce0", "ss_mlkem_equal": false, "ss_mlkem_server": "394fc15d…d5b8394e"} |
| E03 | L204 | ct[1087]^=0x80 (last byte) | 1088→1088 | key_confirmation | True | - | {"ss_mlkem_client": "1c8d1281…f53ff189", "ss_mlkem_equal": false, "ss_mlkem_server": "1e0549a3…86875aab"} |
| E04 | L205 | ct[:10] (TruncateCiphertext site) | 1088→10 | decapsulation | False | mlkem: invalid ciphertext length | {"ss_mlkem_client": "17131c81…88b284e9", "ss_mlkem_equal": false, "ss_mlkem_server": ""} |
| E05 | L206 | ct[:1087] | 1088→1087 | decapsulation | False | mlkem: invalid ciphertext length | {"ss_mlkem_client": "5f9d254d…c84e36b5", "ss_mlkem_equal": false, "ss_mlkem_server": ""} |
| E06 | L207 | ct+0x00 (1089 bytes) | 1088→1089 | decapsulation | False | mlkem: invalid ciphertext length | {"ss_mlkem_client": "406811a3…dfb00d48", "ss_mlkem_equal": false, "ss_mlkem_server": ""} |
| E07 | L208 | ct empty | 1088→0 | decapsulation | False | mlkem: invalid ciphertext length | {"ss_mlkem_client": "d596e381…a3f38098", "ss_mlkem_equal": false, "ss_mlkem_server": ""} |
| E08 | L209 | ct replaced by another run's well-formed ct | 1088→1088 | key_confirmation | True | - | {"ss_mlkem_client": "5cbda233…6887375f", "ss_mlkem_equal": false, "ss_mlkem_server": "23b13b27…dbabaf47"} |
| E09 | L210 | client_pub[0]^=0x01 (TamperX25519PublicKey site) | 32→32 | key_confirmation | True | - | {"ss_x25519_client": "fab38f40…0a898b05", "ss_x25519_equal": false, "ss_x25519_server": "c2afcb2c…593b584e"} |
| E10 | L211 | client_pub[31]^=0x80 (bit X25519 ignores) | 32→32 | key_confirmation | True | - | {"ss_x25519_client": "982a4557…d74cca1f", "ss_x25519_equal": true, "ss_x25519_server": "982a4557…d74cca1f"} |
| E11 | L212 | client_pub all-zero (low-order point) | 32→32 | other_error | False | - | {"ecdh_error": "crypto/e…er point", "ss_x25519_client": "2316e280…1ca3f445", "ss_x25519_equal": false, "ss_x25519_server": ""} |
| E12 | L213 | client_pub u=1 (low-order point) | 32→32 | other_error | False | - | {"ecdh_error": "crypto/e…er point", "ss_x25519_client": "34ac4aec…ef3f5464", "ss_x25519_equal": false, "ss_x25519_server": ""} |
| E13 | L214 | client_pub 31 bytes | 32→31 | other_error | False | - | {"parse_error": "crypto/e…blic key", "ss_x25519_client": "5c4c950e…2d87830d"} |
| E14 | L215 | tag[0]^=0x01 (TamperConfirmationTag site) | 32→32 | key_confirmation | True | - | {} |
| E15 | L216 | tag empty | 32→0 | key_confirmation | True | - | {} |
| E16 | L217 | tag+0x00 (33 bytes) | 32→33 | key_confirmation | True | - | {} |
| E17 | L218 | tag[:16] (truncated prefix) | 32→16 | key_confirmation | True | - | {} |

**Classification events (L219-225).** One decision per run, stage `handshake`, host `x25519mlkem768`, port 0:

| row | mode | outcome | events | failure_class | next_action | error |
|---|---|---|---|---|---|---|
| C01 | TamperNone | ok | 1 | - | succeed | - |
| C02 | TamperMLKEMCiphertext | key_confirmation | 1 | tls | give_up | key confirmation failed: key-confirmation tag mismatch |
| C03 | TamperX25519PublicKey | key_confirmation | 1 | tls | give_up | (same) |
| C04 | TamperConfirmationTag | key_confirmation | 1 | tls | give_up | (same) |
| C05 | TruncateCiphertext | decapsulation | 1 | tls | give_up | ML-KEM decapsulation: mlkem: invalid ciphertext length |
| C06 | TamperMode(99) | **ok** | 1 | - | **succeed** | - (F4) |
| C07 | TamperMLKEMCiphertext, logger nil | key_confirmation | - | tls | give_up | no panic; decision on the result |

**Mutants (L301-395).** 18 specs, 0 stale (L301); baseline PR tests pass. Per mutant: the PR's full `go test`, then
the review test (N=100) and `oracle.py`. **11 killed by the PR's tests, 7 survive them; all 18 detected** (L395 checks
all 18 ran).

| id | hybridkem.go | change | PR tests | killing PR tests / review detector | log |
|---|---|---|---|---|---|
| M01 | L225 | ct tamper `^= 0x01` -> `^= 0x00` | killed | TestHybridKEMTamperedCiphertext | L307 |
| M02 | L227 | X25519 tamper no-op | killed | TestHybridKEMTamperedX25519 | L312 |
| M03 | L229 | tag tamper no-op | killed | TestHybridKEMTamperedConfirmationTag | L317 |
| M04 | L231 | `[:10]` -> `[:]` | killed | TestHybridKEMTruncatedCiphertext | L322 |
| M05 | L267 | `if false && !hmac.Equal(...)` | killed | 3 tamper tests; edges E02,E03,E08-E10,E14-E17 | L327 |
| M06 | L270 | `ConfirmationOK = false` | killed | TestHybridKEMUntampered; E01; oracle | L332 |
| M07 | L249 | `DecapsulationError = nil` | killed | TestHybridKEMTruncatedCiphertext; E04-E07 | L337 |
| M08 | L249-250 | `if false {` after Decapsulate | killed | TestHybridKEMTruncatedCiphertext; E04-E07 | L342 |
| M09 | L176 | FailureTLS -> FailureTransport | killed | TamperedCiphertext, TruncatedCiphertext | L347 |
| M10 | L178 | `Decision.Error = ""` | killed | TestHybridKEMTamperedCiphertext | L352 |
| M11 | L183 | `logger.Log` removed | killed | TestHybridKEMTamperedCiphertext | L357 |
| M12 | L133 | `h.Write(ssX25519)` removed | **survived** | review: TestReviewOracle + oracle.py `secret`,`tag` 100/100 | L362 |
| M13 | L134 | `h.Write(ssKEM)` removed | **survived** | same | L367 |
| M14 | L133-134 | combiner order swapped (= draft order) | **survived** | same | L372 |
| M15 | L142 | label `key confirmation` -> `key-confirmation` | **survived** | oracle `tag` 100/100 | L377 |
| M16 | L152 | `h.Write(serverEK)` removed | **survived** | oracle `transcript`,`tag` 100/100 | L382 |
| M17 | L154 | `h.Write(clientX25519Pub)` removed | **survived** | **edge E10 accepted** + oracle `transcript`,`tag` | L387 |
| M18 | L155 | `h.Write(ciphertext)` removed | **survived** | oracle `transcript`,`tag` 100/100 | L392 |

A PR-side test that kills all seven survivors: a known-answer test that fixes `ssX25519`, `ssKEM`, `ek`, both X25519
shares and `ct` and compares `deriveSecret`, `transcriptHash` and `confirmationTag` to constants (computed outside
Go, e.g. with `oracle.py`), plus the E10 case (`x25519Pub[31] ^= 0x80` must fail key confirmation). M14 deliberately
equals the draft's order: the test should pin whichever order the authors choose.

### Disclosures

- Dry runs before the freeze (not published): dev03 stopped by me at the mutant step after it showed a runner bug
  (the mutant loop's `REVIEW_N=100` did not reach the container, so the oracle count check failed for every
  mutant); fixed, plus an edge-mismatch parser fix and a shared Go build cache. dev04 (4 mutants) and dev05 (all
  steps, `RESULT fails=0`, same file hashes as the freeze) followed. The recorded run is the first run of the frozen
  commit.
- `fresh-clone.sh` section B's label reads "anonymous postfiatpostfiatd clone" (a copy-edit slip from the template);
  the clone URL it uses is `https://github.com/postfiatorg/postfiatd.git` (fresh-clone.sh L18). Left as frozen.
- Not reimplemented: ML-KEM itself. The oracle checks that both sides' ML-KEM secrets agree, the sizes, and
  everything built on top; ML-KEM correctness rests on Go's `crypto/mlkem`.

## Reproduce

```sh
git clone https://github.com/postfiatorg/postfiatd.git /path/postfiatd
bash review-run.sh /path/postfiatd /path/scratch /path/out | tee run.log    # needs docker, git, curl, python3
# or, from nothing but this repo's commit:
bash fresh-clone.sh <commit-sha> | tee fresh.log
```

Runtime about 15-25 minutes on 2 CPUs (most of it is the mutant loop: two container runs per mutant).

## Findings

- **F1 — not the X25519MLKEM768 layout it names (S1-S3).** The header (L3-10) says the file models X25519MLKEM768
  "as used by X25519MLKEM768", but the ML-KEM roles are reversed (server holds the decapsulation key, client
  encapsulates; draft-05 L192-196/L231-235 and Go 1.24 have the client generate the ML-KEM key and the server
  encapsulate) and the combiner hashes `ss_x25519 || ss_mlkem`, while draft-05 L267-269 puts the ML-KEM secret first.
  The SHA-256-for-HKDF simplification is declared (L26-28); these two are not. Suggest: swap roles and order, or list
  both in the simplification paragraph.
- **F2 — doc comment L103-105 is wrong for invalid X25519 shares.** "False with a nil DecapsulationError is the
  signature of a tampered flight detected at key confirmation": edge rows E11 (all-zero share), E12 (u=1) and E13
  (31-byte share) end with `confirmation_ok:false`, `decapsulation_error:""` and an error that is NOT a
  `*KeyConfirmationError` (ECDH low-order / parse error). Suggest: make the signature `IsKeyConfirmationError(err)`.
- **F3 — the transcript and combiner are untested.** Mutants that drop `ek`, the client X25519 share or the ciphertext
  from the transcript (M16-M18), or drop/reorder/relabel combiner inputs (M12-M15), all pass the PR's tests. Edge E10
  shows why one of them matters: flipping the top bit of the client share (`[31]^=0x80`) gives the SAME X25519 secret
  (X25519 masks that bit, RFC 7748 section 5), so only the transcript binding rejects it. Suggest: a known-answer test
  for `deriveSecret`/`transcriptHash`/`confirmationTag` on fixed inputs, plus the E10 case.
- **F4 — unknown TamperMode runs untampered.** `TamperMode(99)` (row C06) has no `default:` in the switch (L223-232),
  so it runs an untampered handshake and logs a success decision.
- **F5 — some error paths log no decision.** L189-214 return `nil, err` before `finish` exists for the result, so a
  key-generation or agreement error logs no decision event, although L159-164 says every run logs one. Not reachable
  without a failing `crypto/rand`; noted for when the model grows.
- **F6 — encapsulation-key check not exercised (S6).** `ek` is taken from the in-process key, never parsed from bytes,
  so the FIPS 203 7.2 check the draft requires (L251-254) cannot be tested by this model.
