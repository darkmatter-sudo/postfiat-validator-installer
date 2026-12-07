# postfiatl1v2 PR #409 — catch-up archive byte budget: base vs head, four maintainer items

Independent Linux review of [postfiatorg/postfiatl1v2 PR #409](https://github.com/postfiatorg/postfiatl1v2/pull/409)
("Keep only requested archives during catch-up, within a byte budget"), head
`229934911c3df53be103f6cfa6b05ee6897bc669`, merge-base `86ce9f3edb85b6fae2ed946b86ed2cb49807de01`.
Prepared by an AI coding agent operated by darkmatter-sudo.

Every number below comes from `01-review-run.log` (one recorded run, `fails=0` at L361). Builds and
tests ran in throwaway `rust:1.95.0-bookworm` containers (tests and probes with `--network none`);
the PR branch was only read, never pushed to. Target dir and scratch were deleted at the end (L358-L360).
L362 (`# runner exit=` with an empty value) is a trailer appended by the launcher wrapper, not by
`review-run.sh`; its value was lost to a quoting slip in that wrapper. The runner's own result is L361.

## Files

| file | what |
|---|---|
| `review-run.sh` | recorded runner: anonymous upstream clone + pin checks, fmt/clippy, base/head builds, unit tests, probes, pinned-head reads, live guard, cleanup |
| `l1v2-cargo.sh` | cargo in a throwaway `rust:1.95.0-bookworm` container (`--rm`, 2 CPUs, 4 GiB, debuginfo 0) |
| `pr409_probe.rs` | scratch-only probe module, `include!`d at the end of a scratch copy of `validator_catch_up.rs` at head (never part of the PR) |
| `fresh-clone.sh` | anonymous fresh clone of this repo at a pin (`sha256sum -c`), then of upstream at the PR head + the published probe: build in an empty target dir, rerun head tests and probes, live guard |
| `01-review-run.log` | the recorded run (redacted: home directory -> `~`; nothing else changed) |
| `SHA256SUMS` | sha256 of every other file in this folder |

Script sha256 (also printed by the run itself at L2-L4; `fresh-clone.sh` is not used by the run):

```
bb7f12441029542da28b8b82521df66f3de77913a54d4f8bb736435a0c7dc6cc  review-run.sh
fd8e68db110d889e2aa48197d467b80ce5fe67d61643969eb61cffdff17ee9f8  l1v2-cargo.sh
9141235aa41e9365288d93c6ff9ae52b20bc847c5b4d52bdaf3205eb39e0c41b  pr409_probe.rs
```

## Card step -> log lines (`01-review-run.log`)

| step | result | lines |
|---|---|---|
| 1 pins | PR head = `2299349…`, merge-base(head, origin/main) = `86ce9f3…` | L33-L34 |
| 1 toolchain | rustc 1.95.0, cargo 1.95.0, rustfmt 1.9.0-stable, clippy 0.1.95 | L50-L60 |
| 1 rustfmt `cargo fmt --all -- --check` (unmodified head) | exit 0, 0 `Diff in` (208 nightly-option warnings from `rustfmt.toml`) | L62-L63 |
| 1 clippy `-p postfiat-node --bin postfiat-node --tests -- -D warnings` (unmodified head) | exit 0, 696 s | L84 |
| 1 scratch trees | base = `86ce9f3` + head's `quorum_delivery_six_validator_tests.rs` (pure +92, blob = head's); head = `2299349` + 2-line `include!` + probe file only | L85-L97 |
| 1 builds | head build 449 s / test build 355 s; base build 307 s / test build 309 s; each printed `Compiling postfiat-node` from its own tree | L119-L120, L138-L140, L161-L162, L180-L182 |
| 1 touched-module tests, head (`validator_catch_up::` + the new quorum test, probes skipped) | `ok. 10 passed; 0 failed; 1 ignored` (the ignored one is the killed-process child the restart test runs itself), exit 0 | L184-L198 |
| 2 same filters, base | `FAILED. 5 passed; 1 failed`, exit 101; the only failure is the PR's quorum test, `80 of 80 unrequested archives were kept` | L199-L212 |
| 2 PR quorum test alone: head / base | `ok. 1 passed`, exit 0 / `FAILED`, `80 of 80 unrequested archives were kept`, exit 101 | L213-L227 |
| 3 probes (head) | `ok. 4 passed` (every control held); 16 graded checks ok (L241-L256) | L228-L256 |
| 3 pinned-head file:line reads | items 1-4 | L257-L337 |
| 5 live guard | validator `postfiatd` and sentry `postfiatd-sentry` Id / StartedAt / RestartCount identical before (L13, L16) and after (L341, L344); pft-integrity PASS both hosts | L11-L27, L338-L357 |

