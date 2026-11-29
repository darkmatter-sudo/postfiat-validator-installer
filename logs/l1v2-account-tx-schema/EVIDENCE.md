# postfiatl1v2 #305: account-tx index schema docs at v6, raw log and evidence map

- Issue: https://github.com/postfiatorg/postfiatl1v2/issues/305
- PR: https://github.com/postfiatorg/postfiatl1v2/pull/342, head `12234644a084617a8ed223676d61918c50a10820`, base main `f6fd31608933bd58c95a4b2d659e0c48d71531ca`
- Changed files: `docs/runbooks/account-tx-index.md` (+9/-8), `docs/rpc/account-history.md` (+4/-3), `scripts/test_account_tx_doc_schemas.py` (+150/-0, new)

| File | What it is |
|---|---|
| 01-fresh-clone.log | anonymous fresh clone of the PR branch, recorded by `fresh-clone.sh`, unedited (2026-11-29 23:39:24Z-23:45:27Z UTC); the last line `exit=0` is the recorder's own exit status |
| fresh-clone.sh | the recorder that produced 01 (prints each command, then `# exit=`) |
| repro-305.sh | the live proof run inside the throwaway container (`--network none`): issue repro + verbatim runbook block from head and base |
| l1v2-cargo.sh | throwaway `rust:1.95.0-bookworm` build container (`--rm`, 2 CPUs, 4 GiB, debuginfo 0) |
| Dockerfile.repro | throwaway repro image `pft-l1v2-repro:305` = the build image plus jq |

The Python checks (L41-L209) ran with networking disabled (`unshare -rn`, shown as `[offline]`; L42-L50 is the
connection attempt failing). Paths `/tmp/l1v2-305.*` are the recorder's own `mktemp` scratch clone (fresh-clone.sh L21);
`/tmp/tmp.*` paths are inside the throwaway container. Python 3.10.12, pytest 9.1.1, ruff 0.17.1, jq 1.6.
No postfiatd container and no host configuration was changed.

## Requirement -> evidence

| Card requirement | Code / docs at PR head | 01-fresh-clone.log |
|---|---|---|
| Fresh clone, HEAD equals the PR head | - | L2-L8 `match=yes`; L287 HEAD unchanged and tree clean after all runs |
| Branch from base `f6fd3160` (one commit) | - | L9-L13: base is an ancestor; the only commit has `parent=f6fd31608933bd58c95a4b2d659e0c48d71531ca`, `+0000` |
| Four v6 constants in `account_tx_disk_index.rs` (file not changed by the PR) | [L28-L31](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/crates/node/src/account_tx_disk_index.rs#L28-L31) | L25 `unchanged from base: yes`; L26-L31 |
| Runbook L108-110 at v6, names v6 schemas + FastPay v3 effects, keeps history (v5, v4, v3, v2) | [L108-L114](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/docs/runbooks/account-tx-index.md#L108-L114), [L123-L124](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/docs/runbooks/account-tx-index.md#L123-L124) | L34-L36 |
| Runbook L171-172 verification checks at v6 (now L172-L173) | [L172-L173](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/docs/runbooks/account-tx-index.md#L172-L173) | L37-L38 |
| account-history.md L232 at v6 with FastPay v3, keeps v3/v4/v5 history | [L232-L235](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/docs/rpc/account-history.md#L232-L235) | L39 |
| Base-to-head diff is the three permitted files only (`git diff --name-status`) | - | L14-L18 (M, M, A); L19-L23 stat 3 files 163+/11- |
| Stdlib-only unittest test parses all four Rust constants | [L23-L50](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/scripts/test_account_tx_doc_schemas.py#L23-L50) (`parse_schema_constants`) | GREEN L171 `test_parses_all_four ok` |
| ... fails on an unparseable constant | raise at [L43](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/scripts/test_account_tx_doc_schemas.py#L43); unit tests [L72-L96](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/scripts/test_account_tx_doc_schemas.py#L72-L96) (missing, unparseable, mixed) | live control on a scratch copy with `-vX`: L182-L197 `ValueError: ACCOUNT_TX_DISK_INDEX_SCHEMA: unparseable schema` (L194), exit 1 |
| ... fails on stale current-schema claims | [L98-L150](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/scripts/test_account_tx_doc_schemas.py#L98-L150) (verification block, upgrade backfill, rebuild versions, RPC doc) | RED below |
| RED tree = base + only the test | - | L57-L68: worktree at base, only `A scripts/test_account_tx_doc_schemas.py` (L63, L66), runbook blob == base blob (L68) |
| RED with unittest | - | L69-L154: the 4 doc checks FAIL (L70-L73; v5 at L85, v4->v5 rebuild L98, v5 backfill L106, v4 block L143), `FAILED (failures=4)` L153, exit 1 |
| RED with pytest | - | L155-L162: `4 failed, 4 passed` L161, exit 1 |
| GREEN with unittest at PR head | - | L163-L178: 8 ok, `Ran 8 tests` L175, `OK` L177, exit 0 |
| GREEN with pytest at PR head | - | L179-L181: `8 passed, 3 subtests passed` L180, exit 0 |
| py_compile clean | - | L199-L200 exit 0 |
| ruff F checks clean | - | L204-L206 `--select E4,E7,E9,F` `All checks passed!` exit 0; L207-L209 `ruff format --check` exit 0 |
| Throwaway-container build of postfiat-node from the clone | l1v2-cargo.sh L8-L14 | L210-L219: images L212-L213, `cargo build --locked -p postfiat-node -p postfiat-storage`, `Finished` L218, exit 0 |
| Live issue repro (plain init, account-tx-index-build) | repro-305.sh L48-L57 | L232-L252: node writes `postfiat-account-tx-index-v6` / `...-disk-index-v6` (L236-L237); base v4 literals `false` exit 1 (L240-L245); head v6 literals `true` exit 0 (L247-L252) |
| Extracted runbook block SHA-256 | head block = runbook [L157-L183](https://github.com/postfiatorg/postfiatl1v2/blob/12234644a084617a8ed223676d61918c50a10820/docs/runbooks/account-tx-index.md#L157-L183) (27 lines) | head L254-L255 `a38647d5b367a761f91c15ca6854bc856caf59d919fd7eaa23718431537919a9`; base L270-L271 `2e41bbae97cd376aa5791f8ad98137d4b5de1353e31a1d17a0e84ba240666c39`; runbook files hashed L223-L227, head file == clone L286 |
| Verbatim PR-head block exits 0, both files at v6 | - | L253-L269: redb devnet at height 1 (L258), 4 `jq -e` checks `true` (L261-L264), `block-head exit=0` L265, index usable (L267), schemas v6 (L268-L269) |
| Verbatim base block exits 1 | - | L270-L283: first schema check `true`, v4 check `false` (L277-L278), `block-base exit=1` L279 on the same v6 node output (L282-L283) |
| PR opened, AI-agent preparation disclosed | - | PR #342 body: `Fixes #305` (first line), test results, last paragraph "Prepared by darkmatter-sudo's AI coding agent (Claude Code)" |

The FAIL lines and exit 1 results (L50, L154, L162, L197, L242, L245, L279) are the intended negative results:
offline check, RED tree, the unparseable-constant control and the stale base runbook literals/block.
Maintainer merge is not a criterion.
