# Review of postfiatl1v2 PR #886: what the FastPay signer record may forget

Independent Linux review of [postfiatorg/postfiatl1v2#886](https://github.com/postfiatorg/postfiatl1v2/pull/886)
("FastPay signer record: prove what pruning must keep (#384)", kwandoletcher), prepared by an AI coding agent
operated by darkmatter-sudo.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `7b3cb39864ac9cb9ae15058296da769e11a956a2` |
| PR base (= merge base) | `804fdb674699c5e39db2355158d9ca9dfe2c9676` |
| main used for the merge test | `ba4ad64f9ad29c300a3eb320a0e63c2c3fe22c1a` |

Everything runs in throwaway `rust:1.95.0-bookworm` containers (4 GiB, 2 CPUs, as the calling user). No running
node, key, wallet or RPC is touched.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner. Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. |
| `inner.sh` | The in-container phases (Rust tests and mutants, Lean install, repo checker, axioms, Lean mutants). |
| `mutants.py` | The 12 mutants: 5 weakened copies of the safe rule (W1-W5), 3 other Lean mutants (L1-L3), 4 Rust mutants (R1-R4). Each edit must match exactly once. |
| `edge_pr886.rs` | A review-only signer test, inserted into a scratch copy of `tests.rs` (never pushed upstream). |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, checks the bundle's SHA-256 values and re-runs `review-run.sh`. |
| `logs/` | Raw logs of the recorded runs. |

## Run it

```sh
bash review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
```

Needs git, python3, curl, zstd, docker and the local image `rust:1.95.0-bookworm`, plus about 20 GB free under the
scratch directory.

## Model vs code (cited at the pinned head)

`FS` = `crates/node/src/validator_signer_guard/fastpay.rs`, `SR` = `formal/lean/fastpay-v3/FastPayV3/SignerRecord.lean`,
`GT` = `crates/node/src/validator_signer_guard/tests.rs`.

| # | Lean model | Rust signer | Gap |
| --- | --- | --- | --- |
| G1 | `SR:40-43` `admits` refuses a claim whose lock closes at or below `prunedThrough` | `FS:552-788` `reserve_fastpay` has no height check and no pruning | Expected: #384 is not built. The `P` rule exists only in the model. |
| G2 | `SR:59-62` `pruneToTombstones` keeps the bare input reference; `SR:42` then refuses every later claim on it, the same lock included | `GT:2196-2197` keeps the whole `input|` entry (value = lock id); `FS:645-652` still re-accepts the same lock | The Rust test checks "keep the input entry"; the Lean proof is about "keep a tombstone". Both refuse the second order. They differ for a repeat request on the same lock: the tombstone refuses it. Neither result covers the other rule. |
| G3 | `SR:24-27` an entry is (input, lock) for votes and cancel attestations | `FS:410,427` v3 orders store the lock id; `FS:761` cancel attestations store the lock id; `FS:385,396` v2 orders store an order hash with no lock and no close height | v3 matches. v2 owned-lane orders are outside the model (the PR says so). |
| G4 | no `ord|`, `term|`, `termh|` entries | `FS:628` refuses a vote after a signed cancel (`term|`), `FS:676` refuses an ack for another digest (`ord|`), `FS:700` refuses a second terminal answer (`term|`) | `GT:2196-2197` close-pruning drops these keys even when it keeps the input entries. `edge_pr886.rs` shows each of the three refusals before pruning and their absence after. |
| G5 | the record is a list | `FS:195-202` refuses a WAL whose history has conflicting input entries | A compacted `lanes.wal` is re-read through this check; the model does not cover the file. |
