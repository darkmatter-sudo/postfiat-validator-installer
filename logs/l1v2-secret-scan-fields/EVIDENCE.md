# postfiatl1v2 #343: public-secret-scan seed_hex / *_seed_hex / full_viewing_key_hex, raw logs and evidence map

- Issue: https://github.com/postfiatorg/postfiatl1v2/issues/343
- PR: https://github.com/postfiatorg/postfiatl1v2/pull/344, head `128c4a2f478bd24a44f157b82c2c267700653232`, base main `f6fd31608933bd58c95a4b2d659e0c48d71531ca`
- Changed files: `scripts/public-secret-scan` (+19/-1), `scripts/test-public-secret-scan` (+99/-0)

| File | What it is |
|---|---|
| 01-fresh-clone.log | anonymous fresh clone of the PR branch + every upstream branch, recorded by `fresh-clone.sh`, unedited (2026-11-30 03:03:16Z-03:16:27Z UTC) |
| 02-inspect-hits.log | hits of the new names WITHOUT the new allowlist entries, recorded by `inspect-hits.sh`, unedited (2026-11-30 03:03:16Z-03:10:39Z UTC) |
| fresh-clone.sh, inspect-hits.sh | the recorders, unchanged since their commits before both runs: fresh-clone.sh in cb9fa1dd5ff6a804a6f0975306000d703d151d82 (02:43:11Z), inspect-hits.sh in 697f889921e2b8f9eebf15785084a7fb9162022c (03:03:06Z) |

Everything after 01 L75 ran with networking disabled (`unshare -rn`, shown as `[offline]`; L76-L84 is the connection
attempt failing). `~/.cache/l1v2-secscan.*` is the recorder's own `mktemp` scratch dir (fresh-clone.sh L16), home
prefix redacted. Python 3.10.12, git 2.34.1, ruff 0.17.1. Both logs print rules, paths and counts only: no candidate
value or matched line content appears anywhere. All hits are published test vectors / fixtures (02 L19-L35, reasons
in the allowlist comments); no suspected real key material was found, so nothing was reported privately.
No postfiatd container and no host configuration was changed.

## Requirement -> evidence

| Card requirement | Code at PR head | 01-fresh-clone.log (02 = 02-inspect-hits.log) |
|---|---|---|
| Fresh clone, HEAD equals the PR head | - | L2-L9 `match=yes`; L189 HEAD unchanged, tree clean after all runs |
| Branch from base `f6fd3160` | - | L10-L11 base is an ancestor; L12-L14 two commits, first `parent=f6fd3160...` |
| Two-file diff | - | L16-L28: stat/numstat/name-only = the 2 scanner files, 118+/1-; full scanner diff L29-L68 |
| One issue: rule, paths, line-level gap, no values | - | issue #343 (base `secret-field` rule L30-L35, the node code that already treats the names as secret, repro, hit classes; no values) |
| Rule covers seed_hex, *_seed_hex, full_viewing_key_hex | [L31-L37](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/public-secret-scan#L31-L37) (`seed_hex` is not left-anchored, so it covers `*_seed_hex`) | diff L38-L42 |
| Inspect all tree + history hits | - | 02 L10-L16 rule-only scanner (base + head regex line only); tree 34 hits / 5 paths L19-L24; history 42 hits / 9 paths L27-L36 (103 upstream branches, L8) |
| Exact rule/path allowlist entries, one-line reasons, fixtures only | [L79-L94](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/public-secret-scan#L79-L94) | diff L50-L65: 7 secret-field paths = exactly the 02 paths; 2 aws-access-key entries = the pre-existing synthetic literals on `upstream/nav-tee/move-into-l1` (L176-L177) |
| Test: each new name fails in tree and history mode | [L127-L193](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/test-public-secret-scan#L127-L193) (`seed_hex`, `validator_seed_hex`, `full_viewing_key_hex`; tree L170-L176, history after removal L178-L188) | GREEN L123-L128 |
| Test: candidate values never in output | [L151-L158](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/test-public-secret-scan#L151-L158), [L221](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/test-public-secret-scan#L221) (every scan, random 32-byte values) | GREEN L130 |
| Test: allowlisted fixture passes, same bytes at a non-allowlisted path fail | same file at both paths [L160-L168](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/test-public-secret-scan#L160-L168), fixture alone [L195-L222](https://github.com/postfiatorg/postfiatl1v2/blob/128c4a2f478bd24a44f157b82c2c267700653232/scripts/test-public-secret-scan#L195-L222) | L115 / L129 `allow-listed fixture passes tree and history` |
| RED = base + tests only | - | L91-L107: worktree at base (L97), only `M scripts/test-public-secret-scan` (L100), scanner blob == base, test blob == head (L106-L107) |
| RED result | - | L108-L120: 6/6 cases `MISSED` (L109-L114), `AssertionError` L118-L119, exit 1 |
| GREEN at PR head | - | L122-L131: 6/6 `caught`, `public secret scan regression passed` L130, exit 0 |
| Planted files: base misses, head catches | - | L133 planted `validator_seed_hex` + `full_viewing_key_hex`; tree: base passed exit 0 (L135-L137), head 2 findings exit 1 (L139-L143); history after removal: base exit 0 (L153-L155), head 2 findings exit 1 (L157-L161); value occurrences in output 0 (L138, L144, L148, L152, L156, L162) |
| Head scanner, both modes, exit codes and counts | - | tracked tree `passed` = 0 findings, exit 0 (L164-L166); `--history` over every fetched ref `passed` = 0 findings, exit 0 (L167-L169) |
| Base scanner on the same clone (control) | - | tree exit 0 (L172-L174); history exit 1, 2 pre-existing aws-access-key findings (L175-L179) |
| Compile and lint | - | L181-L182 compile exit 0; L186-L188 ruff `All checks passed!` exit 0 |
| PR, CI and pre-existing failures | - | PR #344 body: `Fixes #343`, results, AI-agent disclosure; CI see below |

The scanner prints `findings=N` only on failure; on success it prints `public secret scan passed mode=...` (0 findings).
The FAILED lines and exit 1 results at L84, L120, L143, L161 and L179 are the intended negative results:
offline check, RED tree, head scanner on planted files, and base history control.

## CI on PR head 128c4a2

Pre-existing, not caused by this PR (neither touches the two scanner files):
- `build-lane-export-identity` also fails on main `f6fd3160` (run 46210934639).
- `rust-supply-chain` fails on RUSTSEC-2026-0620 (curve25519-dalek 4.1.3 in the unchanged `Cargo.lock`); the same job
  fails on open PRs #341 and #342. It passed on main on 2026-11-29 01:24Z, before that advisory.

Final (all 16 check runs completed 2026-11-30 ~04:02Z): 13 success, 2 failure (the two above), 1 skipped
(`official-mainnet-fork`). Success: build, check, evm-contracts, open-reserve-proof-kit, public-tree-hygiene (runs the
scanner), python-sdk, release-node, test, test-node-orchard, test-pq, test-pq-local-chain, test-workspace,
wallet-and-proxy.
