# postfiatl1v2 PR #509 against real node exports (task_4e7b)

Independent Linux review of [postfiatorg/postfiatl1v2 PR #509](https://github.com/postfiatorg/postfiatl1v2/pull/509)
(offline ledger-history consistency audit CLI) at head `7f91bd6d903696b8157657c573c2dbb11440e1ec`,
merge-base `bdf79d75df66c4943afe5bf71d52dcb8e1557914`. The PR's own tests use synthetic fixtures; this run
feeds the auditor files written by the PR-head `postfiat-node` binary on a throwaway 2-validator loopback
devnet (fresh devnet keys, `--network none` container, keys deleted with the scratch dir, never published).

Recorded run: `03-review-run.log` (2026-12-06 17:24:00Z - 17:34:50Z, `fails=1`, see Disclosures).

## Clause -> log (03-review-run.log line numbers)

| Clause | Lines | Result |
| --- | --- | --- |
| Pins (anonymous clone) | 35, 38 | head and merge-base match |
| rustc / cargo / Python | 57-59 | rustc 1.95.0, cargo 1.95.0, Python 3.11.2 (rust:1.95.0-bookworm) |
| Build in an empty target dir | 52, 81-82 | exit 0, 382 s, binary sha256 `e561989f...` |
| Author unittest, verbose | 83-127 | `Ran 1 test ... OK`; 18 case dirs, 36 CLI processes (2 per case) |
| Devnet, >= 10 finalized blocks | 128-160 | 2 validators, `transport-validator-node`, heartbeat blocks to height 12, both stopped |
| Exports from one stopped data dir | 161-182 | tip, `verify-finalized-checkpoint`, `snapshot-export-finalized-checkpoint`, `blocks` CLI |
| Tip trailer split proven | 183-186 | `chain_tip.json` + trailer == `chain_tip.raw.json` (sha256) |
| Export facts | 188-196 | full: tip 12, report verified at 12, blocks 1..12; pruned: blocks 7..12, `pruned_up_to_height=6`, tip `history_base_height=0` |
| Raw node tip file | 202-204 | exit 2 `invalid_json` (tip) |
| `blocks` CLI output | 205-207 | exit 2 `invalid_object` (history: top-level array) |
| `blocks.append.jsonl` | 208-210 | exit 2 `invalid_json` (JSONL) |
| Real full export | 211-216 | exit 0 twice, `blocks_checked 12`, identical stdout |
| Retained-suffix (pruned) | 217-219 | exit 1 `height_mismatch` at `blocks[0]` (see Findings) |
| Five negative controls | 220-229 | parent, tip state_root, report hash, chain_id, height gap: all exit 1 with the expected code; originals unchanged (sha256 before = after) |
| Live containers unchanged | 15, 18, 234, 237, 249-250 | `postfiatd` and `postfiatd-sentry` StartedAt/RestartCount identical before/after, no exec |
| pft-integrity before/after | 20-28, 239-247 | PASS on both hosts before and after |
| Published export hashes | 251-262 | sha256 of every file in `exports/` |

## Findings

1. **The full-history path works on real node output** once the tip is taken from the data dir
   without its integrity trailer: the snapshot's `blocks.json`, the tip and the
   `verify-finalized-checkpoint` report agree (exit 0, 12 blocks, first parent `genesis`).
2. **No node command emits a bare `postfiat-chain-tip-v1` file.** The only source is the data dir's
   `chain_tip.json`, whose last line is a `pftmac1:<hex>` integrity tag, so the raw file is rejected as
   `invalid_json`. Here the trailer was cut with `sed '$d'` (`export.sh`), and both parts are published and
   proven by sha256; nothing else was edited. The snapshot export has no tip file.
3. **Which block log?** The `blocks` CLI prints a top-level array (`invalid_object`, and capped at
   `--limit 512`), and the JSON devnet backend appends blocks to `blocks.append.jsonl` (`invalid_json`).
   Only `snapshot-export-finalized-checkpoint`'s `blocks.json` matches the `{ "blocks": [...] }` input.
4. **Retained-suffix case is not reachable from these exports.** After `history-prune --up-to-height 6`
   on a copy, the snapshot keeps blocks 7..12 and `history_checkpoint.json` records
   `pruned_up_to_height=6`, but the tip still says `history_base_height=0` (this JSON backend) and the
   report is at the tip (12), not at the base. The auditor reports `height_mismatch` (expected 1, actual 7).
   Not tested: the transactional storage backend, which carries its own `history_base_height`.

## Files

- `review-run.sh` (recorder), `l1v2-cargo.sh` (throwaway cargo container), `devnet.sh`, `export.sh`,
  `neg.py`, `fresh-clone.sh`
- `exports/full/`, `exports/pruned/`: `blocks.json`, `chain_tip.json`, `chain_tip.raw.json`,
  `chain_tip.trailer`, `checkpoint-report.json`, `history_checkpoint.json`
- `03-review-run.log` (recorded), `01a-review-run-aborted.log`, `02a-review-run-aborted.log` (superseded)
- `SHA256SUMS`

## Disclosures

- `fails=1` in run 03 is my summary step (log line 197-200): it counted lines of
  `pruned/blocks.append.jsonl`, which no longer exists after `history-prune` (line 181). The
  audits, controls and live checks after it all ran; the same missing file shows at line 267.
- Superseded runs: 01a stopped because `export.sh` was not executable; 02a because `blocks --limit 100000`
  exceeds the CLI's cap of 512. Their early sections are kept unedited.
- Paths in the logs are shortened to `~`; nothing else is changed.
