# Review: postfiatl1v2 PR #945 — hold slot tick until the liar delivers both sides (six-process suite)

Independent Linux review of [postfiatorg/postfiatl1v2 PR #945](https://github.com/postfiatorg/postfiatl1v2/pull/945)
(`test(cobalt-v2): hold slot tick until liar delivers both sides in six-process suite`). The PR changes one test file,
`crates/node/tests/cobalt_v2_six_process.rs` (+40 -17), to stop the test
`six_processes_stagger_views_survive_external_kills_and_bootstrap_a_seventh` from ratifying a slot on a loaded runner
before the `Adversary` has delivered both equivocation sides.

Everything runs in throwaway `rust:1.95.0-bookworm` containers capped at `--memory 4500m`, offline (`--network none`)
after one `cargo fetch --locked`. No live node, key, wallet or RPC is used; the live validator is not touched.

Prepared with AI assistance (Claude) for the account darkmatter-sudo.

## Pins

| item | value |
|---|---|
| base | `aaa15af82bbce0e9f02fb5654bd9f1205ae5339e` |
| head | `126c2baee4f6f71135a5aaf09ca1ecb86272764f` |
| diff | `crates/node/tests/cobalt_v2_six_process.rs` only, +40 -17 (`logs/01-build.log` L11-12) |
| toolchain | rustc 1.95.0 (59807616e 2026-04-14), cargo 1.95.0, clippy 0.1.95, rustfmt 1.9.0 (`logs/01-build.log` L24-33) |
| base test binary | `a9fdc13cd3e639b2bc54451c45e367a91c63e9dc51a264cff57b48242615cb37` (`logs/01-build.log` L49) |
| head test binary | `c638c08b7d3bb5cc7d0532ab5a1ff968956c5aae4362d89b751f273a9d29c5c9` (`logs/01-build.log` L50) |

## Files

| file | what |
|---|---|
| `build.sh` | git-archive base and head, `cargo fetch --locked`, then `cargo test -p postfiat-node --test cobalt_v2_six_process --locked --offline --no-run` per pin with `CARGO_BUILD_JOBS=1`, `--memory 4500m --cpus 3`; versions and binary SHA256 |
| `run.sh` | runs the named test `--exact` from both binaries, base and head interleaved: N runs per pin with `--cpus 2` ("loaded runner") and M runs per pin without a CPU limit; wall time, pass/fail, first panic line per run, `results.tsv` |
| `lint.sh` | `cargo fmt --all -- --check` and the PR's clippy command at head |
| `diag.sh`, `diag.patch` | review-only diagnostics (never proposed to the PR): head plus two `eprintln!`s (per-slot adversary deliveries, markers present at a stall), 3 unconstrained runs |
| `fresh-clone.sh` | anonymous check: clone this repo at a pinned commit, `sha256sum -c`, recount the run table, clone postfiatl1v2 and confirm pins, diff and every head line cited below, raw URLs 200 + byte-identical, review is COMMENTED on the head |
| `SHA256SUMS` | checksums of every other file in this folder |
| `logs/` | `01-build.log`, `02-run01.log`, `03-lint.log`, `04-diag.log`, `05-run02.log`, `results.tsv` (all 26 recorded runs), `runs/` (one transcript per run), `build/`, `lint/` (raw tool output) |

All five shell scripts are shellcheck-clean. Each log header carries the first 16 hex digits of the SHA256 of the
script that wrote it (`build.sh=8653d7afd5ac0b9d`, `run.sh=fdf70744f8b3cb63`, `lint.sh=9527886e38df1373`,
`diag.sh=81f7d42ea1a7e300`, `diag.patch=3a89b0df6f437172`), and these match the files in this folder.

## Results

Host: 4 vCPU / 7.8 GiB. The host was busy during every run (load average 4.6-16 on 4 CPUs, from the seven test
processes plus a live node and its monitoring), so "unconstrained" here means "no `--cpus` limit", not "idle".
Total test running time: run01 02:49Z-04:19Z, diag 04:41Z-05:05Z, run02 05:06Z-06:01Z, about 2.8 h of the ~6 h cap.

### Counts (26 recorded runs, `logs/results.tsv`)

| pin | mode | runs | pass | fail | median wall | failure lines (test source line at that pin) |
|---|---|---|---|---|---|---|
| base | `--cpus 2` | 5 | 0 | 5 | 271 s | L1237 `never reached ratifying` x5 |
| head | `--cpus 2` | 5 | 0 | 5 | 260 s | L1260 `never reached ratifying` x4; L382 `ConfirmViewChange` unwrap `InvalidView` in validator 4 x1 |
| base | no limit | 8 | 0 | 8 | run01 484 s / run02 341 s | L797 `slot k side X delivered {..}` x5 (the PR's target); L1237 `never reached ratifying` x2, `never reached pruning` x1 |
| head | no limit | 8 | 0 | 8 | run01 264 s / run02 324 s | L1260 `never reached ratifying` x4, `never reached pruning` x3; L1106 convergence deadline x1 |

Base L1237 and head L1260 are the same statement (`panic!("never reached {}", phases[j])`); the PR adds 23 lines
above it. Diag runs (head + 2 `eprintln!`s, no limit): 1 PASS / 2 FAIL (`logs/04-diag.log` L20, L37, L54).

### Per run

| stage | pin | mode | run | wall | first panic (transcript) |
|---|---|---|---|---|---|
| run01 | base | `--cpus 2` | 1-5 | 270, 267, 271, 278, 315 s | L1237 never reached ratifying (`runs/run01-constrained-{1..5}-base.txt` L18) |
| run01 | head | `--cpus 2` | 1-4 | 260, 256, 289, 260 s | L1260 never reached ratifying (`runs/run01-constrained-{1..4}-head.txt` L18) |
| run01 | head | `--cpus 2` | 5 | 300 s | L382 `called Result::unwrap() on an Err value: ... InvalidView` (`runs/run01-constrained-5-head.txt` L13) |
| run01 | base | no limit | 1 | 484 s | L797 `slot 3 side true delivered {0, 1, 3}` (`runs/run01-unconstrained-1-base.txt` L16) |
| run01 | base | no limit | 2 | 412 s | L797 `slot 3 side false delivered {}` (`runs/run01-unconstrained-2-base.txt` L16) |
| run01 | base | no limit | 3 | 647 s | L797 `slot 4 side false delivered {}` (`runs/run01-unconstrained-3-base.txt` L16) |
| run01 | head | no limit | 1, 3 | 227, 264 s | L1260 never reached ratifying (`runs/run01-unconstrained-{1,3}-head.txt` L18) |
| run01 | head | no limit | 2 | 599 s | L1106 `validator 1 applied 9 pending 0` (`runs/run01-unconstrained-2-head.txt` L16) |
| run02 | base | no limit | 1 | 370 s | L797 `slot 3 side true delivered {0, 1, 3, 4}` (`runs/run02-unconstrained-1-base.txt` L16) |
| run02 | base | no limit | 2 | 478 s | L797 `slot 7 side false delivered {}` (`runs/run02-unconstrained-2-base.txt` L16) |
| run02 | base | no limit | 3 | 341 s | L1237 never reached pruning (`runs/run02-unconstrained-3-base.txt` L19) |
| run02 | base | no limit | 4, 5 | 258, 249 s | L1237 never reached ratifying (`runs/run02-unconstrained-{4,5}-base.txt` L18) |
| run02 | head | no limit | 1-3 | 324, 335, 424 s | L1260 never reached pruning (`runs/run02-unconstrained-{1..3}-head.txt` L19) |
| run02 | head | no limit | 4, 5 | 258, 257 s | L1260 never reached ratifying (`runs/run02-unconstrained-{4,5}-head.txt` L18) |

### What the counts do and do not show

- The PR's target failure (the end-of-run L797 `side X delivered` assertion) appears in 5 of 8 unconstrained base runs
  and in 0 of 8 unconstrained head runs. That is consistent with the PR's claim that head no longer ratifies a slot
  before both sides are delivered.
- It is **not** a reproduction of a fix: head passed 0 of 13 recorded runs on this host. Its unconstrained runs fail
  earlier, at the phase deadline (L1260, 7 of 8) or the convergence deadline (L1106, 1 of 8). The maintainer reports
  the same L1260 failure on the GitHub runner for this head (PR comment 2026-12-30T04:09Z).
- Under `--cpus 2` both pins fail 5 of 5 at the same phase deadline, so on this host the loaded-runner stall before
  `ratifying` is pre-existing and not changed by the PR. At that stall head's five validators report `applied 2`
  and base's `applied 2`/`3` (status dumps, L12-16 of each constrained transcript).
- The host was loaded throughout and n is small; no pass rate is claimed for either pin.

## Diff inspection (head line numbers)

Cited lines are checked against a fresh clone by `fresh-clone.sh` section B.

1. **Marker collisions: none found.** Markers are `attack-slot-{k}-done` in the parent of each validator dir
   (L396, L812), i.e. the per-test `tempfile::tempdir()` root (L958, validator dirs `root/i` at L983). Names are
   unique per slot, written once (`!self.done_marker.exists()`, L657-658) and never removed; a restarted validator
   finds the marker of a slot that was already delivered, which is the intended outcome. No other test shares the root.
2. **`both_waiting` after validator kills (L664-668) is weaker than the predicate that releases the tick.**
   It starts sending when one validator with `i <= 1` and one with `i > 1` are waiting, by index only. The marker
   (and so every gated `tick()`) needs `side_delivered(side)`: a delivered validator that *trusts* `LIAR` for slot k.
   For slots 6-10 the only side-`true` validator that trusts `LIAR` is validator 3 (`view()` L59-75 with
   `CHANGE = [7, 5, 6, 4, 3]` L56, `RESTORE = 9` L57). `diag-3` shows the result: slot 9 was delivered to 0, 4 and 1
   (`logs/runs/diag-3.txt` L56-58, `side_true false` on each line), never to validator 3, so no `attack-slot-9-done`
   was written and the run ended at the convergence deadline with validator 0 `applied 8 pending 1` (L60-61;
   the diag copy's L1113 is head L1106, `diag.patch` adds 7 lines above it). On base, that same missing delivery is what L797 reports at the end of the run. Why validator 3
   did not complete the slot-9 exchange in that run was not determined.
3. **`side_delivered` equivalence: yes.** `Adversary::side_delivered` (L594-605) is the closure base used inline in
   `VerifyAttack` (base L798-807), with `a.` replaced by `self.`; `VerifyAttack` now calls it (L830).
4. **Indefinite `Driver::drive` waits: the hold itself is unbounded.** `drive` returns early, without ticking, while
   `connected || !self.attack_connected || !done.exists()` (L397). Nothing inside the driver bounds this; the run
   only ends through the parent's deadlines, `WAIT * 3` = 180 s per phase marker (L1252, panic L1260) or the
   `WAIT * 5` convergence deadline (L1092, assert L1106). A failure therefore reads `never reached <phase>` or `validator i applied ...` instead of naming
   the slot and side that was not delivered.
5. `cargo fmt --all -- --check`: clean (`logs/03-lint.log` L9, L30). `cargo clippy -p postfiat-node --test
   cobalt_v2_six_process --locked --offline -- -D warnings`: 0 warnings (L33-37).

Suggestions posted in the review: let `both_waiting` (or the send start) use the same trust predicate as
`side_delivered`, and bound the hold in `drive` with a panic that names the slot, the side and `delivered`.

## Deviations

- The build ran once, as `build.sh` stage `dev03`; `build.sh` was not changed afterwards (same SHA256 prefix in the
  log header L4 and in this folder), so that build is the recorded build (`logs/01-build.log`).
- run01 used the card's 5 `--cpus 2` + 3 unconstrained runs per pin. Because head and base failed in different
  places unconstrained, run02 added 5 more unconstrained runs per pin with the same binaries. Both stages are
  published and counted.
- `lint.sh` was fixed once before the recorded lint run: its "did clippy check postfiat-node" gate expected cargo's
  `Checking` line but cargo printed `Compiling` (the build script re-ran). The recorded run is `logs/03-lint.log`.
- `fresh-clone.sh` does not rebuild or re-run the test (~20 min build at `-j1` plus ~3 h of runs); it proves the
  published bundle is intact and that the pins, diff and cited lines are what a reader gets today.

## Clause-to-log table

| # | card clause | evidence (file:line) |
|---|---|---|
| S1a | base and head built with `--locked`, `CARGO_BUILD_JOBS=1` | `logs/01-build.log` L6 (`CARGO_BUILD_JOBS=1`, `--memory 4500m --cpus 3`), L36-37 head, L42-43 base; `logs/build/build-head.txt`, `build-base.txt` |
| S1b | toolchain versions | `logs/01-build.log` L16-19 (`rust-toolchain.toml`), L24-33 |
| S1c | container CPU limits | build `--cpus 3` `logs/01-build.log` L6; runs `--cpus 2` / none `logs/02-run01.log` L5, `logs/05-run02.log` L5 |
| S1d | binary SHA256 | `logs/01-build.log` L49-50, repeated in `02-run01.log` L6-7 and `05-run02.log` L6-7 |
| S2a | >= 5 runs per pin, same CPU limit | `logs/02-run01.log` L8-27, counts L42/L44 |
| S2b | >= 3 runs per pin unconstrained | `logs/02-run01.log` L28-39, counts L43/L45; `logs/05-run02.log` L8-27, counts L30-31 |
| S2c | wall time, pass/fail, exact failure lines | every `RUN` line above; `logs/results.tsv`; full panic text in `logs/runs/*.txt` (lines in the per-run table) |
| S3a | marker collisions | Diff inspection 1 (head L396, L657-658, L812, L958, L983) |
| S3b | `both_waiting` after kills | Diff inspection 2; `logs/runs/diag-3.txt` L55-61; `logs/04-diag.log` L54-68 |
| S3c | `side_delivered` equivalence | Diff inspection 3 (head L594-605, L830; base L798-807) |
| S3d | indefinite `Driver::drive` waits | Diff inspection 4 (head L397, L1092, L1106, L1252, L1260) |
| S3e | head fmt and clippy | `logs/03-lint.log` L9, L30, L33-37; `logs/lint/fmt.txt`, `clippy.txt` |
| S4a | one AI-disclosed COMMENT review | `logs/fresh-clone.log` section D (state, commit_id, body) |
| S4b | shellcheck-clean runner, redacted logs, per-run table, this table, `SHA256SUMS` | this folder; `logs/fresh-clone.log` section A |
| S5 | anonymous fresh-clone transcript, raw URLs 200 | `logs/fresh-clone.log` sections A-D |

## Reproduce

```bash
git clone https://github.com/darkmatter-sudo/postfiat-validator-installer.git
cd postfiat-validator-installer/reviews/pr945-liar-both-sides
git clone https://github.com/postfiatorg/postfiatl1v2.git /path/l1
bash build.sh /path/l1 /path/scratch /path/build-out      # ~20 min at -j1
bash run.sh /path/build-out/bin /path/run01 5 3            # 5x --cpus 2 + 3x no limit per pin
bash run.sh /path/build-out/bin /path/run02 0 5            # 5 more unconstrained per pin
bash lint.sh /path/scratch /path/lint
bash diag.sh /path/scratch /path/diag 3
bash fresh-clone.sh <commit-sha> [<review id>]            # anonymous bundle check, no rebuild
```
