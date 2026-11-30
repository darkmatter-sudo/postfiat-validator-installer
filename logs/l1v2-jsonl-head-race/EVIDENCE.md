# postfiatl1v2 #333: JSONL head race, locked reread on mismatch, raw logs and evidence map

- Issue: https://github.com/postfiatorg/postfiatl1v2/issues/333
- PR: https://github.com/postfiatorg/postfiatl1v2/pull/349, head `70508152510c9ee7b51fbe9602bb054f0c37ef7e`, base `f6fd31608933bd58c95a4b2d659e0c48d71531ca`
- Changed file: `crates/storage/src/lib.rs` (+387/-21), fix and tests only

| File | What it is |
|---|---|
| 01-fresh-clone.log | anonymous fresh clone of the PR branch, recorded by `fresh-clone.sh`, unedited (2026-11-30 06:39:24Z-06:52:19Z UTC) |
| fresh-clone.sh | the recorder: clone, diff checks, RED tree derivation, RED/GREEN, full crate, fmt, clippy |
| l1v2-cargo.sh | the throwaway container every cargo step runs in (`--rm --network none --cpus 2 --memory 4g --memory-swap 4g`, debuginfo 0, `CARGO_NET_OFFLINE=true`) |

`fresh-clone.sh` and `l1v2-cargo.sh` were not changed after 06:24Z (before the recorded run). Their sha256 was
recorded at 06:39Z, before the run started, and still matches at commit time: `0536322944e3af51...e9237`
fresh-clone.sh, `5b5adb4a42ba8706...06846` l1v2-cargo.sh. RED and GREEN use two separate target caches. They are
created empty at the start of the run (fresh-clone.sh L18-L20) and deleted at the end, so every result was built
during this run (01 L74 and L130: `Compiling postfiat-storage` on each tree). No host node was touched: the validator
and sentry `postfiatd` containers kept running, and every build ran in the throwaway container.

## Requirement -> evidence

