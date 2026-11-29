# postfiatl1v2 #332: `top` revision match, raw logs and evidence map

- Issue: https://github.com/postfiatorg/postfiatl1v2/issues/332
- PR: https://github.com/postfiatorg/postfiatl1v2/pull/339, head `657689647cf6a48b1c30d9627bd9eec807b3a968`, base main `f6fd31608933bd58c95a4b2d659e0c48d71531ca`
- Changed file: `crates/node/src/validator_top.rs` only

Every cargo command ran in a throwaway `rust:1.95.0-bookworm` container (`--rm --cpus 2 --memory 4g`, nice 15, 2 jobs,
`CARGO_PROFILE_DEV_DEBUG=0` / `CARGO_PROFILE_TEST_DEBUG=0`), toolchain 1.95.0 as pinned in `rust-toolchain.toml`, with
clippy and rustfmt added to a cached rustup home. No Post Fiat node was touched. The `Warning: can't set ...` lines under
`cargo fmt` come from the repo's own `third_party/fips204/rustfmt.toml` (nightly-only keys on a stable toolchain).

| File | What it is |
|---|---|
| 01-fresh-clone.log | anonymous fresh clone of the PR branch, recorded by `fresh-clone.sh`, unedited (19:58:22Z-20:11:12Z UTC) |
| fresh-clone.sh | the recorder that produced 01 (prints each command, then `# exit=`) |
| l1v2-cargo.sh | the container wrapper the recorder calls for cargo |

## Criterion -> evidence

| Card criterion | Code at PR head | 01-fresh-clone.log |
|---|---|---|
| Re-checked #332 and conflicting PRs, branched from pinned base | - | L9-L13: base is an ancestor, one commit on top of `f6fd3160` |
| HEAD matches the PR head | - | L8 `match=yes`; L370 HEAD unchanged and tree clean after all runs |
| L661 equality replaced by `revision_matches` | [L673](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L673), import [L12-L13](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L12-L13) | L236-L243 (the one line the red run reverts) |
| Pure helper extracted only for tests, no other behaviour change | [L658](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L658), [L664-L707](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L664-L707) | - |
| Test: 8-char prefix vs 40-char manifest -> UP TO DATE | [L1565](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1565) | red L289 FAILED, green L336 ok |
| Test: full 40-char equal -> UP TO DATE | [L1579](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1579) | red L286 ok, green L333 ok |
| Test: different 8-char, rolling -> ROLLING UPGRADE AVAILABLE | [L1592](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1592) | red L284 ok, green L331 ok |
| Test: activation release, matching short rev -> UP TO DATE, no ACTIVATION_IMMINENT | [L1606](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1606) | red L290 FAILED, green L337 ok |
| Test: activation release, mismatch -> activation alert + critical ACTIVATION_IMMINENT | [L1621](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1621) | red L287 ok, green L334 ok |
| Test: None and 7-char -> not up to date | [L1638](https://github.com/postfiatorg/postfiatl1v2/blob/657689647cf6a48b1c30d9627bd9eec807b3a968/crates/node/src/validator_top.rs#L1638) | red L288 ok, green L335 ok |
| Red on unfixed comparison | - | L234-L318: 7 passed, 2 failed (L315), exit 101 (L318) |
| Green on PR head | - | L323-L342: 9 passed, 0 failed (L340), exit 0 (L342) |
| cargo fmt --all -- --check | - | L24-L233, exit 0 (L233) |
| cargo clippy -p postfiat-node --all-targets --locked -- -D warnings | - | L343-L369, exit 0 (L369) |
| Only validator_top.rs changed | - | L14-L20: diff stat 1 file, 132+/4-; name-only lists one path |

The two FAILED lines and `exit=101` are the red run against the old comparison, on purpose. Clippy covered
`postfiat-node` (the crate changed); the workspace-wide `scripts/check` was not run. Maintainer merge is not a criterion.
