# Review of postfiatl1v2 PR #921: run the whole node suite with root accounts

Independent Linux review of [postfiatorg/postfiatl1v2#921](https://github.com/postfiatorg/postfiatl1v2/pull/921)
(goodalexander, "CI: run the whole node suite with root accounts"), prepared by an AI coding agent operated by
darkmatter-sudo. Listings and targeted tests only; no full test suite was run.

| Pin | SHA |
| --- | --- |
| PR head reviewed | `117759be7b313578e51b6c59d96272983aa22b2a` |
| Stacked base (branch `test-cut-main`, = #920 head) | `6172aadd5990f67fe3fbb4b19b2c57feba27d23b` |
| main used for the red-check comparison | `e37fe9618964344a525c36899f3db728e6175bd2` |
| Runner code freeze (this folder, everything except `README.md`, `SHA256SUMS`, `logs/`) | `401302cfdeb9ae28ce3f89788dba6e58c8fe9189` |

Later pushes to the PR are not reviewed here.

Builds run in throwaway `rust:1.95.0-bookworm` containers (`--network none`, `--memory 4500m --cpus 3`,
`CARGO_BUILD_JOBS=1`, `CARGO_PROFILE_{DEV,TEST}_DEBUG=0`, `cargo test --locked --offline`) on a 4-CPU / 7.8 GiB host.
With debuginfo or two jobs the `postfiat-node` lib + lib-test compile is OOM-killed under that cap, so the wall times
below are for this host and these settings, not CI's. No live node, key, wallet or RPC is touched.

## Files

| File | What it does |
| --- | --- |
| `review-run.sh` | The runner: pins, listings with wall times, the PR's split check on both builds, claim reconciliation, red-green, four workflow mutants, the targeted `test-node-root` reproduction, the offline triage. Prints `CHECK ok/FAIL` lines and ends with `RESULT fails=N`; exit 0 only if N=0. |
| `claims_pr921.py` | Recounts every number in the PR body from the listings. It loads the PR's own `scripts/check-rust-ci-test-split` as a module, so command parsing, test ownership and filter matching are the PR's. |
| `mutants_pr921.py` | Writes the four workflow mutants M1-M4; each anchor must match exactly once. |
| `triage.sh` | Offline triage of the red checks from the exported job logs in `joblogs/`. |
| `joblogs/` | 10 raw GitHub Actions job logs (4 head, 3 base, 3 main; gzip -n), `SHA256SUMS` of the raw text and `JOBS.tsv` (job id, run id, head SHA, name, conclusion from the public jobs API). |
| `pr921-body.md` | The PR body the claims were read from (the runner compares its sha256 with the live API body). |
| `fresh-clone.sh` | Clones this repo anonymously at a pinned commit, prints sha256 of the bundle files and runs the cloned `review-run.sh`. |
| `logs/01-fresh-clone-run.log` | The recorded run: `fresh-clone.sh 401302c...` from an anonymous clone, cold Rust target. |
| `logs/01-out/` | Every listing, check output and test transcript that run wrote (sha256 at the end of the log, L727-L753). |
| `SHA256SUMS` | sha256 of every file in this folder except itself. |

## Run it

```sh
bash reviews/pr921-ci-test-split/fresh-clone.sh <commit sha of this repo> <postfiatl1v2 clone> <new work dir>
bash reviews/pr921-ci-test-split/review-run.sh <postfiatl1v2 clone> <new scratch dir> <new out dir>
```

Needs git, curl, python3 with PyYAML, docker and the local image `rust:1.95.0-bookworm`, plus about 20 GiB free.
The pinned commits are fetched by SHA, so any full clone of the public repo works. The recorded run took
09:30:03Z-11:17:00Z, 1 h 47 min (start from log L1, end = the log's last write; cold target, crates registry and toolchain
reused).

## Results (line numbers are in `logs/01-fresh-clone-run.log`)

### Step 1: listings, wall times, split check

| Item | Result | Log |
| --- | --- | --- |
| Pins, diff = the 3 PR files (+121 -15) | ok | L31-L38 |
| `cargo test --workspace -- --list` | 3273 tests, wall 2147 s | L44-L46 |
| `cargo test -p postfiat-node --features new-devnet-accounts -- --list` | 1915 tests, wall 1623 s | L47-L49 |
| Other-packages build of `test-node-root-orchard` (with / without `new-devnet-accounts`) | 1336 / 1263 tests, wall 1029 s / 847 s | L50-L56 |
| Split check, default listing | exit 0: 3273 tests, 0 run nowhere, 0 more than once | L69-L72 |
| Split check, root listing (`--build`) | exit 0: 1915 tests, 0 run nowhere, 0 more than once | L73-L76 |
| Job counts | test-node-root 1824 + 2 = 1826, test-node-root-orchard 89 | L77-L79 |

### Step 1: the PR's numbers

| Claim (PR body) | PR | This run | Log |
| --- | --- | --- | --- |
| test-node-root runs | 1,826 | 1826 | L472, L483 |
| test-node-root-orchard runs | 89 | 89 | L473, L483 |
| root build: tests listed | 1,915 | 1915 | L474 |
| root build, base workflow: run nowhere | 1,832 | 1832 (the PR's own check says the same, L551-L552) | L475, L484 |
| ... of those, exist only in the root build | 178 | **203** (list L93-L295) | L489 |
| default build listed | 3,264 (listing at cc965154e) | 3273 at head | L477, L495 |
| other packages: root-only tests no base command ran | 16 (9 wallet, 3 SDK, 2 ordering, 2 storage) | **46** (wallet 9, SDK 3, ordering 2, storage 1, execution 30, types 1; list L299-L344) | L298, L478, L490 |
| other packages, head workflow: run nowhere | - | 0 | L345, L485 |
| `#[ignore]` tests in no job | 121 | **120** (PR's list holds 119 names) | L461-L463, L480, L491-L493 |
| ... without a reason | 1: `validator_loop_crash_restart_extended_soak` | 1, same test | L462, L488 |

Exact differences:

- **203 vs 178.** Root-build tests that no base-workflow command runs and that are not in the default listing
  (same binary + test name). Matching by test name only, or by the last path segment, changes nothing (0 and 2 of
  the 203 occur in the default listing). The full list is printed, so the 25 can be checked one by one.
- **46 vs 16.** Tests of the six other packages that exist only with `new-devnet-accounts` (in the
  other-packages listing, not in the same build without it) and that no base `rust-ci.yml` command ran.
  The PR's per-package numbers match for wallet (9), SDK (3) and ordering (2); storage is 1 not 2; the PR does not
  count execution (30: 29 `postfiat-execution` lib tests + `tests/root_profile_fastlane.rs`) or types (1,
  `keyed_ledger`).
- **120 vs 121.** "In no job" = no `--ignored` / `--include-ignored` command of `rust-ci.yml` or
  `release-build.yml` selects the test in a build where it exists. The PR body's list has 119 names; against it
  (L464-L466): `bridge_finality_trace` and `export` each exist twice (two binaries) and both are unrun, the list
  names each once; `fastpay_proxy_settlement` is on the list but `test-node-validator-loop` runs it with
  `--include-ignored`.

### Step 2: red-green and the four mutants

| Run | Result | Log |
| --- | --- | --- |
| head script + base workflow, root listing | **exit 1**: 1832 run nowhere | L498-L552 |
| head script + base workflow, default listing | exit 0 (reported only) | L553-L556 |
| base script + head workflow, default listing | **exit 1** on `test-node-root-orchard`'s other-packages command (`postfiat-storage loses features`): script and workflow must land together | L557-L592 |
| base script with `--build` | exit 2: option does not exist | L593-L596 |
| M1 omitted root-only test (`--skip owned_deposit_settlement_window_boundary` in the root job) | head check exit 1, `run nowhere: tests::fastpay_account_epoch::owned_deposit_settlement_window_boundary` | L619-L628 |
| M2 duplicate in one build (extra `--exact` run in the root build) | exit 1, `run more than once: ...owned_deposit_settlement_window_boundary` | L629-L638 |
| M3 root job masks a default-job omission (`--skip storage_migration::...missing_manifest_keeps_its_reason` in the default job) | default-listing check exit 1 `run nowhere`; control: root-listing check still exit 0 | L639-L652 |
| M4 `-p` feature mismatch (root timing step without `--features new-devnet-accounts`) | exit 1, 2 run nowhere in the root build | L653-L664 |

The mutant diff is at L599-L617; each head-check failure output is printed in full under its command.

### Step 3: red checks

Raw job logs are in `joblogs/` (gzip -n; sha256 of the raw text in `joblogs/SHA256SUMS`, re-checked at L710).
The card names three red checks; a fourth, `test-node-validator-loop`, was red too and is triaged the same way.

| Check | Head job | Base job | main e37fe961 | Verdict |
| --- | --- | --- | --- | --- |
| release-node | 162074227948 failure: 8 UNVERIFIED kinds, exit 1 | 162074230129 failure: the same 8 kinds | 162250902331 success, 0 UNVERIFIED | pre-existing on the stacked base, fixed on main |
| open-reserve-proof-kit | 162074226501 failure: A666 ELF SHA mismatch | 162074210435 failure: identical expected/got hashes | 162250902814 success | pre-existing, fixed on main |
| test-node-validator-loop | 162074228243 failure: `fastpay_proxy_settlement` panics at `fastpay_settlement.rs:95` (64 passed, 1 failed) | 162074230917 failure: same test, same line | 162250902415 success (65 passed) | pre-existing, fixed on main |
| test-node-root | 162074228228 failure: stack overflow in `tests::fastpay_account_epoch::six_member_replay_and_restart_recovery` (job log L651-L652) | job new in #921 | - | new; see below |

`test-node-root` reproduction (L671-L707): `fastpay_account_epoch.rs` L155-L158 runs `exercise_epoch(true, false)`
on the default test thread, while `on_large_stack` (same file, L317-L327) gives its siblings a 1 GiB stack "the keyed commit
nests deeper than the default test thread holds in a debug build". Before #921 the test ran only in
`release-node` with `--release` (main job log L2036: ok).

```sh
cargo test --locked -p postfiat-node --features new-devnet-accounts --lib -- --exact \
  tests::fastpay_account_epoch::six_member_replay_and_restart_recovery            # overflow, rc=101
RUST_MIN_STACK=1073741824 cargo test --locked -p postfiat-node --features new-devnet-accounts --lib -- --exact \
  tests::fastpay_account_epoch::six_member_replay_and_restart_recovery            # 1 passed
```

### Step 5: recorded run

`logs/01-fresh-clone-run.log`: anonymous clone at `401302c` (L2-L5), sha256 of the bundle files (L6-L15),
`review-run.sh` from that clone, `RESULT fails=0` (L755), exit 0 (L756-L757).

Smaller observation (pre-existing at base and main): the split check reads `release-node`'s
`--exact "${tests[@]}"` step literally and reports it as "0 tests" (L564), so the tests in that array do not count
toward the release-node key.
