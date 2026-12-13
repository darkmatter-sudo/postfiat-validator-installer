# Linux review of postfiatl1v2 PR #695 (history checkpoints after the storage activation)

Independent review of [postfiatorg/postfiatl1v2#695](https://github.com/postfiatorg/postfiatl1v2/pull/695)
("Validate history checkpoints with the v2 root after the storage activation") at head
`5b14547c74b64faeea2269c396fff714c4b1a562` against base `c845b063211e3fe728813d6d34cfa17b9f028632`.
Everything ran in throwaway `rust:1.95.0-bookworm` containers (`--network none` after the dependency
fetch) on scratch dirs. No live validator data, keys or config were used; the live node containers were
only read with `docker inspect` before and after.

| File | What it is |
|---|---|
| `review-run.sh` | the recorded run: clone, pins, sealed head/base builds, RED/GREEN, devnet, probes, full `postfiat-node` suite at head and base, failure-set diff |
| `01-review-run.log` | its output (home directory shown as `$HOME`; kernel and one upstream commit timezone redacted) |
| `devnet.sh` | throwaway one-validator devnet through the real CLI (activation height 1, three transfer blocks, prune to 2) |
| `probe/pr695_probe.rs` | six head probes, one `PROBE <name> expected=... actual=... ok` line each |
| `pr695-cargo.sh` | container wrapper (`--rm`, `--cpus 2`, `--memory 4g`) |
| `fresh-clone.sh` | anonymous fresh public clone check: SHA256SUMS, syntax, QUICK rerun, steps 1-6 lines equal to `01-review-run.log` |
| `02-fresh-clone.log` | its output |
| `SHA256SUMS` | hashes of the files above (except `02-fresh-clone.log`, which is produced from a clone of them) |

Results of `01-review-run.log` (2026-12-12T10:52Z to 2026-12-13T01:43Z, `fails=0`):

- GREEN: `history_prune_after_storage_activation_keeps_the_checkpoint_readable` at head: 1 passed, 0 failed.
  RED: base plus only the PR's test file: exit 101, 1 failed, by the `.expect("prune after storage activation")`
  panic on `history checkpoint state root mismatch` (not a compile error).
- Devnet exit codes, base then head: `history-prune` 1/0, `status` 1/0, `verify-blocks` 1/0, `metrics` 1/0.
- Probes: 12 graded lines, `failures=0` (P1 activation at the boundary, P2 above it, P3 v1 root above
  the activation refused, P4 empty `ordered_batches` refused, P5 tampered root refused, P6 re-prune
  removes nothing and leaves the checkpoint unchanged).
- Full suite: 1764 listed tests at head, 1763 at base (the PR adds one), every test has a result.
  Six tests fail on both trees. One test,
  `b23_facility_offer_finality::redb_tests::b23_rpc_serve_redb_offer_create_cancel_and_rejection`, failed
  only in the head suite run and passed 3/3 alone at head and 3/3 alone at base, so it is flaky under
  load rather than caused by the PR (which changes only `crates/node/src/history.rs` and its test file).

Reproduce on Linux x86_64 with Docker: `bash review-run.sh OUT_DIR | tee run.log` (about 15 h on 4 vCPUs
for the full suite; `QUICK=1` runs steps 1-6 in full and the suite on a sample in under an hour).
