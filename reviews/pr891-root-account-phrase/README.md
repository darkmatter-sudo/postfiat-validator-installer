# Review of postfiatl1v2 PR #891: postfiat-root-account recovery phrases (create, restore, verify from 24 words)

Independent Linux review of [postfiatorg/postfiatl1v2#891](https://github.com/postfiatorg/postfiatl1v2/pull/891)
("postfiat-root-account: create and restore a wallet from 24 words", kwandoletcher), prepared by an AI coding agent
operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `c9170258bc912032f09c6a9b2d7052120953346e` |
| PR base (= main at review time, = merge base) | `81ce9a9fa9952f2d2982a76c1c32ec8e435fbb35` |

Every build and test runs in a throwaway container as the calling user with `--network none` and a memory cap
(`rust:1.95.0-bookworm`, 4 GiB, the toolchain `rust-toolchain.toml` pins; `node:20.20.2-bookworm`, 2 GiB, the CI's
node version). The network is used only for: `git ls-remote` / `git fetch` of the pins, one unauthenticated GitHub API
read of the PR, two raw files pinned to commits (BIP-39 `english.txt` from bitcoin/bips `79c931ea`, sha256
`2f5eed53...`; `vectors.json` from trezor/python-mnemonic `b57a5ad7`, sha256 `fa3b937b...`), `cargo fetch --locked`
and `npm ci --ignore-scripts` from the pinned lockfiles. Only public test phrases are used (the PR's published vectors
and phrases made up by `edge.py`); never fund any of them. No real key, wallet, fund, account, RPC or live network.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner, steps 1-9 below. Prints `CHECK ok/FAIL`, `COUNT` lines per tree, one `VEC` line per vector, one `EDGE` line per edge row, one `MUTANT_RESULT` per mutant, ends with `RESULT fails=N`. |
| `inner.sh` | Runs inside the Rust container: `fetch` (network), `tests TREE`, `wasmrev`, `mut ID` (all offline). Each tree has its own `CARGO_TARGET_DIR`. |
| `vectors.py` | Independent recompute with the Python standard library only: BIP-39 checksum from the word list, NFKD from `unicodedata`, PBKDF2-HMAC-SHA-512 twice (`hashlib.pbkdf2_hmac` and a hand loop over `hmac`), HKDF-SHA-384 (RFC 5869) by hand with the spec's salt, roles and framed info. `anchor` mode checks the checksum and PBKDF2 code against all 24-word English vectors of trezor/python-mnemonic. With a backup dir it compares each restored backup's `entropy` / `seed` bytes, address and SHA-256 with the recompute and the vector. |
| `edge.py` | Fail-safe edge matrix against a tree's `postfiat-root-account` binary. Every row prints the raw values it judges (rc, stdout, stderr, file names with mode and sha256, compared addresses / entropy bytes) and `ok` or `FAIL` against the expected behaviour printed on the row. |
| `edge_wasm.rs` | Review-only `#[test]` inserted into a copy of `crates/wallet_wasm/src/root_account_signing.rs`: `option_d_inputs` (the browser path, which this PR rewires to `phrase::inputs`) must give the root entropy / everyday seed that `vectors.py` printed, for all 6 vectors. |
| `mutants.py` | 26 named mutants: 12 derivation `D` (phrase.rs), 9 refusal / input `R` and 3 partial-output `P` (root_account.rs), 2 wasm-caller `W`. Each is (id, file, old, new, intent); `old` must occur exactly once at the head. |
| `fresh-clone.sh` | Anonymous clone of this repo at a pinned commit, SHA-256 check of this folder, anonymous clone of postfiatl1v2, rerun of the cloned `review-run.sh`, raw-URL check, review API read (`FC_RUN=0` skips the rerun). |

## Steps

1. **Pins and scope.** `ls-remote` main and `pull/891/head`, PR state from the API, 17 files. One clone per tree:
   `base`, `head`, `merge` (main + head, `git merge --no-ff`), `mut` (head, one mutant at a time). Whether the PR
   rebuilds the packaged wasm, and whether any workflow or crate turns on wallet_wasm's `new-devnet-accounts`
   feature (without it `root_account_signing.rs`, which the PR edits, is not compiled).
2. **Independent recompute.** Word list and trezor vectors by pinned URL + sha256; `vectors.py anchor`; the 6
   published vectors recomputed (seed, root entropy, everyday seed).
3. **Rust tests at base, head, merge.** CI's command `cargo test --locked -p postfiat-rpc-sdk --features
   new-devnet-accounts --test root_accounts` and `cargo test --locked -p postfiat-wallet-wasm --features
   new-devnet-accounts --lib` (debug profile), pass/fail counts per tree, the 5 new `recovery_phrase::` tests by name.
4. **wallet-web node suite at base, head, merge.** `npm ci --ignore-scripts` from the lockfile (unchanged by the PR),
   then `node --test src/lib/*.test.js` (the package's `npm test`) offline, counts per tree.
5. **Byte-exact restore.** `restore-phrase` for each vector with the head and merge binaries; `vectors.py` compares
   each backup's secret bytes with the recompute and each backup's SHA-256 with the vector.
6. **Fail-safe edge matrix.** `edge.py` on the head and merge binaries; verdicts must be identical.
7. **Review-only wasm test.** `edge_wasm.rs` on a copy of the head file, then the file is restored.
8. **Mutants.** Each mutant alone on the `mut` tree. PR tests: the 5 `recovery_phrase::` tests for D/R/P, the
   wallet_wasm lib tests for W (killed = a test fails). Review checks: `vectors.py` over the mutant's restored
   backups + `edge.py` for D/R/P, the review-only wasm test for W (detected = a check fails). The survivors of the PR
   tests are predicted in `review-run.sh` (`SURVIVORS`) before the run; each must be caught by the review checks.
9. **Citations.** Every file:line cited in the review is graded against the pinned head.

## Result

Filled in from the recorded run (`logs/`) after it completes.
