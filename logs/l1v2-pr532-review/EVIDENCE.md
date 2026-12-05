# Linux end-to-end review of postfiatorg/postfiatl1v2 PR #532

PR: https://github.com/postfiatorg/postfiatl1v2/pull/532 (by bradsbots: `top` shows peers, RSS and
history retention as unknown instead of the wrong numbers, #524).
Base `d7a1fac51cbf4c084b4fa3c09d1e4932c7b06cc5` (merge-base with main, parent of head), head
`fc55b10be68ae313087f243c9e8b371faff82422`. One file changed: `crates/node/src/validator_top.rs` (+18/-23).

This is an independent review only. Implementation credit belongs to the PR author. Prepared by an AI
coding agent operated by darkmatter-sudo.

Pinned evidence commit (scripts + recorded run): `861f3721a5569aefe923cc89aac48278631140ab`.
This file and `02-fresh-clone.log` are added in the next commit; they change nothing else.

## Files

| File | What it is |
| --- | --- |
| `review-run.sh` | Replay script: the recorder. Clones upstream anonymously, checks both SHAs, builds and tests both revisions, runs the devnet review, reads the live containers before/after. |
| `l1v2-cargo.sh` | Runs cargo in a throwaway `rust:1.95.0-bookworm` container: `--rm --cpus 2 --memory 4g --memory-swap 4g`, `CARGO_PROFILE_DEV_DEBUG=0`. |
| `devnet_review.py` | Devnet harness run in a throwaway container with `--network none`: single-validator devnet from test keys, `top --once` per revision, ground truth, edge cases, schema check. |
| `fresh-clone.sh` | Fresh public clone at a pinned commit; checks `SHA256SUMS`. |
| `01-review-run.log` | Recorded run, 2026-12-05 12:11:20Z to 12:38:13Z, `RESULT PASS fails=0`, 30 `CHECK ok`, 0 `CHECK FAIL`. |
| `SHA256SUMS` | sha256 of the four scripts and `01-review-run.log`. |
| `02-fresh-clone.log` | Fresh public clone transcript at `861f3721a5569aefe923cc89aac48278631140ab`, `sha256sum -c` all OK, `fails=0`. sha256 `613e8a7cdade41fb8914f5b182f13ae09cceed1d5a3528e968b052956b8982c9`. |

Replay: `bash review-run.sh 2>&1 | tee 01-review-run.log` (needs Docker; uses `~/.cache` for scratch;
`SEED` in line 20 points at an earlier main `debug/` dir used only to seed dependency caches).
Fresh-clone check: `bash fresh-clone.sh 861f3721a5569aefe923cc89aac48278631140ab`.

## Results (`01-review-run.log` line numbers)

Build and unit tests (step 1)

| | base d7a1fac | head fc55b10 |
| --- | --- | --- |
| toolchain | cargo 1.95.0 (L44-45) | cargo 1.95.0 (L109-110) |
| `cargo build --locked -p postfiat-node` | exit 0 (L47-68) | exit 0 (L112-133) |
| binary sha256 | `3bdc8f4a...5c2` (L71-72) | `7f0ab475...a07` (L136-137) |
| `cargo test -p postfiat-node --lib validator_top` | 9 passed, 0 failed (L74, L104) | 9 passed, 0 failed (L139, L169) |

Devnet ground truth (step 2): single validator, so real validator peers = 0; storage backend
`filesystem` (L188). rpc-serve VmRSS ~63-65 MiB; `top` process VmRSS ~21-26 MiB.

| rev | idle RPC clients | `connected_peers` | text `peers=` | `rss_mib` | rpc-serve VmRSS | `history_retention_mode` | log |
| --- | --- | --- | --- | --- | --- | --- | --- |
| base | 0 | 1 | `1/1` | 22.5 (top's own RSS) | 63.0 MiB | `filesystem` (= storage backend) | L201, L243-245 |
| base | 3 | 4 | `4/1` | 23.9 (top's own RSS) | 64.1 MiB | `filesystem` | L210, L246-248 |
| head | 0 | null | `-/1` | null (`rss=-MiB`) | 64.6 MiB | null | L226, L249-250 |
| head | 3 | null | `-/1` | null (`rss=-MiB`) | 64.6 MiB | null | L235, L251-252 |

Base counts RPC client connections (including `top` itself) as peers, reports `top`'s own RSS as the
node's, and reports the storage backend as the retention mode. Head reports all three as null. All
four JSON snapshots match the `postfiat-node-top-snapshot-v1` table in
`docs/specs/validator-rpc-profiles-v1.md` at head (L181, L205, L214, L230, L239).

Base vs head snapshot diff (step 3), with only timings, free bytes, capture time and endpoint excluded:
exactly `disk_latency.history_retention_mode`, `disk_latency.rss_mib` and `peers_votes.connected_peers`
differ, at 0 and 3 clients (L255-265). Nothing else changed.

Edge cases (step 3)

- Unreachable RPC (nothing listening): head and base both exit 1, empty stdout, connect error on
  stderr, same output for JSON and text (L267-283).
- Snapshots during block production: 10 head snapshots while blocks 2..6 were produced, all exit 0,
  all schema-valid, three fields null in all of them, `finalized_height` 1,2,3,4,4,5,5,5,5,6 (L285-324).
- `private_readiness` unavailable (replay server, outside the PR's lines): base and head identical;
  signer panel becomes `signer_mode=none`, `custody_reasons=[]` with no warning (L326-343).

Live nodes (not modified): the live validator and sentry containers were only read with
`docker inspect` and `pft-integrity verify`. StartedAt and RestartCount were the same before and
after, and integrity PASSed on both hosts (L5-20, L348-364). No `docker exec` into either container.

## Findings for the PR

No blocking findings: on Linux the head does what the PR says. Non-blocking notes:

1. Spec panel table, `docs/specs/validator-rpc-profiles-v1.md` L330 and L332 at head, still lists
   `status` / `metrics` / `history_status` as sources for `connected_peers`, `rss_mib` and
   `history_retention_mode`. L349 (unknown = null) already covers the new behaviour; the source
   column could say these are not available over the read RPC.
2. Text renders `rss=-MiB`; `rss=-` would read better (head `crates/node/src/validator_top.rs` L1615 asserts the current text).
3. Present in base too, not caused by this PR: an unreachable endpoint prints the connect error plus
   the full 405-line usage text (L270-279), and a missing `private_readiness` reply produces an empty
   `custody_reasons` with no warning (L336-343).
