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

Recorded run: `logs/01-recorded-run.log` = `fresh-clone.sh 4b65373db24b39016a6ebda725a4f5f31ac04008` (anonymous clones of
this repo at the freeze commit and of postfiatl1v2, the CLONED `review-run.sh` rerun, raw-URL check), started
2026-12-25T10:22:10Z: `RERUN_RESULT fails=0` (L1171), `FRESH CLONE 4b65373db24b39016a6ebda725a4f5f31ac04008 fails=0`
(L1189). `logs/01-out/` is that run's kept out dir (per-tree test logs, npm log, vector/restore outputs, edge matrices,
one log per mutant). The scripts in this folder are byte-identical to the freeze commit (`git diff --stat 4b65373d HEAD
-- '*.sh' '*.py' '*.rs'` is empty); only this README, `SHA256SUMS` and `logs/` were added after the run.

### Tests per tree (step 3, 4)

| Tree | rpc_sdk `root_accounts` | wallet_wasm lib | COUNT (Rust) | wallet-web `node --test` |
| --- | --- | --- | --- | --- |
| base `81ce9a9f` | 3 passed, 0 failed (L134) | 29 passed (L167) | `COUNT base passed=32 failed=0` (L173) | 381 / 381 pass (L307) |
| head `c9170258` | 8 passed, 0 failed (L187) | 29 passed (L220) | `COUNT head passed=37 failed=0` (L226) | 382 / 382 pass (L314) |
| merge (main + head) | 8 passed, 0 failed (L240) | 29 passed (L273) | `COUNT merge passed=37 failed=0` (L279) | 382 / 382 pass (L321) |

The 5 new `recovery_phrase::` tests pass by name at head (L177-181) and merge (L230-234); the +1 node test is
`wasm-recovery-phrase.test.js` (L322-323). Scope: 17 files (L54), merges onto main without conflicts (L80), merge tree
= head tree `ff474e33` (L82).

### Independent recompute and byte-exact restore (step 2, 5)

`vectors.py` (stdlib only) reproduces all 8 24-word trezor/python-mnemonic seeds (L105-106) and all 6 published
vectors (L109-115, `VECTORS cases=6 fails=0`). `restore-phrase` with the head and merge binaries gives the vector
address for every case (L326-332, L343-349); every backup's entropy / seed equals the recompute and both backup
SHA-256 equal the vector's (L342, L359). Create -> delete -> restore from the stdin words gives the same address and
byte-identical root and everyday backups (E28, L416); `verify-phrase` with a matching address writes nothing and
leaves mtimes unchanged (E17, L402).

| Vector | chain | index | passphrase | root entropy (recompute = backup) |
| --- | --- | --- | --- | --- |
| 0 | postfiat-devnet-2 | 0 | '' | `086b3284...` |
| 1 | postfiat-devnet-2 | 0 | 'TREZOR' | `df03c01d...` |
| 2 | postfiat-devnet-2 | 1 | '' | `65e489cf...` |
| 3 | postfiat-devnet-3 | 0 | '' | `f3f19543...` |
| 4 | postfiat-devnet-2 | 0 | '' | `63f54a91...` |
| 5 | postfiat-devnet-2 | 7 | 'Straße ① Å' | `084fd3b9...` |

Full values per vector: L109-114 (recompute) and L335-340 (head backups). The review-only wasm test (`edge_wasm.rs`)
shows the browser path `option_d_inputs` gives the same root entropy / everyday seed for all 6 (L502-507, L512).

### Fail-safe edge matrix (step 6)

63 rows on head (L363-428) and merge (L431-496), `rows=63 fails=0` on both, verdicts identical row by row (L498).
Rows cover unknown word, bad checksum, 23/25/12 words (create and verify), case/tab/CRLF words, NFC vs NFD
passphrase, CRLF / no newline / trailing space / lowercase / BOM / tab / NUL / empty / two-line / inner-CR passphrase,
the 4096-byte passphrase cap before and after NFKD, the 16 KiB input cap, non-UTF-8 words, the words passed as a path,
account index 2^31-1 / 2^31 / 2^32-1 / -1 / +1 / abc / repeated, verify match / mismatch / invalid address, missing /
read-only / half read-only output dirs, root = everyday path, dangling symlink, an existing output with rollback of
what was already created, stdin modes, unknown / missing / extra arguments, file modes under umask 000 (all 0600,
E31 L423), phrases of 127/128/129 bytes (the HMAC key boundary, L424-426), and no word or passphrase in any refusal
(E33, L427). Each row prints its raw values (rc, stdout, stderr, files with mode + sha256 prefix, compared values).

### Mutants (step 8)

26 mutants (`mutants.py`), each applied alone to a head copy (`MUTANT_APPLY` lines carry the head file:line).

