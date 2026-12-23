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

## Recorded run

| Log | What | Result |
| --- | --- | --- |
| `logs/01-recorded-run.log` | `review-run.sh` from a `git archive` copy of commit `7375b90af926bf54dd244d49d0a6f7ef9f61d7e7`, started 2026-12-23T15:09:54Z, ended 16:37Z (header L1-6 has the bundle file hashes) | `RESULT fails=0` (L559), 71 `CHECK ok`, 0 `CHECK FAIL` |
| `logs/02-fresh-clone.log` | `fresh-clone.sh` at the commit that added this table (added in the next commit, log only) | see that log's last line |

`FAILED` lines in `01-recorded-run.log` (L121-165) are cargo output of the Rust mutants. Each is the expected kill,
graded by the `CHECK ok   mutant R... killed` line under it.

## Clause-to-evidence table (task card, Steps 1-5)

`RUN` = `logs/01-recorded-run.log`.

| Card clause | Evidence |
| --- | --- |
| 1. fresh clone of the pinned revisions | `review-run.sh` clones head/base/main fresh into scratch; RUN L2-4 (pins), L11 (head still 7b3cb398), L14 (API: open, unmerged), L15 (merge base = base) |
| 1. diff scope, no non-test Rust | RUN L16-24 (diffstat), L33 (non-test .rs=0), L34 (8 files, no Rust outside test files), L35-36 (no `cfg(not(test))` code) |
| 1. merge onto main ba4ad64f | RUN L50 (no conflicts), L52 (merge changes exactly the 8 files), L53-54 (new fastpay.rs source pin matches head and merge). Main moved on during the run (RUN L12); the merge uses the card's pin |
| 2. both named Rust tests at head | RUN L100-102 |
| 2. mutated pruning copy that lets the second order be signed, red/green | R2 (`mutants.py`): RUN L130-145, L173 (`unwrap_err` on `Ok`: the key signed the second order); green at head RUN L100. R1 RUN L117-129, L172 |
| 3. Lean 4.20.0 pinned, checker at head and base | RUN L177 (tarball sha256 = repo pin), L184 (`lean --version`), L185 (lean4checker pin); head L266-269, base L350-353, merge L433-436 |
| 3. theorem results | RUN L437-439 (fastpay-v3 manifest: head 158 theorems / 661 definitions, base 150 / 615, merge 158 / 661) |
| 3. axiom results | RUN L450-460 (`#print axioms`, 8 new theorems, only `propext`, `Classical.choice`, `Quot.sound`) |
| 3. weakened-rule rejection | RUN L476-512 (W1-W5 each break `SignerRecord.Sound.act`) |
| 3. >= 5 more Rust/Lean mutants with expected kills | L1-L3 RUN L521-538; R1-R4 RUN L113-173 (7 beyond W1-W5) |
| 4. Lean model vs Rust signer WAL and compaction, gaps at file:line | table "Model vs code" above; every cited line is grepped at the pinned head in RUN L541-557 |
| 4. one AI-disclosed COMMENT review | linked in `logs/02-fresh-clone.log` section D (state `COMMENTED`) |
| 5. runner, raw logs, README, table here | this folder; `SHA256SUMS` lists every file |
| 5. anonymous fresh clone, pinned checkout, SHA-256, passing rerun | `logs/02-fresh-clone.log` |

## Deviations

- Lean runs in a throwaway `rust:1.95.0-bookworm` container with Lean 4.20.0 installed from the release tarball that
  matches the repo's own sha256 pin (RUN L177-184), not in a separate Lean image.
- The PR author's fork CI has weakened copies in a fork-only workflow that is not part of the PR, so the five
  weakened copies W1-W5 are my own (`mutants.py`).
- `edge_pr886.rs` is a review-only test, inserted into a scratch copy and never pushed upstream.