| Card requirement | Code at PR head | 01-fresh-clone.log |
|---|---|---|
| Fresh clone, HEAD equals the PR head | - | L2-L8 `match=yes`; L438 HEAD unchanged, tree clean after all runs |
| Branch from pinned base `f6fd3160` | - | L9-L10 base is an ancestor; L11-L12 one commit, `parent=f6fd31608933...` |
| Fix and tests only in `crates/storage/src/lib.rs` | - | L14-L18 name-status/numstat: 1 file, 387+/21-; L20-L32 all 12 hunks |
| Root cause (base line refs) | base [L992](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L992) lock, [L1027](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1027) record synced, [L1033](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1033) head written; unlocked read [L1066](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1066)-[L1071](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1071), [L1887](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1887); errors [L1963](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1963), [L1133](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1133), [L1900](https://github.com/postfiatorg/postfiatl1v2/blob/f6fd31608933bd58c95a4b2d659e0c48d71531ca/crates/storage/src/lib.rs#L1900) | RED L108-L111: 180 of 212 concurrent reads fail with `storage_legacy_jsonl_head_rollback ... possible rollback` on base code |
| Only the mismatch path takes the shared lock and rereads once | [L1076-L1089](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L1076-L1089): the first read takes no lock; only `is_jsonl_tail_mismatch` errors lead to one `read_jsonl_records_once` under the lock | L143/L176/L209 mid-append read ok |
| Bounded lock timeout -> `storage_legacy_jsonl_head_busy` | [L70](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L70) 2 s; [L1134-L1146](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L1134-L1146) `WouldBlock` | RED L88/L93 FAIL; GREEN L153/L187/L220 ok |
| Missing/unopenable lock keeps its original behaviour, lock file never created | [L1106-L1109](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L1106-L1109) `File::open` only, `None` -> original error | `jsonl_read_keeps_the_rollback_error_without_a_usable_lock_file` RED L86, GREEN L142/L175/L208 ok |
| Write path, head format, MACs and unrelated reason codes unchanged | hunks L21-L32 are the import, timeout const, read path, the five error constructors and the marker type; none touch `append_jsonl_record`/`write_jsonl_head` | L34-L38 reason-code counts in production code, base vs head: rollback 3/3, partial suffix 1/1, trailing bytes 1/1, new `head_busy` 0/1 |
| Unchanged rollback assertions | test helper [L3835-L3842](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3835-L3842) (`InvalidData` + `storage_legacy_jsonl_head_rollback`) | L39: 0 lines deleted inside `mod tests`. The existing rollback tests pass on RED and GREEN: `deleted_jsonl_tail_is_rejected_by_authenticated_head` L83/L140, `deleted_jsonl_head_is_rejected_when_log_remains` L80/L137. New rollback tests pass on both: crash state L85/L141, stale head L102/L144 |
| Tests: mid-append, rollback/stale, busy timeout, 2,000-record stress | [L3846](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3846), [L3873](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3873), [L3890](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3890), [L3923](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3923), [L3956](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3956), [L3998](https://github.com/postfiatorg/postfiatl1v2/blob/70508152510c9ee7b51fbe9602bb054f0c37ef7e/crates/storage/src/lib.rs#L3998) | see RED/GREEN rows |
| RED tree = base + only the test hunks | - | L33 `mod tests` at base L2563 / head L2666; L54-L62 RED diff 263+/0-; L63-L65 two insertions inside `mod tests`; L66-L69 0 deletions, non-test part == base, test module == PR head, added lines == PR's test-module additions; L70 RED file sha256 |
| Expected RED | - | L71-L124: 16 passed, 3 failed (`jsonl_read_during_append...` L97, `jsonl_read_returns_head_busy...` L93, `jsonl_reads_concurrent_with_2000_appends...` L112), exit 101 L124. These are the three tests that need the fix |
| Complete GREEN at PR head (stress run 3 times) | - | L125-L227: 19 passed, 0 failed, 1 ignored, exit 0, three times (L159/L161, L192/L194, L225/L227). Stress: 2000 appends, 102/118/109 concurrent reads, 0 failed, 0 busy (L156/L189/L222) |
| Full `postfiat-storage` suite | - | L229-L386: lib 119 passed, 0 failed, 2 ignored (manual height-scaling tests, ignored on base too) L359; bins 0 tests; `transactional_process_crash` 1 passed L378; doc-tests 0; exit 0 L386 |
| `cargo fmt --check` | - | L388-L389 exit 0 |
| clippy, warnings denied | - | L390-L437 `cargo clippy --offline --locked -p postfiat-storage --all-targets -- -D warnings`, exit 0 L437 |
| Throwaway 4 GiB Docker container, no network | `l1v2-cargo.sh` L9-L15 | L41-L46 inside the container: memory.max 4294967296, swap 0, cpu.max 200000/100000 (2 CPUs), only `lo`, uid 1001 (not root), github.com unresolvable; rustc/cargo 1.95.0 L47-L52 |
| CI results, pre-existing failures named | - | see below |

## CI on PR #349 (head 70508152)

All 16 checks finished (last at 06:54:55Z): 14 success, 1 skipped (`official-mainnet-fork`), 1 failure.

- `build-lane-export-identity` failed at the step "Compare with the committed identity"
  ([run 46362652908](https://github.com/postfiatorg/postfiatl1v2/actions/runs/46362652908)). The same step fails on
  main `0a25ebe3` ([run 46356612108](https://github.com/postfiatorg/postfiatl1v2/actions/runs/46356612108)) and
  `ba3b8a1b`, and on other open PR branches the same morning. The failure is older than this PR, and this PR does not
  touch the lane export.
- Success: build, check, test, test-workspace, test-pq, test-pq-local-chain, test-node-orchard, release-node,
  rust-supply-chain, public-tree-hygiene, python-sdk, wallet-and-proxy, evm-contracts, open-reserve-proof-kit.

## History

The recorder had three unpublished dry runs. Dry run 01 had a grep flag conflict. Dry run 02 shared one target cache
between RED and GREEN, so cargo's mtime fingerprint reused the RED test binary for GREEN; the fix was separate caches
(the pass/fail results above do not depend on this). Dry run 03 passed every stage. The PR code was not changed after
the PR was opened.
