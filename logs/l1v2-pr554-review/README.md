# Linux review of postfiatl1v2 PR #554 (crates/state_engine)

Independent review of [postfiatorg/postfiatl1v2#554](https://github.com/postfiatorg/postfiatl1v2/pull/554)
("new chain state engine, slice 1: standalone library"), limited to `crates/state_engine`
at head `6286023085422ccc7853d669afab95df9a111e7a` (merge-base `cd480946c5ea48a96d1ca20aafbcfe77341dc210`).
Everything ran in throwaway `rust:1.95.0-bookworm` containers on temp dirs and tmpfs. No live
validator data, keys or config were used; the live nodes were only read (docker inspect,
integrity check) before and after.

| File | What it is |
|---|---|
| `review-run.sh` | the recorded run: clone, base/head build, crate tests/fmt/clippy, spec vectors, recovery examples, edge cases, 1M growth leg |
| `01-review-run.log` | its output (home directory shown as `~`) |
| `harness/` | Rust harness built against the PR crate: `vectors`, `recovery`, `write` (SIGKILL inside the engine I/O hook), `inspect` (fresh open + independent model root), `files`, `hold`, `create` |
| `edge.py` | edge-case driver: SIGKILL (a), truncation (b), bit flips (c), read-only (d), ENOSPC and reopen space (e), two processes (f) |
| `vectors-compare.py` | compares the harness values with the 11 hex rows of the Part S section 6 table |
| `growth.py` | 1M leg of the PR's `scripts/test-state-engine-growth` (its `run_mode`, `violations`, published root series) |
| `growth-1m/` | the raw 1M sample CSVs from the recorded run |
| `l1v2-cargo.sh`, `harness-cargo.sh` | container wrappers (`--rm`, `--cpus 2`, `--memory 4g`) |
| `fresh-clone.sh` | fresh public clone check: SHA256SUMS, syntax, headline lines, harness rebuild + vectors + recovery |
| `SHA256SUMS` | hashes of the files above |

Reproduce on Linux x86_64 with Docker and Python 3: `bash review-run.sh | tee run.log`
(about 30 minutes on 2 vCPUs; needs about 20 GB free under `~/.cache`).

The growth numbers come from a shared 4-vCPU KVM guest on a virtual disk with 2 CPUs per container,
so they are **not comparable** with the PR's measurements on other hardware.