(Step 4, the review on GitHub, and step 5's fresh clone are recorded outside this run: the review URL in
the task evidence, the fresh clone in `02-fresh-clone.log`.)

## The four maintainer items (goodalexander's review of `fb4285ca4`) at `2299349`

| # | item | status | code (log lines) | probe result (log line) | control |
|---|---|---|---|---|---|
| 1 | `start()` deletes stage folders without `pass_lock` | **open** | `validator_catch_up.rs:1201-1203` clears with no lock; the pass loop locks at `:1258-1261` (L258-L277) | P1 holds `pass_lock`, stages one archive in an active `window-*` folder, calls `ValidatorCatchUpWorker::start`: returns in 1 ms, folder gone, staged archive unreadable (refetched), window cannot restage (L232, L242-L244) | `operator-notes/` kept (L245) |
| 2 | budget charges only `payload_json` | **open** | `admit` charges `archive.payload_json.len()` (`:304-306`); `BatchArchiveEntry` has 4 `String` fields (L278-L304) | P2, one block per answer, `payload_json: ""`, 4 MiB − 64 KiB `payload_hash`: `entries=64 payload_bytes=0 held_entry_bytes=264243566` (63× the 4 MiB budget), RSS 50892 -> 318440 KiB (L234, L247-L248) | honest 32 KiB archives: `payload_bytes=2097152`, 64 entries (L233, L246) |
| 3 | duplicate heights admitted | **open** | every entry with a height in `from..from+limit` is admitted (`:622-631`, L305-L322), while `fetch_in_shrinking_windows` keeps one block per ascending height | P3, 1201 entries of the `from` height per answer, 2 KiB payloads: 64 heights read, `kept=33410` (2048 in memory, 31362 staged), `stage_files=31362`, `staged_bytes=67108285` of 67108864; P3b, 4001 per answer, `payload_json: ""`: `kept=256064` all in memory, `payload_bytes=0`, RSS 89760 -> 236188 KiB (L236-L237, L250-L252) | honest 128 KiB archives: `kept=64` (L235, L249) |
| 4 | no `Drop` for `CatchUpArchiveCache` | **open**, mitigated across restarts | `impl Drop for` lists `CatchUpServingGuard`, `CatchUpInProgressGuard`, `ValidatorCatchUpWorker` only; `begin_archive_window` (`:1379-1383`) precedes the `?` at `:1384-1386` (L323-L337) | P4: unwinding cache leaves its folder with 1 file; a session dropped after `begin_archive_window` leaves an empty `window-*` folder; the next `start()` removes both (L238, L253-L256) | `clear()` removes the folder (L255) |

P2/P3 drive the real `TransportCatchUpSession` through `fetch_in_shrinking_windows` and
`transport_catch_up_call("blocks", …)` — the call shape of `rpc_catch_up_preflight_blocks` — against a
loopback fake validator-1 serving one 64-block window (`pr409_probe.rs`, `session_with_peer`,
`read_window`). The probe asserts only its controls; the open/fixed classification is graded by
`review-run.sh` from the printed `PROBE` values.

## Reproduce

```
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git
cd postfiat-validator-installer/logs/postfiatl1v2-pr409-review
sha256sum -c SHA256SUMS
./review-run.sh | tee my-run.log        # needs docker; the live-guard step expects the two hosts
./fresh-clone.sh <commit>               # rebuilds the PR head + probe from public clones only
```