| Id | Change (mutants.py line) | PR tests | Killing PR test (log line) | Review checks |
| --- | --- | --- | --- | --- |
| D01 | words not lowercased (L17) | killed | `phrases_restore_the_browser_wallet_byte_for_byte` (L549) | detected (L556-558) |
| D02 | passphrase not NFKD (L18) | killed | same (L570) | detected (L577-579) |
| D03 | account index without hardened bit (L20) | killed | same (L591) | detected (L603-615) |
| D04 | key index 0 instead of hardened 0 (L22) | killed | same (L627) | detected (L639-651) |
| D05 | root / everyday roles swapped (L24) | killed | same (L663) | detected (L675-687) |
| D06 | 2047 PBKDF2 rounds (L26) | killed | same (L699) | detected (L711-723) |
| D07 | 128-byte HMAC key hashed first (L27) | **survived** (L735) | - | detected by E32-phrase-128-bytes (L739) |
| D08 | salt prefix 'mnemonic ' (L29) | killed | same (L751) | detected (L763-775) |
| D09 | chain ID left out of HKDF info (L31) | killed | `a_phrase_gives_each_chain_its_own_wallet` + vector test (L787-788) | detected (L801-813) |
| D10 | index 2^31 accepted (L32) | killed | `bad_phrases_are_refused_without_a_file_or_a_leaked_word` (L825) | detected (L831-832) |
| D11 | 4096-byte passphrase refused (L33) | **survived** (L844) | - | detected by E11-passphrase-4096-ascii (L848) |
| D12 | trailing passphrase whitespace trimmed (L35) | **survived** (L860) | - | detected by E09-passphrase-trailing-space (L864) |
| R01 | verify-phrase accepts any address (L39) | killed | `bad_phrases_are_refused...` (L876) | detected (L882) |
| R02 | control characters accepted (L41) | killed | same (L894) | detected (L900-903) |
| R03 | BOM accepted in the passphrase (L43) | **survived** (L915) | - | detected by E10-passphrase-bom (L919) |
| R04 | CRLF passphrase file refused (L44) | **survived** (L931) | - | detected by E08-passphrase-crlf (L935) |
| R05 | 16385-byte input accepted (L46) | **survived** (L947) | - | detected by E12-words-16385-bytes (L951) |
| R06 | read error repeats the path (L47) | killed | `bad_phrases_are_refused...` (L963) | detected (L969-970) |
| R07 | create-phrase accepts - for the words (L49) | killed | same (L982) | detected (L988) |
| R08 | empty passphrase file accepted (L50) | killed | same (L999) | detected (L1005) |
| R09 | index masked to 31 bits (L51) | killed | same (L1017) | detected (L1023-1025) |
| P01 | no rollback of created files (L53) | killed | `an_existing_output_is_kept_and_leaves_no_partial_wallet` (L1037) | detected (L1043-1046) |
| P02 | files created one by one (L55) | killed | same (L1058) | detected (L1064-1068) |
| P03 | existing output overwritten (L61) | killed | same (L1080) | detected (L1086-1090) |
| W01 | wasm path derives the next account (L62) | **survived** (29/29 wasm tests, L1102) | - | detected by the review wasm test (L1104-1105) |
| W02 | wasm path ignores its chain (L64) | **survived** (29/29, L1116) | - | detected by the review wasm test (L1118-1122: case 3 devnet-3 gives the devnet-2 root) |

Totals (L1144-1169): 18 killed by the PR's tests, 8 survive them (D07 D11 D12 R03 R04 R05 W01 W02, predicted in
`review-run.sh` L34 before the run), all 26 detected by the review checks. The pinned-head citations of the review are
graded in step 9 (L1130-1142, 12 `CHECK ok`).

### Findings (posted as a COMMENT review)

1. **The wasm change is not built or tested by CI.** `crates/wallet_wasm/src/lib.rs` compiles `root_account_signing.rs`
   only with `new-devnet-accounts` (L85-87); no workflow names wallet_wasm and no crate depends on it (L88-89). With the
   feature on, all 29 wallet_wasm tests pass at head and merge (L220, L273).
2. **The wasm test does not pin values.** `option_d_enforces_mnemonic_entropy_and_separates_roles`
   (`root_account_signing.rs` L191-201 at head, L196 cited in step 9) only asserts inequality, so W01 / W02 survive;
   asserting `option_d_inputs` against `recovery-phrase-vectors-v1.json` (as `edge_wasm.rs` does) catches both.
3. **Six boundaries have no PR test** (D07 D11 D12 R03 R04 R05 above): the 128-byte HMAC key (`phrase.rs` L87), the
   4096-byte passphrase cap (L71), trailing passphrase whitespace kept (L66), BOM refusal and CRLF acceptance
   (`root_account.rs` L208, L206), the 16 KiB input cap (L192).
4. **Words and passphrase both on stdin** (E29, L417): `--passphrase-file -` is read first (`root_account.rs` L610 /
   L641), takes the 24-word line as the passphrase, then the words read empty stdin: refused with `expected 24 words,
   found 0`. Safe (no file, nothing leaked) but misleading; refusing `-` twice would be clearer.
5. **Repeated `--account-index`**: the last value wins (`root_account.rs` L213; E16, L401). Refusing a repeated option
   would avoid a silently different wallet.

## Deviations

1. `logs/01-out/` files are the run's kept out dir copied after the run with the scratch path replaced by `<scratch>` /
   `<tmp>` (the transcript's own redaction): 8 replacements in `edge-head.log`, `edge-merge.log`, `mut-P02.log`,
   `mut-R07.log`; nothing else changed.
2. The repo's `.pubscan.conf` gets one `[allow-paths]` line, `reviews/pr891-root-account-phrase/logs/* = secret-key`:
   the logs print seeds and entropy derived from PUBLIC test phrases (trezor vectors, the PR's published vectors,
   phrases made up by `edge.py`), which the scanner's `secret-key` rule cannot tell from real keys.

## Verification follow-up (after the submission)

`logs/03-e17-probe.log`: a supplementary, separately recorded probe for edge row E17 (`verify-phrase` with a matching
address writes nothing). The recorded E17 row compares the listing and `st_mtime_ns` before and after in code
(`edge.py` L249-254) but prints only the after listing; `verify/probe_e17.py` imports the same frozen `edge.py`
(`listing`, `run`, `phrase_cmd`) and prints both snapshots (listing, `st_mtime_ns`, size, full sha256) around the same
call, on a fresh build of the PR head (`verify/run-e17-probe.sh`, same build settings as `inner.sh`, `--network none`
for build and probe). Result: `COMPARE listing_equal=True mtime_equal=True -> ok (nothing written)`. Both scripts are
published byte-identical to the copies that ran (the log prints `probe_e17.py`'s sha256).
