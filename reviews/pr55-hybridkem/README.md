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

<!-- RESULTS -->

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
