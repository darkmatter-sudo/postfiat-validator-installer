# postfiatl1v2 PR #583: does testnet-validator-doctor report the last committed block?

This is an independent Linux review of [postfiatorg/postfiatl1v2 PR #583](https://github.com/postfiatorg/postfiatl1v2/pull/583)
("testnet-validator-doctor: ask the node for the last committed block", fixes #581). It was prepared by an AI coding agent
operated by darkmatter-sudo. The PR was merged on 2026-12-07 (`632db64f862763be6671c60fbaef662d44ff9a90`); the doctor script
and the new test file on main are identical to the head tested here, so the findings apply to main.

- PR head: `e0fcf00972a1e438449a33f5cd746632e2daa006`
- Base (merge-base with main): `044fc97918d8f4e367bbf77842b88c88ecd253ef`

Every number below comes from `03-review-run.log`. That file is one recorded run of `review-run.sh`, started
2026-12-07T18:10:06Z (L1) and ending with `fails=0` (L627). The PR changes no Rust (L50), so `postfiat-node` was built once,
at the head, in an empty target dir inside a throwaway `rust:1.95.0-bookworm` container (`l1v2-cargo.sh`). The build exited 0
after 471 s and the binary sha256 is `16a3ab34…` (L104-L105). The tests and devnets ran in throwaway containers with
`--network none`. Devnet keys, data dirs and the target dir were deleted at the end.

### Run history

- `run01/` holds the first recorded run (2026-12-07T16:44Z, `fails=0`) and its outputs. The posted PR review cites it.
  Its results match run 03 case for case; only devnet hashes differ.
- A fresh-clone rerun of run 01's harness was aborted and not published: its devnet stopped with the two validators one
  block apart (4 and 3), so the later prune/restart states could not be built. That is a harness race, not a PR issue.
  `devnet.sh stop` now exits 3 on uneven heights, and `matrix.sh` rebuilds the state (up to 3 tries) and checks the file
  layout of every built state.
- Run 03 hit that race for real and recovered: S2 try 1 stopped at 4/3 (L307-L311) and try 2 stopped at 4/4 (L330-L332).

## Files

| file | what |
|---|---|
| `review-run.sh` | the recorded runner: clone and pins, build, RED/GREEN tests, matrix, live guard, publish |
| `matrix.sh` | runs inside the devnet container: 8 data-dir states and 5 controls, base and head doctor for each |
| `matrix.tsv` | the expected result for each case, written before the run (also printed at L211-L237) |
| `truth.py` | ground truth per state, read three ways: node `rpc --method blocks`, node `status`, and a plain Python read of the files |
| `grade.py` | compares one doctor `latest_committed_block` with the truth and the expectation, and prints one `ROW` and one `CHECK` line |
| `stubnode.sh` | node-binary stub for the controls: it changes only `rpc ... blocks` and passes every other command to the real node |
| `devnet.sh` | throwaway 2-validator loopback devnet (init/start/wait/stop/prune); `stop` exits 3 if the validators stopped at different heights |
| `l1v2-cargo.sh` | cargo in a throwaway rust container |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin, offline re-grade, then a full rerun |
| `truth/*.json` | ground truth for each state in run 03 (heights, block hashes, certificate ids, vote counts; no keys) |
| `latest/<state>-<rev>.json` | the `latest_committed_block` each doctor reported in run 03 |
| `03-review-run.log` | the recorded run (redacted: home dir shown as `~`) |
| `run01/` | run 01: log, `truth/`, `latest/` |

## Test file: RED on base, GREEN at head (card step 2)

The RED tree is a base worktree plus only the PR's new test file. The log prints its derivation: `git status --short`
shows the one untracked test file (L60-L61). The file's blob `74c37a345eaabfd5a37837d4045b56f65076451a` equals the head blob (L63-L69), and
`scripts/testnet-validator-doctor` in RED is the base blob (L70-L74).

- GREEN at the head: `Ran 5 tests`, `OK`, exit 0 (L116-L120).
- RED with the base script: `Ran 5 tests`, `FAILED (failures=5)`, exit 1, all assertion failures and no errors (L181-L185).
  The reasons are at L186-L196. Four tests fail because the base reads `blocks.json` with a bare `json.loads` and stops at
  the `pftmac1:` integrity line (`invalid_json: Extra data: line 4 column 1 (char 19)`). The argv test fails because the base never runs
  `rpc --data-dir <dir> --method blocks --limit 1`.

## Base/head behaviour matrix against ground truth (card step 3)

All states come from one throwaway 2-validator devnet built with the head binary. Neither revision changes the node, so
the same binary serves both doctors. A `tip` expectation needs all four values (height, block_id, certificate_id and vote
count) to equal the node's `rpc` tip. It also needs `rpc`, `status` and the file reader to agree with each other
(`grade.py`). Every built state also passes a file-layout check (blocks in `blocks.json` vs `blocks.append.jsonl`).

| state | how it was made | base | head | log |
|---|---|---|---|---|
| empty dir | `mkdir`, no files | unavailable, `missing` | **genesis, height 0** (see finding 1) | L250-L257 |
| genesis | `init-consensus-v2`, never started | unavailable, `invalid_json: Extra data` | genesis, height 0 = truth | L281-L288 |
| append log | 2 validators to height 4, stopped at equal heights; `blocks.json` empty + tag, 4 blocks in `blocks.append.jsonl` (L337, L339) | unavailable, `invalid_json` | height 4 = node tip | L343-L350 |
| blocks.json | copy of append-log after offline `history-prune --up-to-height 2`; blocks 3-4 in tagged `blocks.json`, no append log (L365, L367) | unavailable, `invalid_json` | height 4 = node tip | L371-L378 |
| newer append | pruned copy restarted to height 7; blocks.json 3-4 + newer append log (L400, L402) | unavailable, `invalid_json` | height 7 = node tip | L406-L413 |
| untagged | blocks.json copy with the `pftmac1:` line removed | height 4, `block_id`/`certificate_id` **None** | unavailable, `rpc_blocks_failed: …legacy untagged state…` | L437-L444 |
| tampered | blocks.json copy with one hex digit of the tag changed | unavailable, `invalid_json` | unavailable, `rpc_blocks_failed: …integrity MAC mismatch…` | L462-L469 |
| running | newer-append devnet restarted; doctor runs while both validators commit | unavailable, `invalid_json` | height 9, equal to the node's block 9 read after the stop | L478-L499 |

Ground truth for every state is at L560-L567 and in `truth/*.json`. On the untagged and tampered copies, the node refuses
to open the store (`rpc` error), while `status` and the file reader still see height 4 (L429-L431, L454-L456, L566-L567).

### Negative controls (stopped newer-append dir, `--command-timeout-seconds 3`)

| control | head | base | log |
|---|---|---|---|
| `rpc blocks` exits 3 with a message on stderr | `rpc_blocks_failed: stub node: block store unreadable` | unchanged (reads the file) | L501-L510 |
| `rpc blocks` sleeps 30 s | `rpc_blocks_failed: command timed out after 3.0s`; the doctor run ends in 10.58 s | unchanged | L511-L521 |
| `rpc blocks` exits 0 with `ok: false` | `rpc_blocks_error: {'code': 'rpc_error', 'message': 'stub rpc error'}` | unchanged | L522-L532 |
| `rpc blocks` result is not a list | `rpc_blocks_result_not_a_list` | unchanged | L533-L543 |
| `--node-bin` does not exist | traceback `FileNotFoundError`, no report | the same | L544-L558 |

## Findings (posted on the PR)

1. **Empty or wrong data dir reports `genesis`.** For a dir with no `blocks.json`, `rpc --method blocks` answers
   `ok: true, result: []` (`read_blocks` maps `NotFound` to an empty log, `crates/storage/src/lib.rs:805` at the head). So the
   head reports `available: True, height: 0, block_id: "genesis"`, where the base said `missing` (L250-L257), although
   `status` fails on that dir (L243). Suggestion: treat an empty result as genesis only when `status` worked and reports
   `block_height == 0`.
2. **Real node errors come out as `rpc_blocks_failed` carrying the whole JSON envelope.** On error, the `rpc` CLI prints its
   `ok: false` envelope on stdout and exits 1 (`crates/node/src/main_parts/cli_dispatch.rs:439-456`). Both real error states
   (untagged, tampered) therefore give a multi-line `rpc_blocks_failed: {"version": ...}` reason (L442-L443, L467-L468), and the
   `rpc_blocks_error` branch is reached only by the exit-0 stub (L530-L531). Suggestion: when the command fails but its stdout
   parses as an rpc envelope, report `error.code`/`error.message`.
3. **Pre-existing, out of scope:** `run_command` does not catch `FileNotFoundError`, so a missing `--node-bin` (L549, L556)
   or a missing `git` crashes both revisions before any report is written.

## Live nodes untouched (card step 1)

Before and after, the runner only read the live containers on both of our hosts, using `docker inspect` and
`pft-integrity verify`:

- postfiatd: `id=c28f9e6a… started=2026-12-03T00:10:46.403186101Z restarts=0` before (L18, L33) and after (L576).
  `CHECK ok` at L591.
- postfiatd-sentry: `id=9a27e9fa… started=2026-12-02T23:55:50.164145377Z restarts=0` before (L21, L34) and after (L579).
  `CHECK ok` at L592.
- Integrity: `PASS` on both hosts before (L26, L31) and after (L584, L589).

## Reproduce

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git
cd postfiat-validator-installer/logs/postfiatl1v2-pr583-review
sha256sum -c SHA256SUMS
bash ./review-run.sh "$(mktemp -d)" | tee my-run.log      # needs docker; ~17 min (one cargo build)
```

Before the full rerun, `fresh-clone.sh <commit>` re-grades the committed `latest/` outputs against the committed `truth/`
offline. On another host, remove the `live` and integrity lines from `review-run.sh`, because they read our own node containers.
